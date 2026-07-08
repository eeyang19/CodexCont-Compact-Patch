# CodexCont

用于 Codex / OpenAI Responses 兼容 API 的“继续思考”中间件。

本项目是一个轻量 Starlette 代理，部署在编码代理和上游 Responses 接口之间。它会检测一种已知的推理截断指纹：`usage.output_tokens_details.reasoning_tokens == 518 * n - 2`。检测到后，中间件会在后台让模型继续思考，并把多轮上游流式响应折叠成一个连贯的下游 SSE 响应。

```text
编码代理  ->  CodexCont  ->  Codex / Responses API
```

## 补丁状态

这个分支是 `neteroster/CodexCont` 的保守补丁版。它保留原有的 518 折叠机制，并补上 Codex 内置 OpenAI provider 的兼容能力：

- `POST /v1/responses` 仍然走原有的 `518 * n - 2` 续写折叠逻辑。
- `POST /v1/responses/compact` 原样透传，绝不折叠。
- `GET /v1/models` 原样透传。
- 可以在 JSON 检查前解码 zstd/gzip/br 请求体；如果请求体无法检查，会改为原样透传，避免直接破坏 Codex 会话。

这个补丁是 vibe coding 产物。请在重要工作流中使用前自行审查、测试，并承担相应风险。

> **用 AI Agent 安装？** 把 [`INSTALL-GUIDE-AGENT/AGENT.md`](INSTALL-GUIDE-AGENT/AGENT.md) 交给你的 Agent —— 这是一份专为 AI Agent 在你机器上逐步执行而写的安装手册。

## 免责声明

本项目是对已观察到的 OpenAI Codex 推理截断机制的明确绕过。若使用本中间件的行为被视为滥用、违反服务条款、导致费用异常增加，或造成其他不良后果，均由使用者自行承担责任。

本补丁继承 `neteroster/CodexCont` 的原 MIT License 和版权声明。重新分发修改版时，请保留原始 `LICENSE` 文件和署名。

## 功能概览

- 实时向下游转发 reasoning 项，保留“正在思考”的体验。
- 在上游 terminal event 出现前，缓存暂定的最终输出（`message` 和 `function_call`）。
- 如果本轮被判定为截断，丢弃暂定输出，并携带已产生的 reasoning 打开下一轮续写请求。
- 如果本轮自然完成或触发安全上限，冲刷最终一轮的输出，并发出一个重构后的 terminal response。
- 对不符合条件的请求透明透传。

默认续写方式是隐藏的 `phase: "commentary"` assistant 消息（`"Continue thinking..."`）。也支持旧版的合成工具调用对（`tool_pair`）模式。

## 环境要求

- Python `>= 3.12`
- 推荐使用 [`uv`](https://docs.astral.sh/uv/)

运行依赖在 `pyproject.toml` 中声明：

- `httpx`
- `starlette`
- `uvicorn`
- `zstandard`
- `brotli`

## 快速开始

```bash
uv sync
cp config.example.toml config.toml
uv run python run.py
```

`run.py` 会读取本地 `config.toml`；请先从 `config.example.toml` 复制一份，再按需调整。

示例默认服务监听 `127.0.0.1:8787`，接受：

- `POST /v1/responses`
- `POST /v1/responses/compact`
- `GET /v1/models`

也可以直接使用当前虚拟环境运行：

```bash
# Windows / 本工作区 Git Bash
.venv/Scripts/python.exe run.py
```

在 Windows 上，本补丁还提供可选的隐藏后台服务脚本：

```powershell
.\start_latest_hidden.cmd
.\rollback_service.cmd
```

`start_latest_hidden.cmd` 会以隐藏后台进程启动本仓库的 `run.py`，把运行日志写到 `.codexcont-service/`，并验证 `/v1/responses` 和 `/v1/responses/compact`。`rollback_service.cmd` 可以重启相邻目录里的原版 `CodexCont`，或使用服务状态文件里记录的回退路径。运行日志和状态文件已被 git 忽略。

## 将客户端指向代理

把原本的上游接口地址替换为本代理地址即可。

如果是 Codex CLI 的内置 OpenAI provider，请保持 provider 为 `openai`，只把内置 provider 的 base URL 指向本代理：

```toml
model_provider = "openai"
openai_base_url = "http://127.0.0.1:8787/v1"
```

如果你需要 Codex remote compact，不要使用自定义 `[model_providers.codexcont]` provider。Codex remote compact 绑定内置 OpenAI provider，会发送 `POST /responses/compact`；自定义 provider 可能让 Codex 走 local compact。

示例默认配置（`config.example.toml`，复制为 `config.toml` 后使用）为：

```toml
[upstream]
url = "https://chatgpt.com/backend-api/codex/responses"
mode = "header"
```

当 `mode = "header"` 时，请求头 `Responses-API-Base` 会覆盖配置中的 `url`；如果没有该请求头，则回退到配置的 Codex URL。

例如，要指向通用 Responses 兼容端点，可以发送：

```text
Responses-API-Base: https://api.openai.com/v1
```

中间件会按路由解析上游 endpoint。例如，传入的 base URL 以 `/v1` 结尾时，会根据请求路由分别拼成 `/v1/responses`、`/v1/responses/compact` 或 `/v1/models`。该控制头不会被继续转发到上游。

## Compact 透传

Codex compact 和普通 `/responses` completion 是不同协议路径。Remote compact 会调用 `POST /responses/compact`，并且可能返回带有 encrypted state 的 `compaction_summary` 等 opaque compaction item。因此本代理对 compact 使用绝对 hard bypass：

- 不续写；
- 不改请求体；
- 不重写 `include`；
- 不解析、不裁剪、不格式化 `encrypted_content`；
- 不重排 function-call 或 transcript。

Compact 路径上，代理只负责忠实转发请求和响应。

## 鉴权

`config.toml` 支持三种鉴权模式。示例默认值是 `passthrough`：

```toml
[auth]
mode = "passthrough"               # passthrough | inject | passthrough_then_inject
access_token = ""                  # 作为 Authorization: Bearer <access_token> 发送
chatgpt_account_id = ""            # 非空时作为 chatgpt-account-id 发送
```

模式说明：

- `passthrough`：只转发调用方提供的鉴权头，不注入配置中的凭据。
- `inject`：使用配置中的凭据设置/覆盖鉴权头。
- `passthrough_then_inject`：调用方已有鉴权头则保留；没有时才用配置中的凭据补上。

安全保护：如果请求使用 `Responses-API-Base` 指定了上游地址，中间件不会把配置中的凭据泄露到这个由请求方指定的 URL。如果当前鉴权模式会为该请求注入配置中的凭据，请求会被 `400` 拒绝。若要对每个请求动态指定上游并使用凭据，请让调用方自己携带 `Authorization`，并使用 `mode = "passthrough"` 或 `mode = "passthrough_then_inject"`。

不要提交密钥。`.gitignore` 已忽略 `rt.json` 和 `free_rt.json`；如果把 token 写入 `config.toml`，也请谨慎管理。

## 什么时候会执行续写折叠

只有同时满足以下条件时，中间件才会执行折叠逻辑：

- `[continue].enabled = true`
- 请求体是 JSON 对象
- `stream` 为真
- reasoning 没有被显式禁用（`"reasoning": false` 会关闭折叠）
- 使用 `method = "tool_pair"` 时，请求没有声明与 `[continue].continue_tool_name` 同名的真实工具

其他请求会作为普通流式请求透明透传。

折叠逻辑只应用于普通 `POST */responses` 请求。Compact endpoint、模型列表 endpoint 和非 POST 请求都不会折叠。

## 续写逻辑

每个上游 round 的处理流程：

1. reasoning 相关事件实时转发，并重写 `sequence_number` 和 `output_index`。
2. message 和 function-call 事件作为暂定输出缓存起来。
3. 收到 terminal event 后读取 `usage.output_tokens_details.reasoning_tokens`。
4. 如果 token 数匹配 `518 * n - 2`，位于配置的 tier 窗口内，存在 encrypted reasoning content，且安全上限允许，则中间件会：
   - 丢弃本轮暂定输出；
   - 把本轮 reasoning 和续写标记追加到下一轮请求 input；
   - 打开新的上游流式 round。
5. 否则，冲刷最终缓存的输出，并发出重构后的 terminal event。

下游编码代理只会看到一个 response；隐藏轮次的细节会写入最终响应的 metadata。

## 响应 metadata

最终重构响应会包含代理相关 metadata，例如：

- `metadata.proxy_rounds`：每轮 reasoning token 数和检测出的 tier `n`。
- `metadata.proxy_billed_usage`：隐藏上游轮次的真实累计 token 用量。
- `metadata.proxy_stopped_reason`：当续写因上限或错误停止时出现。

下游可见的 `usage` 会被重构得像单个 response：输入/缓存 token 取第一轮，reasoning token 累加，最终一轮的非 reasoning 输出计入 output。

## 测试

测试套件是自包含的，不依赖 `pytest`：

```bash
uv run python tests/test_middleware.py
# 或
.venv/Scripts/python.exe tests/test_middleware.py
```

当前离线测试覆盖：

- 截断数学判断
- 增量 SSE 解析
- 基于抓包 fixture 的折叠/重写行为
- commentary 和 tool-pair 两种续写 payload
- header 透明转发
- 上游 URL 解析
- compact/model 路由 URL 解析
- 鉴权安全保护
- EOF / 上游错误处理

## 项目结构

```text
middleware/
  app.py       # Starlette 应用和路由处理
  codex.py     # 截断数学和续写 payload 构造
  config.py    # config.toml 加载和 dataclass 配置
  creds.py     # 上游 header / auth 构造
  proxy.py     # fold_stream 状态机
  sse.py       # 增量 SSE 解析和序列化
  store.py     # 可选 stateful repair 使用的内存 ID 存储

tests/
  test_middleware.py
  fixtures/

run.py         # uvicorn 入口
config.example.toml # 示例运行配置；复制为 config.toml 后本地使用
start_latest_hidden.cmd / rollback_service.cmd # 可选 Windows 后台启动/回退脚本
```

## 限制

- 最终答案文本会被缓存到 terminal round 证明未截断之后才发出，因此最终答案首 token 延迟可能高于普通流式请求。
- 非流式请求当前会透传，不进行折叠。
- 截断检测器是针对已观察到的 `518 * n - 2` 指纹设计的。
- 可选的 `repair_followup = "stateful"` 使用进程内内存状态；多代理实例之间不会共享。
- 本补丁没有实现 WebSocket bridge。Codex 可能先尝试 WebSocket，收到 405 后回落到 HTTPS/SSE。

## 致谢

感谢 [`neteroster/CodexCont`](https://github.com/neteroster/CodexCont) 的原始工作。本补丁保留原 MIT License、项目结构和核心续写思路。

感谢 [LINUX DO](https://linux.do) 社区的相关讨论。特别感谢 LINUX DO 社区的 @shinorochi 和 @dskdkj 一同明确截断机制和 GPT 的思考模型，感谢 @shinorochi 提出的基于 commentary 输入而非工具调用伪造的更好方案。

也感谢 Codex 社区围绕 remote compact、`responses/compact`、zstd 请求体和 candy 风格 518 回归测试的验证讨论。本分支里的 compact 路由补丁目标是保真 Codex remote compact，而不是替代它。
