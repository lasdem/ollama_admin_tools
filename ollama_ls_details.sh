#!/bin/bash

# ---
# ollama_ls_details.sh - v4.5 (Final)
#
# A utility script to display a detailed list of Ollama models.
# This version introduces a pre-scan phase for dynamic column sizing,
# content-based caching, and an optional quick mode.
#
# FIXES in v4.5:
#   - Implemented strict argument parsing to handle unknown flags gracefully.
#   - Prevents user errors like providing multiple patterns or typos in flags.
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
  ./ollama_ls_details.sh [OPTIONS] [PATTERN]

OPTIONS:
  -p, --pattern <regex>   Filter models by a regular expression.
  --quick                 Quick mode. Skips the slow VRAM/PROCESSOR loading.
  --no-progress           Disable the interactive UI and animations.
  --no-cache              Force a fresh run, ignoring and not writing to the cache.
  -h, --help              Display this help menu and exit.

ARGUMENTS:
  [PATTERN]               (Optional) A regex pattern to filter models. Can be
                          specified once, either positionally or with -p.
EOF
}

# --- Argument & Mode Parsing ---
INTERACTIVE_MODE=true
USE_CACHE=true
QUICK_MODE=false
PATTERN=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_help
      exit 0
      ;;
    -p|--pattern)
      if [ -z "$2" ]; then echo "Error: Option '$1' requires an argument." >&2; exit 1; fi
      if [ -n "$PATTERN" ]; then echo "Error: Pattern specified multiple times." >&2; exit 1; fi
      PATTERN="$2"
      shift 2
      ;;
    --quick)
      QUICK_MODE=true
      shift
      ;;
    --no-progress)
      INTERACTIVE_MODE=false
      shift
      ;;
    --no-cache)
      USE_CACHE=false
      shift
      ;;
    -*) # Catch any other option that starts with a dash
      echo "Error: Unrecognized option '$1'" >&2
      echo >&2
      show_help
      exit 1
      ;;
    *) # Handle positional argument
      if [ -n "$PATTERN" ]; then echo "Error: Only one pattern can be specified." >&2; echo >&2; show_help; exit 1; fi
      PATTERN="$1"
      shift
      ;;
  esac
done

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
    local vram_col=$2; local proc_col=$3
    while kill -0 "$pid_to_watch" 2>/dev/null; do
        i=$(( (i+1) %4 )); local char="${spin_chars:$i:1}"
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


# --- Main Logic ---
if ! ollama ps > /dev/null 2>&1; then echo "Ollama server is not running. Please start it first." >&2; exit 1; fi
model_list_cmd="ollama ls | tail -n +2"; if [ -n "$PATTERN" ]; then model_list_cmd="$model_list_cmd | grep -E '$PATTERN'"; fi
mapfile -t model_lines < <(eval "$model_list_cmd")
if [ ${#model_lines[@]} -eq 0 ]; then if [ -n "$PATTERN" ]; then echo "No models found matching pattern: '$PATTERN'"; else echo "No models found."; fi; exit 0; fi
if $USE_CACHE; then touch "$CACHE_FILE_PATH"; fi

# --- Phase 0: Pre-scan ---
declare -a names ids disks archs params quants contexts vrams processors load_sources
max_name_len=4; max_id_len=2; max_arch_len=4; max_params_len=6; max_quant_len=5; max_context_len=7; max_disk_len=4

for line in "${model_lines[@]}"; do
    read -r name id disk_size unit_disk _ <<< "$line"
    names+=("$name"); ids+=("$id"); disk="${disk_size} ${unit_disk}"; disks+=("$disk")
    model_details=$(ollama show "$name" 2>/dev/null)
    arch=$(echo "$model_details" | awk '/^    architecture/ {print $2}'); archs+=("${arch:-"-"}")
    param=$(echo "$model_details" | awk '/^    parameters/ {print $2}'); params+=("${param:-"-"}")
    quant=$(echo "$model_details" | awk '/^    quantization/ {print $2}'); quants+=("${quant:-"-"}")
    context=$(echo "$model_details" | awk '/^    context length/ {print $NF}'); contexts+=("${context:-"-"}")
    vrams+=("-"); processors+=("-"); load_sources+=("pending")

    if (( ${#name} > max_name_len )); then max_name_len=${#name}; fi
    if (( ${#id} > max_id_len )); then max_id_len=${#id}; fi
    if (( ${#arch} > max_arch_len )); then max_arch_len=${#arch}; fi
    if (( ${#param} > max_params_len )); then max_params_len=${#param}; fi
    if (( ${#quant} > max_quant_len )); then max_quant_len=${#quant}; fi
    if (( ${#context} > max_context_len )); then max_context_len=${#context}; fi
    if (( ${#disk} > max_disk_len )); then max_disk_len=${#disk}; fi
done

# --- Define Dynamic Formats ---
((max_name_len++)); ((max_id_len++)); ((max_arch_len++)); ((max_params_len++)); ((max_quant_len++)); ((max_context_len++)); ((max_disk_len++));
HEADER_FMT_BASE="%-*s %-*s %-*s %-*s %-*s %-*s %-*s"
DATA_FMT_BASE="${BLUE}${BOLD}%-*s${RESET} %-*s %-*s %-*s %-*s %-*s %-*s"
VRAM_COL_POS=$((max_name_len + max_id_len + max_arch_len + max_params_len + max_quant_len + max_context_len + max_disk_len + 8 - 1))
PROC_COL_POS=$((VRAM_COL_POS + 10 + 1))
if ! $QUICK_MODE; then
    HEADER_FMT="${HEADER_FMT_BASE} %-10s %-15s\n"; DATA_FMT="${DATA_FMT_BASE} %s %s"
else
    HEADER_FMT="${HEADER_FMT_BASE}\n"; DATA_FMT="${DATA_FMT_BASE}"
fi

# ==============================================================================
# --- SCRIPT EXECUTION ---
# ==============================================================================

if $INTERACTIVE_MODE; then tput civis; trap 'tput rc; tput cr; tput el; tput cnorm; printf "\nCancelled by user.\n"; exit 1' SIGINT; fi

# --- Phase 1: Display pre-computed data ---
header_args=("$max_name_len" "NAME" "$max_id_len" "ID" "$max_arch_len" "ARCH" "$max_params_len" "PARAMS" "$max_quant_len" "QUANT" "$max_context_len" "CONTEXT" "$max_disk_len" "DISK")
if ! $QUICK_MODE; then header_args+=("VRAM" "PROCESSOR"); fi
printf "${BOLD}${YELLOW}"; printf "$HEADER_FMT" "${header_args[@]}"; printf "${RESET}"

declare -a final_lines
for i in "${!names[@]}"; do
    vram_padded=$(printf "%-10s" "${vrams[$i]}"); proc_padded=$(printf "%-15s" "${processors[$i]}")
    args=("$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_context_len" "${contexts[$i]}" "$max_disk_len" "${disks[$i]}")
    if ! $QUICK_MODE; then args+=("$vram_padded" "$proc_padded"); fi
    final_lines+=("$(printf "$DATA_FMT" "${args[@]}")")
done

if $INTERACTIVE_MODE; then printf "%s\n" "${final_lines[@]}"; fi
if $QUICK_MODE; then if ! $INTERACTIVE_MODE; then printf "%s\n" "${final_lines[@]}" | sed 's/\x1b\[[0-9;]*m//g'; fi; exit 0; fi
if $INTERACTIVE_MODE; then print_progress_bar 0 ${#names[@]}; tput sc; fi

# --- Phase 2: Slow-load of dynamic data ---
for i in "${!names[@]}"; do
    name="${names[$i]}"; id="${ids[$i]}"; fingerprint="${id}:${params[$i]}:${quants[$i]}:${contexts[$i]}:${disks[$i]}"
    
    use_cached_data=false
    if $USE_CACHE; then
        cached_line=$(grep "^$fingerprint:" "$CACHE_FILE_PATH")
        if [ -n "$cached_line" ]; then
            data_part="${cached_line#"$fingerprint:"}"; IFS=':' read -r vram processor <<< "$data_part"; use_cached_data=true
            vrams[$i]="$vram"; processors[$i]="$processor"; load_sources[$i]="cached"
        fi
    fi

    if ! $use_cached_data; then
        if $INTERACTIVE_MODE; then tput rc; tput cuu $((${#names[@]} - i)); fi
        ollama run "$name" " " --keepalive "$KEEPALIVE_DURATION" --nowordwrap > /dev/null 2>&1 < /dev/null &
        ollama_pid=$!
        if $INTERACTIVE_MODE; then aligned_spinners $ollama_pid "$VRAM_COL_POS" "$PROC_COL_POS"; else wait $ollama_pid; fi
        ps_info=""; for _ in {1..10}; do ps_info=$(ollama ps | grep "$id"); if [ -n "$ps_info" ]; then break; fi; sleep 0.1; done
        vram="-"; processor="-"; if [ -n "$ps_info" ]; then vram=$(echo "$ps_info" | awk '{print $3, $4}'); processor=$(echo "$ps_info" | awk '{print $5, $6}'); fi
        vrams[$i]="$vram"; processors[$i]="$processor"; load_sources[$i]="live"
        if $USE_CACHE; then
            cache_entry="$fingerprint:$vram:$processor"; temp_cache_file="${CACHE_FILE_PATH}.tmp"
            grep -v "^$fingerprint:" "$CACHE_FILE_PATH" > "$temp_cache_file"; echo "$cache_entry" >> "$temp_cache_file"; mv "$temp_cache_file" "$CACHE_FILE_PATH"
        fi
    fi
    
    # --- Prepare padded and colored strings for final output ---
    vram_padded=$(printf "%-10s" "${vrams[$i]}"); proc_padded=$(printf "%-15s" "${processors[$i]}")
    vram_colored="$vram_padded"; processor_colored="$proc_padded" # Default
    if [[ ${load_sources[$i]} == "cached" ]]; then vram_colored="${CACHED_COLOR}${vram_padded}${RESET}"; processor_colored="${CACHED_COLOR}${proc_padded}${RESET}";
    elif [[ ${load_sources[$i]} == "live" ]]; then vram_colored="${GREEN}${vram_padded}${RESET}"; processor_colored="${GREEN}${proc_padded}${RESET}";
    fi

    args=("$max_name_len" "${names[$i]}" "$max_id_len" "${ids[$i]}" "$max_arch_len" "${archs[$i]}" "$max_params_len" "${params[$i]}" "$max_quant_len" "${quants[$i]}" "$max_context_len" "${contexts[$i]}" "$max_disk_len" "${disks[$i]}" "$vram_colored" "$processor_colored")
    final_lines[$i]="$(printf "$DATA_FMT" "${args[@]}")"
    
    if $INTERACTIVE_MODE; then
        if $use_cached_data; then tput rc; tput cuu $((${#names[@]} - i)); tput hpa "$VRAM_COL_POS"; printf "${CACHED_COLOR}(cached)${RESET}"; sleep 0.2; fi
        tput rc; tput cuu $((${#names[@]} - i)); tput cr; tput el; printf "%s" "${final_lines[$i]}"; tput rc; print_progress_bar $((i + 1)) ${#names[@]}
    fi
done

# --- Final Output & Cleanup ---
if $INTERACTIVE_MODE; then
    tput rc; tput cr; tput el; tput cnorm
else
    # In non-interactive mode, print the final, complete block of data
    printf "%s\n" "${final_lines[@]}"
fi