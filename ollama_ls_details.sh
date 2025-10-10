#!/bin/bash

# ---
# ollama_ls_details.sh
#
# A utility script to display a detailed list of Ollama models, including
# DISK size, VRAM usage, PROCESSOR allocation, and CONTEXT length.
#
# USAGE:
#   ./ollama_ls_details.sh
#       (Lists details for all models)
#
#   ./ollama_ls_details.sh "<regex_pattern>"
#       (Lists details for models whose names match the regex pattern)
#
# EXAMPLES:
#   ./ollama_ls_details.sh "mistral"
#       (Lists all models with "mistral" in their name)
#
#   ./ollama_ls_details.sh "nemo|small"
#       (Lists all models with "nemo" OR "small" in their name)
#
#   ./ollama_ls_details.sh "^mistral-nemo"
#       (Lists models whose names start with "mistral-nemo")
# ---

# The regex pattern is taken from the first command-line argument
PATTERN="$1"

# Ensure Ollama server is running before starting
if ! ollama ps > /dev/null 2>&1; then
    echo "Ollama server is not running. Please start it first."
    exit 1
fi

# Start with the base command and skip the header
model_list_cmd="ollama ls | tail -n +2"

# If a pattern was provided, filter the list using grep with extended regex
if [ -n "$PATTERN" ]; then
    model_list_cmd="$model_list_cmd | grep -E '$PATTERN'"
fi

# Read all relevant model lines into a Bash array called 'model_lines'.
# 'mapfile' (or 'readarray') is used to avoid stdin conflicts inside the loop.
# 'eval' is used here to execute the command string we constructed.
mapfile -t model_lines < <(eval "$model_list_cmd")

# If no models were found after filtering, inform the user and exit.
if [ ${#model_lines[@]} -eq 0 ]; then
    if [ -n "$PATTERN" ]; then
        echo "No models found matching the pattern: '$PATTERN'"
    else
        echo "No models found."
    fi
    exit 0
fi


# Print the header for the output
printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" "NAME" "ID" "DISK" "VRAM" "PROCESSOR" "CONTEXT"

# Now, iterate through the (potentially filtered) array of model lines
for line in "${model_lines[@]}"; do
    # Use 'read' with a "here-string" to safely parse the line from the array
    read -r name id disk_size unit_disk _ <<< "$line"

    # Run the model in the foreground. The script will wait here until the model
    # is fully loaded and has responded.
    # --keepalive ensures the model stays in memory after the command finishes.
    # We add '< /dev/null' as a final, explicit safeguard to prevent it
    # from reading any input.
    ollama run "$name" " " --keepalive 1m --nowordwrap > /dev/null 2>&1 < /dev/null

    # Since the command above completed, the model is guaranteed to be loaded.
    ps_info=$(ollama ps | grep "$id")

    # Initialize variables with a default value
    vram="-"
    processor="-"
    context="-"

    # If the model process is found, parse the details from 'ollama ps'
    if [ -n "$ps_info" ]; then
        vram=$(echo "$ps_info" | awk '{print $3, $4}')
        processor=$(echo "$ps_info" | awk '{print $5, $6}')
        context=$(echo "$ps_info" | awk '{print $7}')
    fi

    # Print the formatted output for the current model
    printf "%-35s %-15s %-10s %-10s %-15s %-10s\n" \
        "$name" \
        "$id" \
        "${disk_size} ${unit_disk}" \
        "$vram" \
        "$processor" \
        "$context"
done