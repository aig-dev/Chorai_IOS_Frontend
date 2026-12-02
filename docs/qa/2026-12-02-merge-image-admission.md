# First-release image Merge admission

2026-12-02. Base: `2d16d6419eb80ee6a12f60cc9e36d94fbf3a7e69`; eight Swift source/test overlays. No schema, API host, Swift mode or supported ordinary NOTE representation changed.

The backend rejects a new selection containing any image with `MERGE_IMAGE_INPUTS_UNAVAILABLE`. Native discards only that actor/request/operation's unaccepted pending creation. Rejected replacement attempts restore their confirmed predecessor; sibling tasks stay intact. Unknown errors retain the original request. A fresh rejection explains the text-only limit and offers Choose notes or Back. An existing task returns through Back.

## Validation

- 68 CoreFlow tests passed across MergeSessionStoreCreateTests, MergeSessionStoreResumeTests, MergeTaskCoordinatorTests and MergeTaskSessionPersistenceTests. All 256 package inputs still match the verified run.
- Final Local build-for-testing and Production simulator build succeeded. Existing unnecessary-await and XCTest deployment-target warnings remain; no new concurrency diagnostic was found. This does not rerun the full `make check-concurrency` gate.
- Two exact UI selectors passed with zero failures, skips or runtime warnings: `testMergeImageInputRejectionShowsExplanationAndReturnsToSelection` and `testNativeFidelityMergeUsesProductionSelectionAndResult`.
- The disposable simulator was removed; all 28 prior simulator identities and states were preserved. Product/test inputs match the exported build snapshot, excluding five pre-existing user files.

Review reproduced the predecessor-loss failure before its persistence fix. The initial UI run was 1 passed / 1 failed: the parent state accessibility identifier overrode the button identifier. Moving it to the heading and adding the existing content gutter fixed the real hierarchy; the final test still verifies the button and waits for the old state to disappear. Screenshots show both the explanation and returned selection. Harness path and disk-space interruptions remain separate from test results.

Artifacts: `/private/tmp/chorai-rc-runtime-20261126-1386e573b5/merge-first-release-20261129/resumed-20261201` (`native-unit.json`, final `local-build-*`, `production-build-*`, `verified/`). `resumed-20261202/final-input-binding.json` records the final source comparison. Tests use controlled API fixtures; backend admission has separate ordinary-account loopback evidence in the Go repository. Actual deployment, signing, installation, privacy P0 closure and full target-environment core flows remain unproven.
