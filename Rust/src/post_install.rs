use crate::{
    config::{BuildConfig, GccVersion},
    system::{run, sudo},
};
use anyhow::{ensure, Context, Result};
use std::{
    fs, io,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
};
use tokio::process::Command;
use tracing::warn;

pub fn preflight(dir: &Path, custom: bool) -> Result<bool> {
    ensure!(
        !dir.try_exists()? && !dir.is_symlink(),
        "Refusing to replace {}",
        dir.display()
    );
    let parent = dir.parent().context("Missing install prefix")?;
    let existing = parent
        .ancestors()
        .find(|p| p.exists())
        .context("No existing parent")?;
    ensure!(
        existing.is_dir(),
        "Expected a directory at {}",
        existing.display()
    );
    if custom && nix::unistd::access(existing, nix::unistd::AccessFlags::W_OK).is_ok() {
        return Ok(true);
    }
    trusted(existing)?;
    if !custom {
        trusted(
            Path::new("/usr/local/bin")
                .ancestors()
                .find(|p| p.exists())
                .context("Missing system link directory")?,
        )?;
    }
    which::which("sudo").context("System installation requires sudo")?;
    Ok(false)
}

fn trusted(path: &Path) -> Result<()> {
    for part in path.ancestors() {
        let meta = part.symlink_metadata()?;
        ensure!(
            meta.is_dir() && meta.uid() == 0 && meta.mode() & 0o022 == 0,
            "Unsafe system installation directory: {}",
            part.display()
        );
    }
    Ok(())
}

fn tools(bin: &Path, version: &GccVersion) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for entry in fs::read_dir(bin)? {
        let path = entry?.path();
        let Some(name) = path.file_name().and_then(|v| v.to_str()) else {
            continue;
        };
        if name.ends_with(&format!("-{}", version.major))
            && path.is_file()
            && path.metadata()?.permissions().mode() & 0o111 != 0
        {
            paths.push(path);
        }
    }
    ensure!(
        paths.contains(&bin.join(format!("gcc-{}", version.major))),
        "Missing installed gcc-{} in {}",
        version.major,
        bin.display()
    );
    Ok(paths)
}

async fn publish(dir: &Path, programs: &[PathBuf]) -> Result<()> {
    trusted(dir)?;
    trusted(&dir.join("bin"))?;
    sudo("mkdir", &["-p", "/usr/local/bin"]).await?;
    trusted(Path::new("/usr/local/bin"))?;
    for path in programs {
        let name = path.file_name().context("Invalid program name")?;
        let link = Path::new("/usr/local/bin").join(name);
        if link.is_symlink() {
            if fs::read_link(&link)? != *path {
                warn!("Leaving existing link {} unchanged", link.display());
            }
            continue;
        }
        if link.try_exists()? {
            warn!("Leaving {} unchanged", link.display());
            continue;
        }
        sudo(
            "ln",
            &[
                "-sT",
                path.to_str().context("Invalid program path")?,
                link.to_str().context("Invalid link path")?,
            ],
        )
        .await?;
    }
    Ok(())
}

pub fn save_path(version: &GccVersion) -> PathBuf {
    PathBuf::from(format!("gcc-{}-static-binaries", version.full))
}

pub fn check_save(path: &Path) -> Result<()> {
    use nix::unistd::{access, AccessFlags};
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    ensure!(
        parent.is_dir(),
        "Missing save directory parent: {}",
        parent.display()
    );
    access(parent, AccessFlags::W_OK | AccessFlags::X_OK)
        .with_context(|| format!("Cannot save binaries under {}", parent.display()))?;
    ensure!(
        !path.try_exists()? && !path.is_symlink(),
        "Refusing to replace {}",
        path.display()
    );
    Ok(())
}

fn save(programs: &[PathBuf], dest: &Path) -> Result<()> {
    fs::create_dir(dest).with_context(|| format!("Creating new directory {}", dest.display()))?;
    for path in programs {
        let mut input = fs::File::open(path)?;
        let mut output =
            fs::File::create_new(dest.join(path.file_name().context("Missing file name")?))?;
        io::copy(&mut input, &mut output)?;
        output.set_permissions(fs::Permissions::from_mode(0o755))?;
    }
    Ok(())
}

pub async fn install(
    config: &BuildConfig,
    version: &GccVersion,
    build: &Path,
    dir: &Path,
) -> Result<()> {
    let parent = dir.parent().context("Missing install prefix")?;
    let local = preflight(dir, config.prefix.is_some())?;
    if local {
        fs::create_dir_all(parent)?;
        fs::create_dir(dir)?;
        run(Command::new("make").arg("install-strip").current_dir(build)).await?;
    } else {
        // Run the build's install recipes without root privileges.
        let stage = build.join("stage");
        run(Command::new("make")
            .arg("install-strip")
            .arg(format!("DESTDIR={}", stage.display()))
            .current_dir(build))
        .await?;
        let staged = stage.join(dir.strip_prefix("/")?);
        tools(&staged.join("bin"), version)?;
        let base = parent.to_str().context("Invalid install prefix")?;
        sudo("mkdir", &["-p", base]).await?;
        trusted(parent)?;
        sudo(
            "mkdir",
            &[dir.to_str().context("Invalid installation path")?],
        )
        .await?;
        sudo(
            "cp",
            &[
                "-RT",
                "--preserve=links",
                staged.to_str().context("Invalid staging path")?,
                dir.to_str().context("Invalid installation path")?,
            ],
        )
        .await?;
    }
    let programs = tools(&dir.join("bin"), version)?;
    if config.prefix.is_none() {
        publish(dir, &programs).await?;
    }
    if config.save_binaries {
        save(&programs, &save_path(version))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn local_install_stays_in_prefix() {
        let root = tempfile::tempdir().unwrap();
        let args = crate::cli::Args::read([
            "build-gcc".into(),
            "--prefix".into(),
            root.path().as_os_str().to_owned(),
        ])
        .unwrap();
        let config =
            BuildConfig::from_args(&args, root.path().to_owned(), "x86_64-linux-gnu".into());
        let version = GccVersion::new(14, "14.4.0".into());
        let dir = version.install_prefix(config.prefix.as_ref());
        fs::write(
            root.path().join("Makefile"),
            "install-strip:\n\tmkdir -p gcc-14.4.0/bin\n\tcp /bin/true gcc-14.4.0/bin/gcc-14\n",
        )
        .unwrap();
        install(&config, &version, root.path(), &dir).await.unwrap();
        assert!(dir.join("bin/gcc-14").is_file());
        assert!(preflight(&dir, true).is_err());
    }
    #[test]
    fn save_rejects_read_only_parent() {
        if nix::unistd::Uid::effective().is_root() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o555)).unwrap();
        let result = check_save(&dir.path().join("gcc-14.4.0-static-binaries"));
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
        assert!(result.is_err());
    }
    #[test]
    fn save_preserves_existing_files() {
        let tmp = tempfile::tempdir().unwrap();
        let gcc = tmp.path().join("gcc-14");
        fs::write(&gcc, "test").unwrap();
        let version = GccVersion::new(14, "14.4.0".into());
        assert!(tools(tmp.path(), &version).is_err());
        fs::set_permissions(&gcc, fs::Permissions::from_mode(0o755)).unwrap();
        let paths = tools(tmp.path(), &version).unwrap();
        let dest = tmp.path().join("saved");
        check_save(&dest).unwrap();
        save(&paths, &dest).unwrap();
        assert!(check_save(&dest).is_err());
        assert!(save(&paths, &dest).is_err());
        assert_eq!(fs::read(dest.join("gcc-14")).unwrap(), b"test");
    }
}
