use crate::cli::Args;
use std::path::PathBuf;

/// Available GCC major versions
pub const AVAILABLE_VERSIONS: [u32; 6] = [10, 11, 12, 13, 14, 15];

/// Default installation prefix base
pub const DEFAULT_PREFIX_BASE: &str = "/usr/local/programs";

/// Minimum required RAM in MB
pub const MIN_RAM_MB: u64 = 2000;

/// Estimated disk space per GCC version in GB
pub const DISK_SPACE_PER_VERSION_GB: u64 = 25;

/// Maximum download retry attempts
pub const MAX_DOWNLOAD_ATTEMPTS: u32 = 3;

/// GCC version information
#[derive(Debug, Clone)]
pub struct GccVersion {
    /// Major version number (e.g., 13)
    pub major: u32,
    /// Full version string (e.g., "13.2.0")
    pub full: String,
}

impl GccVersion {
    pub fn new(major: u32, full: String) -> Self {
        Self { major, full }
    }

    /// Get the installation prefix for this version
    pub fn install_prefix(&self, user_prefix: Option<&PathBuf>) -> PathBuf {
        if let Some(prefix) = user_prefix {
            prefix.join(format!("gcc-{}", self.full))
        } else {
            PathBuf::from(format!("{}/gcc-{}", DEFAULT_PREFIX_BASE, self.full))
        }
    }

    /// Get the tarball filename
    pub fn tarball_name(&self) -> String {
        format!("gcc-{}.tar.xz", self.full)
    }
}

impl std::fmt::Display for GccVersion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GCC {}", self.full)
    }
}

/// Build configuration derived from CLI arguments
#[derive(Debug, Clone)]
pub struct BuildConfig {
    pub enable_multilib: bool,
    pub static_build: bool,
    pub generic: bool,
    pub optimization: String,
    pub prefix: Option<PathBuf>,
    pub save_binaries: bool,
    pub target_arch: String,
    pub build_dir: PathBuf,
    pub workspace: PathBuf,
}

impl BuildConfig {
    /// Create a new BuildConfig from CLI args and detected system info
    pub fn from_args(args: &Args, build_dir: PathBuf, target_arch: String) -> Self {
        let workspace = build_dir.join("workspace");
        Self {
            enable_multilib: args.enable_multilib,
            static_build: args.static_build,
            generic: args.generic,
            optimization: args.optimization.clone(),
            prefix: args.prefix.clone(),
            save_binaries: args.save,
            target_arch,
            build_dir,
            workspace,
        }
    }

    /// Get the optimization flag
    pub fn optimization_flag(&self) -> String {
        format!("-O{}", self.optimization)
    }

    /// Get CFLAGS for the build
    pub fn cflags(&self) -> String {
        let mut flags = format!("{} -pipe", self.optimization_flag());

        if !self.generic
            && (self.target_arch.starts_with("x86_64-") || self.target_arch.starts_with("aarch64-"))
        {
            flags.push_str(" -march=native");
        }

        flags.push_str(" -fstack-protector-strong");
        flags
    }

    pub fn ldflags(&self) -> String {
        let mut flags = String::new();

        if self.static_build {
            flags.push_str("-static ");
        }

        flags.push_str("-Wl,-z,relro -Wl,-z,now");

        flags
    }
}

/// Required system packages for building GCC
pub const REQUIRED_PACKAGES: &[&str] = &[
    "build-essential",
    "binutils",
    "gawk",
    "m4",
    "flex",
    "bison",
    "texinfo",
    "patch",
    "ca-certificates",
    "ccache",
    "autoconf",
    "automake",
    "zlib1g-dev",
    "libisl-dev",
    "libgmp-dev",
    "libmpfr-dev",
    "libmpc-dev",
    "xz-utils",
    "gpgv",
    "tar",
    "libzstd-dev",
];

/// Additional packages for multilib support
pub const MULTILIB_PACKAGES: &[&str] = &["libc6-dev-i386", "g++-multilib"];
