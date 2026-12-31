# CHANGELOG

Log of corpus-wide bug sweeps performed on `Python/` and `Bash/`. Purpose: record every change, its reasoning, and the triage knowledge needed to repeat this task without re-litigating settled decisions.

## 2026-12-31 `deep-codex-review.sh` removed

- `Bash/misc/deep-codex-review.sh` is deleted because nothing uses it any more. `Python/codex-stream.py` stays, because `codexcmd` runs it.

## 2026-12-31 `wtemp` shows the GPU hotspot and memory temperatures

- An NVIDIA card's core reading is followed by its hotspot, its memory junction and every memory chip. They come from `lact cli`, because `nvidia-smi` does not report them for GeForce cards. Without a running LACT service the GPU section shows the core reading alone, as before.
- LACT names the sensors differently between releases (`GPU Hotspot` and `VRAM`, or `junction` and `mem`), so `wtemp` accepts both. Tested on an RTX 3090 Ti and an RTX 4090.
- The changed file is `06-system-admin.sh`, and the copies for both PCs stay identical.

## 2026-12-30 Offline Windows repair script rewritten

- `Batch/dism-fix-windows-errors-using-an-offline-image.bat` is one guided run instead of a four-option menu. DISM reads the WIM file directly, so nothing is mounted. An ESD file is converted to a temporary WIM first.
- It finds `install.wim` or `install.esd` beside the script or on a mounted ISO, asks for administrator rights, checks the index, and warns when the image's edition, build or architecture differs from the installed Windows.
- Fixed: option 2 ran on into the mount step, "Repairs completed!" appeared after a failed repair, the first repair went to Windows Update without asking, a folder at `C:\WinMount` could be deleted without asking, and TiWorker (Windows servicing) was force-killed.
- An image the old version left mounted is not touched. Run `DISM /Get-MountedImageInfo`, and if it lists your install image at `C:\WinMount`, remove it with `DISM /Unmount-Image /MountDir:C:\WinMount /Discard`. That throws away any changes made inside the mounted image.
- `Batch/simple-dism-sfc-repair-windows.bat` no longer force-kills TiWorker, runs the repair and the cleanup as separate commands, checks for administrator rights, and stops without restarting when DISM fails. Choosing "no restart" used to end in a syntax error because `FLAG` was empty.
- Tested under Wine with stand-ins for DISM, SFC and PowerShell, not on a real Windows installation.

## 2026-12-30 Windows line endings in Batch

- All 28 files in `Batch/` now use CRLF. They had Unix line endings, which can make cmd miss a `GOTO` or `CALL` label. Only the line endings changed. Keep CRLF when editing these files on Linux; `git ls-files --eol Batch` shows it.

## 2026-12-30 One Arch installer replaces the two-step install

- `arch-linux-installer.sh` does everything from the USB stick: Arch, the boot loader, GNOME and the graphics driver, so the first restart opens the GNOME login. `INSTALL.md` starts with the keyboard and Wi-Fi steps, because the installer cannot help before it is downloaded.
- `arch-linux-gnome-grub.sh`, `arch-linux-gnome-systemd-boot.sh` and `arch-linux-post-reboot.sh` are deleted, so the short links `arch-grub`, `arch-systemd-boot` and `arch-post` no longer work. The new link is `arch`.
- It asks one question at a time and ends on a review screen where any line can be changed. The disk list shows size, model, serial number and contents, has no default, and says why a disk is left out. Typing the disk's name starts the installation, and the disk is checked again just before it is erased.
- The boot loader is systemd-boot unless GRUB is chosen on the review screen. Both get a recovery entry that skips the graphics driver and GNOME and gives a text login.
- The keyboard layout is set through `localectl`, which also gives GNOME the matching layout. Wi-Fi networks saved by `iwctl` are written as NetworkManager profiles.
- A failed installation unmounts everything, shows the last messages, and keeps the answers except the passwords for the next run.
- pacman runs under `stdbuf -oL`, because it holds back its messages when they go to a pipe and the package counter would stand still.
- The exit trap passes `$?` as an argument. Reading it after a `local` line always gives 0, which had silenced the failure message in the two-step scripts.

## 2026-12-30 Arch install scripts check everything before they erase the disk

- `arch-linux-gnome-grub.sh` and `arch-linux-gnome-systemd-boot.sh` ask for every answer first and check it: sizes, partition count, names, timezone, keyboard layout, and package names against the live repositories. A size such as `2g` used to fail after the partition table was already gone. Both show the new layout and ask before writing; the systemd-boot script never asked.
- They refuse a disk that is in use, a partition given as the disk, and a computer not booted in 64-bit UEFI mode. Old file system signatures are cleared, because `mkfs.ext4` stops to ask when it finds one.
- Extra partitions are now formatted as ext4 or swap, or left alone, as chosen. They used to be created and never formatted.
- Passwords are typed hidden and twice, and reach `chpasswd` on standard input instead of the process list. The first initramfs contains the CPU microcode. The new user has sudo without a password in both.
- systemd-boot: the EFI partition is mounted at `/boot`. The kernel used to be copied to it once, so pacman's kernel updates never reached the copy that boots. `bootctl` runs through `arch-chroot -S`: in plain `arch-chroot` it skips the firmware boot entry, and `--variables=yes` there writes one with an empty partition ID that the firmware cannot load. Systems installed with the old script still have the old layout.
- GRUB: `startup.nsh` is gone, because it added another boot entry each time it ran, and `os-prober` is switched on.
- `arch-linux-post-reboot.sh` installs the NVIDIA driver only for a Turing or newer GPU, and uses the DKMS package when another kernel is installed. The modesetting option and pacman hook it wrote are already the defaults. It removes `nomodeset` for both boot loaders and offers only a reboot, because GNOME cannot start reliably before one.
- The functions outside `install_boot_loader` are identical in both installers and must stay so. They are not in a shared file because each script is downloaded alone.

## 2026-12-29 `source-website-cookies.sh` works on ordinary login pages and protects the cookies file

- It filled in only fields named `username` and `pass`. It now finds the password field and the username field beside it, waits for forms that appear late, and handles sites that ask for the username first. It fills in the form only on the host in `--url`.
- Any address change counted as a login, so a redirect to `?error=1` did too, and a login that kept its address never finished. The form must now be gone and the address or cookies changed. If only the query changed, it waits longer, because a failed login can reload a page that draws its form late.
- A failed login overwrote the cookies file and exited 0. The file is now left alone and the exit status is 3. A successful login replaces only that site's own cookies and any the site sends again; every other line stays, including cookies on a parent domain that other subdomains share. A file that is not in cookies.txt format is refused.
- `--pass` is optional: without it the script asks, or reads standard input. The browser no longer inherits the password.
- It sends `$USER_AGENT`, else the looked-up one, so the site sees the same browser as aria2 later. Installed Google Chrome is used, and Chromium is downloaded only without it.
- Curl's `#HttpOnly_` prefix is left out on purpose: aria2 skips every line that starts with `#`.
- The private Python environment is rebuilt when a Python upgrade breaks it. `--timeout` is new, and `--option=value` is accepted.

## 2026-12-29 `add-colors-to-nano.sh` follows the latest syntax release

- It reads the newest `galenguyer/nano-syntax-highlighting` tag from GitHub's `releases/latest` redirect and updates the installed files when they are older, instead of pinning a tag and checksum by hand. The project publishes no checksums, so the download is no longer verified against one; `VERSION` records the checksum of what was installed.
- When only the release lookup fails, an installed set is kept with a warning, unless `--reinstall` was given.
- The User-Agent comes from one `curl ... | bash` line at the top instead of `chrome_user_agent()`. If that line fails, the script stops there.

## 2026-12-29 `install_llama_cpp.py` builds with link-time optimization

- GCC builds pass `CMAKE_INTERPROCEDURAL_OPTIMIZATION=ON`, which covers all 320 C and C++ files. `GGML_LTO` was rejected: it covers only 28 of them and links the binaries without `-flto`, which fails with clang 21 and GNU ld. Clang builds leave it off because clang 23 on JSERVERPC cannot link with it. GPU kernels are unaffected, and the speed gain has not been measured.
- The "already up to date" check requires the setting, so an existing installation is rebuilt once. `--cmake-arg CMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF` turns it off.

## 2026-12-28 Codex text streams

- `Python/codex-stream.py` 1.0.0 asks Codex through `codex app-server`, which sends text while the model writes it. `codex exec` prints only finished blocks. `--isolated` hides `config.toml` and the saved command rules, because either can grant full access.
- `codexcmd` (`13-ai-tools.sh`, both copies) and `Bash/misc/deep-codex-review.sh` 1.2.0 use it. Install it as `~/.local/bin/codex-stream.py`. It works with Codex 0.179 and 0.180.

## 2026-12-20 `build-python3.sh` 3.18 leaves conda alone

- With `-i`, 3.17 set `auto_activate: false` in `~/.condarc` whenever conda's base environment started automatically. After the 2026-12-13 runs, new terminals on JSERVERPC and JDESKTOP stopped activating base, and commands installed there (such as `hf`) fell through to stale `~/.local/bin` launchers run by the system Python. The script no longer touches conda: an active environment already comes ahead of `/usr/local/bin` on `PATH`, as the help says. Both PCs' `~/.condarc` are back to `auto_activate: true`.

## 2026-12-14 Batch file moves

- `Bash/misc/file-editing/batch-rename-files.sh LIST DIRECTORY` reads an existing text list instead of replacing it with example paths. It moves files and directories as the current user, preserves existing destinations, and reports how many moves succeeded or failed. Any failed move sets exit status 1. It requires GNU mv with `--update=none-fail`.

## 2026-12-14 Bash functions wrapped at 80 columns, newest DeepSeek Flash, `CLEANUP.md` untracked, `fs_info` indentation

- Both copies of every `.bash_functions.d` script wrap at 80 columns, the Google Shell Style Guide limit. Only parse-neutral breaks were used, and `declare -f` output from the old and new files matched on both PCs' code paths. Help text, prompts, heredocs, awk programs and other literal strings that cannot be split stay long. `deep()` now declares its variables in one `local` statement.
- `deep` and `deepseek` (`13-ai-tools.sh`) pick the newest DeepSeek Flash model from OpenRouter's free model list through `_deepseek_flash_model`: higher version first, then the later release time, because the MMDD suffix has no year (a January release must beat `-1214`). They never go below `deepseek/deepseek-v4.1-flash-1214`, which is also the fallback when the list cannot be read; `-m` skips the lookup.
- Both `.bash_functions.d/CLEANUP.md` files are untracked and ignored: they record one local cleanup session rather than any part of the scripts. The two READMEs, `Bash/arch-linux/README.md` and the download list in `arch-scripts.sh` no longer reference them. This reverses the earlier "kept after review" decision below.
- `fs_info` (`02-filesystem.sh`) uses 4-space indentation throughout instead of 5, 9 and 14, and drops two comments that only named the colors. `start_service`'s help (`06-system-admin.sh`) calls `systemctl enable --now` the same thing instead of "the powerful" one.

## 2026-12-14 Take-ownership registry files and noble's `adt`

- `take-ownership-add.reg` and `take-ownership-add-hidden.reg`: removed a stray `Maximized` from the "Change to SYSTEM" command (`2>NUL Maximized& PAUSE`) and a stray `Maximized` line between two registry keys, which regedit would reject.
- Noble's `adt()` downloaded `add-video-to-json.py` and `batch-downloader.py`, which do not exist (HTTP 404); it now downloads `add_video_to_json.py` and `batch_downloader.py`. That file's `local` declarations now declare and assign on separate lines.

## 2026-12-14 Browser User-Agent for the public entry points

- The seven scripts that short links serve and that downloaded with no User-Agent now send `$USER_AGENT`, else the current Chrome one from `user-agent-lookup.sh`: `arch-scripts.sh`, `bookworm-scripts.sh`, `raspi-scripts.sh`, `build-all-git.sh`, `download-ffmpeg-scripts.sh`, `install-gentoo.sh` and `download_master.py`. Their servers (GitHub, the short links, Gentoo's mirrors) also accept wget's and requests' own, so a failed lookup is reported and the downloads continue; an invalid `USER_AGENT` stops them with an explanation.
- Chosen by measurement: none of the 28 hosts the remaining no-User-Agent scripts name rejected curl's or wget's default User-Agent. The one difference ran the other way: `gitlab.gnome.org` answers a browser User-Agent with HTTP 406, so `build-libxml2.sh` now carries a comment to keep curl's own.
- `install-gentoo.sh`: `prompt_password` and the stage-2 `PS1` export declare and assign on separate lines.

## 2026-12-14 Synced the JSERVERPC `.bashrc` backup and removed em and en dashes

- `Bash/ubuntu-scripts/resolute-raccoon/user-scripts/.bashrc` now matches JSERVERPC's live `~/.bashrc` except for its API key lines, which never go in the repo: it gains the User-Agent lookup block and the ffmpeg PATH block's closing marker, and its ShellCheck `source=` paths match the live file.
- Every em and en dash in the repository was reworded (colons after labels, commas or semicolons mid-sentence, parentheses for asides, "to" in number ranges): the CHANGELOG, `helper_llms.py` (two review prompts and one error message), both copies of `13-ai-tools.sh`, `.bash_profile`, `trim_video.py`, `find_large_files_and_folders.py` (2.0.1), `arch-linux-gnome-grub.sh` and `llama-cpp-arch-installer.sh`. The same edits went to the live `13_ai_tools.sh` and `.bash_profile` on JSERVERPC and to `13_ai_tools.sh` and `~/tmp/docs/python/helper_llms.py` on JDESKTOP.

## 2026-12-14 Review of the README, User-Agent and menu work

- `build-clang.sh` 2.9 and `build-tools.sh` 5.2, the remaining README installers, send a browser User-Agent with every download: `$USER_AGENT`, else `user-agent-lookup.sh`, with the same validation and messages as `build-openssl.sh`.
- `debian-package-downloader.sh` 2.1: `--list` formats its table with `printf`, because minimal Debian 13 and Ubuntu 24.04 installs have no `column`. `user-scripts-menu.sh` 2.1 is the version bump its dependency and User-Agent changes needed.
- README: the ImageMagick entry no longer promises JPG optimization scripts, which that repository does not have.
- The `script_repo` menu (Arch) now uses the README's short links (`gcc` and `ossl` instead of their aliases `build-gcc` and `openssl`) and builds the WSL2 kernel from a clone of its repository through `_run_media_builder`, since the single script that `wsl-kernel` serves lacks its config fragment. `_run_media_builder` now runs `.sh` launchers and sends the User-Agent to git. (An earlier draft of this entry called the aliases nonexistent; they resolve, and this PC had a stale DNS answer.) Clang, OpenSSL, aria2 and Python run as the user, since they refuse root. `_review_download` reads `USER_AGENT` from a new shell between markers, so `~/.bashrc` output never becomes the header, and says what to do when none is available. Applied to both PCs' live function files as well.
- `Bash/arch-linux/user-scripts/.bashrc`: when both lookups fail, `USER_AGENT` is left unset with a one-line explanation instead of exporting a fixed Chrome 160 string. JDESKTOP's live `~/.bashrc` got the same change.
- The bookworm and Raspberry Pi `.bash_functions` defined `gzip()` as `gzip -d "$@"`, which called itself until the shell crashed; it now calls `command gzip -d`, as noble's does.

## 2026-12-14 `build-gcc.sh` 2.2

- The RAM check read `free -m` in the user's language, so under a German locale (`Speicher:` instead of `Mem:`) it stopped with "Is the procps package installed?". `free` and `df` are now read in the C locale.
- The rpath check piped `readelf` into `grep -q` under `pipefail`, so an early `grep` exit could fail the check and delete a working specs file. `grep` now reads from process substitution.
- `-v` with `-l FILE` showed the commands nowhere. They now go to the console and the log.
- `--prefix=DIR` and `--log-file=FILE` are accepted alongside the space-separated forms, including `--remove --prefix=DIR`. `-i, --install` is no longer listed in `--help`, since it only repeats the default; it is still accepted.
- Rejected from an outside review, after checking: GCC installs `gcc-N` and `<triplet>-gcc-N` as hard links, so trimming cannot remove the real driver; `gcc -dumpspecs` prints the built-in specs and ignores an installed specs file, so the rpath step does not stack entries; `--https-only` affects only recursive wget downloads; with `--disable-bootstrap` the compiler's own programs do not load the prefix's `libstdc++`, so dropping the old `/etc/ld.so.conf.d` entry cannot break them.

## 2026-12-14 Scripts that needed a User-Agent now use `user-agent-lookup.sh`

- `build-openssl.sh` 2.0 and `build-python3.sh` 3.17 stopped with "Set USER_AGENT in ~/.bashrc" for anyone without it. They now use `$USER_AGENT`, else a value exported by `~/.bashrc` (read between markers, so text `.bashrc` prints is never taken for it), else the lookup. An invalid `USER_AGENT` stops them with an explanation, and a lookup that prints nothing has its own message. This commit also publishes both rewrites.
- `image_downloader.py`, `networking/web_scraper.py` and `update_yay_packages.py` sent stale hardcoded browser strings; with `install_llama_cpp.py` they share one `browser_user_agent()` that uses `$USER_AGENT` or the lookup and raises an error saying what went wrong and what to do. `web_scraper.py --user-agent` is validated.
- `image_downloader.py` reported "No images found" when the page could not be fetched; it now says so and exits 1. Image downloads go to a `.part` file renamed when complete, connection drops and disk errors are reported instead of crashing, and a partial result exits 1.
- `build-menu.sh` checks for curl first, sends the User-Agent to curl and git, and downloads each script to a file so a failed download is reported instead of running an empty script. `user-scripts-menu.sh` validates the User-Agent. Both say so and continue with curl's own when the lookup fails, since GitHub does not require one.
- `user-scripts-menu.sh` follows the dependencies of the merged function library (archives need files; system, packages and development need processes; networking needs packages; utilities need networking and media) through every chain, and warns when a needed category is not offered on the system.
- Not changed: `build-curl.sh` and `conda_env_updater.py` already follow `$USER_AGENT` and work without it; `domain_lookup.py` and `install_clang.py` identify themselves to APIs on purpose. 67 scripts still send no User-Agent at all.

## 2026-12-14 `user-agent-lookup.sh` no longer passes off an old answer as current

- When neither Google release service answered, it printed the last cached Chrome version, however old, and exited 0, with only a warning on stderr that most callers discard; `--force` did the same. It now prints nothing and exits 1 unless it confirmed the version within the last 6 hours.
- Each failure says what went wrong (no connection, an HTTP status, a reply in an unexpected form, an unsafe or unwritable cache folder, curl missing), lists each service's own error, mentions any cached version it refused to use, and tells the user what to do. Usage errors exit 2. A failed cache write after a successful lookup is a warning, not a lost answer. `--help` documents the cache and exit statuses.
- `build-adobe-fonts.sh` shows that message and says it continues with curl's own User-Agent, instead of hiding it.

## 2026-12-14 Made every README install command work as written

Each README command was run or traced as a new user would, on Debian 13 and Ubuntu 24.04 and 26.04 (containers) and Arch Linux where it applies.

- Commands that failed as written: Clang ran under `sudo` but refuses root; build-tools needs root but ran without it; the WSL2 script was downloaded without the `wsl-can.config` it requires, so it failed after downloading the kernel source, and it ran under `sudo` although it is meant to run as a normal user. The README now runs each correctly, and the WSL2 entry clones its repository.
- `build-clang.sh` 2.8: it skips build packages the release does not offer. Before, `nvidia-cuda-toolkit` (Debian 13) and `librocm-smi64-1` (Ubuntu 26.04) made the whole package step fail.
- `build-gparted.sh` 2.0: installs GParted with every file system tool GParted's README lists, skipping any the release lacks (Debian 13 has no `reiser4progs` or `hfsutils`), and adds `--list` and `--yes`. The old list named tools GParted does not use and missed `btrfs-progs`.
- `debian-package-downloader.sh` 2.0: downloads a package and everything an offline machine is missing, using that machine's `/var/lib/dpkg/status`, and writes the install command to `INSTALL.txt`. The old version downloaded nothing whenever a package had dependencies, yet reported success. A dependency list without the offline machine's status failed in testing (an upgraded `libmount1` or `gcc-16-base` conflicted with packages already installed there), so `--status` is required. It refuses a status file from another release and explains Ubuntu Pro's root-only archive login.
- `build-adobe-fonts.sh` 2.0: installs only the OpenType fonts (it installed OTF, TTF and WOFF copies, so each font appeared twice), for the current user by default, with `--system` and `--remove`. The pinned releases are the current ones.
- `user-scripts-menu.sh` 2.0 is now a Bash function picker: the user chooses categories from `.bash_functions.d`, dependent categories come along, files and `~/.bashrc` are backed up, and `--remove` undoes it. The old menu overwrote `.bashrc`, `.bash_aliases` and `.bash_functions` without a backup, opened each in `nano`, offered no Ubuntu choice, and its Arch choice refused to run on Arch. The AI-tools category is not offered.
- `build-menu.sh`: removed the video player option, aligned FFmpeg with the README's GPL and non-free build, and runs build-tools and the mirror scripts with `sudo`, which they require.
- Removed `build-rust.sh` (rustup is the supported way to install Rust; the script also rebuilt the compiler from source), `build-players.sh` (a snap, a PPA for a package Ubuntu already ships, and Bomi, which no longer exists) and `build-tilix.sh` (Debian and Ubuntu package Tilix; the script also killed Nautilus, purged a GNOME package and changed the default terminal). The menus in the bookworm, Raspberry Pi, noble and Arch dotfiles now install Rust with rustup and Tilix from the distribution, and those files declare and assign variables on separate lines.

## 2026-12-14 Retired Ubuntu Jammy and three more low-value files

- `Bash/ubuntu-scripts/jammy/` is removed: Ubuntu 22.04 is no longer a target. Both of its installers were broken: `jammy-scripts.sh` looked in the old `Bash/Ubuntu-Scripts/` path, and `user-scripts/jammy-scripts.sh` sourced `common-utils.sh` from `/dev/` when run through `bash <(curl ...)`. The short links `jammy.optimizethis.net` and `jammy-scripts.optimizethis.net` now point at deleted files.
- `build-menu.sh`: "Custom User Scripts" now opens the user-scripts menu (`user-scripts.optimizethis.net`) instead of a Jammy-only submenu, and the mirrors menu no longer offers Jammy. Its `local` declarations now declare and assign on separate lines.
- `user-scripts-menu.sh`: the Ubuntu choice ran the Jammy installer, so it is removed; Debian, Arch Linux and Raspberry Pi remain.
- Removed `Python/rsync_two_way_sync.py` (`rsync_two_way_sync_with_exclusions.py` remains; set its `delete_extraneous` to `True` for the old default), `Bash/misc/git-repo-test.sh` and `VBScript/clear-icon-cache-one-liner.vbs` (`clear-icon-cache.vbs` remains).

## 2026-12-14 Removed low-value files

Each file below was checked for references inside the repository and against every `optimizethis.net` short link the repository mentions; nothing uses them.

- Exact duplicates: `Bash/misc/add-colors-to-nano.sh` (kept `Bash/misc/system/`), `Bash/installer-scripts/ffmpeg/batch-downloader.py` (kept `Python/aria2/batch_downloader.py`), and `take-ownership-powershell-add.reg`, `-add-hidden.reg` and `-remove.reg` (identical to the `take-ownership-*` files).
- Unused data: `languages.yml` (a copy of GitHub Linguist's list), `pytest.ini` (its `tests/` folder never existed), `Bash/arch-linux/mirror_generator_output_example.txt` and `download-tools/build-dl-tools.txt` (never read by `build-dl-tools.sh`).
- Unsafe: `optimize_jpg_tuned_for_fast_drives.py` and `optimize_jpg_tuned_for_slow_drives.py` deleted each original even when `convert` failed; `optimize_jpg.py` replaces them. `Bash/misc/file-editing/add-brackets-to-variables.sh` only worked on `a.txt` and turned `$(cmd)` into `${}(cmd)`.
- Orphaned: `imagemagick/multi-pc/` (its driver `run.sh` was deleted on 2026-11-14) and `Bash/misc/conda/client.py`, `token_manager.py` and `redis_memory.py` (parts of an LLM project whose `server.py` was never committed).
- Superseded: the five AutoHotkey v1 scripts in `AHK/` (each has an `AHK-v2/` replacement; `pass-clipboard-to-google-v4.1.ahk` is replaced by `OpenChromeHere.ahk`), `Python/have_chatgpt_api_work_on_your_script.py` (`helper_llms.py` and `kimi_cli.py`), and `Bash/misc/file-editing/find-blank-lines.sh` (`Perl/find-blank-lines.pl` has long options, treats whitespace-only lines as blank and writes no color codes to `-o` files).
- One-offs: `Bash/ubuntu-scripts/noble/postinstall.sh`, `Batch/test-cmd-terminal-colors.bat`, `Python/browsers/online_chrome_cookie_extractor.py` (hardcoded to one site), `Python/search_prices_on_google.py` (stale Google markup), `Python/drug_elimination_timeline.py`, `Python/word_counter.py`, `Python/cvs_to_json_converter.py` and `Bash/misc/file-editing/variables-that-need-double-quotes.sh` (ShellCheck SC2086 does this).
- Kept after review: both `.bash_functions.d/CLEANUP.md` files (linked and installed), `Python/system/find_files.py` (a different fuzzy-match tool), `Perl/file_renamer.pl`, and the jammy and noble folders (live short links point into them).

## 2026-12-14 Moved the Python installers

- `install_clang.py`, `install_cuda.py`, `install_gcc.py` and `install_llama_cpp.py` moved from `Python/` to `Python/installer-scripts/`. `gcc.optimizethis.net` redirects to the new `install_gcc.py` path.

## 2026-12-14 Merged `update_cuda.py` into `install_cuda.py`

- `Python/cuda/install_cuda.py` now supports Debian as well as Ubuntu, adds `--full` to install NVIDIA's complete `cuda` package, and accepts `-f` for `--force`. `Python/cuda/update_cuda.py` is deleted.
- `Python/cuda/ubuntu_2204_cuda_installer.py` is deleted. It was a copy of `install_cuda.py` that differed only in its description, and `install_cuda.py` covers Ubuntu 22.04.
- `install_cuda.py` was then the only script in `Python/cuda/`, so it moved to `Python/install_cuda.py`.
- `cuda-keyring` is reinstalled when the installed copy points at a different NVIDIA repository, such as after a distribution upgrade or a move off `wsl-ubuntu`.
- WSL uses the regular Ubuntu or Debian repository. NVIDIA's `wsl-ubuntu` repository is deprecated and stops at CUDA 13.3, so the WSL option in `update_cuda.py` requested a file that does not exist.

## 2026-12-13 `build-curl.sh` 2.0

- Rewrote `Bash/installer-scripts/github-projects/build-curl.sh` (1.5 to 2.0). It now runs on the
  Debian, Arch, Red Hat and SUSE families instead of apt systems only. One table maps each build
  dependency to its package on `apt`, `dnf`/`yum`, `pacman` and `zypper` and to the cURL configure
  flags for the feature it provides.
- Defects in 1.5 that are fixed: `--help` and `--list` needed apt and sudo; nghttp3 was built but
  never passed to cURL, so there was no HTTP/3; libssh2 lived in the `/tmp` build directory that
  the script deleted; `--with-ca-bundle` named `/etc/ssl/certs/cacert.pem`, which the script never
  created; removed configure options were still passed (NTLM, SMB, TLS-SRP, Secure Transport,
  libssh2's `--with-openssl`); GitHub source archives were used, and nghttp3's lacks its
  submodules; `--uninstall` ran `sudo rm -rf` on any `--preset` path unchecked.
- HTTP/3 now uses ngtcp2 with nghttp3 and needs OpenSSL 3.5 or newer and cURL 8.14 or newer.
  cURL 8.19 removed the OpenSSL-QUIC backend, so nghttp3 alone is no longer enough.
- Compiler and linker flags are probed with `-Werror` (and `-Wl,--fatal-warnings` for the linker)
  and the test program is run. AlmaLinux 9's linker accepts `-z pack-relative-relocs` with only a
  warning and then ignores it, which is why warnings count as refusal.
- Triage knowledge: linking `libcurl.pc` into `/usr/local/lib/pkgconfig` breaks pkg-config on
  Debian and Ubuntu because `Requires.private` names libssh2, ngtcp2 and nghttp3, whose `.pc`
  files are not on the search path. Linking those too would put static-only copies ahead of the
  distro packages for every other build, so nothing is linked and the install prints the
  `PKG_CONFIG_PATH` to use.
- Triage knowledge: ShellCheck 0.12 reports SC2329 for a function used only as a trap handler
  when the script ends with an explicit `exit`, so the EXIT trap is written inline.
- `-c`/`--cleanup` removes every install the script made, its command link, pkg-config links left
  by 1.5 and leftover `/tmp` build directories, after listing them and getting `yes`. With
  `-v X.Y.Z` or `--prefix=DIR` it removes one install. Clang moved to `-C`/`--clang`, the same
  letters `build-python3.sh` uses; `--compiler` is gone.
- Verified by real builds in Docker containers as a regular user with sudo: Debian 13, Ubuntu
  26.04 and 24.04, Linux Mint 22.2, Arch, CachyOS, Fedora 45 (GCC and Clang), RHEL 10.3 and 9.9
  (UBI images), AlmaLinux 9.9 and openSUSE Tumbleweed, and by one run on an Arch desktop. Not
  tested: ARM64, a subscribed RHEL system, a yum-only system, ccache.

## 2026-12-07 Removed the GitHub Actions workflow

- Deleted `.github/workflows/python-package.yml` at Jeff's request. It was already disabled on
  GitHub; the baseline it described (Ruff, `py_compile`, `bash -n`, `shellcheck -S error`,
  pytest) now runs only locally.

## 2026-11-08 Ubuntu 26.04 (Resolute Raccoon) dotfile set

- New `Bash/ubuntu-scripts/resolute-raccoon/` holds the Bash configuration from an Ubuntu workstation
  (Ubuntu 26.04 LTS): `.bashrc`, `.bash_aliases`, `.bash_functions`, the 14 topic files plus
  `startup/` in `.bash_functions.d/`, `.bash_profile`, `.profile`, `.bash_logout`, `.inputrc` and
  `.nanorc`, copied byte for byte. Ruff and Python caches were left out.
- `.bash_functions.d/13_ai_tools.sh` includes `codexcmd` (read-only Codex with live web search)
  and `claudecmd` (Claude Code with live progress from `claudecmd_progress.py`, latest Opus by
  default, `--sonnet`, `--haiku`, `--effort`, `--continue`, `--quiet`).
- `~/.claude/secrets.env`, which `.bashrc` sources when present, is not included; a scan found no
  keys, tokens or private addresses in the copied files.
- The jammy-style setup, package and mirror scripts were not ported; this set is dotfiles only,
  like `noble/user-scripts`.

## 2026-11-07 Shared prompt for every dotfile set

- The `.bashrc` files in `Bash/arch-linux/user-scripts/`, `Bash/debian-scripts/bookworm/user-scripts/`,
  `Bash/raspbian-os/user-scripts/` and `Bash/ubuntu-scripts/noble/user-scripts/`, and
  `Bash/ubuntu-scripts/jammy/user-scripts/.bashrc.d/03_prompt.sh`, now set one shared prompt from
  `__prompt_command` in `PROMPT_COMMAND`. Line 1 shows the conda or virtualenv name, the working
  directory, and the exit code in red after a failed command. Line 2 shows `user@host $ `.
- The prompt colors match the Ubuntu Bash snapshot: a gray env name, a yellow path, an orange user,
  a lilac `@`, a blue host and a white `$`. They are 24-bit RGB codes, so the terminal theme's
  palette cannot change them. The old 16-color green, yellow, blue and cyan set is gone.
- Conda's own `(env)` prefix is off (`CONDA_CHANGEPS1=false`). Conda prepended it ahead of the old
  prompt's leading newline, which left `(base)` alone on the line above the path.
- The env name reaches `PS1` through a variable reference instead of being pasted in, so a name
  containing `$(...)` is printed and never run.
- `bookworm` and `raspbian-os` no longer export `PS1`. It is rebuilt before every prompt, and the
  exported copy leaked the old prompt into child shells.
- The `jammy` module dropped its stub `__git_ps1`, its window-title code and its color detection,
  which only served the old prompt. The prompt does not show a git branch.
- `Bash/raspbian-os/user-scripts/.bashrc` tested `"$debian_chroot:-"`, which is never empty, so
  `/etc/debian_chroot` was never read. It now tests `"${debian_chroot:-}"`.
- The four distro `.bashrc` files carry `# shellcheck shell=bash`, clearing SC2148 at error level.
- `CLAUDE.md` and `Bash/networking/README.md` no longer point at tests deleted in `fca41cab`
  (`test_bash_dotfile_snapshot.py`, `test_networking_scripts.py`, `update_mirrorlist_test.sh`), at the
  removed `agent-duet` environment, or at the old `Bash/Arch-Linux-Scripts/` path. The networking
  scripts' `shellcheck source=` lines use `SCRIPTDIR`, so `shellcheck -x` resolves them from any folder.

## 2026-11-06 optimizethis.net shortlinks restored; links repointed after the folder renames

### Shortlinks (`*.optimizethis.net`)
- **Cause of the outage:** the domain moved to Namecheap on 2026-07-10 but stayed delegated to Squarespace's
  nameservers, which serve an empty parked zone. Every host has been NXDOMAIN since then.
- **Restored on Cloudflare,** with a Bulk Redirect list and one 302 per host. Namecheap URL Redirect records
  were rejected because Namecheap's redirect servers don't answer HTTPS, and every one-liner here uses
  `https://`.
- **The mapping was recovered** from a 2026-07-04 harvest of the live Squarespace redirects, then rebased
  onto the current paths through git rename history. All 83 targets return 200. This supersedes the
  2026-09-26 note that the mapping was unrecoverable.
- **Wrong Squarespace rules corrected:**
  - `arch-grub` served `cuda-ffpb-loop-x265.sh`; it now serves `arch-linux-gnome-grub.sh`, which takes the
    `-u -p -r -c -t -d` options in `INSTALL.md`.
  - `ffdl-wmv` served the x265 loop; it now serves `wmv-to-mp4.sh`.
  - `arch-post`, used by `INSTALL.md`, had no rule; it now serves `arch-linux-post-reboot.sh`.
- **Left unmapped,** because their targets were deleted or replaced by the Python build projects:
  `ffmpeg`, `build-ffmpeg`, `imagick`, `magick`, `focal-mirrors`, `bionic-mirrors`, `bullseye-mirrors`,
  `dl-tools`, `ld` and `ffpb`. Every reference to them was replaced or removed:
  - The README ImageMagick one-liner, the `build-menu.sh` ImageMagick/FFmpeg entries, and the dotfile
    menus and `ffs`/`ffm` now clone the Python projects and run `build-magick.py` / `build-ffmpeg.py`.
    sudo is not needed because the launchers call `sudo -n` themselves.
  - The `dl-tools` entry and the focal/bionic/bullseye mirror entries were removed (those trees were deleted
    on 2026-07-05), and `noble-mirrors` was added to the `build-menu.sh` mirror list.
  - The `ld.optimizethis.net` step in `build-all-git-safer.sh` was removed; its script was deleted in
    `fca41cab`, and Debian/Ubuntu's `libc.conf` already lists `/usr/local/lib`.
  - `ffp` was removed; `ffpb` never had a recoverable target.
- **"Install Clang"** in the bookworm and raspbian dotfiles ran `build-ffmpeg.sh` with the Clang arguments;
  it now runs `build-clang.sh`.

### Raw GitHub links
- 69 of the 72 `raw.githubusercontent.com/.../script-repo/...` URLs returned 404 after the `fca41cab` casing
  normalization and earlier moves:
  - 55 occurrences of 46 URLs now point at their renamed paths (each verified 200).
  - The folder bases in `arch-scripts.sh`, `build-all-git.sh`, `build-all-git-safer.sh` and
    `download_master.py` were updated, and every file those scripts fetch returns 200.
  - `build-all-git.sh` now builds `clang`, because `build-clang-16.sh` no longer exists.

- 47 `github.com/.../blob/main/...` header links now name each script's current path.

### Dead links removed
Every concrete `optimizethis.net`, `github.com/slyfox1186` and `raw.githubusercontent.com/slyfox1186` URL in
the repo now resolves. Base URLs that scripts append filenames to were checked per file. Links with no
successor were removed:
- **`dl_clang`, `gitdl` and `dlfs`** were deleted from the noble, jammy, raspbian and bookworm dotfiles, as
  the Arch dotfiles did on 2026-10-13. They only downloaded files deleted long ago: `build-clang-16`/`-17`,
  the extensionless `build-ffmpeg`/`build-magick`/`build-gcc`, `repo.sh` and
  `favorite-installer-scripts.txt`.
- **`download_master.py`:**
  - The FFmpeg and ImageMagick categories were removed; both projects are Python now.
  - The deleted `build-aria2-git.sh`, `build-terminator-terminal.sh` and `build-all-gnu-safer*.sh` were
    dropped.
  - `build-gettext-libiconv.sh` → `build-libiconv-gettext.sh`, and `squid-proxy.sh` →
    `personal-installer-scripts/squid-proxy.sh`.
- **`imagick-run-script.sh` and `imdl`** now fetch `optimize-jpg.sh`, which `optimize-and-overwrite.sh` was
  renamed to in 2024. The plain-scripts `ffs` uses the FFmpeg launcher.
- **`Rust/README.md`:** dropped the pre-built-binary option (the repo publishes no releases), and the build
  steps now `cd script-repo/Rust`, where the crate actually lives.

## 2026-09-26 Review of the files changed since the July sweeps

**Method:** Claude investigated the 11 files changed since `50791ff4`; GPT Codex reviewed them independently; every finding was re-verified against the code before fixing. Each fix has regression tests under `tests/` (new; run with `python -m pytest`), which pass on Python 3.13 and on the 3.9 floor (3 end-to-end pip tests skip on 3.9 because the pip a 3.9 venv bundles omits local-wheel hashes from `--report`).

### Data loss
- **Compress-then-delete helpers (18 functions in 7 files):** `7z_1/5/9`, `7z_compress`, `zip_compress` offered to delete the source even when 7z failed. The Arch, Debian bookworm, Raspbian and jammy-bak `7z_1/5/9` also dropped dotfiles (`"$src"/*` glob). An absolute source compressed from inside itself was deleted together with the new archive. Each file now has one helper that deletes only when 7z exits 0, `7z t` passes, the archive is outside the source, no archive existed beforehand (7z would merge into it), and a before/after listing of the source is unchanged. The input is `"$dir/."`, which includes dotfiles without touching shell options.
- **`llama_cpp_installer.py`** deleted any existing `./llama.cpp` (including a user's own clone) before even checking the network. It now deletes only a checkout carrying its marker in `.git`, with nothing outside `build/` in `git status --ignored`, and no commits or stashes beyond upstream and the ones it fetched. The remote is resolved first, the tree is checked at preflight, runs are serialized by a directory lock, and end-of-run cleanup follows the same rule. Trees made by earlier versions have no marker and are refused once; move or delete them manually.
- **`7zip_installer.sh`** ran `sudo rm -fr "$PWD/7zip-install-script"` on whatever was there. It now works in a private `mktemp -d` directory and removes only that (kept and printed with `--no-cleanup`).
- **`install_conda.sh`** `rm -fr`'d any existing directory typed at the prompt (`~` resolved to `$HOME`). Paths are canonicalized; `/`, the home directory and its parents, symlinks and non-empty non-conda directories are refused; a conda install (`conda-meta/` + `bin/conda`) is removed only after confirmation that names the loss of its environments, and only after the installer downloaded.

### Broken primary paths
- **`docker_compose_multi_arch_installer.sh`:** with curl missing it ran `apt full-upgrade`, installed curl and exited 0 without installing Compose. It now installs only curl (`apt-get`), fails clearly without apt-get, and continues to the install.
- **`llama_cpp_installer.py`:** with `/usr/lib/ccache` ahead of `/usr/bin` on PATH (Ubuntu's ccache setup, and this host's), GCC discovery found nothing; `_which_non_shim` now walks all PATH entries. `zip(..., strict=False)` raised `TypeError` on Python 3.9 (executed). Built binaries must run (`--version`, `--list-devices`) before they replace the installed ones, and a failing smoke test is an error instead of "BUILD SUCCEEDED". Child PATH/LD_LIBRARY_PATH no longer contain empty (current-directory) entries. A signal-killed child exits 128+N.
- **`install_conda.sh`:** checked for tools before installing them, rejected every distro not listed by `ID` (Mint, Pop!_OS), ran `pacman -Syu`, and used GNU-only `df --output` (fails on macOS). Dependencies are now installed only when missing, matched by `ID` then `ID_LIKE`, without whole-system upgrades; disk space uses `df -Pk` on the chosen install location. The predictable `/tmp` workspace is now `mktemp -d` with a cleanup trap; the file can be sourced without side effects. `7zip_installer.sh` got the same `ID_LIKE`/no-`-Syu`/failure propagation.
- **Bookworm `plain-scripts/.bash_functions`:** `fix_key` and `listppas` had each lost a line since the initial commit, so sourcing stopped at the syntax error and every later function (`toa`, `7z_*`, ...) was never defined. Restored from the sibling copy; `fix_key` uses pipefail; `listppas` printed `$USER` for `$user`. CI now runs `bash -n` on the sourced dotfiles too.

### `pip_updater.py` transaction safety
- `--dry-run` could roll back an interrupted transaction; it now stops with "run without --dry-run". Unknown journal states are refused.
- Existing `pip check` conflicts made every update unsolvable (every retained package was a `==` root). Broken holders are now `-c` constraints with their still-satisfied requirements; a target-interpreter check refuses plans that change unselected packages, newly break a satisfied requirement, or downgrade (unless `--allow-downgrade`, which `--yes` does not imply). Non-PEP 440 installed versions are not emitted as invalid pins. Postflight compares broken dependency edges, not raw text.
- A `%0A`-encoded wheel URL injected aria2 options (`dir=..` escaped the download directory); filenames are checked against the wheel grammar after decoding and again at the aria2 input.
- Wheel RECORD rows must match archive members (a row could point uninstall at `bin/python`); shared files that pip's one-package-at-a-time order could delete are refused, shared bytes are backed up and restored on rollback, and installed files are verified.
- Rollback wheels must match the resolver's SHA-256 (the pip-download fallback included), may only write what the installed copy owns, are recorded in the journal (v2) and re-verified before recovery. A yanked exact installed version is allowed only as a rollback copy.
- `PIP_PREFIX/TARGET/ROOT/USER` and matching config keys are refused before any mutation.
- Header destinations and generated `.pyc` files follow the target pip's scheme.
- Cached holds no longer block a joint update with their capper.
- `stream_command` no longer kills a child at output EOF, and a child that does not read stdin cannot stall past the timeout.
- SIGHUP exits 129 (was 143).

### Repository
- CI (`.github/workflows/python-package.yml`) now runs the documented baseline (Ruff select, `py_compile`, `bash -n`, `shellcheck -S error`) and pytest on Python 3.9 and 3.13. The workflow is still disabled on GitHub (`disabled_manually`); re-enabling it is the owner's call.
- README: removed Debian 11 and Ubuntu 18.04/20.04 from the tested list (trees deleted 2026-07-05). `SECURITY.md` replaced the GitHub template with the enabled private vulnerability reporting route.

### Not changed (owner decision)
- Every `*.optimizethis.net` install hostname is NXDOMAIN at the authoritative nameservers (`dns1.p09.nsone.net`, checked 2026-09-26), so the README one-liners and menu downloads fail. Restoring the DNS records or rewriting ~190 references to `raw.githubusercontent.com` is an owner decision; the hostname-to-script mapping lived in DNS and is not recoverable from the repo.

## 2026-07-05 Second corpus-wide sweep (deep semantic pass)

**Method:** baseline (`ruff` + `shellcheck -S error` + `py_compile` + `bash -n`) was already clean from the 2026-07-04 sweep, so this pass mined `shellcheck -S warning` and broader ruff rule sets for candidates, fanned out read-only scout agents per directory group, then independently verified every claim against the code (and against live tools where possible) before fixing. Every fix below was re-verified with `bash -n` + `shellcheck -S error` (Bash) or the ruff baseline + `py_compile` (Python).

### Directory removals (user-directed)
- **Deleted `Bash/Ubuntu-Scripts/bionic`, `Bash/Ubuntu-Scripts/focal`, `Bash/Debian-Scripts/bullseye`** at the user's request, to drop Bullseye and all pre-jammy Ubuntu versions (EOL/old). `jammy`, `jammy-bak`, `Noble`, `bookworm` remain. Git history preserves the deleted trees.

### High-severity functional bugs (verified by execution or full trace)

- **`dpkg-query -W -f '$Status\n'` (unbraced) never matches**, proved live: dpkg-query prints the literal string `$Status`, so `installed()` always returned "not installed" and scripts reinstalled their full package list every run. Fixed to `'${Status}\n'` in `Ubuntu-Scripts/focal/focal-pkgs.sh` (since deleted with focal), `GitHub-Projects/Download-Tools/build-dl-tools.sh`, and `build-dl-tools` (extensionless variant).
- **`dpkg -l | grep -o "$pkg"` substring dependency checks (15 sites, class eliminated)**: matches any package whose name/description merely *contains* the target (e.g. `libtool` matched by `libtool-bin`), silently skipping needed installs. Replaced with `dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -o 'ok installed'` (keeps the surrounding `-z` logic identical) in: build-mainline.sh, build-all-git-safer.sh, build-all-git.sh, build-libboost.sh, build-dbus.sh, build-attr.sh, build-yasm.sh, build-diffutils.sh, build-curl-with-openssl-quic.sh, build-nasm.sh, build-garbage-collector.sh, build-autoconf-archive.sh, plus conditional forms in `Raspbian-OS/Pi-Hole/change-the-defaultt-web-port.sh`, `Raspbian-OS/user-scripts/raspi-scripts.sh`, `Debian-Scripts/bookworm/**` (x2). Special cases: `Arch-Linux-Scripts/.bash_functions` `cmf()` used **dpkg on Arch** → now `pacman -Qi`; `build-ffmpeg-NDI.sh` checked for `nvidia-smi` as a *package* (it's a binary) → now `command -v nvidia-smi`.
- **`Installer-Scripts/Gentoo/install-gentoo.sh` rewritten.** Three fatal defects: (1) everything after the bare `chroot /mnt/gentoo /bin/bash` ran on the **host** after the user exited the interactive chroot (`chpasswd`, `grub-install`, kernel build against the live system); (2) `wget .../stage3-amd64-*.tar.xz` cannot work, because wget does not glob URLs; (3) `${DRIVE_NAME}2` produces wrong partition names for NVMe/MMC (needs `p` separator, e.g. `nvme1n1p2`). Now: resolves the stage3 tarball from `latest-stage3-amd64-openrc.txt`, handles the `p` partition suffix, and executes stage 2 *inside* the chroot via a generated `/root/gentoo-stage2.sh` (tty stays attached so `nano`/`emerge --ask` remain interactive; credentials passed via env, script removed afterwards). Duplicate grub/syslog/net blocks from the old script were dropped in the restructure.
- **`GitHub-Projects/build-mainline.sh:125` had an inverted install check**: `if sudo make install; then fail_fn` meant a *successful* install triggered the failure handler and exit 1; a real failure was silently ignored. Fixed to `if ! sudo make install`.
- **`build-ffmpeg-NDI.sh` WSL dispatch entirely dead + `VER` clobber**: `OS=WSL2` overwrote the distro name, then the inner `case "${OS}"` tested `WSL2` against `Ubuntu|Debian` → package installation never ran for any WSL user. Also `VER=msft` clobbered the release number that ~7 later version checks (`18.04`/`20.04`/`22.04`/`11`/`12`) rely on, corrupting them all under WSL, and made the `20.04|msft` case arm unreachable (SC2221/2222). Fixed by capturing `orig_os` before the overwrite, dispatching on it, and keeping `VER` intact (WSL packages now flow through `*_wsl_pkgs` vars, which are empty for non-WSL). Pattern mirrors the sibling `build-ffmpeg.sh`, which already solved this with `STATIC_VER`/`VARIABLE_OS`.
- **`build-ffmpeg.sh` `download_cuda()`**: the keyring-copy path `/var/cuda-repo-${distro}${version//./-}-local` was missing a hyphen for Ubuntu/WSL (only worked on Debian); fixed with a version-anchored glob `/var/cuda-repo-*"${version}"-local/`. The `if [ -n "$cuda_keyring_file" ]` block below it was permanently dead (both `cuda_keyring_file` and `cuda_repo_dir` never assigned) and redundant (NVIDIA's local-installer .deb registers the apt repo itself), so it was deleted.
- **jammy `04_compression.sh`** (the jammy `.bash_functions.d` tree is the *old* copy; Arch's was already modernized and served as the reference):
  - `zipr()`: `sh -c "unzip -o -d "${0%.*}" "$0""`: the nested quotes expanded `$0` in the *calling* shell once (yielding "bash"), never per-file; completely broken. Fixed to the Arch idiom `sh -c 'unzip -o -d "${1%.*}" "$1"' _ {}`.
  - `untar()`: inner cleanup loop ran `sudo chown -R`/`chmod -R 755` over **every directory in `$PWD`** (including unrelated ones like `.git`), once per archive. Now scoped to the just-extracted `$dirname` only.
- **`08_file_analysis.sh` `ffp()` (both Arch + jammy copies, kept byte-identical)**: root-privileged command injection: `find -exec bash -c "identify ... {}; echo {}"` substitutes the filename *into the script text*; a crafted `*.jpg` filename executes as root. Fixed to pass the filename as a positional arg (`bash -c '... "$1"' _ {}`) and write via `sudo tee` (the old user-shell redirect also failed in root-only directories, SC2024).
- **`08_file_analysis.sh` `jpgs()` (both copies)**: fixed `/tmp/img-sizes.txt` (predictable shared path, symlink race, cross-user collision) → per-run `mktemp -d`, matching the file's own convention.
- **`GitHub-Projects/build-all-git.sh`**: numbering scheme never worked: downloads save as `build-X.sh` but `mv build-X` (no extension) always failed, and the "corrective" second loop had a wrong file list with off-by-one counts. Replaced both loops with one `printf '%02d'` rename.
- **`Networking/set-static-or-dhcp-ip-address.sh:145`**: the "enter 0 to stop" check hardcoded `$nameserver1` for all four prompts, so entering `0` at prompts 2 to 4 stored a literal `0` as a nameserver in `/etc/network/interfaces`. Fixed with indirect expansion `${!ns_var}`, unsetting the right variable, and decrementing `cnt`.
- **`Misc/File-Editing/find-blank-lines.sh`**: running with just `-f FILE` (the documented default) crashed (`[[: -gt: unary operator expected`): `min`/`max` had no defaults despite help text promising `1`/`inf`; also `max_val` would compare the string "inf" numerically, `${YELLOW}` was used but never defined, and the `h|--help` case arm was unreachable under getopts. All fixed; functionally tested both invocations.
- **awk `'!seen[${0}]++'` is a hard syntax error** (`${0}` is invalid awk; proved by execution): `Arch-Linux-Scripts/.bash_functions` `rmd()` (live helper, never worked) + 2 sites in `FFmpeg/backup-files/repo-full.sh`. Fixed to `$0`.

### Unassigned-variable bugs (SC2154, each traced to intent via sibling scripts)

- `build-curl-with-openssl-quic.sh`: `user_agent` used in 7 `curl -A` calls, never set → added (matches `build-mainline.sh`/`build-dl-tools.sh` convention). `csuffix` passed to configure but no suffix feature exists in this script → removed the argument (an empty quoted arg confuses configure). Also renamed the mislabeled `ngtcp2-1.58.0` artifacts: the content is **nghttp2** 1.58.0 (built as "HTTP2"), and fixed `ngtcp2-1.1.0.tar.gz` naming for a `.tar.xz` download.
- `build-curl-git.sh`: `Missing_packages` vs `missing_packages` case typo → the apt-install branch for missing deps **never ran**; undefined `log` call → `printf`; dead `csuffix` removed; `--enable-ares="$workspace"` (never assigned; c-ares comes from apt here) → `--enable-ares`.
- `build-yasm.sh`: `user_agent` added (same class).
- `build-python2.sh`: `pc_type` never set → `--build/--host/--target=` got empty triplets; added `pc_type=$(gcc -dumpmachine)` (sibling convention).
- `build-libgcrypt.sh`: `install_dir` never set → `cp` targeted `/bin`; fixed to the actual prefix `/usr/local/programs/$archive_name2/bin` used by its configure.
- `build-libpng.sh`: `elif ${latest}` referenced a var with no `--latest` parser anywhere (dead feature the messages advertise) → added `latest=false` + arg parser; fixed embedded typo "oudebugtdated".
- `build-dl-tools.sh`: aria2's prefix used unassigned `install_dir` → `install_prefix` (script's actual convention); `g_ver="$g_ver//cares-/"` missing `${}` braces literally appended the text `//cares-/` to the version → fixed substitution, dropped the dead `g_tag`.
- GNU-Software `web_repo` (build-gnutls.sh, build-texinfo.sh, build-which.sh): never assigned in this directory (it's a GitHub-Projects convention); all GNU siblings hardcode the URL → hardcoded.
- `build-bash.sh`/`build-grep.sh`: `--with-libiconv-prefix="$libiconv_prefix"` unassigned → `/usr` (matches all 7 libiconv-consuming siblings).
- `SlyFox1186-Scripts/build-gparted.sh`: `web_repo` added at top.
- `build-mainline.sh`: dead `pem_file` cleanup block deleted (script has no cert feature).
- `build-ffmpeg-NDI.sh:1640`: `-DCMAKE_INSTALL_PREFIX="$install_prefix"` (unassigned → CMake fell back to /usr/local, escaping the sandboxed workspace) → `"$workspace"`, matching every surrounding library build and the sibling script; dead `ff_cmd`/`ffmpeg_url` block (vestige of pre-git tarball fetch) deleted.

### Dead/broken option wiring

- `GNU-Software/build-all-gnu.sh`: `pkks+=` typo → nano's build deps never installed on the selective path; dead `make|wget)` case arm shadowed by earlier arms (SC2221/2222) deleted.
- `build-texinfo.sh`: `-d`/`-s` flags parsed but never applied → wired `${dmalloc_opt:+...}`/`${shared_opt:+...}` into configure; unreachable `--help` case alternative and stray `shift` removed; getopts optstring trimmed `":hndpst"` → `":hds"` (n/p/t had no handlers); unguarded `cd build`.
- `build-which.sh`: `-s/--silent` was a no-op because configure hardcoded `--enable-silent-rules` → now opt-in via the flag, matching the help text.
- jammy `06_process_management.sh` `run_py()`: `eval "clear; redis-cli flushall && python3 app.py"`: a redis failure silently prevented the app from starting; restructured without eval, flush failure now returns explicitly (Arch-copy semantics). Also fixed SC2027 unquoting in `kill_process`.
- jammy `07_dev_tools.sh`: `venv()` synced to the Arch array-based implementation (`arg="$@"` scalar collapse corrupted spaced args; also fixes the `printf '\%s'` menu bug); `show_rpath()` synced (quoted expansion + resolve check before `sudo chrpath`).
- jammy `03_text_processing.sh`: `pipe=$@` → `pipe="$*"` (x2); `bat()`/`batn()` `eval "$(command -v batcat)" "$@"` re-split args (spaces broke) → `command batcat "$@"`.
- jammy `01_gui_apps.sh`: same eval class in `gedit`/`gted`/`geds`/`gteds` → `command X "$@"` / `sudo -Hu root X "$@"`.
- jammy `11_multimedia.sh` `imow()`: `LD_PRELOAD="libtcmalloc.so"` assigned as a dead shell var (child never saw it) → command-prefix form, as the Arch copy already does.

### Hardening / cleanup

- Unguarded `cd` before dangerous ops in scripts without `set -e`: `build-gperftools.sh` (`cd build`; also stopped `cd`-ing *into* the dir it then `sudo rm -fr`s; it now removes from the parent), `build-grub-customizer.sh` (guards `git clone` + `cd` with its own `fail()`), `build-tilix.sh`, `Misc/System/secure-router-reboot.sh`.
- `Misc/System/create-ssh-keys.sh`: `grep -q "$(cat pubkey)"` treated key material as a regex (false "already present" matches possible) → `grep -qFx`.
- `Python3/image_quality_ranker.py`: wrote `folder_info.json` **and a bash script it then executes** under the shared `/tmp` (symlink race / TOCTOU, multi-user collision) → per-user `~/.cache/image_quality_ranker` (kept because the JSON persists between runs, so mkdtemp would break the cache semantics).
- `Python3/CUDA/update_cuda.py`: `/tmp/cuda_updater_log` → `~/.cache/cuda_updater` (version logs persist between runs).
- Python polish: `RUF010` redundant `str()` in f-strings (pihole_admin.py x2, quit_smoking.py); `RUF059` unused unpacked vars → `_` (squid_proxy_manager, torrent_tracker_checker, search_prices_on_google, pihole_admin; all verified incidental, no wrong-variable bugs behind them); `RUF012` → `ClassVar` annotations in source_git_repo_version.py.
- Dead code removed: never-wired firewall vars in `squid-proxy.sh` (fwld_* are firewalld service names but the script uses hardcoded iptables/ufw; wiring them would be invented behavior), dead `local missing_pkgs=()` in both `jammy-pkgs.sh` copies, duplicate `bzip2` in build-autoconf-archive.sh pkgs.

### Deliberately NOT changed (triage decisions, don't re-fix)

- **`[[ " ${list} " =~ " $item " ]]` (SC2076, 7 sites)**: intentional whitespace-delimited membership idiom; literal matching is the point.
- **SC2207/SC2206 array splits**: all split version numbers / package names / country codes, no whitespace risk in context.
- **SC2155 (`local x=$(...)`, ~50 sites)**: stylistic; none of the scripts rely on the masked exit codes.
- **SC2034 dead constants** (`script_ver`, colors, etc.): declared-but-unused metadata, harmless.
- **`domain_lookup.py` `noqa: ANN401`/`BLE001`**: RUF100 calls them unused only because those rule families aren't in the baseline select; both carry written justifications for a stricter pass, so they were kept.
- **`check_port()` `local -A` multi-declare** (jammy 05_system_admin.sh): tested in bash: works via assoc `[0]` element; odd but functional.
- **`FFmpeg/backup-files/repo-full.sh`**: orphaned backup snippet (nothing sources it; `ver_file`/`workspace` undefined; `pre_check_ver` called with no args). Fixed only the mechanical awk `${0}` errors; initializing the missing vars would be guesswork. Candidate for deletion; ask the user.
- **`wmv-to-mp4.sh` SC2043** (`for cmd in ffpb`): extensible dependency-check idiom; the real file loop uses `find -print0` correctly.
- **S605/S104/S105/S110/S314/S318 (Python)**: all verified intentional in context (hardcoded `os.system('clear')`, deliberate LAN bind for a local LLM server, overridable argparse default, parse-of-own-generated-XML).
- **False positives annotated with `shellcheck disable` + reason**: SC2154 in set-static-or-dhcp-ip-address.sh (dynamic `read ... nameserver$cnt`), SC2024 in `jpgs()` (user-owned mktemp target is intentional).

### Verification state after this sweep
- `shellcheck -S error`: clean (all `Bash/**/*.sh`); `bash -n`: clean.
- `ruff check Python3 --select F,E9,B904,B007,S113,S324`: clean; `py_compile -W error::SyntaxWarning`: clean.
- `shellcheck -S warning` count: 304 → 222; every remaining warning is in the accepted classes above.
- `find-blank-lines.sh` functionally tested; `dpkg-query` fix proven against live dpkg.

## 2026-07-04 First sweep (commit ee4f3bc4)
Corpus-wide bug sweep + flagship modernizations (Python3, Bash). Established the clean baseline: `ruff --select F,E9,B904,B007,S113,S324` + `py_compile`, `shellcheck -S error` + `bash -n`. B905 (`zip` strict=) deliberately skipped corpus-wide for Python 3.9 compat. E731 lambdas in find_large_files_and_folders.py intentional.
