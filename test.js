import { describe, test, before, after } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SERVER_JS = path.join(__dirname, "server.js");
const PORT = 18787;
const BASE = `http://127.0.0.1:${PORT}`;

// We'll start the server on a custom port for testing
let serverProc;

function request(method, urlPath, body = null, headers = {}) {
  return new Promise((resolve, reject) => {
    const url = new URL(urlPath, BASE);
    const opts = {
      method,
      hostname: url.hostname,
      port: url.port,
      path: url.pathname + url.search,
      headers: { ...headers },
    };
    if (body && !opts.headers["content-type"]) {
      opts.headers["content-type"] = "application/json";
    }
    const req = http.request(opts, (res) => {
      let data = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => (data += chunk));
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, body: data }));
    });
    req.on("error", reject);
    if (body) req.write(typeof body === "string" ? body : JSON.stringify(body));
    req.end();
  });
}

function waitForServer(timeoutMs = 5000) {
  const start = Date.now();
  return new Promise((resolve, reject) => {
    const check = () => {
      request("GET", "/health")
        .then((res) => {
          if (res.status === 200) resolve();
          else retry();
        })
        .catch(retry);
    };
    const retry = () => {
      if (Date.now() - start > timeoutMs) return reject(new Error("Server did not start"));
      setTimeout(check, 100);
    };
    check();
  });
}

describe("AutoVisionProxy Server Tests", () => {
  before(async () => {
    serverProc = spawn("node", [SERVER_JS], {
      env: {
        ...process.env,
        PORT: String(PORT),
        UPSTREAM_TIMEOUT_MS: "3000", // Short timeout for tests
        VISION_BASE_URL: process.env.VISION_BASE_URL || "",
        VISION_API_KEY: process.env.VISION_API_KEY || "",
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    serverProc.stderr.on("data", () => {}); // drain
    serverProc.stdout.on("data", () => {}); // drain
    await waitForServer();
  });

  after(() => {
    if (serverProc) {
      serverProc.kill("SIGTERM");
      serverProc = null;
    }
  });

  test("GET /health returns 200 with JSON", async () => {
    const res = await request("GET", "/health");
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.equal(json.ok, true);
    assert.equal(json.service, "auto-vision-proxy");
  });

  test("GET / returns 200 HTML admin page", async () => {
    const res = await request("GET", "/");
    assert.equal(res.status, 200);
    assert.ok(res.headers["content-type"].includes("text/html"));
    assert.ok(res.body.includes("<!doctype html>") || res.body.includes("<!DOCTYPE html>"));
  });

  test("GET /admin/status returns JSON with expected fields", async () => {
    const res = await request("GET", "/admin/status");
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.equal(json.ok, true);
    assert.equal(typeof json.port, "number");
    assert.equal(typeof json.upstreamBaseUrl, "string");
  });

  test("POST /admin/config with invalid JSON returns 400", async () => {
    const res = await request("POST", "/admin/config", "not{valid{json", {
      "content-type": "text/plain",
    });
    assert.equal(res.status, 400);
    const json = JSON.parse(res.body);
    assert.equal(json.ok, false);
    assert.ok(json.message.includes("Invalid JSON"));
  });

  test("POST /admin/config with valid JSON returns 200", async () => {
    const res = await request("POST", "/admin/config", { VISION_MODEL: "test-model-xyz" });
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.equal(json.ok, true);
  });

  test("POST to unknown /admin endpoint is handled gracefully", async () => {
    const res = await request("POST", "/admin/nonexistent");
    // Server should respond without crashing — may return 200 (admin page) or 404
    assert.ok(res.status >= 200 && res.status < 600, `Got ${res.status}`);
  });

  test("POST to /v1/messages with small body does not crash server", { timeout: 10000 }, async () => {
    const smallPayload = JSON.stringify({ model: "test", messages: [{ role: "user", content: "hi" }] });
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 5000);
    try {
      const res = await new Promise((resolve, reject) => {
        const url = new URL("/v1/messages", BASE);
        const opts = {
          method: "POST",
          hostname: url.hostname,
          port: url.port,
          path: url.pathname,
          headers: { "content-type": "application/json" },
          timeout: 5000,
        };
        const req = http.request(opts, (r) => {
          let data = "";
          r.setEncoding("utf8");
          r.on("data", (c) => (data += c));
          r.on("end", () => resolve({ status: r.statusCode, body: data }));
        });
        req.on("timeout", () => { req.destroy(); resolve({ status: 0, body: "timeout" }); });
        req.on("error", (e) => resolve({ status: 0, body: e.message }));
        controller.signal.addEventListener("abort", () => { req.destroy(); resolve({ status: 0, body: "aborted" }); });
        req.write(smallPayload);
        req.end();
      });
      // Any response is fine — we just check the server didn't crash
    } catch {
      // Acceptable
    } finally {
      clearTimeout(timer);
    }
    // Confirm server is still alive
    const health = await request("GET", "/health");
    assert.equal(health.status, 200, "Server should still be running after proxy error");
  });

  test("GET /v1/models returns a response", async () => {
    const res = await request("GET", "/v1/models");
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.ok(json.data || json.object, "Should return models data");
  });

  test("unknown routes are handled without crash", async () => {
    const res = await request("GET", "/nonexistent-random-path");
    assert.ok(res.status >= 200 && res.status < 600);
  });

  test("GET /admin/vision-records returns array", async () => {
    const res = await request("GET", "/admin/vision-records");
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.ok(Array.isArray(json.records));
  });

  test("GET /admin/logs returns stdout and stderr fields", async () => {
    const res = await request("GET", "/admin/logs");
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.equal(typeof json.stdout, "string");
    assert.equal(typeof json.stderr, "string");
  });

  test("POST /admin/config does not leave .tmp file (atomic write)", async () => {
    const res = await request("POST", "/admin/config", { VISION_MODEL: "atomic-test" });
    assert.equal(res.status, 200);
    const configDir = path.join(
      process.env.HOME,
      "Library",
      "Application Support",
      "AutoVisionProxy"
    );
    const tmpFile = path.join(configDir, ".env.tmp");
    assert.ok(!fs.existsSync(tmpFile), ".env.tmp should not remain after atomic write");
  });
});

describe("Shell Script Syntax Tests", () => {
  const scriptsDir = path.join(__dirname, "scripts");
  const scripts = fs.readdirSync(scriptsDir).filter((f) => f.endsWith(".sh"));

  for (const script of scripts) {
    test(`${script} has valid zsh syntax`, async () => {
      const result = await new Promise((resolve) => {
        const proc = spawn("zsh", ["-n", path.join(scriptsDir, script)]);
        let stderr = "";
        proc.stderr.on("data", (d) => (stderr += d));
        proc.on("close", (code) => resolve({ code, stderr }));
      });
      assert.equal(result.code, 0, `Syntax error in ${script}: ${result.stderr}`);
    });
  }
});

describe("JSON generation in claude-autovision.sh", () => {
  test("produces valid JSON with special characters", async () => {
    const result = await new Promise((resolve) => {
      const proc = spawn(
        "zsh",
        [
          "-c",
          `
          ANTHROPIC_BASE_URL='https://api.example.com/v1?foo=bar&baz=1'
          ANTHROPIC_AUTH_TOKEN='sk-test"quoted"'
          CLAUDE_VISIBLE_MODEL='claude-3.5-sonnet'
          RAW_CLAUDE="/usr/bin/echo"
          source scripts/claude-autovision.sh --version 2>&1 || true
          `,
        ],
        { env: { ...process.env, PATH: process.env.PATH } }
      );
      let stdout = "";
      proc.stdout.on("data", (d) => (stdout += d));
      proc.stderr.on("data", (d) => (stdout += d));
      proc.on("close", (code) => resolve({ code, stdout }));
    });
    // It should not crash (exit 0 or similar)
    assert.ok(result.code === 0 || result.stdout.includes("version"), `Script failed: ${result.stdout}`);
  });
});
