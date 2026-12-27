#!/bin/sh
# Installs the latest RadianTweaks release. Run it again any time to repair it.
#   curl -fsSL https://raw.githubusercontent.com/acsandmann/RadianTweaks/main/get.sh | sh
# To build it yourself instead, use install.sh.
set -eu
die() { echo "$1" >&2; exit 1; }

# In a function, so that nothing runs if only part of this arrives.
main() {
    releases=https://github.com/acsandmann/RadianTweaks/releases
    [ -z "${RADIANPATCH_HOME:-}" ] || releases=${RADIANPATCH_RELEASES:-$releases}  # for tests

    [ "$(id -u)" -ne 0 ] || die "Don't use sudo. RadianTweaks installs into your own account."
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] || die "RadianTweaks needs a Mac with Apple silicon."
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ] || die "RadianTweaks needs macOS 27 or later. Update it in System Settings > General > Software Update."
    [ -d "${RADIANPATCH_APP:-/Applications/Radian.app}" ] || [ -d "$HOME/Applications/Radian.app" ] ||
        die "Radian isn't in your Applications folder. Get it from https://radian.to and open it once, then try again."

    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' INT TERM HUP
    curl -fsSL --max-time 30 "$releases/latest/download/release.json" -o "$work/release.json" || die "Can't reach GitHub, where RadianTweaks is. Check your internet connection, then try again."
    tag=$(plutil -extract tag raw -o - "$work/release.json") && digest=$(plutil -extract digest raw -o - "$work/release.json") || die "The latest release can't be read. Try again later."
    echo "$tag" | grep -Eqx 'v[0-9]+(\.[0-9]+)*' || die "The latest release can't be read. Try again later."

    echo "This adds RadianTweaks $tag to Radian. Radian closes and opens again."
    # The script itself comes in where the keyboard would.
    if [ -t 1 ] && (: </dev/tty) 2>/dev/null; then
        printf "Press Return to continue, or Control-C to stop. "
        read -r _ </dev/tty || exit 1
    fi

    echo "Downloading..."
    curl -fL --progress-bar "$releases/download/$tag/RadianTweaks.zip" -o "$work/RadianTweaks.zip" || die "The download stopped. Try again."
    [ "$(shasum -a 256 "$work/RadianTweaks.zip" | cut -d' ' -f1)" = "$digest" ] || die "The download is damaged. Try again."
    ditto -x -k "$work/RadianTweaks.zip" "$work/release"
    plutil -convert xml1 -o "$work/release/release.plist" "$work/release.json"
    "$work/release/radianpatch" setup "$work/release"
}

main
