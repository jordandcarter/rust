# Buildkite CI for `rust-lang/rust`

This branch ports the `rust-lang/rust` Linux PR CI suite to Buildkite using the
upstream Docker images and `x.py` invocations. The goal is to test how far
wall-clock latency can drop at comparable compute cost on large compiler builds.

## What changes in the pipeline

- **Multi-wave ARM64 build-and-test DAG:** `build-aarch64-llvm-22` builds stage 1,
  stage 2 library, and stage 2 `rustdoc` once on a 16-core ARM64 worker and
  emits mid-stage tar checkpoints. Downstream shards (`aarch64-compiler-shard.yml`,
  `aarch64-wave3-shards.yml`, and `aarch64-wave3-rustdoc-shards.yml`) run
  compiler, UI/compiletest, rust-analyzer, Cranelift, library, Cargo, and doc
  suites in parallel across right-sized workers.
- **Shared stage-2 build for tools and Miri:** `build-x86_64-tools` builds the
  stage-2 compiler and library once and passes the artifact to both
  `test-x86_64-tools-suite` and `test-x86_64-gnu-miri`.
- **Split `test-pr-check-1`:** Separates host/reuse checks from cross and
  tier-1 `std` checks onto parallel 4-core workers.
- **Caching and sparse checkouts:** Uses persistent `/cache` volumes,
  branch-scoped ARM64 `sccache` and exact-key prebuilt caches (`cache.yml`),
  cached submodule checkout (`scripts/checkout-submodules-cached.sh`), sparse
  `llvm-project` checkouts, and per-job skipping of unused submodules.

## Files

| Path | Role |
| --- | --- |
| `pipeline.yml` | Top-level PR CI steps, worker queues, and cache anchors |
| `cache.yml` | Branch-scoped ARM64 `sccache` and prebuilt cache keys |
| `aarch64-compiler-shard.yml` | Mid-stage ARM64 compiler and stage-2 Cargo shards |
| `aarch64-wave3-shards.yml` | ARM64 Wave 3a shards launched before `rustdoc` completes |
| `aarch64-wave3-rustdoc-shards.yml` | ARM64 Wave 3b shards launched after `rustdoc` completes |
| `scripts/run-ci-job.sh` | Job runner wrapping upstream Docker images and checkpoints |
| `scripts/checkout-submodules-cached.sh` | Cached git submodule and sparse LLVM checkout helper |
