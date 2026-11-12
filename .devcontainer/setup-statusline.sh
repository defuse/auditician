#!/bin/bash
set -euo pipefail

CLAUDE_DIR="/home/node/.claude"
SETTINGS_FILE="$CLAUDE_DIR/settings.json"

# Merge a JSON object into settings.json, preserving any other keys.
merge_settings() {
    if [ -f "$SETTINGS_FILE" ]; then
        tmp=$(mktemp)
        jq --argjson new "$1" '. + $new' "$SETTINGS_FILE" > "$tmp"
        mv "$tmp" "$SETTINGS_FILE"
    else
        echo "$1" | jq . > "$SETTINGS_FILE"
    fi
}

# Check if statusline is already set up
if [ -f "$CLAUDE_DIR/statusline.sh" ]; then
    echo "Claude statusline already installed, updating..."
    cd "$CLAUDE_DIR"
    git pull origin main || true
else
    # Clone the statusline repo into ~/.claude
    # The directory may already have config files, so we init and merge
    cd "$CLAUDE_DIR"
    git init
    git remote add origin https://github.com/defuse/claude-statusline.git
    git fetch origin
    git checkout -t origin/main

    # Configure settings.json with statusLine
    merge_settings '{"statusLine": {"type": "command", "command": "~/.claude/statusline.sh"}}'

    echo "Claude statusline installed successfully"
fi

# Applied on every container create, including rebuilds that reuse an
# existing config volume.
merge_settings '{"idleCompaction": false}'
