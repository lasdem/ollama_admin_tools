#!/bin/bash

# ---
# ollama_ls_details.sh
#
# A utility script to display a detailed list of Ollama models, including
# DISK size, VRAM usage, PROCESSOR allocation, and CONTEXT length.
# Features a live progress indicator and supports regex filtering.
#
# USAGE:
#   ./ollama_ls_details.sh [pattern] [--no-progress]
#
# ARGUMENTS:
#   pattern (optional): A regex pattern to filter models by name.
#   --no-progress (optional): Disables the interactive UI and animations.
#                             Useful for scripting or logging.
#
# EXAMPLES:
#   ./ollama_ls_details.sh
#   ./ollama_ls_details.sh "mistral"
#   ./ollama_ls_details.sh "mistral|nemo" --no-progress
# ---

# --- Configuration ---
INTERACTIVE_MODE=true
PATTERN=""

# --- Argument Parsing ---
for arg in "$@"; do
  case $arg in
    --no-progress)
      INTERACTIVE_MODE=false
      shift
      ;;
    *)
      PATTERN="$arg"
      ;;
  esac
done

# --- Functions ---

# Spinner animation that monitors a given PID
function aligned_spinners() {
    local pid_to_watch=$1
    local spin_chars="/-\\|"
    local i=0
    while kill -0 "$pid_to_watch" 2>/dev/null; do
        i=$(( (i+1) %4 ))
        local char="${spin_chars:$i:1}"
        
        # Use tput hpa (Horizontal Position Absolute) for precise positioning
        tput hpa 63; printf "[%s]      " "$char"
        tput hpa 74; printf "[%s]            " "$char"
        tput hpa 90; printf "[%s]       " "$char"
        
        sleep 0.1
    done
}

# Progress bar using ASCII characters for maximum compatibility
function print_progress_bar() {
    local current=$1
    local total=$2
    local percentage=$((current * 100 / total))
    local filled_len=$((percentage * 40 / 100))
    local empty_len=$((40 - filled_len))
    local filled_bar=$(printf "%${filled_len}s" | tr ' ' '#')
    local empty_bar=$(printf "%${empty_len}s" | tr ' ' '-')

    # Move to start of line, clear it, then print the bar
    tput cr && tput el
    printf "Progress: [%s%s] %d%% (%d/%d)" "$filled_bar" "$empty_bar" "$percentage" "$current" "$total"
}


# --- Main Logic ---

# Ensure Ollama server is running
if ! ollama ps > /dev/null 2>&1; then
    echo "Ollama server is not running. Please start it first."
    exit 1
fi

# Build the command to list models, applying the filter if it exists
model_list_cmd="ollama ls | tail -n +2"
if [ -n "$PATTERN" ]; then
    model_list_cmd="$model_list_cmd | grep -E '$PATTERN'"
fi

# Read all relevant model lines into a Bash array
mapfile -t model_lines < <(eval "$model_list_cmd")

# Exit if no models are found
if [ ${#model_lines[@]} -eq 0 ]; then
    if [ -n "$PATTERN" ]; then
        echo "No models found matching the pattern: '$PATTERN'"
    else
        echo "No models found."
    fi
    exit 0
fi


# ==============================================================================
# --- NON-INTERACTIVE MODE ---
# ==============================================================================
if ! $INTERACTIVE_MODE; then
    printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" "NAME" "ID" "DISK" "VRAM" "PROCESSOR" "CONTEXT"
    for line in "${model_lines[@]}"; do
        read -r name id disk_size unit_disk _ <<< "$line"
        ollama run "$name" " " --keepalive 1m --nowordwrap > /dev/null 2>&1 < /dev/null
        ps_info=$(ollama ps | grep "$id")
        vram="-" processor="-" context="-"
        if [ -n "$ps_info" ]; then
            vram=$(echo "$ps_info" | awk '{print $3, $4}')
            processor=$(echo "$ps_info" | awk '{print $5, $6}')
            context=$(echo "$ps_info" | awk '{print $7}')
        fi
        printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" "$name" "$id" "${disk_size} ${unit_disk}" "$vram" "$processor" "$context"
    done
    exit 0
fi


# ==============================================================================
# --- INTERACTIVE MODE (FINAL ROBUST VERSION) ---
# ==============================================================================

# Hide cursor
tput civis

# Trap Ctrl+C to clean up and exit gracefully
trap 'kill $spinner_pid 2>/dev/null; tput rc; tput cr; tput el; tput cnorm; printf "\nCancelled by user.\n"; exit 1' SIGINT

# --- Initial Draw ---
printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" "NAME" "ID" "DISK" "RAM" "PROCESSOR" "CONTEXT"
for line in "${model_lines[@]}"; do
    read -r name id disk_size unit_disk _ <<< "$line"
    printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" "$name" "$id" "${disk_size} ${unit_disk}" "-" "-" "-"
done
print_progress_bar 0 ${#model_lines[@]}
tput sc # Save cursor position as our anchor

# --- Start Processing and Updating In Place ---
total_models=${#model_lines[@]}
for i in "${!model_lines[@]}"; do
    line="${model_lines[$i]}"
    read -r name id disk_size unit_disk _ <<< "$line"

    # Move cursor UP to the correct model line
    tput rc; tput cuu $((total_models - i))

    # Run ollama in the background
    ollama run "$name" " " --keepalive 5s --nowordwrap > /dev/null 2>&1 < /dev/null &
    ollama_pid=$!

    # Run the spinner, watching the ollama process
    aligned_spinners $ollama_pid

    # --- RELIABLE DATA FETCH ---
    # This is the fix for the race condition. After ollama run finishes,
    # we poll `ps` briefly until we get the data, guaranteeing we don't miss it.
    ps_info=""
    for _ in {1..10}; do # Try up to 10 times (1 second total)
        ps_info=$(ollama ps | grep "$id")
        if [ -n "$ps_info" ]; then break; fi
        sleep 0.1
    done

    # --- Update Line with Final Data ---
    vram="-" processor="-" context="-"
    if [ -n "$ps_info" ]; then
        vram=$(echo "$ps_info" | awk '{print $3, $4}')
        processor=$(echo "$ps_info" | awk '{print $5, $6}')
        context=$(echo "$ps_info" | awk '{print $7}')
    fi
    tput cr && tput el # Go to start of line and clear it
    printf "%-35s %-15s %-10s %-10s %-15s %-10s" "$name" "$id" "${disk_size} ${unit_disk}" "$vram" "$processor" "$context"

    # --- Update Progress Bar ---
    tput rc # Restore cursor to the anchor point (the progress bar line)
    print_progress_bar $((i + 1)) $total_models
done

# --- Final Cleanup ---
tput rc # Restore cursor to the progress bar line
tput cr && tput el # Clear the progress bar
printf "\n" # Move to a clean new line
tput cnorm # Restore the cursor