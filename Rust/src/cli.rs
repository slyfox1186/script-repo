use clap::{CommandFactory, Parser};
use std::ffi::OsString;
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(
    name = "build-gcc",
    version,
    disable_version_flag = true,
    color = if std::env::var_os("NO_COLOR").is_some() { clap::ColorChoice::Never } else { clap::ColorChoice::Auto },
    about = "Build GCC 10 through 15 on Debian or Ubuntu",
    after_help = "Examples:\n  build-gcc\n  build-gcc -V 14 --dry-run\n  build-gcc --versions 12,14-15 --parallel 2"
)]
pub struct Args {
    /// Print the builder version
    #[arg(long, action = clap::ArgAction::Version)]
    version: Option<bool>,

    /// Select GCC majors by list or range (omit for the menu)
    #[arg(short = 'V', long, value_name = "SPEC")]
    pub versions: Option<String>,

    /// Preview the selected builds without installing or downloading sources
    #[arg(long)]
    pub dry_run: bool,

    /// Limit simultaneous GCC builds
    #[arg(long, default_value = "1", value_name = "N", help_heading = "Build")]
    pub parallel: usize,

    /// Build both 32-bit and 64-bit libraries on x86-64
    #[arg(long, help_heading = "Build")]
    pub enable_multilib: bool,

    /// Request static linking of host tools
    #[arg(long = "static", help_heading = "Build")]
    pub static_build: bool,

    /// Copy installed tools to the current directory (requires --static)
    #[arg(short, long, requires = "static_build", help_heading = "Build")]
    pub save: bool,

    /// Omit native CPU tuning
    #[arg(short, long, help_heading = "Build")]
    pub generic: bool,

    /// Retain the private workspace even on build failure
    #[arg(short, long, help_heading = "Build")]
    pub keep_build_dir: bool,

    /// Set host compiler optimization
    #[arg(short = 'O', long, default_value = "3", value_name = "LEVEL",
        value_parser = ["0", "1", "2", "3", "fast", "g", "s"], help_heading = "Build")]
    pub optimization: String,

    /// Install under DIR/gcc-<release> instead of /usr/local/programs/gcc-<release>
    #[arg(short, long, value_name = "DIR", help_heading = "Build")]
    pub prefix: Option<PathBuf>,

    /// Write diagnostic logs to FILE
    #[arg(short, long, value_name = "FILE", help_heading = "Logging")]
    pub log_file: Option<PathBuf>,

    /// Show build stages
    #[arg(short, long, help_heading = "Logging")]
    pub verbose: bool,

    /// Include configuration details
    #[arg(long, help_heading = "Logging")]
    pub debug: bool,
}

impl Args {
    pub fn read(argv: impl IntoIterator<Item = OsString>) -> Result<Self, clap::Error> {
        let argv: Vec<_> = argv.into_iter().collect();
        let invalid = |msg| Self::command().error(clap::error::ErrorKind::ValueValidation, msg);
        for arg in argv.iter().skip(1) {
            let bytes = arg.as_encoded_bytes();
            if bytes.starts_with(b"-") && !bytes.starts_with(b"--") {
                for (i, c) in bytes.iter().enumerate().skip(1) {
                    if *c == b'=' || bytes.get(i + 1) == Some(&b'=') {
                        return Err(invalid("Use a space after a short option"));
                    }
                    if b"VpOl".contains(c) {
                        break;
                    }
                }
            }
        }
        let args = Self::try_parse_from(argv)?;
        if args.parallel == 0 {
            return Err(invalid("--parallel must be positive"));
        }
        if let Some(path) = &args.prefix {
            if !path.is_absolute()
                || path
                    .components()
                    .any(|c| c == std::path::Component::ParentDir)
                || !path
                    .as_os_str()
                    .as_encoded_bytes()
                    .iter()
                    .all(|c| c.is_ascii_alphanumeric() || b"/._+-".contains(c))
            {
                return Err(invalid("Use an absolute prefix with letters, digits, / . _ + - and no parent traversal"));
            }
        }
        Ok(args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn parse(args: &[&str]) -> Result<Args, clap::Error> {
        Args::read(
            std::iter::once("build-gcc")
                .chain(args.iter().copied())
                .map(OsString::from),
        )
    }
    #[test]
    fn cli_forms() {
        Args::command().debug_assert();
        for (long, short, value) in [
            ("versions", "V", "14"),
            ("optimization", "O", "2"),
            ("prefix", "p", "/opt"),
            ("log-file", "l", "a=b"),
            ("parallel", "", "2"),
        ] {
            assert!(parse(&[&format!("--{long}"), value]).is_ok());
            assert!(parse(&[&format!("--{long}={value}")]).is_ok());
            if !short.is_empty() {
                assert!(parse(&[&format!("-{short}"), value]).is_ok());
                assert!(parse(&[&format!("-{short}={value}")]).is_err());
            }
        }
        assert!(parse(&["--static", "--save"]).is_ok());
        for bad in [
            "--parallel=0",
            "--save",
            "--generic=1",
            "-v=true",
            "--dry-run=no",
            "--optimization=bad",
            "--prefix=relative",
            "--prefix=/tmp/../bin",
            "--prefix=/tmp/$x",
            "-vV=14",
        ] {
            assert!(parse(&[bad]).is_err(), "{bad}");
        }
        assert_eq!(
            parse(&["--version"]).unwrap_err().kind(),
            clap::error::ErrorKind::DisplayVersion
        );
    }
}
