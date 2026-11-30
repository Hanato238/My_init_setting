#!/data/data/com.termux/files/usr/bin/bash
# set_mcp_servers.sh - Copy shared/mcp.json MCP server definitions into mcp-config.json at the project root
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MCP_FILE="$SCRIPT_DIR/../../../shared/mcp.json"
OUTPUT_PATH="$SCRIPT_DIR/../../../mcp-config.json"

if ! command -v jq &>/dev/null; then
    echo "--- Installing jq ---"
    if command -v pkg &>/dev/null; then
        pkg install -y jq
    else
        apt-get update -y && apt-get install -y jq
    fi
fi

if [ ! -f "$MCP_FILE" ]; then
    echo "Error: MCP config not found: $MCP_FILE" >&2
    exit 1
fi

echo "[ Antigravity CLI ] Copying MCP servers from $MCP_FILE..."
jq . "$MCP_FILE" > "$OUTPUT_PATH"

echo "Done: $(jq -r '.mcpServers | keys | join(", ")' "$OUTPUT_PATH") -> $OUTPUT_PATH"
