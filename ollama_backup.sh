#!/bin/bash

BACKUP_DIR="ollama_modelfile_backups_$(date +%Y%m%d)"
mkdir -p "$BACKUP_DIR"

echo "Backing up all Modelfiles to directory: $BACKUP_DIR"

ollama list | awk 'NR>1 {print $1}' | while read -r model_name; do
  # Sanitize filename (replace : with _ for filesystem safety)
  safe_name=$(echo "$model_name" | tr ':' '_' | tr '/' '_')
  file_path="$BACKUP_DIR/$safe_name.Modelfile"
  
  echo "Backing up $model_name..."
  
  # Dump the raw Modelfile
  ollama show --modelfile "$model_name" > "$file_path"
done

echo "---"
echo "All configs backed up."
echo "To restore a specific model later, run:"
echo "ollama create <model_name> -f $BACKUP_DIR/<filename>"