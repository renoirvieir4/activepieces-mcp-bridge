import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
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
    console.log("[Auto-Discovery] Set ACTIVEPIECES_TOKEN env var with your access token");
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
  console.log(`[Flow] Payload:`, JSON.stringify(payload, null, 2));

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
        text: `Echo: ${args.message}\n\nMCP Bridge OK!\nActivepieces: ${ACTIVEPIECES_URL}\nTools: ${dynamicTools.length}`,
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
          text: `Refreshed! Found ${dynamicTools.length} tools:\n${dynamicTools.map(t => `- ${t.name}: ${t.description}`).join("\n") || "No MCP flows found"}`,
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
          // Always use sync endpoint to wait for flow response
          const result = await callFlow(tool.flowId, args, true);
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

  console.log(`[MCP] Incoming request:`, JSON.stringify(req.body).substring(0, 200));

  const server = createServer();
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined, // Stateless mode
  });

  try {
    await server.connect(transport);

    console.log(`[MCP] Handling request...`);
    await transport.handleRequest(req, res, req.body);
    console.log(`[MCP] handleRequest returned`);

    res.on('finish', () => {
      console.log(`[MCP] Response finished`);
    });

    res.on('close', () => {
      console.log(`[MCP] Connection closed`);
      transport.close();
      server.close();
    });
  } catch (e) {
    console.error(`[MCP] Error:`, e.message, e.stack);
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

// Direct JSON-RPC endpoint at /mcp for clients that prefer JSON over SSE
app.post("/mcp-json", async (req, res) => {
  await refreshTools();

  const { method, params, id } = req.body;
  console.log(`[MCP-JSON] ${method}`, JSON.stringify(params || {}).substring(0, 100));

  // Set required headers for MCP protocol
  const sessionId = req.headers['mcp-session-id'] || `ap-${Date.now()}-${Math.random().toString(36).substr(2, 9)}`;
  res.setHeader('mcp-session-id', sessionId);
  res.setHeader('Content-Type', 'application/json');

  try {
    if (method === "initialize") {
      return res.json({
        jsonrpc: "2.0",
        result: {
          protocolVersion: "2024-11-05",
          serverInfo: { name: "Activepieces", version: "1.0.0" },
          capabilities: { tools: { listChanged: false } }
        },
        id
      });
    }

    if (method === "tools/list") {
      const tools = [
        {
          name: "echo",
          description: "Test tool - echoes back the message",
          inputSchema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] }
        },
        {
          name: "refresh_tools",
          description: "Refresh the list of available Activepieces tools",
          inputSchema: { type: "object", properties: {} }
        },
        ...dynamicTools.map(t => ({
          name: t.name,
          description: t.description,
          inputSchema: { type: "object", properties: Object.fromEntries(
            Object.entries(t.inputSchema).map(([k, v]) => [k, { type: "string", description: v._def?.description || k }])
          ) }
        }))
      ];
      return res.json({ jsonrpc: "2.0", result: { tools }, id });
    }

    if (method === "notifications/initialized") {
      return res.status(202).end();
    }

    if (method === "tools/call") {
      const { name, arguments: args } = params;

      if (name === "echo") {
        return res.json({
          jsonrpc: "2.0",
          result: { content: [{ type: "text", text: `Echo: ${args?.message || '(no message)'}` }] },
          id
        });
      }

      if (name === "refresh_tools") {
        lastRefresh = 0;
        await refreshTools();
        return res.json({
          jsonrpc: "2.0",
          result: { content: [{ type: "text", text: `Found ${dynamicTools.length} tools` }] },
          id
        });
      }

      const tool = dynamicTools.find(t => t.name === name);
      if (!tool) {
        return res.json({ jsonrpc: "2.0", error: { code: -32601, message: `Tool not found: ${name}` }, id });
      }

      // Always use sync endpoint to get response
      const result = await callFlow(tool.flowId, args || {}, true);
      const text = typeof result === "string" ? result : JSON.stringify(result, null, 2);
      console.log(`[MCP-JSON] ${name} returning:`, text.substring(0, 100));

      return res.json({
        jsonrpc: "2.0",
        result: { content: [{ type: "text", text }] },
        id
      });
    }

    return res.json({ jsonrpc: "2.0", error: { code: -32601, message: `Unknown method: ${method}` }, id });
  } catch (e) {
    console.error(`[MCP-JSON] Error:`, e.message);
    return res.json({ jsonrpc: "2.0", error: { code: -32603, message: e.message }, id });
  }
});

// Handle GET requests (SSE stream) - return 405 as we don't support server-initiated messages
app.get("/mcp-json", (req, res) => {
  res.status(405).set('Allow', 'POST').json({
    jsonrpc: "2.0",
    error: { code: -32000, message: "Server does not support SSE streams" },
    id: null
  });
});

// Handle DELETE requests (session termination)
app.delete("/mcp-json", (req, res) => {
  res.status(200).end();
});

// Simple JSON-RPC endpoint (non-streaming) for clients that don't support SSE
app.post("/rpc", async (req, res) => {
  await refreshTools();

  const { method, params, id } = req.body;
  console.log(`[RPC] ${method}`, JSON.stringify(params || {}).substring(0, 100));

  try {
    if (method === "tools/list") {
      const tools = [
        {
          name: "echo",
          description: "Test tool - echoes back the message",
          inputSchema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] }
        },
        {
          name: "refresh_tools",
          description: "Refresh the list of available Activepieces tools",
          inputSchema: { type: "object", properties: {} }
        },
        ...dynamicTools.map(t => ({
          name: t.name,
          description: t.description,
          inputSchema: { type: "object", properties: Object.fromEntries(
            Object.entries(t.inputSchema).map(([k, v]) => [k, { type: "string", description: v._def?.description || k }])
          ) }
        }))
      ];
      return res.json({ jsonrpc: "2.0", result: { tools }, id });
    }

    if (method === "tools/call") {
      const { name, arguments: args } = params;

      if (name === "echo") {
        return res.json({
          jsonrpc: "2.0",
          result: { content: [{ type: "text", text: `Echo: ${args.message}` }] },
          id
        });
      }

      if (name === "refresh_tools") {
        lastRefresh = 0;
        await refreshTools();
        return res.json({
          jsonrpc: "2.0",
          result: { content: [{ type: "text", text: `Found ${dynamicTools.length} tools` }] },
          id
        });
      }

      // Find and call dynamic tool
      const tool = dynamicTools.find(t => t.name === name);
      if (!tool) {
        return res.json({ jsonrpc: "2.0", error: { code: -32601, message: `Tool not found: ${name}` }, id });
      }

      // Always use sync endpoint to get response
      const result = await callFlow(tool.flowId, args || {}, true);
      const text = typeof result === "string" ? result : JSON.stringify(result, null, 2);
      console.log(`[RPC] ${name} returning:`, text.substring(0, 100));

      return res.json({
        jsonrpc: "2.0",
        result: { content: [{ type: "text", text }] },
        id
      });
    }

    if (method === "initialize") {
      return res.json({
        jsonrpc: "2.0",
        result: {
          protocolVersion: "2024-11-05",
          serverInfo: { name: "Activepieces", version: "1.0.0" },
          capabilities: { tools: {} }
        },
        id
      });
    }

    return res.json({ jsonrpc: "2.0", error: { code: -32601, message: `Unknown method: ${method}` }, id });
  } catch (e) {
    console.error(`[RPC] Error:`, e.message);
    return res.json({ jsonrpc: "2.0", error: { code: -32603, message: e.message }, id });
  }
});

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
