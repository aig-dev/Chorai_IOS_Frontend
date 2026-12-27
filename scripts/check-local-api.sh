#!/bin/bash
# Invoked by TestPrivateBetaIOSRoundTrip. Only this run's directory receives fixtures.
set -euo pipefail
umask 077
part=$1
dir=$2
origin=$3
[[ $origin =~ ^http://127\.0\.0\.1:[0-9]+$ && -d "$dir" ]] || exit 2
case "$part" in
  apps) [[ -f "$dir/apps.json" ]] || exit 2 ;;
  chat-*) [[ -f "$dir/chat.json" ]] || exit 2 ;;
  *) [[ -f "$dir/session.json" ]] || exit 2 ;;
esac
[[ ${IOS_DEVICE:-} =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] || {
  echo "Set IOS_DEVICE to a dedicated iPhone simulator UUID" >&2
  exit 2
}
build=${IOS_DERIVED_DATA:-"$dir/build"}
if [[ "$part" == notes || "$part" == draft || "$part" == resolve ]]; then
  export CHORAI_M1_SESSION_FILE="$dir/session.json" CHORAI_M2_SESSION_FILE="$dir/session.json"
  export CHORAI_M2_IMAGE_FILE="$dir/sample.png"
  export TMPDIR="$dir/"
  log="$dir/$part.log"
  expected=7
  filter='NoteSync(M2)?LiveAPITests.*testLive'
  if [[ "$part" != notes ]]; then
    export CHORAI_CONFLICT_STEP="$part"
    expected=1
    filter='NoteSyncLiveAPITests.testCrossDeviceConflict'
  fi
  result=0
  swift test --package-path Packages/CoreFlow --scratch-path "$build/core" -j 4 \
    --filter "$filter" >"$log" 2>&1 || result=$?
  grep -E '^(Test Case .* (failed|passed|skipped)|[[:space:]]*Executed [[:digit:]]+ tests)' "$log" || true
  [[ $result == 0 ]] && grep -Eq "Executed $expected tests?, with 0 failures" "$log" || {
    grep -E -o '([A-Za-z0-9_]+[.]swift:[0-9]+|loopback HTTP failure [A-Z]+|[0-9]{3} (notReady|unauthorized|unsupportedDocument))' "$log" | head -20 || true
    exit 1
  }
  exit 0
fi
export TEST_RUNNER_CHORAI_API_BASE_URL="$origin"
scheme=ArcNoteTests
case "$part" in
  restart)
    export TEST_RUNNER_CHORAI_UI_TEST_RESTART_FIXTURE="$dir/session.json"
    scheme=ArcNoteUITests
    suite=ArcNoteUITests/testVoiceCreateResumesAfterAppTerminationWithServerReceiptHeld
    expected=1
    ;;
  apps)
    export TEST_RUNNER_CHORAI_UI_TEST_APPS_FIXTURE="$dir/apps.json"
    suite=IsolatedConnectedAppsTests
    expected=1
    ;;
  accounts)
    export TEST_RUNNER_CHORAI_UI_TEST_DELETION_FIXTURE="$dir/deletion.json"
    export TEST_RUNNER_CHORAI_UI_TEST_SIGNUP_FIXTURE="$dir/signup.json"
    suite=IsolatedAccountDeletionTests
    expected=2
    ;;
  chat-ask|chat-save|chat-changed)
    export TEST_RUNNER_CHORAI_UI_TEST_CHAT_FIXTURE="$dir/chat.json" TEST_RUNNER_CHORAI_UI_TEST_CHAT_STEP="$part"
    suite=IsolatedChatHandoffTests
    expected=1
    ;;
  library)
    export TEST_RUNNER_CHORAI_UI_TEST_LIBRARY_FIXTURE="$dir/library.json"
    suite=IsolatedLibraryHandoffTests
    expected=1
    ;;
  capture-queued|capture)
    export TEST_RUNNER_CHORAI_UI_TEST_CAPTURE_FIXTURE="$dir/inbox.json"
    export TEST_RUNNER_CHORAI_UI_TEST_CAPTURE_PHASE="$part"
    suite=IsolatedCaptureHandoffTests
    expected=1
    ;;
  inbox)
    export TEST_RUNNER_CHORAI_UI_TEST_INBOX_FIXTURE="$dir/inbox.json"
    suite=IsolatedInboxHandoffTests
    expected=1
    bundleID=inbox
    [[ ! -e "$dir/inbox.xcresult" ]] || bundleID=inbox-verified
    ;;
  editor)
    export TEST_RUNNER_CHORAI_UI_TEST_EDITOR_FIXTURE="$dir/editor.json"
    suite=IsolatedEditorHandoffTests
    expected=1
    ;;
  *) exit 2 ;;
esac
bundle="$dir/${bundleID:-$part}.xcresult"
result=0
xcodebuild -quiet test -project ArcNote.xcodeproj -scheme "$scheme" \
  -parallel-testing-enabled NO -destination "platform=iOS Simulator,id=$IOS_DEVICE" \
  -derivedDataPath "$build/app" -clonedSourcePackagesDirPath "$build/packages" \
  -disableAutomaticPackageResolution -skipPackageUpdates -jobs 4 \
  -only-testing:"$scheme/$suite" \
  -resultBundlePath "$bundle" >"$dir/$part.log" 2>&1 || result=$?
if [[ ! -d "$bundle" ]]; then
  echo "Native $part host did not start" >&2
  grep -E -o '[A-Za-z0-9_]+[.]swift:[0-9]+:[0-9]+: error:' "$dir/$part.log" | head -10 || true
  exit 1
fi
xcrun xcresulttool get test-results summary --path "$bundle" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print("Native", sys.argv[1], "tests", data["result"], data["passedTests"], "passed,", data["skippedTests"], "skipped")
for failure in data.get("testFailures", []):
    text = failure["failureText"]
    tags = ("restart local identity", "restart no receipt", "restart capture missed", "restart no replay", "restart duplicate or missing", "restart confirmation", "Session phase did not become", "handoff downloaded", "handoff ready", "handoff preview", "handoff map view", "handoff map presentation", "handoff stable initial revision", "handoff clean presentation", "handoff rename", "handoff map insertion", "handoff canvas control", "handoff canvas photo 16", "handoff canvas photo 22", "handoff canvas photo 24", "handoff canvas return", "handoff canvas presentation", "handoff retained photo", "handoff canvas changed", "handoff wide table", "handoff cell selection", "handoff inserted row", "handoff row input", "handoff remove", "handoff undo", "handoff inserted", "handoff synchronized", "chat login", "chat detail", "chat history", "chat send", "chat answer", "chat source", "chat save", "chat open", "decodingError", "unauthorized", "forbidden", "XCTAssert", "XCTUnwrap", "lacks private beta access", "serverError", "api(statusCode")
    print(failure["testName"], next((tag for tag in tags if tag in text), "check isolated fixture"))
if data["result"] != "Passed" or data["passedTests"] != int(sys.argv[2]) or data["skippedTests"]:
    sys.exit(1)' "$part" "$expected"
exit "$result"
