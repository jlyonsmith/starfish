#!/usr/bin/env bash
# Builds the two release packages for every Linux target, into scratch/publish:
#
#   starfish-agent-<tag>-<arch>.deb        starfish-controller-<tag>-<arch>.deb
#
# where <arch> is aarch64 or x86_64.  Each package carries the binaries, the
# deployment files and the install script, staged together in
# /usr/lib/starfish-agent or /usr/lib/starfish-controller exactly as the
# installer expects them, and its postinst runs that installer.  The installer
# then puts everything where the README says it goes, as it always has, so a
# host installed from a package and one installed by hand end up identical.
#
# Needs dpkg-deb, which macOS does not have; `just bundle` runs this inside the
# starfish-build image, which does.
#
#   scripts/build-deb.sh [TAG]
set -euo pipefail

# An inherited CDPATH makes `cd` echo where it went.
unset CDPATH

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

info() { printf '\033[32m👉 \033[0m%s\n' "$*"; }
error() { printf '\033[31m💥 \033[0m%s\n' "$*" >&2; exit 1; }

command -v dpkg-deb > /dev/null || error "dpkg-deb is not installed"

# stampver has already written this version into the crates, so the tag it
# belongs to is not guessed separately.
cargo_value() { sed -n "s/^$1 = \"\(.*\)\"$/\1/p" starfishd/Cargo.toml | head -1; }

version=$(cargo_value version)
[ -n "$version" ] || error "no version in starfishd/Cargo.toml"
tag=${1:-}
[ -n "$tag" ] || tag="v$version"

# Already public in the crate's metadata.
maintainer=$(sed -n 's/^authors = \["\(.*\)"\]$/\1/p' starfishd/Cargo.toml | head -1)
[ -n "$maintainer" ] || error "no authors entry in starfishd/Cargo.toml"
homepage=$(cargo_value repository)

staging=scratch/publish
rm -rf "$staging"
mkdir -p "$staging"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# build_package NAME DEB_ARCH ARCH DEPENDS RECOMMENDS DESCRIPTION -- FILES...
#
# FILES are copied flat into /usr/lib/NAME; the first word of each is the
# source, and an executable bit on the source is kept.
build_package() {
    local name=$1 deb_arch=$2 arch=$3 depends=$4 recommends=$5 summary=$6
    shift 7

    local root="$work/$name-$arch"
    local lib="$root/usr/lib/$name"

    install -d -m 0755 "$root/DEBIAN" "$lib" "$root/usr/share/doc/$name"

    local file
    for file in "$@"; do
        if [ -x "$file" ]; then
            install -m 0755 "$file" "$lib/"
        else
            install -m 0644 "$file" "$lib/"
        fi
    done

    install -m 0644 README.md "$root/usr/share/doc/$name/README.md"

    local script
    for script in postinst prerm postrm; do
        install -m 0755 "deploy/deb/$name.$script" "$root/DEBIAN/$script"
    done

    {
        printf 'Package: %s\n' "$name"
        printf 'Version: %s\n' "$version"
        printf 'Architecture: %s\n' "$deb_arch"
        printf 'Maintainer: %s\n' "$maintainer"
        printf 'Section: admin\n'
        printf 'Priority: optional\n'
        printf 'Depends: %s\n' "$depends"
        [ -z "$recommends" ] || printf 'Recommends: %s\n' "$recommends"
        [ -z "$homepage" ] || printf 'Homepage: %s\n' "$homepage"
        printf 'Installed-Size: %s\n' "$(du -sk "$root/usr" | cut -f1)"
        printf 'Description: %s\n' "$summary"
        printf ' Starfish synchronizes user accounts from a PostgreSQL or SQLite\n'
        printf ' database onto Ubuntu hosts.  The postinst script runs the\n'
        printf ' installer in /usr/lib/%s, which can be run again at any time.\n' "$name"
    } > "$root/DEBIAN/control"

    local deb="$staging/$name-$tag-$arch.deb"
    dpkg-deb --root-owner-group -Zxz --build "$root" "$deb" > /dev/null
    info "$deb"
}

for target in aarch64-unknown-linux-gnu x86_64-unknown-linux-gnu; do
    out="target/$target/release"
    arch=${target%%-*}

    case $arch in
        aarch64) deb_arch=arm64 ;;
        x86_64)  deb_arch=amd64 ;;
        *) error "no Debian architecture for $target" ;;
    esac

    for binary in starfishd starfish-admin starfish-agent starfish-sync; do
        [ -f "$out/$binary" ] \
            || error "$out/$binary is missing; run 'just build-linux-arm64 build-linux-amd64'"
    done

    # sudo, adduser and passwd for the service account, the sudo group and the
    # rule; curl and openssl to fetch and check an internal CA given as a URL.
    build_package starfish-agent "$deb_arch" "$arch" \
        "systemd, sudo, adduser, passwd, ca-certificates, curl, openssl" "" \
        "Starfish user synchronization agent" -- \
        "$out/starfish-agent" "$out/starfish-sync" \
        deploy/starfish-agent.service deploy/starfish-sync.sudoers deploy/starfish-sudoers \
        scripts/install-agent.sh

    # sudo because the installer runs psql and the TLS check as other accounts;
    # openssl generates the role passwords.  psql only matters for PostgreSQL.
    build_package starfish-controller "$deb_arch" "$arch" \
        "systemd, sudo, adduser, passwd, openssl" "postgresql-client" \
        "Starfish user synchronization controller" -- \
        "$out/starfishd" "$out/starfish-admin" \
        deploy/starfishd.service deploy/starfishd.tmpfiles deploy/roles.sql \
        scripts/install-controller.sh
done
