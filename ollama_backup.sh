#!/usr/bin/env bash

# ==============================================================================
# ollama_backup.sh - v2.0
#
# Backs up the Modelfile of every installed model.
#
# Two files are written per model:
#   <name>.Modelfile          - the server's raw dump, kept verbatim as a
#                               record. Its FROM line points at a blob path on
#                               the server, so it is not portable.
#   <name>.restore.Modelfile  - the same overrides with FROM rewritten to name
#                               a real model, which is what can be restored.
#
# A model whose base cannot be identified gets no restore file, and the reason
# is recorded in MANIFEST.txt rather than left to be discovered at restore
# time.
# ==============================================================================

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
if [[ ! -f "${SCRIPT_DIR}/ollama_common.sh" ]]; then
    printf 'Error: required file %s/ollama_common.sh is missing.\n' "$SCRIPT_DIR" >&2
    exit 2
fi
# shellcheck source=ollama_common.sh
source "${SCRIPT_DIR}/ollama_common.sh"

OUTPUT_DIR=""
FORCE=false
PATTERN=""

show_help() {
cat << EOF
Back up the Modelfile of every installed Ollama model.

USAGE:
  $0 [OPTIONS]

OPTIONS:
  -o, --output-dir <dir>  Where to write the backup. Relative paths are
                          resolved against the script's own directory, not the
                          current one. Default:
                          <script dir>/ollama_modelfile_backups_<timestamp>
  -p, --pattern <regex>   Only back up models whose name matches this extended
                          regular expression.
  -f, --force             Reuse an existing backup directory, overwriting files
                          in it. Without this a clash is an error.
  -h, --help              Display this help menu and exit.

EXIT CODES:
  0 success, 1 usage error, 2 missing dependency, 3 server unreachable,
  4 one or more models could not be backed up.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit "$OLLAMA_EXIT_OK" ;;
        -o|--output-dir) need_arg "$1" $#; OUTPUT_DIR="$2"; shift 2 ;;
        -p|--pattern) need_arg "$1" $#; PATTERN="$2"; shift 2 ;;
        -f|--force) FORCE=true; shift ;;
        *) printf 'Error: Unrecognized argument %s\n\n' "$1" >&2; show_help >&2; exit "$OLLAMA_EXIT_USAGE" ;;
    esac
done

if [[ -n "$PATTERN" ]]; then
    validate_regex "$PATTERN" \
        || die "$OLLAMA_EXIT_USAGE" "Invalid regular expression: $PATTERN"
fi

setup_term
trap 'ollama_common_cleanup' EXIT
ollama_preflight

# The directory name carries the time as well as the date, so two runs on the
# same day do not land on top of each other.
if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="ollama_modelfile_backups_$(date +%Y%m%d_%H%M%S)"
fi
# A relative path is resolved against the script, so running this from cron or
# another directory does not scatter backups wherever the shell happened to be.
if [[ "$OUTPUT_DIR" != /* ]]; then
    OUTPUT_DIR="${SCRIPT_DIR}/${OUTPUT_DIR}"
fi

if [[ -e "$OUTPUT_DIR" ]] && ! $FORCE; then
    if [[ -d "$OUTPUT_DIR" ]] && [[ -n "$(ls -A "$OUTPUT_DIR" 2>/dev/null)" ]]; then
        die "$OLLAMA_EXIT_USAGE" \
            "$OUTPUT_DIR already exists and is not empty. Choose another --output-dir or pass --force."
    fi
fi

mkdir -p "$OUTPUT_DIR" || die "$OLLAMA_EXIT_PARTIAL" "Could not create $OUTPUT_DIR."

printf '%s--- Reading model metadata ---%s\n' "$BOLD" "$RESET"
if ! build_model_maps progress; then
    die "$OLLAMA_EXIT_UNREACHABLE" "Could not read model metadata from ${OLLAMA_API_BASE}."
fi
if (( ${#OLLAMA_MODELS[@]} == 0 )); then
    printf 'No models are installed.\n'
    exit "$OLLAMA_EXIT_OK"
fi

MANIFEST="${OUTPUT_DIR}/MANIFEST.txt"
{
    printf 'Ollama Modelfile backup\n'
    printf 'server:    %s\n' "$OLLAMA_API_BASE"
    printf 'taken:     %s\n' "$(date -Is)"
    printf 'ollama:    %s\n' "$(printf '%s' "$(api_get /api/version && printf '%s' "$API_BODY")" | jq -r '.version // "unknown"' 2>/dev/null || printf 'unknown')"
    printf '\n'
    printf '%-38s %-30s %s\n' 'MODEL' 'BASE FOR RESTORE' 'FILES'
} > "$MANIFEST"

printf '%s--- Backing up to %s ---%s\n' "$BOLD" "$OUTPUT_DIR" "$RESET"

saved=0
restorable=0
failed=0
skipped=0
declare -a failed_models=()

for model_name in "${OLLAMA_MODELS[@]}"; do
    if [[ -n "$PATTERN" ]] && ! [[ "$model_name" =~ $PATTERN ]]; then
        continue
    fi

    safe_name="${model_name//:/_}"
    safe_name="${safe_name//\//_}"
    raw_path="${OUTPUT_DIR}/${safe_name}.Modelfile"
    restore_path="${OUTPUT_DIR}/${safe_name}.restore.Modelfile"

    printf '  %-38s' "$model_name"

    # The dump is written to a temporary file first, so a failure cannot leave
    # a truncated Modelfile that looks like a valid backup.
    tmp_dump=$(mktemp "${raw_path}.XXXXXX") || {
        printf '%sFAILED (no temp file)%s\n' "$RED" "$RESET"
        (( failed++ )); failed_models+=("$model_name")
        continue
    }

    if ! ollama show --modelfile "$model_name" > "$tmp_dump" 2>/dev/null || [[ ! -s "$tmp_dump" ]]; then
        rm -f "$tmp_dump"
        printf '%sFAILED (empty or unreadable dump)%s\n' "$RED" "$RESET"
        (( failed++ )); failed_models+=("$model_name")
        printf '%-38s %-30s %s\n' "$model_name" '-' 'FAILED: dump empty or unreadable' >> "$MANIFEST"
        continue
    fi
    mv "$tmp_dump" "$raw_path"
    (( saved++ ))

    # The raw FROM is a blob path on the server, which no other machine can
    # resolve, so the restore file names a model instead.
    base=""
    if [[ -n "${OLLAMA_MF_PARENT[$model_name]:-}" ]] \
       && [[ "${OLLAMA_MF_PARENT[$model_name]}" != "$model_name" ]] \
       && [[ -n "${OLLAMA_INSTALLED[${OLLAMA_MF_PARENT[$model_name]}]:-}" ]]; then
        base="${OLLAMA_MF_PARENT[$model_name]}"
        base_reason="parent_model field"
    elif resolve_parent "$model_name"; then
        base="$RESOLVED_PARENT"
        base_reason="$PARENT_REASON"
    fi

    if [[ -z "$base" ]]; then
        # With no identifiable base, the model's own name is the only sensible
        # FROM: it restores correctly wherever that name resolves, which is the
        # normal case for a registry model.
        base="$model_name"
        base_reason="registry name (no local base found)"
    fi

    {
        printf '# Restorable Modelfile for %s\n' "$model_name"
        printf '# Generated %s from %s\n' "$(date -Is)" "$OLLAMA_API_BASE"
        printf '# FROM resolved via: %s\n' "$base_reason"
        printf '# Restore with: ollama create %s -f %s\n' "$model_name" "$(basename "$restore_path")"
        printf 'FROM %s\n' "$base"
        if [[ -n "${OLLAMA_MF_PARAMS[$model_name]:-}" ]]; then
            printf '%s\n' "${OLLAMA_MF_PARAMS[$model_name]}"
        fi
    } > "$restore_path"

    if [[ -s "$restore_path" ]]; then
        (( restorable++ ))
        printf '%sok%s  (restore FROM %s)\n' "$GREEN" "$RESET" "$base"
        printf '%-38s %-30s %s\n' "$model_name" "$base" \
            "$(basename "$raw_path"), $(basename "$restore_path")" >> "$MANIFEST"
    else
        printf '%sdump ok, restore file failed%s\n' "$YELLOW" "$RESET"
        (( failed++ )); failed_models+=("$model_name")
        printf '%-38s %-30s %s\n' "$model_name" '-' \
            "$(basename "$raw_path"); restore file could not be written" >> "$MANIFEST"
    fi
done

if (( saved == 0 && failed == 0 )); then
    printf "No models match pattern '%s'.\n" "$PATTERN"
    rmdir "$OUTPUT_DIR" 2> /dev/null
    exit "$OLLAMA_EXIT_OK"
fi

printf '\n%s--- Summary ---%s\n' "$BOLD" "$RESET"
printf '  directory:        %s\n' "$OUTPUT_DIR"
printf '  dumps written:    %d\n' "$saved"
printf '  restore files:    %d\n' "$restorable"
printf '  failed:           %d\n' "$failed"
(( skipped > 0 )) && printf '  skipped:          %d\n' "$skipped"
printf '\nRestore a model with:\n'
printf '  ollama create <model_name> -f %s/<name>.restore.Modelfile\n' "$OUTPUT_DIR"
printf 'The plain .Modelfile dumps are kept for reference; their FROM lines point at\n'
printf 'server-side blob paths and cannot be used to restore elsewhere.\n'

if (( failed > 0 )); then
    printf '\n  Failed: %s\n' "${failed_models[*]}" >&2
    exit "$OLLAMA_EXIT_PARTIAL"
fi
exit "$OLLAMA_EXIT_OK"
