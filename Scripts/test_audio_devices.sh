#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# App routing must use per-stream devices, not write CoreAudio hardware defaults.
if grep -REn 'AudioObjectSetPropertyData|AudioHardwareSetProperty' Sources Bridge; then
  echo "Unexpected global CoreAudio property writer in app audio routing." >&2
  exit 1
fi
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library Sources/Models.swift Sources/TranscriptionProvider.swift \
  Sources/AudioDeviceService.swift Tests/SipTrayTests/AudioDeviceTests.swift \
  -o "$test_dir/audio-tests"
"$test_dir/audio-tests"
