#!/bin/bash
#
# Stop Activepieces + MCP Bridge
#
set -e

COMPOSE_FILE="${COMPOSE_FILE:-/Users/rv/activepieces/docker-compose.local.yml}"
MCP_CONTAINER="mcp-bridge"

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║         Stopping Activepieces + MCP Bridge                   ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# Stop MCP Bridge
if docker ps --format '{{.Names}}' | grep -q "^${MCP_CONTAINER}$"; then
    echo "Stopping MCP Bridge..."
    docker stop "$MCP_CONTAINER" >/dev/null
    docker rm "$MCP_CONTAINER" >/dev/null
    echo "  MCP Bridge stopped"
fi

# Stop Activepieces stack
if [ -f "$COMPOSE_FILE" ]; then
    echo "Stopping Activepieces stack..."
    docker compose -f "$COMPOSE_FILE" down
    echo "  Activepieces stack stopped"
fi

echo ""
echo "All containers stopped."
echo ""
