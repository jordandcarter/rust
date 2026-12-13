use std::collections::HashMap;
use std::path::Path;

use super::*;
use crate::jobs::load_job_db;
use crate::{CI_DIRECTORY, JOBS_YML_PATH, utils};

const BUILDKITE_CONFIG_PATH: &str =
    concat!(env!("CARGO_MANIFEST_DIR"), "/../../../.buildkite/config.yml");

fn load_real_inputs() -> (JobDatabase, BuildkiteConfig, String) {
    let db_str = utils::read_to_string(JOBS_YML_PATH).unwrap();
    let db = load_job_db(&db_str).unwrap();
    let cfg_str = utils::read_to_string(BUILDKITE_CONFIG_PATH).unwrap();
    let cfg = load_config(&cfg_str).unwrap();
    let channel =
        utils::read_to_string(Path::new(CI_DIRECTORY).join("channel")).unwrap().trim().to_string();
    (db, cfg, channel)
}

#[test]
fn real_pr_pipeline_emits_valid_static_dag() {
    let (db, cfg, channel) = load_real_inputs();
    let pipeline = build_pipeline(&db, &cfg, &RunType::PullRequest, &channel).unwrap();

    // Top-level env inherits PR_CI_JOB from jobs.yml envs.pr.
    assert_eq!(pipeline.env.get("PR_CI_JOB").map(String::as_str), Some("1"));

    let by_key: HashMap<&str, &BuildkiteStep> =
        pipeline.steps.iter().map(|s| (s.key.as_str(), s)).collect();

    // Unmodified jobs come directly from jobs.yml with their upstream env and flags.
    let tidy = by_key["test-tidy"];
    assert_eq!(tidy.soft_fail, Some(true));
    assert_eq!(tidy.agents.queue, "linux-small");
    assert_eq!(tidy.env.get("SKIP_SUBMODULES").map(String::as_str), Some("src/gcc"));
    assert!(!tidy.env.contains_key("CUSTOM_SCRIPT"));

    let llvm22 = by_key["test-x86_64-gnu-llvm-22"];
    assert_eq!(llvm22.env.get("ENABLE_GCC_CODEGEN").map(String::as_str), Some("1"));
    assert_eq!(llvm22.env.get("DOCKER_SCRIPT").map(String::as_str), Some("x86_64-gnu-llvm.sh"));
    assert!(!llvm22.env.contains_key("SKIP_SUBMODULES"));

    let gcc = by_key["test-x86_64-gnu-gcc"];
    assert_eq!(gcc.agents.queue, "linux-large");
    assert_eq!(gcc.env.get("CODEGEN_BACKENDS").map(String::as_str), Some("llvm,gcc"));
    assert!(gcc.env.contains_key("CI_JOB_DOC_URL"));
    assert!(!gcc.env.contains_key("SPARSE_LLVM_COMPILER_RT"));

    // Replaced jobs are not emitted directly; unmodified jobs like test-pr-check-1 are.
    assert!(by_key.contains_key("test-pr-check-1"));
    assert!(!by_key.contains_key("test-aarch64-gnu-llvm-22-1"));
    assert!(!by_key.contains_key("test-aarch64-gnu-llvm-22-2"));
    assert!(!by_key.contains_key("test-x86_64-gnu-tools"));

    // Static depends_on wiring for ARM64 (2-stage + parallel cargo) and tools/miri.
    assert_eq!(by_key["test-x86_64-tools-suite"].depends_on, vec!["build-x86_64-tools"]);
    assert_eq!(by_key["test-x86_64-gnu-miri"].depends_on, vec!["build-x86_64-tools"]);
    assert!(by_key["test-aarch64-llvm-22-stage0"].depends_on.is_empty());
    assert_eq!(
        by_key["build-aarch64-llvm-22-stage2"].depends_on,
        vec!["build-aarch64-llvm-22-stage1"]
    );
    assert_eq!(
        by_key["build-aarch64-llvm-22-cargo"].depends_on,
        vec!["build-aarch64-llvm-22-stage1"]
    );
    assert_eq!(
        by_key["test-aarch64-llvm-22-set1-ui"].depends_on,
        vec!["build-aarch64-llvm-22-stage2"]
    );
    assert_eq!(
        by_key["test-aarch64-llvm-22-set1-cargo"].depends_on,
        vec!["build-aarch64-llvm-22-stage2", "build-aarch64-llvm-22-cargo"]
    );
    assert_eq!(
        by_key["test-aarch64-llvm-22-set2-compiler"].depends_on,
        vec!["build-aarch64-llvm-22-stage2"]
    );
    assert_eq!(
        by_key["test-aarch64-llvm-22-set2-ra"].depends_on,
        vec!["build-aarch64-llvm-22-stage2"]
    );

    let ui = &by_key["test-aarch64-llvm-22-set1-ui"].env["CUSTOM_SCRIPT"];
    let cargo = &by_key["test-aarch64-llvm-22-set1-cargo"].env["CUSTOM_SCRIPT"];
    let lib = &by_key["test-aarch64-llvm-22-set1-lib"];
    assert!(ui.contains("tests/coverage-run-rustdoc"));
    assert!(cargo.contains("tests/run-make-cargo"));
    assert_eq!(lib.depends_on, vec!["build-aarch64-llvm-22-stage2"]);
    let library = &lib.env["CUSTOM_SCRIPT"];
    assert!(library.split_whitespace().any(|arg| arg == "tests/run-make"));
    for script in [ui, cargo, library] {
        assert!(script.ends_with("--skip tidy --skip compiler --skip src"), "{script}");
    }

    let set1_other = by_key["test-aarch64-llvm-22-set1-other"].env["CUSTOM_SCRIPT"].as_str();
    assert!(set1_other.contains("--skip tidy --skip compiler --skip src --skip library"));
    for target in
        ["bootstrap-py", "tidyselftest", "tests/ui", "tests/run-make", "tests/run-make-cargo"]
    {
        assert!(set1_other.split(" --skip ").any(|arg| arg == target), "{set1_other}");
    }
    for key in ["test-aarch64-llvm-22-stage0", "build-aarch64-llvm-22-cargo"] {
        assert!(by_key[key].env["CUSTOM_SCRIPT"].contains(" bootstrap-py"));
    }
    for repeated in
        ["stdarch-gen-check", "error-index", "compiler-builtins", "stdarch-intrinsic-test"]
    {
        assert!(!set1_other.contains(repeated), "{set1_other}");
    }

    let set2_misc = by_key["test-aarch64-llvm-22-set2-misc"].env["CUSTOM_SCRIPT"].as_str();
    assert!(
        set2_misc
            .contains("--skip tidy --skip tests --skip library --skip compiler --skip error-index")
    );
    assert!(set2_misc.contains("--skip src/bootstrap"));
    assert!(set2_misc.contains("--skip src/tools/linkchecker"));
    assert!(set2_misc.contains("--skip src/tools/rust-analyzer"));
    assert!(!set2_misc.contains("--skip src/librustdoc"));
    assert!(!set2_misc.contains("--skip tests/ui"));

    // No mid-run dynamic pipeline or unexpanded $KEEP_STAGE anywhere.
    let yaml = render_pipeline_yaml(&pipeline).unwrap();
    assert!(!yaml.contains("MID_STAGE_CHECKPOINTS"));
    assert!(!yaml.contains("POST_STAGE_PIPELINE"));
    assert!(!yaml.contains("PREBUILT_CACHE_NAME"));
    assert!(!yaml.contains("$KEEP_STAGE"));

    // Rendered YAML must parse cleanly.
    let parsed: serde_yaml::Value = serde_yaml::from_str(&yaml).unwrap();
    assert_eq!(parsed["steps"].as_sequence().unwrap().len(), pipeline.steps.len());
}

#[test]
fn real_try_and_auto_pipelines_emit() {
    let (db, cfg, channel) = load_real_inputs();

    let try_pipe = build_pipeline(
        &db,
        &cfg,
        &RunType::TryJob { job_patterns: None, nolimit: false },
        &channel,
    )
    .unwrap();
    assert!(try_pipe.steps.iter().any(|s| s.key == "dist-x86_64-linux-quick"));
    assert!(try_pipe.steps.iter().any(|s| s.key == "dist-aarch64-linux-quick"));

    let auto_pipe = build_pipeline(&db, &cfg, &RunType::AutoJob, &channel).unwrap();
    assert!(auto_pipe.steps.len() > 20);
    // Auto jobs must never inherit PR soft_fail.
    let tidy = auto_pipe.steps.iter().find(|s| s.key == "test-tidy").unwrap();
    assert_eq!(tidy.soft_fail, None);
}

#[test]
fn duplicate_target_in_sharded_group_is_rejected() {
    let (db, mut cfg, _channel) = load_real_inputs();
    let arm_group =
        cfg.sharded_groups.iter_mut().find(|g| g.name == "aarch64-gnu-llvm-22").unwrap();
    let cargo_step =
        arm_group.steps.iter_mut().find(|s| s.key == "test-aarch64-llvm-22-set1-cargo").unwrap();
    cargo_step.x_test.as_mut().unwrap().targets.push("tests/ui".to_string());

    let err = validate_config(&db, &cfg).unwrap_err();
    assert!(err.to_string().contains("tests/ui"), "unexpected error: {err}");
}

#[test]
fn unknown_replaced_job_is_rejected() {
    let (db, mut cfg, _channel) = load_real_inputs();
    cfg.sharded_groups[0].replaces.push("test-does-not-exist".to_string());

    let err = validate_config(&db, &cfg).unwrap_err();
    assert!(err.to_string().contains("test-does-not-exist"), "unexpected error: {err}");
}

#[test]
fn run_type_detection_matches_bors_branches() {
    assert!(matches!(run_type_from_branch("jordan/buildkite-citool", None), RunType::PullRequest));
    assert!(matches!(run_type_from_branch("automation/bors/auto", None), RunType::AutoJob));
    assert!(matches!(run_type_from_branch("main", None), RunType::MainJob));
    match run_type_from_branch("automation/bors/try", Some("try-job: test-tidy")) {
        RunType::TryJob { job_patterns: Some(patterns), nolimit: false } => {
            assert_eq!(patterns, vec!["test-tidy"]);
        }
        other => panic!("unexpected run type: {other:?}"),
    }
}
