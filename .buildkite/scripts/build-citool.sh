#!/usr/bin/env bash
set -euo pipefail

if ! command -v cargo >/dev/null 2>&1; then
  curl -fsSL https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain stable --no-modify-path
  export PATH="${HOME}/.cargo/bin:${PATH}"
fi
if ! command -v cmake >/dev/null 2>&1 || ! command -v cc >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends build-essential cmake >/dev/null
fi

export CARGO_INCREMENTAL=0
export CARGO_TARGET_DIR=build/citool
cargo test --manifest-path src/ci/citool/Cargo.toml --locked --bins
cargo build --manifest-path src/ci/citool/Cargo.toml --locked
