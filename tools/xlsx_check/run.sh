#!/bin/bash
# 차계부 xlsx 생성·검증 (macOS 러너에서만). 빌드 스크립트 단계에서 실행된다.
set -euo pipefail
ROOT="${SRCROOT:-$(pwd)}"
cd "$ROOT"
# Xcode 빌드 단계는 iOS SDK를 물려주므로, 도구는 macOS SDK로 따로 컴파일한다.
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
BIN="${TMPDIR:-/tmp}/xlsxgen"
swiftc -sdk "$SDKROOT" -target "$(uname -m)-apple-macos13.0" -O \
  tools/xlsx_check/main.swift TeslaBLELogger/LogbookWorkbook.swift -o "$BIN"
"$BIN"
python3 -m pip install --quiet --user openpyxl || echo "openpyxl install skipped"
python3 tools/xlsx_check/validate.py
