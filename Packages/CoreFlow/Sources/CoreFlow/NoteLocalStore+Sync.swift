import CoreData
import CryptoKit
import Foundation

extension NotePendingOperation {
    /// The Go CreateAsset v1 identity is only a reservation against importing a
    /// second row. Never use it for a read, a write, or acknowledging the draft.
    func reservedCreateID(actorID: String) -> String? {
        guard kind == .create, serverAssetID == nil else { return nil }
        func digest(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let identity = digest("chorai:create-asset-idempotency:v1\0" + actorID + "\0" + operationID)
        return "ast_i_" + digest(identity + "\0asset").prefix(48)
    }
}

extension NoteLocalStore {
    public func freeze(localID: String, operation: NotePendingOperation, expectedGeneration: Int64) async throws -> OfflineNote {
        try await mutate(localID: localID) { note in
            guard note.pendingOperation == nil else { throw NoteLocalStoreError.pendingOperationExists }
            guard note.generation == expectedGeneration else { throw NoteLocalStoreError.staleGeneration }
            guard !operation.operationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !operation.requestBody.isEmpty, note.remoteSnapshot == nil,
                  operation.serverAssetID == note.serverAssetID,
                  operation.baseSyncToken == note.baseSyncToken,
                  operation.lifecycle == note.desiredLifecycle else { throw NoteLocalStoreError.invalidOperation }
            switch operation.kind {
            case .create:
                guard note.serverAssetID == nil, operation.lifecycle == .active,
                      operation.bodyRevision == note.bodyRevision else { throw NoteLocalStoreError.invalidOperation }
            case .update:
                guard note.serverAssetID != nil, note.baseSyncToken != nil,
                      note.confirmedLifecycle == .active, operation.lifecycle == .active,
                      operation.bodyRevision == note.bodyRevision, note.hasUnacknowledgedBody else {
                    throw NoteLocalStoreError.invalidOperation
                }
            case .delete, .restore:
                let restoring = operation.kind == .restore
                guard note.serverAssetID != nil, note.baseSyncToken != nil, operation.bodyRevision == nil,
                      note.confirmedLifecycle == (restoring ? .trashed : .active),
                      operation.lifecycle == (restoring ? .active : .trashed) else { throw NoteLocalStoreError.invalidOperation }
            }
            note.pendingOperation = operation
            note.generation += 1
        }
    }

    public func acknowledge(localID: String, receipt: NoteSyncReceipt) async throws -> OfflineNote {
        let scope = scope
        return try await transaction { context in
            guard let row = try Self.row(localID: localID, in: context) else { throw NoteLocalStoreError.noteNotFound }
            var note = try Self.decode(row, scope: scope)
            guard let pending = note.pendingOperation,
                  pending.operationID == receipt.operationID,
                  !receipt.assetID.isEmpty, !receipt.syncToken.isEmpty,
                  pending.serverAssetID == nil || pending.serverAssetID == receipt.assetID,
                  pending.lifecycle == receipt.lifecycle else { throw NoteLocalStoreError.invalidReceipt }
            if let other = try Self.row(key: "serverAssetID", value: receipt.assetID, in: context), other != row {
                throw NoteLocalStoreError.duplicateIdentity
            }
            if let revision = pending.bodyRevision {
                guard revision <= note.bodyRevision, revision >= note.acknowledgedBodyRevision,
                      let version = receipt.noteDocumentVersionID, !version.isEmpty else { throw NoteLocalStoreError.invalidReceipt }
                note.acknowledgedBodyRevision = revision
            }
            note.serverAssetID = receipt.assetID
            note.confirmedLifecycle = receipt.lifecycle
            note.baseSyncToken = receipt.syncToken
            note.pendingOperation = nil
            note.syncIssue = nil
            note.generation += 1
            try Self.write(note, scope: scope, in: context)
            return note
        }
    }

    /// Nil means a response lost its generation fence; callers must fetch again, not force it in.
    public func applyRemote(_ snapshot: NoteRemoteSnapshot, localID: String?, expectedGeneration: Int64?) async throws -> OfflineNote? {
        let scope = scope
        return try await transaction { context in
            if localID == nil, try Self.reservedCreateIDs(scope: scope, in: context).contains(snapshot.assetID) { return nil }
            return try Self.applyRemote(snapshot, localID: localID, expectedGeneration: expectedGeneration, scope: scope, in: context)
        }
    }

    // Check the same transaction as the insert. A retry may finish, or a new
    // operation may freeze, during a page download or an explicit open.
    private static func reservedCreateIDs(scope: NoteStoreScope, in context: NSManagedObjectContext) throws -> Set<String> {
        let request = NSFetchRequest<NSManagedObject>(entityName: "LocalNote")
        request.predicate = NSPredicate(format: "serverAssetID == nil")
        return try Set(context.fetch(request).compactMap {
            try decode($0, scope: scope).pendingOperation?.reservedCreateID(actorID: scope.actorID)
        })
    }

    /// Presentation changes do not create document versions. A concurrent local edit or
    /// pin action invalidates the original generation even if the content token matches.
    func applyLibraryMetadata(initial: [OfflineNote], entries: [String: NoteSyncManifest.Entry]) async throws {
        let changes = initial.compactMap { note -> (String, Int64, NoteSyncManifest.Entry)? in
            guard note.isSynchronized, let id = note.serverAssetID, let entry = entries[id],
                  note.baseSyncToken == entry.syncToken, note.confirmedLifecycle == entry.lifecycle,
                  (entry.isPinned != nil && entry.isPinned != note.isPinned)
                    || (entry.rate != nil && entry.rate != note.rate) else { return nil }
            return (note.localID, note.generation, entry)
        }
        guard !changes.isEmpty else { return }
        let scope = scope
        try await transaction { context in
            for (localID, generation, entry) in changes {
                guard let row = try Self.row(localID: localID, in: context) else { continue }
                var note = try Self.decode(row, scope: scope)
                guard note.generation == generation, note.serverAssetID == entry.assetID,
                      note.baseSyncToken == entry.syncToken, note.isSynchronized else { continue }
                note.isPinned = entry.isPinned ?? note.isPinned
                note.rate = entry.rate ?? note.rate
                note.generation += 1
                try Self.write(note, scope: scope, in: context)
            }
        }
    }

    /// Backfill may race a manual open or an edit. Only insert bodies still missing in this transaction.
    func insertMissingPage(_ snapshots: [NoteRemoteSnapshot]) async throws -> [OfflineNote] {
        let scope = scope
        return try await transaction { context in
            let reserved = try Self.reservedCreateIDs(scope: scope, in: context)
            let candidates = reserved.isEmpty ? snapshots : snapshots.filter { !reserved.contains($0.assetID) }
            guard !candidates.isEmpty else { return [] }

            // Fetch only matching identities. Keep duplicate rows visible so corruption still fails closed.
            let request = NSFetchRequest<NSDictionary>(entityName: "LocalNote")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["serverAssetID"]
            request.predicate = NSPredicate(format: "serverAssetID IN %@", candidates.map(\.assetID) as NSArray)
            // SQLite matches exact identifier bytes. Swift String also equates Unicode variants.
            var known = Set<Data>()
            for row in try context.fetch(request) {
                guard let id = row["serverAssetID"] as? String, known.insert(Data(id.utf8)).inserted else {
                    throw NoteLocalStoreError.corruptRecord
                }
            }
            return try candidates.compactMap { snapshot in
                guard !snapshot.assetID.isEmpty, !snapshot.syncToken.isEmpty else {
                    throw NoteLocalStoreError.invalidIdentity
                }
                guard known.insert(Data(snapshot.assetID.utf8)).inserted else { return nil }
                // Each local ID is fresh. The unique constraint and error merge policy reject collisions.
                let note = Self.newRemoteNote(from: snapshot)
                let row = NSEntityDescription.insertNewObject(forEntityName: "LocalNote", into: context)
                try Self.write(note, scope: scope, to: row)
                return note
            }
        }
    }

    private static func applyRemote(_ snapshot: NoteRemoteSnapshot, localID: String?, expectedGeneration: Int64?,
                                    scope: NoteStoreScope, in context: NSManagedObjectContext) throws -> OfflineNote? {
        guard !snapshot.assetID.isEmpty, !snapshot.syncToken.isEmpty else { throw NoteLocalStoreError.invalidIdentity }
        var note: OfflineNote
        if let localID {
            guard let row = try Self.row(localID: localID, in: context) else { throw NoteLocalStoreError.noteNotFound }
            note = try Self.decode(row, scope: scope)
            guard note.serverAssetID == snapshot.assetID else { throw NoteLocalStoreError.invalidIdentity }
            guard note.generation == expectedGeneration, note.pendingOperation == nil, note.pendingPurge == nil else { return nil }
            // Transport/access warnings do not make an otherwise clean
            // working copy dirty. An authorized read may clear them.
            if note.hasUnacknowledgedBody || note.desiredLifecycle != note.confirmedLifecycle || note.remoteSnapshot != nil {
                if note.baseSyncToken == snapshot.syncToken {
                    if note.remoteSnapshot == nil && note.syncIssue == "remote_unavailable" {
                        // The owner-only read confirmed that this local edit still has the same base.
                        note.syncIssue = nil
                        note.generation += 1
                        try Self.write(note, scope: scope, in: context)
                    }
                    return note
                }
                note.remoteSnapshot = snapshot
                note.syncIssue = "conflict"
                note.generation += 1
                try Self.write(note, scope: scope, in: context)
                return note
            }
            note.bodyRevision += 1
            note.generation += 1
            applyFields(from: snapshot, to: &note)
        } else {
            guard expectedGeneration == nil else { throw NoteLocalStoreError.staleGeneration }
            // A second manifest/detail request cannot insert another copy of the same remote note.
            guard try Self.row(key: "serverAssetID", value: snapshot.assetID, in: context) == nil else { return nil }
            note = newRemoteNote(from: snapshot)
        }
        try Self.write(note, scope: scope, in: context)
        return note
    }

    private static func newRemoteNote(from snapshot: NoteRemoteSnapshot) -> OfflineNote {
        var note = OfflineNote(localID: UUID().uuidString, body: snapshot.body, now: snapshot.createdAt ?? Date())
        applyFields(from: snapshot, to: &note)
        return note
    }

    private static func applyFields(from snapshot: NoteRemoteSnapshot, to note: inout OfflineNote) {
        note.serverAssetID = snapshot.assetID
        note.body = snapshot.body
        note.acknowledgedBodyRevision = note.bodyRevision
        note.baseSyncToken = snapshot.syncToken
        note.desiredLifecycle = snapshot.lifecycle
        note.confirmedLifecycle = snapshot.lifecycle
        note.isPublic = snapshot.isPublic
        note.editorAtmosphere = snapshot.editorAtmosphere
        note.acceptBackground(ref: snapshot.backgroundMediaRef, revision: snapshot.backgroundRevision)
        note.isPinned = snapshot.isPinned ?? note.isPinned
        note.rate = snapshot.rate ?? note.rate
        note.updatedAt = snapshot.updatedAt ?? note.updatedAt
        note.remoteSnapshot = nil
        note.syncIssue = nil
    }
}
