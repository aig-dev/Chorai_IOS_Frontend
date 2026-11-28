# Home confirmation dismissal runtime warning

2026-11-29. Product base: `4d0477300c979e17c041a1ce104df974a8dbe8ba`. This follow-up changes only `OwnedCardActionStore.dismissRemovalDialog()` and adds one observable-state regression. The existing 14 UI selectors and their functional assertions are unchanged.

## Cause and correction

The warning was retained in three prior runs. Its original runtime timestamp is 03:13:52.001 +0800, immediately after confirmation and before the test opens Trash. The normal xcresult warning exposed only zero-address frames. Exporting its existing simulator log archive recovered the backtrace; the arm64 product UUID `EECA269D-63A9-33CD-B61A-87554D32FA6F` matches the retained binary. Symbolication identifies `removalTarget.setter`, `dismissRemovalDialog()`, and the confirmation binding closure in `OwnedCardActionHostModifier.body(content:)`.

The system binding can reconcile a dismissal after Confirm already cleared the target. Writing `nil` to the observed `@Published` property still emits a change. The method now returns when the visible target is already absent. It keeps the pending exact target, immediate MainActor behavior, Cancel/replacement/session invalidation and the original removal service. No asynchronous delay or warning suppression was added.

## Verification

- Before the fix: 15 action-store cases ran; the new regression failed at four publication assertions. Existing cases passed.
- After the fix: the same 15 cases passed, with zero failures. Repeated system dismissal publishes nothing, and the captured target still produces exactly one removal.
- The unchanged Home removal UI case passed on a fresh simulator, with zero runtime warnings; it confirms the note disappears from Home and remains in local Trash when synchronization is unavailable.
- Local UI-test and Production simulator builds passed from one frozen source. Ordinary existing build warnings are retained; complete warning-free compilation is not claimed.
- The same frozen candidate passed the complete fixed 14-case UI list: zero failed/skipped/missing/duplicate cases and zero runtime warnings. A separate fresh simulator was used; both task devices were removed and all 28 pre-existing device identities/states remained unchanged.
- The existing gate verified both package manifests and all three App/test configurations retain Swift 6, complete concurrency checking and iOS 16. Both build logs passed its first-party concurrency-diagnostic check. This is not a rerun of the entire `make check-concurrency` suite.

Evidence is retained in the task-owned `native-home-warning-20261129` directory. The initial settings-only command used a separate package cache and began dependency fetches; its interrupted result is separate from the pinned-dependency check. Final verification matched 2,567 frozen source files, 847 current build inputs, 87 Local and 82 Production product files, exact selected cases and 54 evidence-file hashes. No new signed or unsigned device archive was produced for this change.

## Boundary

This closes the demonstrated dialog state-publication defect; it does not change database writes or privacy policy. Live API/cross-client acceptance, physical-device qualification, HTTPS Merge media, distribution signing and the three privacy P0 items remain separate. The earlier [14-case result](2026-11-29-native-ui-gate.md) keeps its original warning and test history rather than being rewritten as a warning-free run.
