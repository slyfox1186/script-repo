use crate::config::{GccVersion, AVAILABLE_VERSIONS};
use crate::http_client::RELEASES;
use anyhow::{ensure, Context, Result};
use dialoguer::{MultiSelect, Select};
use regex::Regex;
use std::collections::{BTreeMap, BTreeSet};
use tracing::warn;

pub fn parse_version_spec(spec: &str) -> Result<Vec<u32>> {
    let mut versions = BTreeSet::new();
    let parse = |s: &str| -> Result<u32> {
        let s = s.trim();
        ensure!(
            s.bytes().all(|c| c.is_ascii_digit()),
            "Invalid GCC major: {s}"
        );
        let major = s.parse().context("Expected a GCC major version")?;
        ensure!(
            AVAILABLE_VERSIONS.contains(&major),
            "Unsupported GCC major: {major}"
        );
        Ok(major)
    };
    for part in spec.split(',') {
        if let Some((a, b)) = part.split_once('-') {
            let (a, b) = (parse(a)?, parse(b)?);
            ensure!(a <= b, "Reversed GCC range: {part}");
            versions.extend(a..=b);
        } else {
            versions.insert(parse(part)?);
        }
    }
    Ok(versions.into_iter().collect())
}

pub fn select_versions_interactive() -> Result<Vec<u32>> {
    let items = AVAILABLE_VERSIONS.map(|v| format!("GCC {v}"));
    let choice = Select::new()
        .with_prompt("Choose GCC versions")
        .items(&["One", "Several", "All"])
        .default(0)
        .interact()?;
    match choice {
        0 => Ok(vec![
            AVAILABLE_VERSIONS[Select::new()
                .with_prompt("Select GCC version")
                .items(&items)
                .interact()?],
        ]),
        1 => {
            let indices = MultiSelect::new()
                .with_prompt("[SPACE] Select  [ENTER] Build selected versions")
                .items(&items)
                .interact()?;
            ensure!(!indices.is_empty(), "No versions selected");
            Ok(indices.into_iter().map(|i| AVAILABLE_VERSIONS[i]).collect())
        }
        _ => Ok(AVAILABLE_VERSIONS.to_vec()),
    }
}

fn releases(body: &str) -> Result<BTreeMap<u32, (u32, u32)>> {
    let pattern = Regex::new(r"gcc-([0-9]+)\.([0-9]+)\.([0-9]+)/")?;
    let mut latest = BTreeMap::new();
    for cap in pattern.captures_iter(body) {
        let major = cap[1].parse()?;
        let version = (cap[2].parse()?, cap[3].parse()?);
        let entry = latest.entry(major).or_insert(version);
        *entry = version.max(*entry);
    }
    Ok(latest)
}

pub async fn resolve_versions(client: &reqwest::Client, majors: &[u32]) -> Result<Vec<GccVersion>> {
    let listing = async {
        let body = client
            .get(RELEASES)
            .send()
            .await?
            .error_for_status()?
            .text()
            .await?;
        releases(&body)
    }
    .await
    .unwrap_or_else(|e| {
        warn!("GCC release lookup failed: {e}");
        BTreeMap::new()
    });
    majors
        .iter()
        .map(|&major| {
            let known = match major {
                10..=13 => (5, 0),
                14 => (4, 0),
                15 => (3, 0),
                _ => anyhow::bail!("Unsupported GCC {major}"),
            };
            let (minor, patch) = match listing.get(&major) {
                Some(&v) if v >= known => v,
                _ => {
                    warn!(
                        "Using known GCC {major} release because the listing is missing or stale"
                    );
                    known
                }
            };
            Ok(GccVersion::new(major, format!("{major}.{minor}.{patch}")))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounds_and_deduplication() {
        assert_eq!(
            parse_version_spec("14, 11 - 13,12").unwrap(),
            [11, 12, 13, 14]
        );
        for bad in [
            "",
            "1 3",
            "14,",
            "12,99",
            "13-12",
            "0-4294967295",
            "14-15-15",
            "abc",
        ] {
            assert!(parse_version_spec(bad).is_err());
        }
    }
    #[test]
    fn numeric_latest() {
        let versions = releases("gcc-14.9.4/ gcc-14.10.1/ gcc-15.1.0/ gcc-14.10.0/").unwrap();
        assert_eq!(versions[&14], (10, 1));
    }
}
