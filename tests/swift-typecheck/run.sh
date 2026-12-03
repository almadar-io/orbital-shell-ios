#!/bin/bash
# The iOS compile gate: generate an app with `orb compile --shell ios` and typecheck every Swift source of the app
# target against the simulator SDK, as Xcode compiles it (project.yml: SWIFT_INCLUDE_PATHS is the bridge dir, iOS 16).
# Needs no cargo and no native library: the typecheck never links. Skips (exit 0) when xcrun is absent.
#   run.sh [program.orb|program.lolo]
# ORB names the orb binary (default orb-dev, the local build that carries these templates).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUST_ROOT="$(cd "$HERE/../../../.." && pwd)"
PROGRAM="${1:-$RUST_ROOT/test-schemas/07-full-app.orb}"
ORB="${ORB:-orb-dev}"
OUT="${ORB_TYPECHECK_OUT:-$RUST_ROOT/target/swift-typecheck/ios}"

if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
  echo "skip: no xcrun with an iphonesimulator SDK"
  exit 0
fi
command -v "$ORB" >/dev/null 2>&1 || { echo "no $ORB on PATH (set ORB)" >&2; exit 1; }
[ -f "$PROGRAM" ] || { echo "no program $PROGRAM" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
"$ORB" compile "$PROGRAM" --shell ios --skip-lint -o "$OUT/app" > "$OUT/compile.log" 2>&1 || {
  cat "$OUT/compile.log" >&2
  echo "orb compile failed" >&2
  exit 1
}
APP="$OUT/app/Sources/OrbitalApp"
BRIDGE="$APP/Generated/Views/core/bridge"
for required in "$APP/Generated/OrbitalViewModel.swift" "$BRIDGE/OrbitalKernelBridge.swift" "$BRIDGE/generated/KernelWire.swift"; do
  [ -f "$required" ] || { cat "$OUT/compile.log" >&2; echo "orb compile wrote no $required" >&2; exit 1; }
done

SOURCES=()
while IFS= read -r -d '' file; do SOURCES+=("$file"); done < <(find "$APP" -name '*.swift' -print0 | sort -z)
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
if xcrun swiftc -typecheck -sdk "$SDK" -target arm64-apple-ios16.0-simulator -swift-version 5 -I "$BRIDGE" "${SOURCES[@]}" > "$OUT/typecheck.log" 2>&1; then
  echo "ok: ${#SOURCES[@]} Swift files typecheck ($PROGRAM)"
else
  grep -E "error:" "$OUT/typecheck.log" >&2 || cat "$OUT/typecheck.log" >&2
  echo "the generated iOS app does not typecheck: $OUT/typecheck.log" >&2
  exit 1
fi
