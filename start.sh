#!/bin/bash
#
# Start Activepieces + MCP Bridge
# Uses docker-compose for Activepieces, then adds MCP Bridge
#
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Configuration
COMPOSE_FILE="${COMPOSE_FILE:-/Users/rv/activepieces/docker-compose.local.yml}"
AP_PORT="${AP_PORT:-8080}"
MCP_PORT="${MCP_PORT:-3100}"
# Network name created by docker-compose (project_network format)
NETWORK_NAME="activepieces_activepieces-network"

# Container names (must match docker-compose)
POSTGRES_CONTAINER="activepieces-postgres"
AP_CONTAINER="activepieces"
MCP_CONTAINER="mcp-bridge"

# Fixed secrets from docker-compose.local.yml
AP_JWT_SECRET="8e76d526dff3e200d9126f4eb252eb008b2e236549ff2e063fdeda20d59c2faf"

# MCP Bridge image
MCP_IMAGE="${MCP_IMAGE:-renoirvieira/activepieces-mcp-bridge:latest}"
BUILD_LOCAL="${BUILD_LOCAL:-false}"

# Database config
POSTGRES_USER="activepieces"
POSTGRES_PASSWORD="activepieces"
POSTGRES_DB="activepieces"

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║         Activepieces + MCP Bridge Startup Script             ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# =============================================================================
# Step 1: Start Activepieces via docker-compose
# =============================================================================
echo "▶ Step 1: Starting Activepieces stack..."

if [ ! -f "$COMPOSE_FILE" ]; then
    echo "  ERROR: docker-compose file not found: $COMPOSE_FILE"
    exit 1
fi

# Check if already running
if docker ps --format '{{.Names}}' | grep -q "^${AP_CONTAINER}$"; then
    echo "  Activepieces stack is already running"
else
    echo "  Starting with docker-compose..."
    docker compose -f "$COMPOSE_FILE" up -d

    echo "  Waiting for Activepieces to be ready..."
    for i in {1..120}; do
        if curl -s "http://localhost:${AP_PORT}/api/v1/flags" >/dev/null 2>&1; then
            echo "  Activepieces is ready!"
            break
        fi
        if [ $i -eq 120 ]; then
            echo "  ERROR: Activepieces failed to start"
            docker compose -f "$COMPOSE_FILE" logs --tail 30
            exit 1
        fi
        sleep 2
        printf "\r  Waiting... (%d/120)" $i
    done
    echo ""
fi

# =============================================================================
# Step 1.5: Apply MCP Trigger Patch
# =============================================================================
echo ""
echo "▶ Step 1.5: Applying MCP trigger patch..."

# Patch MCP trigger to expose parameters directly at trigger level
# This allows using {{trigger.to}} instead of {{trigger.body.to}}
docker exec "$AP_CONTAINER" sh -c '
MCP_FILE=$(find /usr/src/app -name "mcp-tool.js" -path "*piece-mcp*" 2>/dev/null | head -1)
if [ -n "$MCP_FILE" ]; then
    if grep -q "context.payload.body" "$MCP_FILE"; then
        echo "  MCP trigger already patched"
    else
        sed -i "s/return \[context.payload\];/return [{ ...context.payload.body, _request: context.payload }];/" "$MCP_FILE"
        echo "  MCP trigger patched - now use {{trigger.to}} instead of {{trigger.body.to}}"
    fi
else
    echo "  MCP piece not found (will be patched when installed)"
fi
' 2>/dev/null

# =============================================================================
# Step 2: Wait for User Setup (if new installation)
# =============================================================================
echo ""
echo "▶ Step 2: Checking for user account..."

# Wait for database to be ready
sleep 2

# Check if any user exists
USER_EXISTS=$(docker exec "$POSTGRES_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -t -c \
    "SELECT COUNT(*) FROM \"user\";" 2>/dev/null | tr -d ' \n' || echo "0")

if [ -z "$USER_EXISTS" ] || [ "$USER_EXISTS" = "0" ] || [ "$USER_EXISTS" = "" ]; then
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  No user account found. Please complete setup:               ║"
    echo "║                                                              ║"
    echo "║  1. Open http://localhost:${AP_PORT} in your browser              ║"
    echo "║  2. Create your admin account                                ║"
    echo "║  3. Press Enter here when done...                            ║"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""
    read -r -p "Press Enter after creating your account..."

    # Verify user was created
    for i in {1..10}; do
        USER_EXISTS=$(docker exec "$POSTGRES_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -t -c \
            "SELECT COUNT(*) FROM \"user\";" 2>/dev/null | tr -d ' \n' || echo "0")
        if [ "$USER_EXISTS" != "0" ] && [ -n "$USER_EXISTS" ]; then
            echo "  User account detected!"
            break
        fi
        sleep 2
    done
else
    echo "  User account found"
fi

# =============================================================================
# Step 3: Generate JWT Token from Database
# =============================================================================
echo ""
echo "▶ Step 3: Generating API token..."

# Get user info from database
USER_INFO=$(docker exec "$POSTGRES_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -t -c "
SELECT
    u.id,
    u.\"platformId\",
    ui.\"tokenVersion\",
    p.id as project_id
FROM \"user\" u
JOIN user_identity ui ON u.\"identityId\" = ui.id
JOIN project p ON p.\"ownerId\" = u.id
LIMIT 1;
" 2>/dev/null | head -1)

if [ -z "$USER_INFO" ] || [ "$USER_INFO" = " " ]; then
    echo "  ERROR: Could not find user in database"
    echo "  Please create an account at http://localhost:${AP_PORT} first"
    exit 1
fi

# Parse user info
USER_ID=$(echo "$USER_INFO" | awk -F'|' '{gsub(/^ +| +$/, "", $1); print $1}')
PLATFORM_ID=$(echo "$USER_INFO" | awk -F'|' '{gsub(/^ +| +$/, "", $2); print $2}')
TOKEN_VERSION=$(echo "$USER_INFO" | awk -F'|' '{gsub(/^ +| +$/, "", $3); print $3}')
PROJECT_ID=$(echo "$USER_INFO" | awk -F'|' '{gsub(/^ +| +$/, "", $4); print $4}')

# Generate token using the fixed JWT secret from docker-compose
TOKEN=$(node -e "
const jwt = require('jsonwebtoken');
const token = jwt.sign({
  id: '$USER_ID',
  type: 'USER',
  projectId: '$PROJECT_ID',
  platform: { id: '$PLATFORM_ID' },
  tokenVersion: '$TOKEN_VERSION'
}, '$AP_JWT_SECRET', {
  expiresIn: '365d',
  issuer: 'activepieces',
  keyid: '1',
  algorithm: 'HS256'
});
console.log(token);
" 2>/dev/null)

if [ -z "$TOKEN" ]; then
    echo "  ERROR: Failed to generate token (is jsonwebtoken installed?)"
    echo "  Run: npm install jsonwebtoken"
    exit 1
fi

echo "  Token generated: ${TOKEN:0:50}..."

# Verify token works
VERIFY=$(curl -s "http://localhost:${AP_PORT}/api/v1/users/me" \
    -H "Authorization: Bearer $TOKEN" 2>/dev/null | grep -c '"id"' || echo "0")

if [ "$VERIFY" = "0" ]; then
    echo "  WARNING: Token verification failed, but continuing..."
else
    echo "  Token verified successfully!"
fi

# =============================================================================
# Step 4: Start MCP Bridge
# =============================================================================
echo ""
echo "▶ Step 4: Starting MCP Bridge..."

# Stop existing container
docker rm -f "$MCP_CONTAINER" 2>/dev/null || true

# Build or pull image
if [ "$BUILD_LOCAL" = "true" ]; then
    echo "  Building MCP Bridge image locally..."
    docker build -t mcp-bridge "$SCRIPT_DIR" -q >/dev/null
    MCP_IMAGE="mcp-bridge"
else
    echo "  Using image: $MCP_IMAGE"
fi

# Start container on same network as activepieces
# Use container name for internal Docker network communication
docker run -d \
    --name "$MCP_CONTAINER" \
    --network "$NETWORK_NAME" \
    -p "${MCP_PORT}:3100" \
    -e ACTIVEPIECES_URL="http://${AP_CONTAINER}:80" \
    -e ACTIVEPIECES_TOKEN="$TOKEN" \
    -e PORT=3100 \
    --restart unless-stopped \
    "$MCP_IMAGE" >/dev/null

echo "  MCP Bridge started!"

# Wait for MCP Bridge to be ready
sleep 3

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║                     ✓ STARTUP COMPLETE                       ║"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║  Activepieces:  http://localhost:${AP_PORT}                         ║"
echo "║  MCP Bridge:    http://localhost:${MCP_PORT}/mcp                     ║"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║  Claude Code / MCP Client config:                            ║"
echo "║  {                                                           ║"
echo "║    \"name\": \"activepieces\",                                  ║"
echo "║    \"type\": \"streamable-http\",                               ║"
echo "║    \"url\": \"http://localhost:${MCP_PORT}/mcp\"                      ║"
echo "║  }                                                           ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# Show discovered tools
echo "Discovered MCP Tools:"
curl -s "http://localhost:${MCP_PORT}/tools" 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print('  Static:', ', '.join(data.get('static', [])))
    dynamic = data.get('dynamic', [])
    if dynamic:
        for t in dynamic:
            print(f\"  - {t['name']}: {t['description']}\")
    else:
        print('  Dynamic: (none yet - create MCP-triggered flows in Activepieces)')
except:
    print('  (could not fetch tools)')
" 2>/dev/null

echo ""
echo "MCP Bridge logs:"
docker logs "$MCP_CONTAINER" 2>&1 | grep -E "(Auto-Discovery|tools)" | tail -5
echo ""
