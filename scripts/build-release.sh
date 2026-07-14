#!/usr/bin/env bash
# Compila meetrec como binario universal (arm64 + x86_64) y, si se pasan las
# variables de firma/notarización, lo firma, notariza y hace staple para que
# corra sin advertencias de Gatekeeper en Macs de otras personas.
#
# Uso:
#   scripts/build-release.sh
#   SIGN_IDENTITY="Developer ID Application: Tu Nombre (TEAMID)" \
#   NOTARY_PROFILE="meetrec-notary" \
#   scripts/build-release.sh
#
# NOTARY_PROFILE es un perfil guardado con:
#   xcrun notarytool store-credentials meetrec-notary \
#     --apple-id you@example.com --team-id TEAMID --password APP_SPECIFIC_PW
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> Building universal binary (arm64 + x86_64)…"
swift build -c release --arch arm64 --arch x86_64

# SwiftPM deja el universal en .build/apple/... al pasar múltiples --arch.
BIN=".build/apple/Products/Release/meetrec"
[ -f "$BIN" ] || BIN=".build/release/meetrec"
echo "==> Binary: $BIN"
lipo -info "$BIN"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "==> Codesigning (hardened runtime)…"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$BIN"
  codesign --verify --strict --verbose=2 "$BIN"

  if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "==> Notarizing…"
    ZIP="$(mktemp -d)/meetrec.zip"
    ditto -c -k "$BIN" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    # Los ejecutables sueltos no se pueden "staple" directamente; se distribuye
    # el binario ya notarizado (Gatekeeper lo verifica online la primera vez).
    echo "==> Notarization done. Distribute $BIN"
  else
    echo "==> SIGN_IDENTITY set but NOTARY_PROFILE not; skipping notarization."
  fi
else
  echo "==> No SIGN_IDENTITY: unsigned local build (Gatekeeper will quarantine"
  echo "    it for anyone who downloads rather than builds it)."
fi

echo "==> Done."
