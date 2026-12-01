#!/usr/bin/env python3
# Batch-optimize JPEG, PNG and TIFF images with ImageMagick 7 (Python 3.9+).
# Resize to fit 8000x6000, correct orientation and optionally retain metadata.
# JPEG uses lossy enhancement/compression; animated PNG and multipage inputs are skipped.
# Originals are retained unless --overwrite is set. Use --backup for safety.
# Example: ./optimize_jpg.py -d ./photos -r -q 90 --dry-run
# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/imagemagick/optimize_jpg.py

import argparse
import concurrent.futures as futures
import logging
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter
from pathlib import Path

CPU_COUNT = getattr(os, 'process_cpu_count', os.cpu_count)() or 1
if hasattr(os, 'sched_getaffinity'):
    CPU_COUNT = len(os.sched_getaffinity(0)) or CPU_COUNT
DEFAULT_THREADS = min(CPU_COUNT, 4)
MAX_WIDTH, MAX_HEIGHT = 8000, 6000
FORMATS = {'.jpg': 'jpeg', '.jpeg': 'jpeg', '.png': 'png',
           '.tif': 'tiff', '.tiff': 'tiff'}
JPEG_OPTIONS = [
    '-unsharp', '0.25x0.08+8.3+0.045',
    '-dither', 'None', '-posterize', '136',
    '-auto-level', '-enhance', '-interlace', 'none',
    '-colorspace', 'sRGB',
]


class HelpParser(argparse.ArgumentParser):
    def format_help(self):
        text = super().format_help()
        if (not sys.stdout.isatty() or 'NO_COLOR' in os.environ
                or os.environ.get('TERM', '') in ('', 'dumb')
                or os.name == 'nt'):
            return text
        text = re.sub(r'(?m)^(usage:|[^\s\n][^\n]*:$)',
                      lambda m: f'\033[1;36m{m[0]}\033[0m', text)
        return re.sub(r'(?m)^([ \t]+)(-\S+[^\n]*?)(?= {2,}|$)',
                      lambda m: f'{m[1]}\033[32m{m[2]}\033[0m', text)


def parse_arguments():
    options = {'color': False} if sys.version_info >= (3, 14) else {}
    parser = HelpParser(
        description='Batch-optimize images with ImageMagick 7. '
                    'Images are resized only when they exceed 8000x6000.',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            'Examples:\n'
            '  %(prog)s -d ./photos -q 90\n'
            '  %(prog)s -d ./photos -o -n -b\n'
            '  %(prog)s -d ./photos -r -f png -t 4\n'
            '  %(prog)s -d ./photos -o -n --dry-run\n\n'
            'Unrelated outputs and existing backups are never clobbered. JPEG is lossy\n'
            'and cannot retain transparency. Multipage files and APNG are skipped.'
        ), **options,
    )
    source = parser.add_argument_group('Input and output')
    source.add_argument('-d', '--dir', type=Path, default=Path.cwd(), metavar='DIR',
                        help='Image directory (default: current directory).')
    source.add_argument('-r', '--recursive', action='store_true',
                        help='Include subdirectories.')
    source.add_argument('-f', '--format', choices=('jpg', 'png', 'tiff'), default='jpg',
                        help='Output format (default: jpg).')
    source.add_argument('-n', '--no-append-text', action='store_true',
                        help='Omit the -IM filename suffix; same-path output requires -o.')
    source.add_argument('-o', '--overwrite', action='store_true',
                        help='Replace the source, or remove it after publishing a new output.')
    source.add_argument('-b', '--backup', action='store_true',
                        help='Save an independent .bak.<ext> copy before publishing the output.')
    processing = parser.add_argument_group('Image processing')
    processing.add_argument('-q', '--quality', type=int, default=82, metavar='1-100',
                            help='JPEG quality or PNG/TIFF compression setting (default: 82).')
    processing.add_argument('-m', '--preserve-metadata', action='store_true',
                            help='Retain compatible metadata and profiles where the output format permits.')
    processing.add_argument('-t', '--threads', type=int, default=DEFAULT_THREADS, metavar='N',
                            help=f'Parallel images (default: {DEFAULT_THREADS}; max: {CPU_COUNT}).')
    reporting = parser.add_argument_group('Reporting')
    reporting.add_argument('-v', '--verbose', action='store_true', help='Show detailed diagnostics.')
    reporting.add_argument('-l', '--logfile', action='store_true',
                           help='Also log to image_processing.log in the current directory.')
    reporting.add_argument('--dry-run', action='store_true',
                           help='Preview filenames and conflicts without decoding or writing files.')
    args = parser.parse_args()
    if not 1 <= args.quality <= 100:
        parser.error('--quality must be between 1 and 100')
    if args.threads < 1:
        parser.error('--threads must be at least 1')
    if not args.dir.is_dir():
        parser.error(f'directory does not exist: {args.dir}')
    args.dir = args.dir.resolve()
    return args


def setup_logging(args):
    handlers = [logging.StreamHandler()]
    if args.logfile and not args.dry_run:
        handlers.append(logging.FileHandler('image_processing.log', encoding='utf-8'))
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format='%(message)s', handlers=handlers)


def collect_image_files(directory, recursive):
    entries = directory.rglob('*') if recursive else directory.iterdir()
    return sorted(p for p in entries if p.suffix.lower() in FORMATS
                  and not p.stem.lower().endswith(('-im', '.bak'))
                  and not p.is_symlink() and p.is_file())


def output_path(infile, args):
    suffix = '' if args.no_append_text else '-IM'
    return infile.with_name(f'{infile.stem}{suffix}.{args.format}')


def backup_path(infile):
    return infile.with_suffix(f'.bak{infile.suffix}')


def exists(path):
    return path.exists() or path.is_symlink()  # Includes dangling symlinks.


def plan_jobs(files, args):
    destinations = Counter(output_path(p, args) for p in files)
    for infile in files:
        outfile = output_path(infile, args)
        reason = None
        if destinations[outfile] > 1:
            reason = f'multiple inputs target {outfile.name}'
        elif outfile == infile and not args.overwrite:
            reason = 'same-path output requires --overwrite'
        elif outfile != infile and exists(outfile):
            reason = f'output already exists: {outfile.name}'
        elif args.backup and exists(backup_path(infile)):
            reason = f'backup already exists: {backup_path(infile).name}'
        yield infile, outfile, reason


def format_bytes(size):
    sign = '-' if size < 0 else ''
    size = abs(size)
    for unit, precision in (('B', 0), ('KB', 1), ('MB', 1), ('GB', 2)):
        if size < 1024 or unit == 'GB':
            return f'{sign}{size:.{precision}f} {unit}'
        size /= 1024


def run_magick(command, source, env, output=subprocess.PIPE):
    source.seek(0)
    result = subprocess.run(command, stdin=source, stdout=output,
                            stderr=subprocess.PIPE, env=env)
    diagnostic = result.stderr.decode('utf-8', errors='replace').strip()
    if result.returncode:
        raise RuntimeError(diagnostic or f'ImageMagick exited with status {result.returncode}')
    if diagnostic:
        logging.debug('%s', diagnostic)
    return result.stdout


def is_animated_png(source):
    # APNG's animation-control chunk must precede the first image-data chunk.
    source.seek(0)
    if source.read(8) != b'\x89PNG\r\n\x1a\n':
        return False
    while True:
        header = source.read(8)
        if len(header) != 8 or header[4:] in (b'IDAT', b'IEND'):
            return False
        if header[4:] == b'acTL':
            return True
        source.seek(int.from_bytes(header[:4], 'big') + 4, os.SEEK_CUR)


def image_dimensions(magick, source, coder, env, full=False):
    data = run_magick([magick, 'identify', '-regard-warnings',
                       '+ping' if full else '-ping',
                       '-format', '%w %h\n', f'{coder}:-'], source, env)
    dimensions = [tuple(map(int, line.split())) for line in data.splitlines()]
    if not dimensions:
        raise RuntimeError('no image found')
    return dimensions


def conversion_command(magick, coder, args):
    # Read once, orient before stripping, and avoid a lossy resized intermediate.
    command = [magick, '-regard-warnings', f'{coder}:-', '-auto-orient',
               '-resize', f'{MAX_WIDTH}x{MAX_HEIGHT}>']
    if not args.preserve_metadata:
        command.append('-strip')
    if args.format == 'jpg':
        command += JPEG_OPTIONS + ['-sampling-factor', '2x2']
    else:
        command += ['-interlace', 'none']
    return command + ['-quality', str(args.quality), f'{args.format}:-']


def unchanged(infile, original):
    current = infile.lstat()
    if (current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns,
            current.st_ctime_ns) != (original.st_dev, original.st_ino,
                                     original.st_size, original.st_mtime_ns,
                                     original.st_ctime_ns):
        raise RuntimeError('source changed during processing; original retained')


def process_image(infile, outfile, args, magick, env, stop):
    if stop.is_set():
        return 'skipped', 'interrupted', 0
    coder = FORMATS[infile.suffix.lower()]
    with tempfile.TemporaryDirectory(prefix='.image-opt-', dir=infile.parent) as temp:
        staged = Path(temp) / 'output.tmp'
        staged_backup = Path(temp) / 'backup.tmp'
        with infile.open('rb', buffering=0) as source:
            original = os.fstat(source.fileno())
            unchanged(infile, original)
            if coder == 'png' and is_animated_png(source):
                return 'skipped', 'animated PNG', 0
            if len(image_dimensions(magick, source, coder, env)) != 1:
                return 'skipped', 'multipage or multi-image input', 0
            if stop.is_set():
                return 'skipped', 'interrupted', 0
            with staged.open('wb') as output:
                run_magick(conversion_command(magick, coder, args), source, env, output)
                if args.overwrite:
                    os.fsync(output.fileno())
            size = staged.stat().st_size
            if not size:
                raise RuntimeError('ImageMagick produced an empty output')
            if stop.is_set():
                return 'skipped', 'interrupted', 0
            if args.overwrite:
                # Fully decode destructive-mode output before risking the source.
                with staged.open('rb', buffering=0) as output:
                    dimensions = image_dimensions(magick, output, FORMATS['.' + args.format],
                                                  env, full=True)
                if len(dimensions) != 1 or not (0 < dimensions[0][0] <= MAX_WIDTH
                                                and 0 < dimensions[0][1] <= MAX_HEIGHT):
                    raise RuntimeError('output validation failed')
            if args.backup:
                source.seek(0)
                with staged_backup.open('wb') as backup:
                    shutil.copyfileobj(source, backup)
                    backup.flush()
                    os.fsync(backup.fileno())
                shutil.copystat(infile, staged_backup)
        # Never publish a partial file or clobber an unrelated output/backup.
        unchanged(infile, original)
        os.chmod(staged, stat.S_IMODE(original.st_mode) & 0o777)
        if stop.is_set():
            return 'skipped', 'interrupted', 0
        if args.backup:
            os.link(staged_backup, backup_path(infile))
        unchanged(infile, original)
        if stop.is_set():
            return 'skipped', 'interrupted', 0
        if outfile == infile:
            os.replace(staged, infile)
        else:
            os.link(staged, outfile)
            if args.overwrite and not stop.is_set():
                unchanged(infile, original)
                infile.unlink()
    saved = original.st_size - size
    difference = (f'{abs(saved) / original.st_size:.1%} '
                  f'{"smaller" if saved > 0 else "larger"}') if original.st_size else 'size changed'
    message = f'{outfile.relative_to(args.dir)}  [{format_bytes(original.st_size)} -> {format_bytes(size)}]'
    if saved:
        message += f' ({difference})'
    return 'processed', message, saved


def main():
    args = parse_arguments()
    try:
        setup_logging(args)
        files = collect_image_files(args.dir, args.recursive)
    except OSError as error:
        print(f'Error: {error}', file=sys.stderr)
        return 1
    if not files:
        logging.info('No image files found.')
        return 0

    magick = shutil.which('magick')
    if not magick and not args.dry_run:
        logging.error('ImageMagick 7 is required (magick not found in PATH).')
        return 1

    jobs = list(plan_jobs(files, args))
    ready = [(src, dst) for src, dst, reason in jobs if reason is None]
    workers = min(args.threads, CPU_COUNT, max(1, len(ready)))
    env = os.environ.copy()
    # Respect user/site resource settings; avoid multiplying all CPU cores by workers.
    env.setdefault('MAGICK_THREAD_LIMIT', str(max(1, CPU_COUNT // workers)))
    logging.info('Image Optimizer | %s | %s | quality %d | %d workers',
                 args.dir, args.format.upper(), args.quality, workers)
    logging.info('Images: %d | metadata: %s | overwrite: %s | backup: %s%s',
                 len(files), 'preserve' if args.preserve_metadata else 'strip',
                 'yes' if args.overwrite else 'no', 'yes' if args.backup else 'no',
                 ' | DRY RUN' if args.dry_run else '')

    started = time.monotonic()
    counts = Counter()
    bytes_saved = 0
    interactive = sys.stderr.isatty() and os.environ.get('TERM', '') not in ('', 'dumb')
    stop = threading.Event()

    def report(infile, status, message, saved=0):
        nonlocal bytes_saved
        counts[status] += 1
        bytes_saved += saved
        done = sum(counts.values())
        if interactive:
            sys.stderr.write('\r' + ' ' * 80 + '\r')
        level = logging.ERROR if status == 'failed' else logging.INFO
        if status != 'processed':
            message = f'{infile.relative_to(args.dir)}: {message}'
        logging.log(level, '  %s: %s', status.capitalize(), message)
        if interactive:
            filled = 24 * done // len(files)
            sys.stderr.write(f'\r  [{"=" * filled}{"-" * (24 - filled)}] '
                             f'{done}/{len(files)} ({done / len(files):.0%})')
            sys.stderr.flush()

    for infile, outfile, reason in jobs:
        if reason:
            report(infile, 'skipped', reason)
        elif args.dry_run:
            action = 'replace original' if infile == outfile else (
                'remove original after output' if args.overwrite else 'keep original')
            if args.backup:
                action += ', create backup'
            report(infile, 'planned', f'-> {outfile.relative_to(args.dir)} ({action})')

    interrupted = False
    if ready and not args.dry_run:
        with futures.ThreadPoolExecutor(max_workers=workers) as executor:
            pending = {}
            iterator = iter(ready)

            def submit_next():
                job = next(iterator, None)
                if job is not None:
                    infile, outfile = job
                    future = executor.submit(process_image, infile, outfile, args,
                                             magick, env, stop)
                    pending[future] = infile

            try:
                for _ in range(workers):
                    submit_next()
                while pending:
                    completed, _ = futures.wait(pending, return_when=futures.FIRST_COMPLETED)
                    for future in completed:
                        infile = pending.pop(future)
                        try:
                            result = future.result()
                        except Exception as error:
                            report(infile, 'failed', str(error))
                        else:
                            report(infile, *result)
                        submit_next()
            except KeyboardInterrupt:
                interrupted = True
                stop.set()
                for future in pending:
                    future.cancel()
                if interactive:
                    sys.stderr.write('\r' + ' ' * 80 + '\r')
                logging.warning('Interrupted; stopping after active conversions exit.')

    if interactive:
        sys.stderr.write('\r' + ' ' * 80 + '\r')
        sys.stderr.flush()
    if interrupted:
        logging.info('Batch interrupted; completed outputs may remain.')
        return 130
    logging.info('\nSummary | processed: %d | skipped: %d | failed: %d%s',
                 counts['processed'], counts['skipped'], counts['failed'],
                 f' | planned: {counts["planned"]}' if args.dry_run else '')
    logging.info('Net image size reduction: %s | elapsed: %.2fs',
                 format_bytes(bytes_saved), time.monotonic() - started)
    logging.info('Output: %s', args.dir)
    return 1 if counts['failed'] else 0


if __name__ == '__main__':
    sys.exit(main())
