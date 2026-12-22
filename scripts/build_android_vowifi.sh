#!/bin/bash
# Source-only Android build for the embedded mobilecore VoWiFi engine (.aar).
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

TARGETS="${VOWIFI_ANDROID_TARGETS:-android/arm64,android/arm,android/amd64}"
ANDROID_API="${VOWIFI_ANDROID_API:-24}"
OUT_AAR="local_packages/proletarius_vowifi/android/libs/mobilecore.aar"

command -v go >/dev/null
command -v gomobile >/dev/null
command -v gobind >/dev/null

mkdir -p mobilecore/build local_packages/proletarius_vowifi/android/libs
(
  cd mobilecore
  gomobile bind -v \
    -target="$TARGETS" \
    -androidapi="$ANDROID_API" \
    -javapkg=io.github.hg552.esimmatrix.vowifi \
    -o build/mobilecore.aar .
)
cp mobilecore/build/mobilecore.aar "$OUT_AAR"
echo "Android VoWiFi mobilecore.aar built -> $OUT_AAR"
