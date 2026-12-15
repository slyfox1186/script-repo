use crate::{
    config::{GccVersion, MAX_DOWNLOAD_ATTEMPTS},
    http_client::RELEASES,
    progress::create_download_bar,
};
use anyhow::{ensure, Context, Result};
use reqwest::Client;
use sha2::{Digest, Sha512};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{
    fs,
    io::{AsyncReadExt, AsyncWriteExt},
};
use tracing::{info, warn};
pub async fn fetch_keyring(client: &Client, build: &Path) -> Result<()> {
    let bytes = client
        .get("https://ftp.gnu.org/gnu/gnu-keyring.gpg")
        .send()
        .await?
        .error_for_status()?
        .bytes()
        .await?;
    fs::write(build.join("gnu.gpg"), bytes).await?;
    Ok(())
}

// GCC publishes these signing fingerprints at https://gcc.gnu.org/mirrors.html.
fn release_signature(status: &str) -> bool {
    status.lines().any(|line| {
        matches!(
            line.strip_prefix("[GNUPG:] VALIDSIG ")
                .and_then(|s| s.split_whitespace().next()),
            Some(
                "7F74F97C103468EE5D750B583AB00996FC26A641"
                    | "D3A93CAD751C2AF4F8C7AD516C35B99309B5FA62"
            )
        )
    })
}

async fn authenticate(client: &Client, url: &str, path: &Path, build: &Path) -> Result<()> {
    let sig = path.with_extension("xz.sig");
    let bytes = client
        .get(format!("{url}.sig"))
        .send()
        .await?
        .error_for_status()?
        .bytes()
        .await?;
    fs::write(&sig, bytes).await?;
    let result = tokio::process::Command::new("gpgv")
        .kill_on_drop(true)
        .args(["--status-fd", "1", "--keyring"])
        .arg(build.join("gnu.gpg"))
        .arg(sig)
        .arg(path)
        .output()
        .await?;
    ensure!(
        result.status.success() && release_signature(&String::from_utf8_lossy(&result.stdout)),
        "GCC release signature missing, invalid or unrecognized for {url}: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    Ok(())
}

fn checksum(body: &str, name: &str) -> Result<String> {
    let mut matches = body.lines().filter_map(|line| {
        let mut fields = line.split_whitespace();
        let digest = fields.next()?;
        let file = fields.next()?;
        let file = file.strip_prefix('*').unwrap_or(file);
        (file == name && fields.next().is_none()).then_some(digest)
    });
    let hash = matches
        .next()
        .with_context(|| format!("Missing SHA-512 for {name}"))?;
    ensure!(
        matches.next().is_none()
            && hash.len() == 128
            && hash.bytes().all(|c| c.is_ascii_hexdigit()),
        "Ambiguous or invalid SHA-512 for {name}"
    );
    Ok(hash.to_ascii_lowercase())
}

async fn verified(path: &Path, expected: &str) -> Result<bool> {
    let mut file = fs::File::open(path).await?;
    let mut hash = Sha512::new();
    let mut buffer = vec![0; 256 * 1024];
    loop {
        let n = file.read(&mut buffer).await?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    Ok(format!("{:x}", hash.finalize()) == expected)
}

async fn fetch(client: &Client, url: &str, dest: &Path, expected: &str) -> Result<()> {
    let mut response = client
        .get(url)
        .timeout(Duration::from_secs(600))
        .send()
        .await?
        .error_for_status()?;
    let bar = create_download_bar(response.content_length().unwrap_or(0));
    let mut output = fs::File::create(dest).await?;
    let mut hash = Sha512::new();
    while let Some(chunk) = response.chunk().await? {
        output.write_all(&chunk).await?;
        hash.update(&chunk);
        bar.inc(chunk.len() as u64);
    }
    output.flush().await?;
    ensure!(
        format!("{:x}", hash.finalize()) == expected,
        "SHA-512 mismatch for {url}"
    );
    bar.finish_and_clear();
    Ok(())
}

pub async fn download_gcc_source(
    client: &Client,
    version: &GccVersion,
    build: &Path,
    cache: &Path,
) -> Result<PathBuf> {
    let name = version.tarball_name();
    let base = format!("{RELEASES}gcc-{}/", version.full);
    let body = client
        .get(format!("{base}sha512.sum"))
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let expected = checksum(&body, &name)?;
    let url = format!("{base}{name}");
    let dest = build.join(&name);
    let cached = cache.join(&name);
    // Verify the private copy that tar will read, even on cache hits.
    if cached.is_file() && !cached.is_symlink() {
        fs::copy(&cached, &dest).await?;
        if verified(&dest, &expected).await? {
            authenticate(client, &url, &dest, build).await?;
            info!("Verified cached {name}");
            return Ok(dest);
        }
        warn!("Discarding corrupt cache entry for {name}");
        fs::remove_file(&cached).await?;
    }
    for attempt in 1..=MAX_DOWNLOAD_ATTEMPTS {
        match fetch(client, &url, &dest, &expected).await {
            Ok(()) => break,
            Err(e) if attempt < MAX_DOWNLOAD_ATTEMPTS => {
                warn!("Download {attempt} failed: {e:#}");
                tokio::time::sleep(Duration::from_secs(2)).await;
            }
            Err(e) => return Err(e),
        }
    }
    authenticate(client, &url, &dest, build).await?;
    // Both directories share a temporary root. Publish only a complete, verified archive.
    if let Err(e) = fs::hard_link(&dest, &cached).await {
        warn!("Could not cache {name}: {e}");
    }
    Ok(dest)
}

#[cfg(test)]
mod tests {
    #[test]
    fn signer_pin() {
        assert!(release_signature(
            "[GNUPG:] VALIDSIG 7F74F97C103468EE5D750B583AB00996FC26A641 2026"
        ));
        assert!(!release_signature("[GNUPG:] VALIDSIG unknown"));
        assert!(!release_signature(
            "GOODSIG 7F74F97C103468EE5D750B583AB00996FC26A641"
        ));
    }
    use super::*;
    #[test]
    fn exact_checksum() {
        let h = "a".repeat(128);
        let s = format!("{h}  gcc.tar.xz.sig\n{h} *gcc.tar.xz");
        assert_eq!(checksum(&s, "gcc.tar.xz").unwrap(), h);
        for bad in [
            "",
            "abc gcc.tar.xz",
            &format!("{h} gcc.tar.xz.sig"),
            &format!("{s}\n{s}"),
            &format!("{} gcc.tar.xz", "z".repeat(128)),
        ] {
            assert!(checksum(bad, "gcc.tar.xz").is_err());
        }
    }
    #[tokio::test]
    async fn rejects_changed_content() {
        let f = tempfile::NamedTempFile::new().unwrap();
        let hash = format!("{:x}", Sha512::digest(b"source"));
        fs::write(f.path(), "source").await.unwrap();
        assert!(verified(f.path(), &hash).await.unwrap());
        fs::write(f.path(), "other").await.unwrap();
        assert!(!verified(f.path(), &hash).await.unwrap());
    }
}
