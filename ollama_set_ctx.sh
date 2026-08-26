#!/usr/bin/env bash

# ==============================================================================
# ollama_set_ctx.sh - v2.0
#
# Manages the 'num_ctx' parameter of Ollama models, either overwriting a model
# tag in place or creating a new correctly sized one.
#
# Context lengths and existing parameters are read from the Ollama HTTP API
# rather than scraped from CLI output.
# ==============================================================================

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
if [[ ! -f "${SCRIPT_DIR}/ollama_common.sh" ]]; then
    printf 'Error: required file %s/ollama_common.sh is missing.\n' "$SCRIPT_DIR" >&2
    exit 2
fi
# shellcheck source=ollama_common.sh
source "${SCRIPT_DIR}/ollama_common.sh"

CONFIRM_ALL=false
FORCE_UPDATE=false
GLOBAL_MAX_CTX=""
SPECIFIC_CTX=""
TARGET_MODEL=""
AUTO_NAME=false
OUTPUT_NAME=""
INCLUDE_DERIVED=false

usage() {
cat << EOF
Usage: $0 [-y] [-f] [-a | -o <new_name>] [-m <size> | -s <size>] [model_name]

Modes:
  Batch Mode:   If [model_name] is omitted, all models are checked.
  Single Mode:  If [model_name] is provided, only that model is processed.

Naming Options:
  (default)           Overwrite the existing model tag.
  -a, --auto-name     Create a new model with an auto-generated tag
                      (for example model:128k_num_ctx).
  -o, --output-name   Create a new model with a specific name
                      (single mode only; mutually exclusive with -a).

Context Options:
  -m, --max-ctx <s>   Cap the context at this size.
  -s, --set-ctx <s>   Set this specific context size.
                      (-m and -s are mutually exclusive.)

Other Options:
  -y, --yes           Confirm all changes without prompting.
  -f, --force         Update even when a 'num_ctx' is already set.
  --include-derived   In batch mode, also process models that were themselves
                      created from another installed model. Skipped by default,
                      because deriving from a derivative stacks overrides.
  -h, --help          Display this help message and exit.

Size Formats:
  Plain numbers (8192), k/K (8k = 8192), M (1M = 1048576), and decimals with a
  unit (1.5k = 1536). A decimal without a unit, or a comma as a separator, is
  rejected as ambiguous.

Note: -s means --set-ctx here, but --sort in ollama_ls_details.sh.

EXIT CODES:
  0 success, 1 usage error, 2 missing dependency, 3 server unreachable,
  4 one or more models failed.
EOF
}

usage_error() {
    printf 'Error: %s\n\n' "$*" >&2
    usage >&2
    exit "$OLLAMA_EXIT_USAGE"
}

# Converts a size such as 8192, 8k, 1.5k or 1M into an integer token count.
# Prints nothing and returns 1 when the input is not unambiguous.
parse_size() {
    local raw="${1:-}" lower num suffix result
    lower="${raw,,}"

    # A comma could be a decimal point or a thousands separator depending on
    # locale, so it is never guessed at.
    if [[ "$lower" == *,* ]]; then
        return 1
    fi
    if [[ ! "$lower" =~ ^([0-9]+(\.[0-9]+)?)([km])?$ ]]; then
        return 1
    fi
    num="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[3]}"

    # A bare decimal count of tokens is meaningless, so require a unit.
    if [[ "$num" == *.* && -z "$suffix" ]]; then
        return 1
    fi

    case "$suffix" in
        k) result=$(awk -v n="$num" 'BEGIN { printf "%d", n * 1024 }') ;;
        m) result=$(awk -v n="$num" 'BEGIN { printf "%d", n * 1024 * 1024 }') ;;
        *) result="$num" ;;
    esac

    (( result > 0 )) || return 1
    printf '%s' "$result"
}

format_size_tag() {
    local num=$1
    if (( num % (1024 * 1024) == 0 )); then
        printf '%sm' "$(( num / 1024 / 1024 ))"
    elif (( num % 1024 == 0 )); then
        printf '%sk' "$(( num / 1024 ))"
    else
        printf '%s' "$num"
    fi
}

# --- Argument parsing -------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit "$OLLAMA_EXIT_OK" ;;
        -y|--yes) CONFIRM_ALL=true; shift ;;
        -f|--force) FORCE_UPDATE=true; shift ;;
        -a|--auto-name) AUTO_NAME=true; shift ;;
        --include-derived) INCLUDE_DERIVED=true; shift ;;
        -o|--output-name)
            need_arg "$1" $#; OUTPUT_NAME="$2"; shift 2 ;;
        -m|--max-ctx)
            need_arg "$1" $#
            if ! GLOBAL_MAX_CTX=$(parse_size "$2"); then
                usage_error "Invalid size for --max-ctx: '$2'"
            fi
            shift 2 ;;
        -s|--set-ctx)
            need_arg "$1" $#
            if ! SPECIFIC_CTX=$(parse_size "$2"); then
                usage_error "Invalid size for --set-ctx: '$2'"
            fi
            shift 2 ;;
        -*) usage_error "Unknown option '$1'" ;;
        *)
            if [[ -z "$TARGET_MODEL" ]]; then
                TARGET_MODEL="$1"; shift
            else
                usage_error "Only one model name can be specified."
            fi ;;
    esac
done

[[ -n "$GLOBAL_MAX_CTX" && -n "$SPECIFIC_CTX" ]] && \
    usage_error "--max-ctx (-m) and --set-ctx (-s) are mutually exclusive."
[[ "$AUTO_NAME" == true && -n "$OUTPUT_NAME" ]] && \
    usage_error "--auto-name (-a) and --output-name (-o) are mutually exclusive."
[[ -z "$TARGET_MODEL" && -n "$OUTPUT_NAME" ]] && \
    usage_error "--output-name (-o) can only be used in single model mode."

setup_term

TEMP_MODELFILE=""
cleanup() {
    [[ -n "$TEMP_MODELFILE" ]] && rm -f "$TEMP_MODELFILE"
    ollama_common_cleanup
}
trap cleanup EXIT

ollama_preflight --mutating
TEMP_MODELFILE=$(mktemp) || die "$OLLAMA_EXIT_PARTIAL" "Could not create a temporary file."

FAILED=0
CREATED=0
SKIPPED=0

# --- Model metadata ---------------------------------------------------------
# Returns "native_ctx<TAB>existing_num_ctx" for a model, either value '-'.
model_context_info() {
    local model="$1"
    if ! api_post /api/show "$(printf '%s' "$model" | jq -Rc '{model: .}')"; then
        return 1
    fi
    printf '%s' "$API_BODY" | jq -r '
        [ (((.model_info // {}) | to_entries
            | map(select(.key | endswith(".context_length")))
            | (.[0].value // "-")) | tostring),
          (((.parameters // "")
            | [splits("\n")]
            | map(select(test("^num_ctx[ \t]")))
            | (.[0] // "-"))
            | if . == "-" then "-" else (split(" ") | map(select(. != "")) | .[1]) end) ]
        | @tsv'
}

apply_context() {
    local source_model="$1" dest_model="$2" ctx="$3"

    printf 'FROM %s\nPARAMETER num_ctx %s\n' "$source_model" "$ctx" > "$TEMP_MODELFILE"
    printf '  Creating %s from %s with num_ctx %s...\n' "$dest_model" "$source_model" "$ctx"

    if ! ollama create "$dest_model" -f "$TEMP_MODELFILE" < /dev/null; then
        printf '  %sFailed to create %s.%s\n' "$RED" "$dest_model" "$RESET" >&2
        (( FAILED++ ))
        return 1
    fi

    # Confirm against the server rather than trusting the create call.
    local info applied
    if info=$(model_context_info "$dest_model"); then
        applied=$(printf '%s' "$info" | cut -f2)
        if [[ "$applied" == "$ctx" ]]; then
            printf '  %sCreated %s, num_ctx confirmed as %s.%s\n' "$GREEN" "$dest_model" "$applied" "$RESET"
            (( CREATED++ ))
            return 0
        fi
        printf '  %sCreated %s but num_ctx reads back as %s, expected %s.%s\n' \
            "$YELLOW" "$dest_model" "$applied" "$ctx" "$RESET" >&2
        (( FAILED++ ))
        return 1
    fi
    printf '  %sCreated %s but it could not be verified.%s\n' "$YELLOW" "$dest_model" "$RESET" >&2
    (( CREATED++ ))
    return 0
}

process_model() {
    local model_name="$1"

    printf '%s----------------------------------------%s\n' "$DIM" "$RESET"
    printf 'Model: %s%s%s\n' "$BLUE$BOLD" "$model_name" "$RESET"

    if [[ -z "${OLLAMA_INSTALLED[$model_name]:-}" ]]; then
        printf '  %sNot installed on %s.%s\n' "$RED" "$OLLAMA_API_BASE" "$RESET" >&2
        (( FAILED++ ))
        return 1
    fi

    local info native existing
    if ! info=$(model_context_info "$model_name"); then
        printf '  %sCould not read model information.%s\n' "$RED" "$RESET" >&2
        (( FAILED++ ))
        return 1
    fi
    IFS=$'\t' read -r native existing <<< "$info"

    local overwriting=false
    [[ "$AUTO_NAME" == false && -z "$OUTPUT_NAME" ]] && overwriting=true

    if $overwriting && [[ "$existing" != "-" ]]; then
        if ! $FORCE_UPDATE; then
            printf '  num_ctx is already %s. Skipping (use -f to override).\n' "$existing"
            (( SKIPPED++ ))
            return 0
        fi
        printf '  %snum_ctx is already %s; --force is active.%s\n' "$YELLOW" "$existing" "$RESET"
    fi

    if [[ ! "$native" =~ ^[0-9]+$ ]]; then
        printf '  %sNo native context length reported; skipping.%s\n' "$YELLOW" "$RESET"
        (( SKIPPED++ ))
        return 0
    fi
    printf '  Native context length: %s\n' "$native"

    local final_ctx
    if [[ -n "$SPECIFIC_CTX" ]]; then
        final_ctx="$SPECIFIC_CTX"
        if (( final_ctx > native )); then
            printf '  %sRequested %s exceeds the native %s. Ollama will not extend a model\n' \
                "$YELLOW" "$final_ctx" "$native" >&2
            printf '  beyond its trained context, and the extra allocation is wasted.%s\n' "$RESET" >&2
            if ! $FORCE_UPDATE; then
                printf '  Skipping; pass --force to set it anyway.\n'
                (( SKIPPED++ ))
                return 0
            fi
        fi
        printf '  Action: set num_ctx to %s.\n' "$final_ctx"
    elif [[ -n "$GLOBAL_MAX_CTX" && "$native" -gt "$GLOBAL_MAX_CTX" ]]; then
        final_ctx="$GLOBAL_MAX_CTX"
        printf '  Action: cap num_ctx at %s.\n' "$final_ctx"
    else
        final_ctx="$native"
        printf '  Action: use the native context length of %s.\n' "$final_ctx"
    fi

    local dest="$model_name"
    if $AUTO_NAME; then
        dest="${model_name%%:*}:$(format_size_tag "$final_ctx")_num_ctx"
        # Without this an auto-generated name can equal its own source, which
        # would rebuild the model on top of itself and stack the override.
        if [[ "$dest" == "$model_name" ]]; then
            printf '  %sThe generated name matches the source model; skipping to avoid\n' "$YELLOW"
            printf '  rebuilding %s on top of itself.%s\n' "$model_name" "$RESET"
            (( SKIPPED++ ))
            return 0
        fi
        printf '  New model name: %s\n' "$dest"
    elif [[ -n "$OUTPUT_NAME" ]]; then
        dest="$OUTPUT_NAME"
        if [[ "$dest" == "$model_name" ]]; then
            printf '  %sThe output name matches the source model; that would rebuild it on\n' "$YELLOW"
            printf '  top of itself. Omit -o to overwrite in place instead.%s\n' "$RESET" >&2
            (( SKIPPED++ ))
            return 0
        fi
        printf '  New model name: %s\n' "$dest"
    else
        printf '  Overwriting the existing tag.\n'
    fi

    if ! $CONFIRM_ALL; then
        ollama_confirm '  Proceed? [y/N/all] '
        case $? in
            2) printf '\n  Confirming this and all later models.\n'; CONFIRM_ALL=true ;;
            0) printf '\n' ;;
            3) die "$OLLAMA_EXIT_USAGE" \
                   "No terminal is available to confirm. Re-run with -y to proceed without prompting." ;;
            *) printf '\n  Skipped.\n'; (( SKIPPED++ )); return 0 ;;
        esac
    fi

    apply_context "$model_name" "$dest" "$final_ctx"
}

# ==============================================================================
# Entry point
# ==============================================================================
if [[ -n "$TARGET_MODEL" ]]; then
    printf '%s--- Single model mode ---%s\n' "$BOLD" "$RESET"
    # Only the installed-model check needs the map here, so skip the metadata
    # scan and record just the target.
    if ! api_get /api/tags; then
        die "$OLLAMA_EXIT_UNREACHABLE" "Could not list models: ${API_ERROR}"
    fi
    while IFS= read -r m; do
        OLLAMA_INSTALLED["$m"]=1
    done < <(printf '%s' "$API_BODY" | jq -r '.models // [] | .[].name')
    process_model "$TARGET_MODEL"
else
    printf '%s--- Batch mode: checking all installed models ---%s\n' "$BOLD" "$RESET"
    if ! build_model_maps progress; then
        die "$OLLAMA_EXIT_UNREACHABLE" "Could not read model metadata from ${OLLAMA_API_BASE}."
    fi
    if (( ${#OLLAMA_MODELS[@]} == 0 )); then
        die "$OLLAMA_EXIT_PARTIAL" "No Ollama models found."
    fi

    for model_name_in_loop in "${OLLAMA_MODELS[@]}"; do
        if ! $INCLUDE_DERIVED && resolve_parent "$model_name_in_loop"; then
            printf '%s----------------------------------------%s\n' "$DIM" "$RESET"
            printf 'Model: %s%s%s\n' "$BLUE$BOLD" "$model_name_in_loop" "$RESET"
            printf '  Derived from %s; skipping (use --include-derived to process it).\n' \
                "$RESOLVED_PARENT"
            (( SKIPPED++ ))
            continue
        fi
        process_model "$model_name_in_loop"
    done
fi

printf '%s----------------------------------------%s\n' "$DIM" "$RESET"
printf '%s--- Summary ---%s\n' "$BOLD" "$RESET"
printf '  created or updated: %d\n' "$CREATED"
printf '  skipped:            %d\n' "$SKIPPED"
printf '  failed:             %d\n' "$FAILED"

(( FAILED > 0 )) && exit "$OLLAMA_EXIT_PARTIAL"
exit "$OLLAMA_EXIT_OK"
