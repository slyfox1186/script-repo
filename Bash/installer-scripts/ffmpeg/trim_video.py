#!/usr/bin/env python3

import argparse
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

# Color codes, disabled when output is not a terminal
if sys.stdout.isatty() and "NO_COLOR" not in os.environ:
    RED = "\033[0;31m"
    GREEN = "\033[0;32m"
    YELLOW = "\033[1;33m"
    NC = "\033[0m"
else:
    RED = GREEN = YELLOW = NC = ""


def _exit_on_signal(signum, frame):
    sys.exit(128 + signum)


signal.signal(signal.SIGINT, _exit_on_signal)
signal.signal(signal.SIGTERM, _exit_on_signal)

ERROR_LINE = re.compile(r"^(?:\[[^]]+\] )*\[(?:error|fatal|panic)\]")
# FFmpeg's H.264/HEVC parser logs these for unreadable frames already in the source.
DAMAGED_FRAME_LINE = re.compile(
    r"^\[(?:h264|hevc) @ [^]]+\] \[error\] (?:Invalid NAL unit size|missing picture in access unit)"
)
UDTA_WARNING = re.compile(r"^(?:\[[^]]+\] )*\[warning\] UDTA parsing failed retrying raw$")


# Damage this close to the end is cut off; anything earlier would cost too much video.
TAIL_SECONDS = 10
# FFmpeg reads slightly past the end point, so stop this far ahead of the damage.
DAMAGE_MARGIN = 0.25


def print_color(color, msg, end="\n"):
    print(f"{color}{msg}{NC}", end=end, flush=True)


def build_copy_command(input_file, start_time, end_time, use_editlist):
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "level+info",
           "-xerror", "-abort_on", "empty_output_stream"]
    if start_time is not None:
        if not use_editlist:
            cmd.append("-noaccurate_seek")
        cmd.extend(["-ss", str(start_time)])
    cmd.extend(["-i", input_file])
    if end_time is not None:
        cmd.extend(["-to", str(end_time - (start_time or 0))])
    cmd.extend(["-c", "copy"])
    if use_editlist:
        # Shifting negative preroll timestamps to zero would expose
        # the earlier keyframe and undo the requested playback start.
        cmd.extend(["-avoid_negative_ts", "disabled", "-use_editlist", "1"])
    else:
        cmd.extend(["-avoid_negative_ts", "make_zero"])
    return cmd


def tail_has_errors(input_file, end_time, verbose):
    """Check packets cheaply before spending time decoding a suspect ending."""
    cmd = [
        "ffprobe", "-v", "level+error", "-select_streams", "V:0",
        "-read_intervals", f"{end_time - TAIL_SECONDS}%",
        "-count_packets", "-show_entries", "stream=nb_read_packets", input_file,
    ]
    if verbose:
        print_color(YELLOW, f"Command: {shlex.join(cmd)}")
    result = subprocess.run(
        cmd, capture_output=True, text=True, errors="replace", check=False,
        env={**os.environ, "AV_LOG_FORCE_NOCOLOR": "1"},
    )
    damaged = False
    for line in result.stderr.splitlines():
        if DAMAGED_FRAME_LINE.match(line):
            damaged = True
            if not verbose:
                continue
        print(line, file=sys.stderr)
    if result.returncode != 0:
        print_color(YELLOW, "Could not check the ending in advance. Checking during the copy.")
        return False
    return damaged


def find_damaged_tail(input_file, start_time, end_time, verbose):
    """
    Return a clean end time just before damage near end_time, or None.

    Video and audio are decoded separately, each stopping at its first error,
    and the earlier stop wins.
    """
    seek = max(start_time or 0, end_time - TAIL_SECONDS)
    clean_ends = []
    for stream in ("v:0", "a:0?"):
        cmd = [
            "ffmpeg", "-hide_banner", "-nostdin", "-v", "error",
            "-xerror", "-err_detect", "explode", "-threads", "1",
            "-ss", str(seek), "-t", str(end_time - seek), "-i", input_file,
            "-map", f"0:{stream}", "-fps_mode", "passthrough", "-f", "framecrc", "-",
        ]
        if verbose:
            print_color(YELLOW, f"Command: {shlex.join(cmd)}")
        result = subprocess.run(cmd, capture_output=True, text=True, errors="replace", check=False)
        if verbose:
            sys.stderr.write(result.stderr)
        if result.returncode == 0:
            continue
        # An interrupted decoder or an I/O failure cannot establish a safe cut.
        if result.returncode < 0 or "Invalid data found when processing input" not in result.stderr:
            if not verbose:
                sys.stderr.write(result.stderr)
            raise subprocess.CalledProcessError(result.returncode, cmd)
        time_base = re.search(r"^#tb 0: (\d+)/(\d+)$", result.stdout, re.MULTILINE)
        frames = re.findall(r"^0, *-?\d+, *(-?\d+),", result.stdout, re.MULTILINE)
        if time_base is not None and frames:
            seconds = int(frames[-1]) * int(time_base[1]) / int(time_base[2])
            if seconds > DAMAGE_MARGIN:
                clean_ends.append(seek + seconds - DAMAGE_MARGIN)
    return min(clean_ends, default=None)


def copy_streams(cmd, final_output, overwrite, keep_damaged, verbose):
    """
    Copy the streams and return "clean", "damaged" or "failed".

    Stream copy passes damaged source frames through unchanged, so a damaged
    copy is saved only with keep_damaged. Any other FFmpeg error saves nothing.
    """
    folder = os.path.dirname(final_output) or "."
    with tempfile.TemporaryDirectory(dir=folder, prefix=".trim-") as work:
        output = os.path.join(work, os.path.basename(final_output))
        cmd = [*cmd, output]
        if verbose:
            print_color(YELLOW, f"Command: {shlex.join(cmd)}")

        # FFmpeg can log errors and still exit zero, so its exit code is not enough.
        failed = False
        damage_line = None
        progress = False
        env = {**os.environ, "AV_LOG_FORCE_NOCOLOR": "1"}
        with subprocess.Popen(cmd, stderr=subprocess.PIPE, text=True, errors="replace", env=env) as process:
            assert process.stderr is not None
            try:
                for line in process.stderr:
                    if DAMAGED_FRAME_LINE.match(line):
                        damage_line = damage_line or line
                        if not verbose:
                            continue
                    elif ERROR_LINE.match(line):
                        failed = True
                    elif not verbose and UDTA_WARNING.match(line):
                        continue
                    if line.startswith(("frame=", "[info] frame=")):
                        progress = "Lsize=" not in line
                        line = line.rstrip("\n") + ("\r" if progress else "\n")
                    elif progress:
                        sys.stderr.write("\n")
                        progress = False
                    sys.stderr.write(line)
                    sys.stderr.flush()
            except BaseException:
                process.kill()
                raise
        if progress:
            sys.stderr.write("\n")
        if process.returncode != 0 or failed:
            if damage_line and not verbose:
                sys.stderr.write(damage_line)
            return "failed"
        if damage_line and not keep_damaged:
            return "damaged"
        if overwrite:
            shutil.copymode(final_output, output)
            os.replace(output, final_output)
        else:
            # Do not replace a file created while the copy was running.
            os.link(output, final_output)
        return "damaged" if damage_line else "clean"


def _get_keyframe_pts(input_file, read_interval):
    """
    Return a sorted list of keyframe PTS values within the given read_interval.

    Uses packet-level queries (flags field) instead of -skip_frame nokey,
    which is unreliable when combined with -read_intervals.
    """
    result = subprocess.run(
        [
            "ffprobe", "-hide_banner", "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "packet=pts_time,flags",
            "-of", "csv=p=0",
            "-read_intervals", read_interval,
            input_file,
        ],
        capture_output=True, text=True, check=True,
    )
    keyframes = []
    for line in result.stdout.strip().splitlines():
        line = line.strip()
        if not line:
            continue
        # Output format: "pts_time,flags"  e.g. "18.018000,K__"
        parts = line.split(",", 1)
        if len(parts) != 2:
            continue
        pts_str, flags = parts
        if "K" not in flags:
            continue
        try:
            keyframes.append(float(pts_str))
        except ValueError:
            continue
    keyframes.sort()
    return keyframes


def find_keyframe_at_or_before(input_file, target_time):
    """Find the last keyframe at or before target_time."""
    keyframes = _get_keyframe_pts(input_file, f"0%+{target_time + 10}")
    best = None
    for pts in keyframes:
        if pts <= target_time + 0.001:
            best = pts
    return best


def seconds_to_hms(seconds):
    seconds = round(seconds)
    h = seconds // 3600
    m = (seconds % 3600) // 60
    s = seconds % 60
    time_stamp = f"{h:02d}:{m:02d}:{s:02d}"
    return time_stamp


def parse_time(value):
    """Parse a time value that can be seconds or HH:MM:SS."""
    value = str(value)
    if re.match(r"^[0-9]+:[0-9]+:[0-9]+$", value):
        parts = value.split(":")
        return int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2])
    return float(value)


def get_duration(input_file):
    result = subprocess.run(
        [
            "ffprobe", "-hide_banner", "-v", "error", "-show_entries", "format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1", "-i", input_file,
        ],
        capture_output=True, text=True, check=False,
    )
    output = result.stdout.strip()
    if result.returncode != 0 or not output:
        sys.stderr.write(result.stderr)
        return None
    try:
        return float(output)
    except ValueError:
        return None


def get_first_keyframe_time(input_file):
    keyframes = _get_keyframe_pts(input_file, "0%+5")
    return keyframes[0] if keyframes else None


def find_keyframe_at_or_after(input_file, target_time, duration):
    """Find the first keyframe at or after target_time."""
    read_start = max(0, target_time - 1)
    # A relative interval starts at the seek point, which can be much earlier.
    read_end = min(target_time + 20, duration)
    keyframes = _get_keyframe_pts(input_file, f"{read_start}%{read_end}")
    for pts in keyframes:
        if pts >= target_time - 0.001:
            return pts
    return None


def get_cut_times(input_file, trim_start, trim_end, total_duration, use_editlist, verbose):
    # MP4/MOV can retain the preceding keyframe as decoder preroll,
    # while an edit list hides frames before the requested start.
    # Other containers retain the existing keyframe-aligned behavior.
    if use_editlist:
        formatted_start_time = trim_start
        if verbose and trim_start > 0:
            print_color(YELLOW,
                f"Keeping requested start at {trim_start}s using an MP4/MOV edit list (stream copy).")
    elif trim_start > 0:
        formatted_start_time = find_keyframe_at_or_before(input_file, trim_start)
        if formatted_start_time is None:
            print_color(YELLOW, f"No keyframe found at or before {trim_start}s, using 0.")
            formatted_start_time = 0.0
        elif verbose and abs(formatted_start_time - trim_start) > 0.05:
            print_color(YELLOW,
                f"Snapped start from {trim_start}s to nearest keyframe at {formatted_start_time}s")
    else:
        formatted_start_time = get_first_keyframe_time(input_file)

    # Calculate end keyframe: snap to keyframe at or after the
    # requested end point so stream copy produces clean frames.
    if trim_end > 0:
        end_target = total_duration - trim_end
        formatted_end_time = find_keyframe_at_or_after(input_file, end_target, total_duration)
        if formatted_end_time is None:
            formatted_end_time = end_target
            if verbose:
                print_color(YELLOW, f"No later keyframe found. Using the requested end at {end_target}s.")
        elif verbose and abs(formatted_end_time - end_target) > 0.05:
            print_color(YELLOW,
                f"Snapped end from {end_target}s to nearest keyframe at {formatted_end_time}s")
    else:
        formatted_end_time = total_duration
    return formatted_start_time, formatted_end_time


def prompt_for_input():
    while True:
        path = input("Enter the path to the input video file (or 'q' to quit): ")
        if path == "q":
            print("Quitting...")
            return None
        if os.path.isfile(path):
            os.system("clear")
            return path
        print_color(RED, f"Error: The file {path} does not exist. Please try again.")


def parse_args():
    parser = argparse.ArgumentParser(
        description="Trim video files without re-encoding; MP4/MOV preserve the requested playback start.",
        add_help=False,
    )
    parser.add_argument("-f", "--file", dest="file_list", default="")
    parser.add_argument("-i", "--input", dest="single_input_file", default="")
    parser.add_argument("-l", "--list", dest="input_list", default="")
    parser.add_argument("--start", dest="trim_start", default="0")
    parser.add_argument("--end", dest="trim_end", default="0")
    parser.add_argument("--copy", action="store_true", help="Copy streams without re-encoding (always enabled).")
    parser.add_argument("-a", "--append", dest="append_text", default="_trimmed")
    parser.add_argument("-p", "--prepend", dest="prepend_text", default="")
    parser.add_argument("-o", "--overwrite", action="store_true")
    parser.add_argument("-v", "--verbose", action="store_true")
    parser.add_argument("-h", "--help", action="store_true")
    return parser.parse_args()


def main():
    args = parse_args()

    if args.help:
        print_color(GREEN,
            f"Usage: {sys.argv[0]} [-f <file_list> | -i <input_file> | -l <input_list>] "
            "[--start <trim_start_seconds>] [--end <trim_end_seconds>] "
            "[--append <append_text>] [--prepend <prepend_text>] [--overwrite] [--verbose]"
        )
        print()
        print("Options:")
        print("  -h, --help             Display this help message.")
        print("  -f, --file             Specify the path to the text file containing the list of video files.")
        print("  -i, --input            Specify the path to a single video file directly.")
        print("  -l, --list             Specify the path to a text file containing the full paths to the video files.")
        print("      --start            Duration in seconds to trim from the start of the video.")
        print("      --end              Duration in seconds to trim from the end of the video.")
        print("  -a, --append           Specify text to append to the output file name. Ignored if --overwrite is used.")
        print("  -p, --prepend          Specify text to prepend to the output file name. Ignored if --overwrite is used.")
        print("  -o, --overwrite        Overwrite the input file instead of creating a new one.")
        print("  -v, --verbose          Also show commands, cut times and recovery diagnostics.")
        print()
        print("Stream copy:")
        print("  Audio and video are copied without re-encoding. MP4/MOV/M4V players must honor")
        print("  edit lists to hide earlier frames. Other formats start on a keyframe.")
        print("  End cuts snap forward to a nearby keyframe if found. Otherwise the requested")
        print("  end is used. Packet boundaries can shift the final duration slightly.")
        print(f"  Damaged frames in the last {TAIL_SECONDS} seconds are left out by ending the copy just before")
        print("  them. Damage elsewhere is copied as it is, with a warning. --overwrite never")
        print("  replaces a file that has damaged frames.")
        print("  Any other FFmpeg error saves nothing.")
        print()
        print("Examples:")
        print(f"  {os.path.basename(sys.argv[0])} -v -i \"video.mp4\"")
        print(f"  {os.path.basename(sys.argv[0])} -i \"video.mp4\" --start 18 --end 0.5")
        print(f"  {os.path.basename(sys.argv[0])} -l \"video_list.txt\"")
        sys.exit(0)

    # Verify ffmpeg and ffprobe are available
    for tool in ("ffmpeg", "ffprobe"):
        if not shutil.which(tool):
            print_color(RED, f"Error: '{tool}' not found in PATH. Please install ffmpeg.")
            sys.exit(1)

    trim_start = parse_time(args.trim_start)
    trim_end = parse_time(args.trim_end)
    append_text = args.append_text
    prepend_text = args.prepend_text
    overwrite = args.overwrite
    verbose = args.verbose
    single_input_file = args.single_input_file
    file_list = args.file_list
    input_list = args.input_list
    failed = False
    damaged_count = 0

    if overwrite:
        append_text = ""
        prepend_text = ""

    interactive = not single_input_file and not file_list and not input_list

    while True:
        video_files = []

        if interactive:
            requested_file = prompt_for_input()
            if requested_file is None:
                sys.exit(1 if failed else 0)
            video_files.append(requested_file)
        elif single_input_file:
            video_files.append(single_input_file)
        elif file_list and os.path.isfile(file_list):
            with open(file_list) as f:
                video_files = [line.strip() for line in f if line.strip()]
        elif input_list and os.path.isfile(input_list):
            with open(input_list) as f:
                video_files = [line.strip() for line in f if line.strip()]
        else:
            print_color(RED, "Error: No input video or file list provided, or file does not exist.")
            sys.exit(1)

        total_files = len(video_files)
        for file_idx, input_file in enumerate(video_files, 1):
            if not os.path.isfile(input_file):
                print_color(RED, f"Error: The file {input_file} does not exist.")
                failed = True
                continue

            prefix = f"[{file_idx}/{total_files}] " if total_files > 1 else ""
            print_color(GREEN, f"{prefix}Processing: {input_file}")

            total_duration = get_duration(input_file)
            if total_duration is None:
                print_color(RED, f"Error: Could not read duration of {input_file}. Skipping.")
                failed = True
                continue
            if not (trim_start >= 0 and trim_end >= 0 and trim_start + trim_end < total_duration):
                print_color(RED, "Error: Trim times must be nonnegative and leave some video.")
                failed = True
                continue

            base_name, extension = os.path.splitext(input_file)
            use_editlist = extension.lower() in (".mp4", ".mov", ".m4v")

            try:
                formatted_start_time, formatted_end_time = get_cut_times(
                    input_file, trim_start, trim_end, total_duration, use_editlist, verbose
                )
            except subprocess.CalledProcessError as exc:
                print_color(RED, f"Keyframe probe failed for {input_file}: {exc.stderr.strip()}")
                failed = True
                continue

            if verbose:
                start_hms = seconds_to_hms(formatted_start_time or 0)
                end_hms = seconds_to_hms(formatted_end_time or 0)
                print_color(YELLOW, f"Trimming from {start_hms} ({formatted_start_time}s) to {end_hms} ({formatted_end_time}s)")

            if overwrite:
                final_output = input_file
            else:
                dir_name = os.path.dirname(input_file)
                base_only = os.path.basename(base_name).rstrip(".")
                final_output = os.path.join(dir_name, f"{prepend_text}{base_only}{append_text}{extension}")

            if not overwrite and os.path.lexists(final_output):
                print_color(RED, f"Output already exists: {final_output}. Choose another output name.")
                failed = True
                continue

            cmd = build_copy_command(input_file, formatted_start_time, formatted_end_time, use_editlist)
            try:
                # At a user-selected end, a probe can read damage beyond the cut.
                if (not overwrite and trim_end == 0
                        and formatted_end_time - (formatted_start_time or 0) > TAIL_SECONDS
                        and tail_has_errors(input_file, formatted_end_time, verbose)):
                    result = "damaged"
                else:
                    result = copy_streams(cmd, final_output, overwrite, False, verbose)
                if result == "damaged" and not overwrite:
                    clean_end = find_damaged_tail(input_file, formatted_start_time, formatted_end_time, verbose)
                    if clean_end is not None:
                        print_color(YELLOW,
                            f"Damaged ending detected. Moving the cut {formatted_end_time - clean_end:.2f}s earlier.")
                        clean_cmd = build_copy_command(input_file, formatted_start_time, clean_end, use_editlist)
                        result = copy_streams(clean_cmd, final_output, overwrite, False, verbose)
                    if result == "damaged":
                        result = copy_streams(cmd, final_output, overwrite, True, verbose)
            except subprocess.CalledProcessError as exc:
                print_color(RED, f"Ending check failed for {input_file} (exit {exc.returncode}). No output saved.")
                failed = True
                continue
            except OSError as exc:
                print_color(RED, f"Could not write {final_output}: {exc}")
                failed = True
                continue
            if result == "failed":
                print_color(RED, f"FFmpeg reported errors for {input_file}. No output saved. Input unchanged.")
                failed = True
                continue
            if result == "damaged" and overwrite:
                print_color(RED,
                    f"{input_file} has damaged frames in the part being kept. Input unchanged. "
                    "Run without --overwrite to save a separate copy, which leaves out damage near the end.")
                failed = True
                continue
            if result == "damaged":
                damaged_count += 1
                print_color(YELLOW,
                    f"Warning: saved {final_output}, but it still has damaged frames from {input_file}. "
                    "Trimming cannot repair them.\n")
            elif overwrite:
                print_color(GREEN, f"Successfully processed and overwritten {input_file}\n")
            else:
                print_color(GREEN, f"Successfully processed {input_file} into {final_output}\n")

            # In interactive mode, prompt user to continue
            if interactive:
                choice = input("Press Enter to continue or 'q' to quit...")
                if choice.lower() == "q":
                    print_color(YELLOW, "Exiting as per user request.")
                    sys.exit(1 if failed else 0)
                os.system("clear")

        # Only loop if truly interactive (no args given); otherwise exit
        if not interactive:
            break

    if damaged_count > 0:
        print_color(YELLOW, f"Copies saved with damaged frames: {damaged_count}")
    if failed:
        print_color(RED, "Processing finished with errors.")
        sys.exit(1)
    print_color(GREEN, "Processing completed.")


if __name__ == "__main__":
    main()
