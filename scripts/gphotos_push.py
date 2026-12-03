#!/usr/bin/env python3
"""
gphotos_push.py - one-way upload of JPGs from local folders to Google Photos via rclone.

* Upload only (never downloads or deletes anything).
* Walks each configured source folder recursively (all subfolders included).
* Each source folder becomes ONE flat Google Photos album (e.g. "Analog", "Digital"),
  or no album at all with --library-only.
* Remembers what it already uploaded in a local state file, so re-runs only push new files.

Usage:
  ./gphotos_push.py --dry-run                     # show what would be uploaded
  ./gphotos_push.py                               # upload everything not yet uploaded
  ./gphotos_push.py --days 30                     # only files added/modified in the last 30 days
  ./gphotos_push.py --mark-done-before 2026-08-01 # one-time: mark older files as already uploaded
  ./gphotos_push.py --library-only                # upload without putting photos into albums
"""

import argparse
import datetime as dt
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# ---------------------------------------------------------------- CONFIG ----
# Album name  ->  local folder (all subfolders are included).
# iCloud Drive lives in: ~/Library/Mobile Documents/com~apple~CloudDocs/
ICLOUD = Path.home() / "Library/Mobile Documents/com~apple~CloudDocs"
SOURCES = {
    "Analog":  ICLOUD / "Photos/Analog",
    "Digital": ICLOUD / "Photos/Digital",
}

REMOTE = "gphotos:"                      # rclone remote name from `rclone config`
EXTENSIONS = {".jpg", ".jpeg"}           # case-insensitive
STATE_FILE = Path.home() / ".gphotos_push/uploaded.tsv"
LOG_FILE = Path.home() / ".gphotos_push/rclone.log"
RCLONE = "rclone"                        # or full path, e.g. /opt/homebrew/bin/rclone
# ----------------------------------------------------------------------------

SF_DATALESS = 0x40000000  # macOS flag: iCloud file not downloaded locally


def added_time(st):
    """When the file most likely appeared/changed: newest of modification and creation time."""
    birth = getattr(st, "st_birthtime", 0) or 0
    return max(st.st_mtime, birth)


def load_state():
    done = set()
    if STATE_FILE.exists():
        with STATE_FILE.open(encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 3:
                    done.add((parts[0], parts[1], parts[2]))
    return done


def append_state(rows):
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    with STATE_FILE.open("a", encoding="utf-8") as f:
        for album, rel, size in rows:
            f.write(f"{album}\t{rel}\t{size}\n")


def scan(album, root, done, newer_than=None, older_than=None, mtime_only=False):
    """Yield (dir, filename, relpath, size) for candidate files. Also returns dataless list."""
    found, dataless = [], []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
        for name in sorted(filenames):
            if name.startswith("."):
                continue
            if Path(name).suffix.lower() not in EXTENSIONS:
                continue
            full = Path(dirpath) / name
            try:
                st = full.stat()
            except OSError:
                continue
            rel = str(full.relative_to(root))
            key = (album, rel, str(st.st_size))
            if key in done:
                continue
            t = st.st_mtime if mtime_only else added_time(st)
            if newer_than is not None and t < newer_than:
                continue
            if older_than is not None and t >= older_than:
                continue
            if getattr(st, "st_flags", 0) & SF_DATALESS:
                dataless.append(full)
                continue
            found.append((Path(dirpath), name, rel, st.st_size))
    return found, dataless


def upload_dir(src_dir, names, dest, dry_run):
    """Upload the given files from one directory into dest in a single rclone call."""
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".txt", encoding="utf-8") as tf:
        for n in names:
            tf.write(n + "\n")
        list_path = tf.name
    cmd = [
        RCLONE, "copy", str(src_dir), dest,
        "--files-from-raw", list_path,
        "--no-check-dest",          # Google Photos can't compare by size/time; we track state ourselves
        "--transfers", "4",
        "--retries", "3",
        "--low-level-retries", "10",
        "--stats-one-line", "--stats", "30s",
        "--log-file", str(LOG_FILE), "--log-level", "INFO",
    ]
    if dry_run:
        cmd.append("--dry-run")
    try:
        return subprocess.run(cmd).returncode == 0
    finally:
        os.unlink(list_path)


def main():
    ap = argparse.ArgumentParser(description="One-way JPG upload to Google Photos via rclone")
    ap.add_argument("--days", type=int, help="only files added/modified in the last N days")
    ap.add_argument("--dry-run", action="store_true", help="show what would happen, upload nothing")
    ap.add_argument("--library-only", action="store_true", help="don't put photos into albums")
    ap.add_argument("--mark-done-before", metavar="YYYY-MM-DD",
                    help="record files older than this date as already uploaded (no upload) and exit")
    args = ap.parse_args()

    missing = [str(p) for p in SOURCES.values() if not Path(p).is_dir()]
    if missing:
        sys.exit("Source folder(s) not found:\n  " + "\n  ".join(missing))

    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    done = load_state()

    # --- one-time baseline -------------------------------------------------
    if args.mark_done_before:
        cutoff = dt.datetime.strptime(args.mark_done_before, "%Y-%m-%d").timestamp()
        total = 0
        for album, root in SOURCES.items():
            # baseline uses modification time only: iCloud may reset creation time when syncing
            found, dataless = scan(album, Path(root), done, older_than=cutoff, mtime_only=True)
            rows = [(album, rel, str(size)) for _, _, rel, size in found]
            # dataless (cloud-only) files are old too - mark them, we know their size from stat
            for p in dataless:
                rows.append((album, str(p.relative_to(root)), str(p.stat().st_size)))
            if not args.dry_run:
                append_state(rows)
            print(f"{album}: {len(rows)} files marked as already uploaded")
            total += len(rows)
        print(f"Done. {total} files {'would be ' if args.dry_run else ''}marked.")
        return

    # --- normal upload run -------------------------------------------------
    newer_than = time.time() - args.days * 86400 if args.days else None
    grand_ok = grand_fail = 0
    all_dataless = []

    for album, root in SOURCES.items():
        root = Path(root)
        found, dataless = scan(album, root, done, newer_than=newer_than)
        all_dataless += dataless
        if not found:
            print(f"{album}: nothing new")
            continue
        print(f"{album}: {len(found)} new file(s)")
        dest = f"{REMOTE}upload" if args.library_only else f"{REMOTE}album/{album}"

        # group by directory -> one rclone call per folder, all into the same flat album
        groups = {}
        for d, name, rel, size in found:
            groups.setdefault(d, []).append((name, rel, size))

        for d, items in groups.items():
            names = [n for n, _, _ in items]
            print(f"  {d.relative_to(root) if d != root else '.'}: {len(names)} file(s)")
            if upload_dir(d, names, dest, args.dry_run):
                if not args.dry_run:
                    append_state([(album, rel, str(size)) for _, rel, size in items])
                grand_ok += len(items)
            else:
                print(f"  !! upload failed for {d} - will retry next run (see {LOG_FILE})")
                grand_fail += len(items)

    if all_dataless:
        print(f"\n{len(all_dataless)} file(s) are iCloud placeholders (not downloaded). "
              "Requesting download; they'll go up on the next run.")
        if not args.dry_run:
            for p in all_dataless:
                subprocess.run(["brctl", "download", str(p)], stderr=subprocess.DEVNULL)

    verb = "would upload" if args.dry_run else "uploaded"
    print(f"\nSummary: {grand_ok} {verb}, {grand_fail} failed, {len(all_dataless)} waiting for iCloud.")
    sys.exit(1 if grand_fail else 0)


if __name__ == "__main__":
    main()
