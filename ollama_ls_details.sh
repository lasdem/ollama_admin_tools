#!/bin/bash

# ---
# ollama_ls_details.sh - v5.7 (Fixed Multimodal Support)
#
# A utility script to display a detailed list of Ollama models.
# It provides information such as architecture, parameters, quantization,
# disk size, maximum context length, used context length, VRAM usage, and processor.
# It supports filtering by regex patterns, quick mode, caching, and interactive UI.
# ---

# --- User Configuration ---
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
CACHE_FILE_PATH="${SCRIPT_DIR}/ollama_details.cache"
KEEPALIVE_DURATION="5s"

# --- Help Menu Function ---
show_help() {
cat << EOF
A utility script to display a detailed list of Ollama models.

USAGE:
  $0 [OPTIONS] [PATTERN]

OPTIONS:
  -p, --pattern <regex>   Filter models by a regular expression.
  -s, --sort <COLUMN>     Sort by column: NAME, ARCH, PARAMS, QUANT, DISK, CTX, VRAM, PROCESSOR.
  --reverse               Reverse sort order (default: ascending).
  --quick                 Quick mode. Skips the slow VRAM/PROCESSOR loading.
  --no-progress           Disable the interactive UI and animations.
  --no-cache              Force a fresh run, ignoring and not writing to the cache.
  -h, --help              Display this help menu and exit.

ARGUMENTS:
  [PATTERN]               (Optional) A regex pattern to filter models.
EOF
}

# --- Argument & Mode Parsing ---
INTERACTIVE_MODE=true
USE_CACHE=true
QUICK_MODE=false
SORT_COL=""
SORT_REVERSE=false
PATTERN=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    -p|--pattern) PATTERN="$2"; shift 2 ;;
    -s|--sort) SORT_COL="$2"; shift 2 ;;
    --reverse) SORT_REVERSE=true; shift ;;
    --quick) QUICK_MODE=true; shift ;;
    --no-progress) INTERACTIVE_MODE=false; shift ;;
    --no-cache) USE_CACHE=false; shift ;;
    -*) echo "Error: Unrecognized option '$1'" >&2; echo >&2; show_help; exit 1 ;;
    *) if [ -n "$PATTERN" ]; then echo "Error: Only one pattern can be specified." >&2; echo >&2; show_help; exit 1; fi; PATTERN="$1"; shift ;;
  esac
done
# Validate sort column if provided
if [ -n "$SORT_COL" ]; then
  case "${SORT_COL^^}" in
    NAME|ARCH|PARAMS|QUANT|DISK|CTX|VRAM|PROCESSOR) SORT_COL="${SORT_COL^^}" ;;
    *) echo "Error: Invalid --sort column '$SORT_COL'. Use: NAME, ARCH, PARAMS, QUANT, DISK, CTX, VRAM, PROCESSOR." >&2; exit 1 ;;
  esac
fi

# --- Color and Style Definitions ---
BOLD=$(tput bold)
RESET=$(tput sgr0)
YELLOW=$(tput setaf 3)
GREEN=$(tput setaf 2)
BLUE=$(tput setaf 4)
CACHED_COLOR=$(tput setaf 240)

# --- Functions ---
function aligned_spinners() {
    local pid_to_watch=$1; local spin_chars="/-\\|"; local i=0
    local used_ctx_col=$2; local vram_col=$3; local proc_col=$4
    while kill -0 "$pid_to_watch" 2>/dev/null; do
        i=$(( (i+1) %4 )); local char="${spin_chars:$i:1}"
        tput hpa "$used_ctx_col"; printf "${YELLOW}%s${RESET}" "$char"
        tput hpa "$vram_col"; printf "${YELLOW}%s${RESET}" "$char"
        tput hpa "$proc_col"; printf "${YELLOW}%s${RESET}" "$char"
        sleep 0.1
    done
}
function print_progress_bar() {
    local current=$1; local total=$2; local percentage=$((current * 100 / total))
    local filled_len=$((percentage * 40 / 100)); local empty_len=$((40 - filled_len))
    local filled_bar=$(printf "%${filled_len}s" | tr ' ' '#'); local empty_bar=$(printf "%${empty_len}s" | tr ' ' '-')
    tput cr && tput el; printf "${GREEN}Progress: [%s%s] %d%% (%d/%d)${RESET}" "$filled_bar" "$empty_bar" "$percentage" "$current" "$total"
}

# Normalize value for sorting: output a string that sorts correctly (numeric columns zero-padded)
get_sort_key() {
    local col="$1"
    local i="$2"
    local val num bytes
    case "$col" in
        NAME)      echo "${names[$i]}" ;;
        ARCH)     echo "${archs[$i]}" ;;
        PARAMS)   val="${params[$i]}"; num=$(echo "$val" | sed 's/B//' | awk '{printf "%.0f", $1*1000000000}'); printf "%020d" "${num:-0}" ;;
        QUANT)    echo "${quants[$i]}" ;;
        DISK)     val="${disks[$i]}"; bytes=$(echo "$val" | awk '{if($2~/GB|GiB/) printf "%.0f", $1*1024*1024*1024; else if($2~/MB|MiB/) printf "%.0f", $1*1024*1024; else if($2~/KB|KiB/) printf "%.0f", $1*1024; else print 0}'); printf "%020d" "${bytes:-0}" ;;
        CTX)      val="${max_contexts[$i]}"; printf "%020d" "${val:-0}" ;;
        VRAM)     val="${vrams[$i]}"; bytes=$(echo "$val" | awk '{if($2~/GB|GiB/) printf "%.0f", $1*1024*1024*1024; else if($2~/MB|MiB/) printf "%.0f", $1*1024*1024; else if($2~/KB|KiB/) printf "%.0f", $1*1024; else print 0}'); printf "%020d" "${bytes:-0}" ;;
        PROCESSOR) echo "${processors[$i]}" ;;
        *)        echo "" ;;
    esac
}

# Sort a list of indices by SORT_COL; output indices one per line (for reading into array)
sort_indices_by_column() {
    local idx
    for idx in "$@"; do
        printf "%s\t%d\n" "$(get_sort_key "$SORT_COL" "$idx")" "$idx"
    done | sort -t$'\t' -k1,1 $([ "$SORT_REVERSE" = true ] && echo -r) | cut -f2
}

# Render full table: header + resolved rows (sorted) + pending rows + progress bar.
# Uses global resolved_indices, pending_indices. In interactive mode overwrites in-place (call tput sc before first call).
render_table() {
    local total=${#names[@]}
    local resolved_count=0
    local i
    for i in "${resolved_indices[@]}" "${pending_indices[@]}"; do
        [[ "${load_sources[$i]}" != "pending" ]] && ((resolved_count++)) || true
    done
    if $INTERACTIVE_MODE; then
        if [[ "$RENDER_FIRST_CALL" == true ]]; then
            RENDER_FIRST_CALL=false
            # First render: do not restore/clear; cursor is before any output. Just print so table is visible.
        else
            tput rc
            tput ed
        fi
    fi
    printf "${BOLD}${YELLOW}%-*s %-*s %-*s %-*s %-*s %-*s %-*s %-10s %-10s %-15s${RESET}\n" "$max_name_len" "NAME" "$max_id_len" "ID" "$max_arch_len" "ARCH" "$max_params_len" "PARAMS" "$max_quant_len" "QUANT" "$max_disk_len" "DISK" "$max_context_len" "CTX(MAX)" "CTX(USED)" "VRAM" "PROCESSOR"
    for i in "${resolved_indices[@]}"; do
        local vram_padded proc_padded used_ctx_padded vram_colored processor_colored used_ctx_colored
        vram_padded=$(printf "%-10s" "${vrams[$i]}"); proc_padded=$(printf "%-15s" "${processors[$i]}"); used_ctx_padded=$(printf "%-10s" "${used_contexts[$i]}")
        vram_colored="$vram_padded"; processor_colored="$proc_padded"; used_ctx_colored="$used_ctx_padded"
        if [[ ${load_sources[$i]} == "cached" ]]; then
            vram_colored="${CACHED_COLOR}${vram_padded}${RESET}"; processor_colored="${CACHED_COLOR}${proc_padded}${RESET}"; used_ctx_colored="${CACHED_COLOR}${used_ctx_padded}${RESET}"
        elif [[ ${load_sources[$i]} == "live" ]]; then
            vram_colored="${GREEN}${vram_padded}${RESET}"; processor_colored="${GREEN}${proc_padded}${RESET}"; used_ctx_colored="${GREEN}${used_ctx_padded}${RESET}"
        fi
        printf "${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s %-10s %-10s %-15s\n" "$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_disk_len" "${disks[$i]}" "$max_context_len" "${max_contexts[$i]}" "$used_ctx_colored" "$vram_colored" "$processor_colored"
    done
    for i in "${pending_indices[@]}"; do
        printf "${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s %-10s %-10s %-15s\n" "$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_disk_len" "${disks[$i]}" "$max_context_len" "${max_contexts[$i]}" "${used_contexts[$i]}" "${vrams[$i]}" "${processors[$i]}"
    done
    print_progress_bar "$resolved_count" "$total"
    if $INTERACTIVE_MODE; then
        tput cuu $((total + 1))
        tput sc
    fi
}

# --- Main Logic ---
if ! ollama ps > /dev/null 2>&1; then echo "Ollama server is not running. Please start it first." >&2; exit 1; fi
model_list_cmd="ollama ls | tail -n +2"; if [ -n "$PATTERN" ]; then model_list_cmd="$model_list_cmd | grep -E '$PATTERN'"; fi
mapfile -t model_lines < <(eval "$model_list_cmd")
if [ ${#model_lines[@]} -eq 0 ]; then if [ -n "$PATTERN" ]; then echo "No models found matching pattern: '$PATTERN'"; else echo "No models found."; fi; exit 0; fi
if $USE_CACHE; then touch "$CACHE_FILE_PATH"; fi

# --- Phase 0: Pre-scan ---
declare -a names ids disks archs params quants max_contexts used_contexts vrams processors load_sources
max_name_len=4; max_id_len=2; max_arch_len=4; max_params_len=6; max_quant_len=5; max_context_len=8; max_disk_len=4

for line in "${model_lines[@]}"; do
    read -r name id disk_size unit_disk _ <<< "$line"
    names+=("$name"); ids+=("$id"); disk="${disk_size} ${unit_disk}"; disks+=("$disk")
    model_details=$(ollama show "$name" 2>/dev/null)
    
    # FIX APPLIED HERE: Added '; exit' to awk commands to handle multimodal models
    arch=$(echo "$model_details" | awk '/^    architecture/ {print $2; exit}'); archs+=("${arch:-"-"}")
    param=$(echo "$model_details" | awk '/^    parameters/ {print $2; exit}'); params+=("${param:-"-"}")
    quant=$(echo "$model_details" | awk '/^    quantization/ {print $2; exit}'); quants+=("${quant:-"-"}")
    max_context=$(echo "$model_details" | awk '/^    context length/ {print $NF; exit}'); max_contexts+=("${max_context:-"-"}")
    
    used_contexts+=("-"); vrams+=("-"); processors+=("-"); load_sources+=("pending")

    if (( ${#name} > max_name_len )); then max_name_len=${#name}; fi
    if (( ${#id} > max_id_len )); then max_id_len=${#id}; fi
    if (( ${#arch} > max_arch_len )); then max_arch_len=${#arch}; fi
    if (( ${#param} > max_params_len )); then max_params_len=${#param}; fi
    if (( ${#quant} > max_quant_len )); then max_quant_len=${#quant}; fi
    if (( ${#max_context} > max_context_len )); then max_context_len=${#max_context}; fi
    if (( ${#disk} > max_disk_len )); then max_disk_len=${#disk}; fi
done

# --- Define Dynamic Positions ---
((max_name_len++)); ((max_id_len++)); ((max_arch_len++)); ((max_params_len++)); ((max_quant_len++)); ((max_disk_len++)); ((max_context_len++));
USED_CTX_COL_POS=$((max_name_len + max_id_len + max_arch_len + max_params_len + max_quant_len + max_disk_len + max_context_len + 8 - 1))
VRAM_COL_POS=$((USED_CTX_COL_POS + 10 + 1))
PROC_COL_POS=$((VRAM_COL_POS + 10 + 1))

# ==============================================================================
# --- SCRIPT EXECUTION ---
# ==============================================================================
if $INTERACTIVE_MODE; then tput civis; trap 'tput rc; tput cr; tput el; tput cnorm; printf "\nCancelled by user.\n"; exit 1' SIGINT; fi

# Static sort columns: data known after Phase 0; no two-zone split needed
SORT_IS_STATIC=false
[[ -z "$SORT_COL" || "$SORT_COL" == "NAME" || "$SORT_COL" == "ARCH" || "$SORT_COL" == "PARAMS" || "$SORT_COL" == "QUANT" || "$SORT_COL" == "DISK" || "$SORT_COL" == "CTX" ]] && SORT_IS_STATIC=true

declare -a resolved_indices pending_indices sorted_indices
RENDER_FIRST_CALL=true

# --- Phase 1a: Cache pass (check cache for ALL models upfront) ---
if ! $QUICK_MODE; then
    for i in "${!names[@]}"; do
        name="${names[$i]}"; id="${ids[$i]}"; fingerprint="${id}:${params[$i]}:${quants[$i]}:${max_contexts[$i]}:${disks[$i]}"
        if $USE_CACHE; then
            cached_line=$(grep "^$fingerprint:" "$CACHE_FILE_PATH" 2>/dev/null)
            if [ -n "$cached_line" ]; then
                data_part="${cached_line#"$fingerprint:"}"; IFS=':' read -r vram processor used_context <<< "$data_part"
                vrams[$i]="$vram"; processors[$i]="$processor"; used_contexts[$i]="$used_context"; load_sources[$i]="cached"
            fi
        fi
    done

    if $SORT_IS_STATIC; then
        # All display-order data is known; sort entire list once
        mapfile -t resolved_indices < <(sort_indices_by_column "${!names[@]}")
        pending_indices=()
    else
        # Dynamic sort: resolved = cache hits (sorted), pending = cache misses (original order)
        resolved_indices=()
        pending_indices=()
        for i in "${!names[@]}"; do
            if [[ "${load_sources[$i]}" != "pending" ]]; then
                resolved_indices+=("$i")
            else
                pending_indices+=("$i")
            fi
        done
        if [ ${#resolved_indices[@]} -gt 0 ]; then
            mapfile -t resolved_indices < <(sort_indices_by_column "${resolved_indices[@]}")
        fi
    fi

    if $INTERACTIVE_MODE; then
        tput sc
        render_table
    fi

    # --- Phase 1b: Live pass (load dynamic data for cache misses only) ---
    # Build list of indices to load: when static, those still pending in resolved order; when dynamic, pending_indices
    declare -a to_load
    if $SORT_IS_STATIC; then
        for i in "${resolved_indices[@]}"; do
            [[ "${load_sources[$i]}" == "pending" ]] && to_load+=("$i") || true
        done
    else
        to_load=("${pending_indices[@]}")
    fi

    for i in "${to_load[@]}"; do
        name="${names[$i]}"; id="${ids[$i]}"; fingerprint="${id}:${params[$i]}:${quants[$i]}:${max_contexts[$i]}:${disks[$i]}"
        if $INTERACTIVE_MODE; then
            # Position cursor on this model's row and show spinner (static: row of i in table; dynamic: first pending row)
            tput rc
            if $SORT_IS_STATIC; then
                line_off=1
                for idx in "${resolved_indices[@]}"; do
                    [[ "$idx" -eq "$i" ]] && break
                    ((line_off++)) || true
                done
                tput cud "$line_off"
            else
                tput cud $((1 + ${#resolved_indices[@]}))
            fi
            tput hpa "$USED_CTX_COL_POS"
        fi
        ollama run "$name" " " --keepalive "$KEEPALIVE_DURATION" --nowordwrap > /dev/null 2>&1 < /dev/null &
        ollama_pid=$!
        if $INTERACTIVE_MODE; then
            aligned_spinners "$ollama_pid" "$USED_CTX_COL_POS" "$VRAM_COL_POS" "$PROC_COL_POS"
        else
            wait "$ollama_pid"
        fi
        ps_info=""
        for _ in {1..10}; do ps_info=$(ollama ps | grep "$id" 2>/dev/null); [ -n "$ps_info" ] && break; sleep 0.1; done
        vram="-"; processor="-"; used_context="-"
        [ -n "$ps_info" ] && { vram=$(echo "$ps_info" | awk '{print $3, $4}'); processor=$(echo "$ps_info" | awk '{print $5, $6}'); used_context=$(echo "$ps_info" | awk '{print $7}'); }
        vrams[$i]="$vram"; processors[$i]="$processor"; used_contexts[$i]="$used_context"; load_sources[$i]="live"
        if $USE_CACHE && ! [[ "$vram" == "-" && "$processor" == "-" && "$used_context" == "-" ]]; then
            temp_cache_file="${CACHE_FILE_PATH}.tmp"
            grep -v "^$fingerprint:" "$CACHE_FILE_PATH" 2>/dev/null > "$temp_cache_file" || true
            echo "$fingerprint:$vram:$processor:$used_context" >> "$temp_cache_file"
            mv "$temp_cache_file" "$CACHE_FILE_PATH"
        fi

        if $SORT_IS_STATIC; then
            if $INTERACTIVE_MODE; then render_table; fi
        else
            # Move from pending to resolved and re-sort resolved
            new_pending=()
            for idx in "${pending_indices[@]}"; do [[ "$idx" != "$i" ]] && new_pending+=("$idx") || true; done
            pending_indices=("${new_pending[@]}")
            resolved_indices+=("$i")
            mapfile -t resolved_indices < <(sort_indices_by_column "${resolved_indices[@]}")
            if $INTERACTIVE_MODE; then render_table; fi
        fi
    done
fi

# --- Build sorted_indices for Phase 2 (non-interactive and quick mode) ---
if [ -n "$SORT_COL" ]; then
    mapfile -t sorted_indices < <(sort_indices_by_column "${!names[@]}")
else
    sorted_indices=("${!names[@]}")
fi

# --- Phase 2: Final Render ---
if $INTERACTIVE_MODE; then
    if $QUICK_MODE; then
        # In interactive quick mode, we need to print the table now
        printf "${BOLD}${YELLOW}%-*s %-*s %-*s %-*s %-*s %-*s %-*s${RESET}\n" "$max_name_len" "NAME" "$max_id_len" "ID" "$max_arch_len" "ARCH" "$max_params_len" "PARAMS" "$max_quant_len" "QUANT" "$max_disk_len" "DISK" "$max_context_len" "CTX(MAX)"
        for i in "${sorted_indices[@]}"; do
             printf "${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s\n" "$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_disk_len" "${disks[$i]}" "$max_context_len" "${max_contexts[$i]}"
        done
    else
        # Move cursor below the table so the shell prompt does not overwrite it (cursor was left at header by render_table)
        tput cud $((${#names[@]} + 1))
        printf '\n'
        tput cnorm
    fi
else
    # Non-interactive mode prints the complete, final table here.
    if $QUICK_MODE; then
        printf "${BOLD}${YELLOW}%-*s %-*s %-*s %-*s %-*s %-*s %-*s${RESET}\n" "$max_name_len" "NAME" "$max_id_len" "ID" "$max_arch_len" "ARCH" "$max_params_len" "PARAMS" "$max_quant_len" "QUANT" "$max_disk_len" "DISK" "$max_context_len" "CTX(MAX)"
    else
        printf "${BOLD}${YELLOW}%-*s %-*s %-*s %-*s %-*s %-*s %-*s %-10s %-10s %-15s${RESET}\n" "$max_name_len" "NAME" "$max_id_len" "ID" "$max_arch_len" "ARCH" "$max_params_len" "PARAMS" "$max_quant_len" "QUANT" "$max_disk_len" "DISK" "$max_context_len" "CTX(MAX)" "CTX(USED)" "VRAM" "PROCESSOR"
    fi

    for i in "${sorted_indices[@]}"; do
        vram_padded=$(printf "%-10s" "${vrams[$i]}"); proc_padded=$(printf "%-15s" "${processors[$i]}"); used_ctx_padded=$(printf "%-10s" "${used_contexts[$i]}")
        vram_colored="$vram_padded"; processor_colored="$proc_padded"; used_ctx_colored="$used_ctx_padded"
        if [[ ${load_sources[$i]} == "cached" ]]; then vram_colored="${CACHED_COLOR}${vram_padded}${RESET}"; processor_colored="${CACHED_COLOR}${proc_padded}${RESET}"; used_ctx_colored="${CACHED_COLOR}${used_ctx_padded}${RESET}";
        elif [[ ${load_sources[$i]} == "live" ]]; then vram_colored="${GREEN}${vram_padded}${RESET}"; processor_colored="${GREEN}${proc_padded}${RESET}"; used_ctx_colored="${GREEN}${used_ctx_padded}${RESET}"; fi
        
        printf "${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s" "$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_disk_len" "${disks[$i]}" "$max_context_len" "${max_contexts[$i]}"
        if ! $QUICK_MODE; then printf " %s %s %s" "$used_ctx_colored" "$vram_colored" "$processor_colored"; fi
        printf "\n"
    done
fi