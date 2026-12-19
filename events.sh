#!/bin/bash
# ==========================================================
# events.sh - common BuildPiper "All Events" helper
#
# Source it from any step's build.sh:
#
#     source /opt/buildpiper/shell-functions/events.sh
#     events_init
#
#     events_stage "WORKSPACE VALIDATION" "Workspace Found" "Workspace is available"
#     ...do the work...
#     events_stage "TERRAFORM INIT" "Init Successful" "Terraform initialized"
#     ...do the work...
#
# Each stage is recorded as one event. A stage becomes "Successful"
# when the next stage starts or the script exits cleanly, and "Failed"
# when the script exits non-zero while that stage is active (Reason is
# <STAGE>_FAILED, Message is the last error that was logged).
#
# Events are written to the BuildPiper events panel file:
#     /bp/execution_dir/<EXECUTION_TASK_ID>/<activity_sub_task_code lowercased>_output.json
#     {"events": {"NAME": {"status": "", "reason": "", "message": ""}}}
#
# Public functions
#   events_init                          set up ids, error capture and EXIT trap
#   events_stage NAME REASON MESSAGE     start a stage (finishes the previous one)
#   events_add NAME STATUS REASON MSG    record a single finished event directly
#   events_finish                        mark the active stage Successful
#   events_fail [MESSAGE]                mark the active stage Failed
#   events_publish [verbose]             write all recorded events now
#
# Optional settings (environment variables)
#   EVENTS_OUTPUT_DIR   base dir, default /bp/execution_dir
#   EVENTS_STEP_CODE    file name prefix, default $ACTIVITY_SUB_TASK_CODE
# ==========================================================

# Guard against being sourced twice.
if [ -n "${BP_EVENTS_LIB_LOADED:-}" ]; then
    return 0 2>/dev/null || true
fi
BP_EVENTS_LIB_LOADED="true"

BP_EVENTS=()
BP_EVENT_CUR_NAME=""
BP_EVENT_CUR_REASON=""
BP_EVENT_CUR_MESSAGE=""
BP_EVENT_LAST_ERROR=""
BP_EVENT_EXIT_DONE="false"

# ----------------------------------------------------------
# Logging (uses BuildPiper log functions when available)
# ----------------------------------------------------------

_events_log_info() {
    if declare -F logInfoMessage >/dev/null 2>&1; then
        logInfoMessage "$*"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*"
    fi
}

_events_log_error() {
    if declare -F logErrorMessage >/dev/null 2>&1; then
        logErrorMessage "$*"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" >&2
    fi
}

# ----------------------------------------------------------
# Recording
# ----------------------------------------------------------

# Store one event as a tab separated line: NAME<TAB>STATUS<TAB>REASON<TAB>MESSAGE
_events_record() {
    local name="${1//$'\t'/ }" status="${2//$'\t'/ }" reason="${3//$'\t'/ }" message="${4//$'\t'/ }"
    name="${name//$'\n'/ }"; status="${status//$'\n'/ }"
    reason="${reason//$'\n'/ }"; message="${message//$'\n'/ }"

    # Re-recording the same event replaces the old one.
    local i
    for i in "${!BP_EVENTS[@]}"; do
        if [ "${BP_EVENTS[$i]%%$'\t'*}" = "${name}" ]; then
            BP_EVENTS[$i]="$(printf '%s\t%s\t%s\t%s' "${name}" "${status}" "${reason}" "${message}")"
            return 0
        fi
    done
    BP_EVENTS+=("$(printf '%s\t%s\t%s\t%s' "${name}" "${status}" "${reason}" "${message}")")
}

# ----------------------------------------------------------
# Writing
# ----------------------------------------------------------

_events_python_write() {
    # $1=file, stdin = tab separated events
    python3 -c '
import json, os, sys
path = sys.argv[1]
data = {"events": {}}
if os.path.isfile(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except Exception:
        data = {"events": {}}
if not isinstance(data.get("events"), dict):
    data["events"] = {}
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    name, status, reason, message = (line.split("\t", 3) + ["", "", "", ""])[:4]
    data["events"][name] = {"status": status, "reason": reason, "message": message}
data["events_keys"] = list(data["events"].keys())
with open(path, "w") as f:
    json.dump(data, f, indent=2)
' "$1"
}

_events_jq_write() {
    # $1=file, stdin = tab separated events
    local file="$1" name status reason message
    [ -f "${file}" ] || echo '{"events": {}, "events_keys": []}' > "${file}"
    while IFS=$'\t' read -r name status reason message; do
        [ -n "${name}" ] || continue
        jq --arg e "${name}" --arg s "${status}" --arg r "${reason}" --arg m "${message}" \
            '.events[$e] = {status: $s, reason: $r, message: $m} | .events_keys = (.events | keys_unsorted)' \
            "${file}" > "${file}.tmp" && mv "${file}.tmp" "${file}" || return 1
    done
}

# Write all recorded events. Pass "verbose" to log the outcome.
events_publish() {
    local verbose="${1:-}"
    local task_id="${EXECUTION_TASK_ID:-${GLOBAL_TASK_ID:-}}"
    local step_code="${EVENTS_STEP_CODE:-${ACTIVITY_SUB_TASK_CODE:-}}"
    local out_dir="${EVENTS_OUTPUT_DIR:-/bp/execution_dir}/${task_id}"
    # BuildPiper panel reads "<sub_task_code.lower()>_output.json" (hyphens kept).
    local out_file="${out_dir}/$(printf '%s' "${step_code}" | tr '[:upper:]' '[:lower:]')_output.json"

    if [ -z "${task_id}" ] || [ -z "${step_code}" ]; then
        [ -n "${verbose}" ] && _events_log_error "[EVENTS] EXECUTION_TASK_ID/GLOBAL_TASK_ID or ACTIVITY_SUB_TASK_CODE is not set. Events cannot be published."
        return 0
    fi

    if ! mkdir -p "${out_dir}" 2>/dev/null; then
        [ -n "${verbose}" ] && _events_log_error "[EVENTS] Cannot create output directory: ${out_dir}"
        return 0
    fi

    local rc=1
    if command -v python3 >/dev/null 2>&1; then
        printf '%s\n' "${BP_EVENTS[@]}" | _events_python_write "${out_file}" && rc=0
    elif command -v jq >/dev/null 2>&1; then
        printf '%s\n' "${BP_EVENTS[@]}" | _events_jq_write "${out_file}" && rc=0
    else
        [ -n "${verbose}" ] && _events_log_error "[EVENTS] Neither python3 nor jq is available. Events cannot be published."
        return 0
    fi

    if [ -n "${verbose}" ]; then
        if [ "${rc}" -eq 0 ]; then
            _events_log_info "[EVENTS] ${#BP_EVENTS[@]} event(s) written to ${out_file}"
        else
            _events_log_error "[EVENTS] Failed to write ${out_file}"
        fi
    fi
    return 0
}

# ----------------------------------------------------------
# Stage handling
# ----------------------------------------------------------

events_add() {
    _events_record "$1" "$2" "$3" "$4"
    events_publish
}

events_finish() {
    if [ -n "${BP_EVENT_CUR_NAME}" ]; then
        _events_record "${BP_EVENT_CUR_NAME}" "Successful" "${BP_EVENT_CUR_REASON}" "${BP_EVENT_CUR_MESSAGE}"
        BP_EVENT_CUR_NAME=""
        events_publish
    fi
}

events_fail() {
    local message="${1:-${BP_EVENT_LAST_ERROR:-Stage failed}}"
    if [ -n "${BP_EVENT_CUR_NAME}" ]; then
        local reason="${BP_EVENT_CUR_NAME// /_}_FAILED"
        _events_record "${BP_EVENT_CUR_NAME}" "Failed" "${reason^^}" "${message}"
        BP_EVENT_CUR_NAME=""
        events_publish
    fi
}

# events_stage NAME SUCCESS_REASON SUCCESS_MESSAGE
events_stage() {
    events_finish
    BP_EVENT_CUR_NAME="$1"
    BP_EVENT_CUR_REASON="${2:-}"
    BP_EVENT_CUR_MESSAGE="${3:-}"
}

# ----------------------------------------------------------
# Exit handling
# ----------------------------------------------------------

_events_on_exit() {
    local rc=$?
    set +e +u +E
    trap - ERR

    [ "${BP_EVENT_EXIT_DONE}" = "true" ] && return 0
    BP_EVENT_EXIT_DONE="true"

    if [ "${rc}" -eq 0 ]; then
        events_finish
    else
        events_fail "${BP_EVENT_LAST_ERROR:-Stage failed with exit code ${rc}}"
    fi

    events_publish verbose
}

# Prepare ids, remember the last logged error and publish on exit.
events_init() {
    EXECUTION_TASK_ID="${EXECUTION_TASK_ID:-${GLOBAL_TASK_ID:-}}"
    export EXECUTION_TASK_ID

    # Remember the last error so a Failed event can show it.
    if declare -F logErrorMessage >/dev/null 2>&1 && ! declare -F __events_orig_logErrorMessage >/dev/null 2>&1; then
        eval "$(declare -f logErrorMessage | sed '1s/^logErrorMessage/__events_orig_logErrorMessage/')"
        logErrorMessage() {
            BP_EVENT_LAST_ERROR="$*"
            __events_orig_logErrorMessage "$@"
        }
    fi

    # Keep any EXIT trap the step already has.
    local existing
    existing="$(trap -p EXIT | sed -E "s/^trap -- '(.*)' EXIT$/\1/")"
    if [ -n "${existing}" ]; then
        trap "_events_on_exit; ${existing}" EXIT
    else
        trap '_events_on_exit' EXIT
    fi

    _events_log_info "[EVENTS] task id: ${EXECUTION_TASK_ID:-<not set>}, step code: ${EVENTS_STEP_CODE:-${ACTIVITY_SUB_TASK_CODE:-<not set>}}, jq: $(command -v jq >/dev/null 2>&1 && echo yes || echo no), python3: $(command -v python3 >/dev/null 2>&1 && echo yes || echo no)"
}
