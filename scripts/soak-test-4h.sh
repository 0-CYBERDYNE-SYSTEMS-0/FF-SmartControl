#!/usr/bin/env bash
# FarmPal Raspberry Pi soak test. Run on the Pi after provisioning.
# Usage: ./scripts/soak-test-4h.sh  (240 minutes, one sample every 5 minutes)
# SOAK_DURATION_MIN and SOAK_INTERVAL_MIN override those values in whole minutes.
# SOAK_HAL_COOKIE_JAR points to a curl cookie jar from the HAL dashboard login.
# SOAK_RELAY_TEST_URL optionally enables a timed OFF command every 30 minutes.
# Use the HAL control URL for a plug with a test lamp. See the soak checklist.
# Ctrl+C takes a final sample and reports an incomplete run.

set -euo pipefail
export LC_ALL=C

minutes=${SOAK_DURATION_MIN:-240}
interval=${SOAK_INTERVAL_MIN:-5}
if [[ ! $minutes =~ ^[1-9][0-9]{0,7}$ || ! $interval =~ ^[1-9][0-9]{0,7}$ ]]; then
    echo 'SOAK_DURATION_MIN and SOAK_INTERVAL_MIN must be positive whole minutes (up to 8 digits).' >&2
    exit 2
fi

hal_url=http://127.0.0.1:3392
relay_url=${SOAK_RELAY_TEST_URL:-}
if [[ -n $relay_url && ! $relay_url =~ ^http://127\.0\.0\.1:3392/api/hal/devices/[a-zA-Z0-9_.%~-]+/control$ ]]; then
    echo 'SOAK_RELAY_TEST_URL must be the local HAL device control URL.' >&2
    exit 2
fi

csv="$HOME/soak-test-$(date +%F).csv"
if [[ ! -s $csv ]]; then
    echo 'timestamp,cpu_temp_c,cpu_governor,mem_used_mb,mem_avail_mb,disk_free_mb,service_state,service_restarts,estop_active,relay_roundtrip_ms,sensor_reads_ok_1h,uptime_s,error_count' >> "$csv"
fi
printf 'Collecting %s minutes in %s\n' "$minutes" "$csv"

hal_curl=(curl --silent --show-error --fail --max-time 10 --noproxy '*')
if [[ -n ${SOAK_HAL_COOKIE_JAR:-} ]]; then
    hal_curl+=(--cookie "$SOAK_HAL_COOKIE_JAR")
fi

errors=0
threshold_failures=0
interrupted=0
initial_restarts=
initial_invocation=
relay_ms=
read_times=()

record_error() {
    errors=$((errors + 1))
    printf '%s\n' "$1" >&2
}

fail_threshold() {
    threshold_failures=$((threshold_failures + 1))
    record_error "$1"
}

read_cpu_temp() {
    local raw reported
    if { read -r raw < /sys/class/thermal/thermal_zone0/temp; } 2>/dev/null && [[ $raw =~ ^-?[0-9]+$ ]]; then
        awk -v raw="$raw" 'BEGIN { printf "%.3f\n", raw / 1000 }'
    elif reported=$(vcgencmd measure_temp 2>/dev/null) && [[ $reported =~ ^temp=(-?[0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        return 1
    fi
}

check_relay() {
    local csrf='' response ack elapsed
    relay_ms=
    if [[ -n ${SOAK_HAL_COOKIE_JAR:-} ]]; then
        csrf=$(awk '$6 == "farmpal_csrf" { print $7; exit }' "$SOAK_HAL_COOKIE_JAR") || {
            record_error 'relay: could not read the HAL cookie jar'
            return
        }
    fi
    if response=$("${hal_curl[@]}" -H 'Content-Type: application/json' -H "X-CSRF-Token: $csrf" \
        --data '{"action":"off"}' --write-out '\n%{time_total}' "$relay_url"); then
        ack=${response%$'\n'*}
        elapsed=${response##*$'\n'}
        if printf '%s\n' "$ack" | python3 -c 'import json, sys; sys.exit(json.load(sys.stdin).get("ok") is not True)'; then
            relay_ms=$(awk -v seconds="$elapsed" 'BEGIN { printf "%.0f", seconds * 1000 }')
            printf 'relay: OFF acknowledged in %s ms\n' "$relay_ms"
            return
        fi
    fi
    record_error 'relay: OFF command failed'
}

sample() {
    local timestamp temp governor used avail disk state properties restarts invocation estop uptime
    local older_time sample_time=$SECONDS
    local -a recent_reads=()

    timestamp=$(date -u +%FT%TZ) || record_error 'timestamp unavailable'
    if temp=$(read_cpu_temp); then
        if awk -v temp="$temp" 'BEGIN { exit !(temp > 80) }'; then
            fail_threshold "CPU temperature exceeded 80 C ($temp C)"
        fi
    else
        fail_threshold 'CPU temperature unavailable'
    fi
    { read -r governor < /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; } 2>/dev/null || record_error 'CPU governor unavailable'

    used='' avail=''
    read -r used avail < <(awk '
        $1 == "MemTotal:" { total = $2 }
        $1 == "MemAvailable:" { available = $2 }
        END {
            if (total && available != "") printf "%d %d\n", (total - available) / 1024, available / 1024
        }' /proc/meminfo 2>/dev/null) || fail_threshold 'Available memory could not be measured'
    if [[ -n $avail ]] && (( avail < 100 )); then
        fail_threshold "Available memory dropped below 100 MB ($avail MB)"
    fi
    disk=$(df -Pk "$HOME" | awk 'NR == 2 { print int($4 / 1024) }') && [[ -n $disk ]] || record_error 'Free disk space unavailable'
    uptime=
    { read -r uptime _ < /proc/uptime; } 2>/dev/null || record_error 'Pi uptime unavailable'

    state=$(systemctl is-active farmpal) || true
    if [[ $state != active ]]; then
        fail_threshold "FarmPal service state was ${state:-unknown}"
    fi
    properties=$(systemctl show -p NRestarts -p InvocationID farmpal) || properties=
    restarts=$(awk -F= '$1 == "NRestarts" {print $2}' <<< "$properties")
    invocation=$(awk -F= '$1 == "InvocationID" {print $2}' <<< "$properties")
    if [[ ! $restarts =~ ^[0-9]+$ || ! $invocation =~ ^[[:xdigit:]]{32}$ ]]; then
        fail_threshold 'FarmPal restart count or invocation ID unavailable'
    elif [[ -z $initial_invocation ]]; then
        initial_restarts=$restarts
        initial_invocation=$invocation
    elif [[ $restarts != "$initial_restarts" || $invocation != "$initial_invocation" ]]; then
        fail_threshold "FarmPal restarted during this run (NRestarts=$restarts)"
        initial_restarts=$restarts
        initial_invocation=$invocation
    fi

    estop=$("${hal_curl[@]}" "$hal_url/api/hal/estop/status" | python3 -c '
import json, sys
active = json.load(sys.stdin)["estop"]["active"]
if not isinstance(active, bool):
    sys.exit(1)
print(json.dumps(active))
' 2>/dev/null) || record_error 'HAL E-stop status unavailable'
    if "${hal_curl[@]}" "$hal_url/api/hal/state" | python3 -c '
import datetime, json, sys
state = json.load(sys.stdin)
sensors = [device["id"] for device in state["devices"] if device["type"] == "sensor"]
now = datetime.datetime.now(datetime.timezone.utc)
def recent(reading):
    read_at = datetime.datetime.fromisoformat(reading["read_at"].replace("Z", "+00:00"))
    return 0 <= (now - read_at).total_seconds() < 3600 and type(reading["value"]) in (int, float)
snapshots = state["sensorSnapshots"]
sys.exit(not sensors or not all(any(recent(r) for r in snapshots.get(sensor, {}).values()) for sensor in sensors))
' 2>/dev/null; then
        read_times+=("$sample_time")
    else
        record_error 'HAL sensor list unavailable or a sensor has no reading from the last hour'
    fi
    for older_time in ${read_times[@]+"${read_times[@]}"}; do
        if (( sample_time - older_time < 3600 )); then
            recent_reads+=("$older_time")
        fi
    done
    read_times=(${recent_reads[@]+"${recent_reads[@]}"})

    local row=("$timestamp" "$temp" "${governor:-}" "$used" "$avail" "$disk" "${state:-unknown}"
        "$restarts" "$estop" "$relay_ms" "${#read_times[@]}" "${uptime%%.*}" "$errors")
    (IFS=,; printf '%s\n' "${row[*]}" >> "$csv") || fail_threshold "Could not append to $csv"
    relay_ms=
}

trap 'interrupted=1' INT
SECONDS=0
end=$((minutes * 60))
period=$((interval * 60))
next_sample=0
next_relay=1800
[[ -n $relay_url ]] || echo 'relay:skipped'

while (( ! interrupted )); do
    now=$SECONDS
    if [[ -n $relay_url ]] && (( now >= next_relay )); then
        check_relay
        next_relay=$(((now / 1800 + 1) * 1800))
    fi
    if (( now >= next_sample || now >= end )); then
        sample
        next_sample=$(((now / period + 1) * period))
    fi
    if (( now >= end || interrupted )); then
        break
    fi
    wake=$end
    if (( next_sample < wake )); then wake=$next_sample; fi
    if [[ -n $relay_url ]] && (( next_relay < wake )); then wake=$next_relay; fi
    delay=$((wake - SECONDS))
    if (( delay > 0 && ! interrupted )); then
        sleep "$delay" &
        sleeper=$!
        wait "$sleeper" || kill "$sleeper" 2>/dev/null || true
    fi
done

if (( interrupted )); then
    record_error 'Run interrupted before completion'
    sample
fi

printf 'CSV %s\n' "$csv"
if (( threshold_failures || interrupted )); then
    printf 'FAIL (%s threshold failures, %s total errors)\n' "$threshold_failures" "$errors"
    exit 1
fi
printf 'PASS (%s total errors, all service, temperature, and memory checks passed)\n' "$errors"
