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
free -h || true
df -h / /gitmirror 2>/dev/null || df -h

echo "--- :git: Checkout submodules"
t_sub0=$(date +%s)
git config --global core.autocrlf false
git config --global --add safe.directory "${root_dir}"
src/ci/scripts/checkout-submodules.sh
src/ci/scripts/verify-line-endings.sh
src/ci/scripts/verify-stable-version-number.sh
t_sub1=$(date +%s)

echo "--- :docker: Resolve and pull rust-ci image (${IMAGE}, ${machine})"
t_img0=$(date +%s)
hash_key=/tmp/.docker-hash-key.txt
rm -f "${hash_key}"
echo "${IMAGE}" >> "${hash_key}"
cat "${dockerfile}" >> "${hash_key}"

copied_files=/tmp/.docker-copied-files.txt
rm -f "${copied_files}"
for i in $(sed -n -e '/^COPY --from=/! s/^COPY \(.*\) .*$/\1/p' "${dockerfile}"); do
  find "${script_dir}/${i}" -type f >> "${copied_files}"
done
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

echo "--- :rust: Running ${CI_JOB_NAME}"
t_run0=$(date +%s)
objdir="${root_dir}/obj"
cargo_home="${HOME}/.cargo"
mkdir -p "${cargo_home}" "${objdir}/tmp" "${objdir}/cores" /tmp/toolstate
touch "${objdir}/github-summary.md"

extra_args=()
if [ -d /gitmirror ]; then
  extra_args+=(--volume /gitmirror:/gitmirror:ro)
fi

if [ -n "${SCCACHE_BUCKET:-}" ]; then
  extra_args+=(--env SCCACHE_BUCKET --env SCCACHE_REGION --env AWS_REGION --env SCCACHE_S3_NO_CREDENTIALS=1)
else
  mkdir -p "${HOME}/.cache/sccache"
  extra_args+=(--env SCCACHE_DIR=/sccache --volume "${HOME}/.cache/sccache:/sccache")
fi

if [ "${ENABLE_GCC_CODEGEN:-}" = "1" ]; then
  extra_args+=(--env ENABLE_GCC_CODEGEN=1 --env GCC_EXEC_PREFIX=/usr/lib/gcc/)
fi

if [ -n "${DOCKER_SCRIPT:-}" ]; then
  extra_args+=(--env "SCRIPT=/scripts/${DOCKER_SCRIPT}")
fi

if [ -n "${CARGO_UNSTABLE_BUILD_DIR_NEW_LAYOUT:-}" ]; then
  extra_args+=(--env CARGO_UNSTABLE_BUILD_DIR_NEW_LAYOUT)
fi

uid="$(id -u)"
if [ "${uid}" = "0" ]; then
  extra_args+=(--env NO_CHANGE_USER=1)
else
  extra_args+=(--env "LOCAL_USER_ID=${uid}")
fi

# Enable IPv6 inside the container without restarting dockerd (needed for libstd tests)
if ! docker network inspect rust-ipv6 >/dev/null 2>&1; then
  docker network create --ipv6 --subnet=fd9a:8454:6789:13f7::/64 rust-ipv6 || true
fi
if docker network inspect rust-ipv6 >/dev/null 2>&1; then
  extra_args+=(--network rust-ipv6)
fi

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
  --privileged \
  --volume "${root_dir}:/checkout:ro" \
  --volume "${objdir}:/checkout/obj" \
  --volume "${cargo_home}:/cargo" \
  --volume "/tmp/toolstate:/tmp/toolstate" \
  "${extra_args[@]}" \
  --init \
  --rm \
  rust-ci \
  /checkout/src/ci/run.sh

t_run1=$(date +%s)
echo "TIMING_SUMMARY job=${CI_JOB_NAME} cpus=$(nproc) submodules=$((t_sub1 - t_sub0))s docker=$((t_img1 - t_img0))s build=$((t_run1 - t_run0))s total=$((t_run1 - t_start))s"
