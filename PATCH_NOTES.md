# CodexCont Compatibility Patch Notes

This branch is a patch version of [`neteroster/CodexCont`](https://github.com/neteroster/CodexCont).

## Release statement

This is a vibe-coding artifact. It has been tested against the workflows described below, but it should still be reviewed before use in important or expensive Codex sessions.

## Principle

The original CodexCont behavior is preserved for ordinary Responses requests:

- `POST /v1/responses` may enter the `518 * n - 2` continuation/fold state machine.
- Folded continuation rounds replay encrypted reasoning content and hide intermediate tentative output.

This patch adds Codex built-in OpenAI provider compatibility by treating Codex protocol endpoints as base-url proxy routes:

- `POST /v1/responses/compact` is raw pass-through and is never folded.
- `GET /v1/models` is raw pass-through.
- compressed Codex request bodies such as `Content-Encoding: zstd` can be decoded for JSON inspection.
- decoded upstream response bodies are not forwarded with a stale `content-encoding` header.

Remote compact is intentionally not reimplemented. The proxy only preserves it by faithfully passing `/responses/compact` requests and responses through.

## Codex configuration

For Codex remote compact, keep the built-in OpenAI provider:

```toml
model_provider = "openai"
openai_base_url = "http://127.0.0.1:8787/v1"
```

Do not switch to a custom `[model_providers.codexcont]` provider when remote compact is required, because that can force Codex into local compact behavior.

## Validation performed locally

- offline middleware tests pass;
- `codex debug models` reaches the proxy and returns models;
- ordinary Codex HTTPS fallback calls hit `POST /v1/responses`;
- `/responses/compact` returns a `response.compaction` object with `compaction_summary` and `encrypted_content`;
- a 5-run xhigh candy eval completed with 100% accuracy while exercising high-tier 518 folds.

## Attribution

This patch inherits the MIT License and copyright notice from `neteroster/CodexCont`.

Thanks to:

- the original `neteroster/CodexCont` project;
- the LINUX DO community discussions;
- @shinorochi and @dskdkj for clarifying the truncation mechanism and thinking-model behavior;
- @shinorochi for the commentary-based continuation approach;
- the Codex community testing around remote compact, `responses/compact`, zstd request bodies, and candy-style 518-fold regression cases.

