const fs = require("fs");
const URL = "https://echo.soak.test/soak/";
const out = fs.openSync(`${process.env.HOME}/soak/results.jsonl`, "a");
const write = (r) => fs.writeSync(out, JSON.stringify(r) + "\n");
write({ t: Date.now(), rt: "node", start_ms: Date.now() - Number(process.env.SOAK_T0) });
const plan = [];
for (const k of Object.keys(process.env).sort()) {
  const m = k.match(/^(?:(STOLEN|REPLAY)_)?(SOAK_[AX]_\w+)$/);
  if (m) plan.push([(m[1] || "soak").toLowerCase(), m[2], process.env[k]]);
}
const own = plan.filter((p) => p[0] === "soak");

async function send(via, v, ph, method) {
  const header = v.startsWith("SOAK_X_") ? "X-Api-Key" : "Authorization";
  const t = Date.now();
  const rid = require("crypto").randomBytes(8).toString("hex");
  const rec = { st: 0, err: "", got: "" };
  try {
    const r = await fetch(`${URL}${v}/node/${via}/${rid}`, {
      method,
      headers: { [header]: header === "X-Api-Key" ? ph : `Bearer ${ph}` },
      body: method === "POST" ? "x" : undefined,
      signal: AbortSignal.timeout(20000),
    });
    rec.st = r.status;
    const j = await r.json().catch(() => ({}));
    if (r.status === 200) rec.got = j.got || "";
    else rec.err = j.error || "";
  } catch (e) {
    rec.err = e.name || "error";
  }
  write({ ...rec, t, rt: "node", via, var: v, ph, rid, ms: Date.now() - t });
}

(async () => {
  const end = Date.now() + 1000 * Number(process.env.SOAK_SECONDS || 30);
  const interval = 1000 * Number(process.env.SOAK_INTERVAL || 1);
  for (let tick = 0; Date.now() < end; tick++) {
    const start = Date.now();
    for (const [via, v, ph] of plan) await send(via, v, ph, "GET");
    if (tick % 5 === 0 && own.length) await send("post", own[tick % own.length][1], own[tick % own.length][2], "POST");
    await new Promise((r) => setTimeout(r, Math.max(0, interval - (Date.now() - start))));
  }
})();
