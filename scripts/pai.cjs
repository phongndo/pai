#!/usr/bin/env node
// Keep the native binary as the process whenever Node supports execve.
const { join } = require("node:path");
const file = join(__dirname, process.platform + "-" + process.arch);
const args = process.argv.slice(2);
if (process.execve) process.execve(file, [file, ...args], process.env);
const child = require("node:child_process").spawn(file, args, { stdio: "inherit" });
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
  process.once(signal, () => child.kill(signal));
}
child.on("error", err => {
  console.error("pai:", err.message);
  process.exit(1);
});
child.on("exit", (code, signal) => {
  if (!signal) process.exit(code);
  process.removeAllListeners(signal);
  process.kill(process.pid, signal);
});
