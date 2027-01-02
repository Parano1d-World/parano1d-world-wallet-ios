#!/bin/bash
# Dependency advisory gate (peer review 8 Dec 2026, AF-01). Checks every committed Cargo.lock against the RustSec
# database and fails on any known vulnerability, with no exceptions.
#   RUSTSEC-2026-0620 (curve25519-dalek, AVX-512 backend only) was the last exception; 4.1.4 fixes it (31 Dec 2026).
#   The guard below stays: it fails the build if nightly Rust or that backend is ever turned on.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v cargo-audit >/dev/null || cargo install cargo-audit --locked
# Build guard (10 Dec 2026): keeps the AVX-512 backend unreachable.
guard_fail(){ echo "STOPPED (build guard): $1"; exit 1; }
channel=$(sed -n 's/^channel *= *"\(.*\)".*/\1/p' rust-toolchain.toml)
[[ "$channel" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || guard_fail "rust-toolchain.toml must pin a stable release (found '$channel')"
for var in RUSTFLAGS CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_RUSTFLAGS RUSTUP_TOOLCHAIN; do
  case "${!var:-}" in *curve25519_dalek_backend*|*nightly*|*beta*) guard_fail "$var turns on nightly or the curve25519 backend flag";; esac
done
if grep -rIl --exclude-dir=target --exclude-dir=.git --exclude=audit-deps.sh -e 'curve25519_dalek_backend' -e 'curve25519-dalek-backend' . 2>/dev/null | grep -q .; then
  guard_fail "the curve25519 backend flag appears in the source: $(grep -rIl --exclude-dir=target --exclude-dir=.git --exclude=audit-deps.sh -e curve25519_dalek_backend . | head -3 | tr '\n' ' ')"
fi
rustc --version | grep -qE 'nightly|beta' && guard_fail "the active Rust compiler is not a stable release ($(rustc --version))"
echo "BUILD GUARD PASSED: stable Rust $channel, no curve25519 backend flag"
# Neutral wording (11 Dec 2026): the app shows token facts only and never promotes a token.
python3 Scripts/check-no-promotion.py
# Nothing disappears without approval (31 Dec 2026): every control, label and default setting is still there.
python3 Scripts/check-nothing-removed.py
# A long list is never a system menu (1 Jan 2027): those jump while they are open.
python3 Scripts/check-long-menus.py
status=0
for lock in Node/Cargo.lock Native/Cargo.lock Vendor/paramo1d/Cargo.lock Vendor/parano1d-sdk/Cargo.lock; do
  [ -f "$lock" ] || continue
  echo "== $lock"
  cargo audit --file "$lock" || status=1
done
exit $status
