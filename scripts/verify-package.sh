#!/usr/bin/env bash
# Validate the already-built native DMG, including representative old updaters.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
ARCH="$(uname -m)"
DMG=""
CHECKSUMS=""
OUTPUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch|--dmg|--checksums|--output)
            [[ $# -ge 2 ]] || { echo "Missing value for $1" >&2; exit 2; }
            case "$1" in
                --arch) ARCH="$2" ;;
                --dmg) DMG="$2" ;;
                --checksums) CHECKSUMS="$2" ;;
                --output) OUTPUT="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            echo "Usage: verify-package.sh [--arch arm64|x86_64] [--dmg PATH] [--checksums PATH] [--output NEW_DIRECTORY]"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ "$(uname -s)" == Darwin && "$(uname -m)" == "$ARCH" ]] || {
    echo 'Package verification requires macOS on the package native architecture.' >&2
    exit 1
}
[[ "$ARCH" == arm64 || "$ARCH" == x86_64 ]] || { echo 'Unsupported architecture.' >&2; exit 1; }
VERSION="$(python3 -c 'import plistlib; print(plistlib.load(open("Resources/Info.plist", "rb"))["CFBundleShortVersionString"])')"
DMG="${DMG:-${HUD_DIST_DIR:-$ROOT_DIR/dist}/GPT-TouchBar-HUD-$VERSION-$ARCH.dmg}"
CHECKSUMS="${CHECKSUMS:-$(dirname "$DMG")/SHA256SUMS.txt}"
[[ -f "$DMG" && -f "$CHECKSUMS" ]] || { echo 'Existing DMG and SHA256SUMS.txt are required; nothing will be rebuilt.' >&2; exit 1; }
DMG="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve(strict=True))' "$DMG")"
CHECKSUMS="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve(strict=True))' "$CHECKSUMS")"
if [[ -n "$OUTPUT" ]]; then
    [[ ! -e "$OUTPUT" ]] || { echo 'Verification output must be a new directory.' >&2; exit 1; }
    OUTPUT="$(python3 "$ROOT_DIR/scripts/private_work.py" package-verification --output "$OUTPUT")"
    mkdir -m 700 -p "$OUTPUT"
else
    OUTPUT="$(python3 "$ROOT_DIR/scripts/private_work.py" package-verification)"
fi
OUTPUT="$(cd "$OUTPUT" && pwd)"
printf 'Private verification output: %s\n' "$OUTPUT"

python3 scripts/check-update-compatibility.py --verify-package --dmg "$DMG" --arch "$ARCH" \
    --checksums "$CHECKSUMS" --output "$OUTPUT"
printf 'PASS: existing native DMG and representative upgrade/rollback; evidence: %s\n' "$OUTPUT"
