# Execution boundary history

## 2026-12-29 — Home and Collections

My Notes now opens and sorts from the local library. Collections reuses session results for 60 seconds, including empty lists. Confirmed saves and removals update the list immediately when enough data is available. Both segments retain their scroll position. The [simulator checks](../qa/2026-12-29-home-collections.md) reduced five list reads to one for repeated visits to empty Collections and verified that a failed refresh leaves the previous rows visible.

## 2026-12-27 — Sharing, search and unread results

Aligned the visible tab names and the Library menu with Web. Separated private link copying from image export and verified that retrying and copying do not submit a visibility write. Kept earlier search results on a temporary page failure and added Show all for an empty filtered inbox. The simulator gate covers all three paths. The [local API check](execution.md#receiving-a-system-share) also verifies the queue before and after activation, replay, actor isolation and Web continuation.

The broader simulator run found two stale assertions. Look up the timestamp inside its message and keep the 44 pt minimum menu target, allowing one floating point step at the accessibility coordinate. A repeat package run crashed in the late relationship read test. Thread Sanitizer reproduced a race between the test polling its request list and the mock appending to it. Isolating that test service on MainActor removed the unchecked conformance. All 85 editing store cases and ten repeats of the two late result tests then passed under Thread Sanitizer. The shipping editing service is unchanged.

## 2026-12-27 — Inbox parity

Fixed a regression where a failed read restored the count from before another successful tap. The inbox now serializes actions, rejects canceled reads before dispatch and refreshes after an uncertain bulk reply. Its adapter follows the same ID, source and text rules as Web. The Unread filter can find a match beyond a fully read first page.

Verified with 13 CoreFlow inbox tests, two hosted adapter tests, three simulator UI journeys and the Web to iOS read handoff against a temporary Go and PostgreSQL instance. The fixture uses the existing filter and row actions. APNs device delivery remains a separate check.

## 2026-12-27 — Chat receipts

Added source links, updated and unavailable states, long-press save and verified reopen to the native conversation. A simulator and Chromium exercised one conversation against a local API with a controlled answer, including a repeated save, source changes and processing withdrawal. The Merge rail test now checks measured bounds on the New note button across indentation changes.

## 2026-12-26 — Library across devices

Checked 205 owned notes in server order through the Web and simulator search paths. Replaced the 200-note selector for owned search only. Applied same-token metadata without touching content or edit times. Tested concurrent saves in both orders and restart recovery using separate Web and CoreFlow processes.

## 2026-12-21 — Release destinations and admission

The default Release build previously left its admission string empty. The client still required an invitation but the package could not prove the selected mode. Both configurations now declare private beta. Removed obsolete hosts from the policy preview and the API example and removed full URL logging. The sample remains outside active navigation.

## 2026-12-20 — Background reader

Moved the repeated default closure into a shared method to keep the actor boundary explicit in Release builds. A clean unsigned arm64 build and the complete Swift 6 simulator gate passed.

## 2026-12-20 — Synchronizing edited Web notes

An actual hosted edit saved to the device but stayed unsynchronized because the protocol 3 filter recognized only ordinary text and image blocks. Reproduced with a protocol upgrade and verified the repair across Go, a private object store, the simulator and Web. Kept unsupported tool data on device. The phone still previews mind maps and canvases without modifying either.

## 2026-12-20 — Sign in with Apple and account recovery

Five local network and session tests cover wire fields, reauthentication, restoration, lost responses and an account switch while checking an Apple credential. The Go fixture covers registration, device receipts and account recovery without live Apple or push services. Swift 6 and the 14 simulator UI cases passed. Apple-issued credentials and signed device behavior remain release checks.

## 2026-12-20 — Isolated API acceptance

Verified all six protocol 3 synchronization tests against the Go API, PostgreSQL and versioned local objects. The iPhone 17 simulator passed both account journeys. The server verified a single invitation claim, retired registrations, a restoration receipt and no remaining active sessions for the tested accounts. The default suite skips these opt-in journeys without private fixtures.

## 2026-12-20 — Optional device notifications

Added the optional switch, permission and token callbacks, scoped register and remove requests, and an inbox destination. Seven state tests, two HTTP contract tests and four UI journeys covered opt-in, denied permission, rotation, identity change, late replies, failed revocation, retry and inbox access. A dedicated simulator also passed the system permission, banner and tap exercise, including after the user had previously granted permission. The production gateway was not contacted.

## 2026-12-20 — Simulator signing and reader selection

The unsigned simulator host lost the Keychain session after a rejected deletion. The same test passed with the simulator signature, including the unknown-outcome branch. A WebKit probe also reproduced a three-pixel computed outline on a read-only selection. The original zero- and four-pixel assertions both pass now. Verified the 24 gate runner checks and the complete Swift 6 gate on iPhone 17, iOS 27.2.

## 2026-12-20 — Public and private signup

The welcome and sign-in routes now share the build selection. Email, Google and Apple apply the same code rules. The public fixture rejects a request containing either a code or an idempotency key. On a dedicated iPhone 17 simulator, 15 offline account journeys and seven private invitation flows passed, including public signup and native back navigation. These fixtures do not use live email or provider credentials.

## 2026-12-02 — Explicit image Merge rejection and retained task recovery

First release closes image inputs at the server because production media acceptance is unavailable. The client discards only the exact rejected pending create, restores an existing replaced task and offers a clear way back. Unknown creation outcomes keep their prior recovery behavior. Review reproduced and fixed accidental removal of a confirmed predecessor. The view's state identifier now belongs to its heading, preserving the Choose notes button identifier.

68 selected CoreFlow tests, two simulator UI flows, and Local/Production builds passed. The first UI run retained its failed button lookup; the final run waits for the explanation to disappear and returns to actual selection. No concurrency setting or ordinary editor contract changed. See the [qualification and limits](../qa/2026-12-02-merge-image-admission.md).

## 2026-11-29 — Preserve ordinary image edits and read-only display

The native adapter had persisted resolved display URLs and initialization defaults, creating a body write when opening an image note. Its inferred Merge profile also discarded sparse-envelope caption/width edits and retained old media authority after replacement. Ordinary notes now explicitly use standard projection, preserving original display metadata until a real edit; the dedicated Merge codec boundary is unchanged. Expected red tests, the 81/120 package results, initial 2/3/0 UI failure, corrected 5/0/0 UI run, both simulator builds and their tool diagnostics remain in the [bounded record](../qa/2026-11-29-image-edit-projection.md). Existing user files and all 28 prior simulator states were preserved. This does not close real deployment, multi-image HTTPS or privacy gates.

## 2026-11-29 — Device archive after signup focus correction

Archived exact product commit `2670b00`, bound to the existing 54/21 local gate without rerunning functional tests. All 2,572 Git files, nine clean pinned dependencies, production/iPhone-only/arm64/iOS 16 metadata, 13 privacy manifests, dSYM identity, and 84-file ZIP/native extraction were verified. The same build reports zero structured errors and two ordinary warnings; its contradictory console diagnostic remains retained. No signing, device installation or release-wide completion is claimed. See the [current artifact](../qa/2026-11-29-auth-device-candidate.md).

## 2026-11-29 — Account entry and native return focus

Both Change email and native Back reproduced a covered Continue after the fixture was aligned to the actual welcome navigation. Signup now requests focus from a private UIKit appearance callback instead of a fixed delay; failed focus-state/responder experiments were withdrawn. Five disconnected signup-referral cases are explicitly retired, and authenticated referral Retry/Discard uses the current flow. Exact native text replacement, 54 frozen-source package/source checks, both simulator builds, four focused UI checks and the full current 21-case list passed. Historical failures, the Production console anomaly and the old device archive remain bounded in the [qualification record](../qa/2026-11-29-auth-fixture-gate.md).

## 2026-11-29 — Current device candidate after Home fix

Rebuilt the unsigned device Release archive from exact product commit `9e7c4d0`, closing the artifact gap after the Home state-publication fix. Git blobs/modes, nine pinned dependencies, actual production/iOS 16/arm64 settings, matching dSYM, all 13 privacy manifests and 84 packaged files were checked. The initial metadata extraction failure, isolated header-alias repair and contradictory console diagnostic remain recorded; Xcode reports zero structured build errors and two ordinary warnings. No product change, new UI test run, signing or distribution is claimed. See [bounded qualification](../qa/2026-11-29-device-candidate.md).

## 2026-11-29 — Idempotent Home confirmation dismissal

The fixed Home removal flow retained a SwiftUI runtime warning after its functional assertions passed. The archived runtime backtrace, symbolicated against the matching product UUID, identified the system confirmation binding calling `dismissRemovalDialog()` after its published target was already empty. Guarding that no-op keeps synchronous state ownership and the exact pending target while avoiding a publication during view reconciliation. The regression first failed at four duplicate-publication assertions, then all 15 action-store tests passed; original UI and build qualification are recorded separately in the [bounded evidence](../qa/2026-11-29-home-dismissal-warning.md). No lifecycle transaction, authorization or synchronization contract changed.

## 2026-11-28 — App privacy manifest and device archive

An independent Release device archive compiled successfully but lacked the app-owned required-reason manifest. The app target now packages the CA92.1 declaration for existing app-local UserDefaults use. Both simulator configurations, the unsigned device archive and persisted Swift 6 settings pass; actual resources match source and the device executable is unchanged. Initial extraction and missing-manifest results remain recorded. No runtime data behavior or functional test coverage changed. Signing, export and complete privacy disclosure remain open in the [qualification record](../qa/2026-11-28-device-archive.md).

## 2026-11-28 — Local share identity and original session

Actual Library sharing sent a local-note ID and received 403. The network adapter now resolves current synchronized identity for every preview/image/pin and returns retryable failure before HTTP when unavailable. Review found the resolve-to-send session window; existing captureSessionCheck now fences dispatch and delivery without another runtime owner. Five new hosted regressions and thirty existing network cases pass. The final ordinary share UI and non-owner reader observation, original NOTE cleanup COMPLETE, and full Swift 6 three-build/171-hosted/11-UI gate are documented in the [bounded qualification](../qa/2026-11-28-share-runtime.md). Earlier selector, identity and missing-auth fixture failures remain recorded; six opt-in API skips are separate from passes.

## 2026-11-28 — Structured reader and protected previews

Ordinary-account simulator qualification found that Detail rendered the text summary instead of the structured document, while Flow's bare image request received 401. Detail now reuses the shipped read-only BlockNote renderer and its local media scheme; Flow and Library reuse the existing scoped image loader. No new package image-handler API or HTML parser was retained. Review reproduced and fixed lost text during degraded authentication and an ineffective readonly Retry; canceled old preparations and late image bytes stay retired. Actual WebKit controls verify authored headings, decoded pixels, readonly state, retry pixels, and readonly-only selection decoration. The original ordinary NOTE's API/actual-app observation and final source checks retain separate snapshots in the [qualification record](../qa/2026-11-28-public-note-reader.md).

## 2026-11-27 — First-release editor representations

Generated the shared editor bundle with pre-commit input restrictions, read-only preservation of unsupported initial documents, and lossless mediaRef handling. A real DOM paste exposed missing block IDs before the appended ID transaction; the final guard inspects raw proposed nodes instead of materializing incomplete blocks. No new Swift runtime owner or bridge protocol was introduced. See the [bounded qualification record](../qa/2026-11-27-first-release-editor.md); current runtime and Merge integration remain open.

## 2026-11-25 — System picker refresh and already-removed backgrounds

Two real-editor UI regressions reproduced a stale rendered background after dismissing the system Photos picker and after another writer had already removed the background. Choosing a replacement now reconciles the fresh owner observation into the displayed pair while retaining any existing staged intent. Remove cancels only an existing pending command; a confirmed empty background settles without a write. Both regressions keep the real action sheet and picker path and verify zero transport writes. The earlier source-contract checks now follow the extracted staging helper while retaining the no-save and frozen-failure constraints. Final regression and ordinary-account acceptance remain separate gates.

## 2026-11-23 — Confirmed background revisions and image headers

On a mapped note, the owner chooser could verify image B, then a local stage and Cancel could restore an older cached A or a blank background. An earlier conflict snapshot could also be adopted after B. The native store now carries the existing server background revision alongside its confirmed reference and orders presentation independently of body conflict resolution. The real-editor Cancel regression follows the rendered source through a staged replacement and checks that the fake transport received zero writes. Hosted tests hold actual storage reads and retirements while another choice completes.

Two small JPEG fixtures with invalid table definitions passed ImageIO and replaced a verified choice in the isolated baseline store. Native admission now checks bounded JPEG table, sampling and scan headers and PNG configuration fields before retaining the new image. The added controls include legal progressive, grayscale, CMYK, indexed-transparency and unused-table cases. Source qualification and ordinary-account acceptance are tracked separately in the launch evidence.

## 2026-11-23 — Reopened editor and background validation

On a reopened revision-one placeholder, cancellation or a damaged command let structurally blank editor JSON reach private CREATE. The first-body check now runs for every explicit Save. A previous editor could finish an upload while its successor still displayed Retry. The scoped library now publishes sidecar changes, and each mounted editor restores the latest note-local presentation. Actual staging of the frozen Go raster matrix also exposed 17 malformed inputs that ImageIO decoded, including trailing data in three formats. The native store now verifies their container structure before replacing a verified choice.

## 2026-11-23 — Background picker, Close and retired sessions

A blank WK paragraph advanced the placeholder and created a private note on explicit Save. Cancelling after reopen could remove the row beneath the active editor. Real-editor regressions reproduce both paths. ImageIO returned decoded pixels for a CRC-corrupt PNG and unrotated pixel dimensions for a valid orientation-6 JPEG. The store now verifies the PNG checksums and freezes JPEG display dimensions before staging. A held body write and held private Core Data queue reproduced old-session delivery under a same-scope successor. A verified product-access denial followed by a new grant within the same login also let a queued response overwrite the original command. The editor now carries both login and grant identity through its waits and checks them at the durable effect. Its Close action flushes newer accepted input while a presentation response is held.

## 2026-11-23 — Durable note backgrounds

The editor’s final body flush previously tried to apply a staged picture. The native adapter now persists each background choice under its local note identity, checks the original body acknowledgement and replays the conditional presentation operation across reopening. Hosted regressions cover lost upload, attachment and removal responses, stale observations, damaged retained bytes and a scope change while an upload is held. The staged picker UI case checks the server before and after explicit Save.

## 2026-11-23 — Shared editor bundle

The native package still shipped BlockNote 0.46.2 while the Web lock specified 0.50.0. The Web generator at `e5f0aa9f` rebuilt the native resources with Node 25.6.1, npm 11.9.0 and locked Vite 6.4.5. Independent builds produced identical resources under bridge protocol 3 and document schema 1. The complete editor package suite exercised the regenerated bundle, including standard NOTE editing, preserved merge image references and WebKit focus behavior. A hosted test on iOS 26.2 also verifies a WebKit-driven selection change and a real rich-text edit through the local Save adapter. It closes and reopens the isolated store to verify both the exact accepted body and the persisted bold heading.

## 2026-11-23 — Library Pin identity

An ordinary Library Pin sent its local row ID to the server and received 404. A fixture reproduced the request path through the menu. The notes owner now resolves the server asset, validates its reply in the initiating scope and returns the confirmed state to that row. Tests cover Pin and Unpin, mismatched replies, unbound rows, remote-only canonical cards and session retirement.

## 2026-11-23 — Audience observation and fixture ownership

An isolated proxy test reproduced an unrelated same-account CREATE receipt selecting the cleanup target. The audience fixtures now bind exactly the private CREATE authored by their test. Simulator cases also cover external publication with the editor open, an early tap while the owner GET is pending, and recovery after a lost CREATE acknowledgement. A contradictory stale response retains the original privacy request across a successful owner GET and relaunch.

## 2026-11-23 — Conditional note audience

An unconditional native POST received HTTP 428 on the local server. The Library, profile and editor now use the same scoped conditional write. The isolated recovery fixture terminates the app after a committed response is lost and resumes the exact operation from the editor. It verifies the current restricted audience after replay.

Two simulator crash reports during hosted tests showed the Swift back-deployment thunk for the keyboard viewport reader’s isolated deinitializer freeing an invalid pointer. SwiftUI now removes that reader’s observers in dismantleUIView. Each mounted reader retains its existing frame reporting and observer registration.

## 2026-11-21 — Native Swift 6 bridge verification

Added eight hosted tests across synchronous import results, cross-thread
task cancellation on both sides of subscription registration, multipart
termination order and repeated signals. A DEBUG-only waiter count lets the
tests observe the registered drain before delivering termination. A temporary
mutation omitting the drain reproduced early resource release on accepted
success, failure and cancellation. The existing production bridge passed
all eight cases, so its state machine and SDK delivery contracts were kept.
See the [ownership audit and simulator results](../qa/2026-11-21-native-bridge-validation.md).

## 2026-11-21 — Required local simulator gate

Added a required local gate for App-hosted tests and ten fixture-backed UI
cases. Missing or unavailable simulators fail before builds. The runner passes
the configured full identifiers to XCTest and requires a Passed result for
each exact bundle, class and method in the saved xcresult. The original
optional six-case command and 47-case migration matrix remain available.
CI awaits confirmation of a compatible macOS runner and Xcode/runtime.

The complete required invocation passed on frozen code `48ae69f`: 26 runner
tests, CoreFlow 1,093 passed with six opt-in API cases skipped, BlockNoteEditor
76 passed, all three builds, 104 hosted tests and all ten exact UI selectors.
Hosted and required UI cases had zero skips or failures. The root-owned run
retained an exit code of zero and complete xcresults; an earlier interrupted
UI run remains excluded. See the [acceptance record](../qa/2026-11-21-prelaunch-boundaries.md).

## 2026-11-21 — Explicit first-note handoff

A real ordinary-account test observed a durable local ID, then found that the editor had already disappeared. The first local save refreshed Library and sent guide evidence in the same callback. Home now submits the committed text only when an explicit Save or Close finishes in the original active editing session. A failed flush, a superseded revision and an empty cancellation leave the guide at its current step. The existing local save, card actions and account-transition drains retain their owners. A separate ordinary launch exposed an already-active guide mounting on Explore. A test that delays the tab mount until the real guide has loaded reproduced it. The tab shell now reconciles the initial route and tips on appearance as well as guide updates. The [ordinary-account checkpoint](../qa/2026-11-21-prelaunch-boundaries.md) records both results.

## 2026-11-21 — Ordinary session and concurrency baselines

Re-ran Home lifecycle, profile/settings and search/detail with an ordinary
account, and verified the two purge UI selectors against the updated backend.
All five passed. Home verifies API-visible permanent deletion through native
and API Trash absence and an asset 404. Five separate original requests
returned complete cleanup receipts after restart. The session boundary
baseline retained two failures. Changing API origin tests a different
environment, and token revocation with valid offline eligibility retains
local notes. App/API diagnosis confirmed both behaviors. Automatic fixture
correction remains open.

The credential-free hosted JPEG and network-response suites passed 26 cases
with verified Thread Sanitizer instrumentation. Four fixture-backed daily UI
selectors also passed. Import-bridge and CI work remain open.

Ordinary-account Chat passed native send and API/SSE reply and reconnect
checks. A separate account received 403 on detail, messages and events.
Native late-reply presentation, native reconnect and account-switch
acceptance remain open. Onboarding passed empty-note cancellation and failed
library-note/Flow resume. Autosave closed the editor and advanced the guide
to Explore before explicit finish. The full sample was saved, and the timing
bug is queued for Task 3. First-use registration and the full Spark/Merge
loop remain open.

The [checkpoint](../qa/2026-11-21-prelaunch-boundaries.md) records the exact
scope, original Merge failure evidence and remaining first-launch gates.

## 2026-11-21 — Ordinary-account purge UI checks

The actual Trash uses durable local NOTE identities. Two older cloud-focused
UI fixtures now resolve the test's local row by its unique content marker and
select native buttons explicitly, while retaining separate API assertions for
the remote asset. Both exact selectors passed with an ordinary account, including
restore/retrash while deletion confirmation is open. Product code is unchanged.
The [live checkpoint](../qa/2026-11-21-purge-recovery.md) separates these results
from remaining first-attempt soft-delete and backend erasure gates.

## 2026-11-21 — Atomic local purge recovery

The old permanent-delete transport sent neither the displayed baseline nor a
stable request key and accepted any successful envelope. It now sends a frozen
manual intent owned by the local NOTE transaction, checks exact erasure evidence,
and clears the intent with the local row. Reusing the NOTE transaction also
prevents a separate journal from losing its association after a crash or pull.
The former unconditional publisher/callback methods were retired.

A gated regression reproduced normal synchronization reporting localFailure
when a purge started during its manifest request. The coordinator now leaves
manual purge ownership intact. Account/environment, local generation and current
session checks prevent old results from removing a newer or another account's
copy. A proved absent target has its own terminal path; generic 404 stays unknown.
Evidence and remaining launch gates are in [purge recovery](../qa/2026-11-21-purge-recovery.md).

The review follow-up fences the rejection branch before local mutation and
treats manifest/detail observations overtaken by completed purge as superseded.
Gated tests reproduce both pending and already-removed rows, with delayed detail
404 and success. Full CoreFlow 1,099 and hosted networking 19 pass.

## 2026-11-21 — Durable association writes and editor hydration

Replaced pair-only Link/Unlink requests with retained operation identities and
exact association receipts. Both editor and popup use the same async transport;
the file journal runs outside MainActor and session generation is rechecked
around awaits. Lost or malformed receipts keep the frozen request; an old unlink
cannot acknowledge a replacement association.

Real ordinary-account UI exposed related links being overwritten by later body
hydration. The existing store now loads links after identity hydration, rejects
superseded reads and preserves draft content. Removed the duplicate View loader;
local/server mapping retains association ID, preview, author and avatar. A UI
test also incorrectly treated the documented local-note callback ID as a server
ID; it now resolves its uniquely created server note without changing product
identity semantics. Focused behavioral tests and both real editor flows passed;
full gate results and remaining production scope are recorded in
[Link acceptance](../qa/2026-11-21-link-lifecycle.md).

Checkpoint review then found body autosave retiring the only initial related
read. Gated tests reproduced that race and a second omission: dropping a read
after a link mutation also discarded unrelated existing links. Reads now carry
their own identity plus acknowledged exact-instance changes; their completion
combines both without repeating the GET. Newer reads, hydration and explicit
replacement still reject old delivery. Create/delete during a delayed read,
create/delete ABA, and GET observing a committed create before its ACK are covered;
the same association ID cannot duplicate a row when preview metadata differs.
All 83 editor store tests pass. Review follow-up and the final complete gate pass:
CoreFlow 1,089 including six live APIs with zero skips, editor 76, App 101, three
build configurations and all six exact UI selectors.

## 2026-11-20 — Chat ownership and repeated work

Reproduced overlapping/retired response publication, redundant burst reads,
duplicate-event regressions, old-source failures hiding new waits, send ACKs
skipping unconsumed events and late retry acceptance reopening completed replies.
Added owned read/stream identities, a coalesced trailing read, synchronous account
retirement and source-specific delivery tracking. Existing pagination and compact
attachment/visibility/avatar behavior remain covered.

Moved SSE framing to the existing response queue and replaced View-time sorting
and formatter creation with prepared display values. Removed the old conversion
entry point rather than maintaining a second rendering path. Replaced one
manager source-substring test with hosted behavioral coverage. Focused tests and
five existing Chat UI cases passed; broader verification and real-account scope
are tracked in the [execution evidence](../qa/2026-11-20-chat-execution.md).

## 2026-11-20 — Scope refined for first launch

The user clarified that Chorai has not launched and old-version data migration
is not a goal. Removed the planned baseline-app overwrite exercise and elevated
production NOTE write readiness from a later project to a launch requirement.
Ordinary first-use, current-session persistence and account isolation remain.

Source inspection identified the next client work in Chat: SSE parsing on main,
View-triggered date parsing/sorting and overlapping message responses without a
request generation check. Added characterization and targeted optimization work,
plus Swift/SDK callback/cancellation auditing and original-image I/O limits.
Recorded the existing import Action/source-state/archive/outcome recovery gap
and kept Merge failure investigation and release acceptance explicit. These are
planned changes and audit findings, not newly reproduced defects or performance
claims. Updated the [first-launch plan](../superpowers/plans/2026-11-20-post-swift6-integration.md)
and current execution page; executable code is unchanged.

## 2026-11-20 — Main delivery and next-stage investigation

Committed the complete Swift 6 migration and local integration follow-up as
`9ccbeea`, then pushed normally to `main` under the user's explicit instruction.
Fresh verification passed all three configurations, 1,071 CoreFlow tests with six
explicit live-API skips and zero failures, 76 editor, 79 hosted, 18 gate-runner
checks and six exact editor UI flows. No staged source changed during the run.
Personal Xcode state and the unrelated Go binary deletion were preserved.

Investigated the next work against current code: the concurrency runner has no
repository CI wiring yet; the latest real UI acceptance used an administrator;
the six live API cases need protocol-specific ordinary sessions; retained-data
upgrade has not been exercised; an earlier provider failure remains unattributed;
and Go explicitly restricts the local sync protocols to dev/test. The
[next-stage plan](../superpowers/plans/2026-11-20-post-swift6-integration.md)
orders these checks without changing execution semantics or enabling production.
The [delivery record](../qa/2026-11-20-main-delivery.md) separates fresh results
from prior real-backend evidence. Plan tasks remain unimplemented.

## 2026-11-20 — Local Go integration follow-up

Investigated the three failures excluded from the Swift 6 checkpoint. Native/DOM
measurements show the edited Merge line inside the viewport; only the earlier line
of its multiline accessibility paragraph was clipped. The regression now measures
the actual rendered replacement text, retaining selection/save/relaunch assertions.
No production editor scrolling or generated assets changed. Home/Trash fixtures now
authenticate and synchronize into the actual scoped note store, with exact cancel
and failed-delete request counts.

Real Go integration exposed additional client defects. The exact authenticated administrator
bypass response is accepted for online product entry, including the scoped note
library when connected; it creates no offline grant and token rejection cannot
retain that online authorization. Explore's recovery button uses the existing
onAccent color so its title is readable. Home removal of a `local-note:` identity
now uses the existing local lifecycle transaction and guarded sync coordinator,
including durable Trash state when the server is unavailable. Startup diagnostics
also found an idle comment store publishing redundant changes during view creation;
closing an unopened/already closed store is now a no-op, while active-read revocation
still closes immediately and rejects late responses.

Model/offline/store regressions, failing-then-passing hosted access and lifecycle
tests, and screenshot OCR cover the changes. Real lifecycle/navigation acceptance,
Local/Production builds and final review are
tracked in the [live integration record](../qa/2026-11-20-ios-live-integration.md).

## 2026-11-20 — App and test targets adopt Swift 6

Migrated App networking, UI state owners, service adapters and both Xcode test
targets after the editor/CoreFlow checkpoints. Network/authentication state and
publisher lifetimes are MainActor-owned; response decoding and async service
mapping retain their existing background execution. Added a Sendable value bridge
for Combine and kept the specialized upload-termination/security-scope drain.
Typed optional UI callbacks preserve action absence; WebKit/keyboard cleanup and
XCTest lifecycle now express their owning actor.

Removed unchecked service conformances where compiler-checked stored dependencies
suffice. Locked test transport/result state without weakening business assertions.
The original 1,484 test methods remain; 16 Swift regression methods were added
across the migration. The formal gate now enforces Swift 6 in all nine Xcode
configuration pairs and rejects first-party concurrency warnings that legacy SDKs
can emit even on successful compilation. Final verification passed all three builds,
1,067 CoreFlow cases (six unchanged skips), 76 editor cases, 78 hosted cases,
18 runner checks and six exact editor UI flows. All 47 selected feature flows
passed. Independent
review found two gate defects (incremental warning escape and ordinary identifier
false positives); both were fixed with failing-before/passing-after tests. The
corrected gate recompiles into fresh temporary products while retaining downloads.
A cold run exposed local disk exhaustion; package products are now released
before Xcode builds, and App failure bundles survive temporary-product cleanup.
Both changes have regression coverage. After freeing only task-generated products,
the complete cold gate passed, including all five previously failed hosted cases.
Final verification and the review disposition are tracked in the [migration validation record](../qa/2026-11-20-swift6-migration-validation.md).

## 2026-11-20 — CoreFlow Swift 6 boundary

Migrated CoreFlow and its tests to Swift 6 after characterizing date parsing,
synchronous read-cache invalidation and persistent transaction behavior. Retained
legacy ISO8601 parsing inside one private lock; made read-cache destruction
MainActor-isolated; required Sendable transaction captures without changing the
private Core Data queue or business guards. Test lifecycle/helper isolation and
immutable captures preserve all existing cases and assertions.

The package now requires Swift tools 6.2 for isolated destruction, retaining iOS
16/macOS 13 deployment floors. Full CoreFlow 1,067 cases (six existing live-API
skips), editor 76, hosted App 73, twelve exact simulator flows and all three build
configurations passed. Fixed runner JSON parsing when SwiftPM emits a wait message
on stderr. Evidence, trade-offs and remaining App scope are in the
[CoreFlow validation record](../qa/2026-11-20-swift6-coreflow-validation.md).

## 2026-11-19 — Home row dependencies, local thumbnail reuse and legacy HTML

Removed the unused whole-library observer from NotesCard while retaining its own input, actions, guidance and preview lifetime. Added a library-authorized thumbnail identity and background media-reference worker; the app reader shares verified image work, limits actual running pipelines, bounds decoded bitmap retention, and rejects canceled or obsolete scope/body/lifecycle results. Existing immutable attachment and file-integrity contracts remain authoritative.

Moved HTMLTextRenderer's exact legacy transformations to the existing preview queue/cache through HTMLTextReader. Stable card IDs and exact supplied inputs allow reuse across appearance and consumers; public/anonymous supplied text remains supported, without a new data-fetch authority. Existing caller styles and line limits remain intact.

Real SwiftUI row regression reproduced the former extra evaluation. Image, text and hosted-view regressions pass in the focused 20-app/38-CoreFlow run. Final suite/build/UI/review outcomes and the synthetic cold/warm measurements are maintained in the [validation record](../qa/2026-11-19-ios-render-image-text-validation.md).

Independent review then identified repeated identity-stage record hydration, main-actor remote-reference hashing and a stale guidance halo. Added runtime regressions and fixed all three: reuse the already-published body, keep reference binding/indexing on the bounded media worker, and observe guide decorations separately. Final CoreFlow1056 (six live-API skips), App73 and both scheme builds pass; editor76 passes. The validation record explicitly retains the old empty-Trash fixture and physical-device coverage limits.

## 2026-11-19 — T1 preview execution and ownership

Moved Library/selection/Flow/Explore/Spark previews to one scoped reader, including plain-text and accessibility transformations. Local projection now carries its original scope and body revision. The bounded parser queue retains capacity until canceled synchronous work actually ends; replaced generations cannot return stale values.

Added an app-hosted Local test target. Runtime regressions cover local/remote separation, stale results, thread placement, cancellation, real concurrency and local projection. CoreFlow: 1031 tests, six skipped, zero failures; initial app run: eight tests passed, with the isolated-fixture regression added afterward. Measurements and unmeasured items are recorded in the linked baseline. Subsequent implementation and validation are recorded below.

## 2026-11-19 — T2 response decode and detail cancellation

Added an injectable isolated HTTP session and a serial decode queue; moved generic/raw/upload interpretation off main and final delivery onto main. Kept credential-exchange errors and eager mutation semantics. Detail GET starts at subscription and owns cancellation; existing shared reader retirement now reaches URLProtocol.stopLoading. Sensitive response/header/body logging in touched paths was removed.

Runtime tests first failed on main-thread decode, eager detail creation, missing transport cancellation and loading ordering. After implementation, app tests 17/17 and CoreFlow 1031 (six skipped) passed. Cancellation tests also prove one canceled reader does not invalidate the other's shared result.

## 2026-11-19 — T3 JPEG execution and selection lifetime

Added one serial native JPEG preparation queue. Migrated profile images (0.82), Chora avatar (0.88) and note camera (0.9), with selected-image/task/account checks before upload and publication. Queued cancellation releases payloads; synchronous running work keeps its slot. Existing PhotosPicker data and local thumbnail behavior stay on their existing paths.

Six new runtime tests pass: non-main encoding, original JPEG output/quality/orientation, cancellation, bounded real concurrency, queued image release, encoding errors and synthetic 12 MP timing. Caller/source-contract integration is validated separately.

## 2026-11-19 — T4 shared resource validation

Replaced per-open synchronous hashing with a non-main validator actor and a shared in-flight/success cache. WK setup waits for validation and rejects results for torn-down attachments. Failed validation preserves resource_validation_failed and never loads a page. BlockNoteEditor package: 66 tests passed, including cache/cancellation/failure and real WebKit focus, merge, navigation and image runtime tests on macOS.

## 2026-11-19 — T5 ordinary-note drain and final save

Introduced attachment-specific drain/close handles and a persistence session retained by the local notes owner. Replaced view-owned final flush/unregister with lifecycle-owned drain then save. Scope transition now pauses sync, saves with the original scope and uses the latest target; failure retains dirty sessions and blocks old-content presentation with Retry.

Delayed-drain, teardown-after-disappear, inactive/resume, scope change during save, failure/retry, replacement-binding and old-snapshot tests pass. The last test first reproduced a real old snapshot being accepted after editor rebuild; the request now captures and validates its original instance. App host 31/31, BlockNoteEditor 68/68, affected root contracts 8/8 passed. Full CoreFlow's one outdated root-branch text assertion was updated without changing navigation expectations. Simulator regression run is recorded separately.

## 2026-11-19 — T6 ordered editor bridge worker

Moved complete standard-profile bridge computation into one stateful worker per attachment; kept command/snapshot/event delivery order and focus reconciliation. The mailbox retains accepted work through teardown, bounds task creation to one drainer, and releases payloads as they leave the queue. Merge remains temporarily synchronous pending T7.

BlockNoteEditor 76/76, app host 31/31, CoreFlow 1031 (six skipped) passed. Four dedicated simulator editing/failure/image/compatibility flows passed. A 1000-block, 40-revision burst with four snapshots exercised the real adapter: 1090.44 ms total on macOS Debug, peak 47 queued entries / 5,361,600 estimated payload bytes, zero pending after drain. This is one stress observation, not p95 or process peak memory. An earlier fixture without props/children skipped adaptation; its 45 ms result is excluded.

## 2026-11-19 — T7 Merge conversion and original-actor retirement

Implemented network freeze → accepted-event drain → local persistence → lifetime invalidation before moving Merge bridge work. Preserved the exact attempted save request across this transition. Added a pure codec worker, versioned projection/conversion and per-action snapshot completion. Failure retains the original editor/store; repeated actor changes activate only the latest requested target.

Regressions additionally reproduced canonical ACK replacing queued bridge input, and bridge retry losing Merge profile/stranding pending conversion. Canonical reprojection now waits for the bridge watermark; retry preserves profile/URLs and rebinds the new owner's retained body. Back completes pending tags before snapshot capture as specified, including snapshot failure; the prior UI assertion is updated to expect the retained tag chip.

Before Merge bridge activation: 91 focused CoreFlow tests and 11 app lifecycle/conversion tests passed. After activation: CoreFlow 1039 tests (six live-API skips), BlockNoteEditor 76 tests and app host 42 tests passed. Simulator Merge flows and final independent review are recorded in the validation record.

## 2026-11-19 — Final review corrections

The independent review found four important boundary failures. Deterministic regressions reproduced each before the fix: overlapping hashless preview inputs canceled each other's readers; profile picker callbacks could replace the image during save; canonical Merge reprojection could outrun body events accepted after a fixed drain cutoff; and a hidden pending/failed Merge editor did not prevent reopening on stale state.

Preview flights now retain independent immutable versions and only the latest flight updates the cache. Profile launchers and bindings enforce the existing save lock. Merge rechecks the live mailbox before sealing; hidden editors block reopening while draining and retain their original owner for explicit retry on failure. The focused app run passed 29 tests. Final full-suite/build/UI results and remaining limitations are in the [validation record](../qa/2026-11-19-ios-execution-validation.md).

Complete-concurrency checking also identified WebKit bootstrap/callback isolation declarations. These now explicitly belong to MainActor; the existing navigation test follows that actor. No Swift language mode or minimum deployment target changed.

## 2026-11-19 — Canonical Merge, large Library lists and shared reads

Moved remaining clean-draft decoding into the per-job Merge worker, with bounded byte-exact decode reuse across initial preparation and editor projection. New gated tests cover initial loading, retirement, clean conflict and explicit reload while new edits arrive.

Introduced a Library-owned background projection and coalescing drainer. Bulk mapping/date formatting/sorting leave main; both display and committed-note batch publication use linear merges. Added scoped missing-note download sharing, chat/detail transport reuse and public-profile request ownership. No Swift version, deployment target, API, storage schema or generated editor resource changes.

CoreFlow 1050 tests (six live-API skips), editor 76 and full app 58 passed. A denied profile entry also retires an earlier owned-list projection, verified RED→GREEN. Synthetic 1000-row/200-change list update p50 fell from 12.11 ms on main to 2.23 ms including the worker round trip; the main publication measured 0.075 ms without layout. Final review/build/UI results and measurement limits are tracked in the [follow-up validation](../qa/2026-11-19-ios-merge-home-read-validation.md).

The final independent review identified early loading completion during first offline list projection. A gated test reproduced the false empty state; loading now awaits the existing drainer and then rechecks the mode/generation. Full app regression passed 58/58 with complete-concurrency diagnostics. The review introduced no further deferred minor items; baseline limitations remain documented.

## 2026-11-20 — Complete concurrency checks and Swift 6 editor pilot

Persisted complete checking for every App/test configuration and both CoreFlow
targets while retaining Swift 5. BlockNoteEditor production and tests now use
Swift 6; iOS 16 and the explicit UI/worker execution boundaries are unchanged.
The first full editor run passed all 76 existing tests without source workarounds.

Added `make check-concurrency` to verify resolved settings, run package suites and
build Local, Production and Release. An explicit simulator UUID adds App-hosted
and six focused editor UI regressions. The command never forces a language mode
or concurrency level on the compiler command line, so it exercises the committed
configuration. Existing Swift 5 warnings remain visible future migration work.

The [plan](../superpowers/plans/2026-11-20-swift6-editor.md) and
[validation record](../qa/2026-11-20-swift6-editor-validation.md) capture scope,
test/build evidence and remaining limits.

Independent review found that a stale UI selector could silently omit a case.
The runner now requires a passing xcresult entry for each selected identifier;
five regressions first failed, then the full six runner tests passed. Final
verification: CoreFlow 1056 (six intentional skips), editor 76, App 73, six focused
UI cases and all three builds pass. The existing Merge paragraph-clipping test
still reproduces its documented pre-migration failure and remains outside the
focused lifecycle gate; its assertion was not changed.

## 2026-11-21 Ordinary-account sync fixture

Made the opt-in M2 transient recovery case self-contained: persist a pending request after a pre-transmission transport failure, reopen SQLite and retry the frozen identity against the actual API. Full CoreFlow passed 1071 cases with all six live cases enabled, zero skips/failures. This is test infrastructure only; final production NOTE composition and backend process-interruption acceptance remain open. See [checkpoint](../qa/2026-11-21-ordinary-note-sync.md).

- 2026-11-21: Started first-launch Link/Unlink recovery integration. Preserve exact link identity and frozen request identity across retry/relaunch; keep journal I/O outside MainActor and current account ownership around awaits. Source and live acceptance remain in progress.

## 2026-11-21 Ordinary session and account boundaries

Corrected the cross-origin outage and no-grant revocation fixtures, verified offline logout and exercised a late response across two real ordinary accounts. A loopback test forwarder holds responses after the backend commits and can lose an acknowledgement at a fixed origin. The DEBUG phone sign-in entry uses existing session admission. The product access and note synchronization state machines required no change. See [ordinary session recovery](../qa/2026-11-21-prelaunch-boundaries.md#ordinary-session-recovery).

## 2026-11-21 Recovery fixture review

Replaced marker-based cleanup in the new session cases with exact creation ownership and frozen teardown commands. The test proxy observes writes before forwarding, including keyless attempts and failed transport. The updated ordinary UI selectors check the reopened photo's rendered bounds and fallback, and observe B's own synced editor before and after release of A's held response. [Fixture verification and pending live acceptance](../qa/2026-11-21-prelaunch-boundaries.md#recovery-fixture-review).

## 2026-11-21 Bind the recovery fixture to its local note

A valid create receipt can belong to another queued note on the same account. The ordinary recovery tests retain candidate receipts until the exact current actor, API origin and local editor ID acknowledge a matching server asset. A DEBUG readout observes the existing library under an explicit recovery-test flag. Missing ownership leaves cleanup unresolved. See [recovery fixture review](../qa/2026-11-21-prelaunch-boundaries.md#recovery-fixture-review).

## 2026-11-27 — Ordinary runtime acceptance and wrapped input fixture

The current prod API passed all six ordinary live synchronization cases and the two existing ordinary UI paths in separately qualified runs. Long wrapped text exposed unreliable shortcut positioning in the UI append fixture. It now taps the exact rendered body's lower area once before keyboard focus; the original whole-body assertions remain. Added a focused wrapped-body regression to the release selector list. Two affected fixture flows and 23 gate-runner tests passed; application code and editor resources are unchanged. [Evidence and exclusions](../qa/2026-11-27-ordinary-release-runtime.md). All owned fixtures were erased. Final screenshot/HTTP inspection separately confirmed an unauthenticated remote-background load returning 401; rendering remains blocked and will require a scoped download fix. The remaining cross-client/Merge conditions also stay open.


## 2026-11-27 — Scoped remote background display

A real ordinary-account reopened editor sent an anonymous media request and displayed no background despite saving the correct reference. Reused the existing scoped authenticated download, moved preparation off-main, rejected stale/cancelled results and included eligibility in task identity so the same session can recover. Actual pixels then exposed aspect-fill layout expansion; a hosted 160-to-300 width failure was fixed by constraining drawing to the proposed body bounds. Ten hosted tests and sixty affected source contracts passed; the existing concurrency gate and three configurations passed. The final ordinary UI selector and both reopened/recovered screenshots pass with the image inside the body bounds. The [bounded QA record](../qa/2026-11-27-background-display.md) owns these results and cleanup qualification. The server's media permissions and saving protocol remain unchanged.

## 2026-11-27 — Full ordinary document across Web and native

Added an explicit-fixture UI test for the same owned asset from Web through native and back to Web. The test preserves all retained structured fields, exact sync baseline, metadata and media bytes, and checks full image viewport containment. Earlier selector/record-filter failures and a passing-but-offscreen screenshot are retained; the final attempt passes XCTest and visual inspection. Application source and the generated editor resource are unchanged. Normal signed build and concurrency diagnostics passed. [Bounded evidence and cleanup ownership](../qa/2026-11-27-cross-client-note.md).


## 2026-11-27 — Keep acknowledged Spark identity through hydration failure

The actual network/store regression reproduced a second paid POST after the first successful acknowledgement's card read failed. The adapter now carries that identity and the existing store adopts it before exposing result-only retry. Root/child and restart regressions, one hosted transport case, the concurrency gate and the explicit ordinary-account UI case pass. The first UI entry failure is retained; its readiness wait was corrected without changing production navigation. Exact request/ledger evidence, backend discovery-to-erasure correction and remaining unknown-outcome boundaries are in the [QA record](../qa/2026-11-27-spark-ack-recovery.md).

## 2026-11-27 — Retain Spark identity before dispatch

Unknown replies previously cleared pending state or guessed a recent history entry. The persisted operation now carries an explicit UUID/source/parent, exact error context, and acknowledged activity ID. Retry/relaunch use same-key POST or exact GET; storage and scope checks reject unsafe continuation. Review exposed and closed corrupt-record deletion by broadcasts, acknowledgement loss on hydration 401, hidden retry after browsing, depth overflow, and a CAS conflict whose Retry did not reload the winning record. Original REDs, 86 focused regressions, hosted transport, actual ordinary UI and final concurrency qualification are kept in the [bounded QA record](../qa/2026-11-27-spark-unknown-recovery.md).


## 2026-11-28 — Recover requested Chat sends without losing the composer

The actual composer regression reproduced text loss before an acknowledgement.
The manager now retains and scopes the original requested send, persists its key
before dispatch, and clears only an exact successful receipt. A two-view regression
also reproduced a fresh UUID after another view had already acknowledged the send;
that path now replays the original identity. Review found a raw/normalized length
mismatch, and a separate red regression caught Foundation trimming U+200B from a
valid Go receipt. Both use the backend normalization rule while preserving input.
The existing one-reference API limit is now explicit instead of silently dropping
additional selected notes. The two synthetic Chat cases join the fixed UI gate;
ordinary local recovery, source-bound checks and retained failed attempts are
recorded in the [QA record](../qa/2026-11-28-chat-send-recovery.md).
