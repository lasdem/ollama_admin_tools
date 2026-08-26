#!/usr/bin/env bash

# ==============================================================================
# ollama_update_all.sh - v2.0
#
# Updates every installed model. Models available from the registry are pulled
# and their local PARAMETER overrides restored. Models that exist only locally
# are rebuilt on top of their base model, but only when the base can be
# identified with certainty.
#
# A base model is accepted from exactly two sources:
#   1. details.parent_model from /api/show, when it names another installed
#      model. It is often absent, self-referential, or a path on the machine
#      that built the model, so it is always validated first.
#   2. The FROM weights-blob digest, when exactly one other installed model
#      shares it.
#
# When neither is conclusive the model is skipped with an explanation. Earlier
# versions guessed from architecture, parameter count and quantization, which
# matched unrelated models of the same shape and could rebuild a model on top
# of a different one entirely.
# ==============================================================================

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
if [[ ! -f "${SCRIPT_DIR}/ollama_common.sh" ]]; then
    printf 'Error: required file %s/ollama_common.sh is missing.\n' "$SCRIPT_DIR" >&2
    exit 2
fi
# shellcheck source=ollama_common.sh
source "${SCRIPT_DIR}/ollama_common.sh"

DRY_RUN=false
ASSUME_YES=false
PATTERN=""

show_help() {
cat << EOF
Update every installed Ollama model, rebuilding local-only models on top of
their base model when the base can be identified with certainty.

USAGE:
  $0 [OPTIONS]

OPTIONS:
  -p, --pattern <regex>  Only process models whose name matches this extended
                         regular expression.
  -n, --dry-run          Report what would happen, including which base model
                         each local-only model would be rebuilt from, without
                         pulling, creating or changing anything.
  -y, --yes              Do not ask for confirmation.
  -h, --help             Display this help menu and exit.

EXIT CODES:
  0 success, 1 usage error, 2 missing dependency, 3 server unreachable or
  refusing privileged operations, 4 one or more models failed.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit "$OLLAMA_EXIT_OK" ;;
        -p|--pattern) need_arg "$1" $#; PATTERN="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=true; shift ;;
        -y|--yes) ASSUME_YES=true; shift ;;
        *) printf 'Error: Unrecognized argument %s\n\n' "$1" >&2; show_help >&2; exit "$OLLAMA_EXIT_USAGE" ;;
    esac
done

if [[ -n "$PATTERN" ]]; then
    validate_regex "$PATTERN" \
        || die "$OLLAMA_EXIT_USAGE" "Invalid regular expression: $PATTERN"
fi

setup_term

TEMP_MODELFILE=""
cleanup() {
    [[ -n "$TEMP_MODELFILE" ]] && rm -f "$TEMP_MODELFILE"
    ollama_common_cleanup
}
trap cleanup EXIT

# A dry run changes nothing, so it does not need privileged access.
if $DRY_RUN; then
    ollama_preflight
else
    ollama_preflight --mutating
fi

# --- Build the dependency map ----------------------------------------------
declare -a selected=()

printf '%s--- Building dependency map ---%s\n' "$BOLD" "$RESET"
if ! build_model_maps progress; then
    die "$OLLAMA_EXIT_UNREACHABLE" "Could not read model metadata from ${OLLAMA_API_BASE}."
fi

if (( ${#OLLAMA_MODELS[@]} == 0 )); then
    printf 'No models are installed.\n'
    exit "$OLLAMA_EXIT_OK"
fi
printf '  metadata collected for %d model(s).\n\n' "${#OLLAMA_MODELS[@]}"

# --- Selection --------------------------------------------------------------
for m in "${OLLAMA_MODELS[@]}"; do
    if [[ -n "$PATTERN" ]] && ! [[ "$m" =~ $PATTERN ]]; then
        continue
    fi
    selected+=("$m")
done

if (( ${#selected[@]} == 0 )); then
    printf "No models match pattern '%s'.\n" "$PATTERN"
    exit "$OLLAMA_EXIT_OK"
fi

# --- Dry run ----------------------------------------------------------------
if $DRY_RUN; then
    printf '%s--- Dry run: no model will be pulled, created or changed ---%s\n\n' "$BOLD" "$RESET"
    for m in "${selected[@]}"; do
        printf '%s%s%s\n' "$BLUE$BOLD" "$m" "$RESET"
        param_count=0
        [[ -n "${OLLAMA_MF_PARAMS[$m]:-}" ]] && param_count=$(printf '%s\n' "${OLLAMA_MF_PARAMS[$m]}" | grep -c '^PARAMETER')
        printf '    if the registry has it: pull, then restore %d PARAMETER override(s)\n' "$param_count"

        if resolve_parent "$m"; then
            printf '    if local only:          rebuild from %s%s%s (%s)\n' \
                "$GREEN" "$RESOLVED_PARENT" "$RESET" "$PARENT_REASON"
        else
            rc=$?
            if (( rc == 2 )); then
                printf '    if local only:          %sskip, base is ambiguous%s (%s)\n' "$YELLOW" "$RESET" "$PARENT_DETAIL"
            else
                printf '    if local only:          %sskip, no base found%s (%s)\n' "$YELLOW" "$RESET" "$PARENT_DETAIL"
            fi
        fi
    done
    printf '\n%d model(s) inspected.\n' "${#selected[@]}"
    exit "$OLLAMA_EXIT_OK"
fi

# --- Confirmation -----------------------------------------------------------
if ! $ASSUME_YES; then
    printf 'About to update %d model(s) on %s.\n' "${#selected[@]}" "$OLLAMA_API_BASE"
    printf 'Registry models will be pulled; local-only models will be rebuilt on their base.\n'
    ollama_confirm 'Continue? [y/N] '
    case $? in
        0|2) ;;
        3) die "$OLLAMA_EXIT_USAGE" \
               "No terminal is available to confirm. Re-run with -y to proceed without prompting." ;;
        *) printf '\nAborted.\n'; exit "$OLLAMA_EXIT_OK" ;;
    esac
    printf '\n'
fi

TEMP_MODELFILE=$(mktemp) || die "$OLLAMA_EXIT_PARTIAL" "Could not create a temporary file."

authorization_abort() {
    printf '\n%sThe server refused a privileged operation.%s\n' "$RED$BOLD" "$RESET" >&2
    printf 'Re-authentication did not restore access, so the run is stopping rather than\n' >&2
    printf 'treating every model as local-only and rebuilding on guessed bases.\n' >&2
    printf 'Check the proxy key, then retry.\n' >&2
    exit "$OLLAMA_EXIT_UNREACHABLE"
}

updated=0; rebuilt=0; skipped=0; failed=0
pull_ok=0; pull_fail=0
declare -a failed_models=() skipped_models=()

# Rebuilds a model from a base, preserving its PARAMETER overrides.
rebuild_from_base() {
    local name="$1" base="$2"
    printf 'FROM %s\n' "$base" > "$TEMP_MODELFILE"
    if [[ -n "${OLLAMA_MF_PARAMS[$name]:-}" ]]; then
        printf '%s\n' "${OLLAMA_MF_PARAMS[$name]}" >> "$TEMP_MODELFILE"
    fi
    ollama create "$name" -f "$TEMP_MODELFILE"
}

for m in "${selected[@]}"; do
    printf '%s======================================================%s\n' "$DIM" "$RESET"
    printf 'Processing: %s%s%s\n' "$BLUE$BOLD" "$m" "$RESET"

    printf '  Checking registry status...\n'
    if ollama pull "$m" < /dev/null; then
        (( pull_ok++ ))
        printf '  %sRegistry model updated.%s\n' "$GREEN" "$RESET"

        # A pull replaces the manifest, so any local PARAMETER overrides have
        # to be written back on top of the refreshed weights.
        if [[ -n "${OLLAMA_MF_PARAMS[$m]:-}" ]]; then
            printf '  Restoring %d local PARAMETER override(s)...\n' \
                "$(printf '%s\n' "${OLLAMA_MF_PARAMS[$m]}" | grep -c '^PARAMETER')"
            if rebuild_from_base "$m" "$m"; then
                (( updated++ ))
            else
                printf '  %sFailed to restore overrides for %s.%s\n' "$RED" "$m" "$RESET" >&2
                (( failed++ )); failed_models+=("$m")
            fi
        else
            (( updated++ ))
        fi
        printf '\n'
        continue
    fi

    (( pull_fail++ ))

    # A failed pull is not proof that the model is local-only: a proxy that
    # declines privileged calls makes every pull fail. Ask the server directly
    # and decide on the status code, never on CLI wording.
    if ! proxy_access_ok; then
        printf '  %sThe server declined the request; re-authenticating...%s\n' "$YELLOW" "$RESET"
        ollama_proxy_auth --quiet
        if ollama pull "$m" < /dev/null; then
            (( pull_ok++ )); (( pull_fail-- ))
            printf '  %sRegistry model updated after re-authentication.%s\n' "$GREEN" "$RESET"
            if [[ -n "${OLLAMA_MF_PARAMS[$m]:-}" ]] && ! rebuild_from_base "$m" "$m"; then
                (( failed++ )); failed_models+=("$m")
            else
                (( updated++ ))
            fi
            printf '\n'
            continue
        fi
        proxy_access_ok || authorization_abort
    fi

    if (( pull_ok == 0 && pull_fail >= 5 )); then
        printf '\n%sEvery pull so far has failed and none has succeeded.%s\n' "$RED$BOLD" "$RESET" >&2
        printf 'That points at registry or network trouble rather than %d local-only models,\n' "$pull_fail" >&2
        printf 'so the run is stopping. Use --pattern to target a single model once fixed.\n' >&2
        exit "$OLLAMA_EXIT_PARTIAL"
    fi

    printf '  Not in the registry; treating as local only.\n'

    if resolve_parent "$m"; then
        parent="$RESOLVED_PARENT"
        printf '  Base model: %s%s%s (%s)\n' "$GREEN" "$parent" "$RESET" "$PARENT_REASON"
        printf '  Updating the base model...\n'
        if ollama pull "$parent" < /dev/null; then
            printf '  Rebuilding %s...\n' "$m"
            if rebuild_from_base "$m" "$parent"; then
                printf '  %sRebuilt %s on %s.%s\n' "$GREEN" "$m" "$parent" "$RESET"
                (( rebuilt++ ))
            else
                printf '  %sRebuild of %s failed.%s\n' "$RED" "$m" "$RESET" >&2
                (( failed++ )); failed_models+=("$m")
            fi
        else
            printf '  %sBase model %s could not be pulled; %s left unchanged.%s\n' \
                "$RED" "$parent" "$m" "$RESET" >&2
            (( failed++ )); failed_models+=("$m")
        fi
    else
        rc=$?
        if (( rc == 2 )); then
            printf '  %sSkipping: the base model is ambiguous.%s\n' "$YELLOW" "$RESET"
        else
            printf '  %sSkipping: no base model could be identified.%s\n' "$YELLOW" "$RESET"
        fi
        printf '    %s\n' "$PARENT_DETAIL"
        printf '    Rebuild it by hand with an explicit FROM if you know the base.\n'
        (( skipped++ )); skipped_models+=("$m")
    fi
    printf '\n'
done

# --- Summary ----------------------------------------------------------------
printf '%s--- Summary ---%s\n' "$BOLD" "$RESET"
printf '  updated from registry: %d\n' "$updated"
printf '  rebuilt on a base:     %d\n' "$rebuilt"
printf '  skipped:               %d\n' "$skipped"
printf '  failed:                %d\n' "$failed"

if (( skipped > 0 )); then
    printf '\n  Skipped: %s\n' "${skipped_models[*]}"
fi
if (( failed > 0 )); then
    printf '\n  Failed:  %s\n' "${failed_models[*]}"
    exit "$OLLAMA_EXIT_PARTIAL"
fi
exit "$OLLAMA_EXIT_OK"
