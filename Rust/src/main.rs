mod build;
mod cli;
mod config;
mod dependencies;
mod download;
mod environment;
mod http_client;
mod logging;
mod post_install;
mod progress;
mod system;
mod version;

use anyhow::{ensure, Context, Result};
use cli::Args;
use config::{BuildConfig, GccVersion};
use futures::{stream, StreamExt};
use nix::unistd::Uid;
use std::{env, fs, process::Command, time::Instant};
use tokio::{
    signal::unix::{signal, SignalKind},
    sync::Mutex,
};

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let args = Args::read(env::args_os()).unwrap_or_else(|e| e.exit());
    let majors = match &args.versions {
        Some(spec) => version::parse_version_spec(spec)?,
        None => version::select_versions_interactive()?,
    };
    ensure!(
        args.dry_run || !Uid::effective().is_root(),
        "Run build-gcc as an ordinary user"
    );
    logging::init_logging(
        args.verbose,
        args.debug,
        args.log_file.as_deref().filter(|_| !args.dry_run),
    )?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut terminate = signal(SignalKind::terminate())?;
    tokio::select! {
        biased;
        _ = interrupt.recv() => anyhow::bail!("Build interrupted"),
        _ = terminate.recv() => anyhow::bail!("Build terminated"),
        result = execute(&args, &majors) => result,
    }
}

async fn execute(args: &Args, majors: &[u32]) -> Result<()> {
    let client = http_client::client()?;
    let versions = version::resolve_versions(&client, majors).await?;
    let cpus = std::thread::available_parallelism().map_or(1, usize::from);
    let parallel = args.parallel.min(versions.len()).min(cpus);
    let jobs = system::jobs(cpus, parallel);
    for version in &versions {
        println!(
            "{version} -> {}",
            version.install_prefix(args.prefix.as_ref()).display()
        );
    }
    println!("Concurrent builds: {parallel}, make jobs per build: {jobs}");
    if args.dry_run {
        dependencies::prepare(args.enable_multilib, true).await?;
        println!("Dry run complete. No builds or installations started.");
        return Ok(());
    }
    for version in &versions {
        if args.save {
            post_install::check_save(&post_install::save_path(version))?;
        }
        post_install::preflight(
            &version.install_prefix(args.prefix.as_ref()),
            args.prefix.is_some(),
        )?;
    }
    let temp = env::temp_dir().canonicalize()?;
    let cache = system::cache_directory(&temp)?;
    let _lock = system::lock(&cache)?;
    let dir = tempfile::Builder::new()
        .prefix("build-gcc.")
        .tempdir_in(&temp)?;
    let path = dir.path().to_owned();
    system::check_system_resources(&path, versions.len(), parallel)?;
    dependencies::prepare(args.enable_multilib, false).await?;
    let target = Command::new("gcc")
        .arg("-dumpmachine")
        .output()
        .context("Checking GCC target")?;
    ensure!(target.status.success(), "gcc -dumpmachine failed");
    let arch = String::from_utf8(target.stdout)?.trim().to_owned();
    ensure!(!arch.is_empty(), "Missing GCC target");
    let config = BuildConfig::from_args(args, path, arch);
    fs::create_dir(&config.workspace)?;
    if args.keep_build_dir {
        eprintln!("Keeping {}", dir.keep().display());
    }
    download::fetch_keyring(&client, &config.build_dir)
        .await
        .context("Downloading GNU public keyring")?;
    let start = Instant::now();
    let install_lock = Mutex::new(());
    let builds = stream::iter(&versions)
        .map(|version| {
            let build =
                build::build_gcc_version(&config, version, &client, &cache, jobs, &install_lock);
            async move { (version, build.await) }
        })
        .buffer_unordered(parallel);
    futures::pin_mut!(builds);
    let mut failed = 0;
    while let Some((version, result)) = builds.next().await {
        if let Err(e) = result {
            failed += 1;
            eprintln!("{version} failed: {e:#}");
        } else {
            print_success(version, &config);
        }
    }
    eprintln!(
        "{} succeeded, {failed} failed in {:.1}s",
        versions.len() - failed,
        start.elapsed().as_secs_f64()
    );
    ensure!(failed == 0, "One or more GCC builds failed");
    Ok(())
}

fn print_success(version: &GccVersion, config: &BuildConfig) {
    let bin = version.install_prefix(config.prefix.as_ref()).join("bin");
    println!("{version} installed. Add {} to PATH.", bin.display());
}
