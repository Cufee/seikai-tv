#!/bin/bash
# Runs the unit tests against an optimized (Release) build on the tvOS Simulator.
#
# The Apple TV gets a Release build, and the optimizer has broken code that every Debug run passed
# (Discover's rows all came back under one name). Run this before a build goes to a device.
#
# Usage: Scripts/test_release.sh [TestName ...]     (no names = the whole unit suite)
# Environment: SIMULATOR_ID, DERIVED_DATA
set -euo pipefail
cd "$(dirname "$0")/.."

simulator="${SIMULATOR_ID:?Set SIMULATOR_ID to a disposable tvOS simulator UDID}"
derived="${DERIVED_DATA:-.build/release-tests}"
clips="$PWD/.build/test-clips"
mkdir -p "$clips"
export TEST_RUNNER_SEIKAI_FIXTURES="$clips"
printf '1\n00:00:01,000 --> 00:04:00,000\nLong subtitle\n' > "$clips/end.srt"
ffmpeg -loglevel error -y -f lavfi -i color=c=blue:s=320x180:r=25:d=120.16 \
  -f lavfi -i sine=frequency=220:duration=120.16 -c:v libx264 -preset ultrafast -c:a aac "$clips/end.mp4"
ffmpeg -loglevel error -y -i "$clips/end.mp4" -i "$clips/end.srt" -c copy -c:s ass "$clips/end.mkv"
only=()
for name in "$@"; do only+=("-only-testing:SeikaiTests/SeikaiTests/$name"); done
[ ${#only[@]} -eq 0 ] && only=("-only-testing:SeikaiTests")

xcodebuild test -project Seikai.xcodeproj -scheme Seikai \
  -configuration Release ENABLE_TESTABILITY=YES \
  -destination "platform=tvOS Simulator,id=$simulator" -derivedDataPath "$derived" "${only[@]}"
