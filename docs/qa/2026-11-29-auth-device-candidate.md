# Device candidate including signup return correction

2026-11-29. Exact source: `2670b00828d32032b6d47963d98391df02ee84c8`. This unsigned device Release archive includes the account-entry correction already qualified by the [54 package/source and 21 UI checks](2026-11-29-auth-fixture-gate.md). No new product code, dependency update or functional-test run is included here.

## Source and build

All 2,572 committed Git files and modes were exported with Python tarfile and verified before/after building. All 2,569 matching files from the UI snapshot remain byte-identical; its two subsequent execution documents and one new QA document are the only differences. The six changed source files also match the published UI gate. The nine locked dependencies were reused from the previously verified isolated cache, with exact revisions and clean worktrees before and after this build. No extraction or dependency repair was needed in this run.

`ArcNote Production` / `Release` / generic iOS completed with signing disabled. The same build's xcresult and build-log manifest both report zero errors and two existing unnecessary-await warnings. The console still printed a contradictory command-failed-with-exit-code-zero line; it is retained, not reclassified as a diagnosed tool issue or a clean log. The existing first-party concurrency diagnostic check passes.

Actual app metadata verifies production routing, iPhone-only, arm64, iOS 16.0, and version 2.1.1 (67). All 13 packaged privacy manifests match the pinned app/dependency sources and the preceding candidate. This is manifest integrity evidence, not a completed privacy/store disclosure review.

## Artifact

- Archive ZIP: `Chorai-iOS-2670b00-unsigned.xcarchive.zip` (33,270,169 bytes).
- ZIP SHA-256: `72d2e2fcbd8e725fa9956d9ac70edef3cd7ad47f98184a0056e42525772153c6`.
- Device executable SHA-256: `af3d917e8b0c04e2dd17a0a928710649879f13022a8ab0adf46fa6274fdccf78`.
- Matching executable/dSYM UUID: `7040ECD3-B409-3D08-BAE6-51F845012150`.

The archive's 84 files, ZIP names/CRC/bytes/permission bits, and an independent `ditto -x -k` round trip all match. The executable and UUID differ from the earlier `9e7c4d0` artifact. Source, archive (including its products), package, results and logs remain in `native-release-auth-20261129`; only this completed build's intermediate cache was removed. Twenty-four proof hashes and the ten unchanged protected workspace files are recorded.

## Boundary

The app is unsigned, contains no provisioning profile, and has not been installed on a physical device or distributed. The source binding reuses the existing simulator gate; it does not count those tests again as device tests. External authentication, HTTPS multi-image Merge, actual deployment/signing, writable rollback, and the three privacy P0 items remain open. This closes only the stale device-artifact gap after the signup fix.
