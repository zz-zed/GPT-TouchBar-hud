#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
umask 077

usage() {
    echo 'Usage: bash Marketing/capture-readme-menu.sh [capture | promote <review-directory>]' >&2
    exit 2
}

case "${1:-capture}" in
    capture) [[ $# -le 1 ]] || usage ;;
    promote)
        [[ $# -eq 2 ]] || usage
        exec python3 Marketing/readme-menu-artwork.py promote "$2"
        ;;
    *) usage ;;
esac

artwork_root="${HUD_WORK_ROOT:-$HOME/Library/Application Support/GPT HUD Private Artwork}"
review_dir="$(HUD_WORK_ROOT="$artwork_root" python3 scripts/private_work.py readme-menu)"
capture="$review_dir/ReadmeMenuCapture"
trap 'rm -f "$capture"' EXIT
printf 'Artwork review directory: %s\n' "$review_dir"

source scripts/hook-core-build.sh
source scripts/reset-news-core-build.sh
source scripts/swift-module-cache.sh
sources=()
for source in Sources/*.swift; do
    [[ "$source" == Sources/main.swift ]] || sources+=("$source")
done
swiftc -whole-module-optimization "${HOOK_CORE_SWIFT_FLAGS[@]}" "${RESET_NEWS_CORE_SWIFT_FLAGS[@]}" \
    -module-cache-path "$(swift_module_cache_path)" "${sources[@]}" \
    Marketing/ReadmeMenuCapture.swift -o "$capture"
"$capture" "$review_dir/original.png"
python3 Marketing/readme-menu-artwork.py prepare "$review_dir"
