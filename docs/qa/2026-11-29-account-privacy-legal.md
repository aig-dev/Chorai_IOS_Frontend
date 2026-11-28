# Account & Privacy legal document access

2026-11-29. Source: `349c9bc5daf1425c83491a1f56b2b25a2a4df5ac` plus the three product files and the UI test change in this commit. The selector-list and this document do not change application behavior. Settings now opens Privacy Policy and User Agreement using existing native navigation and WebViewPage. Signup reuses the same `ChoraiWebDestination` addresses. Published text and account/AI permission semantics are unchanged.

## Validation

- RED: the new navigation test failed on the original application because `account-privacy.privacy-policy` was missing. GREEN navigation plus existing settings coverage: 2 passed, 0 failed, 0 skipped.
- Final UI source: navigation, actual published body loading and existing settings coverage passed. Both web headings were required inside the WebView and both actual body screenshots were inspected; each entry was at least 44 × 44 pt and returned to Account & Privacy. This used a task-owned simulator without an account. The existing account-data authorization error did not hide either legal entry.
- That expanded run was **3 passed, 1 failed, 0 skipped**, because the additional legacy `testSignupInvitationBlankCode` waited for the removed `screen.signup` marker. Its fixture constructs the old registration dependencies without injecting the current ones. The same absence and old expectation exist in the base source. No baseline binary rerun is claimed; the old failure is retained and not counted as repaired.
- The current `AuthEntryFlowUITests/testEmailSignupRecoversFromSendFailureAndSkipsInterests` then passed alone, with no skips: send failure/retry, code/name/password steps, mismatch correction, registration and interest skip. Its existing offline service performed no real registration or email send. This does not validate the old invitation recovery matrix.
- Focused CoreFlow website destination, iOS access and auxiliary presentation contracts: 19 passed. Persisted Swift 6, complete checking and iOS 16 settings passed for Debug, Debug-Production and Release.
- Frozen source builds passed for `ArcNote` Debug, `ArcNote Production` Debug-Production and device Release archive. Actual bundles retain local/production/production routing, iOS 16 and all 13 privacy manifests. The device binary is arm64, unsigned, SHA256 `053fe3b0f872903cc2a56b17ed330a344307be0e16ee13081d657d247959f12a`. All 2,567 source files were unchanged; the archive has 84 inventoried files. No first-party concurrency warning was found. Existing unrelated compiler/toolchain warnings are not called warning-free.

The required UI selector list now includes the navigation test (14 entries). Its previous 13-test full run is historical; this change ran the affected selectors above, not a fresh full 14-test suite. The content-loading test is separately opt-in: set `CHORAI_UI_TEST_PUBLISHED_LEGAL=1` in the generated xctestrun test target's EnvironmentVariables and select `ArcNoteUITests/ArcNoteUITests/testAccountPrivacyLoadsPublishedLegalDocuments`. The ordinary navigation test also opens public URLs but does not require network success; only the opt-in test requires published content.

A subsequent full 14-case run and its Home test corrections are recorded separately in [the fixed UI gate report](2026-11-29-native-ui-gate.md). The results above retain their original scope.

## Retained attempts and limits

The first live-test wrapper assumed another xctestrun shape and stopped before launching tests. It was corrected against the generated named-target format. The first separate simulator build failed with ENOSPC; removing only four task-owned historical DerivedData caches allowed the same frozen sources to build. Existing logs, xcresults, source snapshots, archives, databases and storage were preserved. Attachments were re-exported and checked after space recovery.

This closes the missing settings-entry defect. It does not implement self-service deletion, third-party AI consent/withdrawal, published retention promises or final App Store disclosures. Existing WebView loading/error presentation is unchanged; offline content, distribution signing, physical-device installation and App Store submission are not qualified. The unsigned archive is retained privately with source and artifact hashes; no credentials or account data are committed.
