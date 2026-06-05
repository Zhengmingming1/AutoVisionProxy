# AutoVision Proxy

**为 Claude Code 自动补充视觉能力的 macOS 本地代理工具。**

当 Claude Code 使用的模型不支持图片时，AutoVision 会自动拦截请求，调用 OpenAI-compatible 视觉模型识图，将图片替换为文字描述后再转发给主模型。配合 [cc-switch](https://github.com/nicepkg/cc-switch) 使用，无需修改 Provider 配置。

## 功能特性

- **自动识图转文字**：非视觉模型遇到图片时，自动调用视觉服务识图，把结果作为文本发给主模型
- **原生视觉透传**：支持视觉的模型（Claude、Qwen-VL 等）直接透传图片，不走转换
- **cc-switch 无缝集成**：自动读取 cc-switch 当前 Provider，无需手动配置上游地址
- **模型热切换**：在 cc-switch 中切换模型后，AutoVision 自动同步，无需重启
- **双模式代理**：翻译模式（图片先识图再转发）/ 路由模式（快速模型图片直接转发给视觉模型）
- **原生 macOS 应用**：SwiftUI 管理界面，支持启动/关闭、配置编辑、日志查看、识图记录
- **CLI 独立命令**：`claude-autovision` 命令注入代理环境，不替换原始 `claude` 命令
- **零第三方依赖**：服务端纯 Node.js 内置模块，无 npm install
- **安全退出**：退出时自动恢复 Claude 配置，清理 CLI wrapper

## 工作原理

```
正常链路:
  Claude Code → cc-switch Provider → 模型服务

启用 AutoVision:
  Claude Code → claude-autovision wrapper
    → AutoVision 本地代理 (127.0.0.1:8787)
    → cc-switch Provider 的真实上游
```

请求处理逻辑：

| 场景 | 行为 |
|------|------|
| 请求无图片 | 原样转发给主模型 |
| 非视觉模型 + 有图片 | 调用视觉服务识图 → 替换为文字 → 转发 |
| 视觉原生模型 + 有图片 | 图片直接透传给模型 |
| 路由模式 + 快速模型 + 有图片 | 图片直接转发给视觉模型 |

## 前置要求

- macOS 12.0+
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code)
- [cc-switch](https://github.com/nicepkg/cc-switch)（可选，用于管理多个 Provider）
- Node.js >= 18.13.0

```bash
# 检查 Node.js 版本
node -v

# 如果没有 Node.js
brew install node
```

## 安装

### 方式一：PKG 安装包（推荐）

1. 从 [Releases](../../releases) 下载 `AutoVisionProxy.pkg`
2. 双击安装，目标目录：`/Applications/auto-vision-proxy/`
3. 打开 `AutoVisionProxy.app`
4. 点击左侧 **启动服务**

### 方式二：从源码运行

```bash
git clone https://github.com/your-username/AutoVisionProxy.git
cd AutoVisionProxy

# 直接运行（开发调试）
node server.js

# 或注册为 launchd 服务
./scripts/start-and-enable.sh
```

### 方式三：从源码构建安装包

```bash
# 需要 Xcode Command Line Tools（swiftc + macOS SDK）
./build-pkg.sh
# 输出: dist/AutoVisionProxy.pkg
```

## 配置

### 视觉服务

在 App 的 **配置** 页或 `.env` 文件中填写：

```env
VISION_BASE_URL=https://your-api.example.com/v1
VISION_API_KEY=sk-xxxx
VISION_MODEL=gpt-4o-mini
VISION_MAX_TOKENS=1200
VISION_TIMEOUT_MS=180000
```

要求视觉服务兼容 OpenAI `/chat/completions` 格式，支持 `image_url` 类型的消息块。

### 网络代理（可选）

如果视觉服务需要代理：

```env
HTTPS_PROXY=http://127.0.0.1:7897
HTTP_PROXY=http://127.0.0.1:7897
```

### 模型能力配置

在 App 的 **模型能力** 页配置：

```env
# 不支持图片的模型（遇到图片会自动识图转文字）
NON_VISION_MODELS=qwen3.7-max,deepseek-v4-pro,mimo-v2.5-pro

# 原生支持图片的模型（直接透传）
VISION_NATIVE_MODELS=claude-4.6-sonnet,claude-4.7-opus,qwen-vl-max

# 快速模型（路由模式下跳过图片转换）
FAST_MODELS=

# 代理模式：convert（翻译模式）/ route（路由模式）
PROXY_MODE=convert
```

### 上游配置（自动同步）

上游地址和 API Key 由 cc-switch 自动同步，通常无需手动填写：

```env
UPSTREAM_ANTHROPIC_BASE_URL=   # 自动填充
UPSTREAM_ANTHROPIC_AUTH_TOKEN=  # 自动填充
UPSTREAM_MODEL=                 # 自动填充
```

## 使用方法

### 日常使用

1. 打开 `AutoVisionProxy.app`，确认状态为 **Running**
2. 在 cc-switch 中选择要使用的 Provider
3. 在 AutoVision App 点击 **启动服务**
4. 在项目目录运行 `claude-autovision`（而非 `claude`）
5. 正常使用文字或图片

```bash
# 使用 AutoVision 启动 Claude Code
~/.local/bin/claude-autovision

# 原始 claude 命令不受影响
claude
```

### CLI Wrapper

`claude-autovision` 命令会注入以下环境变量后启动 Claude Code：

- `ANTHROPIC_BASE_URL=http://127.0.0.1:8787/anthropic`
- `ANTHROPIC_AUTH_TOKEN=local-any-token`
- `CLAUDE_VISIBLE_MODEL`（默认 `claude-sonnet-4-6`）
- `NO_PROXY=127.0.0.1,localhost,::1`（确保连本地代理不走代理）

原始 `claude` 命令不会被替换或修改。

### 测试

在 App 的 **日志 / 测试** 页：

- **测试文本转发**：验证主模型转发链路
- **测试视觉 fallback**：验证视觉服务是否可用

```bash
# 命令行测试
curl http://127.0.0.1:8787/health
```

### 查看识图记录

App 的 **识图记录** 页展示最近 100 条识图记录，包括时间、模型、图片类型和识别结果。

## 项目结构

```
AutoVisionProxy/
├── server.js              # 代理服务主文件（单文件，零依赖）
├── test.js                # 测试（Node.js 内置 test runner）
├── package.json           # Node.js 项目配置
├── .env.example           # 配置模板
├── build-pkg.sh           # 构建 PKG 安装包
├── CLAUDE.md              # Claude Code 项目指令
├── scripts/
│   ├── claude-autovision.sh   # CLI wrapper
│   ├── start-and-enable.sh    # 启动服务 + 安装 CLI
│   ├── restore-and-stop.sh    # 停止服务 + 恢复配置
│   ├── install-service.sh     # 注册 launchd 服务
│   ├── install-cli.sh         # 安装 CLI wrapper
│   ├── restart-service.sh     # 重启服务
│   ├── status.sh              # 查看状态
│   └── uninstall.sh           # 完整卸载
└── macapp/
    ├── AutoVisionProxy.swift  # SwiftUI 原生管理应用
    ├── AutoVisionProxy-1024.png  # 应用图标（测试用）
    └── GenerateIcon.swift     # 图标生成工具
```

用户数据目录：

```
~/Library/Application Support/AutoVisionProxy/
├── .env                      # 运行时配置
├── logs/                     # stdout/stderr 日志
├── data/vision-records.jsonl # 识图记录
└── backups/                  # 恢复备份
```

## 环境变量参考

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `PORT` | `8787` | 代理监听端口 |
| `LOCAL_AUTH_TOKEN` | (空) | Anthropic 代理路径的 auth token（可选） |
| `UPSTREAM_ANTHROPIC_BASE_URL` | (空) | cc-switch 自动填充；真实上游 API URL |
| `UPSTREAM_ANTHROPIC_AUTH_TOKEN` | (空) | cc-switch 自动填充；真实上游 API key |
| `UPSTREAM_MODEL` | (空) | 实际发送给上游的模型名 |
| `CLAUDE_VISIBLE_MODEL` | `claude-sonnet-4-6` | Claude Code 看到的模型名 |
| `NON_VISION_MODELS` | 逗号分隔列表 | 需要图片转文字的模型 |
| `VISION_NATIVE_MODELS` | 逗号分隔列表 | 原样传递图片的模型 |
| `VISION_BASE_URL` | (空) | OpenAI-compatible 视觉端点 |
| `VISION_API_KEY` | (空) | 视觉端点 API key |
| `VISION_MODEL` | (空) | 视觉端点模型名 |
| `VISION_MAX_TOKENS` | `1200` | 视觉模型最大返回 token |
| `VISION_TIMEOUT_MS` | `180000` | 视觉请求超时（毫秒） |
| `HTTPS_PROXY` / `HTTP_PROXY` | (空) | 视觉请求的网络代理 |
| `PROXY_MODE` | `convert` | `convert`（翻译模式）/ `route`（路由模式） |

## 常见问题

### Claude Code 报 "model not found"

确保使用 `claude-autovision` 而非 `claude` 启动。`CLAUDE_VISIBLE_MODEL` 必须是 Claude Code 认可的模型名（如 `claude-sonnet-4-6`）。

### 图片没有被识别

1. 检查 App 状态是否为 Running
2. 在 **日志 / 测试** 页点击 **测试视觉 fallback**，确认返回 `ok: true`
3. 检查 `VISION_BASE_URL` 和 `VISION_API_KEY` 是否正确
4. 查看日志中是否有 `images=1 convert=yes`

### 退出后 Claude Code 无法使用

正常退出 AutoVision 会自动恢复配置。如果异常退出，手动运行：

```bash
./scripts/restore-and-stop.sh
```

### 识图结果不准确

- 尝试更换视觉模型（如 `gpt-4o`、`gpt-4o-mini`）
- 调整 `VISION_MAX_TOKENS`（增大可获得更详细描述）
- 检查视觉服务是否正常响应

## 开发

```bash
# 运行测试
node --test test.js

# 直接启动（开发模式）
node server.js

# 健康检查
curl http://127.0.0.1:8787/health

# 管理界面
open http://127.0.0.1:8787/
```

## 许可证

MIT License
