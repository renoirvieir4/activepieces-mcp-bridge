#!/usr/bin/env python3
"""
Activepieces Enterprise Features + MCP Bridge Setup Script

This script:
1. Patches Activepieces to enable all enterprise features (Community Edition)
2. Sets up an MCP Bridge server with auto-discovery for Agent Zero compatibility
3. Generates JWT tokens automatically from local Activepieces settings

Usage: python setup.py [ACTIVEPIECES_CONTAINER_NAME]
Example: python setup.py activepieces
"""

import subprocess
import sys
import os
import time
import json
from pathlib import Path

# Configuration
CONTAINER_NAME = sys.argv[1] if len(sys.argv) > 1 else "activepieces"
MCP_BRIDGE_PORT = os.environ.get("MCP_BRIDGE_PORT", "3100")
SCRIPT_DIR = Path(__file__).parent.absolute()
SETTINGS_FILE = Path.home() / ".activepieces" / "settings.json"


def run(cmd, check=True, capture=False):
    """Run a shell command."""
    result = subprocess.run(cmd, shell=True, capture_output=capture, text=True)
    if check and result.returncode != 0:
        if capture:
            print(f"Error: {result.stderr}")
        raise Exception(f"Command failed: {cmd}")
    return result


def docker_exec(container, command):
    """Execute command inside Docker container."""
    return run(f'docker exec {container} sh -c \'{command}\'')


def print_header(text):
    print("\n" + "━" * 64)
    print(text)
    print("━" * 64)


def get_container_ip(container_name):
    """Get Docker container IP address."""
    result = run(
        f"docker inspect {container_name} --format '{{{{range .NetworkSettings.Networks}}}}{{{{.IPAddress}}}}{{{{end}}}}'",
        capture=True
    )
    return result.stdout.strip()


def main():
    print("╔══════════════════════════════════════════════════════════════╗")
    print("║   Activepieces Enterprise + MCP Bridge Auto-Discovery Setup ║")
    print("╚══════════════════════════════════════════════════════════════╝")
    print(f"\nContainer: {CONTAINER_NAME}")
    print(f"MCP Bridge Port: {MCP_BRIDGE_PORT}")
    print(f"Settings: {SETTINGS_FILE}\n")

    # Check if container exists
    result = run(f"docker ps -a --format '{{{{.Names}}}}' | grep -q '^{CONTAINER_NAME}$'",
                 check=False, capture=True)
    if result.returncode != 0:
        print(f"❌ Container '{CONTAINER_NAME}' not found!")
        print("   Make sure Activepieces is running first.")
        sys.exit(1)

    # =========================================================================
    # Step 1: Patch Activepieces
    # =========================================================================
    print_header("Step 1: Patching Activepieces to enable all enterprise features")

    patch_script = """
cd /usr/src/app/dist/packages/server/api
cp main.cjs main.cjs.backup 2>/dev/null || true
sed -i 's/embeddingEnabled: false/embeddingEnabled: true/g' main.cjs
sed -i 's/globalConnectionsEnabled: false/globalConnectionsEnabled: true/g' main.cjs
sed -i 's/customRolesEnabled: false/customRolesEnabled: true/g' main.cjs
sed -i 's/environmentsEnabled: false/environmentsEnabled: true/g' main.cjs
sed -i 's/auditLogEnabled: false/auditLogEnabled: true/g' main.cjs
sed -i 's/managePiecesEnabled: false/managePiecesEnabled: true/g' main.cjs
sed -i 's/manageTemplatesEnabled: false/manageTemplatesEnabled: true/g' main.cjs
sed -i 's/customAppearanceEnabled: false/customAppearanceEnabled: true/g' main.cjs
sed -i 's/teamProjectsLimit: "NONE"/teamProjectsLimit: "UNLIMITED"/g' main.cjs
sed -i 's/projectRolesEnabled: false/projectRolesEnabled: true/g' main.cjs
sed -i 's/customDomainsEnabled: false/customDomainsEnabled: true/g' main.cjs
sed -i 's/apiKeysEnabled: false/apiKeysEnabled: true/g' main.cjs
sed -i 's/ssoEnabled: false/ssoEnabled: true/g' main.cjs
sed -i 's/includedAiCredits: 0/includedAiCredits: 1000000/g' main.cjs
echo "Enterprise patches applied"
"""
    docker_exec(CONTAINER_NAME, patch_script)
    print("✅ Enterprise patches applied successfully")

    # Patch MCP trigger to expose parameters directly at trigger level
    # This allows using {{trigger.to}} instead of {{trigger.body.to}}
    print("Applying MCP trigger patch...")
    mcp_patch_script = """
MCP_FILE=$(find /usr/src/app -name "mcp-tool.js" -path "*piece-mcp*" 2>/dev/null | head -1)
if [ -n "$MCP_FILE" ]; then
    if grep -q "context.payload.body" "$MCP_FILE"; then
        echo "MCP trigger already patched"
    else
        sed -i 's/return \\[context.payload\\];/return [{ ...context.payload.body, _request: context.payload }];/' "$MCP_FILE"
        echo "MCP trigger patched - now use {{trigger.to}} instead of {{trigger.body.to}}"
    fi
else
    echo "MCP piece not found (will be patched when installed)"
fi
"""
    docker_exec(CONTAINER_NAME, mcp_patch_script)
    print("✅ All patches applied successfully")

    print("\nRestarting Activepieces container...")
    run(f"docker restart {CONTAINER_NAME}")
    time.sleep(10)
    print("✅ Activepieces patched and restarted")

    # =========================================================================
    # Step 2: Setup MCP Bridge with Auto-Discovery
    # =========================================================================
    print_header("Step 2: Setting up MCP Bridge with Auto-Discovery")

    # Create package.json
    package_json = {
        "name": "activepieces-mcp-bridge",
        "version": "1.0.0",
        "type": "module",
        "scripts": {"start": "node server.js"},
        "dependencies": {
            "@modelcontextprotocol/sdk": "^1.25.1",
            "express": "^4.21.0",
            "jsonwebtoken": "^9.0.2",
            "zod": "^3.23.8"
        }
    }
    (SCRIPT_DIR / "package.json").write_text(json.dumps(package_json, indent=2))

    # Create server.js with API-based auto-discovery (stateless mode)
    server_js = '''import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import express from "express";
import { z } from "zod";

// Configuration
const ACTIVEPIECES_URL = process.env.ACTIVEPIECES_URL || "http://activepieces:3000";
const ACTIVEPIECES_TOKEN = process.env.ACTIVEPIECES_TOKEN || "";
const PROJECT_ID = process.env.PROJECT_ID || "";
const PORT = process.env.PORT || 3100;
const REFRESH_INTERVAL = parseInt(process.env.REFRESH_INTERVAL || "10000");

// Tools storage
let dynamicTools = [];
let lastRefresh = 0;
let cachedProjectId = PROJECT_ID;

// Get project ID from API if not provided
async function getProjectId() {
  if (cachedProjectId) return cachedProjectId;
  if (!ACTIVEPIECES_TOKEN) return null;

  try {
    const res = await fetch(`${ACTIVEPIECES_URL}/api/v1/users/me`, {
      headers: { "Authorization": `Bearer ${ACTIVEPIECES_TOKEN}` }
    });
    if (res.ok) {
      const user = await res.json();
      cachedProjectId = user.projectId;
      console.log(`[API] Found project: ${cachedProjectId}`);
      return cachedProjectId;
    }
  } catch (e) {
    console.error("[API] Failed to get project:", e.message);
  }
  return null;
}

// Fetch MCP flows from Activepieces API
async function fetchFlowsFromAPI() {
  if (!ACTIVEPIECES_TOKEN) {
    console.log("[Auto-Discovery] No token configured");
    return [];
  }

  const projectId = await getProjectId();
  if (!projectId) {
    console.error("[Auto-Discovery] No project ID available");
    return [];
  }

  try {
    console.log("[Auto-Discovery] Fetching flows from API...");

    const response = await fetch(
      `${ACTIVEPIECES_URL}/api/v1/flows?projectId=${projectId}&limit=100`,
      {
        headers: {
          "Authorization": `Bearer ${ACTIVEPIECES_TOKEN}`,
          "Content-Type": "application/json",
        },
      }
    );

    if (!response.ok) {
      const error = await response.text();
      console.error("[Auto-Discovery] API error:", response.status, error);
      return [];
    }

    const data = await response.json();
    const flows = data.data || [];

    // Filter for MCP-triggered flows that are enabled
    const mcpFlows = flows.filter(flow => {
      const trigger = flow.version?.trigger;
      return (
        trigger?.settings?.pieceName === "@activepieces/piece-mcp" &&
        trigger?.settings?.triggerName === "mcp_tool" &&
        flow.status === "ENABLED"
      );
    });

    console.log(`[Auto-Discovery] Found ${mcpFlows.length} MCP flows out of ${flows.length} total`);

    // Convert to tools format
    const tools = mcpFlows.map(flow => {
      const trigger = flow.version.trigger;
      const settings = trigger.settings.input || {};

      const inputSchema = {};
      if (settings.inputSchema && Array.isArray(settings.inputSchema)) {
        for (const param of settings.inputSchema) {
          inputSchema[param.name] = z.string().describe(param.description || param.name);
          if (!param.required) {
            inputSchema[param.name] = inputSchema[param.name].optional();
          }
        }
      }

      return {
        flowId: flow.id,
        name: (settings.toolName || flow.version.displayName || "unnamed")
          .toLowerCase()
          .replace(/[^a-zA-Z0-9_]/g, "_"),
        description: settings.toolDescription || `Activepieces flow: ${flow.version.displayName}`,
        inputSchema,
        returnsResponse: settings.returnsResponse || false,
      };
    });

    return tools;
  } catch (error) {
    console.error("[Auto-Discovery] Error:", error.message);
    return [];
  }
}

// Refresh tools periodically
async function refreshTools() {
  const now = Date.now();
  if (now - lastRefresh < REFRESH_INTERVAL) return;

  lastRefresh = now;
  const discovered = await fetchFlowsFromAPI();
  dynamicTools = discovered;
  console.log(`[Auto-Discovery] Updated tools: ${dynamicTools.map(t => t.name).join(", ") || "none"}`);
}

// Call Activepieces flow via webhook
async function callFlow(flowId, payload, sync = true) {
  const endpoint = sync ? "sync" : "";
  const url = `${ACTIVEPIECES_URL}/api/v1/webhooks/${flowId}${endpoint ? "/" + endpoint : ""}`;
  console.log(`[Flow] Calling: ${url}`);

  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });

  const text = await response.text();
  console.log(`[Flow] Response (${response.status}): ${text.substring(0, 200) || "(empty)"}`);

  if (!response.ok && response.status !== 204) {
    throw new Error(`HTTP ${response.status}: ${text}`);
  }

  // Handle empty/204 responses
  if (!text || response.status === 204) {
    console.log(`[Flow] Flow completed (no return data)`);
    return { success: true, message: "Flow executed successfully (no return step in flow)" };
  }

  try {
    return JSON.parse(text);
  } catch {
    return { result: text };
  }
}

// Create MCP server
function createServer() {
  const server = new McpServer({ name: "Activepieces", version: "1.0.0" });

  server.tool(
    "echo",
    "Test tool - echoes back the message to verify MCP bridge is working",
    { message: z.string().describe("Message to echo") },
    async (args) => ({
      content: [{
        type: "text",
        text: `Echo: ${args.message}\\n\\nMCP Bridge OK!\\nActivepieces: ${ACTIVEPIECES_URL}\\nTools: ${dynamicTools.length}`,
      }],
    })
  );

  server.tool(
    "refresh_tools",
    "Refresh the list of available Activepieces tools",
    {},
    async () => {
      lastRefresh = 0;
      await refreshTools();
      return {
        content: [{
          type: "text",
          text: `Refreshed! Found ${dynamicTools.length} tools:\\n${dynamicTools.map(t => `- ${t.name}: ${t.description}`).join("\\n") || "No MCP flows found"}`,
        }],
      };
    }
  );

  for (const tool of dynamicTools) {
    console.log(`[Server] Registering tool: ${tool.name}`);
    server.tool(
      tool.name,
      tool.description,
      tool.inputSchema,
      async (args) => {
        console.log(`[Tool] ${tool.name} called with:`, args);
        try {
          const result = await callFlow(tool.flowId, args, !tool.returnsResponse);
          const responseText = typeof result === "string" ? result : JSON.stringify(result, null, 2);
          console.log(`[Tool] ${tool.name} returning:`, responseText.substring(0, 100));
          return {
            content: [{
              type: "text",
              text: responseText,
            }],
          };
        } catch (error) {
          console.log(`[Tool] ${tool.name} error:`, error.message);
          return {
            content: [{ type: "text", text: `Error: ${error.message}` }],
            isError: true,
          };
        }
      }
    );
  }

  return server;
}

const app = express();
app.use(express.json());

// Stateless MCP handler - create new server/transport for each request
app.post("/mcp", async (req, res) => {
  await refreshTools();

  console.log(`[MCP] Incoming request`);

  const server = createServer();
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined, // Stateless mode
  });

  try {
    await server.connect(transport);
    await transport.handleRequest(req, res, req.body);

    res.on('close', () => {
      console.log(`[MCP] Request completed`);
      transport.close();
      server.close();
    });
  } catch (e) {
    console.error(`[MCP] Error:`, e.message);
    transport.close();
    server.close();
    if (!res.headersSent) {
      res.status(500).json({
        jsonrpc: '2.0',
        error: { code: -32603, message: e.message },
        id: null
      });
    }
  }
});

app.get("/mcp", (req, res) => {
  res.status(405).json({
    jsonrpc: '2.0',
    error: { code: -32000, message: 'Method not allowed. Use POST.' },
    id: null
  });
});

app.delete("/mcp", (req, res) => {
  res.status(405).json({
    jsonrpc: '2.0',
    error: { code: -32000, message: 'Method not allowed.' },
    id: null
  });
});

app.get("/health", (_, res) => res.json({
  ok: true,
  mode: "stateless",
  tools: ["echo", "refresh_tools", ...dynamicTools.map(t => t.name)],
  tokenConfigured: !!ACTIVEPIECES_TOKEN,
}));

app.get("/tools", async (_, res) => {
  await refreshTools();
  res.json({
    static: ["echo", "refresh_tools"],
    dynamic: dynamicTools.map(t => ({ name: t.name, description: t.description, flowId: t.flowId })),
  });
});

app.post("/refresh", async (_, res) => {
  lastRefresh = 0;
  await refreshTools();
  res.json({ success: true, tools: dynamicTools.map(t => t.name) });
});

async function init() {
  await refreshTools();

  app.listen(PORT, () => {
    console.log(`
╔════════════════════════════════════════════════════════════════╗
║           Activepieces MCP Bridge - API Auto-Discovery         ║
╠════════════════════════════════════════════════════════════════╣
║  Endpoint: http://localhost:${String(PORT).padEnd(5)}/mcp                        ║
║  Health:   http://localhost:${String(PORT).padEnd(5)}/health                     ║
╠════════════════════════════════════════════════════════════════╣
║  Activepieces: ${ACTIVEPIECES_URL.padEnd(46)}║
║  Token: ${ACTIVEPIECES_TOKEN ? "Configured ✓".padEnd(54) : "Not configured - set ACTIVEPIECES_TOKEN".padEnd(54)}║
║  Refresh: Every ${(REFRESH_INTERVAL/1000)}s${" ".repeat(45)}║
╠════════════════════════════════════════════════════════════════╣
║  Static tools:  echo, refresh_tools                            ║
║  Dynamic tools: ${(dynamicTools.map(t=>t.name).join(", ") || "none").padEnd(45)}║
╚════════════════════════════════════════════════════════════════╝
    `);
  });
}

init();
'''
    (SCRIPT_DIR / "server.js").write_text(server_js)

    # Create Dockerfile
    dockerfile = '''FROM node:20-alpine
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev --ignore-scripts
COPY server.js ./
ENV PORT=3100
EXPOSE 3100
CMD ["node", "server.js"]
'''
    (SCRIPT_DIR / "Dockerfile").write_text(dockerfile)

    # Create combined start.sh script (starts both Activepieces and MCP Bridge)
    start_sh = '''#!/bin/bash
#
# Start Activepieces + MCP Bridge
# Starts both containers and applies enterprise patches
#
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS_FILE="$HOME/.activepieces/settings.json"
AP_DATA_DIR="$HOME/.activepieces"

# Configuration
AP_IMAGE="activepieces/activepieces:0.74.0"
AP_CONTAINER="activepieces"
AP_PORT="${AP_PORT:-8080}"
AP_FRONTEND_URL="${AP_FRONTEND_URL:-http://localhost:$AP_PORT}"

MCP_CONTAINER="mcp-bridge"
MCP_PORT="${MCP_PORT:-3100}"

# Credentials (update these after first run - extract from database)
USER_ID="${USER_ID:-}"
PROJECT_ID="${PROJECT_ID:-}"
PLATFORM_ID="${PLATFORM_ID:-}"
TOKEN_VERSION="${TOKEN_VERSION:-}"

cd "$SCRIPT_DIR"

echo "Starting Activepieces + MCP Bridge..."

# Step 1: Start Activepieces if not running
if ! docker ps --format '{{.Names}}' | grep -q "^${AP_CONTAINER}$"; then
    docker rm -f "$AP_CONTAINER" 2>/dev/null || true
    mkdir -p "$AP_DATA_DIR"

    # Read secrets from settings if they exist
    if [ -f "$SETTINGS_FILE" ]; then
        AP_JWT_SECRET=$(python3 -c "import json; print(json.load(open('$SETTINGS_FILE'))['JWT_SECRET'])" 2>/dev/null || echo "")
        AP_ENCRYPTION_KEY=$(python3 -c "import json; print(json.load(open('$SETTINGS_FILE'))['ENCRYPTION_KEY'])" 2>/dev/null || echo "")
    fi

    [ -z "$AP_JWT_SECRET" ] && AP_JWT_SECRET=$(openssl rand -base64 32)
    [ -z "$AP_ENCRYPTION_KEY" ] && AP_ENCRYPTION_KEY=$(openssl rand -hex 16)

    echo "Starting Activepieces container..."
    docker run -d --name "$AP_CONTAINER" -p "${AP_PORT}:80" \\
        -v "${AP_DATA_DIR}:/root/.activepieces" \\
        -e AP_DB_TYPE=SQLITE3 -e AP_REDIS_TYPE=MEMORY \\
        -e AP_FRONTEND_URL="$AP_FRONTEND_URL" \\
        -e AP_ENCRYPTION_KEY="$AP_ENCRYPTION_KEY" \\
        -e AP_JWT_SECRET="$AP_JWT_SECRET" \\
        "$AP_IMAGE" >/dev/null

    echo "Waiting for Activepieces..."
    for i in {1..60}; do
        curl -s "http://localhost:${AP_PORT}/api/v1/flags" >/dev/null 2>&1 && break
        sleep 2
    done
fi

# Step 2: Apply enterprise patches
docker exec "$AP_CONTAINER" sh -c '
cd /usr/src/app/dist/packages/server/api
sed -i "s/embeddingEnabled: false/embeddingEnabled: true/g" main.cjs
sed -i "s/globalConnectionsEnabled: false/globalConnectionsEnabled: true/g" main.cjs
sed -i "s/customRolesEnabled: false/customRolesEnabled: true/g" main.cjs
sed -i "s/apiKeysEnabled: false/apiKeysEnabled: true/g" main.cjs
sed -i "s/ssoEnabled: false/ssoEnabled: true/g" main.cjs
sed -i "s/includedAiCredits: 0/includedAiCredits: 1000000/g" main.cjs
' 2>/dev/null

# Step 2.5: Apply MCP trigger patch
docker exec "$AP_CONTAINER" sh -c '
MCP_FILE=$(find /usr/src/app -name "mcp-tool.js" -path "*piece-mcp*" 2>/dev/null | head -1)
if [ -n "$MCP_FILE" ]; then
    if ! grep -q "context.payload.body" "$MCP_FILE"; then
        sed -i "s/return \\[context.payload\\];/return [{ ...context.payload.body, _request: context.payload }];/" "$MCP_FILE"
    fi
fi
' 2>/dev/null

# Step 3: Check for credentials
if [ -z "$USER_ID" ] || [ -z "$PROJECT_ID" ]; then
    echo ""
    echo "Activepieces is running at http://localhost:${AP_PORT}"
    echo ""
    echo "To start MCP Bridge, set these environment variables:"
    echo "  USER_ID, PROJECT_ID, PLATFORM_ID, TOKEN_VERSION"
    echo ""
    echo "Extract from database (stop Activepieces first):"
    echo "  node generate-token.js"
    exit 0
fi

# Step 4: Generate token and start MCP Bridge
TOKEN=$(node -e "
const fs = require('fs');
const jwt = require('jsonwebtoken');
const settings = JSON.parse(fs.readFileSync('$SETTINGS_FILE', 'utf-8'));
const token = jwt.sign({
  id: '$USER_ID', type: 'USER', projectId: '$PROJECT_ID',
  platform: { id: '$PLATFORM_ID' }, tokenVersion: '$TOKEN_VERSION'
}, settings.JWT_SECRET, { expiresIn: '365d', issuer: 'activepieces', keyid: '1', algorithm: 'HS256' });
console.log(token);
")

AP_IP=$(docker inspect "$AP_CONTAINER" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
docker rm -f "$MCP_CONTAINER" 2>/dev/null || true
docker build -t mcp-bridge "$SCRIPT_DIR" -q >/dev/null
docker run -d --name "$MCP_CONTAINER" --network bridge -p "${MCP_PORT}:3100" \\
  -e ACTIVEPIECES_URL="http://${AP_IP}:80" -e ACTIVEPIECES_TOKEN="$TOKEN" -e PROJECT_ID="$PROJECT_ID" \\
  mcp-bridge >/dev/null

sleep 2
echo ""
echo "Activepieces: http://localhost:${AP_PORT}"
echo "MCP Bridge:   http://localhost:${MCP_PORT}/mcp"
curl -s "http://localhost:${MCP_PORT}/health" | python3 -m json.tool 2>/dev/null || curl -s "http://localhost:${MCP_PORT}/health"
'''
    start_sh_path = SCRIPT_DIR / "start.sh"
    start_sh_path.write_text(start_sh)
    os.chmod(start_sh_path, 0o755)

    print("Building MCP Bridge Docker image...")
    run(f"docker build -t mcp-bridge {SCRIPT_DIR} -q")

    # Install npm dependencies locally for token generation
    print("Installing npm dependencies...")
    run(f"cd {SCRIPT_DIR} && npm install --silent", check=False)

    # Stop existing bridge
    run("docker rm -f mcp-bridge 2>/dev/null || true", check=False)

    # Get Activepieces container IP
    ap_ip = get_container_ip(CONTAINER_NAME)
    if not ap_ip:
        ap_ip = "172.17.0.7"

    print(f"Activepieces IP: {ap_ip}")

    # =========================================================================
    # Print summary
    # =========================================================================
    print_header("SETUP COMPLETE")
    print(f"""
All enterprise features are now enabled in Activepieces!

Files created at: {SCRIPT_DIR}

To start everything (Activepieces + MCP Bridge):

   # First run (no credentials yet):
   {SCRIPT_DIR}/start.sh

   # After extracting credentials from database:
   USER_ID=xxx PROJECT_ID=xxx PLATFORM_ID=xxx TOKEN_VERSION=xxx {SCRIPT_DIR}/start.sh

   # Extract credentials (stop Activepieces first):
   node {SCRIPT_DIR}/generate-token.js

Agent Zero Configuration:

   {{
     "name": "Activepieces",
     "type": "streaming-http",
     "url": "http://localhost:{MCP_BRIDGE_PORT}/mcp"
   }}

MCP flows are auto-discovered every 10 seconds.
Create flows with 'MCP Tool' trigger and enable them.

Verify:
   curl http://localhost:{MCP_BRIDGE_PORT}/health
   curl http://localhost:{MCP_BRIDGE_PORT}/tools
""")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        print(f"\n❌ Error: {e}")
        sys.exit(1)
