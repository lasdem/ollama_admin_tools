#!/bin/bash

# ==============================================================================
# AUTO-DISCOVERY OLLAMA UPDATER
# 1. Updates standard models.
# 2. Automatically detects the Base Model for custom models using Hash Matching.
# ==============================================================================

TEMP_MODELFILE=$(mktemp)

echo "--- Building Dependency Tree... ---"

# 1. Create a temporary associative array emulation using a file
# We store "SHORT_HASH  MODEL_NAME" in a list for lookup later.
ID_MAP_FILE=$(mktemp)
trap 'rm -f "$TEMP_MODELFILE" "$ID_MAP_FILE" "$PROPS_MAP_FILE"' EXIT
ollama list | awk 'NR>1 {print $2, $1}' > "$ID_MAP_FILE"

# 2. Build properties map: "arch:params:quant model_name" for fingerprint fallback when hash link is broken
PROPS_MAP_FILE=$(mktemp)
while read -r m; do
    [ -z "$m" ] && continue
    details=$(ollama show "$m" 2>/dev/null)
    arch=$(echo "$details" | awk '/^    architecture/ {print $2; exit}')
    params=$(echo "$details" | awk '/^    parameters/ {print $2; exit}')
    quant=$(echo "$details" | awk '/^    quantization/ {print $2; exit}')
    printf "%s:%s:%s %s\n" "$arch" "$params" "$quant" "$m"
done < <(ollama list | awk 'NR>1 {print $1}') > "$PROPS_MAP_FILE"

# Function to look up a model name by its Hash (ID)
find_model_by_hash() {
    local full_hash="$1"
    # Take the first 12 chars to match 'ollama list' output format
    local short_hash="${full_hash:0:12}"
    
    # Grep the map file for this hash
    local result=$(grep "^$short_hash" "$ID_MAP_FILE" | awk '{print $2}' | head -n 1)
    echo "$result"
}

# Fallback: find parent by matching architecture, parameters, quantization (works when blob hash changed after parent update)
find_model_by_fingerprint() {
    local custom_name="$1"
    local details arch params quant fingerprint base_name m
    details=$(ollama show "$custom_name" 2>/dev/null)
    arch=$(echo "$details" | awk '/^    architecture/ {print $2; exit}')
    params=$(echo "$details" | awk '/^    parameters/ {print $2; exit}')
    quant=$(echo "$details" | awk '/^    quantization/ {print $2; exit}')
    fingerprint="${arch}:${params}:${quant}"
    base_name="${custom_name%%:*}"
    # Candidates: same fingerprint, exclude self and other *_num_ctx derivatives
    local same_base="" other=""
    while read -r m; do
        [ -z "$m" ] || [ "$m" = "$custom_name" ] && continue
        [[ "$m" == *"_num_ctx"* ]] && continue
        if [[ "${m%%:*}" == "$base_name" ]]; then
            [ -z "$same_base" ] && same_base="$m"
        else
            [ -z "$other" ] && other="$m"
        fi
    done < <(grep "^${fingerprint} " "$PROPS_MAP_FILE" 2>/dev/null | awk '{print $2}')
    if [ -n "$same_base" ]; then
        echo "$same_base"
    elif [ -n "$other" ]; then
        echo "$other"
    fi
}

# ------------------------------------------------------------------------------

ollama list | awk 'NR>1 {print $1}' | while read -r model_name; do
  echo "======================================================"
  echo "Processing: $model_name"

  # Capture only PARAMETER lines (user overrides). Do not capture TEMPLATE/SYSTEM/etc. to avoid template parse errors.
  EXISTING_PARAMS=$(ollama show --modelfile "$model_name" | grep "^PARAMETER")
  
  # Check if it's a standard model first
  echo "• Checking registry status..."
  
  if ollama pull "$model_name"; then
    # --- STANDARD MODEL ---
    echo "✓ Standard model updated."
    
    # If we had custom PARAMETER overrides, restore only those
    if [ -n "$EXISTING_PARAMS" ]; then
        echo "• Restoring local config overrides..."
        echo "FROM $model_name" > "$TEMP_MODELFILE"
        echo "$EXISTING_PARAMS" >> "$TEMP_MODELFILE"
        ollama create "$model_name" -f "$TEMP_MODELFILE"
    fi

  else
    # --- CUSTOM MODEL (Registry pull failed) ---
    echo "⚠ '$model_name' is custom. searching for parent..."

    # 1. Get the raw 'FROM' line. 
    # Example: FROM /root/.ollama/.../sha256-aeda25e63...
    RAW_FROM=$(ollama show --modelfile "$model_name" | grep "^FROM" | head -n 1)
    
    # 2. Extract just the SHA hash. 
    # This strips everything before "sha256-" or just takes the 2nd arg if it's a direct ID
    FROM_HASH=$(echo "$RAW_FROM" | sed -E 's/.*sha256-([a-f0-9]+).*/\1/')
    
    # If sed didn't match (maybe it was just "FROM aeda25..."), clean it up
    if [[ "$FROM_HASH" == "FROM "* ]]; then
        FROM_HASH=$(echo "$RAW_FROM" | awk '{print $2}')
    fi

    # 3. Find which installed model owns this Hash (primary)
    PARENT_MODEL=$(find_model_by_hash "$FROM_HASH")
    # 4. If hash link is broken (e.g. parent was updated), try fingerprint match (arch+params+quant)
    if [ -z "$PARENT_MODEL" ]; then
        PARENT_MODEL=$(find_model_by_fingerprint "$model_name")
        [ -n "$PARENT_MODEL" ] && echo "✓ Parent detected by fingerprint (arch/params/quant): $PARENT_MODEL"
    fi

    if [ -n "$PARENT_MODEL" ]; then
        echo "✓ Auto-detected Base Model: $PARENT_MODEL"
        echo "• Updating Base Model ($PARENT_MODEL)..."
        
        if ollama pull "$PARENT_MODEL"; then
            echo "• Rebuilding $model_name..."
            echo "FROM $PARENT_MODEL" > "$TEMP_MODELFILE"
            echo "$EXISTING_PARAMS" >> "$TEMP_MODELFILE"
            ollama create "$model_name" -f "$TEMP_MODELFILE"
            echo "✓ Success."
        else
            echo "❌ Detected parent $PARENT_MODEL but failed to pull it."
        fi
    else
        echo "❌ Could not auto-detect parent." 
        echo "   (The base model might have been updated/changed since this custom model was created, breaking the hash link.)"
        echo "   Skipping update for $model_name."
    fi
  fi
  
  echo ""
done

echo "--- All operations complete. ---"