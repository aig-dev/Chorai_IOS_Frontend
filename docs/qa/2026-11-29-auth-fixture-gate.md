# Current account-entry gate and signup return focus

2026-11-29. Native base `c7c7579060b493adb9cbe50514f4316fdd9e9c5d` plus the six source overlays recorded in this gate. The final local gate passed; release-wide conditions remain open.

## Current contract and retired fixtures

Signup uses Product Access Code preflight followed by the atomic registration/access pair. The August change `f0fd90f8861af56717c48acbbaaf4c52ddaa4716` deliberately removed signup-time referral redemption. The authenticated Invitations & Credits page remains supported.

The disconnected DEBUG signup-invitation route and its five UI cases are retired, not passed or skipped: `testSignupInvitationBlankCode`, `testSignupInvitationInvalidCode`, `testSignupInvitationPartialSuccessAndRetry`, `testSignupInvitationValidAndTransportFixtures`, and `testSignupInvitationContinuePartialFixture`. The unused public `InvitationRegistrationStore` is unchanged; its unit coverage is not evidence for the current signup UI.

The retained referral fixture now rejects unexpected actor/code input, fails its first redemption, and succeeds on Retry in the same mounted store. The UI checks preserved code casing and pending intent after failure, successful retry cleanup, and separate Discard cleanup. It does not claim live referral settlement.

The auth fixture now uses the actual `ChoraiWelcomeView` boolean navigation inside an unbound `NavigationStack`. The welcome destination consumes the existing `authEntryOverrides`; absent overrides retain the exact live preflight and Keychain defaults. The parallel typed-path fixture router is gone.

## Product defect and correction

Both Change email and native Back reproduced a visible keyboard covering Continue on return to the email step, including after the fixture adopted the production navigation composition. Exact geometry and recordings distinguish this from a missing keyboard or an outgoing page remaining visible.

Signup previously requested focus after a fixed 370 ms (50 ms with reduced motion). The retained lifecycle trace showed an incoming focus request overlapping the outgoing page's disappearance. Clearing focus on disappearance, clearing it before navigation, explicit responder resignation, and one shared focus binding did not resolve the observed geometry and were withdrawn.

The final change requests focus from a small, private UIKit appearance callback instead of a fixed-duration task. It follows the existing appearance-anchor pattern in `SideMenuView`. The callback updates with the current view, clears on dismantle, and checks that its view is in a window; the existing busy guard and per-page focus/password visibility remain. No registration, persistence, access or referral transport contract changed. The callback is based on UIKit's [viewDidAppear lifecycle](https://developer.apple.com/documentation/uikit/uiviewcontroller/viewdidappear(_:)); the regression, rather than the API description alone, establishes the corrected return behavior.

The text replacement helper also had a distinct input problem: a tap could put the caret in the middle, so repeated backspaces produced a duplicated email suffix. A long press subsequently moved the caret without exposing Select All. The final helper uses native triple-tap selection, verifies the complete old and new values, and keeps the keyboard geometry/hittability assertions before and after editing. The already-restored invalid access-code case asserts the exact restored value instead of redundantly retyping it.

## Verification

| Check | Result |
| --- | --- |
| Selected auth/access/registration/referral CoreFlow and source contracts | 54 passed, zero failed/skipped, executed from the frozen source |
| Focused real-navigation fixture checks | 4 passed, zero failed/skipped/runtime warnings |
| Full current account-entry UI gate | 21 passed, zero failed/skipped/missing/duplicate cases or runtime warnings |
| Local UI-test / Production simulator builds | Passed; 87 Local and 82 Production product files verified |
| Swift 6 checks | Persisted complete checking and iOS 16 settings unchanged; final build/unit logs pass the existing first-party concurrency diagnostic policy |

The full gate contains the original 20 current-contract cases plus the native Back regression: 13 account-entry flows, seven private-beta cases, and one referral recovery case. It covers complete signup, send failure/retry, verification recovery, password mismatch and visibility, interest limits/skip, large-text dark appearance, login validation, navigation/draft preservation, and preflight rejection/cancellation. All selectors are matched individually; no UI pass is inferred from a test count alone.

Original results remain separate: the obsolete signup sample and strengthened referral test failed 0/2; the first current 20-case run was 18/2. Failed focus probes and the canonical-shell/native-Back reproductions remain retained. The first appearance-callback run passed both layout checks but failed the text-selection helper; it is not counted as a full-flow pass. The final four-case run completed replacement, Continue and old-code clearing on both return paths.

The first Production build returned zero but printed contradictory command-failed-with-exit-code-zero diagnostics. Its log and products remain retained. A same-source incremental build with an xcresult reports success and zero structured errors; this does not diagnose the tool issue or erase original warnings. Existing unnecessary-await and test-runner SDK linkage warnings are recorded separately. An initial UI-build sandbox denial and a rejected intermediate probe compile are also excluded from successful validation.

Evidence is retained in `native-auth-gate-20261129`: full logs, xcresults, source/product manifests, snapshots of failed candidates, and task-simulator cleanup receipts. The frozen snapshot contains 2,571 base files, with six changed source files and 2,565 unchanged Git blobs/modes. Every task simulator was removed; the 28 pre-existing device identities/states and ten protected workspace files remain unchanged. This is not a rerun of the entire `make check-concurrency` suite.

## Release boundary

All UI data/services are synthetic. No real account credentials, external email or OAuth provider, live registration, or live referral settlement were used. The earlier legal-entry failure record is unchanged; retirement of the disconnected tests does not convert it into an original pass.

The existing `9e7c4d0` device archive predates this product change. This gate does not qualify a new device archive, signing, distribution, HTTPS multi-image Merge, the final deployment combination, a distinct writable rollback target, or the three privacy P0 items. The overall release goal remains open.

Subsequent artifact-only follow-up: the same product commit now has a [qualified unsigned device archive](2026-11-29-auth-device-candidate.md). This leaves the original gate and its boundary at execution unchanged.
