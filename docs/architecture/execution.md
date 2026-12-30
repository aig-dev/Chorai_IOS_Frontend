# iOS execution boundaries

## Local background images

Reading and staging a background use the same asynchronous reader. The main actor coordinates the UI. The note store actor checks the command identity and reads the file. Tests can still delay either read to reproduce replacement and cancellation races.

## Recovering a create when the reply is lost

A pending CREATE can appear in the owner's recent page, manifest or detail before its retry is due. While that request is frozen, imports reserve just the corresponding Go CreateAsset v1 ID for this actor. The store checks this in the insert transaction, including during a manual open. Only the original response or its idempotent replay can bind the local row. A matching body, expected ID or owner read cannot acknowledge the request. Unrelated entries with identical text remain independent.

When the manifest already has a newer version, the coordinator reads it under the local generation check before sending any later changes. A clean draft advances. A changed draft keeps both versions through the existing conflict path. If the read fails, the accepted create remains committed. This path creates no new local schema or server endpoint and never consolidates existing edited rows by guessing.

The isolated API run checks the Go identity with the actual create receipts. Update the reservation test vector and re-run this test if the backend changes its v1 identity. Tests reopen the persistent store before the retry deadline and require the ordinary timer to deliver the original bytes. They cover reads by page and by detail, attachment and body response loss, and a second writer during recovery.

## Protocol 3 and existing Web notes

The protocol 3 client accepts inline tables, mind maps and canvas blocks. It preserves untouched graph and scene strings, keeps downloaded media bound to the note and leaves external tool references or unknown formats on the device. The editor and server validate document grammar. The server also checks current ownership and the version read by the client. The older text-only protocol still holds these drafts. A later protocol 3 manifest lets the coordinator retry an eligible draft previously blocked as unsupported.

The table uses the keyboard bar for row actions. Outline and diagram share one graph. Only validated topic edits enter the body. Switching views, an unfinished new row or a reparse with identical JSON and fallback text keeps the last revision. The native scroll view reveals the active topic above the keyboard.

In an ordinary note, full-screen canvas uses the same WKWebView and the existing document channel. Its main frame can request open, close and one selection from the native photo picker. The picker never accepts a file or note identifier from JavaScript. The app checks the active scope, prepares a JPEG off the main actor and retains it with the current note. An editable canvas can move an object, insert a photo or replace one in place. Closing the surface or tearing down the editor cancels a pending selection.

An offline canvas may reference a retained local upload UUID. Only a matching attachment and preview URL authorize that binding. The ordinary Web reader and the server never accept this local representation. Synchronization resolves the reference before freezing the request. Conflict copies retain the photo under a new upload identity. Canvas and inline images share the twelve occurrence budget. Untouched strokes, links, positions, manual layout and viewport travel with the note.

Set `CHORAI_EDITOR_HANDOFF=1` on the isolated API command below with the adjacent Web dependencies installed. The additional hosted test verifies actual canvas image decoding, mind map SVG and table content in the bundled WKWebView. It edits the outline, table, canvas and surrounding text, adds and replaces synthetic photos and waits for a synchronized local record. Separate Web processes create and reopen that note. The runner requires both receipts.

## Sign in with Apple and account recovery

Apple sign-in sends the authorization code with the identity token only in the POST body. Credential exchanges omit cookies and unrelated bearer tokens, refuse redirects and disable caching. The Apple user identifier stays with the bearer in the same device-only Keychain item. On launch, foreground and [revocation notification](https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidprovider/credentialrevokednotification), the app checks the current credential state. A confirmed revocation or missing credential clears that login and its offline access immediately. The server logout is best effort. A lookup error or a late answer after a session change cannot retire another login.

When requesting account deletion, the Apple code is held in memory between verification and explicit confirmation. Reset discards it. Status, restoration and lost-response recovery omit it. The server requests revocation after the recovery period if it has usable material. The receipt links to [Apple Account settings](https://support.apple.com/102571) for the manual fallback.

## Isolated API acceptance

The [local runner](../../scripts/check-local-api.sh) is invoked by the Go server’s opt-in `TestPrivateBetaIOSRoundTrip`. It requires a dedicated simulator UUID supplied in `IOS_DEVICE`, a loopback test database, two disposable versioned object buckets and the adjacent Go and iOS checkouts. Set `IOS_DERIVED_DATA` to a dedicated build directory if needed. From `Chorai_Go/chorai-go` with the fixtures configured, run `go test -race -count=1 -tags=chorai_ios -timeout=30m -v ./cmd/server -run '^TestPrivateBetaIOSRoundTrip$'`. Verify that this test ran and the runner counted all seven CoreFlow and two hosted account tests.

Set `CHORAI_IOS_RESTART=1` for a dedicated iOS 26 simulator. This adds a UI test on the normal Library route. Only the speech source is simulated. The debug simulator uses fixed speech events, holds the first authenticated create response after the database commit and terminates the app. On relaunch the session must restore from the Keychain, the original local row must open, and both requests must have identical bytes and the same key. Go checks for a single private note and one document version. With `CHORAI_EDITOR_HANDOFF=1`, Web finds the same note and edits its paragraph once. The database must then contain exactly two versions for that note. No speech assets, microphone or production services are needed for this check.

The Go fixture issues a private invitation and a local email verification code. It does not deliver mail. The signup test uses the native account and notification clients with synthetic device bytes. The phone account exercises deletion, refused login, explicit recovery and logout. Neither test sends an alert. Only temporary files contain the synthetic account inputs. The Swift synchronization tests use a run-specific temporary directory for stores and receipts.

## Inbox actions

The collapsed filter keeps its selected appearance and reports the current choice and expansion state to VoiceOver. An empty Unread list says **No unread notifications** once paging and read operations finish. **Show all** restores the unfiltered history in place.

[The inbox](../../ArcNote/NotificationView.swift) refreshes from the current account on return. [The store](../../Packages/CoreFlow/Sources/CoreFlow/NotificationInboxStore.swift) allows one read or page request at a time and restores the exact unread count on a failed row action. A successful read may open its destination once. **Unread** follows older pages when the server still counts unread rows. A repeated page without new IDs stops pagination.

**Read All** writes one server snapshot and then refreshes the loaded pages. A lost reply may mean the write succeeded. A generic retry only reads the inbox. Only a new tap on **Read All** may include newer arrivals.

[The adapter](../../ArcNote/CoreFlow/NetworkNotificationService.swift) ignores internal payload references. Follow targets must match the source actor. Likes and comments may open a structured asset ID. Other targets stay in the notification detail.

## Optional device notifications

Settings shows one Push notifications switch. [DeviceAlerts](../../Packages/CoreFlow/Sources/CoreFlow/DeviceAlerts.swift) asks for system permission only after opt-in, then requests a fresh token from iOS. It keeps the environment and account preference and the server registration ID. Tokens are never written to defaults or shown in the UI. Token updates run serially with the verified session. A permission change or explicit opt-out stops local registration. If disconnecting fails, a new verified activation retries the saved receipt. Signing out clears the preference and attempts to unregister with the previous session. Go also rejects delivery to a revoked, expired or replaced session.

[The app delegate](../../ArcNote/DeviceNotifications.swift) opens the inbox for the currently authorized user. It ignores destinations supplied by a payload. The inbox remains available when alerts are disabled. The regular and Production debug builds use APNs development signing. Release uses production signing. Use matching signed entitlements, gateway and topic for physical device tests. Never register a development token with a production gateway during testing.

For the isolated simulator journey set `TEST_RUNNER_CHORAI_UI_TEST_SIMCTL_PUSH=1` on the ArcNoteUITests scheme and run `testDeviceAlertsSimulatorDeliveryAndTap`. Once the test waits for `alerts.fixture.received`, pipe the following JSON to `xcrun simctl push "$IOS_DEVICE" com.michen.arcnote -` on the dedicated simulator.

```json
{"aps":{"alert":{"title":"Chorai","body":"Chorai simulator reminder"}},"url":"https://ignored.invalid/","target_id":"Ignored destination"}
```

This exercises the actual system banner and tap with the Debug fixture. The OS gateway, signing profile and a physical device still require deployment checks.

## Simulator signing and reader selection

The three generic simulator builds run without signing. Installed test hosts use Xcode’s simulator signature so the tests can store their synthetic login in the Keychain across a relaunch. The read-only editor sets a zero-width selection outline explicitly. The editable selection remains four pixels wide.

## Account entry

Signup, account settings and the preview read the website policy links from `ChoraiWebDestination`. The embedded browser does not log the full destination. The API example uses `APIConfiguration` for its read endpoint and copies only that URL when requested.

Both checked-in configurations set `CHORAI_ACCESS_MODE = private_beta`. Verify the `ChoraiAccessMode` and `ChoraiAPIEnvironment` values in the built application before signing. A release owner can explicitly override the signup mode at build time. Missing, unknown and `private_beta` values keep the invitation screen. Only `open` and `public_beta` go straight to the existing signup form, omit any stored product code and leave referral rewards separate. Both welcome and returning users reach the same destination. The API checks the current product policy inside registration. A build setting cannot grant access or bypass the signed-in access gate.

## Merge images

2026-12-15. The [Merge image acceptance record](../qa/2026-12-15-merge-images.md)
covers simulator and Web handoff on a controlled API. Production still rejects
new image inputs by default. No client flag bypasses that decision.

[MergeSessionStore](../../Packages/CoreFlow/Sources/CoreFlow/MergeSessionStore.swift)
keeps the opening NOTE selected while the user moves a subject to the front.
The ordered request survives loss of the original outcome. The
[selection and task UI](../../ArcNote/CoreFlow/MergeLifecycleViews.swift)
distinguishes an image under analysis, an unconfirmed paid result and a
permission stop. A missing status read during receipt recovery cannot turn
into a replacement generation. The existing snapshot can retain the validated
source and unit locator for failed analysis.

[NoteReaderMedia](../../ArcNote/HTMLWebView.swift) maps editor-only locators
to the current actor’s job media. Switching sessions or documents retires the
mapping. The [artifact editor](../../ArcNote/CoreFlow/MergeArtifactEditorSurface.swift)
captures pending input and flushes changes before a deliberate main image
revision. A candidate stays in the sheet until dismissed or accepted. Acceptance
reuses its revision, instruction and key, checks the server readback and
adopts only a change to the first media reference. Ordinary NOTE editing
and committed downloads keep their existing ownership.

## Sources and explicit private notes in chat

A complete server message may contain successful note.get or note.search reads. Only the addressed owner sees current source previews. Version comparisons use asset versions. A missing, unowned or trashed note stays unavailable. Opening does a fresh owner-only sync read before entering the existing editor. A conflicting local edit stays recoverable.

Long-press the message text to save your own text or an eligible delivered reply. The request contains only the conversation and message path. Repeating it after a lost acknowledgement uses the same server identity. A verified receipt or the owner's current history supplies Open saved note. Chat retirement and account changes discard in-flight previews and decisions.

## Account AI decisions and conversation history

2026-12-15. Settings → AI processing, new Chora sends, Spark triggers and text
Merge creation share [AIConsentFlow](../../ArcNote/AIConsent.swift). Each action
checks the signed-in account online. A positive decision must be effective,
confirmed and match the complete current disclosure. Enable and Continue are
separate actions. Cancellation, pending confirmation and failed checks preserve
the input. Settings can withdraw an existing choice even when the new notice
is unavailable. A missing change receipt leaves only the original change ID,
revision, digest and choice under the API origin and actor. An explicit retry
uses these values. A conflicting update requires another choice. Refresh never
submits content. Human messages and ordinary notes remain available with AI off.

The live Spark store asks before recording a new execution, including deeper
steps. The live Merge store checks before creating a job or a replacement.
Unconfirmed creates and Spark triggers wait for an explicit retry after restart,
using their original identity. Confirmed activity, job and artifact reads remain
available. Account recovery requires fresh authentication and a separate restore
decision. Restoring leaves AI off.

In an individual chat, Clear for me freezes the last visible message ID on
confirmation. [ChatDetailManager](../../ArcNote/Models/ChatModels.swift) stores
the pending UUID and message boundary by API origin, actor and conversation.
Retry repeats this command even after a new message arrives. An anchor conflict
reloads history and needs a new confirmation. A verified receipt or an owner
history.cleared event invalidates old list and message reads, note hydration and
reply indicators before the app requests the current history. The remaining
messages, including a new round after an earlier operation, come from the server.
Hide on This Device still uses the separate device cutoff. No step erases the
other participant’s copy or promises physical removal.

The [verification record](../qa/2026-12-15-account-ai-chat.md) records the original
late-page failure, controlled tests, cross-device operations and rollback limits.

2026-12-14: Merge preserves public job recovery codes through the real network adapter and the existing actor-scoped snapshot. An unconfirmed original result stays on the original job; processing denial persists as stopped and cannot become replacement generation. Task actions, lifecycle copy and CoreFlow guards share that boundary. [Bounded recovery qualification](../qa/2026-12-14-merge-client-recovery.md) covers 154 CoreFlow, 32 hosted and four UI tests plus Debug/Debug-Production/Release builds; provider receipt and complete source-authority closure remain separate.

2026-12-02: new image-input Merge requests receive a specific rejection. Only the matching pending creation is discarded; a rejected replacement restores its already confirmed task. Fresh selections can return to choosing notes or leave. Unknown responses retain their original request. See the [bounded first-release gate](../qa/2026-12-02-merge-image-admission.md); ordinary note image editing and text Merge remain available.

2026-11-29: ordinary notes keep their stored image URLs and missing defaults when the editor only prepares a display. Existing cards always use the standard projection so caption, width and replacement edits survive sparse envelopes; dedicated Merge drafts retain their explicit restricted profile. The [bounded image-edit regression](../qa/2026-11-29-image-edit-projection.md) passed 81 editor tests, 120 selected CoreFlow checks, five UI flows and both simulator builds. The previously archived device candidate predates this correction.

2026-11-29: signup requests focus after its native page appearance instead of a fixed delay, keeping Continue above the keyboard after Change email or Back. The auth fixture uses the production welcome navigation; obsolete signup referral fixtures are retired while authenticated referral recovery remains covered. The current [bounded account-entry gate](../qa/2026-11-29-auth-fixture-gate.md) passed 54 package/source checks and 21 UI cases.

The device Release archive now uses exact product commit `2670b00`, including the signup return correction. Production routing, iOS 16, all 13 privacy manifests, matching dSYM and the 84-file ZIP/restore have been verified. It remains unsigned and undistributed; see the [current qualification boundary](../qa/2026-11-29-auth-device-candidate.md).

2026-11-27: the shared editor enforces the first-release representation boundary before transactions commit and preserves unsupported documents as read-only. See the [implementation and qualification boundary](../qa/2026-11-27-first-release-editor.md). The [same-note ordinary-account cross-client flow](../qa/2026-11-27-cross-client-note.md) is qualified; remaining R3 and Merge conditions stay open.

UI state owners remain on MainActor. Expensive pure transformations run outside MainActor and return values that the owner validates before applying. This incrementally implements the [approved design](../superpowers/specs/2026-11-19-ios-execution-boundaries-design.md); the [plan](../superpowers/plans/2026-11-19-ios-execution-boundaries.md) tracks remaining work.

The background action sheet reconciles each fresh owner observation into the mounted editor before opening the system picker, retaining any staged choice. Dismissing the picker keeps that observed background. If another writer already removed it, Remove settles locally and cancels only a pending command; it does not issue a replacement write.

## Eight rules for new features

1. Keep SwiftUI rendering, navigation, authorization decisions and published state on MainActor. `Task {}` created there does not by itself move synchronous work off MainActor.
2. Pass immutable input snapshots into a module-owned worker. Never send a view, mutable store or live authentication object into a compute closure.
3. Put CPU-intensive parsing, encoding and validation on an explicit non-main executor. Bound actual running synchronous work; cancellation does not free a slot until that work returns.
4. Check identity before starting and before publishing. Include account/environment scope and data revision where ownership or freshness depends on them. Cancellation alone is insufficient.
5. Reuse the existing module reader/cache. Share identical in-flight reads, retain only bounded display data and invalidate on session/card changes. A display cache does not authorize writes or replace confirmed reads.
6. Preserve accepted editor events in order. An editor close or account transition must drain accepted events and persist with the original scope before releasing its owner. This contract must exist before editor compute is moved.
7. Keep cancellation local to the operation's semantics. A canceled display consumer may discard a result; it must not silently cancel an accepted mutation or another consumer's shared read.
8. Prove the boundary with runtime tests: thread/executor, overlap limit, stale result rejection, cancellation and final-save behavior. Profile synthetic workloads and distinguish measured values from unmeasured claims.

## Card previews — implemented

`CardPreviewReader` is the application entry point. `LibraryCardPreviewCache` owns a two-operation queue, a 40-entry/4 MiB LRU and in-flight sharing. It produces preview text, image references and plain text together; view bodies only construct inputs and display prepared values.

Remote inputs retain the card hash or loaded snapshot identity and actual display content. Local inputs require an explicit `NoteStoreScope` and body revision projected from `NoteLibraryStore`; missing local identity cannot fall back to a remote read. Reader access and cache tokens are checked on both sides of the await. Distinct immutable versions keep their own readers; they cannot cancel one another. Only the latest registered version may publish into the shared cache. A canceled last consumer retires its result while an already running parse continues to occupy its queue slot.

```swift
// Stable identity for the loaded card snapshot, owned by the view.
@State private var snapshotID = UUID()

// Preserves explicit local ownership when present.
CardPreviewValue(input: card.previewInput(snapshotID: snapshotID)) { value in
    Text(value?.plainText ?? "")
}
```

For the first layout after returning, CardPreviewReader can supply an exact hit from the same bounded cache. This synchronous lookup verifies the current scope, cache token, version and display inputs. It starts no work and leaves recency unchanged. The existing asynchronous read still owns recency and any necessary parsing. Collection rows preserve the server content hash when supplied.

Production views use the shared reader. Explicit DEBUG visual-fixture roots inject an isolated reader/cache. This does not grant anonymous product access.

### Library search and sorting

The visible tabs are Curator, Library and Chat. Existing navigation identifiers stay stable. For an owned search, a connection failure, timeout, HTTP 408, 429 or 5xx on a later page leaves prior rows visible. Retry asks for the failed page of the same submitted query. A different session, changed owner or invalid result clears the rows. The UI gate exercises requests for pages 1, 2 and 2 and then a separate invalid-owner response.

Owned search uses the same authenticated pages as Web. Opening the final visible result requests the next page. Changing sort restarts the query. Retire both previews and queued results on session change. Foreground refresh uses the last submitted text. The selection sheet and collection search retain their own limits.

The manifest carries optional pin and rate values independent of body versions. Only a synchronized record with a matching generation, asset, lifecycle and token accepts a change. A confirmed loss of access hides a clean cached preview. Retain unsent edits for the existing recovery path. Sort pins first and use the server asset ID for ties between synchronized notes.

### Library Pin and Unpin

The owned-card action service resolves a Library row to its synchronized server asset before sending a Pin or Unpin request. A remote-only card uses its canonical ID directly. The local notes owner checks the actor, API origin, session generation and row mapping before dispatch and after the response. A matching server ID and requested pin state authorize the local metadata update. The action store receives the original row ID so the same menu offers the next action.

### Home row dependencies

`NotesCard` receives its own immutable card and action closures. It does not observe `HomeCardsManager`; list loading and another card's favorite state cannot independently invalidate every row. The owning list still projects changed card values, and preview authorization keeps its own subscription. Small guidance decorations independently observe their tip store, so dismissing or re-enabling a tip updates both halo and callout without a card change. DEBUG-only optional environment observers count actual body evaluations and guide visibility without retaining or logging note content.

### Local note thumbnails

`LocalNoteThumbnailReader` owns shared local image reads and prepared bitmaps. `NoteLibraryStore` issues an identity from its already-published immutable note snapshot, bound to the current account/environment, local note, body revision and owned immutable attachment preview ID. Identity resolution does not fetch and decode another whole database record before consumers can share work. Reference extraction, media binding, display-URL assembly and SHA-derived remote download IDs run on `NoteMediaReferenceWorker` with exact-body reuse (40 entries / 4 MiB); its lazy remote-reference index shares that byte budget and includes the server asset ID in its version. Local attachment binding bypasses remote hashing. Legacy URL-only content is inspected on the worker as well. An identity cannot authorize an attachment removed from the current body or a trashed note.

Identical identities and target pixel sizes share a flight. At most two whole read/verify/prepare pipelines run, and synchronous thumbnail work stays off main. Last-consumer cancellation retires its result but holds the slot until actual completion. Cached bitmaps use a 40-entry / 16 MiB LRU charged by decoded `bytesPerRow × height`; memory pressure clears retained results. Account/session retirement clears work, and body/lifecycle changes retire obsolete identities. Authorization and revision are checked before reuse and after awaiting, and view task identity includes scope, note, revision, source and reader generation.

Attachment IDs already have immutable bytes and metadata; this cache does not weaken `NoteAttachmentFiles` integrity checks. Warm bitmap reuse does not reread and hash those same immutable bytes. The two existing local source forms (media reference and preview URL) share this path. Remote canonical NOTE previews now use the scoped path described under structured public NOTE reading; other remote images retain `AsyncImage`. Requested thumbnail dimensions and existing image/loading/failure layout remain unchanged. UIKit's [thumbnail preparation API](https://developer.apple.com/documentation/uikit/uiimage/preparingthumbnail(of:)) avoids full-size decode for display; the reader bounds concurrent calls rather than starting one per appearance.

### Supplied HTML text

`HTMLTextRenderer` supplies a stable card ID and the already-owned HTML snapshot to `HTMLTextReader`. The reader reuses `LibraryCardPreviewCache`'s two-operation queue, cancellation handling and 40-entry / 4 MiB budget with `LegacyHTMLTextFormatter`; there is no new general scheduler. The formatter deliberately preserves the old case-sensitive tag replacement, entity order and whitespace behavior instead of substituting the richer Markdown preview dialect. Source equality invalidates old results, and SwiftUI displays only the result for its current request.

Chat attachments, user profiles, trash, linked notes, editor metadata and discovery paths all use this entry. Text conversion does not fetch note data or grant access: anonymous/public snapshots already supplied by a screen still render. Account/session changes retire cached and in-flight conversion tokens; the owning screen remains responsible for deciding which input it may display. Font, color, line limit and alignment stay with the renderer's caller.

Runtime cases, synthetic measurements and limitations are recorded in [render/image/text validation](../qa/2026-11-19-ios-render-image-text-validation.md).

## Verification

- [First-launch boundary checks](../qa/2026-11-21-prelaunch-boundaries.md): ordinary-account Home/profile/search and purge UI passed; 26 existing hosted tests passed with verified Thread Sanitizer instrumentation. Two older session UI expectations conflict with ordinary offline eligibility and remain failed pending fixture correction. Production composition and CI remain open.
- [Native Swift 6 boundary checks](../qa/2026-11-21-native-bridge-validation.md) cover import subscription races, security-scoped resource lifetime, off-main JPEG execution, and actor ownership.
- [Ordinary-account sync checkpoint](../qa/2026-11-21-ordinary-note-sync.md): full CoreFlow 1071 cases passed with all six actual API cases enabled and zero skips. The transient recovery case creates its own interrupted local record; it does not require a previous test run's recovery directory. Final production NOTE composition remains a separate gate.

- Run the daily local gate with `make check-concurrency-required IOS_DEVICE=<dedicated-simulator-UUID>` for App-hosted tests and the [required UI cases](../../scripts/ios-ui-gate-selectors.json). See the [first-launch checkpoint](../qa/2026-11-21-prelaunch-boundaries.md#concurrency-and-daily-gate-baselines) for validation and CI status.
- Settings, builds and simulator tests share a SwiftPM checkout directory and use the revisions in the committed `Package.resolved`. Prepare the pinned checkouts before an offline run. Revision updates are separate from acceptance testing.
- The migration command `make check-concurrency` keeps its original behavior. It reports that simulator tests were skipped when `IOS_DEVICE` is unset and uses the original six UI cases when a device is specified. See [Swift 6 migration validation](../qa/2026-11-20-swift6-migration-validation.md).
- CoreFlow: `swift test --package-path Packages/CoreFlow`.
- App-hosted tests: shared `ArcNoteTests` scheme, Local configuration, isolated network sessions.
- [Synthetic baseline and limitations](../qa/2026-11-19-ios-execution-baseline.md).
- [History](execution.history.md).

### Swift 6 adoption — all first-party targets

ArcNote, CoreFlow, BlockNoteEditor and their hosted/package/UI tests use Swift 6.
All App/test configurations (Debug, Debug-Production, Release) also retain
`SWIFT_STRICT_CONCURRENCY = complete`. The workspace requires Swift tools 6.2 or
newer for isolated destruction and isolated protocol conformances; iOS 16 and
package macOS 13 deployment floors remain unchanged. BlockNoteEditor's own
manifest retains tools 6.0; its tests depend on the tools 6.2 CoreFlow package.

Neither default MainActor isolation nor Approachable Concurrency is enabled.
Mutable UI/authentication owners and synchronous publisher-facing services belong
to MainActor. Async business adapters are checked Sendable and retain nonisolated
mapping/file work; only publisher creation and consumption enter MainActor.
Explicit workers, accepted-event draining and account/revision checks remain the
execution contract. UI environment callbacks preserve actor ownership, Sendable
captures and optional action absence. WebKit/keyboard observer cleanup uses
isolated destruction; callbacks already delivered on main retain synchronous
behavior without a new Task hop.

CoreFlow date parsing keeps the original ISO8601DateFormatter behavior inside a
private lock, also reused for App Chora/notification dates. Recent-read cache
invalidation/destruction belongs to MainActor. Core Data transaction closures
require Sendable captures while managed objects remain on their private queue.
See the [CoreFlow checkpoint](../qa/2026-11-20-swift6-coreflow-validation.md) and
[whole migration evidence](../qa/2026-11-20-swift6-migration-validation.md).

`scripts/check-concurrency.py` inspects resolved Xcode settings and package
manifests, runs its own regressions and both package suites, and builds Local,
Production and Release. It never injects language-mode or checking overrides.
`--require-simulator` requires an available iOS simulator UUID in `IOS_DEVICE`
before any build. `--ui-selectors-file PATH` accepts a nonempty JSON array of
unique `bundle/class/method` identifiers. The same identifiers select the XCTest
cases and verify that every requested case has only Passed results in the
xcresult. Simulator tests use Local. Production and Release are build checks.
The [47-case migration matrix](../qa/2026-11-20-swift6-ui-selectors.json) records
the broader migration coverage.

The required local invocation passed all ten fixture-backed UI cases and 104
hosted tests on `48ae69f`, with zero required-case skips or failures. Its six
credential-dependent API cases were explicitly skipped. The
[acceptance record](../qa/2026-11-21-prelaunch-boundaries.md) separates that
local result from the still-unverified CI runner and workflow.

The gate checks every selected UI bundle/class/method and its passing status in
a separate `.xcresult`. Missing, skipped or renamed cases fail even when
`xcodebuild` exits zero. Machine-readable stdout is kept separate from stderr.
First-party concurrency warnings also fail: legacy SDK imports can downgrade
Swift 6 violations to warnings. Vendor and ordinary style warnings remain visible
without redefining the migration scope. Runner regressions cover all nine App/test
configuration pairs, implicit-actor settings drift, warning handling and incomplete
UI results. Every gate run uses fresh temporary SwiftPM build products and Xcode
DerivedData, preventing cached products from hiding an unchanged warning on retry.
Downloaded dependencies are retained. Each package's products are removed before
the next suite; Xcode products are removed when its phase exits. App and UI
xcresults live outside those temporary products and survive a failed run.
Logs, source-package downloads and xcresults default to `.build/concurrency/`,
configurable with `CONCURRENCY_OUTPUT`; `--settings-only` checks configuration
quickly. The full gate deliberately pays for recompilation to verify diagnostics.

The [editor pilot](../qa/2026-11-20-swift6-editor-validation.md) and CoreFlow
checkpoint record earlier mixed-mode states. Their pending-App statements describe
those checkpoints, not the current language modes. New first-party features enter
the existing actor/worker boundaries and compile under the same Swift 6 gate.

### Main delivery and next integration checks

The complete migration and local integration fixes were committed and pushed to
`main` as `9ccbeea` on 2026-11-20. A fresh full gate passed all three builds,
1,065 CoreFlow cases (six additional live-API cases skipped), 76 editor cases,
79 hosted cases, 18 runner checks and six exact editor UI cases. See the
[delivery record](../qa/2026-11-20-main-delivery.md) for scope and evidence.

The [next-stage plan](../superpowers/plans/2026-11-20-post-swift6-integration.md)
is in progress. The user clarified that the product has not launched:
old-version data migration is outside this release scope. Priorities are the
production NOTE write contract, first-use/ordinary-account acceptance, Chat
request ownership and display preparation, Swift/SDK cancellation boundaries,
original-image resource limits, and Merge/import recovery. Chat request ownership,
event replay and presentation preparation are implemented with focused regression
evidence; full first-launch acceptance remains open. See the
[Chat execution record](../qa/2026-11-20-chat-execution.md).
Current-session save/relaunch/offline/scope correctness remains required.

First-party language migration is complete. The local M1/M2 backend options
are restricted to dev/test and do not establish production synchronization
readiness; production closure is a launch requirement. Keep the current explicit
concurrency semantics, wire CI alongside the work, and record signed-release and
supported-OS acceptance separately from simulator checks.

## Acknowledged Spark result reads

A valid trigger acknowledgement remains owned by the original activity if subsequent card hydration fails. The adapter returns its exact activity/root/depth; the MainActor store validates the source and chain and reuses its existing persisted node. Retry and restart replay that activity, while the acknowledged trigger cannot be retried as a new paid action. Source/session generation checks and existing authorization handling remain. Unknown and malformed replies now recover through the stable request contract described below. See [bounded recovery validation](../qa/2026-11-27-spark-ack-recovery.md).

## Stable Spark operations and unknown replies

A deliberate Spark saves one UUID with its original source and parent before the network call. The actor/backend-scoped snapshot survives retry and relaunch; unknown replies repeat that same key and input, while acknowledged activity IDs and committed error contexts use exact activity GET. The store no longer searches recent history or treats empty history as proof of no execution. Source/parent/root/depth and typed outcome identities must agree before results are adopted.

A rejected Spark POST retires its uncommitted key only on HTTP 403 with `success` set to `false`, the exact nested `error.code` of `SPARK_PROCESSING_STOPPED` and no outcome context. A stopped root keeps a marker in its existing snapshot so reopening waits for Retry. A stopped continuation keeps the parent chain and position. If the parent is not yet visible, Retry restores it by GET. Starting another Spark requires an explicit tap and a fresh UUID. Generic denials and ambiguous outcomes keep the original key. A denial on a committed read keeps the original activity.

Persistence read/write failures and corrupt records block execution and preserve the original bytes. Distinct stores in the same process compare the bytes they observed under the existing UserDefaults boundary; a conflict retires stale callbacks and Retry reloads the winning record. A missing or unreadable winner cannot authorize a new request. Normal save I/O failure retains the in-memory key or acknowledgement. Network admission captures the account session and token; old work cannot use a newly admitted account's credentials. A 401 after a valid acknowledgement still retains that receipt unless the initiating session has actually retired.

The backend requires the key through HTTP and AgentOS and commits the settled credit pair with the activity and provenance. Legacy reservation/refund/settlement error reasons remain decoded for safe recovery, but the new backend no longer produces those separate charging phases. No new job, worker or independent compensation state is introduced. [Current bounded evidence](../qa/2026-11-27-spark-unknown-recovery.md) records actual recovery and final build qualification separately from the older acknowledgement gate.

## Network responses — implemented

### Local lifecycle action dispatch

A native owned-card menu must send `local-note:` removal through the existing
`LocalNotesController.setLifecycle` operation. The local transaction is authoritative
for My Notes; the coordinator owns the guarded cloud deletion, retry and receipt.
The native confirmation and current account/environment validation remain intact.
System confirmation dismissal is idempotent: if Confirm or an earlier system callback already cleared the visible target, `OwnedCardActionStore.dismissRemovalDialog()` publishes nothing. The separately retained exact pending target still supports dismissal-before-confirm ordering; Cancel, replacement and session retirement keep their existing invalidation rules. This avoids publishing into SwiftUI while it reconciles the dismissed dialog. See the [runtime warning regression](../qa/2026-11-29-home-dismissal-warning.md).
The failed-sync local Trash regression and real Go
edit/relaunch/delete/restore/purge flow pass. Cloud-only action routing is unchanged.

Permanent deletion now freezes the displayed trash baseline, request identity,
bytes and local generation in the existing `OfflineNote` transaction. This
manual online intent survives termination; it is not sent by the synchronization
coordinator. Until resolution, that note rejects edits/restoration and normal
pulls cannot overwrite it or mark it unavailable. Other notes continue syncing.
Manifest/detail responses overtaken by confirmed local deletion are discarded.
`NetworkManager.permanentlyDeleteNote` verifies account/session, exact receipt
identities and the declared `PENDING`/`COMPLETE` cleanup state. The two former
unconditional permanent-delete transport methods are removed.

A matching receipt removes the local row and pending intent atomically. Only
explicit precommit rejection releases the intent. The distinct
`404/purge_target_absent` response proves the target is absent and this key has
no owned outcome; it may remove only the unchanged, user-confirmed local copy,
without inventing an ERASED receipt. Generic 404, timeout and unknown outcomes
retain the intent. Two ordinary-account native UI scenarios now verify success
and an open confirmation invalidated by restore/retrash. See
[purge recovery validation](../qa/2026-11-21-purge-recovery.md) for the separate
API/restart/browser evidence and remaining production integration gates.

### Online administrator access and offline eligibility

The real Go access resolver can return `mode: unavailable`, `status: allowed`,
`reason_code: admin_bypass` for a currently authorized administrator, even when
the policy service is unavailable. The client must recognize this exact online
response without treating it as a private-beta membership or persisting offline
note access. A verified, connected session may open its scoped local library;
without connectivity it must have a separately retained offline grant. Token
rejection must check that retained grant rather than the current online bypass.
Other unavailable/allowed combinations remain invalid. Model/store/offline and
hosted regressions cover these boundaries; the real authenticated simulator now
loads and edits scoped notes. Full lifecycle evidence is tracked in the
[live integration record](../qa/2026-11-20-ios-live-integration.md). Server
permissions and policy configuration remain authoritative.

NetworkManager owns authentication, request construction and UI delivery on
MainActor. Its nonisolated response preparation continues on the existing serial
decode queue for generic JSON, raw errors and native uploads. Final results,
loading state and alerts return to MainActor; credential-exchange errors embedded
in HTTP 200 responses retain their original meaning.

Async adapters bridge Sendable values through `NetworkManager.firstValue` using
AsyncThrowingStream, with subscription and cancellation on MainActor. This retains
immediate cached values, empty completion and original failures without sending a
Combine iterator between executors. Merge canonical request encoding is prepared
by the nonisolated service before entering NetworkManager. NoteImport retains its
specialized cancellation and termination drain. The first publisher result or
task cancellation wins under the await state's lock. The Alamofire
`UploadRequest.responseData` callback signals termination independently of
Combine subscription cancellation. Enqueue holds its security-scoped URLs
through both steps and releases each acquired URL once. See the
[native boundary evidence](../qa/2026-11-21-native-bridge-validation.md).

Import recovery binds the actor's persisted `client_request_id` to the canonical
batch returned by Go. Replays retain the original request identity and conflict
if file bytes or metadata change. With no pending request, the store prefers an
active batch and otherwise displays the latest terminal result; selecting new
files clears that historical identity. The current import contract has only job
and file lifecycle states. The retired Soul-extraction fields and terminal
condition have been removed from transport, CoreFlow and fixtures, rather than
manufacturing a state the service does not return. See the
[import recovery evidence](../qa/2026-11-21-import-recovery.md).

Only card detail GET uses a subscription-owned cancelable request. CardDetailReader still owns the single shared transport; invalidating a card/session cancels the real Alamofire request. Canceling one async reader does not cancel another reader. Mutation publishers remain eager shared Futures. Payload and credential values are not logged.

## Native image preparation — implemented

CardImagePreparation serializes JPEG encoding outside the main thread. A canceled queued entry releases its image; an already running encoder occupies its slot until completion. Quality, orientation and dimensions follow UIImage.jpegData unchanged. Profile, Chora avatar and note-camera callers validate selection/task identity and account scope before uploading or applying. The profile image launchers and their bindings reject replacement while saving, including late callbacks from an already-presented picker. PhotosPicker data is not encoded again.

## Bundled editor resources — implemented

The shared editor displays existing mindmaps and canvases as read-only tool blocks. Keep their exact stored graph and scene strings when editing nearby text. A table has structured content, while these two tool blocks omit content. The native adapter preserves that distinction. The optional protocol 3 initialization field `canvasPreviews` maps recognized album references to the current document's local scheme URLs. The bridge accepts no arbitrary network addresses in this field. The native note reader still enforces account, note and attachment scope. Snapshots carry the original document without this mapping. On a new document, replace the mapping even when the result is empty.

The sibling Web repository owns the editor bundle. From its root, install the package lock with `npm ci`, run `npm run build:ios-editor` to regenerate this package’s Resources directory and run `npm run check:ios-editor` to compare it against a fresh build. The December 2026 bundle uses BlockNote 0.50.0, bridge protocol 3 and document schema 1. The generated manifest records SHA-256 digests for the HTML, JavaScript and CSS. The BlockNoteEditor package tests open the shipped files in WKWebView and exercise snapshots, image references and focus. The hosted LocalNoteEditorPersistenceSessionTests move the DOM caret from a plain paragraph to a bold heading, verify both selection states in the native model, edit the heading and verify the saved Markdown and structured body in a reopened offline NOTE store.

BlockNoteResourceValidator owns one shared in-flight task and successful manifest per immutable app-bundle lifetime. Validation, including complete SHA checks, runs outside MainActor. Failures remain retryable. Independent test validators have independent caches. The coordinator loads WKWebView only after validation and a live attachment check; tearing down one view never cancels another view's shared validation.

## Local editor persistence — implemented before bridge offload

Each controller attachment exposes a fixed drain handle and idempotent closing boundary. Inactive/disappear flushes do not seal a reusable editor. Dismantle seals synchronously, rejects new commands and fails pending snapshots, while retaining accepted-event drains.

LocalNoteEditorPersistenceSession holds the original NoteStoreScope, body model and editing store. It drains before checking dirty/untouched state, serializes saves independently of View tasks, and releases its registration only after the relevant attachment closed and saving succeeded. A replacement binding cannot be unregistered by an old completion.

LocalNotesController suspends old-scope synchronization, seals/drains registered sessions and only then configures the latest authentication target. Failure retains the original store/session and exposes a retry state. ContentView checks actual scope agreement immediately and hides old content while saving or retrying. Snapshot requests also capture their original controller/instance/revision base before awaiting.

The first durable commit of a new note publishes its local ID and refreshes Library. In canonical onboarding v1, typing pauses, background flushes and card actions leave the first-note guide step open. Explicit Save or Close snapshots the editor and drains accepted changes. Home submits the committed text to the active guide once the snapshot matches the durable revision and the original account, environment and session still own the visible editor. Closing an untouched note leaves the guide at `elicit_signal`. The tab shell synchronizes contextual tips and applies the initial canonical destination when the guide becomes active or when the shell first appears with an active guide. The existing initial-route guard preserves a later user tab selection on reappearance.

## Editor bridge execution — implemented for both profiles

A per-attachment MainActor mailbox captures bounded scalar envelopes and submits one ordered stream to BlockNoteBridgeWorker. The worker owns the existing stateful session/adapter, JSON decoding, document reconciliation and command encoding. WK calls and UI publication stay on MainActor. Ready, body, commands, focus observations and snapshots share the same sequence; drain completes only after the corresponding UI/store callback has run.

Closing seals ingress synchronously and appends one close item after accepted events. Delivery survives coordinator teardown until that close drains, then releases the handler and document state. Snapshot deadlines include queue time and complete once. Focus probes carry an observation revision so a late probe cannot override newer focus. Both standard and Merge profiles use this worker; Merge was enabled after its retirement tests passed.

## Merge conversion and retirement — implemented

MergeArtifactEditorWorker converts immutable document/manifest values and prepares display URLs and unresolved media references. MergeArtifactDraftController owns projection generation, editor instance and local revision. It marks pending work before suspension, serializes conversion, coalesces only unstarted ordinary inputs, and awaits every explicit snapshot. A result cannot overwrite a newer revision or a replacement editor. Applying a body preserves current store tags.

Accept and Back complete pending tags, establish a per-action lock, and await their exact snapshot conversion and local store update. Accept then flushes and commits through the existing store; Back minimizes after local confirmation. Closing revokes the action but drains already accepted conversion. Canonical server reprojection drains the original bridge watermark and checks the live pending count again on MainActor. If more events arrived after the cutoff, it drains again; replacing the editor has no suspension between the empty-mailbox check and sealing. Bridge retry preserves the document profile and authorized URLs, and resubmits the replacement instance's retained body when necessary.

MergeTaskCoordinator keeps registered editor drain capabilities alive after View disappearance. Actor transition hides old rail/cover immediately, freezes old network work, seals ingress, drains and persists with the original actor, then invalidates the old store and activates the latest target. Ordinary disappearance blocks reopening the same job until the original editor finishes draining. A failed hidden editor enters the same retained-owner Retry transition, preventing a fresh editor from overwriting unsaved text. Inactive flushes do not seal. MergeSessionStore.beginLocalEditorDrain invalidates remote result tokens without resetting pendingSaveWasAttempted: an attempted idempotency key keeps its exact request body.

Canonical clean-draft preparation now uses the same per-job worker as editor projection. A single pure decode is reused only for byte-identical input, with a 1 MiB estimated input/output retention limit. Display URLs remain freshly validated on each projection. Initial loading publishes the artifact and clean draft together after preparation; conflict adoption and explicit reload recheck owner, request identity and newer local edits after awaiting. Oversized and incompatible inputs keep the previous compatibility behavior without entering the cache.

Synchronous Merge persistence remains unchanged (about 3 ms in the synthetic macOS Debug sample). The [follow-up validation record](../qa/2026-11-19-ios-merge-home-read-validation.md) distinguishes it from the decode moved off-main.

CoreFlow/editor actor inputs and results are Sendable; the JPEG queue has checked Sendable ownership with an explicitly Sendable encoder. UIKit/WK interactions and observable state retain their main-thread ownership. The Swift 6 migration resolved the former NetworkManager Combine type-transfer warnings through explicit callback ownership and a Sendable value bridge. Background response preparation and the existing execution boundaries remain covered by the migration regressions.

## Library list projection — implemented

HomeCardsManager owns one HomeCardProjectionWorker and one drainer. Immutable OfflineNote snapshots carry their original NoteStoreScope into the worker. Mapping, date formatting and sorting run off-main. Changed rows are sorted and merged with unaffected rows in O(n + k log k). Scope and sort resets supersede queued input, per-ID deltas coalesce, and MainActor publishes only a result with the current generation and no newer pending changes. Scope changes clear visible cards immediately. Library mode and public-profile mode cannot publish into one another.

My Notes binds to the existing SQLite-backed NoteLibraryStore. The first placeholder ends when the current local projection is ready. Returning to Library reuses that projection. Sorting recomputes it locally while the previous rows stay readable. LocalNotesController and NoteSyncCoordinator own startup, foreground, connectivity and edit synchronization. Pull-to-refresh explicitly awaits synchronization and the resulting projection. A committed Merge already queues its own download.

NoteLibraryStore retains synchronous authority and revision checks while merging committed batches in O(n + k log k), avoiding repeated array scans. This atomic publication does not gain an await. Immediate post-edit action state reads the committed local note while its display projection is pending.

My Notes and Collections keep separate scroll views mounted across segment changes. Only the selected list accepts input and appears to VoiceOver. Submitted searches keep their own request and result state.

FavoritesManager retains the current session's Collections in memory, including a successful empty result. Visits reuse this snapshot for 60 seconds and share any in-flight read. A later entry or a manual refresh revalidates the loaded pages together so a reader on a later page keeps their place. A temporary failure preserves the snapshot and delays the next automatic refresh for 60 seconds. Pull-to-refresh bypasses that delay. A failed first read offers Retry, and a failed next page can be requested again.

Confirmed saves can supply a public preview immediately. A receipt without enough data triggers a read if the collection was already open. Confirmed removals and access revocations discard the row and retire older reads. Pagination is refreshed when deletion shifts the next page. A session change or access denial clears the snapshot. The server remains authoritative for visibility, order and save timestamps. See the [Home and Collections verification record](../qa/2026-12-29-home-collections.md).

## Shared reads and public pagination — implemented

NoteLibraryStore owns one in-flight missing-note download per asset in its current account/environment generation, including the single apply/publish. Canceling a consumer only discards its own result; scope retirement cancels owned tasks and prevents their publication. Completed local notes are reused, failure is retryable, and an older completion cannot retire a replacement task. Existing NoteSyncCoordinator synchronization sharing remains the sole sync-flight owner.

Chat referenced-note hydration uses CardDetailReader's lazy publisher adapter, sharing transport with asynchronous detail readers. Home post-edit cloud refresh uses the same reader with explicit fresh-read semantics; display cache values never bypass confirmation. Public profile pagination holds one session/profile/page request, coalesces repeated same-page loads, advances a page once and rejects superseded results. Refresh replaces an in-flight later page; account change retires and clears the profile list.

ChatDetailManager owns a conversation epoch and separate detail, message,
hydration and stream identities. One message read is active per conversation;
events during that read request one trailing refresh. Superseded values, errors
and completions cannot publish or clear a newer loading state. Leaving the screen
cancels owned work; synchronous authentication retirement also clears private
state and prevents that manager from reopening under a different session.

SSE framing runs on NetworkManager's existing serial response queue. Ordered
immutable events return to MainActor; only consumed event IDs advance replay.
A send ACK cannot skip intervening events. Pending/recoverable replies follow
`source_message_ids` (or the singular source for single-message replies), so an
older failure cannot end a newer wait. A terminal stream event retires a pending
retry callback before its late HTTP acceptance can reopen waiting.

Message timestamps are parsed once per input publication using CardTimestamp.
The manager publishes prepared display values when messages, hydration, partner
avatar, visibility or significant clock/time-zone/locale conditions change.
SwiftUI reads those values directly. Normal 20-message preparation stays on
MainActor; synthetic measurements are recorded separately from device results.

Comment session invalidation closes an active read synchronously and invalidates
its outstanding response. An unopened/already closed comment store does not publish
an unchanged idle state during session restoration; this prevents nested SwiftUI
publication when a view first resolves the authentication owner.

## Link request recovery — implementation in progress

First-launch Link/Unlink uses one retained request identity per account, API environment, action and endpoint pair. The client writes the frozen command before sending it, retains it through timeout/relaunch, and removes only the exact attempt acknowledged by a matching server receipt. Unlink preserves the read-time `note_link_id`; a recovered older unlink cannot remove a replacement association. A separate serial actor performs this small file journal off MainActor, reusing the same NetworkManager session and its async transport. This is a pending-command record, not a second note/body synchronization queue.

Both editor and popup callers use this path. Before transmission and after suspension, current account/environment ownership must still match. A stored older command is resolved first; if it differs from the visible unlink or the original create is already ended, refresh/retry is required before a new intent. Existing automatic favorite/like behavior remains server-owned.

Related links load through the existing CardEditingStore after local body hydration establishes its identity. Each in-flight read has its own identity and records only relationship mutations acknowledged during that read. A returned complete list applies those exact-ID changes, preserving other existing links without an extra request; body autosave neither retires that read nor has its completion retired by it. A newer read, hydrate or explicit replacement retires the older read. The local service also rechecks account generation and the local-to-server mapping after suspension. This closes reproduced hydration and autosave races. Ordinary-account unlink/reopen and new-note/link simulator flows passed; [evidence and remaining launch scope](../qa/2026-11-21-link-lifecycle.md). The authoritative API/lifecycle design is in the Go assets module.

### Ordinary session recovery

The note coordinator checks the manifest before sending pending work. During a full API outage, an admitted ordinary user can persist a local edit and reopen its image in the same actor and API origin. Once connectivity and session verification return, a lost update acknowledgement is retried with its frozen key and body. A confirmed logout retires the local session immediately, including when server revocation cannot be delivered. A server-rejected token with a valid same-scope offline grant instead retains local notes and requires sign-in to sync.

The DEBUG sign-in form exposes ordinary phone credentials only to an explicit UI-test launch. It uses the normal Go credential exchange, session persistence and admission. This permits A → B → A transitions in the same app process while a committed A response is held. The [simulator and API results](../qa/2026-11-21-prelaunch-boundaries.md#ordinary-session-recovery) include both account scopes, retained bytes and server provenance.

The ordinary recovery UI tests require a private retained directory in the runner's `CHORAI_UI_TEST_CLEANUP_DIRECTORY`. Each new note has a separate journal. For a UI create, the fixture matches the Go receipt and request key to the acknowledged server asset for the exact actor, app API origin and local note ID. The DEBUG recovery readout observes that mapping in the current library. A direct API create uses the exact ID returned to its own caller. Before each trash or permanent delete, the journal synchronizes the actor, origin, asset, path, method, key, baseline and request bytes to disk. A lost response leaves the command unresolved. The test reports teardown failure and the retained filename. Tokens stay out of these journals.

### Current release runtime qualification

The current shared editor resource has separate ordinary-account evidence against the isolated production API: six live API cases, the Library audience/Pin flow and the offline/background/privacy flow. The append fixture uses one tap on the exact existing body before keyboard focus and retains a wrapped-body regression. [Historical results and failed-attempt exclusions](../qa/2026-11-27-ordinary-release-runtime.md). Remote editor backgrounds now use the existing scoped authenticated media download instead of bare AsyncImage; request identity includes account/environment, session generation and eligibility. Preparation runs off-main, stale results are rejected, and the image is constrained to the body's proposed size. Ten hosted and sixty affected source-contract tests pass; the final ordinary UI and inspected reopen/recovery screenshots also pass, with cleanup status recorded separately in the [background display record](../qa/2026-11-27-background-display.md). The [complete cross-client document flow](../qa/2026-11-27-cross-client-note.md) now has exact version, full-structure and visible-image evidence. Retained Merge and the remaining release combinations stay open.

## Existing-note audience

The Library menu, owned-card fallback, profile and editor load the owner's current policy before presenting an audience choice. LocalNotesController reads and writes the canonical server asset under the current admitted origin, actor and session. CoreFlow atomically journals the observed baseline, exact body and request key before sending. On reopening, Retry resumes the retained command. A verified stale baseline refreshes the displayed policy and requires a new choice. A replayed receipt identifies the original write while the independent current policy supplies the audience displayed now.

The owner reads the asset visibility route with GET and posts the selected visibility and base_policy_token with the frozen Idempotency-Key. Both responses require HTTP 200. The write validates visibility_receipt against its original command and validates current_policy independently. A 409 stale_policy refreshes the owner read. A 503 action_outcome_unknown, cancellation, connection loss or an invalid receipt retains the frozen request.

Concurrent audience reads for the same admitted session and asset share one owner GET. A synchronized editor shows an unknown audience until it has a verified policy. If a newer synchronized public/private value disagrees with the displayed policy, the editor reads it again. Each GET checks the local generation before storing its result. A matching committed SET remains authoritative if caching its projection fails. Only the declared stale error envelope followed by a successful owner read can retire a stale attempt.

The two audience UI flows paste a full unique marker into the real editor. Their proxy compares the entire exported Markdown body, including its final line feed, and saves the matching CREATE method, path, key and byte digest before forwarding. It binds the actor’s asset only after verifying the CREATE receipt and synchronizes that binding before delivering the response.

New personal notes use the existing private atomic CREATE and body acknowledgement. The editor opens the audience action after synchronization. Body editing, image presentation and visibility have independent command owners.

## Note background recovery

A verified owner read records the confirmed background reference and its server revision on the mapped local note. The write checks the admitted session, canonical asset, row generation and original pending command. Later server revisions can replace or remove the background. An older or unversioned sync detail can still supply the selected conflict body and its acknowledgement while the existing versioned background stays visible. Sync pages and older local rows can lack a background revision. A conflict copy starts with its own identity and no confirmed background revision.

Mounted editors read committed changes for their local note. A replacement preview uses the bytes of its own staged command. After Cancel, the editor renders the newest confirmed projection, including an owner observation from another client. The isolated real-editor case `testCancelDisplaysLatestOwnerBackgroundInMountedEditor` drives the chooser, waits for the staged preview, cancels and checks the effective remote display and zero upload or presentation writes.

Before a new choice replaces retained bytes, the store checks the PNG header and chunks, JPEG tables, frames, scan headers and EXIF dimensions, the GIF canvas and frame envelopes, or the WebP container and frame groups. ImageIO checks and decodes the first image after the size and dimension limits. Package tests exercise all 64 frozen server controls and 33 additional finite header controls at the actual staging entry.

A picker choice belongs to the note's stable local ID in the admitted actor and API origin. A first choice may create an empty local row. Its original body revision stays ineligible for CREATE until meaningful content is saved. Opening through the canonical server ID resolves that same row. The picker retains the transferred raster in the scope's dedicated background image directory and freezes its detected MIME type, dimensions, digest, upload ID and the owner's observed background revision. Existing notes require an owner read. Revision zero belongs to a newly created local note or a verified zero returned by the server.

The editor previews a staged choice. Cancel restores the newest confirmed background. An empty first WK paragraph keeps the original row and choice staged even on explicit Save. Cancelling the picture preserves the open editor's local ID. Closing saves accepted body edits and preserves an unresolved choice for reopening. Explicit Save freezes it, persists the body and waits for acknowledgement of the original required body revision before its network request can proceed. During presentation delivery, the editor offers Close note. A newer accepted body can save and the editor can close before the transport replies. The error message acknowledges the body only when the attempted revision matches the committed local draft. The scoped upload uses the original bytes, key and background purpose. The conditional attachment sends the verified logical media reference. The returned protected URL is for display. Removal uses the same frozen revision and the conditional DELETE route.

Before retaining picker bytes, the store bounds dimensions and checks the complete PNG, JPEG, GIF or WebP container. It validates PNG checksums and nonempty image data, JPEG scan termination and EXIF orientation, GIF frame bounds and trailer, and WebP RIFF size, frame, alpha and padding declarations. ImageIO decodes the first frame. The descriptor keeps the logical canvas or the JPEG display dimensions and hashes the original bytes. The local store compares and atomically replaces one command file for this local ID. Scoped library changes notify a mounted editor when the command advances or clears. It rereads the command and confirmed metadata together and discards superseded reads. Closing and reopening during upload therefore preserves the current phase without starting a second delivery. A first explicit Save checks the same empty-draft predicate as local drainage even when the chosen background was cancelled or its retained file cannot be read. The user action captures the login generation and the current product-access grant. A queued presentation mutation checks both under the same lock used for synchronous retirement, immediately around its file or metadata commit. A verified denial retires pending actions even if the same login regains access. A temporary policy outage preserves cached offline eligibility for local staging. Dispatch also requires current online access. The recovered user can explicitly retry the original stored command. Independent body drainage does not use this lock. A malformed command or lost image remains unconfirmed while the body and audience stay independently usable. Unknown responses retain the operation. An initial matching upload rejection permits explicit cancellation before a logical reference exists. An expired retained reference requires the original upload key and bytes. A verified stale response requires a successful owner refresh followed by a new explicit choice. Before retiring the command, the store commits the confirmed presentation to its mapped note; an interruption between those writes leaves the original available for reconciliation. Confirmed purge removes this note's command and background files.

### Structured public NOTE reading

Detail supplies the delivered content_json to the existing BlockNoteCardEditor with editable=false. The plain content is a fallback, not the full document. The existing document adapter preserves the original JSON; a background projection gives canonical mediaRef occurrences per-document chorai-note-media URLs. Only current, registered locators resolve to the current NOTE's API endpoint. The existing NetworkManager scoped download owns credentials, session checks and redirect rejection; image type inspection runs off main. Retired documents, sessions, canceled tasks, unknown locators and invalid bytes cannot publish an image. A canceled preparation checks before changing the active mapping.

CardDetailManager and cardReadSession continue to own delivered-body eligibility. Verification/degraded connectivity can temporarily remove media network scope without replacing the complete body with an endless spinner. Canonical references still point to unavailable local URLs during that state, preventing fallback to an unauthenticated props.url. Confirmed session retirement clears the reader; restored admission prepares a fresh mapping. Read-only bridge retry rebuilds the same document and media mapping with editable=false. Its appearance hides only read-only node-selection outlines, retaining editable decoration and text selection.

Flow and remote Library previews use NoteMediaPreview. Only an exact current-origin media content path with the displayed NOTE selector uses the existing CardEditorBackgroundImage scoped loader and background decoding. Local attachment thumbnail branches remain unchanged. Other URLs retain unauthenticated AsyncImage loading. There is no new endpoint, credential-bearing HTML, shared bitmap cache or document write. See the [bounded qualification](../qa/2026-11-28-public-note-reader.md); whole release and target-environment qualification remain separate.


### Local Library share identity and session ownership

The owner menu puts Share after Merge. Link notes opens the note picker. Visibility… opens the existing audience choices. A private note offers **Copy link for myself** directly. Public links and image exports use separate system actions, **Share link** and **Share image**. If only the image fails, the current link remains available. If both fail, Try Again requests the missing link as well as the image. An available image can still be shared while the link is retried.

NetworkCoreShareService resolves a local-note identifier through the existing LocalNotesController.cloudAssetID at every preview, image and pin dispatch. The local NOTE must belong to the current account/environment and be synchronized with current online eligibility. An unresolved local identifier returns retryable note_not_yet_synced before HTTP; explicit retry resolves current state again. Canonical server IDs keep their direct path. This adapter does not initiate synchronization or maintain another identity store.

The service captures the original session check at creation. On MainActor it checks that session, resolves the identifier, checks again and creates the eager publisher without an intervening suspension. Successful and failed responses recheck the original session and task cancellation before delivery. Retired operations cannot dispatch with a replacement account or deliver their late result. This does not undo a request already sent. The same ordinary NOTE is exercised through the actual Library menu, protected preview/image and native system share sheet; the test opens the sheet without sending to a recipient. Final regression and cleanup evidence is recorded in the [share qualification](../qa/2026-11-28-share-runtime.md).


## App packaging and required-reason resources

ArcNote/PrivacyInfo.xcprivacy belongs to the app target Resources phase. It declares the existing app-local UserDefaults use with CA92.1; third-party bundle manifests do not replace this app declaration. The device Release archive and both simulator configurations include the exact resource, retain iOS 16 and persisted Swift 6 checks. The device executable is unchanged by the correction. The [bounded archive qualification](../qa/2026-11-28-device-archive.md) is unsigned and does not close distribution or complete App Store privacy disclosure.


## Chat send recovery

`ChatDetailManager` owns the composer and a single requested send per API origin,
actor and conversation. `CoreFlow/ChatSendRecovery.swift` persists its original
text, one existing note reference and UUID before HTTP dispatch. There is no
background send or general draft queue. Text edited before pressing Send is not
covered by this requested-send recovery contract.

The first attempt is awaiting a receipt; any retry is marked outcome-unknown
before dispatch. Unknown sends retain the exact key and payload across screen
exit, process restart and later errors. They remain visible and cannot be edited
into a different logical send. A definitive first-request rejection keeps an
editable draft; a later rejection after uncertainty cannot release a new key.
A retry from another view advances shared state before a late first callback can
classify it as rejected. Compare-and-replace prevents stale views from replacing
newer attempts. If another view already acknowledged and removed the attempt,
a late retry reconstructs the original UUID and only replays that send.

Only a successful receipt matching actor, conversation, key, message type,
source type, normalized content and reference clears the attempt. Receipt
comparison uses Go's Unicode White_Space rule, retaining U+200B. Persistence
retains the original text and enforces the API's raw scalar and normalized UTF-8
limits plus a bounded encoded record. Corrupt or conflicting records block a
new send; storage failure prevents dispatch. Session and conversation retirement
reject late callbacks and clear visible state without erasing the saved send.

The current Chat API accepts one note reference. The composer explicitly rejects
multiple selected notes while preserving all choices and text. Only the reference
ID is persisted; reopening reauthorizes preview loading through the existing card
reader. A failed preview cannot alter the original referenced identity.

The fixed UI gate includes unacknowledged-draft retention and successful message/
attachment reopening. The separate ordinary-account acceptance drops an actual
committed reply, injects a malformed replay receipt, restarts the app and checks
the original message and settlement. Source qualification and remaining release
boundaries belong to the [Chat recovery QA record](../qa/2026-11-28-chat-send-recovery.md).

## Receiving a system share

With `CHORAI_EDITOR_HANDOFF=1`, the hosted checks split enqueue and activation across processes. Web must find no matching note before import. The same owner activates the app and replays the same file. A different actor cannot read it. Web finds exactly one private note with the thought, quotation and sanitized link. One deliberate edit leaves two document versions in PostgreSQL. Controlled foreground events test the handoff. Actual extension delivery from other apps still needs a signed phone.

The app and ChoraiShare target require the App Group `group.com.michen.arcnote.capture`. The extension bundle ID is `com.michen.arcnote.share`. Both targets use the same Local or Production configuration. Regenerate both signing profiles with the group enabled. Match the extension's build and marketing versions when advancing the app version.

The host binds an opaque actor and runtime origin key to a generation only when local notes are available. A change invalidates the sheet. The extension reads text and HTTP(S) items, strips common credentials, permits editing and writes a protected per-item file after Save. Shared storage excludes backups and contains no session token. No web page or model is requested. Custom secret-bearing link formats still need review before saving. A canceled sheet leaves no note.

On activation, the local library creates each item once using its UUID. It acknowledges the file only after durable local storage. A replay never replaces later edits. A different scope cannot consume the file. Entries left behind by a signed-out account remain protected until the original scope returns. Check system share availability after installing a signed build. The local UI tests use a dedicated simulator and an optional loopback page in `TEST_RUNNER_CHORAI_UI_TEST_SAFARI_SOURCE`. The hosted handoff also checks real login, account clearing, Web search, the source link and further edits with `CHORAI_EDITOR_HANDOFF=1`.

## Short voice drafts

On iOS 26 and later the Library microphone opens a single recording. [Apple’s on-device transcription overview](https://developer.apple.com/videos/play/wwdc2025/277/) describes supported devices, languages and model preparation. The system must report a supported language and an installed model before microphone access. Download needs the user's action. Older systems keep the keyboard.

The app feeds a bounded in-memory stream into SpeechAnalyzer. No app audio files, remote fallback or speech logging are used. Only finalized text can enter a new private draft. Cancel, dismissal and account changes discard late callbacks. A failed recording can hand off already confirmed words on explicit request. Try again starts a separate take. A silent retry never opens the editor and leaves the last confirmed fragment available through Use text. Speech from a new take replaces that fragment. Cancel and account changes discard both. Normal notes still follow the user's processing settings. The embedded editor receives the `initialText` profile for a new literal paragraph only. The first on-disk paragraph and the editor both use `offline-text`, scoped to that document. Opening the editor must preserve literal punctuation and must not count as a second edit. Existing note hydration remains outside undo history.

VoiceNoteTests use fixed callbacks. VoicePCMTests exercise the buffer converter. The four voice UI flows use a synthetic source and the real local editor. The isolated API handoff reopens text from disk and verifies a single private result in Web. A signed device is still needed for authorization, model installation, offline dictation, quality, audio routes, the one-minute limit and actual interruptions.
