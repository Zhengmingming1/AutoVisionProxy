# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目简介

AutoVision Proxy 是一个 macOS 本地代理服务，为 Claude Code + cc-switch 提供视觉能力补丁。当主模型不支持图片时，代理会先调用 OpenAI-compatible 视觉模型识图，将图片替换为文字描述后再转发给主模型。

## 常用命令

```bash
# 启动代理服务（作为 launchd 服务注册）
./scripts/start-and-enable.sh

# 直接用 node 运行（开发调试）
node server.js

# 健康检查
curl http://127.0.0.1:8787/health

# 管理界面
open http://127.0.0.1:8787/

# 关闭服务并恢复原始配置
./scripts/restore-and-stop.sh

# 查看状态
./scripts/status.sh

# 重启 launchd 服务
./scripts/restart-service.sh

# 运行测试（使用 Node.js 内置 test runner，无第三方依赖）
node --test test.js

# 构建安装包（需要 swiftc + macOS SDK，输出到 dist/AutoVisionProxy.pkg）
./build-pkg.sh
```

## 架构

整个代理是单文件 Node.js 服务（`server.js`），无第三方依赖，仅使用 Node.js 内置模块（ESM，要求 Node >= 18.13.0）。

### 请求流

```
Claude Code → claude-autovision wrapper → AutoVision (127.0.0.1:8787/anthropic) → 上游模型服务
```

### 核心逻辑（server.js）

1. **模型路由判断**：根据 `NON_VISION_MODELS` / `VISION_NATIVE_MODELS` 列表决定图片处理方式
2. **图片识别**：对非视觉模型的请求，提取图片块 → 调用 VISION_BASE_URL 的 OpenAI chat/completions 接口识图 → 用文字结果替换原图片块
3. **模型名映射**：`CLAUDE_VISIBLE_MODEL`（给 Claude Code 看）→ `UPSTREAM_MODEL`（实际发送）
4. **消息清洗**（`sanitizeForUpstream`）：移除 thinking/redacted_thinking 块、cache_control 字段，提升 system role 消息
5. **cc-switch 同步**：每 3 秒从 cc-switch SQLite 数据库读取当前 Provider，热更新上游配置
6. **代理转发**：支持 streaming（SSE）和非 streaming 响应，支持 HTTPS_PROXY
7. **原子写入**：`.env` 文件写入使用 write-to-tmp + rename 模式，避免写入中断导致配置损坏

### CLI Wrapper（scripts/claude-autovision.sh）

`claude-autovision` 命令是用户面向的入口，**不替换**原始 `claude` 命令。它注入以下环境变量后 exec 真实 claude：
- `ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_MODEL`
- `ANTHROPIC_DEFAULT_SONNET_MODEL` / `ANTHROPIC_DEFAULT_OPUS_MODEL` / `ANTHROPIC_DEFAULT_HAIKU_MODEL` 及对应 `*_NAME`
- `CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1`，`CLAUDE_CODE_DISABLE_1M_CONTEXT=1`
- 取消设置 `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`，设置 `NO_PROXY=127.0.0.1,localhost,::1`（确保连本地代理不走代理）
- 通过 zsh 内建的 `_json_escape` 函数（sed 实现）生成 `--settings` JSON，无需 python3 依赖

### macOS App（macapp/AutoVisionProxy.swift）

SwiftUI 原生应用（918 行），提供启动/关闭、配置编辑、模型能力编辑、日志查看、识图记录查看、测试按钮。通过 `/admin/*` HTTP 端点与服务通信。退出时 `AutoVisionLifecycle.cleanupSync()` 以 5 秒超时同步执行 `restore-and-stop.sh`，NSLock 保证只执行一次。

### Scripts 目录

| 脚本 | 功能 |
|------|------|
| `start-and-enable.sh` | 读取 cc-switch SQLite DB → 写入 .env → 安装 launchd 服务 → 安装 CLI |
| `restore-and-stop.sh` | 恢复 claude settings → 恢复 cc-switch Provider 配置 → 卸载 launchd 服务 |
| `install-service.sh` | 注册 launchd plist 并启动；首次运行前备份 settings.json 和 cc-switch.db |
| `install-cli.sh` | 搜索真实 claude 二进制（多路径 + nvm/fnm/asdf/mise，支持 `CLAUDE_BIN` 覆盖），安装 wrapper |
| `claude-autovision.sh` | CLI wrapper，设置环境变量后 exec 真实 claude |
| `status.sh` | 打印 launchd 状态、健康检查、最近日志 |
| `restart-service.sh` | 调用 start-and-enable.sh |
| `uninstall.sh` | 完整卸载：restore-and-stop → uninstall-service → uninstall-cli |

### 配置存储

用户配置在 `~/Library/Application Support/AutoVisionProxy/`（不可写时退回 `~/.autovision-proxy/`）：
- `.env` — 运行时配置（见下方环境变量参考）
- `logs/` — stdout/stderr 日志
- `data/vision-records.jsonl` — 识图记录
- `backups/` — 恢复备份（settings.json + cc-switch.db）

### 环境变量参考

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `PORT` | `8787` | 代理监听端口 |
| `LOCAL_AUTH_TOKEN` | (空) | Anthropic 代理路径的 auth token（可选） |
| `UPSTREAM_ANTHROPIC_BASE_URL` | (空) | cc-switch 自动填充；真实上游 API URL |
| `UPSTREAM_ANTHROPIC_AUTH_TOKEN` | (空) | cc-switch 自动填充；真实上游 API key |
| `UPSTREAM_MODEL` | (空) | 实际发送给上游的模型名 |
| `CLAUDE_VISIBLE_MODEL` | `claude-sonnet-4-6` | Claude Code 看到的模型名，必须是 Claude 可识别的名称 |
| `NON_VISION_MODELS` | 逗号分隔列表 | 需要图片转文字的模型 |
| `VISION_NATIVE_MODELS` | 逗号分隔列表 | 原样传递图片的模型 |
| `VISION_BASE_URL` | (空) | OpenAI-compatible 视觉端点 |
| `VISION_API_KEY` | (空) | 视觉端点 API key |
| `VISION_MODEL` | (空) | 视觉端点模型名 |
| `VISION_MAX_TOKENS` | `1200` | 视觉模型最大返回 token |
| `VISION_TIMEOUT_MS` | `180000` | 视觉请求超时（毫秒） |
| `HTTPS_PROXY` / `HTTP_PROXY` | (空) | 仅用于视觉请求的代理 |

### 关键设计决策

- **不修改 `~/.claude/settings.json`**：AutoVision 只通过独立 `claude-autovision` 命令注入环境变量
- **图片描述缓存**：内存 Map（sha256 key），LRU 上限 100 条
- **cc-switch 污染自修复**：如果 Provider 配置被写成本地代理地址（`127.0.0.1:8787` / `local-any-token`），自动从备份恢复
- **Admin API**（`/admin/*`）不需要 auth token；Anthropic 代理路径需要（如果配置了 `LOCAL_AUTH_TOKEN`）
- **测试隔离**：test.js 使用端口 18787 避免与生产实例冲突
