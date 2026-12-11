#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
python3 tools/check-native-host.py --architecture arm64 --major 27 > /dev/null
tools_dir="${KATALOG_DMG_BUILD_DIR:-/private/tmp/katalog-dmg-tools}"
require_supported_python() {
    "$1" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else "DMG tooling requires Python 3.10 or later. Set KATALOG_DMG_PYTHON and use a new KATALOG_DMG_BUILD_DIR.")'
}
if [[ ! -x "$tools_dir/bin/python3" ]]; then
    dmg_python="${KATALOG_DMG_PYTHON:-python3}"
    require_supported_python "$dmg_python"
    "$dmg_python" -m venv "$tools_dir"
fi
require_supported_python "$tools_dir/bin/python3"
"$tools_dir/bin/python3" -m pip install --disable-pip-version-check --require-hashes -r requirements-dmg-build.txt
app_path="${KATALOG_APP_PATH:-}"
if [[ -z "$app_path" ]]; then
    app_path="$(cat "${KATALOG_DIST_DIR:-$project_dir/dist}/LOCAL-APP-PATH.txt")"
fi
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app_path/Contents/Info.plist")"
target_arch="$(/usr/libexec/PlistBuddy -c 'Print KatalogArchitecture' "$app_path/Contents/Info.plist")"
case "$target_arch" in arm64) ;; *) printf 'Architecture du bundle invalide.\n' >&2; exit 1 ;; esac
if [[ "${KATALOG_ARCH:-$target_arch}" != "$target_arch" ]]; then
    printf 'KATALOG_ARCH ne correspond pas à l’app à empaqueter.\n' >&2
    exit 1
fi
prefix='KataLog'
if [[ "$(/usr/libexec/PlistBuddy -c 'Print KataLogUIReviewPreview' "$app_path/Contents/Info.plist" 2>/dev/null || true)" == true ]]; then
    prefix='KataLog-Preview'
fi
output_path="${KATALOG_DMG_PATH:-${KATALOG_DIST_DIR:-$project_dir/dist}/$prefix-$version-macOS-$target_arch.dmg}"
args=(--app "$app_path" --output "$output_path" --identity "${KATALOG_SIGN_IDENTITY:--}")
if [[ -n "${KATALOG_NOTARY_PROFILE:-}" ]]; then
    args+=(--notary-profile "$KATALOG_NOTARY_PROFILE")
fi
if [[ "${KATALOG_DMG_SKIP_RUNTIME:-0}" != 0 ]]; then
    printf 'Une qualification native macOS 27 arm64 est requise pour le DMG.\n' >&2
    exit 1
fi
"$tools_dir/bin/python3" tools/build-dmg.py "${args[@]}"
