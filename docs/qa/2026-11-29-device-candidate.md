# Current iPhoneOS Release candidate

2026-11-29. This unsigned device archive is built from product commit `9e7c4d0c918be518888bf5e0f14a73d270fab62e`, including the Home confirmation dismissal fix. No product code, configuration, dependencies or version numbers changed in this qualification.

- Git export: 2,570 blobs and executable modes verified against the exact commit. All 847 relevant first-party build inputs match the preceding UI-qualified candidate; no new UI test run is claimed.
- Dependencies: nine locked revisions, clean in an isolated cache before and after building. Two copied Promises header aliases in the shared cache already matched their pinned target bytes; the isolated copy restores their committed symlink form. The shared cache was not changed.
- `ArcNote Production` / Release / generic iOS archive exited 0. Xcode's structured build record reports 0 errors and 2 existing unnecessary-await warnings. The console also contains “the following command failed with exit code 0 but produced no further output”; it is retained, not omitted or diagnosed as a product defect. The real archive, executable and matching dSYM are present; warning-free compilation is not claimed.
- Actual app: production environment, iPhoneOS arm64, iPhone-only, minimum iOS 16, version 2.1.1 (67). App binary SHA256: `e963ca593ad0e509c07f2cc1f07e027e5ab2787884a234c80d517364d9a3a8bd`. Binary/dSYM UUID: `D9DD99F4-C4A1-3321-A4D9-5145E617F23B`.
- All 13 privacy manifests match both source content and the previous archive. The app-owned manifest is present. Manifest declarations do not prove runtime data collection or complete store disclosures.
- All 84 archive files are inventoried. The 33,283,264-byte ZIP preserves every filename, byte and permission mode; SHA256 `12463bc5fae829ef3b0859e9bf38eda57708e6a77de381c86016c4b9a23577ae`.

The initial system-tar extraction interpreted 133 tracked AppleDouble entries as metadata and omitted their files; that pre-build attempt failed verification. A separate Python extraction preserves all Git entries and passed before any build. The failed staging copy and completed build intermediates were removed; the failure record, exact source, archive, package, dependencies and build logs remain in the task-owned `native-release-current-20261129` directory.

The app has no signing identity or embedded provisioning profile. No IPA export, device installation or store upload was performed. The existing [Home/UI qualification](2026-11-29-home-dismissal-warning.md) remains a separate source-matched result; this archive does not complete real-device, HTTPS Merge, target deployment, external authentication, self-service erasure, AI consent/withdrawal or policy/store disclosure requirements.
