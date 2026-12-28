#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FFI_RS="$ROOT/crates/kestrel-core/src/ffi.rs"
HDR="$ROOT/crates/kestrel-core/include/kestrel_core.h"

FFI_SYMS="$(grep -oE 'pub (unsafe )?extern "C" fn kestrel_[a-z0-9_]+' "$FFI_RS" | awk '{print $NF}' | sort -u)"
HDR_SYMS="$(grep -oE '\bkestrel_[a-z0-9_]+\s*\(' "$HDR" | sed -E 's/[[:space:]]*\($//' | sort -u)"

MISSING="$(comm -23 <(printf '%s\n' "$FFI_SYMS") <(printf '%s\n' "$HDR_SYMS"))"
EXTRA="$(comm -13 <(printf '%s\n' "$FFI_SYMS") <(printf '%s\n' "$HDR_SYMS"))"

if [ -n "$MISSING" ] || [ -n "$EXTRA" ]; then
  echo "FAIL: C ABI drift detected between ffi.rs and kestrel_core.h."
  [ -n "$MISSING" ] && echo "Missing in kestrel_core.h:" && printf '  - %s\n' $MISSING
  [ -n "$EXTRA" ] && echo "Declared in kestrel_core.h but missing in ffi.rs:" && printf '  - %s\n' $EXTRA
  exit 1
fi

COUNT="$(printf '%s\n' "$FFI_SYMS" | wc -l | tr -d ' ')"
echo "OK: ${COUNT}/${COUNT} C ABI symbols match between ffi.rs and kestrel_core.h"
