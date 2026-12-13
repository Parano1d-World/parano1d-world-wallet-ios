#!/bin/bash
# Dependency advisory gate (peer review 8 Dec 2026, AF-01). Checks every committed Cargo.lock against the RustSec
# database and fails on any known vulnerability, except the one below, which needs a major upgrade in the pinned
# upstream code and cannot be reached in these builds:
#   RUSTSEC-2026-0620 curve25519-dalek 4.x (via crypto_box 0.9): the bug is in the AVX-512 backend, which is only compiled
#   on nightly Rust with the curve25519_dalek_backend flag. The guard below fails the build if either is ever turned on.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v cargo-audit >/dev/null || cargo install cargo-audit --locked
# Build guard (10 Dec 2026): proves the RUSTSEC-2026-0620 exception stays unreachable.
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
status=0
for lock in Node/Cargo.lock Native/Cargo.lock Vendor/paramo1d/Cargo.lock Vendor/parano1d-sdk/Cargo.lock; do
  [ -f "$lock" ] || continue
  echo "== $lock"
  cargo audit --file "$lock" --ignore RUSTSEC-2026-0620 || status=1
done
exit $status
