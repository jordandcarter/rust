use std::collections::{BTreeMap, HashMap, HashSet};

use anyhow::{Context, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_yaml::Value;

use crate::jobs::{Job, JobDatabase, RunType, SelectedJobs, select_jobs};
use crate::parse_try_job_metadata;

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct BuildkiteConfig {
    pub defaults: BuildkiteDefaults,
    pub queue_mapping: Vec<QueueMapping>,
    #[serde(default)]
    pub job_overrides: BTreeMap<String, JobOverride>,
    #[serde(default)]
    pub sharded_groups: Vec<ShardedGroup>,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct BuildkiteDefaults {
    pub command: String,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub caches: BTreeMap<String, BuildkiteCache>,
}

#[derive(Deserialize, Serialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct BuildkiteCache {
    pub name: String,
    pub size: String,
    pub paths: Vec<String>,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct QueueMapping {
    pub pattern: String,
    pub queue: String,
    pub arch: String,
}

#[derive(Deserialize, Debug, Default)]
#[serde(deny_unknown_fields)]
pub struct JobOverride {
    #[serde(default)]
    pub queue: Option<String>,
    #[serde(default)]
    pub cache: Option<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct ShardedGroup {
    pub name: String,
    pub replaces: Vec<String>,
    pub steps: Vec<ShardedStep>,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct ShardedStep {
    pub key: String,
    pub label: String,
    pub from_job: String,
    #[serde(default)]
    pub depends_on: Vec<String>,
    #[serde(default)]
    pub queue: Option<String>,
    #[serde(default)]
    pub cache: Option<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub keep_stage: Option<KeepStage>,
    #[serde(default)]
    pub script: Option<String>,
    #[serde(default)]
    pub x_test: Option<XTestSpec>,
}

#[derive(Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum KeepStage {
    Stage1,
    Stage1Std2,
    Stage2,
}

impl KeepStage {
    fn flags(self) -> &'static str {
        match self {
            KeepStage::Stage1 => "--keep-stage 0 --keep-stage-std 0 --keep-stage-std 1",
            KeepStage::Stage1Std2 => {
                "--keep-stage 0 --keep-stage-std 0 --keep-stage-std 1 --keep-stage-std 2"
            }
            KeepStage::Stage2 => concat!(
                "--keep-stage 0 --keep-stage 1 ",
                "--keep-stage-std 0 --keep-stage-std 1 --keep-stage-std 2"
            ),
        }
    }
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct XTestSpec {
    pub stage: u8,
    #[serde(default)]
    pub keep_stage: Option<KeepStage>,
    #[serde(default)]
    pub targets: Vec<String>,
    #[serde(default)]
    pub skip: Vec<String>,
    #[serde(default)]
    pub catch_all: Option<CatchAllSpec>,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct CatchAllSpec {
    pub base_skip: Vec<String>,
    #[serde(default)]
    pub skip_prefixes: Vec<String>,
    #[serde(default)]
    pub skip_exact: Vec<String>,
    #[serde(default)]
    pub skip_all_sibling_targets: bool,
}

#[derive(Serialize, Debug)]
pub struct BuildkitePipeline {
    pub env: BTreeMap<String, String>,
    pub steps: Vec<BuildkiteStep>,
}

#[derive(Serialize, Debug)]
pub struct BuildkiteStep {
    pub label: String,
    pub key: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub depends_on: Vec<String>,
    pub command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub soft_fail: Option<bool>,
    pub agents: BuildkiteAgents,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache: Option<BuildkiteCache>,
    pub env: BTreeMap<String, String>,
}

#[derive(Serialize, Debug)]
pub struct BuildkiteAgents {
    pub queue: String,
}

pub fn load_config(yaml: &str) -> anyhow::Result<BuildkiteConfig> {
    serde_yaml::from_str(yaml).context("failed to parse Buildkite config")
}

pub fn run_type_from_env() -> RunType {
    let branch = std::env::var("BUILDKITE_BRANCH").unwrap_or_default();
    let message = std::env::var("BUILDKITE_MESSAGE").ok();
    run_type_from_branch(&branch, message.as_deref())
}

pub fn run_type_from_branch(branch: &str, commit_message: Option<&str>) -> RunType {
    match branch {
        "automation/bors/auto" => RunType::AutoJob,
        "automation/bors/try-perf" => RunType::TryJob { job_patterns: None, nolimit: false },
        "automation/bors/try" => {
            let metadata = parse_try_job_metadata(commit_message);
            let job_patterns =
                if metadata.job_patterns.is_empty() { None } else { Some(metadata.job_patterns) };
            RunType::TryJob { job_patterns, nolimit: metadata.nolimit }
        }
        "main" => RunType::MainJob,
        _ => RunType::PullRequest,
    }
}

pub fn validate_config(db: &JobDatabase, config: &BuildkiteConfig) -> anyhow::Result<()> {
    for job_name in config.job_overrides.keys() {
        if !db.has_job(job_name) {
            bail!("job_overrides references unknown job `{job_name}` not present in jobs.yml");
        }
    }

    let mut replaced_by_group: HashMap<&str, &str> = HashMap::new();
    for group in &config.sharded_groups {
        if group.replaces.is_empty() {
            bail!("sharded group `{}` must replace at least one job", group.name);
        }
        for job_name in &group.replaces {
            if !db.has_job(job_name) {
                bail!(
                    "sharded group `{}` replaces unknown job `{job_name}` not present in jobs.yml",
                    group.name
                );
            }
            if let Some(prev) = replaced_by_group.insert(job_name.as_str(), group.name.as_str()) {
                bail!(
                    "job `{job_name}` is replaced by multiple sharded groups: `{prev}` and `{}`",
                    group.name
                );
            }
        }

        let step_keys: HashSet<&str> = group.steps.iter().map(|s| s.key.as_str()).collect();
        if step_keys.len() != group.steps.len() {
            bail!("sharded group `{}` contains duplicate step keys", group.name);
        }

        let mut claimed_targets: HashMap<&str, &str> = HashMap::new();
        for step in &group.steps {
            if !group.replaces.iter().any(|r| r == &step.from_job) {
                bail!(
                    "step `{}` in group `{}` references `from_job: {}` which is not in `replaces`",
                    step.key,
                    group.name,
                    step.from_job
                );
            }
            if step.script.is_some() == step.x_test.is_some() {
                bail!(
                    "step `{}` in group `{}` must define exactly one of `script` or `x_test`",
                    step.key,
                    group.name
                );
            }
            for dep in &step.depends_on {
                if dep == &step.key {
                    bail!("step `{}` in group `{}` cannot depend on itself", step.key, group.name);
                }
                if !step_keys.contains(dep.as_str()) {
                    bail!(
                        "step `{}` in group `{}` depends on unknown step `{dep}`",
                        step.key,
                        group.name
                    );
                }
            }
            if let Some(cache_name) = &step.cache {
                if !config.defaults.caches.contains_key(cache_name) {
                    bail!(
                        "step `{}` in group `{}` references unknown cache `{cache_name}`",
                        step.key,
                        group.name
                    );
                }
            }
            if let Some(x_test) = &step.x_test {
                if x_test.catch_all.is_some() && !x_test.targets.is_empty() {
                    bail!(
                        "step `{}` in group `{}` cannot combine `catch_all` with `targets`",
                        step.key,
                        group.name
                    );
                }
                if x_test.catch_all.is_none() && x_test.targets.is_empty() {
                    bail!(
                        "step `{}` in group `{}` must specify `targets` or `catch_all`",
                        step.key,
                        group.name
                    );
                }
                for target in &x_test.targets {
                    if let Some(prev) = claimed_targets.insert(target.as_str(), step.key.as_str()) {
                        bail!(
                            "target `{target}` in group `{}` is claimed by both `{prev}` and `{}`",
                            group.name,
                            step.key
                        );
                    }
                }
            }
        }

        validate_acyclic(group)?;

        for step in &group.steps {
            if let Some(x_test) = &step.x_test {
                if let Some(catch_all) = &x_test.catch_all {
                    for exact in &catch_all.skip_exact {
                        if !claimed_targets.contains_key(exact.as_str()) {
                            bail!(
                                "catch-all step `{}` in group `{}` lists `skip_exact: {exact}`, \
                                 which is not claimed by any sibling shard",
                                step.key,
                                group.name
                            );
                        }
                    }
                }
            }
        }
    }

    Ok(())
}

fn validate_acyclic(group: &ShardedGroup) -> anyhow::Result<()> {
    let deps_by_key: HashMap<&str, &[String]> =
        group.steps.iter().map(|s| (s.key.as_str(), s.depends_on.as_slice())).collect();
    let mut visiting = HashSet::new();
    let mut visited = HashSet::new();

    fn visit<'a>(
        key: &'a str,
        deps_by_key: &HashMap<&'a str, &'a [String]>,
        visiting: &mut HashSet<&'a str>,
        visited: &mut HashSet<&'a str>,
        group_name: &str,
    ) -> anyhow::Result<()> {
        if visited.contains(key) {
            return Ok(());
        }
        if !visiting.insert(key) {
            bail!("dependency cycle detected in sharded group `{group_name}` involving `{key}`");
        }
        if let Some(deps) = deps_by_key.get(key) {
            for dep in *deps {
                visit(dep.as_str(), deps_by_key, visiting, visited, group_name)?;
            }
        }
        visiting.remove(key);
        visited.insert(key);
        Ok(())
    }

    for step in &group.steps {
        visit(step.key.as_str(), &deps_by_key, &mut visiting, &mut visited, &group.name)?;
    }
    Ok(())
}

pub fn build_pipeline(
    db: &JobDatabase,
    config: &BuildkiteConfig,
    run_type: &RunType,
    channel: &str,
) -> anyhow::Result<BuildkitePipeline> {
    validate_config(db, config)?;

    let SelectedJobs { jobs, prefix: _, base_env } = select_jobs(run_type, db, channel)?;

    let mut top_env = config.defaults.env.clone();
    for (k, v) in base_env {
        top_env.insert(k.clone(), yaml_value_to_string(k, v)?);
    }

    let selected_by_name: HashMap<&str, &Job> =
        jobs.iter().map(|job| (job.name.as_str(), job)).collect();

    // Activate a sharded group only when all jobs it replaces are in this run.
    let mut active_groups_by_first_job: HashMap<&str, &ShardedGroup> = HashMap::new();
    let mut suppressed_jobs: HashSet<&str> = HashSet::new();
    for group in &config.sharded_groups {
        if group.replaces.iter().all(|name| selected_by_name.contains_key(name.as_str())) {
            let first = group.replaces[0].as_str();
            active_groups_by_first_job.insert(first, group);
            for name in &group.replaces {
                suppressed_jobs.insert(name.as_str());
            }
        }
    }

    let mut steps = Vec::new();
    let mut seen_keys = HashSet::new();

    for job in &jobs {
        if let Some(group) = active_groups_by_first_job.get(job.name.as_str()) {
            let group_steps =
                emit_sharded_group(group, &selected_by_name, config, &top_env, run_type)?;
            for step in group_steps {
                if !seen_keys.insert(step.key.clone()) {
                    bail!("duplicate Buildkite step key `{}`", step.key);
                }
                steps.push(step);
            }
            continue;
        }
        if suppressed_jobs.contains(job.name.as_str()) {
            continue;
        }

        if !job.is_linux() {
            continue;
        }

        let step = emit_plain_job(job, config, &top_env, run_type)?;
        if !seen_keys.insert(step.key.clone()) {
            bail!("duplicate Buildkite step key `{}`", step.key);
        }
        steps.push(step);
    }

    Ok(BuildkitePipeline { env: top_env, steps })
}

pub fn render_pipeline_yaml(pipeline: &BuildkitePipeline) -> anyhow::Result<String> {
    let body = serde_yaml::to_string(pipeline).context("failed to serialize Buildkite YAML")?;
    Ok(format!(
        "# Generated by `citool emit-buildkite` from `jobs.yml` and `.buildkite/config.yml`.\n\
         {body}"
    ))
}

fn emit_plain_job(
    job: &Job,
    config: &BuildkiteConfig,
    top_env: &BTreeMap<String, String>,
    run_type: &RunType,
) -> anyhow::Result<BuildkiteStep> {
    let mapping = resolve_queue(&job.os, &config.queue_mapping).ok_or_else(|| {
        anyhow!("no Buildkite queue_mapping entry matches os `{}` for job `{}`", job.os, job.name)
    })?;
    let override_cfg = config.job_overrides.get(&job.name);

    let queue = override_cfg.and_then(|o| o.queue.as_deref()).unwrap_or(&mapping.queue).to_string();
    let cache_key = override_cfg.and_then(|o| o.cache.as_deref()).unwrap_or(&mapping.arch);
    let cache = config.defaults.caches.get(cache_key).cloned();

    let mut env = BTreeMap::new();
    env.insert("CI_JOB_NAME".to_string(), job.name.clone());
    if let Some(doc_url) = &job.doc_url {
        env.insert("CI_JOB_DOC_URL".to_string(), doc_url.clone());
    }
    for (k, v) in &job.env {
        let rendered = yaml_value_to_string(k, v)?;
        if top_env.get(k) != Some(&rendered) {
            env.insert(k.clone(), rendered);
        }
    }
    if matches!(run_type, RunType::TryJob { job_patterns: None, .. }) {
        env.insert("DIST_TRY_BUILD".to_string(), "1".to_string());
    }
    if let Some(override_cfg) = override_cfg {
        for (k, v) in &override_cfg.env {
            env.insert(k.clone(), v.clone());
        }
    }

    let emoji = if mapping.arch == "arm64" { ":arm:" } else { ":rust:" };
    let soft_fail = (job.continue_on_error == Some(true)).then_some(true);

    Ok(BuildkiteStep {
        label: format!("{emoji} {}", job.name),
        key: job.name.clone(),
        depends_on: vec![],
        command: config.defaults.command.clone(),
        soft_fail,
        agents: BuildkiteAgents { queue },
        cache,
        env,
    })
}

fn emit_sharded_group(
    group: &ShardedGroup,
    selected_by_name: &HashMap<&str, &Job>,
    config: &BuildkiteConfig,
    top_env: &BTreeMap<String, String>,
    run_type: &RunType,
) -> anyhow::Result<Vec<BuildkiteStep>> {
    let sibling_targets: Vec<&str> = group
        .steps
        .iter()
        .filter_map(|s| s.x_test.as_ref())
        .flat_map(|xt| xt.targets.iter().map(String::as_str))
        .collect();

    let mut steps = Vec::with_capacity(group.steps.len());
    for shard in &group.steps {
        let source_job = selected_by_name[shard.from_job.as_str()];
        let mapping = resolve_queue(&source_job.os, &config.queue_mapping).ok_or_else(|| {
            anyhow!(
                "no Buildkite queue_mapping entry matches os `{}` for job `{}`",
                source_job.os,
                source_job.name
            )
        })?;

        let queue = shard.queue.as_deref().unwrap_or(&mapping.queue).to_string();
        let cache_key = shard.cache.as_deref().unwrap_or(&mapping.arch);
        let cache = config.defaults.caches.get(cache_key).cloned();

        let mut env = BTreeMap::new();
        env.insert("CI_JOB_NAME".to_string(), shard.key.clone());
        env.insert("IMAGE".to_string(), source_job.image());
        if let Some(doc_url) = &source_job.doc_url {
            env.insert("CI_JOB_DOC_URL".to_string(), doc_url.clone());
        }
        for (k, v) in &source_job.env {
            if k == "DOCKER_SCRIPT" {
                continue;
            }
            let rendered = yaml_value_to_string(k, v)?;
            if top_env.get(k) != Some(&rendered) {
                env.insert(k.clone(), rendered);
            }
        }
        if matches!(run_type, RunType::TryJob { job_patterns: None, .. }) {
            env.insert("DIST_TRY_BUILD".to_string(), "1".to_string());
        }
        for (k, v) in &shard.env {
            env.insert(k.clone(), v.clone());
        }

        let custom_script = render_shard_script(shard, &sibling_targets)?;
        env.insert("CUSTOM_SCRIPT".to_string(), custom_script);

        let soft_fail = (source_job.continue_on_error == Some(true)).then_some(true);

        steps.push(BuildkiteStep {
            label: shard.label.clone(),
            key: shard.key.clone(),
            depends_on: shard.depends_on.clone(),
            command: config.defaults.command.clone(),
            soft_fail,
            agents: BuildkiteAgents { queue },
            cache,
            env,
        });
    }

    Ok(steps)
}

fn render_shard_script(shard: &ShardedStep, sibling_targets: &[&str]) -> anyhow::Result<String> {
    if let Some(script) = &shard.script {
        let rendered = if let Some(ks) = shard.keep_stage {
            script.replace("$KEEP_STAGE", ks.flags())
        } else {
            script.clone()
        };
        if rendered.contains("$KEEP_STAGE") {
            bail!("step `{}` uses `$KEEP_STAGE` without setting `keep_stage`", shard.key);
        }
        return Ok(rendered);
    }

    let x_test = shard.x_test.as_ref().expect("validated to have script or x_test");
    let mut parts = vec!["../x.py".to_string(), "--stage".to_string(), x_test.stage.to_string()];
    if let Some(ks) = x_test.keep_stage {
        parts.push(ks.flags().to_string());
    }
    parts.push("test".to_string());

    if let Some(catch_all) = &x_test.catch_all {
        let mut skips: Vec<String> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        let mut push_skip = |item: &str| {
            if seen.insert(item.to_string()) {
                skips.push(item.to_string());
            }
        };

        for base in &catch_all.base_skip {
            push_skip(base);
        }
        for exact in &catch_all.skip_exact {
            push_skip(exact);
        }
        for target in sibling_targets {
            if catch_all.skip_all_sibling_targets {
                let already_covered = catch_all.base_skip.iter().any(|base| {
                    *target == base.as_str()
                        || target
                            .strip_prefix(base.as_str())
                            .is_some_and(|rest| rest.starts_with('/'))
                });
                if !already_covered {
                    push_skip(target);
                }
            } else if catch_all
                .skip_prefixes
                .iter()
                .any(|prefix| target.starts_with(prefix.as_str()))
            {
                push_skip(target);
            }
        }
        for skip in skips {
            parts.push("--skip".to_string());
            parts.push(skip);
        }
    } else {
        for target in &x_test.targets {
            parts.push(target.clone());
        }
        for skip in &x_test.skip {
            parts.push("--skip".to_string());
            parts.push(skip.clone());
        }
    }

    Ok(parts.join(" "))
}

fn resolve_queue<'a>(os: &str, mappings: &'a [QueueMapping]) -> Option<&'a QueueMapping> {
    mappings.iter().find(|m| glob_match::glob_match(&m.pattern, os))
}

fn yaml_value_to_string(key: &str, value: &Value) -> anyhow::Result<String> {
    match value {
        Value::Bool(b) => Ok(b.to_string()),
        Value::Number(n) => Ok(n.to_string()),
        Value::String(s) => Ok(s.clone()),
        _ => bail!(
            "unsupported type for environment variable `{key}`; \
             only bool, number, or string is supported"
        ),
    }
}

#[cfg(test)]
mod tests {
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
        let channel = utils::read_to_string(Path::new(CI_DIRECTORY).join("channel"))
            .unwrap()
            .trim()
            .to_string();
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

        // Replaced jobs are not emitted directly.
        assert!(!by_key.contains_key("test-aarch64-gnu-llvm-22-1"));
        assert!(!by_key.contains_key("test-aarch64-gnu-llvm-22-2"));
        assert!(!by_key.contains_key("test-x86_64-gnu-tools"));
        assert!(!by_key.contains_key("test-pr-check-1"));

        // Static depends_on wiring for ARM64 and tools/miri.
        assert_eq!(by_key["test-x86_64-tools-suite"].depends_on, vec!["build-x86_64-tools"]);
        assert_eq!(by_key["test-x86_64-gnu-miri"].depends_on, vec!["build-x86_64-tools"]);
        assert!(by_key["test-aarch64-llvm-22-stage0"].depends_on.is_empty());
        assert_eq!(
            by_key["test-aarch64-llvm-22-set1-ui"].depends_on,
            vec!["build-aarch64-llvm-22"]
        );
        assert_eq!(
            by_key["test-aarch64-llvm-22-set2-compiler"].depends_on,
            vec!["build-aarch64-llvm-22"]
        );

        // Catch-all shards automatically skip every sibling target.
        let set1_other = by_key["test-aarch64-llvm-22-set1-other"].env["CUSTOM_SCRIPT"].as_str();
        assert!(set1_other.contains("--skip tidy --skip compiler --skip src --skip library"));
        assert!(set1_other.contains("--skip tests/ui"));
        assert!(set1_other.contains("--skip tests/run-make-cargo"));
        assert!(set1_other.contains("--skip tidyselftest"));

        let set2_misc = by_key["test-aarch64-llvm-22-set2-misc"].env["CUSTOM_SCRIPT"].as_str();
        assert!(set2_misc.contains(
            "--skip tidy --skip tests --skip library --skip compiler --skip error-index"
        ));
        assert!(set2_misc.contains("--skip src/bootstrap"));
        assert!(set2_misc.contains("--skip src/tools/rust-analyzer"));
        assert!(set2_misc.contains("--skip src/librustdoc"));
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
        let cargo_step = arm_group
            .steps
            .iter_mut()
            .find(|s| s.key == "test-aarch64-llvm-22-set1-cargo")
            .unwrap();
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
        assert!(matches!(
            run_type_from_branch("jordan/buildkite-citool", None),
            RunType::PullRequest
        ));
        assert!(matches!(run_type_from_branch("automation/bors/auto", None), RunType::AutoJob));
        assert!(matches!(run_type_from_branch("main", None), RunType::MainJob));
        match run_type_from_branch("automation/bors/try", Some("try-job: test-tidy")) {
            RunType::TryJob { job_patterns: Some(patterns), nolimit: false } => {
                assert_eq!(patterns, vec!["test-tidy"]);
            }
            other => panic!("unexpected run type: {other:?}"),
        }
    }
}
