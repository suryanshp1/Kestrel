#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FFI_RS="$ROOT/crates/kestrel-core/src/ffi.rs"
HDR="$ROOT/crates/kestrel-core/include/kestrel_core.h"
CLI_FFI="$ROOT/crates/kestrel-cli/src/core_ffi.rs"

python3 - "$FFI_RS" "$HDR" "$CLI_FFI" <<'PY'
import re, sys
from pathlib import Path

ffi_text = Path(sys.argv[1]).read_text()
hdr_text = Path(sys.argv[2]).read_text()
cli_text = Path(sys.argv[3]).read_text()

def count_params(param_str: str) -> int:
    s = param_str.strip()
    if not s or s == "void":
        return 0
    return len([p for p in s.split(",") if p.strip()])

ffi_sigs = {}
for m in re.finditer(r'pub\s+(?:unsafe\s+)?extern\s+"C"\s+fn\s+(kestrel_[a-z0-9_]+)\s*\(([^)]*)\)', ffi_text):
    ffi_sigs[m.group(1)] = count_params(m.group(2))

hdr_sigs = {}
for m in re.finditer(r'\b(kestrel_[a-z0-9_]+)\s*\(([^)]*)\)\s*;', hdr_text):
    hdr_sigs[m.group(1)] = count_params(m.group(2))

cli_sigs = {}
for m in re.finditer(r'fn\s+(kestrel_[a-z0-9_]+)\s*\(([^)]*)\)', cli_text):
    cli_sigs[m.group(1)] = count_params(m.group(2))

errors = []
missing_in_hdr = sorted(set(ffi_sigs) - set(hdr_sigs))
extra_in_hdr = sorted(set(hdr_sigs) - set(ffi_sigs))
if missing_in_hdr:
    errors.append(f"Missing in kestrel_core.h: {missing_in_hdr}")
if extra_in_hdr:
    errors.append(f"Declared in kestrel_core.h but missing in ffi.rs: {extra_in_hdr}")

for name in sorted(set(ffi_sigs) & set(hdr_sigs)):
    if ffi_sigs[name] != hdr_sigs[name]:
        errors.append(f"Arity mismatch (ffi.rs vs header) for {name}: {ffi_sigs[name]} vs {hdr_sigs[name]}")

for name in sorted(cli_sigs):
    if name not in ffi_sigs:
        errors.append(f"CLI imports unknown symbol {name}")
    elif cli_sigs[name] != ffi_sigs[name]:
        errors.append(f"Arity mismatch (core_ffi.rs vs ffi.rs) for {name}: {cli_sigs[name]} vs {ffi_sigs[name]}")

if errors:
    print("FAIL: C ABI drift detected:")
    for e in errors:
        print(f"  - {e}")
    sys.exit(1)

print(f"OK: {len(ffi_sigs)}/{len(ffi_sigs)} C ABI symbols & arities match across ffi.rs, kestrel_core.h, and {len(cli_sigs)} core_ffi.rs imports")
PY
