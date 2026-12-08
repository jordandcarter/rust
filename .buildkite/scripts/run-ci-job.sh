#!/usr/bin/env bash
set -euo pipefail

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
df -h || true
ls -la /.dockerenv 2>/dev/null || echo "Not inside /.dockerenv"
docker --version || true
docker info 2>/dev/null | grep -E "Storage Driver|Docker Root Dir|Server Version|Operating System" || true
ls -la /cache 2>/dev/null || echo "No /cache mount"

echo "--- :git: Checkout submodules"
git config --global core.autocrlf false
git config --global --add safe.directory "${root_dir}"
src/ci/scripts/checkout-submodules.sh

echo "--- :docker: Resolve and pull rust-ci image (${IMAGE}, ${machine})"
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

echo "--- :rust: Running ${CI_JOB_NAME}"
objdir="${root_dir}/obj"
cargo_home="${HOME}/.cargo"
mkdir -p "${cargo_home}" "${objdir}/tmp" "${objdir}/cores" /tmp/toolstate
touch "${objdir}/github-summary.md"

extra_args=()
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
  --env LOCAL_USER_ID="$(id -u)" \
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
