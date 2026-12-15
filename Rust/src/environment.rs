use crate::config::BuildConfig;
use anyhow::Result;
use std::{env, path::Path};
use tokio::process::Command;

pub fn configure(cmd: &mut Command, config: &BuildConfig) -> Result<()> {
    let flags = config.cflags();
    cmd.env("CC", "gcc")
        .env("CXX", "g++")
        .env("CFLAGS", &flags)
        .env("CXXFLAGS", &flags)
        .env("LDFLAGS", config.ldflags());
    if config.optimization != "0" {
        cmd.env("CPPFLAGS", "-D_FORTIFY_SOURCE=2");
    }
    with_ccache(cmd)
}

pub fn with_ccache(cmd: &mut Command) -> Result<()> {
    let cache = Path::new("/usr/lib/ccache");
    if cache.is_dir() {
        let path = env::var_os("PATH").unwrap_or_default();
        cmd.env(
            "PATH",
            env::join_paths(std::iter::once(cache.to_owned()).chain(env::split_paths(&path)))?,
        );
    }
    Ok(())
}
