"""Verify local patch groups with throwaway Git indexes. No source files are modified."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

BASE = "c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15"
EVIDENCE = Path(__file__).resolve().parent.parent
ROOT = EVIDENCE.parent.parent


def git(*args, env=None):
    return subprocess.check_output(
        ["git", "--no-pager", *args], env=env, cwd=ROOT, text=True
    ).strip()


def read_groups():
    groups = {}
    seen = set()
    for line in (EVIDENCE / "series.txt").read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        name, *ids = line.split()
        if name in groups or name == "combined" or not ids:
            raise ValueError(f"Duplicate, reserved or empty group {name}")
        for case in ids:
            patch = (EVIDENCE / f"{case}.patch").resolve()
            if case in seen or not patch.is_file() or EVIDENCE not in patch.parents:
                raise ValueError(f"Repeated, missing or misplaced patch {case}")
            seen.add(case)
        groups[name] = ids
    if not groups:
        raise ValueError("No groups in series.txt")
    return groups


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    options = parser.add_mutually_exclusive_group()
    options.add_argument("--compare", action="store_true",
                         help="also check tracked files against the combined result")
    options.add_argument("--patch", metavar="GROUP",
                         help="print one consolidated diff for a group or 'combined'")
    args = parser.parse_args()
    if not (ROOT / ".test-mode").is_file():
        parser.error("Start in a test checkout")
    if Path(git("rev-parse", "--show-toplevel")).resolve() != ROOT:
        parser.error("Git points to a different checkout")
    if git("rev-parse", "HEAD") != BASE:
        parser.error(f"Use a disposable copy of {BASE}")
    groups = read_groups()
    groups["combined"] = [case for ids in groups.values() for case in ids]
    if args.patch is not None and args.patch not in groups:
        parser.error("Choose a group from " + ", ".join(groups))
    objects = git("rev-parse", "--path-format=absolute", "--git-path", "objects")
    with tempfile.TemporaryDirectory(prefix="ots-series-") as scratch:
        temp = Path(scratch)
        (temp / "objects").mkdir()
        env = dict(os.environ, GIT_OBJECT_DIRECTORY=str(temp / "objects"),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=objects)
        selected = [(args.patch, groups[args.patch])] if args.patch else groups.items()
        for number, (name, ids) in enumerate(selected):
            # Each group starts at develop, independent of the preceding group.
            env["GIT_INDEX_FILE"] = str(temp / f"index-{number}")
            git("read-tree", BASE, env=env)
            for case in ids:
                git("apply", "--cached", "--whitespace=error-all",
                    str(EVIDENCE / f"{case}.patch"), env=env)
            git("diff", "--cached", "--check", BASE, env=env)
            tree = git("write-tree", env=env)
            if args.patch:
                patch = subprocess.check_output(
                    ["git", "--no-pager", "diff", "--no-ext-diff", "--no-textconv",
                     "--src-prefix=a/", "--dst-prefix=b/", "--no-color", "--cached",
                     "--binary", BASE],
                    env=env, cwd=ROOT,
                )
                # Check the exported diff independently before writing stdout.
                replay = dict(env, GIT_INDEX_FILE=str(temp / "roundtrip"))
                git("read-tree", BASE, env=replay)
                subprocess.run(
                    ["git", "--no-pager", "apply", "--cached", "--whitespace=error-all", "-"],
                    env=replay, cwd=ROOT, input=patch, check=True,
                )
                if git("write-tree", env=replay) != tree:
                    raise SystemExit(f"Export differs from group {name}")
                sys.stdout.buffer.write(patch)
                return
            files = git("diff", "--cached", "--name-only", BASE, env=env).splitlines()
            print(f"{name:14} patches {len(ids):2}  files {len(files):2}  {tree}", flush=True)
        if args.compare:
            # The temporary index contains the full tree, including new files.
            different = git("diff", "--name-only", env=env)
            if different:
                raise SystemExit(f"Different tracked files\n{different}")
            print("Working files at the combined tree's paths match. Other paths and the caller's index were not compared.")


if __name__ == "__main__":
    main()
