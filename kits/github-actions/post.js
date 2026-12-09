const crypto = require("crypto");
const net = require("net");
const tls = require("tls");
const path = require("path");
const { spawnSync } = require("child_process");

const state = (k) => process.env[`STATE_${k}`] || "";

function leaveOnce() {
  return new Promise((resolve) => {
    const token = state("token");
    if (!token) return resolve({ ok: false, why: "the main step saved no token" });
    let url;
    try {
      url = new URL(state("broker"));
    } catch {
      return resolve({ ok: false, why: "the main step saved no broker" });
    }
    const https = url.protocol === "https:";
    const port = Number(url.port) || (https ? 443 : 80);
    const request = `POST /v1/leave HTTP/1.1\r\nHost: ${url.host}\r\nAccept: application/json\r\nAuthorization: Bearer ${token}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`;
    const pin = state("pin").replace(/^sha256\/\//, "");
    const ca = Buffer.from(state("ca"), "base64").toString();
    let answer = "";
    let sock;
    const finish = (r) => {
      if (sock) sock.destroy();
      resolve(r);
    };
    const onOpen = () => {
      if (https && pin) {
        const got = crypto.createHash("sha256").update(new crypto.X509Certificate(sock.getPeerCertificate().raw).publicKey.export({ type: "spki", format: "der" })).digest("base64");
        if (got !== pin) return finish({ ok: false, why: "the broker's key does not match the saved pin" });
      }
      sock.write(request);
    };
    if (https && !pin && !ca) return resolve({ ok: false, why: "an https broker needs the saved pin or CA" });
    sock = https
      ? tls.connect({ host: url.hostname, port, ca: ca || undefined, rejectUnauthorized: !pin, servername: net.isIP(url.hostname) ? undefined : url.hostname }, onOpen)
      : net.connect({ host: url.hostname, port }, onOpen);
    sock.setTimeout(15000, () => finish({ ok: false, why: "the broker did not answer in 15 s" }));
    sock.on("data", (d) => (answer += d));
    sock.on("error", (e) => finish({ ok: false, why: e.message }));
    sock.on("end", () => {
      const status = answer.split(" ")[1];
      const body = answer.split("\r\n\r\n").slice(1).join("").trim();
      if (status === "200") return finish({ ok: true, why: body.replace(/\t/g, " ").replace(/\n/g, "; ") });
      if (/"error":"(token_revoked|bad_token)"/.test(body)) return finish({ ok: true, why: "the token was already revoked" });
      finish({ ok: false, why: `HTTP ${status}: ${body}` });
    });
  });
}

(async () => {
  let result = { ok: false, why: "not tried" };
  for (let i = 0; i < 5 && !result.ok; i++) {
    if (i) await new Promise((r) => setTimeout(r, 2000));
    result = await leaveOnce();
  }
  spawnSync("/bin/bash", [path.join(__dirname, "kit.sh"), "stop"], {
    stdio: "inherit",
    env: { PATH: "/usr/bin:/bin", STATE_home: state("home") },
  });
  if (result.ok) {
    console.log(`vp: this runner left the broker: ${result.why}`);
  } else {
    console.log(`::error::vp: could not revoke this runner's machine token (${result.why}); it ends at its deadline anyway, or revoke it on the broker now (vp revoke --machine NAME)`);
    process.exitCode = 1;
  }
})();
