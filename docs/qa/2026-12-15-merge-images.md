# Merge images on iOS

## Design and acceptance

The existing job, ordered selection, AI decision, editable artifact and NOTE
sync remain the only owners. The default API continues to reject image sources.
An isolated server admits synthetic sources for acceptance. No client switch
changes that admission.

- G13 keeps the original job on IMAGE_RESULT_UNCONFIRMED and checks its receipt.
  Verify restart, recovery, no second creation and removal-only permission denial.
- G15 moves one selected NOTE to the front. The first image in that NOTE is the
  subject. Show the ordered sources, keep the opening NOTE selected, freeze the
  chosen order at creation and check it again after reopening.
- G10 and G12 use the authenticated artifact media route for previews. The
  display mapping never enters the saved document. Restrict downloads by origin,
  login, job and current document.
- G16 captures the latest editor state, saves the body and tags, then requests
  one explicit image preview at that revision after AI review. Compare both
  images and accept the same candidate or discard locally. Reject stale replies,
  close without automatic regeneration and preserve edits on failure.
- G17 uses the real Library, selection, editor, save and sync paths against an
  isolated API. Verify creation and subsequent editing in both directions with
  Web, ancestry of the edited version, account isolation and source withdrawal.

Run targeted Swift and simulator tests, inspect protected image rendering and
check both schemes. Cross-device, controlled-provider and real HTTPS/provider
evidence are tracked separately. Never record credentials or private content.

## Controlled simulator record

The checkout was at `9cbbb92` with the prior account and chat changes present.
The dedicated Chorai Deletion QA simulator ran iOS 26.2
(`92B0E79F-5CC5-4C70-B391-A9253B5DD786`) under Xcode 27.2. These tests used
synthetic profiles, the Go loopback stack on port 53484, PostgreSQL and the
controlled model. No external image API, deployment, real bill or device
performance test was involved.

The original editor dropped all local preview locators. The first worker test
failed three assertions in `red.log`. The editor now uses a fresh local
attachment locator for each approved image in the active job. The same
session-checked loader as the NOTE reader resolves it through the authenticated
artifact endpoint. The stored document round-trips byte-for-byte. The reader
recognizes both ordinary media IDs and the generated base32 form. Tests reject
another actor, malformed IDs, forged local URLs and retired mappings.

### Recovery, order and account isolation

The network adapter and simulator fixtures exercise
[an unconfirmed image](2026-12-15-merge-images/unconfirmed.png),
[a stopped job](2026-12-15-merge-images/denied.png) and the existing default
422 rejection. CoreFlow covers both PLANNED and GENERATING, including a
missing job read that cannot turn this check into replacement generation.

For each four-source run, the test selected the same NOTE IDs through the real
detail menu, verified the numbered controls and captured the source order on
the outgoing POST. OrdinaryGoProxy withheld the first successful ARTIFACT_READY
read and dropped connectivity. The test terminated the app, restored the
connection and reopened the saved task in Library. It checked the original job
ID, recovered indicator, first source, authenticated image response, exactly
one creation and commit, the committed NOTE document and matching image SHA-256.
Backend model and ledger counts are checked separately in the Go evidence.

| Subject | Job and asset | Preview and committed SHA-256 |
| --- | --- | --- |
| [Leaf first](2026-12-15-merge-images/leaf-order.png) · [result](2026-12-15-merge-images/leaf-preview.png) | `mjob_5ec3d426ae7d0a70e5b3373d` · `ast_mgv1_arsgymexcnzt4sbr7lkacqoyitec7pwn7arg45badcyz37mzjuha` | `74da4a8229d5a9375d69887d1e770e27de652c52b99d4c803c254b51378323d3` |
| [Wing first](2026-12-15-merge-images/wing-order.png) · [result](2026-12-15-merge-images/wing-preview.png) | `mjob_22eb8d265d46707aef35aaf5` · `ast_mgv1_qgxhk7kgbnjwsys36fsvoehmv4p64baw2mahglqize5623hrfz3a` | `1c89b1be1a6302584b7aa760b29077cd3b362e3ab6ea4835c04865ff2993a9fc` |

I inspected both previews. The branching orange leaf occupies the foreground
in the first. The spotted blue wings cover most of the foreground in the second.
Both retain slanted window shadows and white water ripples. The small secondary
butterfly and the partially covered leaf remain identifiable. The four inputs
are in the source tray. The pure vision document has no inline originals.
These are controlled compositions. Live-provider visual quality remains open.

The wing run also switched to another actor using the same app and task
namespace while the job was pending, then again after commit. The second
actor saw only its own Library row, no task or committed navigation intent,
and got a denial or absence on direct NOTE and artifact reads. The first
attempt assumed an empty peer library. That synthetic profile owns the G11
probe NOTE, so the final test checks the peer's actual list and private reads.

### Cross-device handoff

The [mixed image preview](2026-12-15-merge-images/recovered.png) was recovered
on `mjob_6f843567f09f6e0e5d8dc9ae`. An early test mistook the underlying
Library hierarchy for a completed save and shut down its proxy too soon.
A separate diagnostic job `mjob_5ba3e5df5fd408e2b071166c` conflicted and did
not create the result. The original pending commit used
`ios-merge-1B84AF12-DD44-407B-B535-BB66B8AF5B7D`. Restoring that exact
actor-scoped task recovered the commit automatically. An exploratory assertion
expecting the rail to persist failed. The authenticated read confirmed COMMITTED
and the single NOTE `ast_mgv1_ugc64442d7pr2fqpgg3ilzar6es2zm7nultyn3efplmkznrks2wa`.
Subsequent tests explicitly wait for the commit receipt and canonical Library ID.

In reverse, Web created `ast_mgv1_g6vjh7w33t2dujhtl4rfxmxeqws5xjzk7knkhze234rqnrfg7mva`
with initial NOTE version `ndv_mgv1_g6vjh7w33t2dujhtl4rfxmxeqws5xjzk7knkhze234rqnrfg7mva`.
The [iOS Library read](2026-12-15-merge-images/web-open.png) and
[edit](2026-12-15-merge-images/web-edit.png) retained all four image references.
The edit advanced to `ndv_i_a8d15bdb8b94914e6dacbfe0483005541718543e9ec1de6d`.
An older token had been revoked on Web sign-in, so the test used fresh
synthetic credentials. Reuse job `mjob_b795699416ee78c55577f1a9` stopped
because the controlled text fixture returned duplicate input. No product
validation was relaxed.

After the fixture was updated, the simulator checked that exact edited version
before [using it again](2026-12-15-merge-images/reused.png) with
`ast_i_e053d4d85fe31d0056dd15d0f83b9a59003f9607d8301459`.
Job `mjob_5fefb13cc7433348910236cc` made
[`ast_mgv1_usyqfprfcrxstxykay47wuj22dxnukv5xuqjxcic7pkq7ypyuhga`](2026-12-15-merge-images/reused-library.png).
Its new main image matched the preview, followed by five inline originals in
the same order. The companion API evidence tracks the immutable ancestors.

A separate three-image disconnect run passed end to end using the corrected
receipt check. [Reopened preview](2026-12-15-merge-images/mixed-recovery.png)
`mjob_1c421b148a8c5fbb4efa7e3d` reached
[Library](2026-12-15-merge-images/mixed-library.png) as
`ast_mgv1_qkk6tghrtksvftp4xyhx5krr7hrtf7jnuc6rxif4dadtdwfayota`.
Preview and saved SHA-256 were both
`d07bf91e583b2e374c0796ccd6b585e21fc5ca25f47161a3411dcd9916fa11ec`.
The run made one job, continued the same job on relaunch and made one commit.

### Main image revision

On `mjob_a88a3dd43033ae6843a6c77d` the simulator changed a paragraph in
the real editor and added a tag. It made two explicit preview requests with
the same leaf instruction. It kept the current image after the first
[comparison](2026-12-15-merge-images/compare.png), then adopted the second
candidate. The proxy recorded two previews and one acceptance. The UI
offered no further change after acceptance. An authenticated read of
[`ast_mgv1_kg3nyf5ev7xpfwoi4es7bwwwqfbn6sr7hca55swkeuqenn46p64q`](2026-12-15-merge-images/adopted.png)
matched the selected result, tags, edited marker and three original references.
The controlled replacement enlarges the branching leaf in the foreground.
This check covers replacement of the main image as a whole.

| Decision | Artifact revision | Main image SHA-256 |
| --- | --- | --- |
| Keep original | 3 | `d07bf91e583b2e374c0796ccd6b585e21fc5ca25f47161a3411dcd9916fa11ec` |
| Use this image | 4 | `abb6aa1c1ca66865b71b5f1446dabca47cee1a31754907463c00d5023b110d64` |

Both decisions retained paragraph-text SHA-256
`3ba68f2f08147180923e201e0240275126acf48f85101cb4679ff29dd288f178`
and tag-array SHA-256
`c82b08d2d6f1604f1b785e9d3a21898484e028296ba73cd9101d346b9d43042e`.
The worker also compares the full document except for the first media
reference. Tests reject a different returned body, invalid instruction,
failed preview, revision conflict, later edit and stale response after
retirement. The retained comparison predates the final button tint. The
order captures predate the more compact ordinal placement.

### Reproduce

The input file contains the loopback `url`, `actor_id`, `token`, `sources`
(two mixed NOTE IDs), `four` (leaf, wing, window, water), and `reuse_id`.
Use fresh private paths from the controlled Go setup. The peer file only
requires the first three fields. Never place these files in the repository.
The tests enter an actual NOTE detail, use its menu and select real source
cards. A process-local loopback proxy records IDs and digests and simulates
lost connectivity. Test fixtures remain separate from normal app routing.

```sh
device=92B0E79F-5CC5-4C70-B391-A9253B5DD786
make check-concurrency
swift test --package-path Packages/CoreFlow --jobs 2 --filter Merge
xcodebuild -project ArcNote.xcodeproj -scheme ArcNoteTests \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO test \
  -only-testing:ArcNoteTests/NetworkResponseExecutionTests \
  -only-testing:ArcNoteTests/MergeArtifactDraftExecutionTests \
  -only-testing:ArcNoteTests/NoteReaderMediaTests

run_merge_ui() {
  xcodebuild -project ArcNote.xcodeproj -scheme ArcNoteUITests \
    -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
    test "-only-testing:ArcNoteUITests/ArcNoteUITests/$1"
}
run_merge_ui testMergeIdentifiesImageWaitingForEvidence
run_merge_ui testMergeUnconfirmedImageChecksOriginalWithoutCreatingAnotherJob
run_merge_ui testMergeWithdrawnPermissionStopsAndOffersNoRegeneration
run_merge_ui testMergeImageInputRejectionShowsExplanationAndReturnsToSelection
export TEST_RUNNER_CHORAI_API_BASE_URL="$origin"
export TEST_RUNNER_CHORAI_UI_TEST_MERGE_IMAGES="$image_fixture"
run_merge_ui testImageMergeReopensInterruptedJobAndCommitsOnce
run_merge_ui testFourImagesKeepChosenSubjectThroughCommit
TEST_RUNNER_CHORAI_UI_TEST_MERGE_WING=1 TEST_RUNNER_CHORAI_UI_TEST_MERGE_OTHER="$peer_fixture" \
  run_merge_ui testFourImagesKeepChosenSubjectThroughCommit
TEST_RUNNER_CHORAI_UI_TEST_MERGE_IMAGES="$revision_fixture" \
  run_merge_ui testImageMergeEditDiscardThenAdoptPreservesBodyAndTags
TEST_RUNNER_CHORAI_UI_TEST_MERGE_IMAGES="$web_fixture" TEST_RUNNER_CHORAI_UI_TEST_WEB_MERGE_ID="$web_asset" \
  run_merge_ui testWebImageMergeCanBeEditedAndReusedInLibrary
```

Use the same actor for the Web asset and the simulator. For a fixture retry
after an acknowledged edit, `TEST_RUNNER_CHORAI_UI_TEST_REUSE_EDITED_VERSION`
pins the expected NOTE version and skips the extra edit.

### Verification and rollback

Local bundles and logs are under `/private/tmp/chorai-g-ios-phase1`.
`leaf1`, `wing2`, `recovered`, `revision1`, `web2` and `web3` correspond
to the controlled evidence above. The initial blocked reuse is in `web2`.
The corresponding retest is in `web3`.

`make check-concurrency` passed with 1,166 CoreFlow cases, six skipped live
note cases and 81 BlockNoteEditor cases. It checked Debug, Debug-Production
and Release simulator builds. Dedicated simulator tests ran separately.
The final CoreFlow Merge selection passed 217 cases including
[missing visual evidence](2026-12-15-merge-images/pending.png).
Only a validated source and unit alias can be shown or saved. Units count
all text and image occurrences in the frozen input. If unavailable, the
failure explanation remains generic. The `ui4` status run passed all four
cases. The `ui3` editing and navigation regressions passed. The broader
`hosted3` run passed all 64 cases. Core Data reported an inaccessible
temporary `notes.sqlite` during an account network test. The focused
`hosted4` rerun passed all 22 Merge and media cases without that diagnostic.
After the concurrency check, the pending source validation and UI changes
were tested locally. Both Debug-Production and Release simulator rebuilds
succeeded on this final code (`production-final` and `release-final`).

To roll back, keep default server admission closed, remove the image
revision controls and matching service/DTO changes together, and retain
existing task snapshots and NOTE media. Revert only the image-related
changes in shared files. Account decisions and previously requested
commits must retain their original identities. Rollback does not undo a
server-side acceptance, billing event or NOTE.
