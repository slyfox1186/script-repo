use anyhow::{ensure, Context, Result};
use reqwest::Client;
use std::{env, process::Command, time::Duration};

pub const RELEASES: &str = "https://gcc.gnu.org/ftp/gcc/releases/";

pub fn client() -> Result<Client> {
    let agent = match env::var("USER_AGENT") {
        Ok(value) if !value.trim().is_empty() => value,
        _ => {
            let output = Command::new("bash")
                .args(["-ic", r#"printf '\0%s\0' "$USER_AGENT""#])
                .output()
                .context("Reading USER_AGENT from interactive Bash")?;
            ensure!(output.status.success(), "Could not read USER_AGENT");
            shell_agent(&output.stdout)?.to_owned()
        }
    };
    ensure!(
        !agent.trim().is_empty(),
        "Set USER_AGENT to your browser user agent"
    );
    Ok(Client::builder()
        .https_only(true)
        .user_agent(agent.trim())
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .timeout(Duration::from_secs(60))
        .build()?)
}

fn shell_agent(bytes: &[u8]) -> Result<&str> {
    let mut fields = bytes.split(|b| *b == 0);
    let value = fields.nth(1).context("Missing User-Agent delimiter")?;
    ensure!(fields.next().is_some(), "Incomplete User-Agent");
    Ok(std::str::from_utf8(value)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ignore_shell_banner() {
        assert_eq!(
            shell_agent(b"welcome\n\0Browser\0logout\n").unwrap(),
            "Browser"
        );
        assert!(shell_agent(b"banner").is_err());
    }
}
