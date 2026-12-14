#!/bin/bash

# This script launches SeaweedFS services based on XML configuration
# It parses the XML config file and extracts service-specific arguments for the weed binary
# Usage: ./seaweedfs-service.sh <service_id> [config_path]
#   service_id: ID of the service from XML config
#   config_path: Optional path to XML config (default: /etc/seaweedfs/services.xml)

set -euo pipefail

NS="http://zinin.ru/xml/ns/seaweedfs-systemd"

# Readiness probes of a server: schemes of its master and volume HTTP ports and the curl
# arguments for TLS (load_probe_tls). Plain HTTP until a security.toml says otherwise.
PROBE_MASTER_SCHEME=http
PROBE_VOLUME_SCHEME=http
PROBE_TLS_ARGS=()

# Validate service ID: only allow safe characters for XPath injection prevention
validate_service_id() {
    local id=$1
    if [[ ! "$id" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        echo "Error: Invalid service ID '$id'"
        return 1
    fi
}

# Validate unix user/group name
validate_unix_name() {
    local name=$1 field=$2
    if [[ -n "$name" && ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "Error: Invalid $field '$name'"
        exit 1
    fi
}

# Function to build command arguments from XML into ARGS array
build_args() {
    local args_path=$1
    ARGS=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        ARGS+=("$line")
    done < <(xmlstarlet sel -N x="$NS" \
        -t -m "//x:service[x:id='$SERVICE_ID']/x:$args_path/*" \
        -v "concat('-', local-name(), '=', .)" -n "$CONFIG_PATH")
}

# Get mount directory for mount service type
get_mount_dir() {
    xmlstarlet sel -N x="$NS" \
        -t -v "//x:service[x:id='$SERVICE_ID']/x:mount-args/x:dir" "$CONFIG_PATH"
}

# True for an xs:boolean "true" or "1"
is_true() {
    [[ "$1" == "true" || "$1" == "1" ]]
}

# gRPC port of a weed component: explicit -*.port.grpc, else HTTP port + 10000 (weed's rule)
grpc_port() {
    local http=$1 grpc=$2
    if [[ "$grpc" -gt 0 ]]; then
        echo "$grpc"
    else
        echo $((http + 10000))
    fi
}

# Ports a `weed server` listens on once it serves: HTTP and gRPC of the master and
# the volume server (unless disabled) and of the filer (if enabled: by -filer, or by
# -s3, -sftp, -iam, -webdav, -mq.broker or -mq.agent, which turn it on in weed).
# Reads ARGS built by build_args; defaults are weed's.
server_ready_ports() {
    local master=true volume=true filer=false filer_implied=false
    local master_port=9333 master_grpc=0 volume_port=8080 volume_grpc=0 filer_port=8888 filer_grpc=0
    local arg
    for arg in "${ARGS[@]}"; do
        case "$arg" in
            -master=*) master=${arg#*=} ;;
            -master.port=*) master_port=${arg#*=} ;;
            -master.port.grpc=*) master_grpc=${arg#*=} ;;
            -volume=*) volume=${arg#*=} ;;
            -volume.port=*) volume_port=${arg#*=} ;;
            -volume.port.grpc=*) volume_grpc=${arg#*=} ;;
            -filer=*) filer=${arg#*=} ;;
            -filer.port=*) filer_port=${arg#*=} ;;
            -filer.port.grpc=*) filer_grpc=${arg#*=} ;;
            -s3=* | -sftp=* | -iam=* | -webdav=* | -mq.broker=* | -mq.agent=*)
                if is_true "${arg#*=}"; then
                    filer_implied=true
                fi
                ;;
        esac
    done

    local -a ports=()
    if is_true "$master"; then
        ports+=("$master_port" "$(grpc_port "$master_port" "$master_grpc")")
    fi
    if is_true "$volume"; then
        ports+=("$volume_port" "$(grpc_port "$volume_port" "$volume_grpc")")
    fi
    if is_true "$filer" || [[ "$filer_implied" == "true" ]]; then
        ports+=("$filer_port" "$(grpc_port "$filer_port" "$filer_grpc")")
    fi
    echo "${ports[*]}"
}

# Seconds a server may take to become ready — its ports, then its master's leader and
# volumes, one budget for both: SEAWEEDFS_READY_TIMEOUT, default 45. With the 3.5 s
# before the wait, the XML parsing and the last pass it stays below the unit's
# TimeoutStartSec=60. Anything but whole seconds falls back to 45 with a warning.
ready_timeout() {
    local timeout=${SEAWEEDFS_READY_TIMEOUT:-45}
    if [[ ! "$timeout" =~ ^[0-9]+$ ]]; then
        echo "Warning: SEAWEEDFS_READY_TIMEOUT='$timeout' is not a number of seconds, using 45" >&2
        timeout=45
    fi
    echo $((10#$timeout))
}

# Wait until every given TCP port listens on some address. Exits 1 if weed dies meanwhile.
# After ready_timeout seconds of wall-clock time gives up with a warning, and the caller
# reports ready anyway, as before this check: a slow server must not fail and take its
# dependents down with it.
wait_for_ports() {
    local pid=$1
    shift
    local timeout
    timeout=$(ready_timeout)

    if ! command -v ss &>/dev/null; then
        echo "Warning: ss not found, not waiting for ports: $*"
        return 0
    fi

    # Wall-clock time, microseconds (EPOCHREALTIME's separator follows the locale):
    # slow passes under boot load must not stretch the wait past TimeoutStartSec
    local start=${EPOCHREALTIME/[.,]/}
    local waited listening port
    local -a missing
    while true; do
        listening=$(ss -Hltn 2>/dev/null | awk '{n = split($4, a, ":"); print a[n]}' || true)
        missing=()
        for port in "$@"; do
            grep -qxF -- "$port" <<< "$listening" || missing+=("$port")
        done
        waited=$(( (${EPOCHREALTIME/[.,]/} - start) / 1000000 ))
        if [[ ${#missing[@]} -eq 0 ]]; then
            echo "Ports listening after ${waited}s: $*"
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "Error: weed process died while waiting for ports"
            exit 1
        fi
        if (( waited >= timeout )); then
            echo "Warning: ports not listening after ${timeout}s: ${missing[*]}; reporting ready anyway"
            return 0
        fi
        sleep 1
    done
}

# Value of -NAME= in ARGS (the last one wins, as in weed), else DEFAULT
server_arg() {
    local name=$1 value=$2 arg
    for arg in "${ARGS[@]}"; do
        if [[ "$arg" == "-$name="* ]]; then
            value=${arg#*=}
        fi
    done
    echo "$value"
}

# Address to reach a server's HTTP ports: its -ip.bind, 127.0.0.1 when it binds all
# addresses, and -ip when -ip.bind is empty (weed then binds to the -ip address)
server_http_host() {
    local bind
    bind=$(server_arg ip.bind "")
    if [[ -z "$bind" ]]; then
        bind=$(server_arg ip "")
    fi
    case "$bind" in
        "" | 0.0.0.0 | :: | "[::]") echo "127.0.0.1" ;;
        *:*) echo "[$bind]" ;;
        *) echo "$bind" ;;
    esac
}

# Directories where weed looks for security.toml, in weed's order (weed/util/config.go,
# LoadConfiguration, 4.53): -config_dir, the working directory, $HOME/.seaweedfs of the
# user weed runs as, then /usr/local/etc/seaweedfs and /etc/seaweedfs. SEAWEEDFS_SECURITY_DIRS
# replaces the last two (for tests). Reads CONFIG_DIR, RUN_DIR and RUN_USER set by main.
# weed runs in RUN_DIR, so a relative -config_dir is relative to it, and a leading ~/ is
# that user's home (util.ResolvePath).
security_search_dirs() {
    local home=${HOME:-} dir
    if [[ -n "${RUN_USER:-}" ]]; then
        home=$(getent passwd "$RUN_USER" | cut -d: -f6 || true)
    fi
    local config=${CONFIG_DIR:-}
    # shellcheck disable=SC2088  # a literal ~/ in the configured path, as weed reads it
    if [[ "$config" == "~/"* ]]; then
        config="${home}/${config#"~/"}"
    elif [[ -n "$config" && "$config" != /* && -n "${RUN_DIR:-}" ]]; then
        config="${RUN_DIR}/${config}"
    fi
    if [[ -n "$config" ]]; then
        echo "$config"
    fi
    # weed works in RUN_DIR, or in the directory it inherits from this script without one
    if [[ -n "${RUN_DIR:-}" ]]; then
        echo "$RUN_DIR"
    else
        echo "$PWD"
    fi
    echo "${home}/.seaweedfs"
    for dir in ${SEAWEEDFS_SECURITY_DIRS:-/usr/local/etc/seaweedfs /etc/seaweedfs}; do
        echo "$dir"
    done
}

# The security.toml weed loads: the first one in security_search_dirs, else empty
security_toml_path() {
    local dir
    while IFS= read -r dir; do
        if [[ -f "$dir/security.toml" ]]; then
            echo "$dir/security.toml"
            return 0
        fi
    done < <(security_search_dirs)
    return 0
}

# Sets PROBE_MASTER_SCHEME and PROBE_VOLUME_SCHEME from security.toml FILE: https once
# [https.master] or [https.volume] has a cert (weed then serves only HTTPS on that port),
# and PROBE_TLS_ARGS from [https.client] when it is enabled: --cacert for the CA and
# --cert/--key for the client certificate a server with a ca demands; relative paths
# count from RUN_DIR, weed's working directory. Without FILE: http and no arguments.
# An unreadable FILE warns and keeps http.
load_probe_tls() {
    local file=$1 line
    PROBE_MASTER_SCHEME=http
    PROBE_VOLUME_SCHEME=http
    PROBE_TLS_ARGS=()
    if [[ -z "$file" ]]; then
        return 0
    fi
    while IFS= read -r line; do
        case "$line" in
            master=https) PROBE_MASTER_SCHEME=https ;;
            volume=https) PROBE_VOLUME_SCHEME=https ;;
            arg=*) PROBE_TLS_ARGS+=("${line#arg=}") ;;
            warning=*) echo "Warning: ${line#warning=}" ;;
        esac
    done < <(python3 -c '
import os, sys, tomllib
run_dir = sys.argv[2]
def path(p):
    return os.path.join(run_dir, p) if run_dir and not os.path.isabs(p) else p
try:
    with open(sys.argv[1], "rb") as f:
        conf = tomllib.load(f)
except (OSError, tomllib.TOMLDecodeError) as e:
    print("warning=cannot read %s (%s); readiness probes stay on http" % (sys.argv[1], e))
    sys.exit(0)
https = conf.get("https") if isinstance(conf.get("https"), dict) else {}
def section(name):
    s = https.get(name)
    return s if isinstance(s, dict) else {}
for name in ("master", "volume"):
    if str(section(name).get("cert") or "").strip():
        print(name + "=https")
client = section("client")
if client.get("enabled") in (True, "true"):
    ca, cert, key = (str(client.get(k) or "").strip() for k in ("ca", "cert", "key"))
    if ca:
        print("arg=--cacert")
        print("arg=" + path(ca))
    if cert and key:
        for a in ("--cert", path(cert), "--key", path(key)):
            print("arg=" + a)
' "$file" "${RUN_DIR:-}")
}

# GET URL for the readiness probes: the body on stdout; returns 0 on HTTP 200, 2 if the
# server refuses (401 or 403, e.g. a -whiteList without this address), 1 otherwise.
# -q (it must come first) skips ~/.curlrc and --noproxy '*' any proxy: the probes go
# to this host, and a proxy that answers 403 would make every start wait the timeout.
http_get() {
    local out code
    out=$(curl -q --noproxy '*' -s -m 2 "${PROBE_TLS_ARGS[@]}" -w '\n%{http_code}' "$1" 2>/dev/null) || return 1
    code=${out##*$'\n'}
    out=${out%$'\n'*}
    case "$code" in
        200) printf '%s' "$out" ;;
        401 | 403) return 2 ;;
        *) return 1 ;;
    esac
}

# Does /cluster/status of the master at HOST:PORT name a raft leader?
# Returns 0 if yes, 1 if not (yet), 2 if the master refuses the probe.
master_has_leader() {
    local host=$1 port=$2 status rc=0
    status=$(http_get "${PROBE_MASTER_SCHEME}://${host}:${port}/cluster/status") || rc=$?
    if (( rc != 0 )); then
        return "$rc"
    fi
    [[ "$status" =~ \"Leader\":\"[^\"]+\" ]]
}

# Number of volumes in a volume server's /status JSON on stdin; -1 if it is not that JSON
count_local_volumes() {
    python3 -c '
import json, sys
try:
    print(len(json.load(sys.stdin).get("Volumes") or []))
except (ValueError, AttributeError):
    print(-1)
'
}

# Volumes the master knows for the volume server ID, from /dir/status JSON on stdin;
# -1 if it is not registered. ID is the node's Url (host:port), or ":port" for any node
# on that port.
count_master_volumes() {
    python3 -c '
import json, sys
want = sys.argv[1]
def matches(url):
    return url.endswith(want) if want.startswith(":") else url == want
try:
    topology = json.load(sys.stdin).get("Topology") or {}
except (ValueError, AttributeError):
    print(-1)
    sys.exit(0)
for dc in topology.get("DataCenters") or []:
    for rack in dc.get("Racks") or []:
        for node in rack.get("DataNodes") or []:
            if matches(str(node.get("Url", ""))):
                print(int(node.get("Volumes") or 0))
                sys.exit(0)
print(-1)
' "$1"
}

# Does the master at HOST:MASTER_PORT know all volumes of the volume server at
# HOST:VOLUME_PORT? Until it does, reads of those volumes fail with "volume N not found".
# VOLUME_ID is the volume server's Url in the master's topology (-ip:port in weed server);
# without it any node on VOLUME_PORT counts. Returns 0 if yes, 1 if not (yet), 2 if the
# master or the volume server refuses the probe.
volume_registered() {
    local host=$1 master_port=$2 volume_port=$3 volume_id=${4:-:$3}
    local status topology local_count master_count rc=0
    status=$(http_get "${PROBE_VOLUME_SCHEME}://${host}:${volume_port}/status") || rc=$?
    if (( rc != 0 )); then
        return "$rc"
    fi
    topology=$(http_get "${PROBE_MASTER_SCHEME}://${host}:${master_port}/dir/status") || rc=$?
    if (( rc != 0 )); then
        return "$rc"
    fi
    local_count=$(count_local_volumes <<< "$status")
    master_count=$(count_master_volumes "$volume_id" <<< "$topology")
    [[ "$local_count" -ge 0 && "$master_count" -ge "$local_count" ]]
}

# A server's data is readable only once its master has a raft leader and knows the
# volumes of its volume server. Until then a read through weed mount fails with
# "volume N not found", and after three such failures the mount stops asking the filer
# for 30 s: on a reboot on 2026-11-11 nginx could not read its certificates for 45 s
# although every port listened. Waits for both within the same ready_timeout as the
# ports, counted from START_US (EPOCHREALTIME without its separator); exits 1 if weed
# dies. Nothing to wait for without a master of its own, or if the master refuses the
# probes (401/403).
wait_for_server_data() {
    local pid=$1 start_us=$2
    if ! is_true "$(server_arg master true)"; then
        return 0
    fi
    local cmd
    for cmd in curl python3; do
        if ! command -v "$cmd" &>/dev/null; then
            echo "Warning: $cmd not found, not waiting for the master leader and volumes"
            return 0
        fi
    done

    local security
    security=$(security_toml_path)
    load_probe_tls "$security"
    if [[ -n "$security" ]]; then
        echo "Readiness probes: master over $PROBE_MASTER_SCHEME, volume over $PROBE_VOLUME_SCHEME ($security)"
    fi

    local timeout host ip master_port volume_port volume_id with_volume=false
    local leader=unknown waited rc
    timeout=$(ready_timeout)
    host=$(server_http_host)
    master_port=$(server_arg master.port 9333)
    volume_port=$(server_arg volume.port 8080)
    # weed server registers its volume server as -ip:port; without -ip weed uses an
    # address it detects, so any node on the port counts
    ip=$(server_arg ip "")
    case "$ip" in
        "") volume_id=":${volume_port}" ;;
        *:*) volume_id="[${ip}]:${volume_port}" ;;
        *) volume_id="${ip}:${volume_port}" ;;
    esac
    if is_true "$(server_arg volume true)"; then
        with_volume=true
    fi
    while true; do
        # the deadline first: if the ports took the whole budget, no more probes
        waited=$(( (${EPOCHREALTIME/[.,]/} - start_us) / 1000000 ))
        if (( waited >= timeout )); then
            case "$leader" in
                true) echo "Warning: master does not know all volumes of the volume server $volume_id after ${timeout}s; reporting ready anyway" ;;
                false) echo "Warning: master has no leader after ${timeout}s; reporting ready anyway" ;;
                *) echo "Warning: no time left after the ports to wait for the master leader and volumes; reporting ready anyway" ;;
            esac
            return 0
        fi

        leader=false
        rc=0
        master_has_leader "$host" "$master_port" || rc=$?
        if (( rc == 0 )); then
            leader=true
            if [[ "$with_volume" == "true" ]]; then
                volume_registered "$host" "$master_port" "$volume_port" "$volume_id" || rc=$?
            fi
        fi
        if (( rc == 2 )); then
            echo "Warning: master or volume server at $host refuses the readiness probes (HTTP 401/403, -whiteList?); not waiting for the master leader and volumes"
            return 0
        fi
        if (( rc == 0 )); then
            waited=$(( (${EPOCHREALTIME/[.,]/} - start_us) / 1000000 ))
            if [[ "$with_volume" == "true" ]]; then
                echo "Master has a leader and knows the volumes after ${waited}s"
            else
                echo "Master has a leader after ${waited}s"
            fi
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "Error: weed process died while waiting for the master"
            exit 1
        fi
        sleep 1
    done
}

# Wait for service to be ready and send systemd notification
wait_for_ready() {
    local pid=$1
    local service_type=$2

    # Check that process started successfully
    sleep 0.5
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "Error: weed process died immediately"
        exit 1
    fi

    if [[ "$service_type" == "mount" ]]; then
        local mount_dir
        mount_dir=$(get_mount_dir)

        if [[ -z "$mount_dir" ]]; then
            echo "Error: mount dir not found in config"
            kill "$pid" 2>/dev/null
            exit 1
        fi

        echo "Waiting for mount point: $mount_dir"
        for i in {1..30}; do
            if ! kill -0 "$pid" 2>/dev/null; then
                echo "Error: weed process died while waiting for mount"
                exit 1
            fi
            if mountpoint -q "$mount_dir"; then
                echo "Mount point ready after ${i}s"
                systemd-notify --ready
                return 0
            fi
            sleep 1
        done

        echo "Error: mount point $mount_dir not ready after 30s"
        kill "$pid" 2>/dev/null
        exit 1
    else
        # For other service types, wait 3 seconds
        sleep 3
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "Error: weed process died before ready"
            exit 1
        fi
        # A server is ready once its master, volume and filer listen and its master has
        # a leader and knows the volumes: units ordered after it (mount, filer.sync)
        # connect right away, and reads through the mount find the volumes.
        # Both waits share one ready_timeout.
        if [[ "$service_type" == "server" ]]; then
            local start_us=${EPOCHREALTIME/[.,]/}
            local -a ports
            read -r -a ports <<< "$(server_ready_ports)"
            if [[ ${#ports[@]} -gt 0 ]]; then
                wait_for_ports "$pid" "${ports[@]}"
            fi
            wait_for_server_data "$pid" "$start_us"
        fi
        systemd-notify --ready
    fi
}

# sudo option that keeps the variables named in SEAWEEDFS_PASS_ENV (comma or space
# separated) for weed: sudo resets the environment, so a secret the unit passes in, such
# as WEED_ADMIN_PASSWORD from an EnvironmentFile, would not reach weed otherwise. Only
# WEED_* names; anything else is an error. Prints nothing when SEAWEEDFS_PASS_ENV is empty.
sudo_env_option() {
    local raw=${SEAWEEDFS_PASS_ENV:-} name
    local -a names=()
    for name in ${raw//,/ }; do
        if [[ ! "$name" =~ ^WEED_[A-Z0-9_]+$ ]]; then
            echo "Error: SEAWEEDFS_PASS_ENV may name only WEED_* variables, not '$name'" >&2
            return 1
        fi
        names+=("$name")
    done
    if [[ ${#names[@]} -gt 0 ]]; then
        local IFS=,
        echo "--preserve-env=${names[*]}"
    fi
}

# The weed command line into CMD: sudo to RUN_USER/RUN_GROUP if set (keeping the
# SEAWEEDFS_PASS_ENV variables), WEED_BINARY, -config_dir, -logdir, SERVICE_TYPE, ARGS
build_cmd() {
    local env_option=""
    CMD=()
    if [[ -n "$RUN_USER" && -n "$RUN_GROUP" ]]; then
        env_option=$(sudo_env_option) || return 1
        CMD+=(sudo)
        if [[ -n "$env_option" ]]; then
            CMD+=("$env_option")
        fi
        CMD+=(-u "$RUN_USER" -g "$RUN_GROUP" --)
    fi
    CMD+=("$WEED_BINARY")
    if [[ -n "$CONFIG_DIR" ]]; then
        CMD+=(-config_dir "$CONFIG_DIR")
    fi
    if [[ -n "$LOGS_DIR" ]]; then
        CMD+=(-logdir "$LOGS_DIR")
    fi
    CMD+=("$SERVICE_TYPE")
    if [[ ${#ARGS[@]} -gt 0 ]]; then
        CMD+=("${ARGS[@]}")
    fi
}

# Run weed binary with proper signal handling
run_weed() {
    # Start weed in background
    if [[ -n "$RUN_DIR" ]]; then
        (cd "$RUN_DIR" && exec "${CMD[@]}") &
    else
        "${CMD[@]}" &
    fi
    WEED_PID=$!

    # Setup signal handler for graceful shutdown
    trap 'echo "Received signal, stopping weed..."; kill $WEED_PID 2>/dev/null; wait $WEED_PID; exit $?' SIGTERM SIGINT

    # Wait for ready and notify systemd
    wait_for_ready "$WEED_PID" "$SERVICE_TYPE"

    # Wait for weed to exit
    wait $WEED_PID
}

main() {
    # Default configuration path (can be overridden via environment variables)
    CONFIG_PATH="${2:-${SEAWEEDFS_CONFIG_PATH:-/etc/seaweedfs/services.xml}}"
    SCHEMA_PATH="${SEAWEEDFS_SCHEMA_PATH:-/opt/seaweedfs/seaweedfs-systemd.xsd}"
    SERVICE_ID="${1:-}"
    WEED_BINARY="${SEAWEEDFS_WEED_BINARY:-/opt/seaweedfs/weed}"

    # Check if xmlstarlet is installed
    if ! command -v xmlstarlet &> /dev/null; then
        echo "Error: xmlstarlet is not installed. Please install it using: sudo apt-get install xmlstarlet"
        exit 1
    fi

    # Check if xmllint is installed
    if ! command -v xmllint &> /dev/null; then
        echo "Error: xmllint is not installed. Please install it using: sudo apt-get install libxml2-utils"
        exit 1
    fi

    # Validate input parameters
    if [[ -z "$SERVICE_ID" ]]; then
        echo "Usage: $0 <service_id> [config_path]"
        exit 1
    fi

    # Sanitize SERVICE_ID
    if ! validate_service_id "$SERVICE_ID"; then
        exit 1
    fi

    # Check if config file exists
    if [[ ! -f "$CONFIG_PATH" ]]; then
        echo "Error: Config file not found at $CONFIG_PATH"
        exit 1
    fi

    # Check if schema file exists
    if [[ ! -f "$SCHEMA_PATH" ]]; then
        echo "Error: Schema file not found at $SCHEMA_PATH"
        exit 1
    fi

    # Check if weed binary exists and is executable
    if [[ ! -x "$WEED_BINARY" ]]; then
        echo "Error: Weed binary not found or not executable at $WEED_BINARY"
        exit 1
    fi

    # Validate XML against schema
    if ! xmllint --noout --schema "$SCHEMA_PATH" "$CONFIG_PATH"; then
        echo "Error: XML configuration file does not conform to the schema."
        exit 1
    fi

    # Get service type (|| true: xmlstarlet returns 1 when XPath matches nothing)
    SERVICE_TYPE=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:type" "$CONFIG_PATH" || true)

    if [[ -z "$SERVICE_TYPE" ]]; then
        echo "Error: Service with ID '$SERVICE_ID' not found in config"
        exit 1
    fi

    # Validate SERVICE_TYPE (defense-in-depth: protects against XPath injection if xmllint stubbed)
    if [[ ! "$SERVICE_TYPE" =~ ^[a-zA-Z][a-zA-Z0-9.]*$ ]]; then
        echo "Error: Invalid service type '$SERVICE_TYPE'"
        exit 1
    fi

    # Get run-user and run-group (|| true: optional elements)
    RUN_USER=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:run-user" "$CONFIG_PATH" || true)
    RUN_GROUP=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:run-group" "$CONFIG_PATH" || true)

    # Validate RUN_USER/RUN_GROUP
    validate_unix_name "$RUN_USER" "run-user"
    validate_unix_name "$RUN_GROUP" "run-group"

    # Error on partial sudo config (silent root execution is dangerous)
    if [[ -n "$RUN_USER" && -z "$RUN_GROUP" ]] || [[ -z "$RUN_USER" && -n "$RUN_GROUP" ]]; then
        echo "Error: Both run-user and run-group must be set together"
        exit 1
    fi

    # Get run-dir, config-dir, and logs-dir if specified (|| true: optional elements)
    RUN_DIR=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:run-dir" "$CONFIG_PATH" || true)
    CONFIG_DIR=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:config-dir" "$CONFIG_PATH" || true)
    LOGS_DIR=$(xmlstarlet sel -N x="$NS" -t -v "//x:service[x:id='$SERVICE_ID']/x:logs-dir" "$CONFIG_PATH" || true)

    # Build service-specific arguments: type "filer.backup" -> element "filer-backup-args"
    local ARGS_ELEMENT="${SERVICE_TYPE//./-}-args"
    build_args "$ARGS_ELEMENT"

    # Build command array
    if ! build_cmd; then
        exit 1
    fi

    echo "Executing: ${CMD[*]}"

    # Run weed with notify support
    run_weed
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
