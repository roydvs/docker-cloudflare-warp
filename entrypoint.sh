#!/bin/bash
set -euo pipefail

# Configuration variables
MODE="${WARP_MODE:-proxy}"
PROXY_PORT="${WARP_PROXY_PORT:-40000}"
PROTOCOL="${WARP_PROTOCOL:-masque}"
WARP_LICENSE="${WARP_LICENSE:-}"
WARP_ORG="${WARP_ORG:-}"
WARP_CLIENT_ID="${WARP_CLIENT_ID:-}"
WARP_CLIENT_SECRET="${WARP_CLIENT_SECRET:-}"
EXCLUDE_PRIVATE_RANGES="${WARP_EXCLUDE_PRIVATE_RANGES:-auto}"

# Constants for retry logic
MAX_RETRIES_WARP=30
RETRY_SLEEP_WARP=2
MAX_RETRIES_CONNECT=20
RETRY_SLEEP_CONNECT=3
CURL_TIMEOUT=2

WARP_PID=""
PROXY_PID=""
WARP_PORT="${WARP_INTERNAL_PORT:-56789}"
CONF_DIR="/var/lib/cloudflare-warp"
MDM_FILE="${CONF_DIR}/mdm.xml"
REG_FILE="${CONF_DIR}/reg.json"
AUTH_MODE_FILE="${CONF_DIR}/.auth_mode"
LICENSE_MARKER="${CONF_DIR}/.applied_license"
WARP_LOG_FILE="/var/log/warp.log"
PROXY_LOG_FILE="/var/log/proxy.log"

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

warp_cli() {
    warp-cli --accept-tos "$@"
}

check_required_commands() {
    local cmd
    for cmd in warp-cli warp-svc socat curl ps; do
        if ! command_exists "$cmd"; then
            echo "Error: Required command '$cmd' not found." >&2
            exit 1
        fi
    done
}

validate_inputs() {
    if [[ ! "$MODE" =~ ^(proxy|warp)$ ]]; then
        echo "Error: Invalid WARP_MODE '$MODE'. Must be 'proxy' or 'warp'." >&2
        exit 1
    fi

    if [[ ! "$PROTOCOL" =~ ^(masque|wireguard)$ ]]; then
        echo "Error: Invalid WARP_PROTOCOL '$PROTOCOL'. Must be 'masque' or 'wireguard'." >&2
        exit 1
    fi

    if ! [[ "$PROXY_PORT" =~ ^[0-9]+$ ]] || [ "$PROXY_PORT" -lt 1 ] || [ "$PROXY_PORT" -gt 65535 ]; then
        echo "Error: WARP_PROXY_PORT must be between 1 and 65535." >&2
        exit 1
    fi

    if ! [[ "$WARP_PORT" =~ ^[0-9]+$ ]] || [ "$WARP_PORT" -lt 1 ] || [ "$WARP_PORT" -gt 65535 ]; then
        echo "Error: WARP_INTERNAL_PORT must be between 1 and 65535." >&2
        exit 1
    fi

    if [ "$MODE" = "proxy" ] && [ "$PROXY_PORT" -eq "$WARP_PORT" ]; then
        echo "Error: WARP_PROXY_PORT and WARP_INTERNAL_PORT cannot be the same ($PROXY_PORT)." >&2
        exit 1
    fi

    if [[ ! "$EXCLUDE_PRIVATE_RANGES" =~ ^(auto|true|false)$ ]]; then
        echo "Error: Invalid WARP_EXCLUDE_PRIVATE_RANGES '$EXCLUDE_PRIVATE_RANGES'. Must be 'auto', 'true', or 'false'." >&2
        exit 1
    fi
}

cleanup() {
    echo "Cleaning up background processes..."
    warp_cli disconnect >/dev/null 2>&1 || true

    if [ -n "$PROXY_PID" ]; then
        kill -TERM "$PROXY_PID" 2>/dev/null || true
        wait "$PROXY_PID" 2>/dev/null || true
    fi

    if [ -n "$WARP_PID" ]; then
        kill -TERM "$WARP_PID" 2>/dev/null || true
        wait "$WARP_PID" 2>/dev/null || true
    fi

    echo "Cleanup complete."
}

on_signal() {
    trap - EXIT INT TERM
    echo "Caught termination signal, shutting down..."
    cleanup
    exit 0
}

on_exit() {
    local exit_code=$?
    trap - EXIT INT TERM
    if [ "$exit_code" -ne 0 ]; then
        echo "Exiting with error code ${exit_code}..." >&2
    fi
    cleanup
    exit "$exit_code"
}

trap on_exit EXIT
trap on_signal INT TERM

print_diag_info() {
    echo ""
    echo "--- Process status ---"
    ps || true

    echo ""
    echo "--- /run/cloudflare-warp ---"
    ls -la /run/cloudflare-warp/ 2>/dev/null || echo "/run/cloudflare-warp empty or missing"

    echo ""
    echo "--- warp-svc Status ---"
    warp_cli status 2>&1 || true

    if [ -f "${WARP_LOG_FILE}" ]; then
        echo ""
        echo "--- warp.log (tail 30) ---"
        tail -30 "${WARP_LOG_FILE}" || true
    fi

    if [ -f "${PROXY_LOG_FILE}" ]; then
        echo ""
        echo "--- proxy.log (tail 30) ---"
        tail -30 "${PROXY_LOG_FILE}" || true
    fi
}

start_warp() {
    echo "Starting warp-svc..."
    mkdir -p /var/log /run/cloudflare-warp
    warp-svc > "${WARP_LOG_FILE}" 2>&1 &
    WARP_PID=$!

    echo "Waiting for warp-svc to become ready..."
    local count=0
    while ! warp_cli status >/dev/null 2>&1; do
        if ! kill -0 "$WARP_PID" 2>/dev/null; then
            echo "Error: warp-svc process died during startup." >&2
            print_diag_info
            exit 1
        fi

        sleep "$RETRY_SLEEP_WARP"
        count=$((count + 1))

        if [ $((count % 3)) -eq 0 ]; then
            echo "Attempt $count/$MAX_RETRIES_WARP: Still waiting for warp-svc..."
        fi

        if [ "$count" -ge "$MAX_RETRIES_WARP" ]; then
            echo "Error: warp-svc failed to start within $((MAX_RETRIES_WARP * RETRY_SLEEP_WARP)) seconds." >&2
            print_diag_info
            exit 1
        fi
    done
    echo "warp-svc is up."
}

configure_warp_settings() {
    echo "Configuring mode: ${MODE}, protocol: ${PROTOCOL}"
    warp_cli mode "${MODE}" || exit 1

    if [ "${MODE}" = "proxy" ]; then
        warp_cli proxy port "${WARP_PORT}" || exit 1
    fi

    local proto="MASQUE"
    if [ "${PROTOCOL}" = "wireguard" ]; then
        proto="WireGuard"
    fi
    warp_cli tunnel protocol set "${proto}" || exit 1
}

apply_warp_license_if_needed() {
    if [ -z "${WARP_LICENSE}" ]; then
        return 0
    fi

    if [ -f "${LICENSE_MARKER}" ] && grep -qxF "${WARP_LICENSE}" "${LICENSE_MARKER}"; then
        echo "WARP+ license already applied."
        return 0
    fi

    echo "Applying WARP+ license key..."
    warp_cli registration license "${WARP_LICENSE}" || exit 1
    printf '%s\n' "${WARP_LICENSE}" > "${LICENSE_MARKER}"
}

configure_split_tunnel() {
    local should_exclude="${EXCLUDE_PRIVATE_RANGES}"
    if [ "${should_exclude}" = "auto" ]; then
        if [ "${MODE}" = "warp" ]; then
            should_exclude="true"
        else
            should_exclude="false"
        fi
    fi

    if [ "${should_exclude}" != "true" ]; then
        return 0
    fi

    echo "Ensuring RFC1918 private ranges are in split tunnel exclude list..."
    warp_cli tunnel ip add-range 10.0.0.0/8 >/dev/null 2>&1 || true
    warp_cli tunnel ip add-range 172.16.0.0/12 >/dev/null 2>&1 || true
    warp_cli tunnel ip add-range 192.168.0.0/16 >/dev/null 2>&1 || true
}

connect_warp() {
    echo "Connecting WARP..."
    warp_cli connect || {
        echo "Error: Failed to run warp-cli connect." >&2
        print_diag_info
        exit 1
    }

    echo "Waiting for WARP connection verification..."
    local curl_opts=("-s" "--max-time" "$CURL_TIMEOUT" "--retry" "2")

    if [ "${MODE}" = "proxy" ]; then
        curl_opts+=("-x" "socks5h://127.0.0.1:${WARP_PORT}")
        echo "Testing via proxy: socks5h://127.0.0.1:${WARP_PORT}"
    else
        echo "Testing via global networking"
    fi

    local count=0
    local response=""
    while true; do
        if ! kill -0 "$WARP_PID" 2>/dev/null; then
            echo "Error: warp-svc exited while connecting." >&2
            print_diag_info
            exit 1
        fi

        response=$(curl "${curl_opts[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)

        if echo "$response" | grep -qE "warp=(on|plus)"; then
            echo "Connection verified - WARP is active ($(echo "$response" | grep -oE 'warp=(on|plus)' | head -n1))."
            return 0
        fi

        sleep "$RETRY_SLEEP_CONNECT"
        count=$((count + 1))

        if [ $((count % 3)) -eq 0 ]; then
            echo "Attempt $count/$MAX_RETRIES_CONNECT: Still waiting for WARP connection..."
        fi

        if [ "$count" -ge "$MAX_RETRIES_CONNECT" ]; then
            echo "Error: WARP failed to connect within $((MAX_RETRIES_CONNECT * RETRY_SLEEP_CONNECT)) seconds." >&2
            print_diag_info
            exit 1
        fi
    done
}

auth_zero_trust() {
    echo "Generating Zero Trust MDM configuration..."
    mkdir -p "${CONF_DIR}"

    local prev_mode
    prev_mode=$(cat "${AUTH_MODE_FILE}" 2>/dev/null || true)
    if [ "${prev_mode}" = "consumer" ]; then
        echo "Switching from consumer WARP to Zero Trust, cleaning previous registration..."
        rm -rf /run/cloudflare-warp/* "${CONF_DIR}"/*
    fi

    echo "Setting MDM with: org=${WARP_ORG}, mode=${MODE}, protocol=${PROTOCOL}"
    cat > "${MDM_FILE}" <<EOF
<dict>
    <key>organization</key>
    <string>${WARP_ORG}</string>
    <key>auth_client_id</key>
    <string>${WARP_CLIENT_ID}</string>
    <key>auth_client_secret</key>
    <string>${WARP_CLIENT_SECRET}</string>
    <key>service_mode</key>
    <string>${MODE}</string>
    <key>proxy_port</key>
    <integer>${WARP_PORT}</integer>
    <key>warp_tunnel_protocol</key>
    <string>${PROTOCOL}</string>
    <key>auto_connect</key>
    <integer>1</integer>
    <key>onboarding</key>
    <false />
    <key>switch_locked</key>
    <true />
</dict>
EOF
    printf 'zerotrust\n' > "${AUTH_MODE_FILE}"

    start_warp
}

auth_warp() {
    start_warp

    echo "Creating new consumer WARP registration..."
    warp_cli registration delete >/dev/null 2>&1 || true
    warp_cli registration new || {
        echo "Error: Failed to create consumer WARP registration." >&2
        print_diag_info
        exit 1
    }

    printf 'consumer\n' > "${AUTH_MODE_FILE}"
    apply_warp_license_if_needed
    configure_warp_settings
}

# --- Main execution ---
check_required_commands
validate_inputs

IS_ZERO_TRUST="false"
if [ -n "${WARP_ORG}" ] && [ -n "${WARP_CLIENT_ID}" ] && [ -n "${WARP_CLIENT_SECRET}" ]; then
    IS_ZERO_TRUST="true"
    echo "Initializing Zero Trust configuration..."
    auth_zero_trust
else
    prev_mode=$(cat "${AUTH_MODE_FILE}" 2>/dev/null || true)
    if [ -f "${REG_FILE}" ] && [ ! -f "${MDM_FILE}" ] && [ "${prev_mode}" != "zerotrust" ]; then
        echo "Using existing consumer WARP registration..."
        printf 'consumer\n' > "${AUTH_MODE_FILE}"
        start_warp
        apply_warp_license_if_needed
        configure_warp_settings
    else
        echo "Cleaning up stale WARP state..."
        mkdir -p "${CONF_DIR}"
        rm -rf /run/cloudflare-warp/* "${CONF_DIR}"/*

        echo "Initializing standard WARP configuration..."
        auth_warp
    fi
fi

if [ "${IS_ZERO_TRUST}" = "false" ]; then
    configure_split_tunnel
fi

connect_warp

if [ "${MODE}" = "proxy" ]; then
    echo "Starting proxy forwarder on 0.0.0.0:${PROXY_PORT} -> 127.0.0.1:${WARP_PORT}"
    socat TCP-LISTEN:"${PROXY_PORT}",bind=0.0.0.0,reuseaddr,fork TCP:127.0.0.1:"${WARP_PORT}" > "${PROXY_LOG_FILE}" 2>&1 &
    PROXY_PID=$!
    echo "Proxy forwarder started with PID $PROXY_PID"
fi

echo "Setup complete. Container is now running."

if [ -n "$PROXY_PID" ]; then
    if ! wait -n "$WARP_PID" "$PROXY_PID"; then
        echo "Error: Background service exited unexpectedly." >&2
        print_diag_info
        exit 1
    fi
else
    if ! wait "$WARP_PID"; then
        echo "Error: warp-svc exited unexpectedly." >&2
        print_diag_info
        exit 1
    fi
fi

echo "Warning: A foreground daemon exited unexpectedly." >&2
print_diag_info
exit 1