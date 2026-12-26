#!/usr/bin/env python3
"""Verify an existing production app without rebuilding or launching it."""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import stat

ROOT = Path(__file__).resolve().parents[1]
ARCHES = {"arm64", "x86_64"}

# Paths emitted by build-app.sh and codesign. No links or extra files are
# needed in this bundle, including after a fresh signature has been applied.
APP_LAYOUT = {
    "Contents": "directory",
    "Contents/Info.plist": "file",
    "Contents/MacOS": "directory",
    "Contents/MacOS/GPTTouchBarHUD": "file",
    "Contents/Helpers": "directory",
    "Contents/Helpers/HookEmitter": "file",
    "Contents/Resources": "directory",
    "Contents/Resources/AppIcon.icns": "file",
    "Contents/Resources/ThirdPartyNotices.txt": "file",
    "Contents/Resources/gpt-touchbar-hud-launcher.sh": "file",
    "Contents/Resources/install-update.sh": "file",
    "Contents/_CodeSignature": "directory",
    "Contents/_CodeSignature/CodeResources": "file",
}


def verify_layout(root, expected, links=None):
    """Check every path and type without following links or opening files."""
    root = Path(root)
    require(stat.S_ISDIR(root.lstat().st_mode), "Expected a real directory")
    links = links or {}
    found = set()
    pending = [(root, "")]
    while pending:
        directory, prefix = pending.pop()
        with os.scandir(directory) as entries:
            for entry in entries:
                relative = f"{prefix}/{entry.name}" if prefix else entry.name
                require(relative in expected, "Unexpected path in package layout")
                mode = entry.stat(follow_symlinks=False).st_mode
                kind = expected[relative]
                valid = ((kind == "directory" and stat.S_ISDIR(mode)) or
                         (kind == "file" and stat.S_ISREG(mode)) or
                         (kind == "link" and stat.S_ISLNK(mode)))
                require(valid, "Unexpected path type in package layout")
                if kind == "link":
                    require(os.readlink(entry.path) == links[relative],
                            "Unexpected link target in package layout")
                elif kind == "directory":
                    pending.append((Path(entry.path), relative))
                found.add(relative)
    require(found == set(expected), "Missing required path in package layout")


def verify_app_layout(app):
    verify_layout(app, APP_LAYOUT)


def verify_volume_layout(volume):
    app_name = "GPT TouchBar HUD.app"
    expected = {app_name: "directory", "Applications": "link",
                "首次打开助手.command": "file", "首次打开说明.txt": "file"}
    expected.update({f"{app_name}/{path}": kind for path, kind in APP_LAYOUT.items()})
    verify_layout(volume, expected, {"Applications": "/Applications"})


def require(condition, message):
    if not condition:
        raise ValueError(message)


def command(*arguments):
    result = subprocess.run(arguments, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return result.stdout.decode("utf-8", "replace")


def verify_app(app, source, arches):
    app, source = Path(app), Path(source)
    require(app.is_dir() and not app.is_symlink(), f"Missing production app: {app}")
    verify_app_layout(app)
    require(arches and len(set(arches)) == len(arches) and set(arches) <= ARCHES,
            "Expected one or both native architectures: arm64, x86_64")
    expected = plistlib.loads((source / "Resources/Info.plist").read_bytes())
    actual = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    for key in ("CFBundleIdentifier", "CFBundleExecutable", "CFBundleName", "CFBundleDisplayName",
                "CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"):
        require(key in expected and key in actual and str(actual[key]) == str(expected[key]),
                f"App metadata differs from this source: {key}")
    require(expected["CFBundleIdentifier"] == "io.github.zz-zed.GPTTouchBarHUD"
            and expected["CFBundleExecutable"] == "GPTTouchBarHUD",
            "Installed app identity changed")
    require(expected["LSMinimumSystemVersion"] == "11.0", "Minimum macOS must remain 11.0")
    source_digest = command(sys.executable, str(source / "scripts/diagnostic-source-identity.py"), "--digest").strip()
    require(actual.get("HUDSourceSHA256") == source_digest, "App was built from different source inputs")
    binaries = (app / "Contents/MacOS/GPTTouchBarHUD", app / "Contents/Helpers/HookEmitter")
    for binary in binaries:
        require(binary.is_file() and os.access(binary, os.X_OK), f"Missing executable: {binary.name}")
        actual_arches = command("lipo", "-archs", str(binary)).split()
        require(len(actual_arches) == len(arches) and set(actual_arches) == set(arches),
                f"Binary architecture mismatch: {binary.name}")
        for arch in arches:
            output = command("xcrun", "vtool", "-show-build", "-arch", arch, str(binary))
            require(re.search(r"\bminos\s+11\.0(?:\.0)?\b", output),
                    f"Mach-O minimum macOS differs from 11.0: {binary.name} ({arch})")
    command("codesign", "--verify", "--all-architectures", "--strict", str(binaries[1]))
    command("codesign", "--verify", "--deep", "--strict", str(app))
    signature = subprocess.run(
        ["codesign", "-dvvv", str(binaries[1])], check=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE).stderr.decode("utf-8", "replace")
    require("Identifier=com.gpt-touchbar-hud.hook-emitter" in signature,
            "HookEmitter signing identity changed")
    return {"app": str(app), "architectures": arches,
            "version": actual["CFBundleShortVersionString"], "build": str(actual["CFBundleVersion"]),
            "minimumSystem": "11.0", "sourceDigest": source_digest, "passed": True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=os.environ.get("HUD_APP_DIR", ROOT / "build/GPT TouchBar HUD.app"))
    parser.add_argument("--source", type=Path, default=ROOT)
    parser.add_argument("--arch", action="append", choices=sorted(ARCHES))
    parser.add_argument("--output", type=Path)
    parser.add_argument("--volume-layout", type=Path,
                        help="Check only a staging directory or mounted DMG layout")
    args = parser.parse_args()
    if args.volume_layout is not None:
        verify_volume_layout(args.volume_layout)
        print("PASS: package volume layout")
        return
    arches = args.arch or os.environ.get("HUD_BUILD_ARCHS", platform.machine()).split()
    report = verify_app(args.app, args.source, arches)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    print("PASS: production app identity, source, signatures, architectures and macOS 11 minimum")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"App verification failed: {error}") from error
