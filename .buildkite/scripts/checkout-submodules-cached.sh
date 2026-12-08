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
git submodule init -q -- "${modules[@]}"
for path in "${modules[@]}"; do
  safe="${path//\//__}"
  mirror="${CACHE_ROOT}/${safe}.git"
  git config "submodule.${path}.url" "file://${mirror}"
done

# Checkout all submodules from local NVMe mirrors in parallel
git -c protocol.file.allow=always submodule update -j 16 --depth 1 -q -- "${modules[@]}"

# Handle any nested submodules inside checked-out submodules
for path in "${modules[@]}"; do
  if [ -f "${path}/.gitmodules" ]; then
    retry git -C "${path}" submodule update -j 8 --init --recursive --depth 1 -q
  fi
done

# Restore upstream URLs in .git/config
git submodule sync -q -- "${modules[@]}"
