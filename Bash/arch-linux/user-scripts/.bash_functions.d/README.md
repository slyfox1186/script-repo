# Bash functions

Every file in this directory is byte-identical on JDESKTOP and JSERVERPC. Code that only fits one PC is chosen when the file loads: `if [[ -f /etc/arch-release ]]` selects the pacman version on JDESKTOP and the apt version on JSERVERPC, and `if [[ $HOSTNAME == arch7950x ]]` or `[[ $HOSTNAME == JSERVERPC ]]` guards code tied to one machine. After changing a file on one PC, copy it to the same path on the other with the transfer script and confirm both copies with `sha256sum`. Machine-specific functions are listed below.

`~/.bash_functions` is the loader for this directory, and it is identical on both PCs. `.bashrc` sources it once: after `.bash_aliases` on JSERVERPC, before `~/.bash_aliases.d` on JDESKTOP.

- The loader disables alias expansion while the function files are parsed, sets the shared ANSI colors (`BLUE`, `CYAN`, `GREEN`, `RED`, `YELLOW`, `NC`), sources every first-level `*.sh` file in filename order, then restores the caller's alias-expansion setting.
- Each numbered file groups functions by type, with a banner over each group: `01-gui-apps.sh`, `02-filesystem.sh`, `03-text-processing.sh`, `04-compression.sh`, `05-package-management.sh`, `06-system-admin.sh`, `07-process-management.sh`, `08-dev-tools.sh`, `09-file-analysis.sh`, `10-security.sh`, `11-networking.sh`, `12-multimedia.sh`, `13-ai-tools.sh`, `14-utilities.sh`. Nested helpers stay inside their parent function.
- Functions resolve each other when called, not when loaded, so a function may call one defined in a later file.
- `.bashrc` sources `startup/pip.sh` and `startup/reminders.sh` explicitly because the loader only reads first-level files. `pip.sh` routes `pip install` through `~/.local/bin/pip-aria2` when it exists and uses the normal pip otherwise; `reminders.sh` prints nothing when `~/.config/reminders.tsv` is missing. The pyenv wrapper `startup/pyenv.sh` was removed on 2026-11-14 along with pyenv's shell setup: pyenv had no Python versions installed, and Conda provides every environment.

Use `funcs` to list Bash functions with a summary, source file and line number. The list includes startup scripts and nested helpers. A helper marked `(in parent)` belongs to the named parent function. Each search word must match the name, summary, path or parent. For example, `funcs clipboard path` finds the command that copies an absolute path. Searches ignore case and treat punctuation literally. Use `funcs -b keyword` to include code and comments, or `funcs -n keyword` to match function names only. A search lists the best match first: an exact name, a word of a name, part of a name, the summary, the parent, the file name, then the code. A plural search word also finds the singular.

`function-search.sh` reads definitions from local shell files and looks up descriptions in `function_summaries.txt`. It lists a definition only when it is the one this shell loaded, so the other PC's guarded functions stay hidden. When adding a function, add a line with its name, one space and a short description. Only locally defined functions appear.

Functions that load on only one PC:

- On both PCs, `deepseek` runs `openrouter-cli` with `-m deepseek/deepseek-v4.1-flash-1214 -e high --zdr on -Q fp8 --role review`. Repeat `-f` for each file and put the quoted question last, as in `deepseek -f ./old.txt -f "/tmp/new draft.txt" "What changed?"`. Use `--role plain` for a regular answer. Saved sessions keep their original role. Each question is billed. Use `-q` before a question that begins with a dash or matches a command name. Use `deepseek --help` for the shortcut's defaults and examples.
- JDESKTOP: pacman's `install` (with `_install_find_provider`), `pacman_unlock_guide`, `sys_cleanup` (with `_clean_packages`), `script_repo`, and the JSERVERPC helpers `cssh`, `sss`, `_cssh_check_route`, `_jserver_address`.
- JDESKTOP: `fix_internet` in `fix-internet.sh` toggles the wired connection between Pi-hole DHCP and DNS and a static profile with Cloudflare DNS.
- On both PCs, `wtemp` in `06-system-admin.sh` is a live color dashboard of CPU, GPU, motherboard and drive temperatures with a bar and a session peak per sensor. The CPU section lists each core's current MHz under the temperature sensor of its chiplet (a Ryzen has one sensor per chiplet and none per core), then the whole CPU reading. `wtemp -u 0.5` (or `--update-interval 0.5`) sets the time between updates in seconds, a whole or decimal number, in place of the default 2. `-l` (`--logfile`) also saves every update to `wtemp_logs.md` in the current folder, or to the file named after it (`-l PATH`, relative or full), as a ruled banner with the date, time, entry number and PC name over the dashboard as indented plain text, appending to what is there, and `-L SECONDS` (`--log-interval`) gives the log its own interval, slower or faster than the screen; q, Esc or Ctrl+C quits. It reads `/sys/class/hwmon`, `/sys/devices/system/cpu` and `nvidia-smi`, so it needs no sudo. SATA drives appear only while the `drivetemp` kernel module is loaded.
- JSERVERPC: the apt helpers (`fix`, `fix_key`, `tkapt`, `dl`, `dL`, `dl_apt`, `rm_deb`, `health`, `showlist`, `showpkgs`, `list_pkgs`, `list_ppa`, `save_apt_dev`), `cuda_purge`, `adl` (a function there; on JDESKTOP `adl` is an alias for `aria2_download`), `hfl`, `hfrm`, `pw`, `sai`, `run-opencode`.
- On both PCs but with a different body for pacman or apt: `update`, `list`, `listd`, `bat`, `update_icons`, `c_cmake`.

Open a new Bash terminal after alias changes. To reload only the functions in the current terminal:

```bash
source ~/.bash_functions
```

`resetperms PATH...` (both PCs, in `02-filesystem.sh`) resets files and folders you own to the umask defaults: 644 for files; 755 for folders, scripts and programs. It skips symlinks, items owned by someone else and protected folders. `-r` also resets everything inside each folder, `-n` previews, and `resetperms --help` shows examples.

`run-opencode` in `13-ai-tools.sh` opens the current directory on JSERVERPC. Give it a relative or absolute path to open another directory. Use `run-opencode -c` to continue here or `run-opencode --continue "../another project"` to resume elsewhere. The launcher enables automatic approval unless denied. Use `--no-auto` to ask.

`hfl` (JSERVERPC) lists the Hub cache. Use `hfl --sort month` for most recently accessed first or `hfl --sort size` for largest first. It also accepts the options from `hf cache ls`.

`hfrm OWNER/MODEL` removes the whole local cache entry, including revisions and refs. Pass several model IDs on the same line for one confirmation, or paste their full `model/OWNER/MODEL` IDs from `hfl`. With one model, a filename or quoted pattern such as `'FOLDER_01/*'` selects only matching files. If a bare second argument matches both a file and a cached model ID, the file takes precedence. Use `model/OWNER/MODEL` to select the model or `./path/to/file` to explicitly select a file. Add `--dry-run` before the IDs to preview.

The provider menu is `switch_provider`; its definition is in `13-ai-tools.sh`. So are `codexcmd "query"`, which runs `codex exec -s read-only --skip-git-repo-check -c web_search=live -- "query"`, and `claudecmd "query"`, which runs `claude -p --output-format stream-json --verbose --include-partial-messages --model opus --permission-mode dontAsk --allowedTools "WebSearch" "WebFetch" "Grep" "Glob" "Bash" --disallowedTools "Edit" "Write" "NotebookEdit" -- "query"`. `claudecmd` defaults to `--model opus`; `--sonnet` or `--haiku` pick those families, and it also takes `--effort LEVEL`, `-c`/`--continue` and `--quiet`, read only before the query. It runs claude through `claudecmd_progress.py` in this folder (Miniconda Python, stdlib only), which shows each tool call, thinking pass and elapsed time live on stderr and prints only the final answer on stdout. With no arguments each reads the query from stdin and pipes it on, to `codex exec -` or to `claude -p` with no prompt argument. `claudecmd` is not read-only: Bash is pre-approved, so Claude can run any shell command without asking; only deny and ask rules in the Claude settings files stop one. At the interactive prompt a multi-line query goes between `codexcmd """` (or `claudecmd """`) and a closing `"""` line: an Enter-key readline hook, `_aicmd_triple_quote`, rewrites that opening line to the quoted heredoc `codexcmd <<'"""'`. Scripts use a quoted heredoc (`codexcmd <<'EOF'` ... `EOF`) directly. `-h` or `--help` on either command prints its full help with examples. On JDESKTOP, `add_claude_mcp` requires an exported `CONTEXT7_API_KEY`. The interactive shell loads it from `~/.config/environment.d/60-context7.conf` when needed. New registrations store a reference that Claude expands when it connects. Existing registrations are unchanged.

`testapi`, also in `13-ai-tools.sh`, checks the Hugging Face and OpenRouter credentials in `HF_TOKEN`, `OPENROUTER_API_KEY` and `OPENROUTER_MANAGEMENT_API_KEY` with read-only identity, key and credit requests; it makes no inference calls. With no arguments it opens a menu; `testapi --help` lists the commands, options and exit codes.

The function files keep private permissions because the originals were private.

The cleanup decisions and verification are recorded in [CLEANUP.md](CLEANUP.md).

Changes on 2026-10-13:

- Removed functions whose download sources are gone (404 GitHub paths or the parked optimizethis.net domain): `dl_clang`, `gitdl`, `dlfs`, `venv`, `dlmaster`, `script_repo`, `adt`, `ffdl`, `ffstaticdl`, `imow`, plus the WSL-only `mnd`. Also removed the `gzip` override, the redundant `cdiff` wrapper and the `clean` function, which the `clean` alias already replaced.
- Renamed the clipboard copier `cc` to `ct`, so `cc` is the C compiler again. Renamed the Chrome launcher `gc` to `gch`; `gc<TAB>` still expands to `git clone`.
- The process helpers (`kill_process`, `taskkill_pid`/`tkpid`, `check_port`, `port_manager close`, `tkapt`) goes through `_terminate_pids` in `07-process-management.sh`: it lists the targets, sends SIGTERM only after a yes, and offers SIGKILL only for survivors. Enter means no. Port lookups use `_port_listeners`, which only matches listening sockets. `tkapt` never signals dpkg.
- `pipu`/`pipua` refuse the conda base environment; use `conda update --all` there.
- Backup and regression suite for this round: `~/.local/state/bash-functions-cleanup/20261013T140623Z/` (57 cases).

Useful changes:

- All nine 7z and nine ZIP presets on JDESKTOP share one implementation. Run them outside the source directory; existing archives are preserved, hidden files are included, and deletion is offered only after compression and archive verification succeed. Source metadata is checked during compression and again before deletion; detected changes keep the source. Archives are staged privately before publication.
- `nh`, `nhe`, `nhs`, and `nhse` now forward all command arguments. The sudo variants authenticate before detaching.
- `big_files` retains its folder and file sections; `big_file` supplies the shared file listing. `big_img [MiB]` defaults to 10 MiB. `jpgsize [MiB]` prompts when omitted. Both JPG commands print absolute paths, including uppercase extensions, without opening an editor or leaving temporary files.
- `dsize [-r] [-min SIZE] [-max SIZE] [PATH...]` (`09-file-analysis.sh`) prints each path's total size with its absolute path, defaulting to the current directory. `-r` lists every file beneath it, largest first, also with absolute paths. `-min`/`-max` (inclusive, implying `-r`) restrict the list and add a `Matching:` subtotal; SIZE takes B/K/KB/KiB/M/G/T/P/E in any case, all 1024-based like the output. Sizes are disk usage, each hard-linked file counted once in totals. On a terminal, a progress bar on stderr shows percent, elapsed time and time left, preceded by a quick counting pass. Requires `gawk`. Symlinks are not followed; unreadable paths are skipped and counted on stderr.
- `pipu` calls `pipua`: all outdated non-editable packages are upgraded in one resolver invocation, followed by `pip check`. Neither bypasses externally managed environment protection, and both refuse the conda base environment.
- `drp [CONTAINER...]` prompts for containers when omitted, then prompts for a restart policy. `padl` reads `FILENAME URL` from the Linux or Windows clipboard; the filename cannot contain spaces.
- `ffs [OPTIONS...]` clones or fast-forwards a clean checkout in `~/.local/share/ffmpeg-build-script`, then runs its current Python builder through `~/miniconda3/envs/install-ffmpeg/bin/python` when present. JDESKTOP can also start the launcher with the Miniconda base interpreter. It refuses unrelated directories or local changes. `ffr PATH [OPTIONS...]` and `ffrv` support the current Python builder and legacy shell scripts, running as your user. Without options they request a build with GPL/non-free components and latest dependencies.

`fwa` (in `10-security.sh`, added 2026-12-05) shows whether ufw is running and what it blocked today, from kernel journal entries containing `UFW BLOCK` since midnight: the attempt count, the top sources with protocol and port, and the five latest. It ends with "No issues." or, when ufw is off, an issue line and exit code 1. The same function is on JDESKTOP.

Merged with JDESKTOP on 2026-12-07:

- JDESKTOP's 24 files were folded into this 14-file layout. For each function that differed, the version with the later safety or correctness fixes was kept on both PCs. `kill_service` and `start_service` keep JDESKTOP's plain-text output with JSERVERPC's `OPTIND` and `_unit_exists` fixes. `padl` keeps JDESKTOP's Wayland clipboard support.
- `cd` now pushes the previous folder onto the `pushd` stack, then clears the screen and lists the new folder.
- `switch_provider` opens the Codex or Claude Code menu on both PCs. `mf`, `mdir` and `ffind` are the simple functions; the `mf_enhanced`, `mdir_enhanced` and `ffind_enhanced` versions keep their own names.
- `dlmaster` and `ffdl` are back on both PCs because optimizethis.net serves scripts again. `dl_clang`, `gitdl`, `dlfs`, `venv`, `adt`, `ffstaticdl` and `imow` were removed from JDESKTOP as well, because their downloads still return 404. JDESKTOP's `cc` and `gc` became `ct` and `gch`, as on JSERVERPC.

## JDESKTOP review on 2026-12-14

These changes were made on arch7950x and reached JSERVERPC in the merge below. Open a new Bash terminal to pick up both the functions and aliases. The three saved reviews begin with `382942`, `984797` and `986d08` in `/home/jman/.local/state/openrouter-cli/answers/`.

| Area | What changed |
|---|---|
| Archive safety | All 18 presets reject protected sources, symlink roots, mounted trees and existing outputs. They preserve internal symlinks and stage and test the archive before publication. Deletion requires option 1 and another archive and source check. A metadata snapshot cannot protect against concurrent writers after the last check. Stop writers before deleting a source. Tar output must be outside the input tree. `untar` continues after a staging failure. |
| Process control | `kill_pid`, `killpy`, `kill_ports` and the process manager use the confirmation helper. It checks the start time again before signaling. Port-based termination targets local listeners and checks for remaining listeners. `aria2_off` targets the daemon. `monitor_process` uses comma-separated PIDs. |
| Maintenance | `clean` skips empty removal requests and uses interactive pacman cleanup. `sys_cleanup` asks before housekeeping and leaves shared temporary files alone. It rejects redirected cache directories. Docker lists containers before cleanup, stops and removes them only after confirmation, keeps volumes and returns command failures. Stopped containers can still reference volumes. Removing a container discards its writable layer. |
| Files and permissions | Use `mkd` for `mkdir -p`. The `cd..` shortcuts list once. Both file menus now use the same sorting logic. `toa` adds owner access only. `town` takes ownership of each named path, skips symlinks and protected system paths, and leaves modes alone; use `resetperms` for modes. `install` keeps the package shortcut for bare names and forwards options or paths to coreutils. Use `command install` for two bare filenames. `bat` no longer runs a system upgrade. |
| Searches and replacements | `fsed`, `mysed` and `rpt` take a basic regular expression and literal replacement text. Ampersands and backslashes in replacements are literal, including text that looks like a numbered backreference. `find_large` validates its count and size and preserves spaces in filenames. `find_service` matches literal keywords. `func_help`, `func_search`, `func_cat` and `func_stats` use the same source catalog. `func_info` uses Bash's loaded definition and the summary file. |
| Reports | `copy_this`, `rdvc`, `find_large` and port actions reject missing arguments. The monitors reject zero and malformed delays. Memory percentages use MiB. Both log helpers use the journal unless given a file. `fwa` reports journal failures. `llm_status` can show a job before its answer exists and skips incomplete records. |
| Development | `mypt`, `myptd`, `claude_code_search` and `create_project` propagate failures. New projects use main, Node starters use TypeScript and Python starters leave environment selection to the project. `rbi` uses the active project Conda environment for the backend, runs both servers together and leaves build folders in place. `c_cmake` opens the configured build directory. `run_cursor` leaves the shell open. Git cleanup skips empty branch lists. |
| Downloads | `ffdl`, `gus`, `gdl`, the installer menu and newly installed Python tools use temporary downloads with a hash, preview and confirmation. The preview does not authenticate upstream content. Only approve trusted sources. `gdl` uses the Arch target from the retired mirror menu. ImageMagick and FFmpeg use the current Python builders. `speed_test` uses the Cloudflare 10 MB endpoint and reports failures. |

### Findings checked and left unchanged

- The loader supplies the shared colors and disables alias expansion while parsing functions. Interactive Bash did list files after a direct `cd`. The `--` separator passed a literal `-h` to ripgrep. Both old archive commands produced the same top-level layout here.
- The system has two L3 groups and two CCD temperature labels. This alone does not establish the physical mapping. The review offered no evidence of a mismatch. The installed Docker CLI lacks the Compose plugin, so the working standalone Compose aliases remain.
- The Enter binding supports intentional multiline queries. The source documents how to restore the default binding. Existing synonyms and distinct service controls were retained. A forced pacman cleanup would defeat user confirmation.

### Verification

Bash syntax and ShellCheck passed across the 18 function and startup scripts and nine alias files. Interactive loading and reloading found 264 definitions with no missing descriptions. Focused tests used disposable files, real archives, a disposable process, simulated service and installer failures, and a loopback MCP server with a dummy key. No real package changes, Docker cleanup, firewall changes, remote installer runs, application builds or server synchronization were performed.

## Both PCs merged on 2026-12-14

The two copies of this directory were merged function by function. Where both PCs had a function, the version with the later safety or correctness fixes was kept, and fixes found only on one side were combined; in practice that was mostly JDESKTOP's December 14 review plus JSERVERPC's hardening of the text tools (`fsed`, `mysed`, `rpt`, the dedupe and grep helpers). Pacman and apt versions sit side by side behind the guards described at the top.

| Area | What changed |
|---|---|
| Removed | `aie` (its script `~/custom-scripts/instructions-existing.sh` is gone, as recorded in `CLEANUP.md`), JSERVERPC's `_7z_archive_then_offer_delete` (replaced by `_7z_archive`), `_pid_alive` (replaced by `_pid_start`), and JSERVERPC's `_show_category` and `_search_functions` (replaced by the shared `funcs` catalog). |
| Behavior | `town` chowns only (see the table above). `watch_log` with no file follows the journal on both PCs. The Ubuntu `bat` installs the `bat` package, which provides `batcat`; `batn` is `bat -n` on both PCs. `fwa` hides journal warnings about old corrupted files. |
| Downloads | Functions use the optimizethis.net shortlinks: `ffdl` uses `ffmpeg-scripts`, `dlmaster` uses `download-master`, `dlu` uses `domain-lookup`, and the `script_repo` menu uses `build-gcc`, `7zip`, `openssl` and `wsl-kernel`. The old shortlink names still redirect. `getua` keeps the raw GitHub URL that `~/.bashrc` uses. |
| uutils | `head` and `tail` calls use `-n N`, which JSERVERPC's uutils coreutils requires. |

`improve_review [OPTIONS] [PATH...]` (`13-ai-tools.sh`, both PCs) asks DeepSeek V4.1 Flash, through `openrouter-cli`, for an exhaustive improvement review of files and folders, written for Claude Code or Codex to implement. With no path it reviews the current folder. Folders are expanded to their text files (git-aware, skipping binaries, files over 1 MiB, lock files and secret-looking names). `-c TEXT` or `-c @FILE` adds project context, `-x PATTERN` skips paths, and `-n` lists what would be sent without a billed call. `improve_review --help` shows every option.

