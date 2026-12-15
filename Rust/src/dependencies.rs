use crate::{
    config::{MULTILIB_PACKAGES, REQUIRED_PACKAGES},
    system::sudo,
};
use anyhow::{ensure, Context, Result};
use std::{collections::HashSet, process::Command};

fn missing<'a>(required: &[&'a str], output: &str) -> Vec<&'a str> {
    let installed: HashSet<_> = output
        .lines()
        .filter_map(|line| {
            let (package, status) = line.split_once('\t')?;
            status.ends_with(" ok installed").then_some(package)
        })
        .collect();
    required
        .iter()
        .copied()
        .filter(|pkg| !installed.contains(pkg))
        .collect()
}

pub async fn prepare(multilib: bool, dry_run: bool) -> Result<()> {
    let output = Command::new("dpkg-query")
        .args(["-W", "-f=${binary:Package}\t${Status}\n"])
        .output()
        .context("Checking Debian packages")?;
    ensure!(
        output.status.success(),
        "dpkg-query failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut packages = REQUIRED_PACKAGES.to_vec();
    if multilib {
        packages.extend_from_slice(MULTILIB_PACKAGES);
    }
    let native = Command::new("dpkg").arg("--print-architecture").output()?;
    ensure!(
        native.status.success(),
        "Cannot determine Debian architecture"
    );
    let arch = String::from_utf8(native.stdout)?;
    let arch = arch.trim();
    ensure!(!arch.is_empty(), "Missing Debian architecture");
    ensure!(
        !multilib || arch == "amd64",
        "Multilib requires an amd64 host"
    );
    let text = String::from_utf8(output.stdout)?.replace(&format!(":{arch}\t"), "\t");
    let missing = missing(&packages, &text);
    if !missing.is_empty() {
        eprintln!("Missing packages: {}", missing.join(", "));
        if dry_run {
            return Ok(());
        }
        sudo("apt", &["update"]).await?;
        let mut args = vec!["install", "-y", "--no-install-recommends"];
        args.extend(missing);
        sudo("apt", &args).await?;
    }
    if !dry_run {
        for tool in ["gcc", "g++", "tar", "xz", "make", "gpgv"] {
            which::which(tool).with_context(|| format!("Missing {tool}"))?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn installed_only() {
        assert_eq!(
            missing(
                &["a", "b", "c"],
                "a\tinstall ok installed\nb\tdeinstall ok config-files\nc\thold ok installed\n"
            ),
            ["b"]
        );
    }
}
