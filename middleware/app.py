"""Starlette app: route the agent's Responses request through the fold logic.

Patched for Codex built-in OpenAI provider:
- POST /v1/responses keeps the original 518*n-2 fold logic.
- POST /v1/responses/compact is raw passthrough, never folded.
- GET /v1/models is raw passthrough.
- zstd/gzip/br request bodies are decoded before JSON inspection; if decoding
  or JSON parsing fails, the request is raw-passthrough so Codex remains usable.
"""
from __future__ import annotations

import contextlib
import gzip
import io
import json
import logging
import zlib

import httpx
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse, Response, StreamingResponse
from starlette.routing import Route

try:
    import zstandard as zstd
except Exception:  # pragma: no cover - optional dependency
    zstd = None

try:
    import brotli
except Exception:  # pragma: no cover - optional dependency
    brotli = None

from .codex import (
    build_round_payload,
    declares_continue_tool,
    reasoning_enabled,
    repair_followup_input,
)
from .config import Config
from .creds import build_upstream_headers, would_inject_authorization
from .proxy import fold_stream, open_round
from .store import IdStore

log = logging.getLogger("middleware.app")


_HOP_BY_HOP_RESPONSE_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "content-length",
    # httpx aiter_bytes()/aread() yields decoded bytes. Do not advertise the
    # upstream compression to downstream clients or they may decode twice.
    "content-encoding",
}

_REQUEST_BODY_GENERATED_JSON_HEADERS = {
    "content-encoding",
    "content-length",
}


def _header_base(request: Request) -> str | None:
    """The non-blank Responses-API-Base header value, or None."""
    value = request.headers.get("responses-api-base")
    value = value.strip() if value else ""
    return value or None


def _join_endpoint(base: str, endpoint: str) -> str:
    """Build an endpoint URL from either an OpenAI base URL or a full endpoint.

    Examples:
      https://api.openai.com/v1           + /responses
      https://api.openai.com/v1/responses + /responses/compact
      https://chatgpt.com/backend-api/codex + /responses/compact
    """
    base = base.rstrip("/")
    endpoint = endpoint if endpoint.startswith("/") else "/" + endpoint

    for suffix in ("/responses/compact", "/responses", "/models"):
        if base.endswith(suffix):
            base = base[: -len(suffix)]
            break

    return base + endpoint


def _resolve_upstream_url(
    cfg: Config,
    request: Request,
    endpoint: str = "/responses",
) -> str | None:
    """Target URL for this request.

    - fixed: configured URL is used.
    - header: Responses-API-Base overrides configured URL when present.
    - header_required: Responses-API-Base must be present.
    """
    if cfg.upstream.mode in ("header", "header_required"):
        base = _header_base(request)
        if base:
            return _join_endpoint(base, endpoint)
        if cfg.upstream.mode == "header_required":
            return None

    return _join_endpoint(cfg.upstream.url, endpoint)


def _url_is_from_header(cfg: Config, request: Request) -> bool:
    return cfg.upstream.mode in ("header", "header_required") and _header_base(request) is not None


def _with_query(url: str, request: Request) -> str:
    if not request.url.query:
        return url
    joiner = "&" if "?" in url else "?"
    return f"{url}{joiner}{request.url.query}"


def _copy_response_headers(resp: httpx.Response) -> dict[str, str]:
    return {
        k: v
        for k, v in resp.headers.items()
        if k.lower() not in _HOP_BY_HOP_RESPONSE_HEADERS
    }


def _strip_headers(headers: dict[str, str], names: set[str]) -> dict[str, str]:
    return {k: v for k, v in headers.items() if k.lower() not in names}


def _decode_request_body_for_json(raw: bytes, request: Request) -> bytes:
    """Return a JSON-decodable byte string according to Content-Encoding.

    Codex built-in openai provider may send HTTPS fallback requests with
    Content-Encoding: zstd. The fold logic needs to inspect JSON, but raw
    passthrough should keep the original compressed bytes.
    """
    enc_header = (request.headers.get("content-encoding") or "").strip().lower()
    if not enc_header or enc_header == "identity":
        return raw

    # HTTP encodings are listed in application order. To decode, reverse them.
    encodings = [part.strip() for part in enc_header.split(",") if part.strip()]
    decoded = raw
    for enc in reversed(encodings):
        if enc == "identity":
            continue
        if enc == "gzip":
            decoded = gzip.decompress(decoded)
        elif enc == "deflate":
            decoded = zlib.decompress(decoded)
        elif enc == "br":
            if brotli is None:
                raise RuntimeError("request body is brotli-compressed but package 'brotli' is not installed")
            decoded = brotli.decompress(decoded)
        elif enc == "zstd":
            if zstd is None:
                raise RuntimeError("request body is zstd-compressed but package 'zstandard' is not installed")
            dctx = zstd.ZstdDecompressor()
            with dctx.stream_reader(io.BytesIO(decoded)) as reader:
                decoded = reader.read()
        else:
            raise RuntimeError(f"unsupported request content-encoding: {enc}")
    return decoded


async def _passthrough(
    client: httpx.AsyncClient,
    cfg: Config,
    request: Request,
    raw: bytes,
    url: str,
) -> Response:
    """Pure proxy: forward the raw request and stream the raw response back."""
    headers = build_upstream_headers(request.headers.items(), cfg)
    url = _with_query(url, request)

    method = request.method.upper()
    content = None if method in ("GET", "HEAD") else raw

    upstream_req = client.build_request(
        method,
        url,
        headers=headers,
        content=content,
        timeout=None,
    )
    resp = await client.send(upstream_req, stream=True)

    async def body_iter():
        try:
            async for chunk in resp.aiter_bytes():
                yield chunk
        finally:
            await resp.aclose()

    return StreamingResponse(
        body_iter(),
        status_code=resp.status_code,
        headers=_copy_response_headers(resp),
    )


def _blocked_header_override_without_auth(cfg: Config, request: Request) -> bool:
    """Never leak configured proxy credentials to a caller-supplied upstream base."""
    return _url_is_from_header(cfg, request) and would_inject_authorization(
        cfg,
        agent_has_authorization=request.headers.get("authorization") is not None,
    )


async def _raw_endpoint(request: Request, endpoint: str) -> Response:
    cfg: Config = request.app.state.cfg
    client: httpx.AsyncClient = request.app.state.client

    url = _resolve_upstream_url(cfg, request, endpoint)
    if url is None:
        return JSONResponse(
            {"error": "Responses-API-Base header is required (upstream mode=header_required)"},
            status_code=400,
        )

    if _blocked_header_override_without_auth(cfg, request):
        log.warning("blocked: endpoint=%s Responses-API-Base override without own auth", endpoint)
        return JSONResponse(
            {"error": "When overriding the upstream base (Responses-API-Base), the request must "
                      "provide its own Authorization; the proxy will not send its configured "
                      "credentials to an externally supplied URL."},
            status_code=400,
        )

    raw = await request.body()
    log.info("raw passthrough: method=%s path=%s endpoint=%s url=%s",
             request.method, request.url.path, endpoint, url)
    return await _passthrough(client, cfg, request, raw, url)


async def handle_models(request: Request) -> Response:
    return await _raw_endpoint(request, "/models")


async def handle_compact(request: Request) -> Response:
    # Absolute rule: standalone compact is never folded, never parsed, never
    # rewritten. It may contain opaque encrypted compaction state.
    return await _raw_endpoint(request, "/responses/compact")


async def handle_responses(request: Request) -> Response:
    cfg: Config = request.app.state.cfg
    client: httpx.AsyncClient = request.app.state.client

    # Hard bypass in case someone accidentally adds /v1/responses/compact to
    # cfg.server.listen_paths.
    if request.url.path.endswith("/responses/compact"):
        return await handle_compact(request)

    raw = await request.body()

    url = _resolve_upstream_url(cfg, request, "/responses")
    if url is None:
        return JSONResponse(
            {"error": "Responses-API-Base header is required (upstream mode=header_required)"},
            status_code=400,
        )

    try:
        decoded_raw = _decode_request_body_for_json(raw, request)
        body = json.loads(decoded_raw)
    except Exception as exc:
        # If a newer Codex transport sends an unknown body format, do not brick
        # the session. Passthrough preserves usability, though 518 folding is not
        # possible for that single request because we cannot inspect it.
        log.error(
            "responses body not inspectable; raw passthrough: method=%s path=%s "
            "content_type=%s content_encoding=%s len=%d prefix=%r err=%r",
            request.method,
            request.url.path,
            request.headers.get("content-type"),
            request.headers.get("content-encoding"),
            len(raw),
            raw[:120],
            exc,
        )
        if _blocked_header_override_without_auth(cfg, request):
            return JSONResponse(
                {"error": "When overriding the upstream base (Responses-API-Base), the request must "
                          "provide its own Authorization; the proxy will not send its configured "
                          "credentials to an externally supplied URL."},
                status_code=400,
            )
        return await _passthrough(client, cfg, request, raw, url)

    if not isinstance(body, dict):
        log.warning("responses JSON was not an object; raw passthrough: path=%s", request.url.path)
        return await _passthrough(client, cfg, request, raw, url)

    if _blocked_header_override_without_auth(cfg, request):
        log.warning("blocked: Responses-API-Base override without own auth (model=%s)", body.get("model"))
        return JSONResponse(
            {"error": "When overriding the upstream base (Responses-API-Base), the request must "
                      "provide its own Authorization; the proxy will not send its configured "
                      "credentials to an externally supplied URL."},
            status_code=400,
        )

    # Fold only a streaming, reasoning-enabled request that is not a collision.
    collision = (
        cfg.cont.method == "tool_pair"
        and declares_continue_tool(body, cfg.cont.continue_tool_name)
    )
    should_fold = (
        cfg.cont.enabled
        and bool(body.get("stream"))
        and reasoning_enabled(body)
        and not collision
    )
    if not should_fold:
        why = ("disabled" if not cfg.cont.enabled
               else "non-stream" if not body.get("stream")
               else "non-reasoning" if not reasoning_enabled(body)
               else "declares-continue_thinking")
        log.info("passthrough (%s): model=%s path=%s url=%s encoding=%s",
                 why, body.get("model"), request.url.path, url,
                 request.headers.get("content-encoding"))
        # Important: passthrough sends original raw bytes and original headers.
        return await _passthrough(client, cfg, request, raw, url)

    log.info("fold start: model=%s path=%s url=%s input_items=%d encoding=%s",
             body.get("model"), request.url.path, url, len(body.get("input") or []),
             request.headers.get("content-encoding"))

    if cfg.cont.repair_followup == "stateful" and cfg.cont.method == "tool_pair":
        body = {
            **body,
            "input": repair_followup_input(
                list(body.get("input") or []),
                request.app.state.id_store,
                tool_name=cfg.cont.continue_tool_name,
                output_text=cfg.cont.continue_output_text,
            ),
        }

    headers = build_upstream_headers(request.headers.items(), cfg)
    # We are about to send freshly generated JSON, not the compressed request
    # body we received from Codex. Remove body encoding headers.
    headers = _strip_headers(headers, _REQUEST_BODY_GENERATED_JSON_HEADERS)

    payload = build_round_payload(
        body,
        input_items=list(body.get("input") or []),
        force_include_encrypted=cfg.stream.force_include_encrypted,
        drop_previous_response_id=False,
    )

    resp = await open_round(client, url, payload, headers)
    if resp.status_code >= 400:
        err = await resp.aread()
        response_headers = _copy_response_headers(resp)
        await resp.aclose()
        return Response(err, status_code=resp.status_code, headers=response_headers)

    return StreamingResponse(
        fold_stream(client, cfg, body, headers, resp, request.app.state.id_store, url=url),
        media_type="text/event-stream",
    )


def _make_client() -> httpx.AsyncClient:
    """Client that does not invent its own User-Agent or Accept."""
    client = httpx.AsyncClient(timeout=None)
    for header in ("user-agent", "accept"):
        if header in client.headers:
            del client.headers[header]
    return client


def create_app(cfg: Config) -> Starlette:
    @contextlib.asynccontextmanager
    async def lifespan(app: Starlette):
        app.state.cfg = cfg
        app.state.client = _make_client()
        app.state.id_store = IdStore()
        try:
            yield
        finally:
            await app.state.client.aclose()

    routes = [
        Route(path, handle_responses, methods=["POST"])
        for path in cfg.server.listen_paths
    ]

    routes.extend([
        Route("/v1/models", handle_models, methods=["GET"]),
        Route("/v1/responses/compact", handle_compact, methods=["POST"]),
        # Extra aliases are harmless and make the proxy usable when Codex is
        # pointed at /backend-api/codex locally.
        Route("/backend-api/codex/responses/compact", handle_compact, methods=["POST"]),
        Route("/backend-api/codex/models", handle_models, methods=["GET"]),
    ])

    return Starlette(routes=routes, lifespan=lifespan)
