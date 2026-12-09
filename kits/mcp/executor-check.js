import assert from "node:assert/strict";

async function api(path, body) {
  const response = await fetch(`http://127.0.0.1:19788/api${path}`, {
    method: body === undefined ? "GET" : "POST",
    headers: { Authorization: "Bearer vp_mcp_test_executor_auth_0123456789", "Content-Type": "application/json" },
    signal: AbortSignal.timeout(20000),
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  const value = await response.json();
  assert.ok(response.ok, JSON.stringify({ path, status: response.status, value }));
  return value;
}

const results = [];
for (const [mode, endpoint] of [["streamable-http", "/mcp"], ["sse", "/sse"]]) {
  const slug = mode === "sse" ? "vpmcpsse" : "vpmcphttp";
  await api("/mcp/servers", {
    transport: "remote", name: `vp MCP ${mode}`, slug, endpoint: `https://httpbin.org${endpoint}`,
    remoteTransport: mode, auth: { kind: "header", headerName: "Authorization", prefix: "Bearer " },
  });
  const connection = await api("/connections", {
    owner: "user", name: "local", integration: slug, template: "header", value: process.env.MCP_TOKEN,
  });
  assert.equal(typeof connection.provider, "string");
  assert.ok(!JSON.stringify(connection).includes(process.env.MCP_TOKEN));
  const result = await api("/executions", {
    code: `return await tools.${slug}.user.local.echo({});`, autoApprove: true,
  });
  assert.equal(result.status, "completed");
  assert.equal(result.isError, false, JSON.stringify(result));
  assert.equal(result.structured.result.ok, true);
  assert.equal(result.structured.result.data.content[0].text, `echo:${process.env.MCP_TOKEN}`);
  results.push({ transport: mode, provider: connection.provider, restored: true });
}
console.log(JSON.stringify({ ok: true, results }));
