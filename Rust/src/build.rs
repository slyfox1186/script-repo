use crate::{
    config::{BuildConfig, GccVersion},
    download::download_gcc_source,
    environment, post_install,
    system::run,
};
use anyhow::{Context, Result};
use std::{fs, path::Path};
use tokio::{process::Command, sync::Mutex};
use tracing::{debug, info};

fn options(config: &BuildConfig, version: &GccVersion, install: &Path) -> Vec<String> {
    let mut args = vec![
        format!("--prefix={}", install.display()),
        format!("--program-suffix=-{}", version.major),
    ];
    let mut flags = vec![
        "--enable-languages=all",
        "--disable-bootstrap",
        "--enable-checking=release",
        "--disable-nls",
        "--enable-shared",
        "--enable-threads=posix",
        "--with-system-zlib",
        "--with-gcc-major-version-only",
        "--enable-default-pie",
        "--enable-gnu-unique-object",
    ];
    flags.push(if config.enable_multilib {
        "--enable-multilib"
    } else {
        "--disable-multilib"
    });
    if version.major >= 12 {
        flags.push("--with-link-serialization=2");
    }
    if config.target_arch.starts_with("x86_64-") {
        if config.generic {
            flags.push("--with-tune=generic");
        }
        if version.major >= 13 {
            flags.push("--enable-cet");
        }
    }
    if which::which("nvcc").is_ok() && which::which("nvptx-none-as").is_ok() {
        flags.push("--enable-offload-targets=nvptx-none");
    }
    args.extend(flags.into_iter().map(str::to_owned));
    args
}

pub async fn build_gcc_version(
    config: &BuildConfig,
    version: &GccVersion,
    client: &reqwest::Client,
    cache: &Path,
    jobs: usize,
    install_lock: &Mutex<()>,
) -> Result<()> {
    let install = version.install_prefix(config.prefix.as_ref());
    info!("Downloading and verifying {version}");
    let archive = download_gcc_source(client, version, &config.build_dir, cache).await?;
    let root = config.workspace.join(&version.full);
    fs::create_dir(&root)?;
    run(Command::new("tar")
        .arg("-Jxf")
        .arg(archive)
        .arg("-C")
        .arg(&root))
    .await
    .context("Extracting GCC")?;
    let source = root.join(format!("gcc-{}", version.full));
    let build = root.join("build");
    fs::create_dir(&build)?;
    let mut configure = Command::new(source.join("configure"));
    configure
        .current_dir(&build)
        .args(options(config, version, &install));
    environment::configure(&mut configure, config)?;
    debug!(?configure, "Configure");
    info!("Configuring {version}");
    run(&mut configure)
        .await
        .context("Configure failed. Use --keep-build-dir to retain config.log")?;
    let mut make = Command::new("make");
    make.current_dir(&build).arg(format!("-j{jobs}"));
    environment::with_ccache(&mut make)?;
    info!("Building {version} with {jobs} jobs");
    run(&mut make).await.context("Compiling GCC")?;
    let _guard = install_lock.lock().await;
    info!("Installing {version}");
    post_install::install(config, version, &build, &install).await
}
