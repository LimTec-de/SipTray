#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
swift package resolve
sparkle="$PWD/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
cat > "$test_dir/module.modulemap" <<MAP
module CPJSIP {
  header "$PWD/Bridge/CPJSIP/include/CPJSIP/CPJSIP.h"
  header "$PWD/Tests/FakePJSIP/FakePJSIP.h"
  export *
}
MAP
clang -c -I Bridge/CPJSIP/include Tests/FakePJSIP/FakePJSIP.c -o "$test_dir/fake.o"
swiftc -parse-as-library -I "$test_dir" -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker "$sparkle" \
  Sources/AppState.swift Sources/SIPService.swift Sources/Models.swift Sources/*Transcription*.swift \
  Sources/Conversation*.swift Sources/*Store.swift Sources/AudioDeviceService.swift \
  Sources/LaunchAtLoginService.swift Sources/MicrophoneLoopbackService.swift Sources/Diagnostics.swift \
  Sources/SipTrayAppDelegate.swift Sources/Permissions/*.swift \
  Tests/SipTrayTests/CallTests.swift "$test_dir/fake.o" -o "$test_dir/call-tests"
# A separate home keeps the user's settings, history and recordings out of the test.
CFFIXED_USER_HOME="$test_dir/home" "$test_dir/call-tests"
