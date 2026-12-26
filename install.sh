#!/bin/sh
# Installs the Blypso server on Linux, or updates it: Ubuntu, Debian, Red Hat, Rocky or AlmaLinux, x86-64.
#
#   curl -fsSL --proto '=https' --retry 3 https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.sh | sudo sh
#
# With your own settings:
#   curl -fsSL --proto '=https' --retry 3 https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.sh | sudo sh -s -- --address monitor.example.com
#
# What it does: downloads one archive, checks it against the SHA-256 written below, and
# sets up four services, each with an account of its own without rights, and the agent
# for this computer. It brings its own
# Python and PostgreSQL and leaves others on this computer alone. Run it again to update:
# your data stays, and if the new version doesn't work the old one comes back.
# To remove Blypso: sudo /opt/blypso/blypso uninstall
#
# Options:
#   --address NAME       name or IP address that other computers reach this one by (default: its own IP address)
#   --names A,B          more names or IP addresses for the certificates
#   --web-port N         port for browsers (default 8440)
#   --gateway-port N     port for agents (default 8443)
#   --no-firewall        don't open the two ports in firewalld or ufw
#   --no-agent           don't install the agent on this computer, or don't update it. An update never adds one
#   --base-url URL       download from a mirror (the checksum still applies)
set -eu

version='0.2.6'
sha256='611a2312739430a9212dcd29de825dfc5a5a2a12a2e2ef285f416e3dd6dbf82b'
base_url='https://github.com/Seafinai/blypso-install/releases/download/v0.2.6'
versions=/opt/blypso/versions

say() { printf '%s\n' "$*"; }
fail() { printf 'Blypso: %s\n' "$*" >&2; exit 1; }

cleanup() {
    code=$?
    trap - EXIT
    [ -z "${work:-}" ] || rm -rf "${work:?}"
    # What was unpacked and is not the version that runs now.
    if [ -n "${new:-}" ] && [ "$(readlink -f /opt/blypso/current 2>/dev/null)" != "$new" ]; then
        rm -rf "${new:?}"
        rmdir "$versions" /opt/blypso 2>/dev/null || true
    fi
    exit "$code"
}

fetch() {
    if command -v curl >/dev/null; then
        curl -fsSL --proto '=https,file' --retry 3 -o "$2" "$1"
    elif command -v wget >/dev/null; then
        wget -q -O "$2" "$1"
    else
        fail "needs curl or wget."
    fi
}

main() {
    address=no
    n=$#
    while [ "$n" -gt 0 ]; do        # everything but --base-url goes on to the setup
        case $1 in
            --address | --names | --web-port | --gateway-port | --base-url)
                [ "$n" -ge 2 ] || fail "$1 needs a value."
                [ "$1" != --address ] || address=yes
                if [ "$1" = --base-url ]; then base_url=$2; else set -- "$@" "$1" "$2"; fi
                shift 2
                n=$((n - 2))
                ;;
            --no-firewall | --no-agent) set -- "$@" "$1"; shift; n=$((n - 1)) ;;
            *) fail "unknown option $1. The options are at the top of this script." ;;
        esac
    done

    [ "$(uname -s)" = Linux ] || fail "this script is for Linux. On Windows use install.ps1."
    [ "$(id -u)" = 0 ] || fail "needs root. Put sudo in front of sh."
    case $(uname -m) in
        x86_64 | amd64) ;;
        *) fail "there is no server for this kind of processor ($(uname -m)), only for x86-64. Nothing was changed." ;;
    esac
    [ -d /run/systemd/system ] || fail "this system doesn't run systemd, which the server needs. Nothing was changed."
    [ "$address" = yes ] || ! grep -qi microsoft /proc/version ||
        fail "this is Linux inside Windows, whose address other computers can't reach. Use the Windows installer, or add --address."
    glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc 2\.\([0-9]*\).*/\1/p')
    [ "${glibc:-0}" -ge 28 ] || fail "this system is too old for the server: it needs glibc 2.28 or newer. Nothing was changed."
    for tool in tar gzip sha256sum useradd groupadd; do
        command -v "$tool" >/dev/null || fail "needs the program $tool."
    done
    free=$(df -Pk /opt | awk 'NR == 2 { print int($4 / 1024) }')
    [ "$free" -ge 1500 ] || fail "needs 1.5 GB of free space in /opt; there are $free MB. Nothing was changed."

    umask 022
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    work=$(mktemp -d)

    say "Downloading Blypso $version"
    archive=blypso-server-$version-linux-amd64.tar.gz
    fetch "$base_url/$archive" "$work/$archive" || fail "the download failed: $base_url/$archive"
    got=$(sha256sum "$work/$archive")
    [ "${got%% *}" = "$sha256" ] || fail "the download is not the file this script expects, so nothing was installed."

    # Beside the version that runs, which goes on until the new one is ready.
    folder=$versions/$version
    [ "$(readlink -f /opt/blypso/current 2>/dev/null)" != "$folder" ] || folder=$versions/$version-again
    mkdir -p "$versions"
    rm -rf "${folder:?}"        # of an install that was cut off
    mkdir "$folder"
    new=$folder
    tar -xzf "$work/$archive" -C "$folder" --no-same-owner
    rm -rf "${work:?}"

    "$folder/python/bin/python3" -I "$folder/setup/setup_server.py" install "$@" </dev/null
}

# On the last line, so that a download that was cut short runs nothing.
main "$@"
