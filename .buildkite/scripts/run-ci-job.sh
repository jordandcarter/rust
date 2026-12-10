#!/usr/bin/env bash
# ignore-tidy-file-linelength
set -euo pipefail

t_start=$(date +%s)
IMAGE="${IMAGE:-${CI_JOB_NAME}}"
machine="$(uname -m | sed 's/arm64/aarch64/')"
root_dir="$(pwd)"
script_dir="${root_dir}/src/ci/docker"
docker_dir="${script_dir}/host-${machine}"
dockerfile="${docker_dir}/${IMAGE}/Dockerfile"

echo "--- :mag: Host environment"
echo "Host: $(uname -a)"
echo "CPUs: $(nproc)"
mem_gb="$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)"
echo "Memory: ${mem_gb} GB"
df -h / /gitmirror /cache 2>/dev/null || df -h
if [ -d /cache ]; then
  tail -3 /cache/.lineage 2>/dev/null || true
  du -sm /cache/* 2>/dev/null || true
fi

echo "--- :git: Checkout submodules (cached)"
t_sub0=$(date +%s)
zstd_pid=""
if [ -n "${SAVE_STAGE_ARTIFACT:-}${RESTORE_STAGE_ARTIFACT:-}${MID_STAGE_CHECKPOINTS:-}" ] && ! command -v zstd >/dev/null 2>&1; then
  (apt-get update -qq && apt-get install -y -qq zstd >/dev/null 2>&1) &
  zstd_pid=$!
fi
ensure_zstd() {
  if [ -n "${zstd_pid:-}" ]; then
    wait "${zstd_pid}" || true
    zstd_pid=""
  fi
  if ! command -v zstd >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq zstd >/dev/null
  fi
}
git config --global core.autocrlf false
git config --global --add safe.directory "${root_dir}"
git config --global --add safe.directory '*'
if [ -d /cache ]; then
  .buildkite/scripts/checkout-submodules-cached.sh
else
  src/ci/scripts/checkout-submodules.sh
fi
src/ci/scripts/verify-line-endings.sh
src/ci/scripts/verify-stable-version-number.sh
# Normalize source file mtimes ONLY for prebuilt bootstrap & stage1/stage2 tool crates
# (and optionally compiler/library for out-of-band stage2 codegen backend builds),
# pinning exact-key cached inputs to a fixed timestamp and stage tools to HEAD's timestamp,
# then refresh git indexes so /checkout stays clean for download-ci-llvm and sccache.
if [ -n "${SAVE_STAGE_ARTIFACT:-}${RESTORE_STAGE_ARTIFACT:-}${PREBUILT_CACHE_NAME:-}" ]; then
  python3 - "${root_dir}" "${NORMALIZE_COMPILER_MTIMES:-0}" <<'PY'
import os, subprocess, sys
root = sys.argv[1]
norm_compiler = sys.argv[2] == "1"
head_ts = int(subprocess.check_output(["git", "-C", root, "show", "-s", "--format=%ct", "HEAD"]).strip())
fixed_ts = 1767225600  # 2026-01-01T00:00:00Z for exact-key cached bootstrap/stage1-tool inputs
fixed_paths = [
    "src/stage0",
    "src/etc",
    "src/bootstrap",
    "src/build_helper",
    "src/shim_utils",
    "src/tools/wasm-component-ld",
    "src/tools/llvm-bitcode-linker",
    "Cargo.toml",
    "Cargo.lock",
]
head_paths = [
    "src/librustdoc",
    "src/tools/rustdoc",
    "src/rustdoc-json-types",
    "src/tools/cargo",
]
if norm_compiler:
    head_paths.extend(["compiler", "library", "tests/ui/attributes/doc_examples"])
def set_mtimes(rel_list, ts):
    for rel in rel_list:
        top = os.path.join(root, rel)
        if os.path.isfile(top):
            try:
                os.utime(top, (ts, ts), follow_symlinks=False)
            except OSError:
                pass
            continue
        if not os.path.isdir(top):
            continue
        for dirpath, dirnames, filenames in os.walk(top):
            dirnames[:] = [d for d in dirnames if d != ".git"]
            for fn in filenames:
                p = os.path.join(dirpath, fn)
                try:
                    os.utime(p, (ts, ts), follow_symlinks=False)
                except OSError:
                    pass
set_mtimes(fixed_paths, fixed_ts)
set_mtimes(head_paths, head_ts)
PY
  git -C "${root_dir}" update-index -q --refresh || true
  if [ -d "${root_dir}/src/tools/cargo/.git" ] || [ -f "${root_dir}/src/tools/cargo/.git" ]; then
    git -C "${root_dir}/src/tools/cargo" update-index -q --refresh || true
  fi
  if [ "${NORMALIZE_COMPILER_MTIMES:-0}" = "1" ]; then
    git -C "${root_dir}" submodule foreach -q 'git update-index -q --refresh' || true
  fi
fi
t_sub1=$(date +%s)

echo "--- :docker: Resolve and pull rust-ci image (${IMAGE}, ${machine})"
t_img0=$(date +%s)
hash_key=/tmp/.docker-hash-key.txt
rm -f "${hash_key}"
echo "${IMAGE}" >> "${hash_key}"
cat "${dockerfile}" >> "${hash_key}"

copied_files=/tmp/.docker-copied-files.txt
rm -f "${copied_files}"
while IFS= read -r i; do
  [ -n "${i}" ] && find "${script_dir}/${i}" -type f >> "${copied_files}"
done < <(sed -n -e '/^COPY --from=/! s/^COPY \(.*\) .*$/\1/p' "${dockerfile}")
if [ -s "${copied_files}" ]; then
  LC_ALL=C sort "${copied_files}" | xargs cat >> "${hash_key}"
fi
echo "${machine}" >> "${hash_key}"
echo "4" >> "${hash_key}"

cksum="$(sha512sum "${hash_key}" | awk '{print $1}')"
IMAGE_TAG="ghcr.io/rust-lang/rust-ci:${cksum}"
echo "Pulling ${IMAGE_TAG}"
if docker pull "${IMAGE_TAG}"; then
  docker tag "${IMAGE_TAG}" rust-ci
else
  echo "Image not found in GHCR, building locally..."
  docker build --rm -t rust-ci -f "${dockerfile}" "${script_dir}"
fi
t_img1=$(date +%s)

# Mountpoint /checkout/obj must exist inside the read-only /checkout bind mount
objdir="${root_dir}/obj"
mkdir -p "${objdir}/tmp" "${objdir}/cores" /tmp/toolstate
touch "${objdir}/github-summary.md"

# Prepare cached cargo & bootstrap-cache dirs
if [ -d /cache ]; then
  cargo_home="/cache/cargo"
  bootstrap_cache="/cache/bootstrap-cache"
else
  cargo_home="${HOME}/.cargo"
  bootstrap_cache="${objdir}/bootstrap-cache"
fi
mkdir -p "${cargo_home}" "${bootstrap_cache}"

# Restore prebuilt stage artifact(s) if requested (comma-separated list)
t_art0=$(date +%s)
restore_in_tmpfs=0
if [ -n "${RESTORE_STAGE_ARTIFACT:-}" ]; then
  echo "--- :package: Restoring stage artifact(s) ${RESTORE_STAGE_ARTIFACT}"
  ensure_zstd
  IFS=',' read -ra _restore_arts <<< "${RESTORE_STAGE_ARTIFACT}"
  # On 60GB+ SAVE_STAGE_ARTIFACT builds (e.g. stage2 on 16c), unpack directly into tmpfs inside container
  if [ "${USE_TMPFS:-1}" = "1" ] && [ "${mem_gb}" -ge 60 ] && [ -n "${SAVE_STAGE_ARTIFACT:-}" ]; then
    restore_in_tmpfs=1
    mkdir -p /tmp/stage-in
    for _art in "${_restore_arts[@]}"; do
      rm -f "/tmp/stage-in/${_art}.tar.zst" "/tmp/stage-in/${_art}.tar"
      buildkite-agent artifact download "${_art}.tar.zst" /tmp/stage-in/
      zstd -T0 -d --rm "/tmp/stage-in/${_art}.tar.zst" -o "/tmp/stage-in/${_art}.tar"
    done
  else
    for _art in "${_restore_arts[@]}"; do
      rm -f "/tmp/${_art}.tar.zst"
      buildkite-agent artifact download "${_art}.tar.zst" /tmp/
      tar -I 'zstd -T0 -d' -xf "/tmp/${_art}.tar.zst" -C "${objdir}"
      rm -f "/tmp/${_art}.tar.zst"
    done
  fi
fi
t_art1=$(date +%s)

echo "--- :rust: Running ${CI_JOB_NAME}"
t_run0=$(date +%s)

extra_args=()
stage_in_tmpfs=0
# Use native Docker tmpfs on 28GB+ machines (and 60GB+ restore+save stage2 builds)
if [ "${USE_TMPFS:-1}" = "1" ] && [ "${mem_gb}" -ge 28 ] && { [ -z "${RESTORE_STAGE_ARTIFACT:-}" ] || [ "${restore_in_tmpfs}" = "1" ]; }; then
  tmpfs_size="20g"
  if [ "${mem_gb}" -ge 120 ]; then
    tmpfs_size="72g"
  elif [ "${mem_gb}" -ge 60 ]; then
    tmpfs_size="38g"
  fi
  echo "Using Docker tmpfs (${tmpfs_size}) for /checkout/obj"
  extra_args+=(--tmpfs "/checkout/obj:rw,exec,size=${tmpfs_size},uid=1000,gid=1000")
  if [ "${restore_in_tmpfs}" = "1" ]; then
    extra_args+=(--volume "/tmp/stage-in:/stage-in:ro" --env "RESTORE_STAGE_ARTIFACTS_IN_CONTAINER=${RESTORE_STAGE_ARTIFACT}")
  fi
  if [ -n "${SAVE_STAGE_ARTIFACT:-}" ]; then
    stage_in_tmpfs=1
    mkdir -p /tmp/stage-out
    rm -f "/tmp/stage-out/${SAVE_STAGE_ARTIFACT}.tar" "/tmp/${SAVE_STAGE_ARTIFACT}.tar.zst"
    extra_args+=(--volume "/tmp/stage-out:/stage-out" --env "SAVE_STAGE_ARTIFACT_IN_CONTAINER=${SAVE_STAGE_ARTIFACT}" --env "SAVE_STAGE_ARTIFACT_PATHS=${SAVE_STAGE_ARTIFACT_PATHS:-build}")
  fi
else
  extra_args+=(--volume "${objdir}:/checkout/obj")
  if [ "${USE_TMPFS:-1}" = "1" ] && [ "${mem_gb}" -ge 28 ] && [ -n "${RESTORE_STAGE_ARTIFACT:-}" ] && [ -z "${SAVE_STAGE_ARTIFACT:-}" ]; then
    host_triple="$(uname -m)-unknown-linux-gnu"
    mkdir -p "${objdir}/build/${host_triple}/test" "${objdir}/build/${host_triple}/doc"
    echo "Using Docker tmpfs for /checkout/obj/build/${host_triple}/{test,doc}"
    extra_args+=(--tmpfs "/checkout/obj/build/${host_triple}/test:rw,exec,size=12g,uid=1000,gid=1000")
    extra_args+=(--tmpfs "/checkout/obj/build/${host_triple}/doc:rw,exec,size=6g,uid=1000,gid=1000")
    if [ "${USE_TMPFS_TMPDIR:-0}" = "1" ]; then
      extra_args+=(--env "TMPDIR=/checkout/obj/build/${host_triple}/test/.tmp")
    fi
  fi
fi

if [ -d /gitmirror ]; then
  extra_args+=(--volume /gitmirror:/gitmirror:ro)
fi

if [ -n "${SCCACHE_BUCKET:-}" ]; then
  extra_args+=(--env SCCACHE_BUCKET --env SCCACHE_REGION --env AWS_REGION --env SCCACHE_S3_NO_CREDENTIALS=1)
elif [ -n "${SCCACHE_CACHE_NAME:-}" ]; then
  rm -rf /tmp/bk-sccache
  mkdir -p /tmp/bk-sccache
  echo "--- :package: Restoring Buildkite cache ${SCCACHE_CACHE_NAME}"
  buildkite-agent cache restore --name "${SCCACHE_CACHE_NAME}"
  mkdir -p /tmp/bk-sccache
  extra_args+=(
    --env SCCACHE_DIR=/sccache
    --env "SCCACHE_CACHE_SIZE=${SCCACHE_CACHE_SIZE:-1G}"
    --tmpfs "/sccache:rw,size=2g"
    --volume /tmp/bk-sccache:/sccache-cache
    --env SAVE_SCCACHE_IN_CONTAINER=1
  )
else
  extra_args+=(
    --env SCCACHE_DIR=/sccache
    --env "SCCACHE_CACHE_SIZE=${SCCACHE_CACHE_SIZE:-1G}"
    --tmpfs "/sccache:rw,size=2g"
  )
fi

if [ -n "${PREBUILT_CACHE_NAME:-}" ]; then
  rm -rf /tmp/bk-prebuilt
  mkdir -p /tmp/bk-prebuilt
  PREBUILT_KEY="$({
    echo "${cksum:-}"
    git -C "${root_dir}" rev-parse \
      HEAD:src/stage0 HEAD:src/bootstrap HEAD:src/build_helper \
      HEAD:src/shim_utils HEAD:src/etc HEAD:src/tools/wasm-component-ld \
      HEAD:src/tools/llvm-bitcode-linker HEAD:Cargo.lock HEAD:Cargo.toml \
      HEAD:src/ci/run.sh HEAD:.buildkite/scripts/run-ci-job.sh
    echo "${CI_JOB_NAME} ${CODEGEN_BACKENDS:-} ${LLVM_VERSION:-}"
  } | sha256sum | cut -d' ' -f1)"
  export PREBUILT_KEY
  echo "--- :package: Restoring Buildkite prebuilt cache ${PREBUILT_CACHE_NAME}"
  buildkite-agent cache restore --name "${PREBUILT_CACHE_NAME}"
  mkdir -p /tmp/bk-prebuilt
  extra_args+=(--volume /tmp/bk-prebuilt:/prebuilt-cache)
  if [ ! -f /tmp/bk-prebuilt/prebuilt.tar ]; then
    extra_args+=(--env SAVE_PREBUILT_IN_CONTAINER=1)
  fi
fi

if [ "${ENABLE_GCC_CODEGEN:-}" = "1" ]; then
  extra_args+=(--env ENABLE_GCC_CODEGEN=1 --env GCC_EXEC_PREFIX=/usr/lib/gcc/)
fi

if [ -n "${CUSTOM_SCRIPT:-}" ]; then
  extra_args+=(--env "SCRIPT=${CUSTOM_SCRIPT}")
elif [ -n "${DOCKER_SCRIPT:-}" ]; then
  extra_args+=(--env "SCRIPT=/scripts/${DOCKER_SCRIPT}")
fi

if [ -n "${CARGO_UNSTABLE_BUILD_DIR_NEW_LAYOUT:-}" ]; then
  extra_args+=(--env CARGO_UNSTABLE_BUILD_DIR_NEW_LAYOUT)
fi

# Enable IPv6 inside the container without restarting dockerd (needed for libstd tests)
if ! docker network inspect rust-ipv6 >/dev/null 2>&1; then
  docker network create --ipv6 --subnet=fd9a:8454:6789:13f7::/64 rust-ipv6 || true
fi
if docker network inspect rust-ipv6 >/dev/null 2>&1; then
  extra_args+=(--network rust-ipv6)
fi

# Run container with LOCAL_USER_ID=1000 so permission-denied tests match GHA.
# Fix ownership inside the container before src/ci/run.sh drops to `user`.
# shellcheck disable=SC2016
container_cmd='
set -e
u="${LOCAL_USER_ID:-1000}"
if id -u user >/dev/null 2>&1; then
  u="$(id -u user)"
fi
mkdir -p /checkout/obj/tmp /checkout/obj/cores
touch /checkout/obj/github-summary.md
if [ -n "${TMPDIR:-}" ]; then
  mkdir -p "${TMPDIR}"
  chown "${u}:${u}" "${TMPDIR}"
fi
if [ -f /sccache-cache/sccache.tar ] && [ -d /sccache ]; then
  echo "Extracting restored sccache archive into /sccache..."
  tar -xf /sccache-cache/sccache.tar -C /sccache
  rm -f /sccache-cache/sccache.tar
fi
if [ -f /prebuilt-cache/prebuilt.tar ]; then
  echo "Extracting restored prebuilt archive into /checkout/obj..."
  tar -xf /prebuilt-cache/prebuilt.tar -C /checkout/obj
  rm -f /prebuilt-cache/prebuilt.tar
fi
if [ -n "${RESTORE_STAGE_ARTIFACTS_IN_CONTAINER:-}" ]; then
  IFS="," read -ra _in_arts <<< "${RESTORE_STAGE_ARTIFACTS_IN_CONTAINER}"
  for _a in "${_in_arts[@]}"; do
    tar -xf "/stage-in/${_a}.tar" -C /checkout/obj
  done
fi
chown "${u}:${u}" /checkout/obj /checkout/obj/tmp /checkout/obj/cores /checkout/obj/github-summary.md /tmp/toolstate
[ -d /stage-out ] && chown "${u}:${u}" /stage-out
[ -d /checkout/obj/build ] && chown -R "${u}:${u}" /checkout/obj/build
for d in /cargo /bootstrap-cache /sccache; do
  if [ -d "${d}" ]; then
    chown "${u}:${u}" "${d}"
    find "${d}" -maxdepth 2 ! -user "${u}" -exec chown -R "${u}:${u}" {} + 2>/dev/null || chown -R "${u}:${u}" "${d}"
  fi
done
df -h /checkout/obj /bootstrap-cache /cargo 2>/dev/null || true
export RUST_CONFIGURE_ARGS="${RUST_CONFIGURE_ARGS:-} --set build.bootstrap-cache-path=/bootstrap-cache"
if [ -n "${SAVE_STAGE_ARTIFACT_IN_CONTAINER:-}" ] || [ "${SAVE_SCCACHE_IN_CONTAINER:-0}" = "1" ] || [ "${SAVE_PREBUILT_IN_CONTAINER:-0}" = "1" ]; then
  /checkout/src/ci/run.sh
  if [ -n "${SAVE_STAGE_ARTIFACT_IN_CONTAINER:-}" ]; then
    du -sh /checkout/obj/build || true
    _tar_paths=()
    for _p in ${SAVE_STAGE_ARTIFACT_PATHS:-build}; do
      [ -e "/checkout/obj/${_p}" ] && _tar_paths+=("${_p}")
    done
    tar --exclude="build/cache" --exclude="*/incremental" --exclude="*/doc" \
      -cf "/stage-out/${SAVE_STAGE_ARTIFACT_IN_CONTAINER}.tar" \
      -C /checkout/obj "${_tar_paths[@]}"
  fi
  if [ "${SAVE_SCCACHE_IN_CONTAINER:-0}" = "1" ] && [ -d /sccache ]; then
    _sc_mb="$(du -sm /sccache 2>/dev/null | cut -f1)"
    echo "Local /sccache size after run: ${_sc_mb:-0}MB"
    if [ "${_sc_mb:-0}" -ge 20 ]; then
      tar -cf /sccache-cache/sccache.tar -C /sccache .
      chmod 0644 /sccache-cache/sccache.tar
      chown "$(stat -c %u:%g /sccache-cache)" /sccache-cache/sccache.tar 2>/dev/null || true
    fi
  fi
  if [ "${SAVE_PREBUILT_IN_CONTAINER:-0}" = "1" ] && [ -d /checkout/obj/build ]; then
    _ht="$(uname -m)-unknown-linux-gnu"
    _pb_paths=()
    for _p in "build/${_ht}/stage0" "build/bootstrap/debug" "build/${_ht}/bootstrap-tools"; do
      [ -e "/checkout/obj/${_p}" ] && _pb_paths+=("${_p}")
    done
    if [ "${#_pb_paths[@]}" -eq 3 ]; then
      tar --exclude="*/incremental" -cf /prebuilt-cache/prebuilt.tar -C /checkout/obj "${_pb_paths[@]}"
      chmod 0644 /prebuilt-cache/prebuilt.tar
      chown "$(stat -c %u:%g /prebuilt-cache)" /prebuilt-cache/prebuilt.tar 2>/dev/null || true
    fi
  fi
else
  exec /checkout/src/ci/run.sh
fi
'

mid_pid=""
_mid_specs="${MID_STAGE_CHECKPOINTS:-}"
if [ -z "${_mid_specs}" ] && [ -n "${MID_STAGE_ARTIFACT:-}" ]; then
  _mid_specs="${MID_STAGE_ARTIFACT}:${MID_STAGE_PIPELINE:-}"
fi
if [ -n "${_mid_specs}" ]; then
  ensure_zstd
  mkdir -p /tmp/stage-out
  rm -f /tmp/stage-out/.done
  IFS=',' read -ra _mid_list <<< "${_mid_specs}"
  for _spec in "${_mid_list[@]}"; do
    _art="${_spec%%:*}"
    rm -f "/tmp/stage-out/${_art}.tar" "/tmp/stage-out/${_art}.ready" "/tmp/${_art}.tar.zst"
  done
  (
    set -euo pipefail
    for _spec in "${_mid_list[@]}"; do
      _art="${_spec%%:*}"
      _pipe="${_spec#*:}"
      [ "${_pipe}" = "${_spec}" ] && _pipe=""
      while [ ! -f "/tmp/stage-out/${_art}.ready" ]; do
        [ -f /tmp/stage-out/.done ] && exit 0
        sleep 2
      done
      echo "--- :package: Mid-run upload ${_art}"
      zstd -T2 -1 --rm "/tmp/stage-out/${_art}.tar" -o "/tmp/${_art}.tar.zst"
      ls -lh "/tmp/${_art}.tar.zst"
      (cd /tmp && buildkite-agent artifact upload "${_art}.tar.zst")
      rm -f "/tmp/${_art}.tar.zst" "/tmp/stage-out/${_art}.ready"
      if [ -n "${_pipe}" ]; then
        buildkite-agent pipeline upload "${_pipe}"
      fi
    done
  ) &
  mid_pid=$!
fi

docker_rc=0
docker run \
  --workdir /checkout/obj \
  --env SRC=/checkout \
  --env CARGO_HOME=/cargo \
  --env CI=true \
  --env PR_CI_JOB=1 \
  --env GIT_DISCOVERY_ACROSS_FILESYSTEM=1 \
  --env CARGO_REGISTRIES_CRATES_IO_PROTOCOL=sparse \
  --env CACHE_DOMAIN="${CACHE_DOMAIN:-ci-caches.rust-lang.org}" \
  --env GITHUB_STEP_SUMMARY="/checkout/obj/github-summary.md" \
  --env CI_JOB_NAME="${CI_JOB_NAME}" \
  --env CI_JOB_DOC_URL="${CI_JOB_DOC_URL:-}" \
  --env OBJDIR_ON_HOST="${objdir}" \
  --env CODEGEN_BACKENDS \
  --env LLVM_VERSION \
  --env LOCAL_USER_ID=1000 \
  --privileged \
  --volume "${root_dir}:/checkout:ro" \
  --volume "${cargo_home}:/cargo" \
  --volume "${bootstrap_cache}:/bootstrap-cache" \
  --volume "/tmp/toolstate:/tmp/toolstate" \
  "${extra_args[@]}" \
  --init \
  --rm \
  rust-ci \
  /bin/bash -c "${container_cmd}" || docker_rc=$?

if [ -n "${mid_pid}" ]; then
  touch /tmp/stage-out/.done
  wait "${mid_pid}" || { [ "${docker_rc}" -eq 0 ] && docker_rc=$?; }
fi
if [ "${docker_rc}" -ne 0 ]; then
  exit "${docker_rc}"
fi

t_run1=$(date +%s)

# Save prebuilt stage artifact for downstream fan-out shards if requested
t_save0=$(date +%s)
if [ -n "${SAVE_STAGE_ARTIFACT:-}" ]; then
  echo "--- :package: Packing and uploading stage artifact ${SAVE_STAGE_ARTIFACT}"
  ensure_zstd
  if [ "${stage_in_tmpfs}" = "1" ]; then
    zstd -T0 -1 --rm "/tmp/stage-out/${SAVE_STAGE_ARTIFACT}.tar" -o "/tmp/${SAVE_STAGE_ARTIFACT}.tar.zst"
  else
    du -sh "${objdir}/build" || true
    _tar_paths=()
    for _p in ${SAVE_STAGE_ARTIFACT_PATHS:-build}; do
      [ -e "${objdir}/${_p}" ] && _tar_paths+=("${_p}")
    done
    tar -I 'zstd -T0 -1' \
      --exclude='build/cache' \
      --exclude='*/incremental' \
      --exclude='*/doc' \
      -cf "/tmp/${SAVE_STAGE_ARTIFACT}.tar.zst" \
      -C "${objdir}" "${_tar_paths[@]}"
  fi
  rm -rf /tmp/stage-in
  ls -lh "/tmp/${SAVE_STAGE_ARTIFACT}.tar.zst"
  (cd /tmp && buildkite-agent artifact upload "${SAVE_STAGE_ARTIFACT}.tar.zst")
  rm -f "/tmp/${SAVE_STAGE_ARTIFACT}.tar.zst"
  if [ -n "${POST_STAGE_PIPELINE:-}" ]; then
    buildkite-agent pipeline upload "${POST_STAGE_PIPELINE}"
  fi
fi
if [ -n "${SCCACHE_CACHE_NAME:-}" ] && [ -f /tmp/bk-sccache/sccache.tar ]; then
  echo "--- :package: Saving Buildkite cache ${SCCACHE_CACHE_NAME}"
  ls -lh /tmp/bk-sccache/sccache.tar
  buildkite-agent cache save --name "${SCCACHE_CACHE_NAME}"
  rm -rf /tmp/bk-sccache
fi
if [ -n "${PREBUILT_CACHE_NAME:-}" ] && [ -f /tmp/bk-prebuilt/prebuilt.tar ]; then
  echo "--- :package: Saving Buildkite prebuilt cache ${PREBUILT_CACHE_NAME}"
  ls -lh /tmp/bk-prebuilt/prebuilt.tar
  buildkite-agent cache save --name "${PREBUILT_CACHE_NAME}"
  rm -rf /tmp/bk-prebuilt
fi
t_save1=$(date +%s)

echo "TIMING_SUMMARY job=${CI_JOB_NAME} cpus=$(nproc) submodules=$((t_sub1 - t_sub0))s docker=$((t_img1 - t_img0))s restore=$((t_art1 - t_art0))s build=$((t_run1 - t_run0))s save=$((t_save1 - t_save0))s total=$((t_save1 - t_start))s"
if [ -d /cache ]; then
  echo "${BUILDKITE_BUILD_NUMBER:-local} ${CI_JOB_NAME} $(date -u +%H:%M)" >> /cache/.lineage
fi
