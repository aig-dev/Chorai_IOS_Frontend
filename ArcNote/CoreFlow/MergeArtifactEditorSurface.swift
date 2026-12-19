import CoreFlow
import SwiftUI

@MainActor
struct MergeArtifactEditorSurface: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var controller: MergeArtifactDraftController
    let onBack: () -> Void

    @FocusState private var isTagInputFocused: Bool
    @State private var showingImageRevision = false
    @State private var restingViewportSlots: [RestingViewportSlot] = []
    @State private var viewportWidthsNeedingStableObservation: [CGFloat] = []
    @State private var restingViewportObservationGeneration = 0

    private struct RestingViewportSlot {
        let width: CGFloat
        let height: CGFloat
    }

    private enum ScrollTarget: Hashable {
        case editor
    }

    private static let restingViewportWidthTolerance: CGFloat = 1
    private static let maximumRestingViewportSlotCount = 2
    private static let restingViewportSettleNanoseconds: UInt64 = 500_000_000

    private let shape = RoundedRectangle(
        cornerRadius: 28,
        style: .continuous
    )

    var body: some View {
        GeometryReader { geometry in
            let viewportHeight = geometry.size.height
            let restingViewportHeight = restingViewportHeight(
                for: geometry.size
            )
            let layoutViewportHeight = controller.bodyModel.isBodyFocused
                ? restingViewportHeight
                : viewportHeight
            let surfaceVerticalInset: CGFloat = 0
            let surfaceHeight = max(
                0,
                layoutViewportHeight - surfaceVerticalInset
            )
            let actionAreaHeight: CGFloat = 78
            VStack(spacing: 0) {
                backAction
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 18) {
                            if controller.store.recoveredOriginalImage {
                                Label("Original image recovered", systemImage: "checkmark.circle")
                                    .font(.subheadline)
                                    .accessibilityIdentifier("merge.image.recovered")
                            }
                            Text("A new thought, ready for your voice.")
                                .font(.system(.title2, design: .serif))
                            Text("Review the body and tags before keeping this insight.")
                                .font(.subheadline)
                                .foregroundStyle(ChoraiTheme.secondaryInk)
                            HStack {
                                syncState
                                Spacer(minLength: 8)
                                if controller.store.artifact?.revisableMainImage != nil {
                                    Button("Revise main image") {
                                        Task { showingImageRevision = await controller.prepareImageRevision() }
                                    }
                                    .font(.subheadline.weight(.medium))
                                    .frame(minHeight: 44)
                                    .disabled(!controller.canAccept)
                                    .accessibilityIdentifier("merge.image.revise")
                                }
                                levelPill
                            }

                            editor(
                                height: editorHeight(in: restingViewportHeight)
                            )
                            .id(ScrollTarget.editor)

                            tagRow

                            if let artifact = controller.store.artifact {
                                let sources = controller.store.selectedSources
                                let images = artifact.sourceImages(for: sources)
                                if !images.isEmpty {
                                    MergeSourceOrder(sources: sources, images: images)
                                }
                            }

                            if controller.isConflict {
                                conflictActions
                                    .padding(.top, 4)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, 10)
                        .padding(.bottom, 24)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: controller.bodyModel.isBodyFocused) {
                        isFocused in
                        guard isFocused,
                              geometry.size.width > geometry.size.height else {
                            return
                        }
                        Task { @MainActor in
                            await Task.yield()
                            guard controller.bodyModel.isBodyFocused else {
                                return
                            }
                            proxy.scrollTo(ScrollTarget.editor, anchor: .top)
                        }
                    }
                }
                .frame(height: max(0, surfaceHeight - actionAreaHeight - 62))

                mutationActions
                    .padding(.horizontal, 22)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                    .frame(height: actionAreaHeight, alignment: .top)
                    .background(.regularMaterial)
            }
            .frame(
                width: min(geometry.size.width, 680),
                height: surfaceHeight,
                alignment: .top
            )
            .background { ChoraiBackground() }
            .frame(
                maxWidth: .infinity,
                alignment: .center
            )
            .frame(height: layoutViewportHeight, alignment: .top)
            .onAppear {
                seedInitialRestingViewport(geometry.size)
            }
            .onChange(of: geometry.size) { size in
                observeRestingViewport(size)
            }
            .onChange(of: controller.bodyModel.isBodyFocused) { _ in
                observeRestingViewport(geometry.size)
            }
            .onChange(of: isTagInputFocused) { _ in
                observeRestingViewport(geometry.size)
            }
            .onDisappear {
                restingViewportObservationGeneration += 1
            }
        }
        .foregroundStyle(ChoraiTheme.ink)
        .ignoresSafeArea(.keyboard)
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Merge artifact")
                .accessibilityIdentifier("screen.merge.artifact")
        }
        .sheet(isPresented: $showingImageRevision) {
            MergeImageRevisionSheet(controller: controller)
        }
        .confirmationDialog(
            "Discard Merge?",
            isPresented: $controller.isDiscardConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                controller.discard()
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("This removes only this Merge task and its draft.")
        }
    }

    private func editorHeight(in viewportHeight: CGFloat) -> CGFloat {
        min(560, max(260, viewportHeight - 310))
    }

    private func restingViewportHeight(for currentSize: CGSize) -> CGFloat {
        restingViewportSlot(for: currentSize.width)?.height
            ?? currentSize.height
    }

    private func seedInitialRestingViewport(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        guard !isEditorInputFocused else {
            markViewportWidthAsNeedingStableObservation(size.width)
            observeRestingViewport(size)
            return
        }
        recordRestingViewportSlotIfNeeded(size)
    }

    private func observeRestingViewport(_ size: CGSize) {
        restingViewportObservationGeneration += 1
        let generation = restingViewportObservationGeneration
        guard size.width > 0, size.height > 0,
              restingViewportSlot(for: size.width) == nil else { return }

        if isEditorInputFocused {
            markViewportWidthAsNeedingStableObservation(size.width)
            return
        }

        guard viewportWidthNeedsStableObservation(size.width) else {
            recordRestingViewportSlotIfNeeded(size)
            return
        }

        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: Self.restingViewportSettleNanoseconds
            )
            guard generation == restingViewportObservationGeneration,
                  !isEditorInputFocused else { return }
            recordRestingViewportSlotIfNeeded(size)
        }
    }

    private func recordRestingViewportSlotIfNeeded(_ size: CGSize) {
        guard restingViewportSlot(for: size.width) == nil,
              restingViewportSlots.count
                < Self.maximumRestingViewportSlotCount else { return }
        restingViewportSlots.append(
            RestingViewportSlot(width: size.width, height: size.height)
        )
        viewportWidthsNeedingStableObservation.removeAll {
            abs($0 - size.width) <= Self.restingViewportWidthTolerance
        }
    }

    private func restingViewportSlot(
        for width: CGFloat
    ) -> RestingViewportSlot? {
        restingViewportSlots.first {
            abs($0.width - width)
                <= Self.restingViewportWidthTolerance
        }
    }

    private var isEditorInputFocused: Bool {
        controller.bodyModel.isBodyFocused || isTagInputFocused
    }

    private func markViewportWidthAsNeedingStableObservation(
        _ width: CGFloat
    ) {
        guard !viewportWidthNeedsStableObservation(width),
              viewportWidthsNeedingStableObservation.count
                < Self.maximumRestingViewportSlotCount else { return }
        viewportWidthsNeedingStableObservation.append(width)
    }

    private func viewportWidthNeedsStableObservation(
        _ width: CGFloat
    ) -> Bool {
        viewportWidthsNeedingStableObservation.contains {
            abs($0 - width) <= Self.restingViewportWidthTolerance
        }
    }

    private var backAction: some View {
        HStack {
            Button {
                controller.back(onMinimize: onBack)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .accessibilityHint("Minimizes this Merge without discarding edits")
            .accessibilityIdentifier("merge.artifact.back")
            .disabled(!controller.canBack)
            .choraiGlassSurface(cornerRadius: 22)

            Spacer()

            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
        .overlay {
            Text("New Insight")
                .font(.headline)
                .foregroundStyle(.primary)
                .allowsHitTesting(false)
        }
    }

    private var levelPill: some View {
        ChoraiLevelBadge(
            rate: controller.store.artifactDraft?.rate
                ?? controller.store.artifact?.presentation.rate,
            compact: true
        )
            .accessibilityLabel(controller.levelStyle.label)
            .accessibilityIdentifier("merge.artifact.level")
    }

    private func editor(height: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                if controller.isPreparingProjection {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                BlockNoteCardEditor(
                    model: controller.bodyModel,
                    minimumHeight: 180,
                    fontScale: 1
                )
                }

                if !controller.unresolvedMediaReferences.isEmpty {
                    Label(
                        "Attachment preserved. A secure preview isn’t available yet.",
                        systemImage: "photo.badge.exclamationmark"
                    )
                    .font(.footnote)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ChoraiTheme.raisedSurface)
                    .clipShape(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onChanged { value in
                guard controller.bodyModel.isBodyFocused,
                      abs(value.translation.height) >= 24,
                      abs(value.translation.height)
                        > abs(value.translation.width) else {
                    return
                }
                controller.bodyModel.dismissKeyboard()
            }
        )
        .frame(height: height, alignment: .top)
        .background {
            CardLevelMaterial(style: controller.levelStyle, shape: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(ChoraiTheme.ink.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(
            controller.canEdit
                ? (controller.bodyModel.isBodyFocused ? "Editing" : "Preview")
                : "Locked"
        )
        .accessibilityIdentifier("merge.artifact.editor")
        .allowsHitTesting(controller.canEdit)
    }

    private var tagRow: some View {
        CardEditorTagRow(
            tags: controller.tags,
            isEditable: controller.canEdit,
            isAddingTag: controller.isAddingTag,
            prefersKeyboardTagAction: false,
            tagInput: $controller.tagInput,
            isTagInputFocused: $isTagInputFocused,
            semantics: CardEditorTagSemantics(
                tagIdentifierPrefix: "merge.artifact.tag.",
                addTagIdentifier: "merge.artifact.add-tag",
                inputIdentifier: "merge.artifact.tag-input"
            ),
            onBeginTag: controller.beginTag,
            onCompleteTag: controller.completeTag,
            onInteraction: controller.completeTag,
            onRemove: controller.removeTag
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("merge.artifact.tags")
    }

    private var syncState: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if controller.store.artifactDraftSyncState == .saving
                    || controller.isPreparingAccept
                    || controller.isRetryingArtifactDraft {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChoraiTheme.accent)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: syncSymbol)
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }

                Text(controller.syncMessage)
                    .font(.footnote.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(controller.syncMessage)
            .accessibilityIdentifier("merge.artifact.sync-state")

            if controller.canRetryArtifactDraft {
                Button("Retry") {
                    controller.retryArtifactDraft()
                }
                .buttonStyle(.plain)
                .font(.footnote.weight(.semibold))
                .frame(minWidth: 64, minHeight: 44)
                .background(ChoraiTheme.ink.opacity(0.12))
                .clipShape(Capsule(style: .continuous))
                .accessibilityHint("Retries the same saved Merge draft")
                .accessibilityIdentifier("merge.artifact.retry-sync")
            }
        }
        .foregroundStyle(syncColor)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var syncSymbol: String {
        if controller.isConflict {
            return "arrow.triangle.2.circlepath"
        }
        if controller.validationMessage != nil
            || controller.store.artifactActionError != nil {
            return "exclamationmark.triangle"
        }
        switch controller.store.artifactDraftSyncState {
        case .clean:
            return "checkmark.circle"
        case .dirty:
            return "clock"
        case .saving:
            return "arrow.triangle.2.circlepath"
        case .unsynced(.offline):
            return "wifi.slash"
        case .unsynced:
            return "exclamationmark.icloud"
        case .conflict:
            return "arrow.triangle.2.circlepath"
        }
    }

    private var syncColor: Color {
        if controller.isConflict
            || controller.validationMessage != nil
            || controller.store.artifactActionError != nil {
            return ChoraiTheme.gold
        }
        return ChoraiTheme.secondaryInk
    }

    private var conflictActions: some View {
        HStack(spacing: 10) {
            Button("Reload server version") {
                controller.resolveConflict(.reloadServer)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(ChoraiTheme.ink.opacity(0.10))
            .clipShape(Capsule(style: .continuous))

            Button("Keep my version") {
                controller.resolveConflict(.keepMine)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(ChoraiTheme.ink.opacity(0.16))
            .clipShape(Capsule(style: .continuous))
        }
        .font(.footnote.weight(.semibold))
        .accessibilityElement(children: .contain)
    }

    private var mutationActions: some View {
        HStack(spacing: 12) {
            MergeArtifactMutationButton(
                title: controller.store.phase == .cancelling
                    ? "Discarding…"
                    : "Discard",
                systemImage: "xmark",
                isFilled: false,
                isBusy: controller.store.phase == .cancelling,
                isEnabled: controller.canDiscard,
                identifier: "merge.artifact.discard"
            ) {
                controller.requestDiscardConfirmation()
            }

            MergeArtifactMutationButton(
                title: controller.store.phase == .committing
                    || controller.isPreparingAccept
                    ? "Accepting…"
                    : "Accept",
                systemImage: "checkmark",
                isFilled: true,
                isBusy: controller.store.phase == .committing
                    || controller.isPreparingAccept,
                isEnabled: controller.canAccept,
                identifier: "merge.artifact.accept"
            ) {
                controller.accept()
            }
        }
    }
}

private struct MergeImageRevisionSheet: View {
    @ObservedObject var controller: MergeArtifactDraftController
    @StateObject private var consent = AIConsentFlow()
    @Environment(\.dismiss) private var dismiss
    @State private var instruction = ""
    @State private var original: UIImage?
    @State private var preview: (candidate: MergeImageCandidate, image: UIImage)?
    @State private var operation: Task<Void, Never>?
    @State private var busy = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let original {
                        comparisonImage(original, title: "Current image", id: "merge.image.original")
                    } else if failure == nil {
                        ProgressView("Opening image…")
                    }
                    if let preview {
                        comparisonImage(preview.image, title: "Proposed image", id: "merge.image.proposed")
                    } else {
                        Text("Describe one change. Your writing and tags will stay the same.")
                            .font(.subheadline)
                        TextField("For example, bring the leaf into focus", text: $instruction, axis: .vertical)
                            .lineLimit(2...5)
                            .focused($focused)
                            .textFieldStyle(.roundedBorder)
                            .disabled(busy || failure != nil)
                            .accessibilityIdentifier("merge.image.instruction")
                        if !validInstruction && !instruction.isEmpty {
                            Text("Use one line with 1–240 characters.").font(.footnote)
                        }
                    }
                    if let failure {
                        Text(failure).font(.subheadline)
                            .accessibilityIdentifier("merge.image.failure")
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                if busy {
                    ProgressView(preview == nil ? "Checking image…" : "Updating image…").padding()
                } else if failure == nil {
                    Button(preview == nil ? "Generate one preview" : "Use this image") {
                        focused = false
                        if let preview { accept(preview.candidate) } else { requestPreview() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ChoraiTheme.accent)
                    .foregroundStyle(ChoraiTheme.onAccent)
                    .controlSize(.large)
                    .accessibilityIdentifier(preview == nil ? "merge.image.preview" : "merge.image.accept")
                    .disabled(original == nil || !validInstruction)
                    .padding()
                }
            }
            .navigationTitle("Revise main image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(preview == nil || failure != nil ? "Cancel" : "Keep original") { dismiss() }
                        .disabled(busy && preview != nil)
                        .accessibilityIdentifier("merge.image.discard")
                }
            }
        }
        .interactiveDismissDisabled(busy && preview != nil)
        .aiProcessingSheet(consent)
        .task {
            do {
                let bytes = try await controller.currentMainImage()
                original = try await decode(bytes)
            } catch { failure = "Couldn’t open the current image. Your draft is unchanged." }
        }
        .onDisappear {
            operation?.cancel()
            consent.cancel()
        }
    }

    private var validInstruction: Bool {
        MergeMainImageRequest.validatedInstruction(instruction) != nil
    }

    private func comparisonImage(_ image: UIImage, title: String, id: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption.weight(.semibold))
            Image(uiImage: image).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 230)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
    }

    private func decode(_ bytes: Data) async throws -> UIImage {
        let decoded = await Task.detached(priority: .userInitiated) { UIImage(data: bytes)?.preparingForDisplay() }.value
        try Task.checkCancellation()
        guard let decoded else { throw CoreMergeError.decoding }
        return decoded
    }

    private func requestPreview() {
        guard !busy, preview == nil, validInstruction else { return }
        busy = true
        let text = instruction
        operation = Task {
            await consent.request { allowed in
                guard allowed, instruction == text else { busy = false; return }
                operation = Task {
                    defer { busy = false }
                    do {
                        let candidate = try await controller.store.previewMainImage(instruction: text)
                        preview = (candidate, try await decode(candidate.image))
                    } catch {
                        failure = message(error, accepting: false)
                    }
                }
            }
        }
    }

    private func accept(_ candidate: MergeImageCandidate) {
        guard !busy else { return }
        busy = true
        operation = Task {
            defer { busy = false }
            do {
                try await controller.store.acceptMainImage(candidate)
                dismiss()
            } catch {
                failure = message(error, accepting: true)
            }
        }
    }

    private func message(_ error: Error, accepting: Bool) -> String {
        switch error as? CoreMergeError {
        case .conflict:
            return "This draft changed. Reopen the Merge to check the latest version."
        case .forbidden, .unauthorized:
            return "AI permission changed. Your writing is still here."
        default:
            return accepting ? "Couldn’t confirm the update. Reopen this Merge before editing."
                             : "Couldn’t confirm a preview. Your draft is unchanged."
        }
    }
}

private struct MergeArtifactMutationButton: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let systemImage: String
    let isFilled: Bool
    let isBusy: Bool
    let isEnabled: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isFilled ? ChoraiTheme.onAccent : ChoraiTheme.accent)
                } else if !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .semibold))
                }

                Text(title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(isFilled && (isEnabled || isBusy) ? ChoraiTheme.onAccent : ChoraiTheme.ink.opacity(isEnabled || isBusy ? 0.96 : 0.42))
            .frame(maxWidth: .infinity, minHeight: 52)
            .background {
                Capsule(style: .continuous)
                    .fill(
                        isFilled
                            ? (isEnabled || isBusy ? ChoraiTheme.accent : ChoraiTheme.raisedSurface)
                            : ChoraiTheme.raisedSurface
                    )
                    .overlay {
                        Capsule(style: .continuous)
                            .stroke(
                                ChoraiTheme.ink.opacity(isEnabled ? 0.28 : 0.12),
                                lineWidth: 1
                            )
                    }
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}
