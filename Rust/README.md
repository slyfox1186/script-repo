# build-gcc

Build one or more GCC releases from majors 10 through 15 on Debian or Ubuntu. Each release gets its own directory and versioned commands such as `gcc-14` and `g++-14`.

## Install the builder

From the repository's `Rust` directory, use Rust 1.88 or later with Cargo, pkg-config and the OpenSSL development headers.

```bash
cargo install --locked --path .
build-gcc --version
```

Run as an ordinary user. Export a browser User-Agent in `USER_AGENT`. If it is missing, the builder checks interactive Bash. Network access is required for release metadata and verification.

## Choose versions

```bash
build-gcc
build-gcc -V 14 --dry-run
build-gcc --versions=12,14-15 --parallel 2
build-gcc -V 14 --prefix "$HOME/compilers" --generic
```

The bare command opens a menu. In the checklist, Space selects or clears an item and Enter accepts the checked versions. Lists and ranges are combined and deduplicated. A reversed range or unsupported major stops the whole request before package installation.

A dry run reads the release listing and local package status, then prints the selected destinations and job counts. It skips the build workspace, log file, cache, resource checks, source downloads and installation. If the listing fails or is stale, the builder warns and uses a known release for each affected major.

## Options

| Option | Effect |
| --- | --- |
| `-V, --versions SPEC` | Select majors such as `10,12-14`. |
| `--dry-run` | Preview the build. |
| `--parallel N` | Build up to N releases concurrently, sharing the CPU budget. Installation runs one release at a time. |
| `-p, --prefix DIR` | Choose an absolute base directory. Use letters, digits, slashes, dots, underscores, plus or minus signs. Parent traversal is rejected. |
| `-O, --optimization LEVEL` | Choose 0, 1, 2, 3, fast, g or s. The default is 3. |
| `-g, --generic` | Omit native tuning and request generic tuning on x86-64. |
| `--enable-multilib` | Request 32-bit and 64-bit support on amd64. |
| `--static` | Request static linking of host tools. Availability depends on the installed libraries. |
| `-s, --save` | With `--static`, copy versioned executables to a new `gcc-<release>-static-binaries` directory under the current directory. They may still need the compiler installation. |
| `-k, --keep-build-dir` | Retain the workspace, including configure logs, after a build. |
| `-l, --log-file FILE` | Append builder diagnostics to a file. Child command output stays on the terminal. |
| `-v, --verbose` | Show build stages. |
| `--debug` | Include configure details. |
| `--version` | Print the builder version. |
| `-h, --help` | Show usage and examples. |

## What a build changes

Allow 25 GiB per selected release plus 5 GiB on the temporary filesystem and at least 2,000 MiB of available RAM per simultaneous build. These are minimum checks. Large parallel builds may need much more memory and the destination needs separate storage.

The builder checks Debian package status and uses sudo and apt to install missing dependencies from the list in `src/config.rs`. These include the GMP, MPFR, MPC and ISL development packages. The build uses those libraries directly. It requests all available GCC languages and disables bootstrap. NVPTX detection checks for nvcc and nvptx-none-as.

On interruption, the builder stops active compiler process groups. An active sudo command stays in the foreground so it can finish before workspace cleanup. A failed build returns a nonzero exit status.

The builder downloads from the [GCC release archive](https://gcc.gnu.org/ftp/gcc/releases/). It checks SHA-512 and verifies the detached signature with gpgv, the GNU public keyring and [GCC signing fingerprints](https://gcc.gnu.org/mirrors.html). Verification failure stops that release before extraction. Cached archives in the private per-user directory under `TMPDIR` (normally /tmp) are checked again. The lock file can remain after exit. Removing it while a build runs defeats the lock.

The default installation goes under `/usr/local/programs/gcc-<release>`. The builder stages system installs without root, then uses sudo to copy the files. It adds versioned links in `/usr/local/bin`, leaving existing links and files alone.

The builder leaves system linker configuration alone. If a program requires a particular runtime, set its runtime search path when linking it. An explicit prefix skips global links. A writable prefix also avoids sudo for the install itself. Add the printed bin directory to PATH. Existing release directories are refused. After a failed install, inspect the destination for partial files before retrying.

## Development

```bash
cargo fmt --check
cargo clippy --locked --all-targets --all-features -- -D warnings
cargo test --locked --bin build-gcc
```

The focused tests use local temporary directories and require make. They do not build GCC or install system packages.

[MIT license](../LICENSE)
