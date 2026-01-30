#!/bin/bash

# ==============================================================================
# AUTO-DISCOVERY OLLAMA UPDATER
# 1. Updates standard models.
# 2. Automatically detects the Base Model for custom models using Hash Matching.
# ==============================================================================

TEMP_MODELFILE=$(mktemp)
trap 'rm -f "$TEMP_MODELFILE"' EXIT

echo "--- Building Dependency Tree... ---"

# 1. Create a temporary associative array emulation using a file
# We store "SHORT_HASH  MODEL_NAME" in a list for lookup later.
ID_MAP_FILE=$(mktemp)
ollama list | awk 'NR>1 {print $2, $1}' > "$ID_MAP_FILE"

# Function to look up a model name by its Hash (ID)
find_model_by_hash() {
    local full_hash="$1"
    # Take the first 12 chars to match 'ollama list' output format
    local short_hash="${full_hash:0:12}"
    
    # Grep the map file for this hash
    local result=$(grep "^$short_hash" "$ID_MAP_FILE" | awk '{print $2}' | head -n 1)
    echo "$result"
}

# ------------------------------------------------------------------------------

ollama list | awk 'NR>1 {print $1}' | while read -r model_name; do
  echo "======================================================"
  echo "Processing: $model_name"

  # Capture existing config (Params, Template, System) - exclude FROM
  EXISTING_CONFIG=$(ollama show --modelfile "$model_name" | grep -vE "^FROM|^#")
  
  # Check if it's a standard model first
  echo "• Checking registry status..."
  
  if ollama pull "$model_name"; then
    # --- STANDARD MODEL ---
    echo "✓ Standard model updated."
    
    # If we had custom params (like a tweaked standard model), restore them
    if [ -n "$EXISTING_CONFIG" ]; then
        echo "• Restoring local config overrides..."
        echo "FROM $model_name" > "$TEMP_MODELFILE"
        echo "$EXISTING_CONFIG" >> "$TEMP_MODELFILE"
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

    # 3. Find which installed model owns this Hash
    PARENT_MODEL=$(find_model_by_hash "$FROM_HASH")

    if [ -n "$PARENT_MODEL" ]; then
        echo "✓ Auto-detected Base Model: $PARENT_MODEL"
        echo "• Updating Base Model ($PARENT_MODEL)..."
        
        if ollama pull "$PARENT_MODEL"; then
            echo "• Rebuilding $model_name..."
            echo "FROM $PARENT_MODEL" > "$TEMP_MODELFILE"
            echo "$EXISTING_CONFIG" >> "$TEMP_MODELFILE"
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

# Cleanup
rm -f "$ID_MAP_FILE"
echo "--- All operations complete. ---"