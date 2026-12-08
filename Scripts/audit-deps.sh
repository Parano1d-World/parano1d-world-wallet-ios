#!/bin/bash
# Dependency advisory gate (peer review 8 Dec 2026, AF-01). Checks every committed Cargo.lock against the RustSec
# database and fails on any known vulnerability, except the two below, which need a major upgrade in the pinned
# upstream verifier and cannot be reached on Apple devices:
#   RUSTSEC-2026-0620 curve25519-dalek 4.x: AVX-512 backend only; iPhones, iPads and Apple-silicon Macs have no AVX-512.
#   RUSTSEC-2026-0459 libsqlite3-sys 0.30 (verifier tree only): no SQLite database in the app's own code paths.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v cargo-audit >/dev/null || cargo install cargo-audit --locked
status=0
for lock in Node/Cargo.lock Native/Cargo.lock Vendor/paramo1d/Cargo.lock Vendor/parano1d-sdk/Cargo.lock; do
  [ -f "$lock" ] || continue
  echo "== $lock"
  cargo audit --file "$lock" --ignore RUSTSEC-2026-0620 --ignore RUSTSEC-2026-0459 || status=1
done
exit $status
