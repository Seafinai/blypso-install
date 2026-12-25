#!/bin/sh
# Installs the Blypso agent on a Linux machine with systemd.
#
#   { echo 'set -- --server https://HOST:8443 --ca-sha256 FINGERPRINT --token TOKEN'; curl -fsSL --proto '=https' --retry 3 https://raw.githubusercontent.com/Seafinai/blypso-install/main/agent.sh; } | sudo sh
#
# Blypso shows the whole line, with your server's values, under Install agent. The
# settings go in as text, so the token is in no process list and in no sudo log.
# Without a token, the script asks for one. A machine that is already paired
# stays paired and doesn't use the token, so the line can run on many machines,
# and more than once.
#
# What it does: downloads one archive and checks it against the SHA-256 written
# below, makes two accounts without admin rights (one reads counters and
# the system's log, one renews the certificate and downloads updates), pairs
# with your server, and starts the service.
# Updates come from your server. A step of its own, without network, installs
# them only if Blypso's signature is right, and goes back if one doesn't work.
# To remove everything again: sudo /opt/blypso-agent/uninstall.sh
#
# Options:
#   --server URL         your Blypso server
#   --ca-sha256 HEX      fingerprint of that server's certificate authority
#   --token TOKEN        the pairing token
#   --token-file FILE    unattended install: read the token here, then delete it
#   --pair-again         pair again even if this machine is already paired
#   --no-update          never update by itself (--auto-update turns that on again)
#   --base-url URL       download from a mirror (the checksum still applies)
#   --archive FILE       take the archive from this file, as the server's installer does (the checksum still applies)
set -eu

version='0.2.5'
sha256_amd64='01edc9c999bd110d9d49423b69d963c16f658fc16c7b680748b9dfae3b66a3c8'
sha256_arm64='7a63e6766b752645dd1b8f79b48caa7b998fe6c059bfc797df10a5291f7374ae'
base_url='https://github.com/Seafinai/blypso-install/releases/download/v0.2.5'

app=/opt/blypso-agent
etc=/etc/blypso-agent
state=/var/lib/blypso-agent

say() { printf '%s\n' "$*"; }
fail() { printf 'Blypso agent: %s\n' "$*" >&2; exit 1; }
# The new helper, before it takes the old one's place.
helper_user() { runuser -u blypso-agent-renew -- "$app/bin/blypso-agent-helper.new" "$@"; }

cleanup() {
    code=$?
    trap - EXIT
    [ -z "${work:-}" ] || rm -rf "$work"
    rm -f "$app/bin/blypso-agent.new" "$app/bin/blypso-agent-helper.new" "$app/uninstall.sh.new"
    if [ "$code" != 0 ] && [ "${undo:-no}" = yes ]; then
        say "The install did not finish. Taking it out again."
        sh "$work_uninstall" >/dev/null 2>&1 || true
        rm -f "$work_uninstall"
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
    server='' fingerprint='' token='' token_file='' from_file='' pair_again=no updates=''
    while [ $# -gt 0 ]; do
        case $1 in
            --server | --ca-sha256 | --token | --token-file | --base-url | --archive)
                [ $# -ge 2 ] || fail "$1 needs a value."
                case $1 in
                    --server) server=$2 ;;
                    --ca-sha256) fingerprint=$2 ;;
                    --token) token=$2 ;;
                    --token-file) token_file=$2 ;;
                    --base-url) base_url=$2 ;;
                    --archive) from_file=$2 ;;
                esac
                shift 2
                ;;
            --pair-again) pair_again=yes; shift ;;
            --no-update) updates=no; shift ;;
            --auto-update) updates=yes; shift ;;
            *) fail "unknown option. Copy the whole command from Install agent in Blypso." ;;
        esac
    done

    [ "$(id -u)" = 0 ] || fail "needs root. Put sudo in front of sh."
    [ "$(uname -s)" = Linux ] || fail "this script is for Linux. Use install-agent.ps1 on Windows."
    [ -d /run/systemd/system ] || fail "this system doesn't run systemd, which the agent needs. Nothing was changed."
    systemd=$(systemctl --version | sed -n '1s/^systemd \([0-9]*\).*/\1/p')
    [ "${systemd:-0}" -ge 239 ] || fail "this system is too old: it has systemd ${systemd:-?}, and the agent needs 239 or newer. Nothing was changed."
    for tool in runuser useradd groupadd tar sha256sum; do
        command -v "$tool" >/dev/null || fail "needs the program $tool."
    done
    case $(uname -m) in
        x86_64 | amd64) arch=amd64 want=$sha256_amd64 ;;
        aarch64 | arm64) arch=arm64 want=$sha256_arm64 ;;
        *) fail "there is no agent for this kind of processor ($(uname -m)), only for x86-64 and ARM64. Nothing was changed." ;;
    esac

    # The address goes into a settings file, so only a plain one gets through.
    [ -n "$server" ] || fail "--server is missing. Copy the whole command from Install agent in Blypso."
    [ -n "$fingerprint" ] || fail "--ca-sha256 is missing. Copy the whole command from Install agent in Blypso."
    server=${server%/}
    printf '%s' "$server" | grep -Eqx 'https://[A-Za-z0-9.-]+(:[0-9]{1,5})?' || fail "the server address must look like https://blypso.example.org:8443"
    [ "$(printf '%s' "$server" | wc -l)" = 0 ] || fail "the server address must be one line."
    case $server in https://*:*) ;; *) server=$server:8443 ;; esac
    server=$(printf '%s' "$server" | tr '[:upper:]' '[:lower:]')
    if [ -n "$token_file" ] && [ ! -r "$token_file" ]; then fail "can't read the token file $token_file"; fi

    umask 022
    work=$(mktemp -d)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    archive=blypso-agent-$version-linux-$arch.tar.gz
    if [ -n "$from_file" ]; then
        cp -- "$from_file" "$work/$archive" || fail "can't read $from_file"
    else
        say "Downloading the Blypso agent $version"
        fetch "$base_url/$archive" "$work/$archive" || fail "the download failed: $base_url/$archive"
    fi
    got=$(sha256sum "$work/$archive")
    [ "${got%% *}" = "$want" ] || fail "the download is not the file this script expects, so nothing was installed."
    mkdir "$work/files"
    tar -xzf "$work/$archive" -C "$work/files" --no-same-owner

    # A failed first install is taken out again. A failed update is not.
    if [ ! -e "$app" ] && [ ! -e "$state" ]; then
        work_uninstall=$(mktemp)
        cp "$work/files/uninstall.sh" "$work_uninstall"
        chmod 700 "$work_uninstall"
        undo=yes
    fi

    nologin=$(command -v nologin || echo /bin/false)
    getent group blypso-agent >/dev/null || groupadd --system blypso-agent
    for user in blypso-agent blypso-agent-renew; do
        getent passwd "$user" >/dev/null ||
            useradd --system --no-create-home --home-dir / --shell "$nologin" --gid blypso-agent "$user"
    done

    # Enough to pair with. The rest is replaced once that worked.
    install -d -m 0755 "$app" "$app/bin" "$etc" "$state"
    install -d -m 0750 -o blypso-agent-renew -g blypso-agent "$state/identity"
    install -m 0755 "$work/files/bin/blypso-agent-helper" "$app/bin/blypso-agent-helper.new"

    # Before anything of an agent that is already here is replaced: when this
    # fails, that agent keeps running, with its own settings and certificate.
    if [ "$pair_again" = no ] && now=$(helper_user status --dir "$state/identity" 2>/dev/null) &&
        printf '%s\n' "$now" | grep -qx "Server  *$server" &&
        { [ -z "$token$token_file" ] || helper_user renew --dir "$state/identity" --force >/dev/null 2>&1; }; then
        # With a new token, only if the server still knows this machine: it may have been removed there.
        say "This machine is already paired with $server"
        [ -z "$token_file" ] || rm -f "$token_file"
    else
        set -- pair --dir "$state/identity" --server "$server" --ca-sha256 "$fingerprint"
        if [ -n "$token" ]; then
            printf '%s\n' "$token" | helper_user "$@" --token-stdin || fail "pairing failed."
        elif [ -n "$token_file" ]; then
            helper_user "$@" --token-stdin <"$token_file" || fail "pairing failed."
            rm -f "$token_file"
        else
            helper_user "$@" || fail "pairing failed."
        fi
    fi

    sh "$work/files/update.sh" "$server"
    case $updates in
        no) touch "$etc/no-update" ;;
        yes) rm -f "$etc/no-update" ;;
    esac

    systemctl daemon-reload
    units='blypso-agent.service blypso-agent-renew.timer blypso-agent-update.timer blypso-agent-install.path'
    # shellcheck disable=SC2086 # four words
    systemctl enable --quiet $units
    # shellcheck disable=SC2086
    systemctl restart $units
    sleep 3
    if ! systemctl is-active --quiet blypso-agent.service; then
        journalctl -u blypso-agent.service -n 20 --no-pager >&2 || true
        fail "the agent did not start."
    fi
    [ "${undo:-no}" = no ] || rm -f "$work_uninstall"
    undo=no
    say "Done. This machine shows up in Blypso within two minutes."
    say "To remove it: sudo $app/uninstall.sh"
}

# On the last line, so that a download that was cut short runs nothing.
main "$@"
