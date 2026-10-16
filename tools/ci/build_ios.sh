#!/usr/bin/env bash
set -euo pipefail

# 仅供 GitHub 标准 macOS runner 手动执行，不包含签名凭据或真实音频。
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/artifacts/ios"
mkdir -p "$OUT"
exec > >(tee "$OUT/build.log") 2>&1
trap 'code=$?; printf "\nexit_code=%s finished_at=%s\n" "$code" "$(date -u +%FT%TZ)"; exit "$code"' EXIT
printf 'started_at=%s commit=%s\n' "$(date -u +%FT%TZ)" "${GITHUB_SHA:-local}"
test "$(uname -s)" = Darwin
test "$(uname -m)" = arm64
test -d "$DEVELOPER_DIR"
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
sw_vers
python3 --version

SDK_COMMIT=abaf9c523780a608bd46686fd5e53740a07077f8
SDK_DIR="$RUNNER_TEMP/roomguard-flutter"
git clone --depth 1 --branch 3.47.7 https://github.com/flutter/flutter.git "$SDK_DIR"
test "$(git -C "$SDK_DIR" rev-parse HEAD)" = "$SDK_COMMIT"
export PATH="$SDK_DIR/bin:$PATH"
export PUB_CACHE="$RUNNER_TEMP/roomguard-pub"
flutter --suppress-analytics --version --machine | tee "$OUT/flutter-version.json"

cd "$ROOT"
python3 -m unittest discover -s tools/ci/tests -v
cp tools/ci/native_policy_tests.swift "$RUNNER_TEMP/main.swift"
xcrun swiftc apps/mobile/ios/Runner/Audio/SegmentPlan.swift "$RUNNER_TEMP/main.swift" -o "$RUNNER_TEMP/roomguard-policy-tests"
"$RUNNER_TEMP/roomguard-policy-tests"
plutil -lint apps/mobile/ios/Runner/Info.plist

cd "$ROOT/apps/mobile"
flutter --suppress-analytics pub get --enforce-lockfile
flutter --suppress-analytics analyze
flutter --suppress-analytics test test/monitor_test.dart
flutter --suppress-analytics build ios --release --no-codesign --target lib/monitor_main.dart
cd "$ROOT"
python3 tools/ci/package_ios.py --app apps/mobile/build/ios/iphoneos/Runner.app \
  --output "$OUT/RoomGuard-unsigned.ipa" --source-commit "${GITHUB_SHA:-local}" --sdk-commit "$SDK_COMMIT"
printf 'unsigned_build_only=true installation_verified=false recording_verified=false\n'
