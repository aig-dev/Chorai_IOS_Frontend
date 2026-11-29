# Ordinary image editing and display projection

2026-11-29. Base: `956d4aea50176964baf7f815d9511ee60dddabe4`; an isolated export verified all 2,573 Git files before applying four source/test overlays. Generated editor resources are unchanged.

## Behavior

Resolving a stored media reference to a local display URL no longer changes the saved document. The adapter retains the original URL or its absence until the user actually replaces that image. Missing initialization defaults stay missing; explicit properties and real edits still persist.

Published ordinary notes now always use the standard projection. Inferring the restricted Merge draft profile from missing defaults had discarded caption/width edits and retained the old media identity after a replacement in sparse envelope documents. The dedicated Merge draft controller still explicitly uses `mergeArtifact`; its codec, preservation manifest and strict checks remain in force.

## Verification

| Check | Observed result |
| --- | --- |
| Full BlockNoteEditor package | 81 passed, no failures or skips; includes actual bundled WebKit image rendering and dedicated Merge tests |
| Existing editing / source / downloaded-image CoreFlow checks | 120 passed, no failures or skips |
| Final five simulator flows | 5 passed, no failures, skips or runtime warnings |
| Local build-for-testing | Succeeded; zero structured errors, three existing XCTest deployment-target linker warnings |
| Production simulator build | Succeeded; zero structured errors, two existing unnecessary-await warnings |

The five UI cases cover opening/rendering/closing/relaunching without a body write, one real edit with exactly one write and the original media reference/URL, offline Home image pixels, local edits retained through remote conflict or disappearance, and a locally inserted photo surviving offline reopen. The image test checks rendered pixels, not only an accessibility label. The fixture supplies a deterministic photo to the new disposable simulator. All three task simulators were removed; all 28 prior simulator identities/states were preserved.

The original URL regression failed twice before its fix. Expanded sparse-envelope regressions then reproduced five failed assertions for caption, width and replacement; the final package suite passes. The first five-case UI run was **2 passed / 3 failed / 0 skipped**: older proportional taps did not activate text input or its editing controls, before the save assertions. The corrected fixtures tap rendered paragraph text and retain every save/reopen/conflict assertion. The following run is the final **5/0/0** qualification, not a sum of attempts.

Only the UI fixture changed after the final package runs; every package/product input still matches their recorded manifest. `final-input-binding.json` records that comparison. Production console output contains two contradictory “failed with exit code 0” diagnostics; the complete logs and the same build's successful structured result are retained. Do not describe these logs as warning-free.

## Provenance and limits

Artifacts: `/private/tmp/chorai-rc-runtime-20261126-1386e573b5/native-image-readonly-20261129`. `qualification.json` records selectors, exact overlays and proof hashes; `final/` retains the failed UI run, `final-ui/` the final run. `first-local/` and `first-final-build/` preserve earlier source/build snapshots. User workspace changes are excluded.

This is local synthetic-fixture qualification. It does not rerun the real backend or the entire Swift 6 gate, and does not qualify account erasure, AI consent, multi-image Merge HTTPS, signing or actual installation. Persisted Swift 6 / complete / iOS 16 settings and current compiler diagnostics are checked separately. The existing unsigned device archive predates this fix; generate the final installation candidate after release scope is settled.
