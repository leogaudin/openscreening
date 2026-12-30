#!/bin/sh
# Installs `screening` on Linux, or brings it up to date:
#
#     curl -fsSL https://openscreening.app/install.sh | sh
#
# It takes the program from GitHub, checks it, and puts it into /usr/local/bin. Set VERSION for another one than the newest,
# like VERSION=v0.1.0, and FOLDER for another place.
set -eu

main() {
    folder=${FOLDER:-/usr/local/bin}
    from=https://github.com/leogaudin/openscreening/releases
    if [ -n "${VERSION:-}" ]; then from=$from/download/$VERSION; else from=$from/latest/download; fi

    [ "$(uname -s)" = Linux ] || fail "This is for Linux. For a Mac, there is an app: https://openscreening.app"
    case $(uname -m) in
        x86_64 | amd64) kind=x86_64 ;;
        aarch64 | arm64) kind=aarch64 ;;
        *) fail "There is no ready program for $(uname -m). The manual shows how to build it: https://github.com/leogaudin/openscreening/blob/main/docs/command-line.md" ;;
    esac

    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    file=screening-linux-$kind.tar.gz
    echo "Getting $file"
    curl -fsSL "$from/$file" -o "$work/$file" && curl -fsSL "$from/SHA256SUMS" -o "$work/SHA256SUMS" || fail "The download did not work."
    (cd "$work" && grep " $file\$" SHA256SUMS | sha256sum -c - >/dev/null) || fail "The download is damaged. Nothing was installed."
    tar -xzf "$work/$file" -C "$work" screening

    [ -d "$folder" ] || admin mkdir -p "$folder"
    # Moved into place in one step, so that a running program is not disturbed.
    admin install -m 755 "$work/screening" "$folder/.screening.new"
    admin mv "$folder/.screening.new" "$folder/screening"
    echo "Installed screening $("$folder/screening" --version) in $folder"

    if ! command -v ffmpeg >/dev/null; then
        if command -v apt-get >/dev/null; then
            echo "Installing ffmpeg, which converts the films"
            admin apt-get install -y -qq ffmpeg >/dev/null || fail "ffmpeg could not be installed. Install it yourself, then go on with: screening install"
        else
            echo "Install ffmpeg too: it converts the films."
        fi
    fi

    if [ -f /etc/systemd/system/openscreening.service ]; then
        admin systemctl restart openscreening
        echo "Restarted. See: screening status"
    else
        echo "Next: screening install   keeps it running, and gives you a page to add films"
        echo "      screening film.mov  shows one film until you press Ctrl-C"
    fi
}

fail() {
    echo "$1" >&2
    exit 1
}

admin() {
    if [ -w "$folder" ] && [ "$1" != systemctl ] && [ "$1" != apt-get ] || [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi
}

# Last, so that a download that stops halfway does nothing.
main
