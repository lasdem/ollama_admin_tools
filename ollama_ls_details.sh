#!/usr/bin/env bash

# ---
# ollama_ls_details.sh - v6.0
#
# A utility script to display a detailed list of Ollama models: architecture,
# parameters, quantization, disk size, maximum and in-use context length,
# VRAM usage and processor placement.
#
# All model data is read from the Ollama HTTP API. Static metadata comes from a
# single /api/tags request; VRAM and in-use context are measured by loading a
# model via /api/generate with an empty prompt (which generates no tokens), or
# via /api/embed for embedding models, and then reading /api/ps.
#
# On a shared server the measurable values reflect the whole server's state, so
# a model already resident is reported as observed rather than measured, and is
# never loaded or evicted by this script.
# ---

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
if [[ ! -f "${SCRIPT_DIR}/ollama_common.sh" ]]; then
    printf 'Error: required file %s/ollama_common.sh is missing.\n' "$SCRIPT_DIR" >&2
    exit 2
fi
# shellcheck source=ollama_common.sh
source "${SCRIPT_DIR}/ollama_common.sh"

# --- User Configuration ---
KEEPALIVE_DURATION="5s"
LOAD_TIMEOUT=300

# --- Help Menu Function ---
show_help() {
cat << EOF
A utility script to display a detailed list of Ollama models.

USAGE:
  $0 [OPTIONS] [PATTERN]

OPTIONS:
  -p, --pattern <regex>   Filter models by extended regular expression (matched
                          against the model name).
  -s, --sort <COLUMN>     Sort by column: NAME, ARCH, PARAMS, QUANT, DISK, CTX,
                          VRAM, PROCESSOR. Default order is newest first.
  --reverse               Reverse the sort order.
  --quick                 Skip loading models. Cached and already-resident
                          values are still shown.
  --timeout <seconds>     Maximum time to wait for one model to load
                          (default: ${LOAD_TIMEOUT}).
  --no-progress           Disable the interactive display and animations.
  --no-cache              Ignore the cache and do not write to it.
  --prune-cache           Remove cache entries for models that are no longer
                          installed, then exit.
  --clear-cache           Delete the cache for this server, then exit.
  -h, --help              Display this help menu and exit.

ARGUMENTS:
  [PATTERN]               (Optional) Same as --pattern.

COLUMNS:
  CTX(USED), VRAM and PROCESSOR are colour-coded by origin: green for measured
  by this run, yellow for a model that was already loaded on the server, dim for
  values restored from cache and red where the measurement failed. A key for the
  origins present is printed below the table. AGE gives the age of a cached
  measurement.

  A yellow row is not an error. It means the model was already resident, so its
  context and VRAM reflect whoever loaded it rather than this run's defaults,
  and the script leaves it untouched instead of evicting it.

EXIT CODES:
  0 success, 1 usage error, 2 missing dependency, 3 server unreachable,
  4 one or more models could not be measured.
EOF
}

# --- Argument & Mode Parsing ---
INTERACTIVE_MODE=true
USE_CACHE=true
QUICK_MODE=false
SORT_COL=""
SORT_REVERSE=false
PATTERN=""
PRUNE_CACHE=false
CLEAR_CACHE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit "$OLLAMA_EXIT_OK" ;;
    -p|--pattern) need_arg "$1" $#; PATTERN="$2"; shift 2 ;;
    -s|--sort) need_arg "$1" $#; SORT_COL="$2"; shift 2 ;;
    --timeout) need_arg "$1" $#; LOAD_TIMEOUT="$2"; shift 2 ;;
    --reverse) SORT_REVERSE=true; shift ;;
    --quick) QUICK_MODE=true; shift ;;
    --no-progress) INTERACTIVE_MODE=false; shift ;;
    --no-cache) USE_CACHE=false; shift ;;
    --prune-cache) PRUNE_CACHE=true; shift ;;
    --clear-cache) CLEAR_CACHE=true; shift ;;
    -*) printf 'Error: Unrecognized option %s\n\n' "$1" >&2; show_help >&2; exit "$OLLAMA_EXIT_USAGE" ;;
    *)
      if [[ -n "$PATTERN" ]]; then
        die "$OLLAMA_EXIT_USAGE" "Only one pattern can be specified."
      fi
      PATTERN="$1"; shift ;;
  esac
done

if [[ -n "$SORT_COL" ]]; then
  case "${SORT_COL^^}" in
    NAME|ARCH|PARAMS|QUANT|DISK|CTX|VRAM|PROCESSOR) SORT_COL="${SORT_COL^^}" ;;
    *) die "$OLLAMA_EXIT_USAGE" "Invalid --sort column '$SORT_COL'. Use: NAME, ARCH, PARAMS, QUANT, DISK, CTX, VRAM, PROCESSOR." ;;
  esac
fi

if [[ ! "$LOAD_TIMEOUT" =~ ^[0-9]+$ ]] || (( LOAD_TIMEOUT < 1 )); then
  die "$OLLAMA_EXIT_USAGE" "--timeout must be a positive number of seconds."
fi

# Validate the pattern once, so an invalid regex fails cleanly rather than
# once per model. The pattern is only ever used as a bash ERE, never evaluated.
if [[ -n "$PATTERN" ]]; then
  validate_regex "$PATTERN" \
    || die "$OLLAMA_EXIT_USAGE" "Invalid regular expression: $PATTERN"
fi

setup_term
$OLLAMA_TTY || INTERACTIVE_MODE=false

# --- State ---
# Initialised explicitly: 'declare -a x' alone leaves the array unset, which
# trips 'set -u' when no model matches the filter and nothing is ever appended.
declare -a names=() ids=() arch_list=() param_list=() quant_list=()
declare -a disk_bytes=() max_contexts=() used_contexts=() vram_bytes=() processors=()
declare -a load_sources=() meas_epochs=() modified_ats=()
declare -a resolved_indices=() pending_indices=()
declare -a self_loaded=()
declare -a TEMP_FILES=()
RENDER_FIRST_CALL=true
LOAD_PID=""
FAILED_COUNT=0

# --- Loading ----------------------------------------------------------------
# Brings a model into memory without producing any output, or releases it when
# keep_alive is 0. Embedding models have no completion capability and answer
# /api/generate with HTTP 400, so they are loaded through /api/embed instead.
# Only that one status is retried: a timeout or transport error must not be
# spent a second time.
request_load() {
    local name="$1" keep_alive="$2"
    if api_post /api/generate "$(printf '%s' "$name" | jq -Rc --arg ka "$keep_alive" \
        '{model: ., prompt: "", keep_alive: $ka, stream: false}')" > /dev/null 2>&1
    then
        return 0
    fi
    [[ "$API_STATUS" == "400" ]] || return 1
    api_post /api/embed "$(printf '%s' "$name" | jq -Rc --arg ka "$keep_alive" \
        '{model: ., input: "", keep_alive: $ka}')" > /dev/null 2>&1
}

# --- Cleanup and interrupt handling ---
restore_terminal() {
    if [[ "${OLLAMA_TTY:-false}" == true ]]; then
        tput cnorm 2>/dev/null || true
    fi
}

on_exit() {
    restore_terminal
    (( ${#TEMP_FILES[@]} > 0 )) && rm -f "${TEMP_FILES[@]}"
    ollama_common_cleanup
}

# Leaves the cursor on a fresh line below the rendered table, so later output
# does not overwrite it.
move_below_table() {
    if $INTERACTIVE_MODE && [[ "$RENDER_FIRST_CALL" == false ]]; then
        tput rc 2>/dev/null || true
        tput cud $(( ${#names[@]} + 1 )) 2>/dev/null || true
        tput cr 2>/dev/null || true
        printf '\n'
    fi
}

on_interrupt() {
    # Further interrupts must not cut cleanup short.
    trap '' INT
    if [[ -n "$LOAD_PID" ]] && kill -0 "$LOAD_PID" 2>/dev/null; then
        kill "$LOAD_PID" 2>/dev/null || true
    fi
    move_below_table
    printf 'Cancelled by user.\n'

    # Release only models this run loaded, so a model another user left
    # resident is never evicted.
    if (( ${#self_loaded[@]} > 0 )); then
        OLLAMA_API_TIMEOUT=15
        printf 'Releasing %d model(s) loaded by this run...\n' "${#self_loaded[@]}"
        local m
        for m in "${self_loaded[@]}"; do
            request_load "$m" 0 || true
        done
    fi
    restore_terminal
    exit 130
}

trap on_exit EXIT
trap on_interrupt INT

# --- Cache -----------------------------------------------------------------
# Measurement cache, one file per server so values from one host are never
# shown for another. Tab separated, matched on exact fields:
#   id <TAB> max_ctx <TAB> vram_bytes <TAB> processor <TAB> used_ctx <TAB> epoch
CACHE_FILE=""
META_CACHE_FILE=""
LEGACY_CACHE="${SCRIPT_DIR}/ollama_details.cache"

init_cache_paths() {
    local slug
    slug=$(host_slug)
    CACHE_FILE="${SCRIPT_DIR}/ollama_details.${slug}.cache"
    META_CACHE_FILE="${SCRIPT_DIR}/ollama_meta.${slug}.cache"
}

# Converts a legacy display string such as '65 GB' back into bytes. The
# round trip through human_bytes is stable, so migrated rows still render
# exactly as they did before.
size_string_to_bytes() {
    awk -v s="$1" 'BEGIN {
        n = s + 0
        mult = 1
        if (s ~ /KB|KiB/)      mult = 1000
        else if (s ~ /MB|MiB/) mult = 1000000
        else if (s ~ /GB|GiB/) mult = 1000000000
        else if (s ~ /TB|TiB/) mult = 1000000000000
        printf "%.0f", n * mult
    }'
}

# One-time import of the pre-v6.0 cache, which was not host scoped and so
# gives no clue which server its measurements came from. Only rows whose model
# ID is installed here are imported, so measurements taken on one server cannot
# resurface on another. The legacy file is left in place, because a different
# server may still have rows to claim from it.
# Usage: migrate_legacy_cache <file-of-installed-ids>
migrate_legacy_cache() {
    [[ -f "$LEGACY_CACHE" ]] || return 0
    [[ -f "$CACHE_FILE" ]] && return 0

    local installed_ids="$1" tmp imported
    tmp=$(mktemp "${CACHE_FILE}.XXXXXX") || return 0

    awk -v ids_file="$installed_ids" '
        BEGIN {
            while ((getline id < ids_file) > 0) installed[id] = 1
            FS = ":"
        }
        # Legacy layout: id:params:quant:maxctx:disk:vram:processor:usedctx
        NF == 8 && $1 ~ /^[0-9a-f]{12}$/ && $4 ~ /^[0-9]+$/ && ($1 in installed) {
            n = $6 + 0
            mult = 1
            if ($6 ~ /KB/)      mult = 1000
            else if ($6 ~ /MB/) mult = 1000000
            else if ($6 ~ /GB/) mult = 1000000000
            else if ($6 ~ /TB/) mult = 1000000000000
            printf "%s\t%s\t%.0f\t%s\t%s\t0\n", $1, $4, n * mult, $7, $8
        }
    ' "$LEGACY_CACHE" > "$tmp"

    imported=$(wc -l < "$tmp")
    if (( imported > 0 )); then
        mv "$tmp" "$CACHE_FILE"
        printf 'Imported %d cached measurement(s) for this server from %s.\n' \
            "$imported" "$(basename "$LEGACY_CACHE")" >&2
    else
        rm -f "$tmp"
    fi
}

cache_lookup() {
    [[ -f "$CACHE_FILE" ]] || return 1
    local found
    found=$(awk -F'\t' -v id="$1" -v mc="$2" '
        $1 == id && $2 == mc {
            printf "%s\t%s\t%s\t%s\n",
                ($3 == "" ? "0" : $3), ($4 == "" ? "-" : $4),
                ($5 == "" ? "-" : $5), ($6 == "" ? "0" : $6)
            exit
        }' "$CACHE_FILE")
    [[ -n "$found" ]] || return 1
    printf '%s' "$found"
}

cache_store() {
    local id="$1" maxctx="$2" vram="$3" proc="$4" usedctx="$5" epoch="$6"
    local tmp
    tmp=$(mktemp "${CACHE_FILE}.XXXXXX") || return 1
    if [[ -f "$CACHE_FILE" ]]; then
        awk -F'\t' -v id="$id" -v mc="$maxctx" \
            '!($1 == id && $2 == mc)' "$CACHE_FILE" > "$tmp"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$maxctx" "$vram" "$proc" "$usedctx" "$epoch" >> "$tmp"
    mv "$tmp" "$CACHE_FILE"
}

meta_lookup() {
    [[ -f "$META_CACHE_FILE" ]] || return 1
    local found
    found=$(awk -F'\t' -v id="$1" '$1 == id { print $2; exit }' "$META_CACHE_FILE")
    [[ -n "$found" ]] || return 1
    printf '%s' "$found"
}

meta_store() {
    printf '%s\t%s\n' "$1" "$2" >> "$META_CACHE_FILE"
}

# --- Rendering -------------------------------------------------------------
print_progress_bar() {
    local current=$1 total=$2
    local percentage=0
    (( total > 0 )) && percentage=$(( current * 100 / total ))
    local filled_len=$(( percentage * 40 / 100 ))
    local empty_len=$(( 40 - filled_len ))
    local filled_bar empty_bar
    filled_bar=$(printf "%${filled_len}s" | tr ' ' '#')
    empty_bar=$(printf "%${empty_len}s" | tr ' ' '-')
    if [[ "${OLLAMA_TTY:-false}" == true ]]; then
        tput cr; tput el
    fi
    printf "${GREEN}Progress: [%s%s] %d%% (%d/%d)${RESET}" \
        "$filled_bar" "$empty_bar" "$percentage" "$current" "$total"
}

aligned_spinners() {
    local pid_to_watch=$1 used_ctx_col=$2 vram_col=$3 proc_col=$4
    local spin_chars="/-\\|" i=0 char
    while kill -0 "$pid_to_watch" 2>/dev/null; do
        i=$(( (i + 1) % 4 )); char="${spin_chars:$i:1}"
        tput hpa "$used_ctx_col"; printf "${YELLOW}%s${RESET}" "$char"
        tput hpa "$vram_col";     printf "${YELLOW}%s${RESET}" "$char"
        tput hpa "$proc_col";     printf "${YELLOW}%s${RESET}" "$char"
        sleep 0.1
    done
}

source_colour() {
    case "$1" in
        cached)   printf '%s' "$DIM" ;;
        measured) printf '%s' "$GREEN" ;;
        observed) printf '%s' "$YELLOW" ;;
        failed)   printf '%s' "$RED" ;;
        *)        printf '%s' "" ;;
    esac
}

row_age() {
    local i="$1"
    case "${load_sources[$i]}" in
        measured|observed) printf '%s' "now" ;;
        cached)
            local e="${meas_epochs[$i]}"
            if [[ "$e" =~ ^[0-9]+$ ]] && (( e > 0 )); then
                human_age $(( $(date +%s) - e ))
            else
                printf '%s' "?"
            fi ;;
        *) printf '%s' "-" ;;
    esac
}

print_header() {
    printf "${BOLD}${YELLOW}%-*s %-*s %-*s %-*s %-*s %-*s %-*s %-10s %-10s %-15s %-5s${RESET}\n" \
        "$W_NAME" "NAME" "$W_ID" "ID" "$W_ARCH" "ARCH" "$W_PARAMS" "PARAMS" \
        "$W_QUANT" "QUANT" "$W_DISK" "DISK" "$W_CTX" "CTX(MAX)" \
        "CTX(USED)" "VRAM" "PROCESSOR" "AGE"
}

print_row() {
    local i="$1" colour disk vram used proc age
    colour=$(source_colour "${load_sources[$i]}")
    disk=$(human_bytes "${disk_bytes[$i]}")
    if [[ "${load_sources[$i]}" == "pending" ]]; then
        used="-"; vram="-"; proc="-"
    elif [[ "${load_sources[$i]}" == "failed" ]]; then
        # Nothing was measured, so the zero byte counter is not a reading.
        used="?"; vram="?"; proc="unavailable"
    else
        used="${used_contexts[$i]}"
        vram=$(human_bytes "${vram_bytes[$i]}")
        proc="${processors[$i]}"
    fi
    age=$(row_age "$i")

    printf "${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s " \
        "$W_NAME" "${names[$i]}" "$W_ID" "${ids[$i]}" "$W_ARCH" "${arch_list[$i]}" \
        "$W_PARAMS" "${param_list[$i]}" "$W_QUANT" "${quant_list[$i]}" \
        "$W_DISK" "$disk" "$W_CTX" "${max_contexts[$i]}"
    printf "%s%-10s%s %s%-10s%s %s%-15s%s %s%-5s%s\n" \
        "$colour" "$used" "$RESET" \
        "$colour" "$vram" "$RESET" \
        "$colour" "$proc" "$RESET" \
        "$colour" "$age" "$RESET"
}

# The three measured columns are colour coded by where their values came from.
# Without a key the yellow of an already-resident model reads like a warning,
# so name every origin that actually occurs in the table.
print_legend() {
    [[ "${OLLAMA_TTY:-false}" == true ]] || return 0

    local -A seen=()
    local i
    for i in "${!names[@]}"; do seen["${load_sources[$i]}"]=1; done

    local -a parts=()
    [[ -n "${seen[measured]:-}" ]] && parts+=("${GREEN}measured now${RESET}")
    [[ -n "${seen[observed]:-}" ]] && parts+=("${YELLOW}already loaded on the server${RESET}")
    [[ -n "${seen[cached]:-}" ]]   && parts+=("${DIM}from cache${RESET}")
    [[ -n "${seen[failed]:-}" ]]   && parts+=("${RED}could not be measured${RESET}")
    [[ -n "${seen[pending]:-}" ]]  && parts+=("- not measured")
    (( ${#parts[@]} > 0 )) || return 0

    local line="" p
    for p in "${parts[@]}"; do
        line+="${line:+   }${p}"
    done
    printf 'CTX(USED), VRAM and PROCESSOR: %s\n' "$line"
}

render_table() {
    local total=${#names[@]} resolved_count=0 i
    for i in "${!names[@]}"; do
        [[ "${load_sources[$i]}" != "pending" ]] && (( resolved_count++ )) || true
    done

    if $INTERACTIVE_MODE; then
        if [[ "$RENDER_FIRST_CALL" == true ]]; then
            RENDER_FIRST_CALL=false
        else
            tput rc
            tput ed
        fi
    fi

    print_header
    for i in "${resolved_indices[@]}"; do print_row "$i"; done
    for i in "${pending_indices[@]}"; do print_row "$i"; done
    print_progress_bar "$resolved_count" "$total"

    if $INTERACTIVE_MODE; then
        tput cuu $(( total + 1 ))
        # cuu preserves the column, which would otherwise leave the saved
        # position at the end of the progress bar instead of the line start.
        tput cr
        tput sc
    fi
}

# --- Sorting ---------------------------------------------------------------
get_sort_key() {
    local col="$1" i="$2"
    case "$col" in
        NAME)      printf '%s' "${names[$i]}" ;;
        ARCH)      printf '%s' "${arch_list[$i]}" ;;
        QUANT)     printf '%s' "${quant_list[$i]}" ;;
        PROCESSOR) printf '%s' "${processors[$i]}" ;;
        PARAMS)    printf '%020d' "$(params_to_number "${param_list[$i]}")" ;;
        DISK)      printf '%020d' "${disk_bytes[$i]:-0}" ;;
        CTX)       printf '%020d' "${max_contexts[$i]:-0}" ;;
        VRAM)      printf '%020d' "${vram_bytes[$i]:-0}" ;;
        *)         printf '%s' "" ;;
    esac
}

sort_indices_by_column() {
    local idx
    local -a sort_args=(-t$'\t' '-k1,1')
    [[ "$SORT_REVERSE" == true ]] && sort_args+=(-r)
    for idx in "$@"; do
        printf '%s\t%d\n' "$(get_sort_key "$SORT_COL" "$idx")" "$idx"
    done | LC_ALL=C sort "${sort_args[@]}" | cut -f2
}

# --- Data acquisition ------------------------------------------------------
ps_snapshot() {
    if api_get /api/ps; then
        printf '%s' "$API_BODY"
    else
        printf '%s' '{"models":[]}'
    fi
}

# Extracts "size_vram<TAB>size<TAB>context_length" for one model, or nothing.
ps_entry_for() {
    printf '%s' "$1" | jq -r --arg n "$2" '
        .models // [] | map(select(.name == $n)) | .[0]
        | if . == null then empty
          else "\(.size_vram // 0)\t\(.size // 0)\t\(.context_length // 0)"
          end'
}

compute_processor() {
    local vram="$1" total="$2"
    awk -v v="$vram" -v t="$total" 'BEGIN {
        if (t <= 0)      { print "-";          exit }
        if (v <= 0)      { print "100% CPU";   exit }
        if (v >= t)      { print "100% GPU";   exit }
        gpu = int(v * 100 / t + 0.5)
        if (gpu < 1)  gpu = 1
        if (gpu > 99) gpu = 99
        printf "%d%%/%d%% CPU/GPU", 100 - gpu, gpu
    }'
}

# --- Main ------------------------------------------------------------------
ollama_preflight
init_cache_paths

if $CLEAR_CACHE; then
    rm -f "$CACHE_FILE" "$META_CACHE_FILE"
    printf 'Cleared cache for %s.\n' "$(host_slug)"
    exit "$OLLAMA_EXIT_OK"
fi

if ! api_get /api/tags; then
    die "$OLLAMA_EXIT_UNREACHABLE" "Could not list models: ${API_ERROR}"
fi
TAGS_JSON="$API_BODY"

# Default order is newest first, matching 'ollama ls'.
# Every field gets a non-empty fallback: bash treats tab as IFS whitespace, so
# a run of tabs would collapse and shift every later field left.
mapfile -t tag_rows < <(printf '%s' "$TAGS_JSON" | jq -r '
    [ .models // [] | .[] ]
    | sort_by(.modified_at) | reverse
    | .[]
    | [ (.name // "-"),
        (.digest // "-" | .[0:12]),
        (.details.family // "-"),
        (.details.parameter_size // "-"),
        (.details.quantization_level // "-"),
        (.size // 0 | tostring),
        (.details.context_length // 0 | tostring),
        (.modified_at // "-") ]
    | @tsv')

INSTALLED_IDS_FILE=$(mktemp) || die "$OLLAMA_EXIT_PARTIAL" "Could not create a temporary file."
TEMP_FILES+=("$INSTALLED_IDS_FILE")
printf '%s\n' "${tag_rows[@]}" | cut -f2 > "$INSTALLED_IDS_FILE"

$USE_CACHE && migrate_legacy_cache "$INSTALLED_IDS_FILE"

if $PRUNE_CACHE; then
    if [[ ! -f "$CACHE_FILE" ]]; then
        printf 'No cache to prune for %s.\n' "$(host_slug)"
        exit "$OLLAMA_EXIT_OK"
    fi
    before=$(wc -l < "$CACHE_FILE")
    tmp=$(mktemp "${CACHE_FILE}.XXXXXX")
    awk -F'\t' 'NR == FNR { keep[$1] = 1; next } ($1 in keep)' "$INSTALLED_IDS_FILE" "$CACHE_FILE" > "$tmp"
    after=$(wc -l < "$tmp")
    mv "$tmp" "$CACHE_FILE"
    printf 'Pruned %d stale entr%s (%d remaining).\n' \
        "$(( before - after ))" "$([[ $(( before - after )) -eq 1 ]] && printf 'y' || printf 'ies')" "$after"
    exit "$OLLAMA_EXIT_OK"
fi

W_NAME=4; W_ID=2; W_ARCH=4; W_PARAMS=6; W_QUANT=5; W_CTX=8; W_DISK=4

for row in "${tag_rows[@]}"; do
    IFS=$'\t' read -r r_name r_id r_arch r_params r_quant r_size r_ctx r_mod <<< "$row"
    [[ -z "$r_name" ]] && continue
    if [[ -n "$PATTERN" ]] && ! [[ "$r_name" =~ $PATTERN ]]; then
        continue
    fi

    # /api/tags omits context_length for some models; fall back to /api/show
    # and remember the answer, since it cannot change for a given digest.
    if [[ "$r_ctx" == "0" || -z "$r_ctx" || "$r_ctx" == "null" ]]; then
        if $USE_CACHE && r_ctx=$(meta_lookup "$r_id"); then
            :
        else
            r_ctx=""
            if api_post /api/show "$(printf '%s' "$r_name" | jq -Rc '{model: .}')"; then
                r_ctx=$(printf '%s' "$API_BODY" | jq -r '
                    (.model_info // {}) | to_entries
                    | map(select(.key | endswith(".context_length")))
                    | (.[0].value // "") | tostring')
            fi
            [[ "$r_ctx" == "null" ]] && r_ctx=""
            if [[ -n "$r_ctx" ]] && $USE_CACHE; then
                meta_store "$r_id" "$r_ctx"
            fi
        fi
    fi
    [[ -z "$r_ctx" ]] && r_ctx="-"

    names+=("$r_name"); ids+=("$r_id"); arch_list+=("$r_arch")
    param_list+=("$r_params"); quant_list+=("$r_quant")
    disk_bytes+=("$r_size"); max_contexts+=("$r_ctx"); modified_ats+=("$r_mod")
    used_contexts+=("-"); vram_bytes+=("0"); processors+=("-")
    load_sources+=("pending"); meas_epochs+=("0")

    disk_str=$(human_bytes "$r_size")
    (( ${#r_name}    > W_NAME ))   && W_NAME=${#r_name}
    (( ${#r_id}      > W_ID ))     && W_ID=${#r_id}
    (( ${#r_arch}    > W_ARCH ))   && W_ARCH=${#r_arch}
    (( ${#r_params}  > W_PARAMS )) && W_PARAMS=${#r_params}
    (( ${#r_quant}   > W_QUANT ))  && W_QUANT=${#r_quant}
    (( ${#r_ctx}     > W_CTX ))    && W_CTX=${#r_ctx}
    (( ${#disk_str}  > W_DISK ))   && W_DISK=${#disk_str}
    true
done

if (( ${#names[@]} == 0 )); then
    if [[ -n "$PATTERN" ]]; then
        printf "No models found matching pattern: '%s'\n" "$PATTERN"
    else
        printf 'No models found.\n'
    fi
    exit "$OLLAMA_EXIT_OK"
fi

(( W_NAME++ )); (( W_ID++ )); (( W_ARCH++ )); (( W_PARAMS++ ))
(( W_QUANT++ )); (( W_DISK++ )); (( W_CTX++ ))
USED_CTX_COL_POS=$(( W_NAME + W_ID + W_ARCH + W_PARAMS + W_QUANT + W_DISK + W_CTX + 7 ))
VRAM_COL_POS=$(( USED_CTX_COL_POS + 11 ))
PROC_COL_POS=$(( VRAM_COL_POS + 11 ))
# Printed width of one row, derived from the format string in print_row: the
# seven variable columns, the fixed 10/10/15/5 columns, and ten separators.
TABLE_WIDTH=$(( W_NAME + W_ID + W_ARCH + W_PARAMS + W_QUANT + W_DISK + W_CTX + 10 + 10 + 15 + 5 + 10 ))

# In-place redrawing depends on every row occupying exactly one visible line.
# If the table is taller than the window it scrolls, and if it is wider the
# rows wrap; either way the saved cursor position stops matching the rows, so
# fall back to plain output.
if $INTERACTIVE_MODE; then
    term_lines=$(tput lines 2>/dev/null || printf '24')
    term_cols=$(tput cols 2>/dev/null || printf '80')
    if (( ${#names[@]} + 2 > term_lines )) || (( TABLE_WIDTH > term_cols )); then
        INTERACTIVE_MODE=false
    fi
fi

# Anything already resident is reported without touching it.
PS_JSON=$(ps_snapshot)
for i in "${!names[@]}"; do
    entry=$(ps_entry_for "$PS_JSON" "${names[$i]}")
    if [[ -n "$entry" ]]; then
        IFS=$'\t' read -r e_vram e_size e_ctx <<< "$entry"
        vram_bytes[$i]="$e_vram"
        processors[$i]=$(compute_processor "$e_vram" "$e_size")
        used_contexts[$i]="$e_ctx"
        load_sources[$i]="observed"
        meas_epochs[$i]=$(date +%s)
    elif $USE_CACHE && cached=$(cache_lookup "${ids[$i]}" "${max_contexts[$i]}"); then
        IFS=$'\t' read -r c_vram c_proc c_used c_epoch <<< "$cached"
        vram_bytes[$i]="$c_vram"
        processors[$i]="$c_proc"
        used_contexts[$i]="$c_used"
        load_sources[$i]="cached"
        meas_epochs[$i]="${c_epoch:-0}"
    fi
done

SORT_IS_STATIC=true
[[ "$SORT_COL" == "VRAM" || "$SORT_COL" == "PROCESSOR" ]] && SORT_IS_STATIC=false

if [[ -z "$SORT_COL" ]]; then
    # Already ordered newest first by the jq query above.
    if [[ "$SORT_REVERSE" == true ]]; then
        mapfile -t resolved_indices < <(printf '%s\n' "${!names[@]}" | tac)
    else
        resolved_indices=("${!names[@]}")
    fi
    pending_indices=()
elif $SORT_IS_STATIC; then
    mapfile -t resolved_indices < <(sort_indices_by_column "${!names[@]}")
    pending_indices=()
else
    resolved_indices=(); pending_indices=()
    for i in "${!names[@]}"; do
        if [[ "${load_sources[$i]}" != "pending" ]]; then
            resolved_indices+=("$i")
        else
            pending_indices+=("$i")
        fi
    done
    if (( ${#resolved_indices[@]} > 0 )); then
        mapfile -t resolved_indices < <(sort_indices_by_column "${resolved_indices[@]}")
    fi
fi

if $INTERACTIVE_MODE; then
    tput civis
    tput sc
    render_table
fi

if ! $QUICK_MODE; then
    declare -a to_load=()
    if $SORT_IS_STATIC; then
        for i in "${resolved_indices[@]}"; do
            [[ "${load_sources[$i]}" == "pending" ]] && to_load+=("$i") || true
        done
    else
        to_load=("${pending_indices[@]}")
    fi

    OLLAMA_API_TIMEOUT="$LOAD_TIMEOUT"

    for i in "${to_load[@]}"; do
        name="${names[$i]}"

        if $INTERACTIVE_MODE; then
            tput rc
            if $SORT_IS_STATIC; then
                line_off=1
                for idx in "${resolved_indices[@]}"; do
                    [[ "$idx" -eq "$i" ]] && break
                    (( line_off++ )) || true
                done
                tput cud "$line_off"
            else
                tput cud $(( 1 + ${#resolved_indices[@]} ))
            fi
            tput hpa "$USED_CTX_COL_POS"
        fi

        request_load "$name" "$KEEPALIVE_DURATION" &
        LOAD_PID=$!
        if $INTERACTIVE_MODE; then
            aligned_spinners "$LOAD_PID" "$USED_CTX_COL_POS" "$VRAM_COL_POS" "$PROC_COL_POS"
        fi
        wait "$LOAD_PID"
        load_rc=$?
        LOAD_PID=""

        if (( load_rc == 0 )); then
            self_loaded+=("$name")
        fi

        entry=""
        for _ in {1..10}; do
            entry=$(ps_entry_for "$(ps_snapshot)" "$name")
            [[ -n "$entry" ]] && break
            sleep 0.2
        done

        if [[ -n "$entry" ]]; then
            IFS=$'\t' read -r e_vram e_size e_ctx <<< "$entry"
            vram_bytes[$i]="$e_vram"
            processors[$i]=$(compute_processor "$e_vram" "$e_size")
            used_contexts[$i]="$e_ctx"
            load_sources[$i]="measured"
            meas_epochs[$i]=$(date +%s)
            if $USE_CACHE; then
                cache_store "${ids[$i]}" "${max_contexts[$i]}" \
                    "$e_vram" "${processors[$i]}" "$e_ctx" "${meas_epochs[$i]}"
            fi
        else
            used_contexts[$i]="?"
            processors[$i]="unavailable"
            load_sources[$i]="failed"
            (( FAILED_COUNT++ )) || true
        fi

        if ! $SORT_IS_STATIC; then
            new_pending=()
            for idx in "${pending_indices[@]}"; do
                [[ "$idx" != "$i" ]] && new_pending+=("$idx") || true
            done
            pending_indices=("${new_pending[@]}")
            resolved_indices+=("$i")
            mapfile -t resolved_indices < <(sort_indices_by_column "${resolved_indices[@]}")
        fi

        $INTERACTIVE_MODE && render_table
    done
fi

if $INTERACTIVE_MODE; then
    move_below_table
else
    print_header
    for i in "${resolved_indices[@]}"; do print_row "$i"; done
    for i in "${pending_indices[@]}"; do print_row "$i"; done
fi
print_legend

if (( FAILED_COUNT > 0 )); then
    printf '%d model(s) could not be measured.\n' "$FAILED_COUNT" >&2
    exit "$OLLAMA_EXIT_PARTIAL"
fi
exit "$OLLAMA_EXIT_OK"
