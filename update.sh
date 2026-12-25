#!/opt/bin/bash

set -euo pipefail
umask 077

export PATH=/opt/sbin:/opt/bin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin

BASE=https://github.com/larmaxval-cpu/3x-ui-keenetic-arm64
RELEASE=v3.13.0-keenetic.1

OLD_VERSION=3.12.0
NEW_VERSION=3.13.0
XRAY_VERSION=26.12.22

PANEL_SHA=767e04561e655eef8f77f9d685659d0e9b4fdc70f9b675a67f254bbddf7a5e04
XRAY_SHA=8c93d7893cbd54510232fa30c3e0a53282b1b531bc949f077976f86ee473bd42
SCRIPT_SHA=2ea2fe11e42b0df59af6b99aac782a748a43c35707d90a212593e66166ad3b51

DIR=/opt/etc/x-ui
PANEL="$DIR/xui"
XRAY="$DIR/bin/xray-linux-arm64"
SCRIPT="$DIR/x-ui.sh"
DB="$DIR/db/x-ui.db"
CONFIG="$DIR/bin/config.json"
SERVICE=/opt/etc/init.d/S99x-ui
COMMAND=/opt/bin/x-ui
PY=/opt/bin/python3

ROOT=/opt/var/lib/xui-upgrade

STAGE=""
STOP_REQUESTED=0
MODIFIED=0
SUCCESS=0
BACKUP_READY=0

log() {
    printf '[%s] %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

fail() {
    log "ERROR: $*"
    exit 1
}

set_status() {
    printf '%s\n' "$1" > "$STAGE/status"
}

verify_sha() {
    printf '%s  %s\n' "$1" "$2" |
        sha256sum -c -
}

download() {
    curl -fL \
        --retry 2 \
        --connect-timeout 20 \
        --max-time 600 \
        -o "$2" "$1"
}

wait_stopped() {
    local name="$1"
    local seconds="$2"
    local i

    for ((i=0; i<seconds; i++)); do
        if ! pidof "$name" >/dev/null 2>&1; then
            return 0
        fi

        sleep 1
    done

    ! pidof "$name" >/dev/null 2>&1
}

stop_services() {
    local pids
    local pid

    log "Stopping panel"

    if pids=$(pidof xui); then
        for pid in $pids; do
            [[ "$(readlink "/proc/$pid/exe")" == "$PANEL" ]] || return 1
        done

        kill -TERM $pids || return 1
    fi

    wait_stopped xui 40 || return 1

    if ! wait_stopped xray-linux-arm64 15; then
        pids=$(pidof xray-linux-arm64) || return 1

        for pid in $pids; do
            [[ "$(readlink "/proc/$pid/exe")" == "$XRAY" ]] || return 1
        done

        log "Sending TERM to remaining Xray process"

        kill -TERM $pids || return 1

        wait_stopped xray-linux-arm64 30 || return 1
    fi

    log "Panel and Xray stopped"
}

start_services() {
    log "Starting panel"

    "$SERVICE" start 9>&- || true
}

atomic_replace() {
    local source="$1"
    local target="$2"
    local mode="$3"
    local temporary

    temporary=$(mktemp "${target}.upgrade.XXXXXX") ||
        return 1

    if ! cp "$source" "$temporary" ||
       ! chmod "$mode" "$temporary" ||
       ! mv -f "$temporary" "$target"
    then
        rm -f "$temporary"
        return 1
    fi
}

create_backup() {
    local destination="$1"

    mkdir -m 700 "$destination" || return 1

    cp -p "$PANEL" "$destination/xui" ||
        return 1

    cp -p "$XRAY" "$destination/xray-linux-arm64" ||
        return 1

    cp -p "$SCRIPT" "$destination/x-ui.sh" ||
        return 1

    cp -p "$CONFIG" "$destination/config.json" ||
        return 1

    "$PY" "$STAGE/upgrade-check.py" backup-db \
        "$DB" "$destination/x-ui.db" ||
        return 1

    chmod 600 "$destination/config.json" \
        "$destination/x-ui.db" || return 1

    (
        cd "$destination" || exit 1

        sha256sum \
            xui \
            xray-linux-arm64 \
            x-ui.sh \
            config.json \
            x-ui.db > SHA256SUMS &&
        sha256sum -c SHA256SUMS
    )
}

check_health() {
    local i
    local panel_pid
    local xray_pid

    for ((i=1; i<=20; i++)); do
        log "Health check $i/20"

        if panel_pid=$(pidof xui) &&
           xray_pid=$(pidof xray-linux-arm64) &&
           "$PY" "$STAGE/upgrade-check.py" compare-runtime "$STAGE/runtime.json"
        then
            sleep 5

            if [[ "$(pidof xui)" == "$panel_pid" ]] &&
               [[ "$(pidof xray-linux-arm64)" == "$xray_pid" ]] &&
               "$PY" "$STAGE/upgrade-check.py" compare-runtime "$STAGE/runtime.json" &&
               [[ "$(pidof xui)" == "$panel_pid" ]] &&
               [[ "$(pidof xray-linux-arm64)" == "$xray_pid" ]]
            then
                log "Process stability: OK"
                return 0
            fi
        fi

        sleep 3
    done

    return 1
}

rollback() {
    local backup="$STAGE/final-backup"

    log "ROLLBACK STARTED"
    set_status ROLLBACK_STARTED

    stop_services || return 1

    (
        cd "$backup" || exit 1
        sha256sum -c SHA256SUMS
    ) || return 1

    atomic_replace "$backup/xui" "$PANEL" 755 ||
        return 1

    atomic_replace \
        "$backup/xray-linux-arm64" "$XRAY" 755 ||
        return 1

    atomic_replace "$backup/x-ui.sh" "$SCRIPT" 755 ||
        return 1

    atomic_replace "$backup/config.json" "$CONFIG" 600 ||
        return 1

    # Database sidecars must never be removed
    # while the panel is running.
    if pidof xui >/dev/null 2>&1; then
        return 1
    fi

    rm -f "$DB-wal" "$DB-shm" "$DB-journal" ||
        return 1

    atomic_replace "$backup/x-ui.db" "$DB" 600 ||
        return 1

    test "$("$PANEL" -v)" = "$OLD_VERSION" ||
        return 1

    sync

    start_services || return 1
    check_health || return 1

    "$PY" "$STAGE/upgrade-check.py" compare-db \
        "$STAGE/database.json" "$DB" ||
        return 1

    set_status ROLLED_BACK

    log "ROLLBACK SUCCESSFUL"
}

on_exit() {
    local rc=$?

    trap - EXIT
    trap '' INT TERM HUP

    set +e

    if [[ "$SUCCESS" == 1 ]]; then
        exit 0
    fi

    if [[ -z "$STAGE" ]]; then
        exit "$rc"
    fi

    if [[ "$MODIFIED" == 1 &&
          "$BACKUP_READY" == 1 ]]
    then
        if ! rollback; then
            set_status ROLLBACK_FAILED

            log "Automatic rollback failed"
            log "Backup retained: $STAGE/final-backup"
            log "Manual recovery is required"
        fi

    elif [[ "$STOP_REQUESTED" == 1 ]]; then
        if pidof xui >/dev/null 2>&1; then
            check_health
        else
            stop_services && start_services &&
                check_health
        fi

        if [[ $? == 0 ]]; then
            set_status ABORTED_OLD_VERSION_RUNNING
        else
            set_status ABORTED_RECOVERY_REQUIRED
        fi
    else
        set_status ABORTED_BEFORE_STOP
    fi

    log "Upgrade directory: $STAGE"

    exit 1
}

echo "3x-ui Keenetic ARM64 updater"
echo "Target release: $RELEASE"

[[ "$(id -u)" == 0 ]] ||
    fail "Root privileges required"

[[ "$(uname -m)" == aarch64 ]] ||
    fail "ARM64 architecture required"

for cmd in \
    bash curl flock sha256sum python3 \
    pidof readlink mktemp tee sync
do
    command -v "$cmd" >/dev/null 2>&1 ||
        fail "Missing dependency: $cmd"
done

"$PY" -c 'import sqlite3, socket, json' ||
    fail "Python SQLite support required"

mkdir -p /opt/var/lock

exec 9>/opt/var/lock/x-ui-maintenance.lock

flock -n 9 ||
    fail "Another maintenance operation is running"

[[ -d "$DIR" && ! -L "$DIR" ]] ||
    fail "Unsupported installation directory"

for file in "$PANEL" "$XRAY" "$SCRIPT" "$DB" "$CONFIG"
do
    [[ -f "$file" && ! -L "$file" ]] ||
        fail "Missing or unsupported file: $file"
done

for directory in "$DIR/bin" "$DIR/db"
do
    [[ -d "$directory" && ! -L "$directory" ]] ||
        fail "Unsupported directory: $directory"
done

for link in "$SERVICE" "$COMMAND"
do
    [[ -L "$link" ]] ||
        fail "Expected symbolic link: $link"

    [[ "$(readlink -f "$link")" == "$SCRIPT" ]] ||
        fail "Unexpected symbolic link: $link"
done

CURRENT=$("$PANEL" -v)

if [[ "$CURRENT" == "$NEW_VERSION" ]]; then
    log "Panel already has target version"
    log "No files changed"
    exit 0
fi

[[ "$CURRENT" == "$OLD_VERSION" ]] ||
    fail "Unsupported source version: $CURRENT"

mkdir -p "$ROOT"

STAGE=$(mktemp -d "$ROOT/$RELEASE.XXXXXX")

trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

exec > >(tee -a "$STAGE/upgrade.log" 9>&-) 2>&1

log "Upgrade directory: $STAGE"

set_status PREFLIGHT

mkdir -m 700 "$STAGE/new"

cat > "$STAGE/upgrade-check.py" <<'PYMODULE'
#!/usr/bin/env python3

import argparse
import json
import os
import re
import socket
import sqlite3
import subprocess
from pathlib import Path

TABLES = (
    "clients",
    "inbounds",
    "client_inbounds",
    "nodes",
    "users",
)

def require(condition, message):
    if not condition:
        raise RuntimeError(message)

def open_db(path):
    path = Path(path).resolve()

    require(path.is_file(), "Database not found")
    require(path.stat().st_size > 0, "Empty database")

    db = sqlite3.connect(
        path.as_uri() + "?mode=ro",
        uri=True,
        timeout=30
    )

    db.execute("PRAGMA query_only=ON")

    return db

def inspect_db(path):
    db = open_db(path)

    try:
        db.execute("BEGIN")

        integrity = db.execute(
            "PRAGMA integrity_check"
        ).fetchall()

        require(
            integrity == [("ok",)],
            "SQLite integrity check failed"
        )

        tables = {
            row[0]
            for row in db.execute(
                "SELECT name FROM sqlite_master "
                "WHERE type='table'"
            )
        }

        counts = {}
        identities = {}

        for table in TABLES:
            require(
                table in tables,
                f"Missing table: {table}"
            )

            counts[table] = db.execute(
                f"SELECT COUNT(*) FROM {table}"
            ).fetchone()[0]

            columns = (
                "client_id, inbound_id"
                if table == "client_inbounds"
                else "id"
            )

            identities[table] = [
                list(row)
                for row in db.execute(
                    f"SELECT {columns} FROM {table} "
                    f"ORDER BY {columns}"
                )
            ]

        foreign_keys = [
            list(row)
            for row in db.execute(
                "PRAGMA foreign_key_check"
            )
        ]

        return {
            "counts": counts,
            "identities": identities,
            "foreign_keys": foreign_keys,
        }

    finally:
        db.close()

def backup_db(source, destination):
    destination = Path(destination)

    require(
        not destination.exists()
        and not destination.is_symlink(),
        "Backup destination already exists"
    )

    require(
        destination.parent.is_dir(),
        "Backup directory does not exist"
    )

    src = open_db(source)
    dst = None

    try:
        fd = os.open(
            destination,
            os.O_CREAT | os.O_EXCL | os.O_WRONLY,
            0o600
        )
        os.close(fd)

        dst = sqlite3.connect(
            destination,
            timeout=30
        )

        src.backup(dst)

        mode = dst.execute(
            "PRAGMA journal_mode=DELETE"
        ).fetchone()[0]

        require(
            mode.lower() == "delete",
            "Cannot normalize backup journal mode"
        )

        integrity = dst.execute(
            "PRAGMA integrity_check"
        ).fetchall()

        require(
            integrity == [("ok",)],
            "Backup integrity check failed"
        )

        dst.close()
        dst = None

        with destination.open("rb") as file:
            os.fsync(file.fileno())

        print("SQLite backup: OK")

    finally:
        if dst is not None:
            dst.close()

        src.close()

def get_process(name, expected_exe):
    result = subprocess.run(
        ["pidof", name],
        capture_output=True,
        text=True
    )

    pids = [
        int(pid)
        for pid in result.stdout.split()
        if pid.isdigit()
    ]

    require(
        len(pids) == 1,
        f"Expected exactly one process: {name}"
    )

    pid = pids[0]

    executable = os.readlink(
        f"/proc/{pid}/exe"
    )

    require(
        executable == expected_exe,
        f"Unexpected executable: {name}"
    )

    return pid

def get_inodes(pid):
    inodes = set()

    for fd in Path(
        f"/proc/{pid}/fd"
    ).iterdir():
        try:
            target = os.readlink(fd)
        except FileNotFoundError:
            continue

        match = re.fullmatch(
            r"socket:\[(\d+)\]",
            target
        )

        if match:
            inodes.add(match.group(1))

    return inodes

def decode_address(value, family):
    address, port = value.split(":")
    raw = bytes.fromhex(address)

    if family == socket.AF_INET:
        raw = raw[::-1]
    else:
        raw = b"".join(
            raw[i:i+4][::-1]
            for i in range(0, 16, 4)
        )

    return (
        socket.inet_ntop(family, raw),
        int(port, 16)
    )

def get_sockets(pid):
    inodes = get_inodes(pid)
    sockets = set()

    for protocol, family in (
        ("tcp", socket.AF_INET),
        ("tcp6", socket.AF_INET6),
        ("udp", socket.AF_INET),
        ("udp6", socket.AF_INET6),
    ):
        path = Path("/proc/net") / protocol

        if not path.exists():
            continue

        for line in path.read_text().splitlines()[1:]:
            fields = line.split()

            if len(fields) < 10:
                continue

            if fields[9] not in inodes:
                continue

            if protocol.startswith("tcp"):
                if fields[3] != "0A":
                    continue

            address, port = decode_address(
                fields[1], family
            )

            _, remote_port = decode_address(
                fields[2], family
            )

            if protocol.startswith("udp"):
                if remote_port != 0:
                    continue

            if port:
                sockets.add(
                    (protocol, address, port)
                )

    return [
        list(item)
        for item in sorted(sockets)
    ]


def check_environment(pid):
    entries = Path(
        f"/proc/{pid}/environ"
    ).read_bytes().split(b"\0")

    env = {}

    for entry in entries:
        key, sep, value = entry.partition(b"=")

        if sep:
            env[key.decode(errors="replace")] = (
                value.decode(errors="replace")
            )

    require(
        env.get("XUI_DB_TYPE", "sqlite").lower()
        == "sqlite",
        "Only SQLite installations are supported"
    )

    for key, expected in (
        ("XUI_DB_FOLDER", "/opt/etc/x-ui/db"),
        ("XUI_BIN_FOLDER", "/opt/etc/x-ui/bin"),
    ):
        require(
            env.get(key) == expected,
            f"Unsupported environment: {key}"
        )

def configured_ports(config):
    ports = set()

    for inbound in config.get("inbounds", []):
        port = inbound.get("port")

        if port is None:
            continue

        for item in str(port).split(","):
            item = item.strip()

            if item.isdigit():
                number = int(item)

                require(
                    1 <= number <= 65535,
                    "Invalid inbound port"
                )

                ports.add(number)

            elif re.fullmatch(r"[0-9]+-[0-9]+", item):
                start, end = map(int, item.split("-"))

                require(
                    1 <= start <= end <= 65535,
                    "Invalid inbound port range"
                )

                ports.update(range(start, end + 1))

            else:
                raise RuntimeError(
                    "Unsupported inbound port format"
                )

    return ports

def required_udp(sockets, ports):
    return [
        row for row in sockets
        if row[0].startswith("udp")
        and row[2] in ports
    ]

def runtime_state():
    result = {}

    for name, executable in (
        ("xui", "/opt/etc/x-ui/xui"),
        (
            "xray-linux-arm64",
            "/opt/etc/x-ui/bin/xray-linux-arm64"
        ),
    ):
        pid = get_process(name, executable)

        if name == "xui":
            check_environment(pid)

        sockets = get_sockets(pid)

        result[name] = {
            "pid": pid,
            "sockets": sockets,
            "required_udp": [],
        }

        if name == "xray-linux-arm64":
            config_path = Path(
                "/opt/etc/x-ui/bin/config.json"
            )

            with config_path.open() as file:
                config = json.load(file)

            ports = configured_ports(config)

            result[name]["required_udp"] = (
                required_udp(sockets, ports)
            )

    require(
        any(
            row[0].startswith("tcp")
            for row in result["xui"]["sockets"]
        ),
        "Panel has no TCP listeners"
    )

    return result

def write_snapshot(data, path):
    with open(path, "x") as file:
        json.dump(
            data,
            file,
            indent=2,
            sort_keys=True
        )

def compare_db(before, after):
    for table in TABLES:
        require(
            before["identities"][table]
            == after["identities"][table],
            f"Database identities changed: {table}"
        )

        print(
            f"{table}: "
            f"{before['counts'][table]} -> "
            f"{after['counts'][table]} OK"
        )

    old_fk = {
        tuple(row)
        for row in before["foreign_keys"]
    }

    new_fk = {
        tuple(row)
        for row in after["foreign_keys"]
    }

    require(
        not new_fk - old_fk,
        "New foreign key violations detected"
    )

    print("Database integrity: OK")
    print("No new foreign key violations")

def check_panel_connections(state):
    checked = 0

    for protocol, address, port in state["xui"]["sockets"]:
        if not protocol.startswith("tcp"):
            continue

        target = {
            "0.0.0.0": "127.0.0.1",
            "::": "::1",
        }.get(address, address)

        with socket.create_connection(
            (target, port),
            timeout=3
        ):
            checked += 1

    require(
        checked > 0,
        "No panel TCP connections checked"
    )

    print(f"Panel TCP connections: {checked} OK")

def compare_runtime(before, after):
    for name in before:
        old_tcp = {
            tuple(row)
            for row in before[name]["sockets"]
            if row[0].startswith("tcp")
        }

        new_tcp = {
            tuple(row)
            for row in after[name]["sockets"]
            if row[0].startswith("tcp")
        }

        missing = old_tcp - new_tcp

        require(
            not missing,
            f"Missing TCP listeners: {name}: "
            f"{sorted(missing)}"
        )

        old_udp = {
            tuple(row)
            for row in before[name]["sockets"]
            if row[0].startswith("udp")
        }

        new_udp = {
            tuple(row)
            for row in after[name]["sockets"]
            if row[0].startswith("udp")
        }

        print(
            f"{name}: "
            f"TCP {len(old_tcp)} -> "
            f"{len(new_tcp)} OK"
        )

        mandatory_udp = {
            tuple(row)
            for row in before[name].get(
                "required_udp", []
            )
        }

        missing_udp = mandatory_udp - new_udp

        require(
            not missing_udp,
            f"Missing required UDP listeners: "
            f"{name}: {sorted(missing_udp)}"
        )

        transient_udp = (
            old_udp - new_udp - mandatory_udp
        )

        if transient_udp:
            print(
                "WARNING: Transient UDP sockets changed:",
                sorted(transient_udp)
            )

        print(
            f"{name}: required UDP listeners "
            f"{len(mandatory_udp)} OK"
        )

        print(
            f"{name}: "
            f"UDP {len(old_udp)} -> "
            f"{len(new_udp)}"
        )

def load_json(path):
    with open(path) as file:
        return json.load(file)

def main():
    os.umask(0o077)

    parser = argparse.ArgumentParser()

    parser.add_argument(
        "action",
        choices=(
            "backup-db",
            "inspect-db",
            "compare-db",
            "inspect-runtime",
            "compare-runtime",
        )
    )

    parser.add_argument("paths", nargs="*")

    args = parser.parse_args()
    paths = args.paths

    if args.action == "backup-db":
        require(len(paths) == 2, "Expected two paths")
        backup_db(*paths)

    elif args.action == "inspect-db":
        require(len(paths) == 2, "Expected two paths")
        write_snapshot(
            inspect_db(paths[0]),
            paths[1]
        )

    elif args.action == "compare-db":
        require(len(paths) == 2, "Expected two paths")
        compare_db(
            load_json(paths[0]),
            inspect_db(paths[1])
        )

    elif args.action == "inspect-runtime":
        require(len(paths) == 1, "Expected one path")
        write_snapshot(
            runtime_state(),
            paths[0]
        )

    elif args.action == "compare-runtime":
        require(len(paths) == 1, "Expected one path")
        state = runtime_state()

        compare_runtime(
            load_json(paths[0]),
            state
        )

        check_panel_connections(state)

if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        raise SystemExit(f"ERROR: {error}")
PYMODULE

log "Checking running installation"

"$PY" "$STAGE/upgrade-check.py" inspect-runtime \
    "$STAGE/runtime.json"

"$PY" "$STAGE/upgrade-check.py" inspect-db \
    "$DB" "$STAGE/preliminary-database.json"

log "Downloading new components"

download \
    "$BASE/releases/download/$RELEASE/xui-linux-arm64" \
    "$STAGE/new/xui"

download \
    "$BASE/releases/download/$RELEASE/xray-linux-arm64" \
    "$STAGE/new/xray-linux-arm64"

download \
    "https://raw.githubusercontent.com/larmaxval-cpu/3x-ui-keenetic-arm64/$RELEASE/x-ui.sh" \
    "$STAGE/new/x-ui.sh"

verify_sha "$PANEL_SHA" "$STAGE/new/xui"
verify_sha "$XRAY_SHA" "$STAGE/new/xray-linux-arm64"
verify_sha "$SCRIPT_SHA" "$STAGE/new/x-ui.sh"

chmod 755 "$STAGE/new/"*

bash -n "$STAGE/new/x-ui.sh"

[[ "$("$STAGE/new/xui" -v)" == "$NEW_VERSION" ]] ||
    fail "Unexpected new panel version"

"$STAGE/new/xray-linux-arm64" version |
    grep -q "^Xray $XRAY_VERSION " ||
    fail "Unexpected new Xray version"

log "Creating preliminary backup"

create_backup "$STAGE/preliminary-backup"

set_status PREPARED

log "Stopping services for final backup"

STOP_REQUESTED=1

stop_services ||
    fail "Unable to stop services safely"

set_status STOPPED

log "Creating final backup"

create_backup "$STAGE/final-backup"

"$PY" "$STAGE/upgrade-check.py" inspect-db \
    "$STAGE/final-backup/x-ui.db" \
    "$STAGE/database.json"

BACKUP_READY=1

sync

set_status BACKUP_VERIFIED

log "Installing verified components"

MODIFIED=1

set_status REPLACING

atomic_replace "$STAGE/new/xui" "$PANEL" 755

atomic_replace \
    "$STAGE/new/xray-linux-arm64" "$XRAY" 755

atomic_replace "$STAGE/new/x-ui.sh" "$SCRIPT" 755

verify_sha "$PANEL_SHA" "$PANEL"
verify_sha "$XRAY_SHA" "$XRAY"
verify_sha "$SCRIPT_SHA" "$SCRIPT"

sync

set_status STARTING

start_services

check_health ||
    fail "New version failed runtime checks"

"$PY" "$STAGE/upgrade-check.py" compare-db \
    "$STAGE/database.json" "$DB"

[[ "$("$PANEL" -v)" == "$NEW_VERSION" ]] ||
    fail "Installed panel version mismatch"

set_status SUCCESS

sync

SUCCESS=1

log "UPGRADE SUCCESSFUL"
log "Panel: $NEW_VERSION"
log "Xray: $XRAY_VERSION"
log "Backup retained: $STAGE/final-backup"

exit 0
