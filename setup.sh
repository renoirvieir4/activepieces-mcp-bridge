#!/bin/bash
#
# Activepieces Enterprise Features + MCP Bridge Setup Script
#
# This script:
# 1. Patches Activepieces to enable all enterprise features (Community Edition)
# 2. Sets up an MCP Bridge server for Agent Zero compatibility
#
# Usage: ./setup.sh [ACTIVEPIECES_CONTAINER_NAME] [ACTIVEPIECES_URL]
#
# Example: ./setup.sh activepieces https://activepieces.godellab.com
#

set -e

# Configuration
CONTAINER_NAME="${1:-activepieces}"
ACTIVEPIECES_URL="${2:-https://activepieces.godellab.com}"
MCP_BRIDGE_PORT="${MCP_BRIDGE_PORT:-3100}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     Activepieces Enterprise Features + MCP Bridge Setup      ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""
echo "Container: $CONTAINER_NAME"
echo "URL: $ACTIVEPIECES_URL"
echo "MCP Bridge Port: $MCP_BRIDGE_PORT"
echo ""

# Check if container exists
if ! docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    echo "❌ Container '$CONTAINER_NAME' not found!"
    echo "   Make sure Activepieces is running first."
    exit 1
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 1: Patching Activepieces to enable all enterprise features"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# Patch the OPEN_SOURCE_PLAN in the container
docker exec "$CONTAINER_NAME" sh -c '
cd /usr/src/app/dist/packages/server/api

# Backup original file
cp main.cjs main.cjs.backup 2>/dev/null || true

# Apply patches to enable all features
sed -i "s/embeddingEnabled: false/embeddingEnabled: true/g" main.cjs
sed -i "s/globalConnectionsEnabled: false/globalConnectionsEnabled: true/g" main.cjs
sed -i "s/customRolesEnabled: false/customRolesEnabled: true/g" main.cjs
sed -i "s/environmentsEnabled: false/environmentsEnabled: true/g" main.cjs
sed -i "s/auditLogEnabled: false/auditLogEnabled: true/g" main.cjs
sed -i "s/managePiecesEnabled: false/managePiecesEnabled: true/g" main.cjs
sed -i "s/manageTemplatesEnabled: false/manageTemplatesEnabled: true/g" main.cjs
sed -i "s/customAppearanceEnabled: false/customAppearanceEnabled: true/g" main.cjs
sed -i "s/teamProjectsLimit: \"NONE\"/teamProjectsLimit: \"UNLIMITED\"/g" main.cjs
sed -i "s/projectRolesEnabled: false/projectRolesEnabled: true/g" main.cjs
sed -i "s/customDomainsEnabled: false/customDomainsEnabled: true/g" main.cjs
sed -i "s/apiKeysEnabled: false/apiKeysEnabled: true/g" main.cjs
sed -i "s/ssoEnabled: false/ssoEnabled: true/g" main.cjs
sed -i "s/includedAiCredits: 0/includedAiCredits: 1000000/g" main.cjs

echo "✅ Enterprise patches applied"
'

# Patch MCP trigger to expose parameters directly at trigger level
# This allows using {{trigger.to}} instead of {{trigger.body.to}}
echo "Applying MCP trigger patch..."
docker exec "$CONTAINER_NAME" sh -c '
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
'

echo "✅ All patches applied successfully"

echo ""
echo "Restarting Activepieces container to apply changes..."
docker restart "$CONTAINER_NAME"
sleep 10

echo "✅ Activepieces patched and restarted"
echo ""

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 2: Setting up MCP Bridge for Agent Zero"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# Create MCP Bridge directory if running from elsewhere
mkdir -p "$SCRIPT_DIR"

# Create package.json
cat > "$SCRIPT_DIR/package.json" << 'PACKAGE_EOF'
{
  "name": "activepieces-mcp-bridge",
  "version": "1.0.0",
  "type": "module",
  "scripts": {
    "start": "node server.js"
  },
  "dependencies": {
    "@modelcontextprotocol/sdk": "^1.25.1",
    "express": "^4.21.0",
    "zod": "^3.23.8"
  }
}
PACKAGE_EOF

# Create server.js
cat > "$SCRIPT_DIR/server.js" << 'SERVER_EOF'
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import express from "express";
import { z } from "zod";
import { randomUUID } from "crypto";

const ACTIVEPIECES_URL = process.env.ACTIVEPIECES_URL || "https://activepieces.godellab.com";
const PORT = process.env.PORT || 3100;

// Define your MCP tools here - each maps to an Activepieces flow
// Update the flowId values with your actual flow IDs from Activepieces
const TOOLS = [
  {
    flowId: null,
    name: "echo",
    description: "Test tool - echoes back the message to verify MCP is working",
    inputSchema: {
      message: z.string().describe("Message to echo"),
    },
    isTest: true,
  },
  // Add your Activepieces flows here:
  // {
  //   flowId: "YOUR_FLOW_ID_HERE",
  //   name: "your_tool_name",
  //   description: "Description of what this tool does",
  //   inputSchema: {
  //     param1: z.string().describe("Description of param1"),
  //   }
  // },
];

const app = express();
app.use(express.json());

async function callFlow(flowId, payload) {
  const url = `${ACTIVEPIECES_URL}/api/v1/webhooks/${flowId}/draft/sync`;
  console.log(`[Flow] Calling: ${url}`);
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`HTTP ${res.status}: ${text}`);
  try { return JSON.parse(text); } catch { return { result: text }; }
}

function createServer() {
  const server = new McpServer({ name: "Activepieces", version: "1.0.0" });

  for (const tool of TOOLS) {
    server.tool(tool.name, tool.description, tool.inputSchema, async (args) => {
      console.log(`[Tool] ${tool.name}:`, args);
      if (tool.isTest) {
        return { content: [{ type: "text", text: `Echo: ${args.message}\n\nMCP Bridge OK!` }] };
      }
      try {
        const result = await callFlow(tool.flowId, args);
        return { content: [{ type: "text", text: `Success: ${JSON.stringify(result)}` }] };
      } catch (e) {
        return { content: [{ type: "text", text: `Error: ${e.message}` }], isError: true };
      }
    });
  }

  return server;
}

// Session storage for stateful connections
const sessions = new Map();

// MCP endpoint - stateful with session management
app.all("/mcp", async (req, res) => {
  const sessionId = req.headers["mcp-session-id"] || req.query.sessionId;
  console.log(`[MCP] ${req.method} session=${sessionId || 'new'}`);

  let session = sessionId ? sessions.get(sessionId) : null;

  if (!session) {
    const newSessionId = randomUUID();
    const server = createServer();
    const transport = new StreamableHTTPServerTransport({
      sessionIdGenerator: () => newSessionId,
    });

    session = { server, transport, id: newSessionId, lastAccess: Date.now() };
    sessions.set(newSessionId, session);

    await server.connect(transport);
    console.log(`[MCP] New session: ${newSessionId}`);
  }

  session.lastAccess = Date.now();
  res.setHeader("mcp-session-id", session.id);

  try {
    if (req.method === "GET") {
      await session.transport.handleRequest(req, res);
    } else {
      await session.transport.handleRequest(req, res, req.body);
    }
  } catch (e) {
    console.error(`[MCP] Error:`, e.message);
    if (!res.headersSent) {
      res.status(500).json({ error: e.message });
    }
  }
});

// Cleanup old sessions every minute
setInterval(() => {
  const now = Date.now();
  for (const [id, session] of sessions) {
    if (now - session.lastAccess > 300000) { // 5 min timeout
      sessions.delete(id);
      try { session.transport.close(); session.server.close(); } catch {}
      console.log(`[MCP] Cleaned up session: ${id}`);
    }
  }
}, 60000);

app.get("/health", (_, res) => res.json({ ok: true, sessions: sessions.size, tools: TOOLS.map(t => t.name) }));
app.get("/tools", (_, res) => res.json(TOOLS.map(t => ({ name: t.name, description: t.description, flowId: t.flowId }))));

app.listen(PORT, () => {
  console.log(`
╔════════════════════════════════════════════════════════════╗
║              Activepieces MCP Bridge Server                ║
╠════════════════════════════════════════════════════════════╣
║  Endpoint: http://localhost:${PORT}/mcp                       ║
║  Health:   http://localhost:${PORT}/health                    ║
║  Tools:    http://localhost:${PORT}/tools                     ║
╠════════════════════════════════════════════════════════════╣
║  Activepieces URL: ${ACTIVEPIECES_URL.padEnd(36)}║
╚════════════════════════════════════════════════════════════╝
  `);
});
SERVER_EOF

# Create Dockerfile
cat > "$SCRIPT_DIR/Dockerfile" << 'DOCKER_EOF'
FROM node:20-alpine
WORKDIR /app
COPY package*.json ./
RUN npm install --production
COPY server.js ./
EXPOSE 3100
ENV PORT=3100
CMD ["node", "server.js"]
DOCKER_EOF

echo "Building MCP Bridge Docker image..."
docker build -t mcp-bridge "$SCRIPT_DIR" -q

# Stop existing bridge if running
docker rm -f mcp-bridge 2>/dev/null || true

echo "Starting MCP Bridge container..."
docker run -d \
  --name mcp-bridge \
  -p "$MCP_BRIDGE_PORT:3100" \
  -e "ACTIVEPIECES_URL=$ACTIVEPIECES_URL" \
  mcp-bridge

sleep 2

# Get bridge IP for Agent Zero
BRIDGE_IP=$(docker inspect mcp-bridge -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')

echo ""
echo "✅ MCP Bridge started successfully"
echo ""

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "                        SETUP COMPLETE                          "
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "🎉 All enterprise features are now enabled in Activepieces!"
echo ""
echo "📡 MCP Bridge is running at:"
echo "   - From host: http://localhost:$MCP_BRIDGE_PORT/mcp"
echo "   - From Docker: http://$BRIDGE_IP:3100/mcp"
echo ""
echo "🤖 Agent Zero Configuration:"
echo ""
echo '   {
     "name": "Activepieces",
     "type": "streaming-http",
     "url": "http://'"$BRIDGE_IP"':3100/mcp"
   }'
echo ""
echo "📝 To add Activepieces flows as MCP tools:"
echo "   1. Create a flow in Activepieces with 'MCP Tool' trigger"
echo "   2. Enable the flow"
echo "   3. Edit $SCRIPT_DIR/server.js"
echo "   4. Add your flow to the TOOLS array with the flowId"
echo "   5. Rebuild: docker build -t mcp-bridge $SCRIPT_DIR && docker restart mcp-bridge"
echo ""
echo "🔍 Verify setup:"
echo "   curl http://localhost:$MCP_BRIDGE_PORT/health"
echo "   curl http://localhost:$MCP_BRIDGE_PORT/tools"
echo ""
