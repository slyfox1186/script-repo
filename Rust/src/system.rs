use crate::config::{DISK_SPACE_PER_VERSION_GB, MIN_RAM_MB};
use anyhow::{ensure, Context, Result};
use fs2::FileExt;
use nix::{
    sys::signal::{killpg, Signal},
    unistd::{Pid, Uid},
};
use std::{
    fs::{self, File, OpenOptions},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tokio::process::Command;

pub fn cache_directory(temp: &Path) -> Result<PathBuf> {
    let uid = Uid::effective().as_raw();
    let path = temp.join(format!("build-gcc-{uid}"));
    if let Err(e) = fs::DirBuilder::new().mode(0o700).create(&path) {
        if e.kind() != std::io::ErrorKind::AlreadyExists {
            return Err(e.into());
        }
    }
    let meta = path.symlink_metadata()?;
    ensure!(
        meta.is_dir() && meta.uid() == uid && meta.mode() & 0o077 == 0,
        "Expected private directory at {}",
        path.display()
    );
    Ok(path)
}

pub struct Lock(File);
impl Drop for Lock {
    fn drop(&mut self) {
        let _ = FileExt::unlock(&self.0);
    }
}

pub fn lock(cache: &Path) -> Result<Lock> {
    // Keep one inode across runs. Unlinking on unlock can split competing locks.
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .custom_flags(nix::libc::O_NOFOLLOW)
        .open(cache.join("lock"))?;
    file.try_lock_exclusive()
        .context("Cannot lock workspace. Is another build running?")?;
    Ok(Lock(file))
}

pub fn check_system_resources(dir: &Path, count: usize, parallel: usize) -> Result<()> {
    let mut system = sysinfo::System::new();
    system.refresh_memory();
    let ram = MIN_RAM_MB * parallel as u64;
    ensure!(
        system.available_memory() >> 20 >= ram,
        "Need {ram} MiB free RAM for {parallel} concurrent builds"
    );
    let disk = DISK_SPACE_PER_VERSION_GB * count as u64 + 5;
    ensure!(
        fs2::available_space(dir)? >> 30 >= disk,
        "Need {disk} GiB free on {}",
        dir.display()
    );
    Ok(())
}

pub fn jobs(cpus: usize, parallel: usize) -> usize {
    (cpus.saturating_sub(2) / parallel).max(1)
}

struct ProcessGroup(Option<Pid>);
impl Drop for ProcessGroup {
    fn drop(&mut self) {
        if let Some(pid) = self.0 {
            let _ = killpg(pid, Signal::SIGKILL);
        }
    }
}

pub async fn run(cmd: &mut Command) -> Result<()> {
    let program = cmd.as_std().get_program().to_string_lossy().into_owned();
    // Configure and make spawn descendants. Cancel the whole group before cleanup.
    let mut child = cmd
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("Starting {program}"))?;
    let mut group = ProcessGroup(child.id().map(|id| Pid::from_raw(id as i32)));
    let status = child.wait().await?;
    ensure!(status.success(), "{program} failed with {status}");
    group.0 = None;
    Ok(())
}

pub async fn sudo(program: &str, args: &[&str]) -> Result<()> {
    // Keep sudo in the foreground for prompts. Finish an active package or copy
    // operation before cancellation can remove its workspace.
    let status = std::process::Command::new("sudo")
        .arg(program)
        .args(args)
        .status()
        .with_context(|| format!("Starting sudo {program}"))?;
    tokio::task::yield_now().await;
    ensure!(status.success(), "sudo {program} failed with {status}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn cancelled_process_group() {
        use tokio::time::{timeout, Duration};
        let dir = tempfile::tempdir().unwrap();
        let mut command = Command::new("sh");
        command
            .current_dir(dir.path())
            .args(["-c", "sleep 30 & echo $! > child; wait"]);
        assert!(timeout(Duration::from_millis(300), run(&mut command))
            .await
            .is_err());
        assert_child_stopped(dir.path()).await;
    }
    #[tokio::test]
    async fn failed_parent_stops_descendants() {
        let dir = tempfile::tempdir().unwrap();
        assert!(run(Command::new("sh")
            .current_dir(dir.path())
            .args(["-c", "sleep 30 & echo $! > child; exit 9"]))
        .await
        .is_err());
        assert_child_stopped(dir.path()).await;
    }
    async fn assert_child_stopped(dir: &Path) {
        use tokio::time::{timeout, Duration};
        let pid = fs::read_to_string(dir.join("child")).unwrap();
        let stat = format!("/proc/{}/stat", pid.trim());
        timeout(Duration::from_secs(2), async {
            while let Ok(s) = fs::read_to_string(&stat) {
                if s.contains(") Z ") {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
    #[test]
    fn cache_respects_temp_root() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = cache_directory(tmp.path()).unwrap();
        assert_eq!(cache.parent(), Some(tmp.path()));
        assert_eq!(cache.metadata().unwrap().mode() & 0o077, 0);
    }
    #[test]
    fn lock_contention() {
        let dir = tempfile::tempdir().unwrap();
        let first = lock(dir.path()).unwrap();
        assert!(lock(dir.path()).is_err());
        drop(first);
        assert!(lock(dir.path()).is_ok());
    }
    #[test]
    fn job_budget() {
        assert_eq!(jobs(1, 1), 1);
        assert_eq!(jobs(16, 2), 7);
        assert_eq!(jobs(2, 5), 1);
    }
    #[tokio::test]
    async fn failed_process() {
        assert!(run(&mut Command::new("false")).await.is_err());
    }
}
