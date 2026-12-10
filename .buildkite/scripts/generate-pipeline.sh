#!/usr/bin/env bash
set -euo pipefail

root_dir="$(pwd)"
cache_root="/cache"
if [ ! -d "${cache_root}" ]; then
  cache_root="${TMPDIR:-/tmp}/bk-citool"
fi

citool_hash="$({
  git -C "${root_dir}" rev-parse HEAD:src/ci/citool HEAD:src/build_helper
} | sha256sum | cut -d' ' -f1)"
bin_dir="${cache_root}/citool-bin"
cached_bin="${bin_dir}/citool-${citool_hash}"
mkdir -p "${bin_dir}"

if [ ! -x "${cached_bin}" ]; then
  echo "--- :rust: Building citool (${citool_hash:0:12})"
  export RUSTUP_HOME="${cache_root}/rustup"
  export CARGO_HOME="${cache_root}/cargo"
  export CARGO_TARGET_DIR="${cache_root}/citool-target"
  export PATH="${CARGO_HOME}/bin:${PATH}"

  if ! command -v cargo >/dev/null 2>&1; then
    curl -fsSL https://sh.rustup.rs \
      | sh -s -- -y --profile minimal --default-toolchain stable --no-modify-path
  fi
  if ! command -v cmake >/dev/null 2>&1 || ! command -v cc >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends build-essential cmake >/dev/null
  fi

  CARGO_INCREMENTAL=0 cargo test \
    --manifest-path "${root_dir}/src/ci/citool/Cargo.toml" --locked --bins
  CARGO_INCREMENTAL=0 cargo build \
    --manifest-path "${root_dir}/src/ci/citool/Cargo.toml" --locked

  tmp_bin="${cached_bin}.tmp.$$"
  cp "${CARGO_TARGET_DIR}/debug/citool" "${tmp_bin}"
  chmod +x "${tmp_bin}"
  mv -f "${tmp_bin}" "${cached_bin}"
fi

echo "--- :pipeline: Emitting Buildkite pipeline from jobs.yml"
out_yaml="/tmp/generated-pipeline.yml"
"${cached_bin}" emit-buildkite \
  --jobs-file "${root_dir}/src/ci/github-actions/jobs.yml" \
  --config "${root_dir}/.buildkite/config.yml" \
  --channel-file "${root_dir}/src/ci/channel" > "${out_yaml}"

wc -l "${out_yaml}"
(cd /tmp && buildkite-agent artifact upload generated-pipeline.yml)
buildkite-agent pipeline upload "${out_yaml}"
