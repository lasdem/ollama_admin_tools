#!/bin/bash

# ---
# ollama_ls_details.sh - v3.0
#
# A utility script to display a detailed list of Ollama models, including
# technical details, DISK size, VRAM usage, and more.
# Features a two-phase loading strategy for a more responsive UI.
# ---

# --- Configuration ---
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
CACHE_FILE_PATH="${SCRIPT_DIR}/ollama_details.cache" # Cache file location.
CACHE_EXPIRATION_SECONDS=$((60 * 60)) # Cache entries expire after 1 hour.

# --- Help Menu Function ---
show_help() {
cat << EOF
A utility script to display a detailed list of Ollama models.

USAGE:
  ./ollama_ls_details.sh [OPTIONS] [PATTERN]

OPTIONS:
  -p, --pattern <regex>   Filter models by a regular expression.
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
PATTERN=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    -p|--pattern) PATTERN="$2"; shift 2 ;;
    --no-progress) INTERACTIVE_MODE=false; shift ;;
    --no-cache) USE_CACHE=false; shift ;;
    *) PATTERN="$1"; shift ;;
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

# Spinner animation that directly replaces the placeholder
function aligned_spinners() {
    local pid_to_watch=$1; local spin_chars="/-\\|"; local i=0
    while kill -0 "$pid_to_watch" 2>/dev/null; do
        i=$(( (i+1) %4 )); local char="${spin_chars:$i:1}"
        # The user-provided, correct hpa values.
        tput hpa 110; printf "${YELLOW}%s${RESET}" "$char" # VRAM column
        tput hpa 121; printf "${YELLOW}%s${RESET}" "$char" # PROCESSOR column
        sleep 0.1
    done
}

# Progress bar using ASCII characters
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

# --- Define Header and Format ---
HEADER_FMT="%-40s %-15s %-12s %-8s %-8s %-10s %-10s %-10s %-15s\n"
DATA_FMT="${BLUE}${BOLD}%-40s${RESET} %-15s %-12s %-8s %-8s %-10s %-10s %-10s %-15s"
DATA_FMT_NO_COLOR="%-40s %-15s %-12s %-8s %-8s %-10s %-10s %-10s %-15s\n"

# ==============================================================================
# --- SCRIPT EXECUTION ---
# ==============================================================================

# --- Phase 1: Pre-computation of static data ---
declare -a names ids disks archs params quants contexts vrams processors
for line in "${model_lines[@]}"; do
    read -r name id disk_size unit_disk _ <<< "$line"
    names+=("$name"); ids+=("$id"); disks+=("${disk_size} ${unit_disk}")
    model_details=$(ollama show "$name" 2>/dev/null)
    arch=$(echo "$model_details" | awk '/^    architecture/ {print $2}')
    param=$(echo "$model_details" | awk '/^    parameters/ {print $2}')
    quant=$(echo "$model_details" | awk '/^    quantization/ {print $2}')
    context=$(echo "$model_details" | awk '/^    context length/ {print $NF}')
    archs+=("${arch:-"-"}"); params+=("${param:-"-"}"); quants+=("${quant:-"-"}"); contexts+=("${context:-"-"}")
    vrams+=("-"); processors+=("-")
done

# --- Setup for Display ---
if $INTERACTIVE_MODE; then
    tput civis
    trap 'tput rc; tput cr; tput el; tput cnorm; printf "\nCancelled by user.\n"; exit 1' SIGINT
fi

printf "${BOLD}${YELLOW}"
printf "$HEADER_FMT" "NAME" "ID" "ARCH" "PARAMS" "QUANT" "CONTEXT" "DISK" "VRAM" "PROCESSOR"
printf "${RESET}"

declare -a final_lines
for i in "${!names[@]}"; do
    final_lines+=("$(printf "$DATA_FMT" "${names[$i]}" "${ids[$i]}" "${archs[$i]}" "${params[$i]}" "${quants[$i]}" "${contexts[$i]}" "${disks[$i]}" "${vrams[$i]}" "${processors[$i]}")")
done

if $INTERACTIVE_MODE; then
    printf "%s\n" "${final_lines[@]}"
    print_progress_bar 0 ${#names[@]}
    tput sc
fi

# --- Phase 2: Slow-load of dynamic data ---
for i in "${!names[@]}"; do
    name="${names[$i]}"; id="${ids[$i]}"
    
    use_cached_data=false
    if $USE_CACHE; then
        cached_line=$(grep "^$id:" "$CACHE_FILE_PATH")
        if [ -n "$cached_line" ]; then
            IFS=':' read -r _ timestamp vram processor <<< "$cached_line"
            current_time=$(date +%s)
            if (( current_time - timestamp < CACHE_EXPIRATION_SECONDS )); then
                use_cached_data=true
                vrams[$i]="$vram"; processors[$i]="$processor"
            fi
        fi
    fi

    if ! $use_cached_data; then
        if $INTERACTIVE_MODE; then tput rc; tput cuu $((${#names[@]} - i)); fi
        
        ollama run "$name" " " --keepalive 5s --nowordwrap > /dev/null 2>&1 < /dev/null &
        ollama_pid=$!
        
        if $INTERACTIVE_MODE; then aligned_spinners $ollama_pid; else wait $ollama_pid; fi

        ps_info=""; for _ in {1..10}; do ps_info=$(ollama ps | grep "$id"); if [ -n "$ps_info" ]; then break; fi; sleep 0.1; done
        
        vram="-"; processor="-"
        if [ -n "$ps_info" ]; then
            vram=$(echo "$ps_info" | awk '{print $3, $4}'); processor=$(echo "$ps_info" | awk '{print $5, $6}')
        fi
        vrams[$i]="$vram"; processors[$i]="$processor"

        if $USE_CACHE; then
            current_time=$(date +%s); cache_entry="$id:$current_time:$vram:$processor"
            temp_cache_file="${CACHE_FILE_PATH}.tmp"; grep -v "^$id:" "$CACHE_FILE_PATH" > "$temp_cache_file"
            echo "$cache_entry" >> "$temp_cache_file"; mv "$temp_cache_file" "$CACHE_FILE_PATH"
        fi
    fi
    
    final_lines[$i]=$(printf "$DATA_FMT" "${names[$i]}" "${ids[$i]}" "${archs[$i]}" "${params[$i]}" "${quants[$i]}" "${contexts[$i]}" "${disks[$i]}" "${vrams[$i]}" "${processors[$i]}")
    
    if $INTERACTIVE_MODE; then
        if $use_cached_data; then
            tput rc; tput cuu $((${#names[@]} - i));
            tput hpa 110; printf "${CACHED_COLOR}(cached)${RESET}"
            sleep 0.2
        fi
        tput rc; tput cuu $((${#names[@]} - i)); tput cr; tput el
        printf "%s" "${final_lines[$i]}"
        tput rc
        print_progress_bar $((i + 1)) ${#names[@]}
    fi
done

# --- Final Output & Cleanup ---
if $INTERACTIVE_MODE; then
    tput rc; tput cr; tput el
    tput cnorm
else
    for i in "${!names[@]}"; do
        printf "$DATA_FMT_NO_COLOR" "${names[$i]}" "${ids[$i]}" "${archs[$i]}" "${params[$i]}" "${quants[$i]}" "${contexts[$i]}" "${disks[$i]}" "${vrams[$i]}" "${processors[$i]}"
    done
fi