// Phase 1 acceptance driver — queries the live MCP server the way a cold
// session would, printing compact results for diffing against the manual
// oracle. Run: node --experimental-strip-types accept.ts
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const t = new StdioClientTransport({
  command: "node",
  args: ["--experimental-strip-types", "mcp/server.ts"],
  cwd: import.meta.dirname,
});
const c = new Client({ name: "accept", version: "1" });
await c.connect(t);

async function call(name: string, args: Record<string, unknown>) {
  const r = await c.callTool({ name, arguments: args });
  const text = (r.content as Array<{ type: string; text: string }>)[0].text;
  return JSON.parse(text);
}

const q1 = await call("get_symbol", { name: "_creditPriceForController" });
console.log("== get_symbol _creditPriceForController ==");
console.log(JSON.stringify(q1.result?.matches ?? q1.result, null, 1).slice(0, 600));

const q2 = await call("get_callers", { name: "_creditPriceForController", limit: 25 });
console.log("\n== get_callers ==  stale:", q2.stale);
for (const r of q2.result?.rows ?? q2.result ?? []) console.log(` ${r.qualified}  @${r.site_line} resolved=${r.resolved}`);

const q3 = await call("blast_radius", { name: "_creditPriceForController", max_depth: 3 });
console.log("\n== blast_radius depth<=3 ==");
console.log(` confirmed=${q3.result.confirmed} unresolved_sites=${q3.result.unresolved_sites}`);
for (const d of q3.result.dependents) console.log(` d${d.depth} ${d.qualified}  hot=${d.hotspot}`);

const q4 = await call("storage_touchers", { name: "liquidationDelay" });
console.log("\n== storage_touchers liquidationDelay ==");
console.log(" writers:", (q4.result.writers ?? []).map((r: any) => `${r.qualified}@${r.site_line}`));
console.log(" readers:", (q4.result.readers ?? []).map((r: any) => `${r.qualified}@${r.site_line}`));

const q5 = await call("get_callers", { name: "isTimerActive", limit: 10 });
console.log("\n== get_callers isTimerActive ==");
console.log(" rows:", JSON.stringify(q5.result?.rows ?? q5.result));

const q6 = await call("hotspots", { n: 5 });
console.log("\n== hotspots top5 ==");
for (const h of q6.result?.rows ?? q6.result ?? []) console.log(` ${h.qualified ?? h.path} hot=${h.hotspot} blast=${h.blast_radius}`);

const q7 = await call("repo_map", { token_budget: 400 });
const map = typeof q7.result === "string" ? q7.result : q7.result.map ?? JSON.stringify(q7.result);
console.log("\n== repo_map 400tok (first 500 chars) ==\n" + String(map).slice(0, 500));

await c.close();
