const { spawn } = require("child_process");
const path = require("path");
const run = spawn("bash", [path.join(__dirname, "kit.sh"), "start"], { stdio: "inherit" });
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => run.kill(signal));
run.on("exit", (code) => process.exit(code === null ? 1 : code));
