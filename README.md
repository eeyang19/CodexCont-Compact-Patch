# CodexCont

[English](README.md) · [中文](README_zh.md)

Continue-thinking middleware for Codex / OpenAI Responses-compatible APIs.

This project is a small Starlette proxy that sits between a coding agent and an upstream Responses endpoint. It detects a known reasoning-truncation fingerprint (`usage.output_tokens_details.reasoning_tokens == 518 * n - 2`), silently asks the model to continue thinking, and folds multiple upstream streaming responses into one coherent downstream SSE response.

```text
Coding agent  ->  CodexCont  ->  Codex / Responses API
```

## Patch status

This branch is a conservative patch version of `neteroster/CodexCont`. It keeps the original 518-folding mechanism and adds Codex built-in OpenAI provider compatibility:

- `POST /v1/responses` still uses the original `518 * n - 2` continuation/fold path.
- `POST /v1/responses/compact` is raw pass-through and is never folded.
- `GET /v1/models` is raw pass-through.
- zstd/gzip/br request bodies can be decoded for JSON inspection; if a body cannot be inspected, the request is passed through rather than breaking the Codex session.

This patch is a vibe-coding artifact. Please review it, test it, and use it at your own risk before relying on it in any important workflow.

> **Installing via an AI agent?** Hand it [`INSTALL-GUIDE-AGENT/AGENT.md`](INSTALL-GUIDE-AGENT/AGENT.md) — a step-by-step runbook written for an AI agent to execute on your machine.

## Disclaimer

This project explicitly bypasses the observed OpenAI Codex reasoning-truncation behavior. If your use of this middleware is considered abusive, violates service terms, increases costs unexpectedly, or causes any other adverse consequences, you are solely responsible for those consequences.

This patch inherits the original MIT License and copyright notice from `neteroster/CodexCont`. Keep the original `LICENSE` file and attribution when redistributing modified copies.

## What it does

- Streams reasoning items to the agent live.
- Buffers tentative final output (`message` and `function_call`) until the upstream terminal event reveals whether the round was truncated.
- If the round is truncated, discards the tentative output and opens a continuation round with the prior reasoning replayed.
- If the round finishes cleanly or a safety cap is reached, flushes the final round output and emits one reconstructed terminal response.
- Leaves non-matching traffic as a transparent passthrough.

The default continuation method is a hidden `phase: "commentary"` assistant message (`"Continue thinking..."`). A legacy synthetic tool-pair mode is also available.

## Requirements

- Python `>= 3.12`
- [`uv`](https://docs.astral.sh/uv/) recommended

Runtime dependencies are declared in `pyproject.toml`:

- `httpx`
- `starlette`
- `uvicorn`
- `zstandard`
- `brotli`

## Quick start

```bash
uv sync
cp config.example.toml config.toml
uv run python run.py
```

`run.py` reads the local `config.toml`; start by copying `config.example.toml` and then adjust it as needed.

The example default server listens on `127.0.0.1:8787` and accepts:

- `POST /v1/responses`
- `POST /v1/responses/compact`
- `GET /v1/models`

You can also run with the already-created virtual environment directly:

```bash
# Windows / Git Bash in this workspace
.venv/Scripts/python.exe run.py
```

On Windows, this patch also includes optional hidden-service helpers:

```powershell
.\start_latest_hidden.cmd
.\rollback_service.cmd
```

`start_latest_hidden.cmd` starts this repo's `run.py` in a hidden background process, writes runtime logs under `.codexcont-service/`, and verifies `/v1/responses` plus `/v1/responses/compact`. `rollback_service.cmd` can restart a sibling original `CodexCont` checkout or a path recorded in the service state file. Runtime logs and state are ignored by git.

## Point your client at the proxy

Use the proxy URL instead of the real upstream URL.

For Codex CLI with the built-in OpenAI provider, keep the provider as `openai` and point the built-in provider at this proxy:

```toml
model_provider = "openai"
openai_base_url = "http://127.0.0.1:8787/v1"
```

Do not use a custom `[model_providers.codexcont]` provider if you need Codex remote compact. Codex's remote compact path is tied to the built-in OpenAI provider and sends `POST /responses/compact`; a custom provider can force local compact instead.

The example default configuration (`config.example.toml`, copied to `config.toml`) uses:

```toml
[upstream]
url = "https://chatgpt.com/backend-api/codex/responses"
mode = "header"
```

With `mode = "header"`, a `Responses-API-Base` request header overrides the configured `url`; when the header is absent, requests fall back to the configured Codex URL.

For example, to target a generic Responses-compatible endpoint, send:

```text
Responses-API-Base: https://api.openai.com/v1
```

The middleware resolves endpoint URLs route-by-route. For example, a base URL ending in `/v1` becomes `/v1/responses`, `/v1/responses/compact`, or `/v1/models` depending on the incoming route. This control header is stripped before forwarding upstream.

## Compact pass-through

Codex compact is a different protocol path from ordinary `/responses` completions. Remote compact calls `POST /responses/compact` and may return opaque compaction items such as `compaction_summary` with encrypted state. This proxy therefore treats compact as an absolute hard bypass:

- no continuation;
- no body mutation;
- no `include` rewriting;
- no `encrypted_content` parsing, trimming, or formatting;
- no function-call or transcript reordering.

The proxy's job on compact is only to forward the request and response faithfully.

## Authentication

`config.toml` supports three auth modes. The example default is `passthrough`:

```toml
[auth]
mode = "passthrough"               # passthrough | inject | passthrough_then_inject
access_token = ""                  # sent as Authorization: Bearer <access_token>
chatgpt_account_id = ""            # sent as chatgpt-account-id when non-empty
```

Modes:

- `passthrough`: forward the caller's auth headers only; inject nothing.
- `inject`: override/set auth headers from config.
- `passthrough_then_inject`: keep caller auth when present, otherwise inject from config.

Security guard: if a request supplies `Responses-API-Base`, the middleware will not leak configured credentials to that request-supplied URL. If the current auth mode would inject configured credentials for that request, it is rejected with `400`. To use per-request upstream overrides with credentials, pass the caller's own `Authorization` and use `mode = "passthrough"` or `mode = "passthrough_then_inject"`.

Do not commit secrets. `rt.json` and `free_rt.json` are ignored by `.gitignore`, and tokens in `config.toml` should be handled carefully.

## When continuation is applied

The middleware folds only when all of the following are true:

- `[continue].enabled = true`
- request body is a JSON object
- `stream` is truthy
- reasoning is not explicitly disabled (`"reasoning": false` disables folding)
- when using `method = "tool_pair"`, the request does not declare a real tool with the same name as `[continue].continue_tool_name`

All other requests are proxied unchanged as passthrough streams.

The fold path is limited to ordinary `POST */responses` requests. Compact endpoints, model-list endpoints, and non-POST requests are not folded.

## Continuation logic

For each upstream round:

1. Reasoning item events are forwarded live with rewritten `sequence_number` and `output_index`.
2. Message and function-call events are buffered as tentative output.
3. On the terminal event, the middleware reads `usage.output_tokens_details.reasoning_tokens`.
4. If the token count matches `518 * n - 2`, is within the configured tier window, has encrypted reasoning content, and safety caps allow it, the middleware:
   - drops the buffered tentative output,
   - appends the round's reasoning plus a continuation marker to the next request input,
   - opens another upstream streaming round.
5. Otherwise it flushes the final buffered output and emits a reconstructed terminal event.

The downstream agent sees one response, while metadata includes details about the hidden rounds.

## Response metadata

The final reconstructed response includes proxy metadata such as:

- `metadata.proxy_rounds`: per-round reasoning token counts and detected tier `n`.
- `metadata.proxy_billed_usage`: summed upstream token usage across hidden rounds.
- `metadata.proxy_stopped_reason`: present when a guard or error stops continuation.

Agent-facing `usage` is reconstructed to look like one response: round-1 input/cached tokens, summed reasoning tokens, and the final round's non-reasoning output.

## Tests

The test suite is self-contained and does not require `pytest`:

```bash
uv run python tests/test_middleware.py
# or
.venv/Scripts/python.exe tests/test_middleware.py
```

Current offline coverage includes:

- truncation math
- incremental SSE parsing
- fold/rewrite behavior with captured SSE fixtures
- commentary and tool-pair continuation payloads
- header transparency
- upstream URL resolution
- compact/model route URL resolution
- auth safety guard
- EOF/upstream-error behavior

## Project layout

```text
middleware/
  app.py       # Starlette app and route handler
  codex.py     # truncation math and continuation payload builders
  config.py    # config.toml loader and dataclasses
  creds.py     # upstream header/auth construction
  proxy.py     # fold_stream state machine
  sse.py       # incremental SSE parser/serializer
  store.py     # in-memory ID store for optional stateful repair

tests/
  test_middleware.py
  fixtures/

run.py         # uvicorn entrypoint
config.example.toml # example runtime configuration; copy to config.toml for local use
start_latest_hidden.cmd / rollback_service.cmd # optional Windows helpers
```

## Limitations

- Final answer text is buffered until the terminal round proves it is not truncated, so final-answer first-token latency can be higher than a normal stream.
- Non-streaming requests are currently passed through rather than folded.
- The truncation detector is intentionally specific to the observed `518 * n - 2` fingerprint.
- Optional `repair_followup = "stateful"` uses in-memory process-local state; it is not shared across multiple proxy instances.
- WebSocket transport is not bridged by this patch. Codex may first try WebSocket, receive 405, and fall back to HTTPS/SSE.

## Acknowledgements

This project would not exist without the original work in [`neteroster/CodexCont`](https://github.com/neteroster/CodexCont). This patch keeps the original MIT License, project structure, and core continuation idea.

Thanks to the [LINUX DO](https://linux.do) community discussions. Special thanks to **@shinorochi** and **@dskdkj** for jointly pinning down the truncation mechanism and GPT's thinking model, and to **@shinorochi** for proposing the better approach based on `commentary` input rather than faked tool calls.

Additional thanks to the Codex community testing around remote compact, `responses/compact`, zstd request bodies, and candy-style 518-fold regression cases. The compact route additions in this branch are intended to preserve Codex remote compact rather than replace it.
