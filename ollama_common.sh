#!/usr/bin/env bash

# ==============================================================================
# ollama_common.sh - shared helpers for the Ollama admin tools.
#
# This file is sourced, never executed. Sourcing scripts are expected to:
#   set -uo pipefail
#   source "${SCRIPT_DIR}/ollama_common.sh"
#   trap 'ollama_common_cleanup' EXIT     # only if they create their own trap
#
# 'set -e' is deliberately not used anywhere in these tools: several code paths
# rely on inspecting the exit status of a command that is expected to fail.
# ==============================================================================

[[ -n "${OLLAMA_COMMON_LOADED:-}" ]] && return 0
OLLAMA_COMMON_LOADED=1

OLLAMA_TOOLS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)

# --- Exit codes -------------------------------------------------------------
OLLAMA_EXIT_OK=0
OLLAMA_EXIT_USAGE=1
OLLAMA_EXIT_DEPENDENCY=2
OLLAMA_EXIT_UNREACHABLE=3
OLLAMA_EXIT_PARTIAL=4

# --- Request state (set by api_request) --------------------------------------
API_BODY=""
API_STATUS=""
API_ERROR=""

OLLAMA_API_BASE=""
OLLAMA_API_TIMEOUT="${OLLAMA_API_TIMEOUT:-300}"

# --- Diagnostics ------------------------------------------------------------
warn() { printf 'Warning: %s\n' "$*" >&2; }

die() {
    local code="$1"; shift
    printf 'Error: %s\n' "$*" >&2
    exit "$code"
}

# Guard for options that consume a value, so a missing value cannot cause the
# argument loop to spin forever on a failed 'shift 2'.
need_arg() {
    (( $2 >= 2 )) || die "$OLLAMA_EXIT_USAGE" "Option '$1' requires a value."
}

# True when the argument is a usable extended regular expression. Bash returns
# 2 from =~ for a malformed pattern and 1 for a valid one that simply does not
# match, so only 2 and above indicate a bad pattern. The status has to be read
# immediately: any intervening command, including an 'if', replaces it.
validate_regex() {
    local rc
    [[ "x" =~ $1 ]] 2> /dev/null
    rc=$?
    (( rc <= 1 ))
}

ollama_common_cleanup() { :; }

# Asks a yes/no/all question. The controlling terminal is preferred so that a
# prompt still reaches the user when stdin is a pipe; if there is no terminal,
# answers are read from stdin instead. When neither can supply an answer this
# returns 3 rather than assuming consent, so unattended runs fail loudly
# instead of silently doing nothing or silently proceeding.
# Returns 0 yes, 1 no, 2 all, 3 unable to ask.
CONFIRM_REPLY=""
ollama_confirm() {
    local prompt="${1:-Proceed? [y/N] }"
    CONFIRM_REPLY=""
    if { : < /dev/tty; } 2> /dev/null; then
        read -r -p "$prompt" CONFIRM_REPLY < /dev/tty || CONFIRM_REPLY=""
    else
        printf '%s' "$prompt"
        read -r CONFIRM_REPLY || return 3
    fi
    case "$CONFIRM_REPLY" in
        a|A|all|ALL)  return 2 ;;
        y|Y|yes|YES)  return 0 ;;
        *)            return 1 ;;
    esac
}

# --- API base URL -----------------------------------------------------------
# Accepts OLLAMA_HOST as 'host', 'host:port', or 'scheme://host:port'.
resolve_api_base() {
    local host="${OLLAMA_HOST:-}"
    [[ -z "$host" ]] && host="127.0.0.1:11434"
    [[ "$host" != *"://"* ]] && host="http://${host}"
    # Append the default port only when none was given.
    local scheme="${host%%://*}" rest="${host#*://}"
    if [[ "$rest" != *:* ]]; then
        rest="${rest}:11434"
    fi
    printf '%s' "${scheme}://${rest%/}"
}

# --- HTTP -------------------------------------------------------------------
# api_request <METHOD> <path> [json_body]
# Body is passed to curl on stdin, never on the command line, so secrets are
# not exposed in the process list on a shared machine.
# Sets API_BODY, API_STATUS, API_ERROR. Returns 0 only on a 2xx response.
api_request() {
    local method="$1" path="$2" body="${3-}"
    local url="${OLLAMA_API_BASE}${path}"
    local attempted_auth=0 raw rc

    API_BODY=""; API_STATUS=""; API_ERROR=""

    while :; do
        local -a args=(
            --silent --show-error
            --max-time "$OLLAMA_API_TIMEOUT"
            --write-out $'\n%{http_code}'
            --request "$method"
        )
        if [[ -n "$body" ]]; then
            args+=( --header 'Content-Type: application/json' --data-binary @- )
            raw=$(printf '%s' "$body" | curl "${args[@]}" "$url" 2>/dev/null)
            rc=$?
        else
            raw=$(curl "${args[@]}" "$url" < /dev/null 2>/dev/null)
            rc=$?
        fi

        if (( rc != 0 )); then
            API_ERROR="curl failed (exit $rc) for ${method} ${path}"
            return 1
        fi

        API_STATUS="${raw##*$'\n'}"
        API_BODY="${raw%$'\n'*}"

        case "$API_STATUS" in
            2*)
                return 0
                ;;
            401|403)
                # The proxy declines only privileged operations. Re-authenticate
                # once, in case the IP whitelist lapsed, then retry.
                if (( attempted_auth == 0 )) && [[ -z "${_OLLAMA_IN_AUTH:-}" ]] \
                   && proxy_key_available; then
                    attempted_auth=1
                    ollama_proxy_auth --quiet && continue
                fi
                API_ERROR="HTTP ${API_STATUS} for ${method} ${path} (proxy declined)"
                return 1
                ;;
            *)
                API_ERROR="HTTP ${API_STATUS} for ${method} ${path}"
                return 1
                ;;
        esac
    done
}

api_get() { api_request GET "$1" ""; }
api_post() { api_request POST "$1" "${2-}"; }

# --- Proxy credentials ------------------------------------------------------
proxy_key_paths() {
    printf '%s\n' \
        "${XDG_CONFIG_HOME:-$HOME/.config}/ollama-admin-tools/proxy_key" \
        "${OLLAMA_TOOLS_DIR}/.ollama_proxy_key"
}

proxy_key_available() {
    [[ -n "${OLLAMA_PROXY_KEY:-}" ]] && return 0
    local f
    while read -r f; do
        [[ -f "$f" ]] && return 0
    done < <(proxy_key_paths)
    return 1
}

# Prints the key on stdout. Never log the result.
proxy_key() {
    if [[ -n "${OLLAMA_PROXY_KEY:-}" ]]; then
        printf '%s' "$OLLAMA_PROXY_KEY"
        return 0
    fi
    local f perms
    while read -r f; do
        [[ -f "$f" ]] || continue
        perms=$(stat -c '%a' "$f" 2>/dev/null)
        if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
            warn "Key file $f is mode $perms; run 'chmod 600 $f'."
        fi
        tr -d ' \t\r\n' < "$f"
        return 0
    done < <(proxy_key_paths)
    return 1
}

# Requests a temporary IP whitelist from the proxy. Idempotent.
ollama_proxy_auth() {
    local quiet=false
    [[ "${1:-}" == "--quiet" ]] && quiet=true

    local key payload
    if ! key=$(proxy_key) || [[ -z "$key" ]]; then
        $quiet || warn "No proxy key configured. Searched: $(proxy_key_paths | tr '\n' ' ')"
        return "$OLLAMA_EXIT_DEPENDENCY"
    fi

    # Build the JSON with the key arriving on jq's stdin rather than its argv.
    payload=$(printf '%s' "$key" | jq -Rsc '{key: .}') || return 1
    unset key

    local _OLLAMA_IN_AUTH=1
    if api_request POST /proxy/auth "$payload"; then
        $quiet || printf 'Proxy authentication succeeded.\n'
        return 0
    fi
    $quiet || warn "Proxy authentication failed: ${API_ERROR}"
    return 1
}

# Determines whether privileged operations are currently permitted, using a
# model name that cannot resolve so that nothing is ever downloaded. Only the
# status code is inspected, so this never depends on CLI wording.
# Returns 0 when authorized, 1 when the proxy declined.
proxy_access_ok() {
    local _OLLAMA_IN_AUTH=1
    api_request POST /api/pull '{"model":"__ollama_admin_auth_probe__","stream":false}'
    case "$API_STATUS" in
        401|403) return 1 ;;
        *) return 0 ;;
    esac
}

# --- Preflight --------------------------------------------------------------
# ollama_preflight [--mutating]
ollama_preflight() {
    local mutating=false
    [[ "${1:-}" == "--mutating" ]] && mutating=true

    local -a missing=()
    local cmd
    for cmd in ollama curl jq; do
        command -v "$cmd" > /dev/null 2>&1 || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        die "$OLLAMA_EXIT_DEPENDENCY" \
            "Missing required command(s): ${missing[*]}. Install them and retry."
    fi

    OLLAMA_API_BASE=$(resolve_api_base)

    if ! api_get /api/version; then
        die "$OLLAMA_EXIT_UNREACHABLE" \
            "Cannot reach the Ollama API at ${OLLAMA_API_BASE} (${API_ERROR}). Is the server running, and is OLLAMA_HOST correct?"
    fi

    if $mutating && proxy_key_available; then
        ollama_proxy_auth --quiet \
            || warn "Proxy authentication failed; privileged operations may be declined."
    fi
}

# --- Model dependency map ---------------------------------------------------
# Populates, for every installed model:
#   OLLAMA_INSTALLED[name]    - presence marker
#   OLLAMA_MF_PARENT[name]    - details.parent_model, unvalidated
#   OLLAMA_MF_BLOB[name]      - first 12 chars of the FROM weights-blob digest
#   OLLAMA_MF_PARAMS[name]    - the model's PARAMETER lines, newline separated
#   OLLAMA_BLOB_OWNERS[blob]  - newline separated names sharing that blob
# One /api/show request per model supplies all four.
declare -A OLLAMA_INSTALLED=() OLLAMA_MF_PARENT=() OLLAMA_MF_BLOB=()
declare -A OLLAMA_MF_PARAMS=() OLLAMA_BLOB_OWNERS=()
declare -a OLLAMA_MODELS=()

build_model_maps() {
    local show_progress="${1:-quiet}"

    if ! api_get /api/tags; then
        warn "Could not list models: ${API_ERROR}"
        return 1
    fi
    mapfile -t OLLAMA_MODELS < <(printf '%s' "$API_BODY" | jq -r '[.models // [] | .[].name] | sort | .[]')
    (( ${#OLLAMA_MODELS[@]} > 0 )) || return 0

    local m scanned=0 p_parent p_blob
    for m in "${OLLAMA_MODELS[@]}"; do
        OLLAMA_INSTALLED["$m"]=1
        (( scanned++ ))
        if [[ "$show_progress" == "progress" && "${OLLAMA_TTY:-false}" == true ]]; then
            printf '\r  reading metadata: %d/%d' "$scanned" "${#OLLAMA_MODELS[@]}"
        fi

        if ! api_post /api/show "$(printf '%s' "$m" | jq -Rc '{model: .}')"; then
            warn "Could not read metadata for '$m': ${API_ERROR}"
            OLLAMA_MF_PARENT["$m"]=""; OLLAMA_MF_BLOB["$m"]=""; OLLAMA_MF_PARAMS["$m"]=""
            continue
        fi

        IFS=$'\x1f' read -r p_parent p_blob < <(printf '%s' "$API_BODY" | jq -r '
            [ (.details.parent_model // "-"),
              ((.modelfile // "")
                | [splits("\n")]
                | map(select(startswith("FROM")))
                | (.[0] // "")
                | (capture("sha256[:-](?<d>[0-9a-f]{12})") | .d) // "-") ]
            | join("\u001f")')
        [[ "$p_parent" == "-" ]] && p_parent=""
        [[ "$p_blob" == "-" ]] && p_blob=""

        OLLAMA_MF_PARENT["$m"]="$p_parent"
        OLLAMA_MF_BLOB["$m"]="$p_blob"
        OLLAMA_MF_PARAMS["$m"]=$(printf '%s' "$API_BODY" | jq -r \
            '(.modelfile // "") | [splits("\n")] | map(select(startswith("PARAMETER"))) | join("\n")')

        if [[ -n "$p_blob" ]]; then
            OLLAMA_BLOB_OWNERS["$p_blob"]="${OLLAMA_BLOB_OWNERS[$p_blob]:-}${OLLAMA_BLOB_OWNERS[$p_blob]:+$'\n'}$m"
        fi
    done
    if [[ "$show_progress" == "progress" && "${OLLAMA_TTY:-false}" == true ]]; then
        printf '\r'; tput el 2>/dev/null || printf '%*s\r' 40 ''
    fi
    return 0
}

RESOLVED_PARENT=""
PARENT_REASON=""
PARENT_DETAIL=""

# Identifies the base model a locally created model was built from, accepting
# only conclusive evidence. Results are returned in globals, because a command
# substitution would run this in a subshell and discard the explanation.
# Returns 0 resolved, 1 nothing matched, 2 ambiguous.
resolve_parent() {
    local name="$1"
    RESOLVED_PARENT=""; PARENT_REASON=""; PARENT_DETAIL=""

    local claimed="${OLLAMA_MF_PARENT[$name]:-}"
    if [[ -n "$claimed" && "$claimed" != "$name" && -n "${OLLAMA_INSTALLED[$claimed]:-}" ]]; then
        RESOLVED_PARENT="$claimed"
        PARENT_REASON="parent_model field"
        return 0
    fi

    local blob="${OLLAMA_MF_BLOB[$name]:-}"
    local claim_note=""
    if [[ "$claimed" == "$name" ]]; then
        claim_note="; parent_model refers to itself"
    elif [[ -n "$claimed" ]]; then
        claim_note="; parent_model names '${claimed}', which is not installed"
    fi

    if [[ -z "$blob" ]]; then
        PARENT_DETAIL="no FROM blob digest could be read${claim_note}"
        return 1
    fi

    local -a candidates=() children=()
    local owner
    while IFS= read -r owner; do
        [[ -z "$owner" || "$owner" == "$name" ]] && continue
        # A model naming this one as its parent is a derivative of it, not a
        # base for it. Without this the base of a shared blob could be rebuilt
        # on top of its own derivative.
        if [[ "${OLLAMA_MF_PARENT[$owner]:-}" == "$name" ]]; then
            children+=("$owner")
            continue
        fi
        candidates+=("$owner")
    done <<< "${OLLAMA_BLOB_OWNERS[$blob]:-}"

    if (( ${#candidates[@]} == 1 )); then
        RESOLVED_PARENT="${candidates[0]}"
        PARENT_REASON="shared FROM blob ${blob}"
        return 0
    fi
    if (( ${#candidates[@]} > 1 )); then
        PARENT_DETAIL="blob ${blob} is shared by ${#candidates[@]} candidates: ${candidates[*]}"
        return 2
    fi
    if (( ${#children[@]} > 0 )); then
        PARENT_DETAIL="the only model sharing blob ${blob} is ${children[*]}, which is derived from this one"
        return 1
    fi
    PARENT_DETAIL="blob ${blob} is not shared with any other installed model${claim_note}"
    return 1
}

# --- Formatting -------------------------------------------------------------
# Matches the Ollama CLI: base-1000 units, truncated to an integer at 10 and
# above, one decimal place below that. 22616285024 renders as '22 GB'.
human_bytes() {
    local b="${1:-}"
    if [[ ! "$b" =~ ^[0-9]+$ ]]; then
        printf '%s' "-"
        return 0
    fi
    awk -v b="$b" 'BEGIN {
        split("B KB MB GB TB PB", unit, " ")
        d = 1; i = 1
        while (b >= 1000 * d && i < 6) { d *= 1000; i++ }
        v = b / d
        if (i == 1)        printf "%d %s", v, unit[i]
        else if (v >= 10)  printf "%d %s", int(v), unit[i]
        else               printf "%.1f %s", v, unit[i]
    }'
}

# Converts a parameter-count label such as '307.58M', '31.3B' or '1.2T' into a
# plain integer, so numeric columns sort correctly regardless of unit.
params_to_number() {
    local v="${1:-}"
    awk -v v="$v" 'BEGIN {
        s = toupper(v)
        mult = 1
        if (s ~ /K$/)      mult = 1000
        else if (s ~ /M$/) mult = 1000000
        else if (s ~ /B$/) mult = 1000000000
        else if (s ~ /T$/) mult = 1000000000000
        gsub(/[^0-9.]/, "", s)
        if (s == "") { print 0; exit }
        printf "%.0f", s * mult
    }'
}

# Renders an age in seconds as a compact human string, e.g. '3m', '5h', '12d'.
human_age() {
    local secs="${1:-}"
    if [[ ! "$secs" =~ ^[0-9]+$ ]]; then
        printf '%s' ""
        return 0
    fi
    if   (( secs < 60 ));     then printf '%ds' "$secs"
    elif (( secs < 3600 ));   then printf '%dm' "$(( secs / 60 ))"
    elif (( secs < 86400 ));  then printf '%dh' "$(( secs / 3600 ))"
    else                           printf '%dd' "$(( secs / 86400 ))"
    fi
}

# --- Terminal ---------------------------------------------------------------
# Colours and cursor control are only emitted to a real terminal, so redirected
# or piped output stays free of escape sequences.
setup_term() {
    if [[ -t 1 && -n "${TERM:-}" && "${TERM}" != "dumb" ]] && command -v tput > /dev/null 2>&1; then
        OLLAMA_TTY=true
        BOLD=$(tput bold 2>/dev/null || printf '')
        RESET=$(tput sgr0 2>/dev/null || printf '')
        RED=$(tput setaf 1 2>/dev/null || printf '')
        GREEN=$(tput setaf 2 2>/dev/null || printf '')
        YELLOW=$(tput setaf 3 2>/dev/null || printf '')
        BLUE=$(tput setaf 4 2>/dev/null || printf '')
        DIM=$(tput setaf 240 2>/dev/null || printf '')
    else
        OLLAMA_TTY=false
        BOLD=""; RESET=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; DIM=""
    fi
}

# A filesystem-safe token identifying the current server, used to keep
# per-host state such as measurement caches separate.
host_slug() {
    local base="${OLLAMA_API_BASE:-$(resolve_api_base)}"
    base="${base#*://}"
    printf '%s' "$(printf '%s' "$base" | tr -c 'A-Za-z0-9._-' '_')"
}
