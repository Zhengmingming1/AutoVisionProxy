import http from "node:http";
import https from "node:https";
import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import tls from "node:tls";
import crypto from "node:crypto";
import { execFile, execFileSync } from "node:child_process";
import { URL, fileURLToPath } from "node:url";
import os from "node:os";

// Node.js >= 18 check (fetch API required)
const [nodeMajor] = process.versions.node.split(".").map(Number);
if (nodeMajor < 18) {
  console.error(`AutoVisionProxy requires Node.js >= 18 (current: ${process.version}). Please upgrade.`);
  process.exit(1);
}

loadDotEnv();

const PORT = Number(process.env.PORT || 8787);
const LOCAL_AUTH_TOKEN = process.env.LOCAL_AUTH_TOKEN || "";
const USER_HOME = process.env.HOME || os.homedir();
const APP_CONFIG_DIR = process.env.AUTOVISION_CONFIG_DIR || resolveConfigDir(USER_HOME);
const CC_SWITCH_DB_PATH = path.join(USER_HOME, ".cc-switch", "cc-switch.db");
const CLAUDE_SETTINGS_PATH = path.join(USER_HOME, ".claude", "settings.json");
const VISION_BASE_URL = (process.env.VISION_BASE_URL || "").replace(/\/+$/, "");
const VISION_API_KEY = process.env.VISION_API_KEY || "";
const VISION_MODEL = process.env.VISION_MODEL || "gpt-5.5";
const VISION_MAX_TOKENS = Number(process.env.VISION_MAX_TOKENS || 1200);
const VISION_TIMEOUT_MS = Number(process.env.VISION_TIMEOUT_MS || 180000);
const CLAUDE_VISIBLE_MODEL = process.env.CLAUDE_VISIBLE_MODEL || "claude-sonnet-4-6";
const ROOT_DIR = path.dirname(fileURLToPath(import.meta.url));
const ENV_PATH = process.env.AUTOVISION_ENV_FILE || path.join(APP_CONFIG_DIR, ".env");
const RUNTIME_DIR = process.env.AUTOVISION_RUNTIME_DIR || APP_CONFIG_DIR;
const LOG_PATH = path.join(RUNTIME_DIR, "logs", "proxy.log");
const ERR_LOG_PATH = path.join(RUNTIME_DIR, "logs", "proxy.err.log");
const VISION_RECORDS_PATH = path.join(RUNTIME_DIR, "data", "vision-records.jsonl");
const BACKUP_DIR = path.join(RUNTIME_DIR, "backups");
const LEGACY_BACKUP_DIR = path.join(ROOT_DIR, "backups");
const RESTORE_DEFAULTS_PATH = path.join(BACKUP_DIR, "restore-defaults.json");
const CC_SWITCH_BACKUP_PATH = path.join(BACKUP_DIR, "cc-switch-before-autovision.db");
const LEGACY_CC_SWITCH_BACKUP_PATH = path.join(LEGACY_BACKUP_DIR, "cc-switch-before-autovision.db");
const CC_SWITCH_CLEAN_SNAPSHOTS_PATH = path.join(BACKUP_DIR, "cc-switch-provider-clean-settings.json");
const NON_VISION_MODELS = new Set(
  (process.env.NON_VISION_MODELS || "qwen3.7-max,qwen3.7-max[1M]")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean),
);
const VISION_NATIVE_MODELS = new Set(
  (process.env.VISION_NATIVE_MODELS || "claude-4.6-sonnet,claude-4.7-opus,qwen-vl-max,qwen3-vl-plus,qwen3-vl-flash")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean),
);
const FAST_MODELS = new Set(
  (process.env.FAST_MODELS || "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean),
);
const PROXY_MODE = (process.env.PROXY_MODE || "convert").trim().toLowerCase(); // "convert" | "route"
let lastSyncedProviderKey = "";
const visionDescriptionCache = new Map();

const VISION_PROMPT = [
  "你是 Claude Code 的图片预处理器。",
  "请用中文提取图片中对后续问题有用的信息：",
  "1. OCR 文本、报错、命令、文件路径、状态码。",
  "2. 界面结构、选中项、按钮、表格和关键信息。",
  "3. 如果是截图，请说明用户可能想让主模型关注的异常点。",
  "只输出事实性描述，不要扩展解决方案。",
].join("\n");

const server = http.createServer(async (req, res) => {
  try {
    if (req.method === "GET" && req.url === "/health") {
      return sendJson(res, 200, { ok: true, service: "auto-vision-proxy" });
    }

    if (req.method === "GET" && isModelsPath(req.url || "")) {
      return sendJson(res, 200, renderModelsResponse());
    }

    if (req.method === "GET" && req.url === "/") {
      return sendHtml(res, renderAdminPage());
    }

    if (req.method === "GET" && req.url === "/admin/status") {
      syncFromCcSwitch();
      return sendJson(res, 200, getStatus());
    }

    if (req.method === "POST" && req.url === "/admin/sync-cc-switch") {
      syncFromCcSwitch({ force: true });
      return sendJson(res, 200, { ok: true, message: "已读取 cc-switch 当前 Provider，并同步到 AutoVision 本地配置。" });
    }

    if (req.method === "GET" && req.url === "/admin/logs") {
      return sendJson(res, 200, {
        stdout: tailFile(LOG_PATH, 160),
        stderr: tailFile(ERR_LOG_PATH, 160),
      });
    }

    if (req.method === "GET" && req.url === "/admin/vision-records") {
      return sendJson(res, 200, { records: readVisionRecords() });
    }

    if (req.method === "POST" && req.url === "/admin/clear-logs") {
      clearLogs();
      return sendJson(res, 200, { ok: true, message: "日志已清空。" });
    }

    if (req.method === "POST" && req.url === "/admin/stop-service") {
      stopLaunchAgent();
      return sendJson(res, 200, { ok: true, message: "关闭服务命令已发送。" });
    }

    if (req.method === "POST" && req.url === "/admin/restore-defaults") {
      restoreDefaults();
      return sendJson(res, 200, { ok: true, message: "配置已恢复原样，服务关闭命令已发送。重新打开 Claude Code 后生效。" });
    }

    if (req.method === "POST" && req.url === "/admin/config") {
      let body;
      try {
        body = JSON.parse(await readBody(req) || "{}");
      } catch (e) {
        return sendJson(res, 400, { ok: false, message: "Invalid JSON body: " + e.message });
      }
      updateEnvFile({
        UPSTREAM_ANTHROPIC_BASE_URL: body.UPSTREAM_ANTHROPIC_BASE_URL,
        UPSTREAM_ANTHROPIC_AUTH_TOKEN: body.UPSTREAM_ANTHROPIC_AUTH_TOKEN,
        TEST_MODEL: body.TEST_MODEL,
        VISION_BASE_URL: body.VISION_BASE_URL,
        VISION_API_KEY: body.VISION_API_KEY,
        VISION_MODEL: body.VISION_MODEL,
        VISION_MAX_TOKENS: body.VISION_MAX_TOKENS,
        VISION_TIMEOUT_MS: body.VISION_TIMEOUT_MS,
        HTTPS_PROXY: body.HTTPS_PROXY,
        HTTP_PROXY: body.HTTP_PROXY,
        NON_VISION_MODELS: body.NON_VISION_MODELS,
        VISION_NATIVE_MODELS: body.VISION_NATIVE_MODELS,
        FAST_MODELS: body.FAST_MODELS,
        PROXY_MODE: body.PROXY_MODE,
      });
      return sendJson(res, 200, { ok: true, message: "配置已保存，点击重启服务后生效。" });
    }

    if (req.method === "POST" && req.url === "/admin/test-text") {
      const result = await testTextForward();
      return sendJson(res, 200, result);
    }

    if (req.method === "POST" && req.url === "/admin/test-vision") {
      const result = await testVisionFallback();
      return sendJson(res, 200, result);
    }

    if (req.method === "POST" && req.url === "/admin/restart") {
      restartLaunchAgent();
      return sendJson(res, 200, { ok: true, message: "重启命令已发送，稍等 2 秒刷新状态。" });
    }

    if (LOCAL_AUTH_TOKEN && !isAuthorized(req)) {
      return sendJson(res, 401, { error: { type: "unauthorized", message: "Invalid local auth token" } });
    }

    const upstreamUrl = makeUpstreamUrl(req.url || "/");
    if (req.method !== "POST" || !isAnthropicJsonPath(upstreamUrl.pathname)) {
      console.log(`[auto-vision] proxy raw ${req.method} ${upstreamUrl.pathname}`);
      return proxyRaw(req, res, upstreamUrl);
    }

    const bodyText = await readBody(req);
    const contentType = req.headers["content-type"] || "";
    if (!contentType.includes("application/json")) {
      return proxyRaw(req, res, upstreamUrl, bodyText);
    }

    let body;
    try {
      body = JSON.parse(bodyText || "{}");
    } catch {
      return sendJson(res, 400, { error: { type: "invalid_request_error", message: "Invalid JSON body" } });
    }

    const imageCount = countImages(body);
    const hasImages = imageCount > 0;
    const runtimeCfg = getRuntimeConfig();
    const upstreamModel = runtimeCfg.UPSTREAM_MODEL || "";
    const baseModel = stripModelSuffix(body.model || "");
    const isFast = FAST_MODELS.has(baseModel) || FAST_MODELS.has(body.model || "");
    // In route mode, fast models skip image conversion (treated as vision-capable)
    const shouldConvert = hasImages && !modelSupportsVision(body.model) && !(PROXY_MODE === "route" && isFast);
    console.log(
      `[auto-vision] ${anthropicPathKind(upstreamUrl.pathname)} model=${body.model || "(unset)"} images=${imageCount} convert=${shouldConvert ? "yes" : "no"} fast=${isFast} mode=${PROXY_MODE} blocks=${summarizeContentBlocks(body)}`,
    );
    const convertedBody = shouldConvert ? await replaceImagesWithVisionText(body) : body;
    let nextBody = sanitizeForUpstream(rewriteClaudeCodeAliasModel(convertedBody));
    // Force override model name to UPSTREAM_MODEL if configured (ensures upstream sees its expected model name)
    if (upstreamModel && nextBody.model !== upstreamModel) {
      nextBody = { ...nextBody, model: upstreamModel };
    }

    if (shouldConvert) {
      console.log(`[auto-vision] converted images for ${anthropicPathKind(upstreamUrl.pathname)} model=${body.model || "(unset)"}`);
    }

    if (isCountTokensPath(upstreamUrl.pathname)) {
      return proxyCountTokens(req, res, upstreamUrl, nextBody);
    }

    return proxyJson(req, res, upstreamUrl, nextBody, body.model || nextBody.model);
  } catch (error) {
    console.error("[auto-vision] request failed:", error);
    if (!res.headersSent) {
      return sendJson(res, 500, {
        error: {
          type: "proxy_error",
          message: error instanceof Error ? error.message : String(error),
        },
      });
    }
    // Headers already sent (streaming in progress); just end the response
    res.end();
  }
});

// Prevent unhandled errors from crashing the process
process.on("uncaughtException", (err) => {
  console.error("[auto-vision] uncaught exception:", err);
});
process.on("unhandledRejection", (reason) => {
  console.error("[auto-vision] unhandled rejection:", reason);
});

// Restore settings.json on exit so Claude Code works normally when proxy stops
function restoreSettingsOnExit() {
  const settingsPath = path.join(USER_HOME, ".claude", "settings.json");
  const backupPath = path.join(BACKUP_DIR, "claude-settings-before-autovision.json");
  try {
    if (!fs.existsSync(backupPath) || !fs.existsSync(settingsPath)) return;
    const current = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
    const currentUrl = (current.env || {}).ANTHROPIC_BASE_URL || "";
    if (!currentUrl.includes("127.0.0.1:8787")) return; // not patched, skip
    fs.copyFileSync(backupPath, settingsPath);
    console.log("[auto-vision] restored settings.json from backup on exit");
  } catch (e) {
    console.error("[auto-vision] failed to restore settings.json on exit:", e.message);
  }
}
for (const sig of ["SIGTERM", "SIGINT"]) {
  process.on(sig, () => {
    console.log(`[auto-vision] received ${sig}, shutting down...`);
    restoreSettingsOnExit();
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 2000);
  });
}

server.listen(PORT, "127.0.0.1", () => {
  console.log(`auto-vision-proxy listening on http://127.0.0.1:${PORT}`);
  console.log(`upstream: ${getRuntimeConfig().UPSTREAM_ANTHROPIC_BASE_URL}`);
  console.log(`non-vision models: ${Array.from(NON_VISION_MODELS).join(", ")}`);
  syncFromCcSwitch({ repairPollutedProviders: true });
  setInterval(syncFromCcSwitch, 3000);
});

function requiredEnv(name) {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value;
}

function getRuntimeConfig() {
  return { ...process.env, ...parseEnvFile() };
}

function requiredConfig(name) {
  const value = getRuntimeConfig()[name];
  if (!value) {
    throw new Error(`Missing required config: ${name}`);
  }
  return value;
}

function loadDotEnv() {
  const home = process.env.HOME || os.homedir();
  const configDir = process.env.AUTOVISION_CONFIG_DIR || resolveConfigDir(home);
  const envPath = process.env.AUTOVISION_ENV_FILE || path.join(configDir, ".env");
  ensureUserEnvFile(envPath);
  if (!fs.existsSync(envPath)) return;

  const lines = fs.readFileSync(envPath, "utf8").split(/\r?\n/);
  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;

    const index = trimmed.indexOf("=");
    if (index === -1) continue;

    const key = trimmed.slice(0, index).trim();
    let value = trimmed.slice(index + 1).trim();
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }

    if (!process.env[key]) {
      process.env[key] = value;
    }
  }
}

function resolveConfigDir(home) {
  let preferred;
  if (process.platform === "darwin") {
    preferred = path.join(home, "Library", "Application Support", "AutoVisionProxy");
  } else {
    // Linux/other: respect XDG_CONFIG_HOME or default to ~/.config
    const xdgConfig = process.env.XDG_CONFIG_HOME || path.join(home, ".config");
    preferred = path.join(xdgConfig, "AutoVisionProxy");
  }
  try {
    if (!fs.existsSync(preferred)) {
      fs.mkdirSync(preferred, { recursive: true });
    }
    fs.accessSync(preferred, fs.constants.W_OK);
    const preferredEnv = path.join(preferred, ".env");
    if (fs.existsSync(preferredEnv)) {
      fs.accessSync(preferredEnv, fs.constants.W_OK);
    }
    return preferred;
  } catch {
    const fallback = path.join(home, ".autovision-proxy");
    fs.mkdirSync(fallback, { recursive: true });
    return fallback;
  }
}

function ensureUserEnvFile(envPath) {
  if (fs.existsSync(envPath)) return;
  fs.mkdirSync(path.dirname(envPath), { recursive: true });
  const scriptDir = path.dirname(fileURLToPath(import.meta.url));
  const bundledEnv = path.join(scriptDir, ".env");
  const bundledExample = path.join(scriptDir, ".env.example");
  if (fs.existsSync(bundledEnv)) {
    fs.copyFileSync(bundledEnv, envPath);
  } else if (fs.existsSync(bundledExample)) {
    fs.copyFileSync(bundledExample, envPath);
  } else {
    fs.writeFileSync(envPath, "");
  }
}

function isAuthorized(req) {
  const authorization = req.headers.authorization || "";
  return authorization === `Bearer ${LOCAL_AUTH_TOKEN}`;
}

function isMessagesPath(pathname) {
  return pathname.endsWith("/messages");
}

function isCountTokensPath(pathname) {
  return pathname.endsWith("/messages/count_tokens");
}

function isAnthropicJsonPath(pathname) {
  return isMessagesPath(pathname) || isCountTokensPath(pathname);
}

function anthropicPathKind(pathname) {
  return isCountTokensPath(pathname) ? "count_tokens" : "messages";
}

function isModelsPath(requestUrl) {
  const pathname = new URL(requestUrl, "http://127.0.0.1").pathname;
  return pathname === "/v1/models" || pathname === "/anthropic/v1/models";
}

function renderModelsResponse() {
  return {
    data: [
      {
        type: "model",
        id: CLAUDE_VISIBLE_MODEL,
        display_name: `AutoVision ${CLAUDE_VISIBLE_MODEL}`,
        created_at: "2026-01-01T00:00:00Z",
      },
    ],
    has_more: false,
  };
}

function makeUpstreamUrl(requestUrl) {
  const localUrl = new URL(requestUrl, "http://127.0.0.1");
  const upstreamPath = localUrl.pathname.replace(/^\/anthropic(?=\/|$)/, "");
  const upstreamBaseUrl = requiredConfig("UPSTREAM_ANTHROPIC_BASE_URL").replace(/\/+$/, "");
  const url = new URL(upstreamBaseUrl + upstreamPath + localUrl.search);
  return url;
}

function modelSupportsVision(model) {
  if (!model) return false;
  const runtime = getRuntimeConfig();
  const upstreamModel = runtime.UPSTREAM_MODEL || runtime.TEST_MODEL || "";
  if (isClaudeCodeAliasModel(model)) {
    // When request uses a Claude alias (claude-sonnet-4-6, sonnet, etc.),
    // the actual upstream model determines vision support.
    if (upstreamModel) {
      return modelSupportsVision(upstreamModel);
    }
    // UPSTREAM_MODEL unknown — infer from base URL.
    // Official Anthropic API supports vision natively.
    const baseUrl = (runtime.UPSTREAM_ANTHROPIC_BASE_URL || "").toLowerCase();
    if (baseUrl.includes("anthropic.com")) return true;
    // For third-party providers with unknown model, default to "no vision"
    // so images get converted (safer: user sees description instead of upstream error).
    return false;
  }
  if (NON_VISION_MODELS.has(model)) return false;
  if (VISION_NATIVE_MODELS.has(model)) return true;
  const normalized = String(model).toLowerCase();
  return normalized.includes("vl") || normalized.includes("vision") || normalized.includes("omni") || normalized.includes("claude");
}

function isClaudeCodeAliasModel(model) {
  const value = String(model || "").toLowerCase();
  return value === "sonnet" || value === "opus" || value === "haiku" || value.startsWith("claude-");
}

function stripModelSuffix(model) {
  // Strip provider-added suffixes like "qwen3.7-max[1M]" -> "qwen3.7-max"
  return String(model || "").replace(/\[.*\]$/, "");
}

function rewriteClaudeCodeAliasModel(body) {
  const upstreamModel = getRuntimeConfig().UPSTREAM_MODEL || getRuntimeConfig().TEST_MODEL || "";
  if (!upstreamModel || !isClaudeCodeAliasModel(body?.model)) return body;
  return {
    ...body,
    model: upstreamModel,
  };
}

function sanitizeForUpstream(body) {
  if (!body || typeof body !== "object" || !Array.isArray(body.messages)) return body;

  const cloned = structuredClone(body);
  const liftedSystemBlocks = [];
  const sanitizedMessages = [];

  for (const message of cloned.messages) {
    if (message?.role === "system") {
      liftedSystemBlocks.push(...contentToSystemBlocks(message.content));
      continue;
    }

    if (!Array.isArray(message.content)) {
      // Handle string content (e.g. {"role":"user","content":"hi"})
      if (typeof message.content === "string" && message.content) {
        message.content = [{ type: "text", text: message.content }];
      } else {
        continue;
      }
    }
    message.content = message.content
      .filter((block) => !isClaudeInternalContentBlock(block))
      .map((block) => stripUnsupportedBlockFields(block));
    if (message.content.length === 0) {
      message.content = [{ type: "text", text: "" }];
    }
    sanitizedMessages.push(message);
  }

  cloned.messages = sanitizedMessages.length > 0
    ? sanitizedMessages
    : [{ role: "user", content: [{ type: "text", text: "" }] }];
  if (liftedSystemBlocks.length > 0) {
    cloned.system = [
      ...contentToSystemBlocks(cloned.system),
      ...liftedSystemBlocks,
    ];
  }
  return cloned;
}

function contentToSystemBlocks(content) {
  if (!content) return [];
  if (typeof content === "string") {
    return content ? [{ type: "text", text: content }] : [];
  }
  if (!Array.isArray(content)) return [];
  return content
    .filter((block) => !isClaudeInternalContentBlock(block))
    .map((block) => {
      if (typeof block === "string") return { type: "text", text: block };
      return stripUnsupportedBlockFields(block);
    })
    .filter((block) => block && typeof block === "object");
}

function isClaudeInternalContentBlock(block) {
  return Boolean(
    block &&
      typeof block === "object" &&
      (block.type === "thinking" || block.type === "redacted_thinking"),
  );
}

function stripUnsupportedBlockFields(block) {
  if (!block || typeof block !== "object" || Array.isArray(block)) return block;
  const cloned = { ...block };
  delete cloned.cache_control;
  return cloned;
}

function countImages(value) {
  let count = 0;
  visitContentBlocks(value, (block) => {
    if (isAnthropicImageBlock(block)) count += 1;
  });
  return count;
}

function summarizeContentBlocks(value) {
  const counts = {};
  visitContentBlocks(value, (block) => {
    const type = block && typeof block === "object" ? block.type || "(missing)" : typeof block;
    counts[type] = (counts[type] || 0) + 1;
  });
  return Object.entries(counts)
    .map(([type, count]) => `${type}:${count}`)
    .join(",") || "(none)";
}

async function replaceImagesWithVisionText(body) {
  const cloned = structuredClone(body);

  if (!Array.isArray(cloned.messages)) return cloned;

  for (let messageIndex = 0; messageIndex < cloned.messages.length; messageIndex += 1) {
    const message = cloned.messages[messageIndex];
    if (!Array.isArray(message.content)) continue;

    const nextContent = [];
    let imageIndex = 0;

    for (const block of message.content) {
      if (!isAnthropicImageBlock(block)) {
        nextContent.push(block);
        continue;
      }

      imageIndex += 1;
      let description;
      try {
        const imageUrl = anthropicImageBlockToDataUrl(block);
        description = await describeImageCached(imageUrl, {
          model: cloned.model || "",
          messageIndex,
          imageIndex,
          mediaType: block.source?.media_type || "",
        });
      } catch (error) {
        const errorMsg = error instanceof Error ? error.message : String(error);
        console.error(`[auto-vision] image ${imageIndex} conversion failed: ${errorMsg}`);
        description = `[识图失败: ${errorMsg}]`;
      }
      nextContent.push({
        type: "text",
        text: [
          `[图片 ${imageIndex} 识别结果]`,
          description.trim(),
          "[/图片识别结果]",
        ].join("\n"),
      });
    }

    message.content = nextContent;
  }

  return cloned;
}

async function describeImageCached(imageUrl, record) {
  const cacheKey = hashImageUrl(imageUrl);
  const cached = visionDescriptionCache.get(cacheKey);
  if (cached) {
    writeVisionRecord({ ...record, cached: true, description: cached });
    return cached;
  }

  try {
    const description = await describeImage(imageUrl);
    visionDescriptionCache.set(cacheKey, description);
    if (visionDescriptionCache.size > 100) {
      const firstKey = visionDescriptionCache.keys().next().value;
      if (firstKey) visionDescriptionCache.delete(firstKey);
    }
    writeVisionRecord({ ...record, cached: false, description });
    return description;
  } catch (error) {
    const errorMsg = error instanceof Error ? error.message : String(error);
    const fallbackText = `[识图失败: ${errorMsg}]\n请在管理面板 http://127.0.0.1:${PORT} 配置 VISION_BASE_URL 和 VISION_API_KEY 后重试。`;
    console.error(`[auto-vision] describeImage failed: ${errorMsg}`);
    writeVisionRecord({
      ...record,
      cached: false,
      ok: false,
      error: errorMsg,
      description: fallbackText,
    });
    return fallbackText;
  }
}

function hashImageUrl(imageUrl) {
  return crypto.createHash("sha256").update(String(imageUrl)).digest("hex");
}

function visitContentBlocks(value, visitor) {
  if (!value || typeof value !== "object") return;

  if (Array.isArray(value.messages)) {
    for (const message of value.messages) {
      const content = message?.content;
      if (Array.isArray(content)) {
        for (const block of content) visitor(block);
      }
    }
  }
}

function isAnthropicImageBlock(block) {
  return Boolean(
    block &&
      typeof block === "object" &&
      block.type === "image" &&
      block.source &&
      typeof block.source === "object",
  );
}

function anthropicImageBlockToDataUrl(block) {
  const source = block.source;

  if (source.type === "base64" && source.data) {
    const mediaType = source.media_type || "image/png";
    return `data:${mediaType};base64,${source.data}`;
  }

  if (source.type === "url" && source.url) {
    return source.url;
  }

  if (source.type === "file" && source.file_id) {
    // Claude Code may use file references — cannot resolve these, let caller handle gracefully
    throw new Error(`Image source type "file" (file_id=${source.file_id}) cannot be resolved by proxy. Ensure Claude Code sends base64 images.`);
  }

  throw new Error(`Unsupported image source type: ${source.type || "(missing)"}`);
}

async function describeImage(imageUrl) {
  if (!VISION_BASE_URL || !VISION_API_KEY) {
    throw new Error(
      "VISION_BASE_URL and VISION_API_KEY must be configured before using image description. " +
      "Please set them in the admin panel or .env file."
    );
  }

  const body = JSON.stringify({
    model: VISION_MODEL,
    messages: [
      {
        role: "user",
        content: [
          { type: "image_url", image_url: { url: imageUrl } },
          { type: "text", text: VISION_PROMPT },
        ],
      },
    ],
    stream: false,
    max_tokens: VISION_MAX_TOKENS,
  });

  const response = await requestText(`${VISION_BASE_URL}/chat/completions`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${VISION_API_KEY}`,
      "Content-Type": "application/json",
      "Content-Length": Buffer.byteLength(body),
    },
    body,
    timeoutMs: VISION_TIMEOUT_MS,
  });

  if (response.status >= 400) {
    throw new Error(
      `Vision API ${response.status}: ${response.text.slice(0, 500)}. ` +
        "Please check VISION_BASE_URL, VISION_API_KEY, VISION_MODEL, and provider balance/status.",
    );
  }

  let json;
  try {
    json = JSON.parse(response.text);
  } catch {
    const preview = response.text.slice(0, 300).replace(/\s+/g, " ");
    throw new Error(
      `Vision API returned non-JSON content. Check VISION_BASE_URL; it should usually end with /v1. Preview: ${preview}`,
    );
  }

  const content = json?.choices?.[0]?.message?.content;
  if (!content) {
    throw new Error(`Vision API JSON did not contain choices[0].message.content: ${response.text.slice(0, 500)}`);
  }

  return content;
}

async function requestText(urlString, { method, headers, body, timeoutMs = 60000 }) {
  const url = new URL(urlString);
  const proxy = process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "";
  const transport = url.protocol === "https:" ? https : http;
  const options = {
    method,
    hostname: url.hostname,
    port: url.port || (url.protocol === "https:" ? 443 : 80),
    path: url.pathname + url.search,
    headers,
    timeout: timeoutMs,
  };

  if (proxy && url.protocol === "https:") {
    const socket = await createProxyTlsSocket(url, proxy);
    options.createConnection = () => socket;
    options.agent = false;
  }

  return new Promise((resolve, reject) => {
    const req = transport.request(options, (res) => {
      let text = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => {
        text += chunk;
      });
      res.on("end", () => {
        resolve({ status: res.statusCode || 0, headers: res.headers, text });
      });
    });

    req.on("timeout", () => {
      req.destroy(new Error(`Request timeout: ${urlString}`));
    });
    req.on("error", reject);
    req.write(body);
    req.end();
  });
}

function createProxyTlsSocket(targetUrl, proxyUrlString) {
  const proxyUrl = new URL(proxyUrlString);
  const targetPort = targetUrl.port || "443";
  const proxyPort = Number(proxyUrl.port || 8080);

  return new Promise((resolve, reject) => {
    const socket = net.connect(proxyPort, proxyUrl.hostname);
    socket.setTimeout(20000);

    socket.once("connect", () => {
      const target = `${targetUrl.hostname}:${targetPort}`;
      const headers = [
        `CONNECT ${target} HTTP/1.1`,
        `Host: ${target}`,
        "Proxy-Connection: Keep-Alive",
      ];

      if (proxyUrl.username || proxyUrl.password) {
        const auth = Buffer.from(`${decodeURIComponent(proxyUrl.username)}:${decodeURIComponent(proxyUrl.password)}`).toString("base64");
        headers.push(`Proxy-Authorization: Basic ${auth}`);
      }

      socket.write(`${headers.join("\r\n")}\r\n\r\n`);
    });

    let response = "";
    const onData = (chunk) => {
      response += chunk.toString("latin1");
      if (!response.includes("\r\n\r\n")) return;

      socket.off("data", onData);
      const firstLine = response.split("\r\n", 1)[0];
      if (!/^HTTP\/1\.[01] 2\d\d /.test(firstLine)) {
        socket.destroy();
        reject(new Error(`Proxy CONNECT failed: ${firstLine}`));
        return;
      }

      const tlsSocket = tls.connect({
        socket,
        servername: targetUrl.hostname,
      });

      tlsSocket.once("secureConnect", () => resolve(tlsSocket));
      tlsSocket.once("error", reject);
    };

    socket.on("data", onData);
    socket.once("timeout", () => {
      socket.destroy();
      reject(new Error(`Proxy CONNECT timeout: ${proxyUrl.hostname}:${proxyPort}`));
    });
    socket.once("error", reject);
  });
}

async function fetchWithRetry(url, options, maxRetries = 3) {
  let lastError;
  for (let attempt = 0; attempt <= maxRetries; attempt++) {
    const response = await fetch(url, options);
    if (response.status !== 429 && response.status !== 503) return response;
    if (attempt === maxRetries) return response;
    const retryAfter = response.headers.get("retry-after");
    const delayMs = retryAfter ? Math.min(Number(retryAfter) * 1000, 30000) : (1000 * (attempt + 1));
    // Consume the body so the connection is released
    await response.text().catch(() => {});
    console.log(`[auto-vision] retry ${attempt + 1}/${maxRetries} after ${response.status}, waiting ${delayMs}ms`);
    await new Promise((resolve) => setTimeout(resolve, delayMs));
  }
  throw lastError || new Error("fetchWithRetry: exhausted retries");
}

async function proxyJson(req, res, upstreamUrl, body, visibleModel = "") {
  const payload = JSON.stringify(body);
  const headers = upstreamHeaders(req, Buffer.byteLength(payload));

  const upstreamResponse = await fetchWithRetry(upstreamUrl, {
    method: req.method,
    headers,
    body: payload,
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });

  return pipeFetchResponse(res, upstreamResponse, { visibleModel });
}

async function proxyCountTokens(req, res, upstreamUrl, body) {
  const payload = JSON.stringify(body);
  const headers = upstreamHeaders(req, Buffer.byteLength(payload));

  const upstreamResponse = await fetchWithRetry(upstreamUrl, {
    method: req.method,
    headers,
    body: payload,
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });

  if (upstreamResponse.ok) {
    return pipeFetchResponse(res, upstreamResponse);
  }

  const text = await upstreamResponse.text();
  console.log(`[auto-vision] count_tokens upstream ${upstreamResponse.status}, using local estimate`);
  return sendJson(res, 200, {
    input_tokens: estimateAnthropicTokens(body),
  });
}

function estimateAnthropicTokens(body) {
  let chars = 0;
  visitContentBlocks(body, (block) => {
    if (block?.type === "text" && typeof block.text === "string") {
      chars += block.text.length;
    }
  });
  return Math.max(1, Math.ceil(chars / 3));
}

async function proxyRaw(req, res, upstreamUrl, knownBody = null) {
  const body = knownBody ?? await readBody(req);
  const headers = upstreamHeaders(req, Buffer.byteLength(body));

  const upstreamResponse = await fetchWithRetry(upstreamUrl, {
    method: req.method,
    headers,
    body: req.method === "GET" || req.method === "HEAD" ? undefined : body,
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });

  return pipeFetchResponse(res, upstreamResponse);
}

function upstreamHeaders(req, contentLength) {
  const headers = { ...req.headers };
  delete headers.host;
  delete headers["content-length"];
  headers.authorization = `Bearer ${requiredConfig("UPSTREAM_ANTHROPIC_AUTH_TOKEN")}`;
  if (contentLength > 0) headers["content-length"] = String(contentLength);
  return headers;
}

async function pipeFetchResponse(res, upstreamResponse, options = {}) {
  const headers = Object.fromEntries(upstreamResponse.headers.entries());
  const visibleModel = options.visibleModel || "";
  const contentType = String(headers["content-type"] || "");
  delete headers["content-encoding"];

  if (!upstreamResponse.body) {
    res.writeHead(upstreamResponse.status, headers);
    return res.end();
  }

  if (visibleModel && contentType.includes("application/json")) {
    const text = await upstreamResponse.text();
    const rewritten = rewriteResponseModelText(text, visibleModel);
    delete headers["transfer-encoding"];
    delete headers["content-encoding"];
    headers["content-length"] = String(Buffer.byteLength(rewritten));
    res.writeHead(upstreamResponse.status, headers);
    return res.end(rewritten);
  }

  if (visibleModel && contentType.includes("text/event-stream")) {
    delete headers["content-length"];
    delete headers["content-encoding"];
    res.writeHead(upstreamResponse.status, headers);
    const reader = upstreamResponse.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    // SSE heartbeat: send a comment every 15s to keep the connection alive
    const heartbeatTimer = setInterval(() => {
      try { res.write(": heartbeat\n\n"); } catch {}
    }, 15000);
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        // Process complete lines, keep incomplete trailing line in buffer
        const lastNewline = buffer.lastIndexOf("\n");
        if (lastNewline === -1) continue;
        const complete = buffer.slice(0, lastNewline + 1);
        buffer = buffer.slice(lastNewline + 1);
        const rewritten = rewriteSseChunk(complete, visibleModel);
        res.write(rewritten);
      }
      // Flush remaining buffer
      if (buffer) {
        res.write(rewriteSseChunk(buffer, visibleModel));
      }
    } finally {
      clearInterval(heartbeatTimer);
    }
    return res.end();
  }

  res.writeHead(upstreamResponse.status, headers);
  const reader = upstreamResponse.body.getReader();
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    res.write(Buffer.from(value));
  }
  res.end();
}

function rewriteResponseModelText(text, visibleModel) {
  try {
    const json = JSON.parse(text);
    rewriteModelFields(json, visibleModel);
    return JSON.stringify(json);
  } catch {}
  return text;
}

function rewriteModelFields(value, visibleModel) {
  if (!value || typeof value !== "object") return;
  if (Array.isArray(value)) {
    for (const item of value) rewriteModelFields(item, visibleModel);
    return;
  }
  if (Object.prototype.hasOwnProperty.call(value, "model")) {
    value.model = visibleModel;
  }
  for (const child of Object.values(value)) {
    rewriteModelFields(child, visibleModel);
  }
}

function rewriteSseChunk(text, visibleModel) {
  return text.split(/\n/).map((line) => {
    if (!line.startsWith("data:")) return line;
    const data = line.slice(5).trimStart();
    if (!data || data === "[DONE]") return line;
    const rewritten = rewriteResponseModelText(data, visibleModel);
    return `data: ${rewritten}`;
  }).join("\n");
}

function rewriteSseResponseModelText(text, visibleModel) {
  return text.split(/\n/).map((line) => {
    if (!line.startsWith("data:")) return line;
    const data = line.slice(5).trimStart();
    if (!data || data === "[DONE]") return line;
    const rewritten = rewriteResponseModelText(data, visibleModel);
    return `data: ${rewritten}`;
  }).join("\n");
}

const MAX_BODY_SIZE = 100 * 1024 * 1024; // 100MB
const UPSTREAM_TIMEOUT_MS = Number(process.env.UPSTREAM_TIMEOUT_MS) || 5 * 60 * 1000; // 5 minutes (streaming responses can be long)

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY_SIZE) {
        req.destroy();
        return reject(new Error(`Request body exceeds ${MAX_BODY_SIZE} bytes`));
      }
      chunks.push(chunk);
    });
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

function sendJson(res, status, data) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    "Content-Type": "application/json",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function sendHtml(res, html) {
  res.writeHead(200, {
    "Content-Type": "text/html; charset=utf-8",
    "Content-Length": Buffer.byteLength(html),
  });
  res.end(html);
}

function getStatus() {
  const runtime = getRuntimeConfig();
  return {
    ok: true,
    port: PORT,
    upstreamBaseUrl: runtime.UPSTREAM_ANTHROPIC_BASE_URL || "",
    upstreamProviderName: runtime.UPSTREAM_PROVIDER_NAME || "",
    upstreamModel: runtime.UPSTREAM_MODEL || "",
    testModel: runtime.TEST_MODEL || runtime.UPSTREAM_MODEL || "qwen3.7-max",
    visionBaseUrl: maskUrl(VISION_BASE_URL),
    visionModel: VISION_MODEL,
    visionMaxTokens: VISION_MAX_TOKENS,
    visionTimeoutMs: VISION_TIMEOUT_MS,
    httpsProxy: process.env.HTTPS_PROXY || "",
    httpProxy: process.env.HTTP_PROXY || "",
    nonVisionModels: Array.from(NON_VISION_MODELS).join(","),
    visionNativeModels: Array.from(VISION_NATIVE_MODELS).join(","),
    fastModels: Array.from(FAST_MODELS).join(","),
    proxyMode: PROXY_MODE,
    env: readEnvFileMasked(),
  };
}

function readEnvFileMasked() {
  const env = parseEnvFile();
  if (env.UPSTREAM_ANTHROPIC_AUTH_TOKEN) env.UPSTREAM_ANTHROPIC_AUTH_TOKEN = maskSecret(env.UPSTREAM_ANTHROPIC_AUTH_TOKEN);
  if (env.VISION_API_KEY) env.VISION_API_KEY = maskSecret(env.VISION_API_KEY);
  return env;
}

function parseEnvFile() {
  if (!fs.existsSync(ENV_PATH)) return {};
  const result = {};
  for (const line of fs.readFileSync(ENV_PATH, "utf8").split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const index = trimmed.indexOf("=");
    if (index === -1) continue;
    result[trimmed.slice(0, index)] = trimmed.slice(index + 1);
  }
  return result;
}

function updateEnvFile(updates) {
  const allowed = Object.fromEntries(
    Object.entries(updates)
      .filter(([, value]) => value !== undefined && value !== null)
      .map(([key, value]) => [key, String(value)]),
  );

  const existing = fs.existsSync(ENV_PATH) ? fs.readFileSync(ENV_PATH, "utf8").split(/\r?\n/) : [];
  const seen = new Set();
  const next = existing.map((line) => {
    const trimmed = line.trim();
    const index = trimmed.indexOf("=");
    if (!trimmed || trimmed.startsWith("#") || index === -1) return line;

    const key = trimmed.slice(0, index);
    if (!(key in allowed)) return line;
    seen.add(key);
    return `${key}=${allowed[key]}`;
  });

  for (const [key, value] of Object.entries(allowed)) {
    if (!seen.has(key)) next.push(`${key}=${value}`);
  }

  const content = next.join("\n").replace(/\n*$/, "\n");
  // Atomic write: write to tmp file then rename
  const tmpPath = ENV_PATH + ".tmp";
  fs.writeFileSync(tmpPath, content);
  fs.renameSync(tmpPath, ENV_PATH);
}

async function testTextForward() {
  const runtime = getRuntimeConfig();
  const upstreamBaseUrl = requiredConfig("UPSTREAM_ANTHROPIC_BASE_URL").replace(/\/+$/, "");
  const upstreamAuthToken = requiredConfig("UPSTREAM_ANTHROPIC_AUTH_TOKEN");
  const testModel = runtime.TEST_MODEL || runtime.UPSTREAM_MODEL || "qwen3.7-max";
  const response = await fetch(`${upstreamBaseUrl}/v1/messages`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${upstreamAuthToken}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      model: testModel,
      max_tokens: 48,
      stream: false,
      messages: [
        {
          role: "user",
          content: [{ type: "text", text: "请只回复：text forward ok" }],
        },
      ],
    }),
  });

  const text = await response.text();
  return {
    ok: response.ok,
    status: response.status,
    body: truncate(text, 1200),
  };
}

async function testVisionFallback() {
  const imagePath = path.join(ROOT_DIR, "macapp", "AutoVisionProxy-1024.png");
  if (!fs.existsSync(imagePath)) {
    return { ok: false, model: VISION_MODEL, error: "Test image not found: " + imagePath };
  }
  const imageData = fs.readFileSync(imagePath).toString("base64");
  const imageUrl = `data:image/png;base64,${imageData}`;
  try {
    const description = await describeImage(imageUrl);
    return {
      ok: true,
      model: VISION_MODEL,
      body: truncate(description, 1200),
    };
  } catch (error) {
    return {
      ok: false,
      model: VISION_MODEL,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

function truncate(value, maxLength) {
  const text = String(value || "");
  return text.length > maxLength ? `${text.slice(0, maxLength)}...` : text;
}

function restartLaunchAgent() {
  execFile(path.join(ROOT_DIR, "scripts", "restart-service.sh"), (error) => {
    if (error) {
      console.error("[admin] restart failed:", error);
    }
  });
}

function stopLaunchAgent() {
  execFile(path.join(ROOT_DIR, "scripts", "restore-and-stop.sh"), (error) => {
    if (error) {
      console.error("[admin] stop failed:", error);
    }
  });
}

function clearLogs() {
  fs.mkdirSync(path.dirname(LOG_PATH), { recursive: true });
  fs.writeFileSync(LOG_PATH, "");
  fs.writeFileSync(ERR_LOG_PATH, "");
}

function writeVisionRecord(record) {
  fs.mkdirSync(path.dirname(VISION_RECORDS_PATH), { recursive: true });
  const now = new Date();
  const item = {
    id: `${now.getTime()}-${Math.random().toString(16).slice(2)}`,
    createdAt: now.toISOString(),
    createdAtLocal: formatLocalTime(now),
    ...record,
  };
  fs.appendFileSync(VISION_RECORDS_PATH, JSON.stringify(item) + "\n");
}

function readVisionRecords() {
  if (!fs.existsSync(VISION_RECORDS_PATH)) return [];
  const stat = fs.statSync(VISION_RECORDS_PATH);
  let text;
  if (stat.size < 1024 * 1024) {
    text = fs.readFileSync(VISION_RECORDS_PATH, "utf8");
  } else {
    // Large file: only read last ~256KB (each record ~500 bytes, 100 records ≈ 50KB)
    const TAIL_BYTES = 256 * 1024;
    const fd = fs.openSync(VISION_RECORDS_PATH, "r");
    try {
      const start = Math.max(0, stat.size - TAIL_BYTES);
      const buf = Buffer.alloc(stat.size - start);
      fs.readSync(fd, buf, 0, buf.length, start);
      text = buf.toString("utf8");
      // Drop potentially partial first line
      if (start > 0) {
        const idx = text.indexOf("\n");
        if (idx !== -1) text = text.slice(idx + 1);
      }
    } finally {
      fs.closeSync(fd);
    }
  }
  return text
    .split(/\r?\n/)
    .filter(Boolean)
    .slice(-100)
    .map((line) => {
      try {
        const record = JSON.parse(line);
        const createdAtLocal = record.createdAtLocal || formatLocalTime(new Date(record.createdAt));
        return {
          ...record,
          createdAtLocal,
          createdAt: createdAtLocal,
        };
      } catch {
        return null;
      }
    })
    .filter(Boolean)
    .reverse();
}

function formatLocalTime(date) {
  if (!(date instanceof Date) || Number.isNaN(date.getTime())) return "";
  const parts = new Intl.DateTimeFormat("zh-CN", {
    timeZone: "Asia/Shanghai",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  }).formatToParts(date);
  const value = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${value.year}-${value.month}-${value.day} ${value.hour}:${value.minute}:${value.second}`;
}

function restoreDefaults() {
  const defaults = fs.existsSync(RESTORE_DEFAULTS_PATH)
    ? JSON.parse(fs.readFileSync(RESTORE_DEFAULTS_PATH, "utf8"))
    : {};

  const settingsBackup = defaults.claudeSettingsBackup || path.join(BACKUP_DIR, "claude-settings-before-autovision.json");
  if (fs.existsSync(settingsBackup)) {
    fs.copyFileSync(settingsBackup, CLAUDE_SETTINGS_PATH);
  }

  restoreCcSwitchProviderConfigs();

  const providerId = defaults.ccSwitchCurrentProviderId;
  if (providerId && fs.existsSync(CC_SWITCH_DB_PATH)) {
    execFileSync("/usr/bin/sqlite3", [
      CC_SWITCH_DB_PATH,
      `update providers set is_current=0 where app_type='claude'; update providers set is_current=1 where app_type='claude' and id='${providerId.replaceAll("'", "''")}';`,
    ]);
  }

  stopLaunchAgent();
}

function restoreCcSwitchProviderConfigs() {
  if (!fs.existsSync(CC_SWITCH_DB_PATH)) return;

  const snapshots = readCleanProviderSnapshots();
  const rows = querySqliteJson(
    CC_SWITCH_DB_PATH,
    "select id,name,settings_config from providers where app_type='claude';",
  );

  for (const row of rows) {
    const env = parseProviderSettings(row.settings_config).env || {};
    if (!isPollutedProviderEnv(env)) {
      saveCleanProviderSnapshot(row);
      continue;
    }

    const snapshot = snapshots[row.id];
    if (!snapshot?.settings_config) continue;

    const snapshotEnv = parseProviderSettings(snapshot.settings_config).env || {};
    if (isPollutedProviderEnv(snapshotEnv)) continue;

    execFileSync("/usr/bin/sqlite3", [
      CC_SWITCH_DB_PATH,
      `update providers set settings_config='${sqlString(snapshot.settings_config)}' where app_type='claude' and id='${sqlString(row.id)}';`,
    ]);
    console.log(`[auto-vision] restored polluted cc-switch provider: ${row.name || row.id}`);
  }

  const backupPath = fs.existsSync(CC_SWITCH_BACKUP_PATH) ? CC_SWITCH_BACKUP_PATH : LEGACY_CC_SWITCH_BACKUP_PATH;
  if (!fs.existsSync(backupPath)) return;
  execFileSync("/usr/bin/sqlite3", [
    CC_SWITCH_DB_PATH,
    [
      `attach database '${sqlString(backupPath)}' as backup`,
      `update providers set settings_config = (select b.settings_config from backup.providers b where b.id = providers.id) where app_type = 'claude' and (json_extract(settings_config, '$.env.ANTHROPIC_BASE_URL') like '%127.0.0.1:8787%' or json_extract(settings_config, '$.env.ANTHROPIC_AUTH_TOKEN') = 'local-any-token') and exists (select 1 from backup.providers b where b.id = providers.id and json_extract(b.settings_config, '$.env.ANTHROPIC_BASE_URL') not like '%127.0.0.1:8787%' and coalesce(json_extract(b.settings_config, '$.env.ANTHROPIC_AUTH_TOKEN'), '') <> 'local-any-token')`,
      "detach database backup",
    ].join("; ") + ";",
  ]);
}

function parseProviderSettings(settingsConfig) {
  try {
    return JSON.parse(settingsConfig || "{}");
  } catch {
    return {};
  }
}

function isPollutedProviderEnv(env) {
  return String(env?.ANTHROPIC_BASE_URL || "").includes("127.0.0.1:8787") ||
    String(env?.ANTHROPIC_AUTH_TOKEN || "") === "local-any-token";
}

function readCleanProviderSnapshots() {
  try {
    return JSON.parse(fs.readFileSync(CC_SWITCH_CLEAN_SNAPSHOTS_PATH, "utf8"));
  } catch {
    return {};
  }
}

function writeCleanProviderSnapshots(snapshots) {
  fs.mkdirSync(path.dirname(CC_SWITCH_CLEAN_SNAPSHOTS_PATH), { recursive: true });
  fs.writeFileSync(CC_SWITCH_CLEAN_SNAPSHOTS_PATH, JSON.stringify(snapshots, null, 2) + "\n");
}

function saveCleanProviderSnapshot(provider) {
  const env = parseProviderSettings(provider.settings_config).env || {};
  if (!env.ANTHROPIC_BASE_URL || isPollutedProviderEnv(env)) return;

  const snapshots = readCleanProviderSnapshots();
  snapshots[provider.id] = {
    id: provider.id,
    name: provider.name || "",
    settings_config: provider.settings_config,
    updated_at: new Date().toISOString(),
  };
  writeCleanProviderSnapshots(snapshots);
}

function sqlString(value) {
  return String(value).replaceAll("'", "''");
}

function syncFromCcSwitch(options = {}) {
  try {
    if (!fs.existsSync(CC_SWITCH_DB_PATH)) return;

    // Historical versions could leave cc-switch providers pointing at the local proxy.
    // Only do this on explicit repair paths. The periodic sync should stay read-only
    // so it does not contend with cc-switch while the user changes providers.
    if (options.repairPollutedProviders) {
      restoreCcSwitchProviderConfigs();
    }

    const rows = querySqliteJson(
      CC_SWITCH_DB_PATH,
      "select id,name,settings_config from providers where app_type='claude' and is_current=1 limit 1;",
    );
    if (!rows.length) return;

    const provider = rows[0];
    saveCleanProviderSnapshot(provider);
    const config = JSON.parse(provider.settings_config || "{}");
    const env = config.env || {};
    const baseUrl = env.ANTHROPIC_BASE_URL || "";
    const isLocalProxyProvider = baseUrl.includes("127.0.0.1:8787");

    const model = env.ANTHROPIC_MODEL ||
      env.ANTHROPIC_DEFAULT_SONNET_MODEL ||
      env.ANTHROPIC_DEFAULT_OPUS_MODEL ||
      env.ANTHROPIC_DEFAULT_HAIKU_MODEL ||
      "";
    const modelName = env.ANTHROPIC_DEFAULT_SONNET_MODEL_NAME || env.ANTHROPIC_MODEL || model;

    const runtime = getRuntimeConfig();
    const envUpdates = {
      UPSTREAM_PROVIDER_ID: provider.id,
      UPSTREAM_PROVIDER_NAME: provider.name,
      UPSTREAM_MODEL: model,
      TEST_MODEL: model,
    };
    if (!isLocalProxyProvider) {
      envUpdates.UPSTREAM_ANTHROPIC_BASE_URL = baseUrl;
      envUpdates.UPSTREAM_ANTHROPIC_AUTH_TOKEN = env.ANTHROPIC_AUTH_TOKEN || "";
    }
    updateEnvFile(envUpdates);

    const upstreamForLog = isLocalProxyProvider ? runtime.UPSTREAM_ANTHROPIC_BASE_URL : baseUrl;
    const providerKey = `${provider.id}|${provider.name}|${upstreamForLog}|${model}`;
    if (options.force || providerKey !== lastSyncedProviderKey) {
      console.log(`[auto-vision] synced cc-switch provider: ${provider.name} -> ${upstreamForLog || "(existing upstream)"}, model=${model}`);
      lastSyncedProviderKey = providerKey;
    }
  } catch (error) {
    console.error("[auto-vision] cc-switch sync failed:", error);
  }
}

function querySqliteJson(dbPath, sql) {
  const result = execFileSync("/usr/bin/sqlite3", [dbPath, "-json", sql], { encoding: "utf8" });
  return JSON.parse(result || "[]");
}

function tailFile(file, maxLines) {
  if (!fs.existsSync(file)) return "";
  const stat = fs.statSync(file);
  // For small files (<1MB), read the whole thing
  if (stat.size < 1024 * 1024) {
    return fs.readFileSync(file, "utf8").split(/\r?\n/).slice(-maxLines).join("\n");
  }
  // For large files, read last ~128KB which should be enough for tail lines
  const TAIL_BYTES = 128 * 1024;
  const fd = fs.openSync(file, "r");
  try {
    const start = Math.max(0, stat.size - TAIL_BYTES);
    const buf = Buffer.alloc(stat.size - start);
    fs.readSync(fd, buf, 0, buf.length, start);
    const text = buf.toString("utf8");
    const lines = text.split(/\r?\n/);
    // If we started mid-file, the first line is probably partial — drop it
    if (start > 0) lines.shift();
    return lines.slice(-maxLines).join("\n");
  } finally {
    fs.closeSync(fd);
  }
}

function maskSecret(value) {
  if (!value) return "";
  if (value.length <= 10) return "********";
  return `${value.slice(0, 6)}...${value.slice(-4)}`;
}

function maskUrl(value) {
  return value || "";
}

function renderAdminPage() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>AutoVision Proxy</title>
  <style>
    :root {
      color-scheme: light;
      --bg: #f5f7fb;
      --panel: #ffffff;
      --line: #d8dee9;
      --text: #1f2937;
      --muted: #667085;
      --accent: #0f766e;
      --accent-strong: #115e59;
      --danger: #b42318;
      --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
      font-size: 14px;
      letter-spacing: 0;
    }
    header {
      height: 58px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0 28px;
      background: #ffffff;
      border-bottom: 1px solid var(--line);
    }
    h1 { margin: 0; font-size: 18px; font-weight: 700; }
    main { max-width: 1180px; margin: 0 auto; padding: 22px 24px 28px; }
    .grid { display: grid; grid-template-columns: 1.05fr 0.95fr; gap: 18px; align-items: start; }
    .full { grid-column: 1 / -1; }
    .panel {
      background: var(--panel);
      border: 1px solid var(--line);
      border-radius: 8px;
      overflow: hidden;
    }
    .panel h2 {
      margin: 0;
      padding: 14px 16px;
      border-bottom: 1px solid var(--line);
      font-size: 14px;
      font-weight: 700;
    }
    .body { padding: 16px; }
    .row { display: grid; grid-template-columns: 170px 1fr; gap: 12px; align-items: center; margin-bottom: 12px; }
    label { color: var(--muted); font-size: 13px; }
    input, textarea {
      width: 100%;
      min-height: 34px;
      border: 1px solid var(--line);
      border-radius: 6px;
      padding: 8px 10px;
      font: inherit;
      background: #fff;
      color: var(--text);
    }
    textarea { min-height: 74px; resize: vertical; font-family: var(--mono); font-size: 12px; }
    .actions { display: flex; gap: 10px; flex-wrap: wrap; margin-top: 14px; }
    button {
      border: 1px solid var(--accent);
      background: var(--accent);
      color: #fff;
      border-radius: 6px;
      min-height: 34px;
      padding: 0 12px;
      font-weight: 650;
      cursor: pointer;
    }
    button.secondary { background: #fff; color: var(--accent-strong); }
    button.danger { background: #fff; color: var(--danger); border-color: #f3b8b2; }
    pre {
      margin: 0;
      min-height: 180px;
      max-height: 360px;
      overflow: auto;
      background: #101828;
      color: #e6edf3;
      border-radius: 6px;
      padding: 12px;
      font-family: var(--mono);
      font-size: 12px;
      line-height: 1.45;
      white-space: pre-wrap;
      word-break: break-word;
    }
    .status {
      display: grid;
      grid-template-columns: repeat(2, minmax(0, 1fr));
      gap: 10px;
    }
    .metric {
      border: 1px solid var(--line);
      border-radius: 6px;
      padding: 10px;
      min-width: 0;
    }
    .metric .k { color: var(--muted); font-size: 12px; margin-bottom: 4px; }
    .metric .v { font-family: var(--mono); font-size: 12px; overflow-wrap: anywhere; }
    .pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      border: 1px solid #a7f3d0;
      color: #065f46;
      background: #ecfdf3;
      border-radius: 999px;
      padding: 5px 10px;
      font-size: 12px;
      font-weight: 700;
    }
    .toast {
      min-height: 20px;
      color: var(--muted);
      margin-top: 10px;
      font-size: 13px;
    }
    .hint {
      margin: -4px 0 12px;
      color: var(--muted);
      font-size: 12px;
      line-height: 1.45;
    }
    .result {
      margin-top: 12px;
      min-height: 88px;
      max-height: 220px;
    }
    @media (max-width: 880px) {
      header { padding: 0 16px; }
      main { padding: 16px; }
      .grid { grid-template-columns: 1fr; }
      .row { grid-template-columns: 1fr; gap: 6px; }
      .status { grid-template-columns: 1fr; }
    }
    /* Toggle switch for PROXY_MODE */
    .mode-toggle { display: flex; align-items: center; gap: 10px; }
    .mode-toggle .toggle-track {
      position: relative;
      width: 48px;
      height: 26px;
      background: #cbd5e1;
      border-radius: 13px;
      cursor: pointer;
      transition: background 0.2s;
      flex-shrink: 0;
    }
    .mode-toggle .toggle-track.active { background: var(--accent); }
    .mode-toggle .toggle-track .toggle-thumb {
      position: absolute;
      top: 3px;
      left: 3px;
      width: 20px;
      height: 20px;
      background: #fff;
      border-radius: 50%;
      transition: transform 0.2s;
      box-shadow: 0 1px 3px rgba(0,0,0,0.2);
    }
    .mode-toggle .toggle-track.active .toggle-thumb { transform: translateX(22px); }
    .mode-toggle .mode-label {
      font-size: 13px;
      font-weight: 600;
      min-width: 80px;
      padding: 4px 10px;
      border-radius: 4px;
      transition: all 0.2s;
    }
    .mode-toggle .mode-label.convert { background: #dbeafe; color: #1e40af; }
    .mode-toggle .mode-label.route { background: #fef3c7; color: #92400e; }
  </style>
</head>
<body>
  <header>
    <h1>AutoVision Proxy</h1>
    <span class="pill" id="health">checking</span>
  </header>
  <main>
    <div class="grid">
      <section class="panel">
        <h2>运行状态</h2>
        <div class="body">
          <div class="status" id="status"></div>
          <div class="actions">
            <button type="button" onclick="refreshAll()">刷新</button>
            <button type="button" class="secondary" onclick="restart()">重启服务</button>
            <button type="button" class="secondary" onclick="stopService()">关闭服务</button>
            <button type="button" class="danger" onclick="restoreDefaults()">恢复原样</button>
          </div>
          <div class="toast" id="statusToast"></div>
        </div>
      </section>

      <section class="panel">
        <h2>上游模型</h2>
        <div class="body">
          <div class="hint">Claude Code 的主请求会转发到这里。代理会保留请求里的 model，不限制你在 cc-switch 中切换主模型。</div>
          <div class="row"><label>UPSTREAM_BASE_URL</label><input id="UPSTREAM_ANTHROPIC_BASE_URL"></div>
          <div class="row"><label>UPSTREAM_TOKEN</label><input id="UPSTREAM_ANTHROPIC_AUTH_TOKEN" placeholder="留空则不覆盖现有值"></div>
          <div class="row"><label>TEST_MODEL</label><input id="TEST_MODEL"></div>
          <div class="actions">
            <button type="button" onclick="saveConfig()">保存配置</button>
            <button type="button" class="secondary" onclick="restart()">重启服务</button>
          </div>
          <div class="toast" id="configToast"></div>
        </div>
      </section>

      <section class="panel">
        <h2>视觉服务</h2>
        <div class="body">
          <div class="hint">用于把图片转成文字。支持 OpenAI-compatible 的 <code>/chat/completions</code> 视觉模型。</div>
          <div class="row"><label>VISION_BASE_URL</label><input id="VISION_BASE_URL"></div>
          <div class="row"><label>VISION_API_KEY</label><input id="VISION_API_KEY" placeholder="留空则不覆盖现有值"></div>
          <div class="row"><label>VISION_MODEL</label><input id="VISION_MODEL"></div>
          <div class="row"><label>VISION_MAX_TOKENS</label><input id="VISION_MAX_TOKENS"></div>
          <div class="row"><label>VISION_TIMEOUT_MS</label><input id="VISION_TIMEOUT_MS"></div>
          <div class="row"><label>HTTPS_PROXY</label><input id="HTTPS_PROXY"></div>
          <div class="row"><label>HTTP_PROXY</label><input id="HTTP_PROXY"></div>
          <div class="actions">
            <button type="button" onclick="saveConfig()">保存配置</button>
            <button type="button" class="secondary" onclick="testVision()">测试视觉服务</button>
          </div>
          <pre class="result" id="visionResult"></pre>
        </div>
      </section>

      <section class="panel">
        <h2>模型视觉能力</h2>
        <div class="body">
          <div class="hint">原生视觉模型会直接透传图片；非视觉模型会先识图，再把图片识别结果转成文本。</div>
          <div class="row"><label>原生视觉模型</label><textarea id="VISION_NATIVE_MODELS"></textarea></div>
          <div class="row"><label>非视觉模型</label><textarea id="NON_VISION_MODELS"></textarea></div>
          <div class="row"><label>快速模型 (FAST_MODELS)</label><textarea id="FAST_MODELS" placeholder="路由模式下跳过图片转换的模型，逗号分隔"></textarea></div>
          <div class="row"><label>代理模式</label>
            <div class="mode-toggle">
              <div class="toggle-track" id="modeToggle" onclick="toggleMode()">
                <div class="toggle-thumb"></div>
              </div>
              <span class="mode-label convert" id="modeLabel">翻译模式</span>
            </div>
            <input type="hidden" id="PROXY_MODE" value="convert">
          </div>
          <div class="hint">翻译模式(convert)：非视觉模型的图片先识图再转发。路由模式(route)：快速模型的图片直接转发给视觉模型。</div>
          <div class="actions">
            <button type="button" onclick="saveConfig()">保存配置</button>
            <button type="button" class="secondary" onclick="restart()">重启服务</button>
          </div>
        </div>
      </section>

      <section class="panel">
        <h2>链路测试</h2>
        <div class="body">
          <div class="hint">文本测试验证主模型转发；视觉测试验证图片 fallback 服务。</div>
          <div class="actions">
            <button type="button" onclick="testText()">测试文本转发</button>
            <button type="button" class="secondary" onclick="testVision()">测试视觉 fallback</button>
          </div>
          <pre class="result" id="testResult"></pre>
        </div>
      </section>

      <section class="panel">
        <h2>cc-switch 配置</h2>
        <div class="body">
          <pre>不需要在 cc-switch 里创建 “-auto-vision” Provider，也不需要改 Provider 的地址或 Key。

使用顺序：
1. 在 cc-switch 中照常切换主模型 Provider。
2. 在本软件点击“立即同步 cc-switch”，AutoVision 只读取当前 Provider 并保存到自己的 .env。
3. 点击“启动 Claude Code”，本次 Claude 进程会临时使用：
   ANTHROPIC_BASE_URL=http://127.0.0.1:8787/anthropic
   ANTHROPIC_AUTH_TOKEN=local-any-token

代理会读取每次请求里的 model：
- 在 VISION_NATIVE_MODELS 中：图片直接透传
- 在 NON_VISION_MODELS 中：图片转文字再转发
- 未配置但名称含 vl/vision/omni/claude：默认按视觉模型透传</pre>
        </div>
      </section>

      <section class="panel full">
        <h2>日志</h2>
        <div class="body">
          <pre id="logs"></pre>
          <div class="actions">
            <button type="button" class="secondary" onclick="loadLogs()">刷新日志</button>
            <button type="button" class="danger" onclick="clearLogs()">清空日志</button>
          </div>
        </div>
      </section>

      <section class="panel full">
        <h2>识图记录</h2>
        <div class="body">
          <pre id="visionRecords"></pre>
          <div class="actions">
            <button type="button" class="secondary" onclick="loadVisionRecords()">刷新识图记录</button>
          </div>
        </div>
      </section>
    </div>
  </main>
  <script>
    async function json(url, options) {
      const response = await fetch(url, options);
      const data = await response.json();
      if (!response.ok) throw new Error(data?.error?.message || data?.message || response.statusText);
      return data;
    }
    function setToast(id, text) { document.getElementById(id).textContent = text; }
    function toggleMode() {
      const hidden = document.getElementById('PROXY_MODE');
      const track = document.getElementById('modeToggle');
      const label = document.getElementById('modeLabel');
      const isRoute = hidden.value === 'route';
      hidden.value = isRoute ? 'convert' : 'route';
      track.classList.toggle('active', !isRoute);
      label.textContent = isRoute ? '翻译模式' : '路由模式';
      label.className = 'mode-label ' + (isRoute ? 'convert' : 'route');
    }
    function syncToggleUI(mode) {
      const hidden = document.getElementById('PROXY_MODE');
      const track = document.getElementById('modeToggle');
      const label = document.getElementById('modeLabel');
      const isRoute = mode === 'route';
      hidden.value = isRoute ? 'route' : 'convert';
      track.classList.toggle('active', isRoute);
      label.textContent = isRoute ? '路由模式' : '翻译模式';
      label.className = 'mode-label ' + (isRoute ? 'route' : 'convert');
    }
    function metric(k, v) {
      return '<div class="metric"><div class="k">' + escapeHtml(k) + '</div><div class="v">' + escapeHtml(v || '') + '</div></div>';
    }
    function escapeHtml(value) {
      return String(value).replace(/[&<>"']/g, ch => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[ch]));
    }
    async function loadStatus() {
      const data = await json('/admin/status');
      document.getElementById('health').textContent = data.ok ? 'running' : 'down';
      document.getElementById('status').innerHTML = [
        metric('Port', data.port),
        metric('Upstream', data.upstreamBaseUrl),
        metric('Test Model', data.testModel),
        metric('Vision URL', data.visionBaseUrl),
        metric('Vision Model', data.visionModel),
        metric('HTTPS Proxy', data.httpsProxy),
        metric('Non Vision Models', data.nonVisionModels),
        metric('Native Vision Models', data.visionNativeModels),
        metric('Fast Models', data.fastModels),
        metric('Proxy Mode', data.proxyMode),
      ].join('');
      const env = data.env || {};
      for (const key of ['UPSTREAM_ANTHROPIC_BASE_URL', 'TEST_MODEL', 'VISION_BASE_URL', 'VISION_MODEL', 'VISION_MAX_TOKENS', 'VISION_TIMEOUT_MS', 'HTTPS_PROXY', 'HTTP_PROXY', 'NON_VISION_MODELS', 'VISION_NATIVE_MODELS', 'FAST_MODELS']) {
        const el = document.getElementById(key);
        if (el) el.value = env[key] || '';
      }
      syncToggleUI(env['PROXY_MODE'] || data.proxyMode || 'convert');
      document.getElementById('VISION_API_KEY').value = '';
      document.getElementById('UPSTREAM_ANTHROPIC_AUTH_TOKEN').value = '';
    }
    async function loadLogs() {
      const data = await json('/admin/logs');
      document.getElementById('logs').textContent = ['# proxy.log', data.stdout || '', '', '# proxy.err.log', data.stderr || ''].join('\\n');
    }
    async function loadVisionRecords() {
      const data = await json('/admin/vision-records');
      document.getElementById('visionRecords').textContent = JSON.stringify(data.records || [], null, 2);
    }
    async function saveConfig() {
      const payload = {};
      for (const key of ['UPSTREAM_ANTHROPIC_BASE_URL', 'UPSTREAM_ANTHROPIC_AUTH_TOKEN', 'TEST_MODEL', 'VISION_BASE_URL', 'VISION_API_KEY', 'VISION_MODEL', 'VISION_MAX_TOKENS', 'VISION_TIMEOUT_MS', 'HTTPS_PROXY', 'HTTP_PROXY', 'NON_VISION_MODELS', 'VISION_NATIVE_MODELS', 'FAST_MODELS', 'PROXY_MODE']) {
        const value = document.getElementById(key).value;
        if ((key === 'VISION_API_KEY' || key === 'UPSTREAM_ANTHROPIC_AUTH_TOKEN') && !value) continue;
        payload[key] = value;
      }
      const data = await json('/admin/config', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
      setToast('configToast', data.message);
      await loadStatus();
    }
    async function testText() {
      document.getElementById('testResult').textContent = 'testing...';
      const data = await json('/admin/test-text', { method: 'POST' });
      document.getElementById('testResult').textContent = JSON.stringify(data, null, 2);
    }
    async function testVision() {
      document.getElementById('visionResult').textContent = 'testing...';
      document.getElementById('testResult').textContent = 'testing...';
      const data = await json('/admin/test-vision', { method: 'POST' });
      const text = JSON.stringify(data, null, 2);
      document.getElementById('visionResult').textContent = text;
      document.getElementById('testResult').textContent = text;
      await loadLogs();
    }
    async function restart() {
      const data = await json('/admin/restart', { method: 'POST' });
      setToast('statusToast', data.message);
      setTimeout(refreshAll, 2500);
    }
    async function stopService() {
      const data = await json('/admin/stop-service', { method: 'POST' });
      setToast('statusToast', data.message);
    }
    async function restoreDefaults() {
      if (!confirm('确认恢复 AutoVision 备份的 Claude 启动状态，并关闭服务？')) return;
      const data = await json('/admin/restore-defaults', { method: 'POST' });
      setToast('statusToast', data.message);
    }
    async function clearLogs() {
      const data = await json('/admin/clear-logs', { method: 'POST' });
      setToast('statusToast', data.message);
      await loadLogs();
    }
    async function refreshAll() {
      try {
        await loadStatus();
        await loadLogs();
        await loadVisionRecords();
        setToast('statusToast', '已刷新');
      } catch (error) {
        document.getElementById('health').textContent = 'error';
        setToast('statusToast', error.message);
      }
    }
    refreshAll();
  </script>
</body>
</html>`;
}
