#!/bin/sh
# Clean installation only.
# Never overwrites an existing 3x-ui installation.

set -eu
umask 077

PATH=/opt/sbin:/opt/bin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

BASE=https://github.com/larmaxval-cpu/3x-ui-keenetic-arm64
VERSION=v3.13.0-keenetic.1

PANEL_SHA=767e04561e655eef8f77f9d685659d0e9b4fdc70f9b675a67f254bbddf7a5e04
XRAY_SHA=8c93d7893cbd54510232fa30c3e0a53282b1b531bc949f077976f86ee473bd42
SCRIPT_SHA=2ea2fe11e42b0df59af6b99aac782a748a43c35707d90a212593e66166ad3b51

DIR=/opt/etc/x-ui
SERVICE=/opt/etc/init.d/S99x-ui
COMMAND=/opt/bin/x-ui

TMP=
CREATED_DIR=0
CREATED_SERVICE=0
CREATED_COMMAND=0
SUCCESS=0

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [ "$SUCCESS" != 1 ]; then
        if [ "$CREATED_COMMAND" = 1 ]; then
            rm -f "$COMMAND"
        fi

        if [ "$CREATED_SERVICE" = 1 ]; then
            rm -f "$SERVICE"
        fi

        if [ "$CREATED_DIR" = 1 ]; then
            rm -rf "$DIR"
        fi
    fi

    if [ -n "$TMP" ]; then
        rm -rf "$TMP"
    fi
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

check_absent() {
    [ ! -e "$1" ] && [ ! -L "$1" ] ||
        fail "Existing path found: $1"
}

verify_sha() {
    printf '%s  %s\n' "$1" "$2" |
        sha256sum -c - ||
        fail "Checksum verification failed: $2"
}

download() {
    curl -fL \
        --retry 2 \
        --connect-timeout 20 \
        --max-time 600 \
        -o "$2" "$1" ||
        fail "Download failed: $1"
}

echo "========== PREFLIGHT =========="

[ "$(id -u)" = 0 ] ||
    fail "Run as root"

[ "$(uname -m)" = aarch64 ] ||
    fail "Only aarch64 supported"

[ -d /opt/etc ] &&
    command -v opkg >/dev/null 2>&1 ||
    fail "Entware required"

command -v flock >/dev/null 2>&1 ||
    fail "flock is required"

mkdir -p /opt/var/lock

exec 9>/opt/var/lock/x-ui-maintenance.lock

flock -n 9 ||
    fail "Another installation or update is running"

check_absent "$DIR"
check_absent "$SERVICE"
check_absent "$COMMAND"

if pidof xui >/dev/null 2>&1 ||
   pidof xray-linux-arm64 >/dev/null 2>&1
then
    fail "Existing panel or Xray process detected"
fi

echo "========== DEPENDENCIES =========="

opkg update

opkg install \
    bash \
    curl \
    libcurl \
    ca-bundle \
    ca-certificates \
    coreutils \
    coreutils-sha256sum ||
    fail "Cannot install dependencies"

for cmd in curl sha256sum bash pidof; do
    command -v "$cmd" >/dev/null 2>&1 ||
        fail "Missing command: $cmd"
done

mkdir -p /opt/tmp

TMP=$(mktemp -d /opt/tmp/xui-install.XXXXXX) ||
    fail "Cannot create temporary directory"

echo "========== DOWNLOAD PANEL =========="

download \
    "$BASE/releases/download/$VERSION/xui-linux-arm64" \
    "$TMP/xui"

verify_sha "$PANEL_SHA" "$TMP/xui"

echo "========== DOWNLOAD XRAY =========="

download \
    "$BASE/releases/download/$VERSION/xray-linux-arm64" \
    "$TMP/xray-linux-arm64"

verify_sha "$XRAY_SHA" "$TMP/xray-linux-arm64"

echo "========== DOWNLOAD SERVICE SCRIPT =========="

download \
    "https://raw.githubusercontent.com/larmaxval-cpu/3x-ui-keenetic-arm64/$VERSION/x-ui.sh" \
    "$TMP/x-ui.sh"

verify_sha "$SCRIPT_SHA" "$TMP/x-ui.sh"

head -n 1 "$TMP/x-ui.sh" |
    grep -q '^#!/opt/bin/bash' ||
    fail "Unexpected script interpreter"

bash -n "$TMP/x-ui.sh" ||
    fail "Invalid management script"

echo "========== DOWNLOAD GEODATA =========="

download \
    "https://github.com/v2fly/geoip/releases/latest/download/geoip.dat" \
    "$TMP/geoip.dat"

download \
    "https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat" \
    "$TMP/geosite.dat"

test -s "$TMP/geoip.dat" ||
    fail "Empty geoip.dat"

test -s "$TMP/geosite.dat" ||
    fail "Empty geosite.dat"

echo "========== VERIFY BINARIES =========="

chmod 755 \
    "$TMP/xui" \
    "$TMP/xray-linux-arm64"

[ "$("$TMP/xui" -v)" = "3.13.0" ] ||
    fail "Unexpected panel version"

XRAY_VERSION=$("$TMP/xray-linux-arm64" version)

printf '%s\n' "$XRAY_VERSION"

printf '%s\n' "$XRAY_VERSION" |
    grep -q '^Xray 26\.12\.22 ' ||
    fail "Unexpected Xray version"

echo "========== INSTALL FILES =========="

check_absent "$DIR"
check_absent "$SERVICE"
check_absent "$COMMAND"

mkdir "$DIR"
CREATED_DIR=1

mkdir -p \
    "$DIR/bin" \
    "$DIR/db" \
    "$DIR/cache" \
    "$DIR/config"

cp "$TMP/xui" "$DIR/xui"
cp "$TMP/x-ui.sh" "$DIR/x-ui.sh"

cp "$TMP/xray-linux-arm64" \
    "$DIR/bin/xray-linux-arm64"

cp "$TMP/geoip.dat" "$DIR/bin/geoip.dat"
cp "$TMP/geosite.dat" "$DIR/bin/geosite.dat"

chmod 755 \
    "$DIR/xui" \
    "$DIR/x-ui.sh" \
    "$DIR/bin/xray-linux-arm64"

chmod 644 \
    "$DIR/bin/geoip.dat" \
    "$DIR/bin/geosite.dat"

echo "========== VERIFY INSTALLED FILES =========="

verify_sha "$PANEL_SHA" "$DIR/xui"
verify_sha "$XRAY_SHA" "$DIR/bin/xray-linux-arm64"
verify_sha "$SCRIPT_SHA" "$DIR/x-ui.sh"

echo "========== CREATE SERVICE LINKS =========="

mkdir -p /opt/etc/init.d /opt/bin

ln -s "$DIR/x-ui.sh" "$SERVICE"
CREATED_SERVICE=1

ln -s "$DIR/x-ui.sh" "$COMMAND"
CREATED_COMMAND=1

SUCCESS=1

echo "========== INSTALLATION SUCCESS =========="

printf '\n3x-ui 3.13.0 and Xray 26.12.22 installed.\n'
printf 'Installation directory: %s\n' "$DIR"
printf 'The panel has not been started automatically.\n'
printf 'Review configuration and run:\n\n'
printf '  %s start\n\n' "$SERVICE"
