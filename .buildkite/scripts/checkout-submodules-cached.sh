#!/usr/bin/env bash
# ignore-tidy-file-linelength
set -euo pipefail

CACHE_ROOT="${SUBMODULE_CACHE_DIR:-/cache/submodules}"
mkdir -p "${CACHE_ROOT}"

retry() {
  local n=1
  local max=5
  while true; do
    "$@" && return 0
    if [ "${n}" -lt "${max}" ]; then
      sleep "${n}"
      n=$((n + 1))
    else
      return 1
    fi
  done
}

# Fetch missing submodule commits into bare mirrors in parallel
modules=()
while IFS= read -r path; do
  if [ -n "${SKIP_SUBMODULES:-}" ] && [[ ",${SKIP_SUBMODULES}," == *",${path},"* ]]; then
    continue
  fi
  modules+=("${path}")
done < <(git config --file .gitmodules --get-regexp '\.path$' | awk '{print $2}')

fetch_one() {
  local path="$1"
  local url="$2"
  local sha="$3"
  local safe="${path//\//__}"
  local mirror="${CACHE_ROOT}/${safe}.git"

  if [ ! -d "${mirror}" ]; then
    git init --bare -q "${mirror}"
  fi
  if ! git -C "${mirror}" cat-file -e "${sha}^{commit}" 2>/dev/null; then
    echo "Fetching submodule ${path} (${sha:0:10}) into cache..."
    retry git -C "${mirror}" fetch --depth=1 --no-tags -q "${url}" "${sha}"
  fi
  git -C "${mirror}" update-ref refs/heads/pinned "${sha}"
  git -C "${mirror}" symbolic-ref HEAD refs/heads/pinned
}

pids=()
for path in "${modules[@]}"; do
  url="$(git config --file .gitmodules --get "submodule.${path}.url")"
  sha="$(git ls-tree HEAD "${path}" | awk '{print $3}')"
  fetch_one "${path}" "${url}" "${sha}" &
  pids+=($!)
done

for pid in "${pids[@]}"; do
  wait "${pid}"
done

# Initialize and point all selected submodules at local NVMe bare mirrors
update_modules=()
for path in "${modules[@]}"; do
  if [ "${SPARSE_LLVM_COMPILER_RT:-}" = "1" ] && [ "${path}" = "src/llvm-project" ]; then
    continue
  fi
  update_modules+=("${path}")
done

if [ "${#update_modules[@]}" -gt 0 ]; then
  git submodule init -q -- "${update_modules[@]}"
  for path in "${update_modules[@]}"; do
    safe="${path//\//__}"
    mirror="${CACHE_ROOT}/${safe}.git"
    git config "submodule.${path}.url" "file://${mirror}"
  done

  # Checkout all selected submodules from local NVMe mirrors in parallel
  git -c protocol.file.allow=always submodule update -j 16 --depth 1 -q -- "${update_modules[@]}"

  # Handle any nested submodules inside checked-out submodules
  for path in "${update_modules[@]}"; do
    if [ -f "${path}/.gitmodules" ]; then
      retry git -C "${path}" submodule update -j 8 --init --recursive --depth 1 -q
    fi
  done

  # Restore upstream URLs in .git/config
  git submodule sync -q -- "${update_modules[@]}"
fi

# Sparse-checkout only compiler-rt from src/llvm-project (~0.9s vs ~50s full checkout)
if [ "${SPARSE_LLVM_COMPILER_RT:-}" = "1" ]; then
  llvm_sha="$(git ls-tree HEAD src/llvm-project | awk '{print $3}')"
  llvm_mirror="${CACHE_ROOT}/src__llvm-project.git"
  rm -rf src/llvm-project
  git init -q src/llvm-project
  cp "${llvm_mirror}"/objects/pack/* src/llvm-project/.git/objects/pack/ 2>/dev/null || true
  [ -f "${llvm_mirror}/shallow" ] && cp "${llvm_mirror}/shallow" src/llvm-project/.git/shallow
  if ! git -C src/llvm-project cat-file -e "${llvm_sha}^{commit}" 2>/dev/null; then
    git -C src/llvm-project -c protocol.file.allow=always fetch --depth=1 --no-tags -q "file://${llvm_mirror}" "${llvm_sha}"
  fi
  git -C src/llvm-project sparse-checkout set --cone compiler-rt
  git -C src/llvm-project checkout -q --detach "${llvm_sha}"
fi
