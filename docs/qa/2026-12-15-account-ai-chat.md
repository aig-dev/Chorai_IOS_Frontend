# Account AI choices, recovery and chat clearing

2026-12-15. The iOS base was `9cbbb92` with the existing deletion work still
uncommitted. Xcode 27.2 (27B52) ran the Debug app on the dedicated Chorai
Deletion QA simulator, iOS 26.2, UUID `92B0E79F-5CC5-4C70-B391-A9253B5DD786`.
The joint run used an isolated Go server on loopback port 53484 with PostgreSQL,
synthetic actors and controlled CONTROL acknowledgements. The agent model was
disabled. The checks below establish account, request and display behavior.
The backend team measured provider calls in its separate controlled service tests.

## G02 and G04

The [first notice](2026-12-15-account-ai-chat/notice.png) opens before any
generation request. The app renders the live title, summary, data categories and all named services
with their policy links. The tested notice digest was
`486b3e020e40f98dae130de10dd37d940d58bea844b68da211880a3b4ae29186`.
The first run of an earlier loopback harness exposed a shorter test-only
disclosure. The joint acceptance used the restarted server with this digest.

| Step in testCrossDeviceDecisionsAndChat | Observed result |
| --- | --- |
| iOS cancelled the first Chora notice | The composer retained the draft |
| iOS explicitly enabled AI and checked the current state | Revision 1 on, change `2047f933-5d60-41ac-ac1a-ee92abc1d863`. The Web client could send directly |
| Web withdrew | Revision 2 off, change `32ae5072-42e6-4a19-ad67-6ef05791ae4b`. iOS showed the enable action again and retained the unsent text |
| Web re-enabled | Revision 3 on, change `8a22ac02-a935-40d9-9d83-a247a3e33a8e`. The next explicit iOS send showed the new bubble without another prompt |

`testAccountDecisionAndClearWithIsolatedGo` verified withdrawal in Settings →
AI processing. `testSparkAndTextMergePreserveSelectionWhenAIIsOff` created two
ordinary private notes while AI was off. From an actual note menu it opened Spark
and text Merge, cancelled each notice and checked the retained Spark retry and
selected Merge source. No live provider results were requested.

The hosted NetworkResponseExecutionTests exercise a pending state, a changed revision
between review and Continue, withdrawal when the notice is missing, a mismatched
digest despite an effective flag, a late response after account replacement,
lost PUT response, and an explicit retry after reconstructing the flow. The
retried PUT matches every original field. An acknowledgement alone never runs
the waiting action. CoreFlow tests also cover restoration of pending Spark and
Merge attempts and reusing their original key only on explicit retry.

## G05

`testAccountDeletionFromSettingsAndFreshRecoveryAfterRelaunch` used the
loopback iOS fixture. Cancelling issued zero requests. The explicit request
signed out the app. The fixture returned 2026-12-31 01:23:45 UTC as the
deadline. [Ordinary sign-in](2026-12-15-account-ai-chat/login.png) showed Check
deletion status and performed no restore. The app required fresh verification
and [a second explicit decision](2026-12-15-account-ai-chat/recovery.png),
then returned to signed-out login. Recovery copy says AI stays off.

`IsolatedAccountDeletionTests/testPhoneDeletionAndRecoveryAgainstIsolatedGo`
also passed with a separate real Go account. It checked local session retirement,
403 on ordinary login, explicit fresh recovery and subsequent login and logout.
The hosted `testDeletionRecoveryRequiresFreshPendingIdentityExplicitConsentAndLogin`
exercised a success and an expired 410 response, each without automatic sign-in.
The controlled-clock Go result is recorded separately in the backend repository’s
`docs/evidence/2026-12-15-recovery-boundary.md`.
Final account cleanup and physical data erasure remain outside this check.

## G06 and G08

The initial red `testOwnerClearDiscardsInFlightLastPageAndPreservesDraft`
reproduced stale page 4 replacing the cleared history. It now observes page
requests 1, 1, 4, 1, keeps the draft, rejects page 4 and accepts a fresh empty
page followed by new messages. Additional hosted tests cover a clear between
two page reads, late list previews, another conversation, account replacement,
wrong acknowledgement and a 409 requiring a new confirmation.

The paired simulator and browser test used conversation `cnv_c5004ea1-fce8-45`
for Chora and `cnv_bbc7aacf-84e5-41` for the human chat. The following event
identities were matched to the backend database.

| Action | Event | Through message | Clear request |
| --- | --- | --- | --- |
| iOS cleared Chora | 68 | `msg_ed0337b1-46b5-46` | `5e623582-aa95-485c-b079-57a1ffa9c2e4` |
| Web cleared the next Chora round | 80 | `msg_03f65735-c54f-4a` | `5940ff5d-ae08-4c50-a25d-be275fc6c3b6` |
| Web cleared its own human conversation | 91 | `msg_36b15d72-ff2f-41` | `58b0c0e3-08d0-4fe9-8e75-820d3eb896fc` |

After iOS cleared, Web sent a new round. Relaunching iOS showed that round in
the preview and history without either earlier message. After Web cleared,
iOS read an empty preview and history and sent the new message
`msg_aa6fe9ab-b1df-44`. The Web counterpart saw the same round. After the human
clear, iOS relaunch removed the prior preview and history. The peer retained
its original message. The independent iOS test also cleared a human chat,
sent a new human message while AI was off and checked that no AI prompt appeared.

`testClearOfflineAndLostReceiptReuseOriginalAfterRelaunch` used OrdinaryGoProxy
and the separate iOS actor. The [offline attempt](2026-12-15-account-ai-chat/offline.png)
failed locally and the message stayed visible with Retry clear. The proxy dropped the first committed
200 response. After terminating and relaunching the app, a new message arrived
before the explicit retry. All three attempts used the same path, body digest
and key `d38c8c46-19a9-49a5-92bc-1169cd947b60`. Both 200 responses carried this
receipt. PostgreSQL recorded one HISTORY_CLEARED event. The [retry](2026-12-15-account-ai-chat/replayed.png) preserved
the new round and removed the unconfirmed state.

## Reproduction

Use a fresh isolated target, a new account for the joint scenario, a separate
off-by-default account for the individual scenarios, and a separate disposable
phone account for deletion. Account fixture files remain private. The joint and
individual chat files supply url, token, actor_id, agent_conversation_id,
human_conversation_id and human_message_id. The deletion file supplies origin,
account_id, phone and password. The UI test accepts loopback hosts only.

```sh
device=92B0E79F-5CC5-4C70-B391-A9253B5DD786
destination="platform=iOS Simulator,id=$device"
make check-concurrency
xcodebuild -project ArcNote.xcodeproj -scheme ArcNoteTests -destination "$destination" \
  -parallel-testing-enabled NO test -only-testing:ArcNoteTests/ChatDetailManagerTests \
  -only-testing:ArcNoteTests/NetworkResponseExecutionTests -only-testing:ArcNoteTests/AuthNoteAccessTests
TEST_RUNNER_CHORAI_UI_TEST_DELETION_FIXTURE="$deletion_file" TEST_RUNNER_CHORAI_API_BASE_URL="$origin" \
  xcodebuild -project ArcNote.xcodeproj -scheme ArcNoteTests -destination "$destination" \
  -parallel-testing-enabled NO test -only-testing:ArcNoteTests/IsolatedAccountDeletionTests
run_chat_ui() {
  xcodebuild -project ArcNote.xcodeproj -scheme ArcNoteUITests -destination "$destination" \
    -parallel-testing-enabled NO test "-only-testing:ArcNoteUITests/ArcNoteUITests/$1"
}
run_chat_ui testAccountDeletionFromSettingsAndFreshRecoveryAfterRelaunch
export TEST_RUNNER_CHORAI_API_BASE_URL="$origin"
export TEST_RUNNER_CHORAI_UI_TEST_ACCOUNT_CHAT="$solo_file"
run_chat_ui testAccountDecisionAndClearWithIsolatedGo
run_chat_ui testSparkAndTextMergePreserveSelectionWhenAIIsOff
run_chat_ui testClearOfflineAndLostReceiptReuseOriginalAfterRelaunch
export TEST_RUNNER_CHORAI_UI_TEST_ACCOUNT_CHAT="$shared_file"
export TEST_RUNNER_CHORAI_UI_TEST_CHAT_PHASE_URL="$marker_url"
run_chat_ui testCrossDeviceDecisionsAndChat
```

Start the Web repository's `scripts/qa/phase0_marker.py` and
`scripts/qa/phase0_browser.py` for the last case. The marker endpoint accepts
only stage names and coordinates the clients without passing credentials.
The test ends after both clients have confirmed the human clear.

## Results and rollback

The package portion of `make check-concurrency` finished with 1,160 passing CoreFlow
tests, six skipped live note API tests requiring separate fixtures, and 81
passing BlockNoteEditor tests. The full concurrency gate passed, including
the Debug, Debug-Production and Release simulator builds and Swift 6 checks.
The four standalone UI regressions and hosted suites used the dedicated
simulator separately. After the gate a local alias clarified the Spark
closure’s weak capture. The final Debug rebuild passed without the capture
warning. Existing unnecessary-await warnings in LocalNotesController remain.

The local evidence directory `/private/tmp/chorai-g-ios.6znWih4O` contains
`red.xcresult`, `hosted-final.xcresult` (77 passing), `deletion.xcresult`,
`isolated.xcresult`, `solo2.xcresult`, `consentUI2.xcresult`,
`cross1.xcresult` and `recoveryUI.xcresult`. All six named individual or joint
acceptance runs passed. Four additional simulator regression cases passed in
`ui-regression.xcresult`, covering the signed-out recovery route, device-only
history hiding, an unacknowledged draft and settings navigation. The screenshots
use synthetic identities and the fixture’s placeholder phone number.

The first package run found a stale assertion requiring the signed-out stack
to contain only login. It now checks both the pending deletion receipt and login
branches. Two runs on a busy workstation exhausted the Merge test helper’s
fixed yield count before its poll started. The helper now waits up to five
seconds for the actual sleeper state, with the production behavior and assertions
unchanged. The concurrency gate identified a retry closure conversion. The
MainActor view now calls its own retry method.

Earlier exploratory runs used ambiguous toolbar
selectors. The final tests tap the specific navigation bar buttons.

Rollback removes the new iOS consent and clear controls and the linked app
and package changes together. Keep pre-existing deletion changes, the server
decision and message boundaries, and any unresolved request identities.
A previous client cannot restore history or reverse a server-side choice.
No shipping, physical-device or production-provider validation was performed.
