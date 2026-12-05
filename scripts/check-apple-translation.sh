#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build/tests"
TEST_BINARY="$BUILD_DIR/apple-translation-smoke"

mkdir -p "$BUILD_DIR"

swiftc \
  -parse-as-library \
  -framework AppKit \
  -framework NaturalLanguage \
  -framework ScreenCaptureKit \
  -framework SwiftUI \
  -Xlinker -weak_framework -Xlinker Translation \
  "$ROOT_DIR/ShotLens/Models/TranslationResult.swift" \
  "$ROOT_DIR/ShotLens/Core/ShotLensLogger.swift" \
  "$ROOT_DIR/ShotLens/Core/TranslationSettings.swift" \
  "$ROOT_DIR/ShotLens/Core/TranslationProvider.swift" \
  "$ROOT_DIR/ShotLens/Core/LLMTranslator.swift" \
  "$ROOT_DIR/ShotLens/Core/ScreenshotCapture.swift" \
  "$ROOT_DIR/ShotLens/Core/AppleTranslationProvider.swift" \
  "$ROOT_DIR/Tests/AppleTranslationSmoke.swift" \
  -o "$TEST_BINARY"

"$TEST_BINARY"
