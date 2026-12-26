#!/usr/bin/env python3
"""Keep local working reports outside the source checkout."""

import argparse
import os
from pathlib import Path
import re
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def external_output_path(value, root=ROOT):
    """Resolve links before rejecting checkout paths and their parent directories."""
    path, root = Path(value).expanduser().resolve(), Path(root).resolve()
    if path == root or root in path.parents or path in root.parents:
        raise ValueError("Working output must be outside the source checkout and its parents")
    if path.exists() and not path.is_dir():
        raise ValueError("Working output must be a directory")
    return path


def new_work_directory(label, root=ROOT):
    root = Path(root).resolve()
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,47}", label):
        raise ValueError("Invalid working output label")
    parent = Path(os.environ.get("HUD_WORK_ROOT") or os.environ.get("RUNNER_TEMP")
                  or tempfile.gettempdir()).expanduser().resolve()
    # The temporary root may be an ancestor of the checkout; only the newly
    # created, private child is an output directory. Never change parent modes.
    if parent == root or root in parent.parents:
        raise ValueError("Working output root must be outside the source checkout")
    parent.mkdir(parents=True, exist_ok=True)
    path = Path(tempfile.mkdtemp(prefix="gpt-hud-" + label + "-", dir=parent))
    try:
        return external_output_path(path, root)
    except ValueError:
        path.rmdir()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("label")
    parser.add_argument("--output", type=Path, help="Validate an explicit external directory")
    args = parser.parse_args()
    print(external_output_path(args.output) if args.output else new_work_directory(args.label))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError):
        print("Private working output unavailable; choose a directory outside the source checkout.",
              file=sys.stderr)
        raise SystemExit(1)
