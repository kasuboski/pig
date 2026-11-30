# pig_proxy

An OpenRouter-style LLM proxy for the [`pig`](https://github.com/kasuboski/pig) agent
ecosystem. `pig_proxy` sits between your agents and an OpenAI-compatible upstream
(OpenAI, a local Ollama server, or the ChatGPT/Codex backend), and:

- Strips client-supplied credentials and injects the upstream key you configured
  (security perimeter — callers never see or send real API keys).
- Pipes Server-Sent Events (SSE) streaming responses through in real time,
  buffering only enough to track token usage across chunk boundaries.
- Retries transient upstream failures (429/500/502/503/504 and network errors)
  with exponential backoff, jitter, and `Retry-After` support.
- Routes exact API/model pairs to one configured upstream target and fails
  closed for unknown models, API mismatches, and ambiguous default targets.
- Emits `:telemetry` events for every request and exposes a Prometheus
  `/metrics` endpoint with per-model request, latency, token, and cost metrics
  (cost is computed from a live [models.dev](https://models.dev) catalog).

## Installation

Build or run the proxy directly from this repository's flake:

```sh
nix build github:kasuboski/pig#pig-proxy
nix run github:kasuboski/pig#pig-proxy
```

For development, `pig_proxy` can also be built and run from within this
monorepo. From the repo root:

```sh
mise install
cd packages/pig_proxy
gleam deps download
```

To use it as a library dependency in another Gleam project instead of running
it standalone:

```sh
gleam add pig_proxy
```

## Quick start (standalone server)

The simplest setup proxies to a local Ollama server with no real credentials:

```sh
cd packages/pig_proxy
gleam run
```

This starts the server on `127.0.0.1:8080` (default) forwarding to
`http://localhost:11434/v1` with an `ollama` placeholder key — no configuration
needed for local development.

Point it at a real OpenAI-compatible provider instead:

```sh
export OPENAI_COMPAT_BASE_URL="https://api.openai.com/v1"
export OPENAI_COMPAT_API_KEY="sk-..."
export PIG_PROXY_BIND=127.0.0.1
export PIG_PROXY_PORT=8080
gleam run
```

Then send requests to the proxy exactly as you would to the upstream:

```sh
curl http://localhost:8080/v1/chat/completions \
  -H "content-type: application/json" \
  -d '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"hi"}]}'
```

Any `authorization`/`api-key` header the client sends is discarded — the proxy
always injects its own configured credential upstream.

## Configuration

`pig_proxy.main()` builds its config from environment variables
(`pig_proxy/config.from_env`):

| Variable | Default | Purpose |
|---|---|---|
| `PIG_PROXY_BIND` | `127.0.0.1` | Address the proxy listens on. |
| `PIG_PROXY_PORT` | `8080` | Port the proxy listens on. |
| `OPENAI_COMPAT_BASE_URL` | `http://localhost:11434/v1` | Upstream base URL, including `/v1`. |
| `OPENAI_COMPAT_API_KEY` | `ollama` | Key injected as `Authorization: Bearer <key>` on every forwarded request (ignored when the target is Codex OAuth). |
| `OPENAI_COMPAT_CODEX` | unset | When truthy, marks the default target as ChatGPT/Codex OAuth; its live token is resolved from the credential vault. |
| `OPENAI_COMPAT_CODEX_TOKEN` | unset | Static Codex JWT that seeds the credential vault at startup; also marks the default target as Codex OAuth. |
| `PIG_PROXY_MODELS_DEV_URL` | `https://models.dev/api.json` | Catalog used to compute per-request USD cost in `/metrics`. |
| `PIG_PROXY_MODELS_REFRESH_MS` | `3600000` (1h) | How often the models.dev catalog is refreshed. |

`gleam run` from `packages/pig_proxy` calls `pig_proxy.main()`, which loads this
config, starts the metrics aggregator and model catalog refresher, and starts
the mist HTTP server.

### Endpoints

| Method | Path | Purpose |
|---|---|---|
| `POST` | `/v1/chat/completions` | Proxied to upstream, streaming or sync depending on `"stream"` in the body. |
| `POST` | `/v1/responses` | Proxied to upstream's Responses API (also the Codex Responses route). |
| `GET` | `/v1/models` | OpenAI-compatible model discovery from explicitly configured strict routes. |
| `GET` | `/health` | Liveness probe — always `200 {"status":"ok"}`. |
| `GET` | `/metrics` | Prometheus text exposition of request/latency/token/cost metrics. |

### Model Discovery

`GET /v1/models` returns `{"object":"list","data":[...]}`. Each entry has
`id`, `object: "model"`, `created: 0` (timestamp unknown), and `owned_by`
(the configured provider, or `pig_proxy` when unknown). Model IDs are
unique and keep their first routable occurrence in configuration order;
that occurrence also supplies the provider ownership.

Only strict routes supported by the server and their target are advertised.
Default-target mode returns an empty list because it has no explicit finite
model inventory. Discovery never calls upstreams, reads credentials, or uses
the models.dev pricing catalog, and does not establish subscription entitlement.
Clients still need to select the correct API for each model.

```sh
curl http://127.0.0.1:8080/v1/models
```

## Codex / ChatGPT OAuth

The Responses route (`/v1/responses`) doubles as the route for OpenAI's Codex
subscription backend (`chatgpt.com/backend-api/codex/responses`), which
authenticates with a ChatGPT OAuth JWT rather than a platform API key.

`pig_proxy` can obtain and refresh Codex credentials itself through OpenAI's
OAuth endpoints — no external CLI required.

### Logging in

From the repository root:

```sh
mise run codex-login
```

(or, from inside the package: `cd packages/pig_proxy && gleam run -m pig_proxy/codex_login` — `gleam` needs the package's `gleam.toml`, so it must be run from `packages/pig_proxy`, not the repo root).

The standard flow prints a short device code. Open
`https://auth.openai.com/codex/device` in **any** browser, enter the code, and
`pig_proxy` polls for completion. It works unchanged on local machines,
remote servers, and headless hosts: no localhost callback, SSH tunnel, or
pasted redirect URL is needed. On completion it exchanges the authorization
code for tokens, extracts the `chatgpt_account_id` from the JWT, and persists
the credential pair to `~/.pig/codex_auth.json` (override the path with
`PIG_CODEX_AUTH_PATH`).

#### Optional browser callback

For local one-click login, use the same browser callback flow offered by the
Codex CLI and pi:

```sh
PIG_CODEX_LOGIN_BROWSER=1 mise run codex-login
```

This opens a callback server on `127.0.0.1:1455` and waits for the browser
redirect. It is only suitable when the browser can reach that local address;
use the standard device-code flow everywhere else.

### Starting the proxy

```sh
export OPENAI_COMPAT_BASE_URL="https://chatgpt.com/backend-api/codex"
gleam run
```

On startup `pig_proxy.main()` loads `~/.pig/codex_auth.json`, seeds the
credential vault with the stored access token, and starts a background refresh
actor (`pig_proxy/codex_refresh`) that checks expiry every 60 seconds and
proactively refreshes the access token 5 minutes before it expires. Refreshed
tokens are pushed into the vault (so in-flight requests pick them up
immediately via `vault.rotate_token`) and written back to disk.

### How it works

| Module | Responsibility |
|---|---|
| `pig_protocol/oauth/codex` | Pure PKCE/URL/token-building logic (no HTTP). |
| `pig_proxy/codex_credentials` | Disk persistence (`~/.pig/codex_auth.json`). |
| `pig_proxy/codex_login` | Interactive login: default device-code flow for local, remote, and headless hosts; optional local browser callback; token exchange and JWT account-id extraction. |
| `pig_proxy/codex_refresh` | Background actor: periodic expiry check, refresh, vault rotation, disk save. |
| `pig_proxy/vault` | In-memory credential store; `rotate_token` updates without restart. |
| `pig_proxy/proxy` | Header injection: uses `chatgpt-account-id` + `OpenAI-Beta` headers when `codex_token` is present. |
| `pig_proxy/server` | `apply_live_credential` overlays vault credentials onto each outgoing request. |

### Environment variable fallback

If you already have a Codex JWT (e.g. from `codex login`), you can still pass
it via environment variables instead of running the login flow. Setting
`OPENAI_COMPAT_CODEX_TOKEN` marks the default target as Codex OAuth and seeds
the credential vault with the JWT (no refresh, since a static token carries no
refresh token):

```sh
export OPENAI_COMPAT_BASE_URL="https://chatgpt.com/backend-api/codex"
export OPENAI_COMPAT_CODEX_TOKEN="<your JWT>"
gleam run
```

To use persisted credentials obtained via `pig_proxy/codex_login` instead, just
declare the target as Codex without a token:

```sh
export OPENAI_COMPAT_BASE_URL="https://chatgpt.com/backend-api/codex"
export OPENAI_COMPAT_CODEX=true
gleam run
```

Treat the JWT like a password — anyone holding it can act as your ChatGPT
account. Never commit it or log it.

## Nix package and NixOS service

### Standalone package

The flake exposes the proxy package and both executable entry points:

```sh
nix build github:kasuboski/pig#pig-proxy
nix run github:kasuboski/pig#pig-proxy
nix run github:kasuboski/pig#pig-proxy-login
```

The login executable defaults to the NixOS service credential path,
`/var/lib/pig-proxy/codex_auth.json`. For a standalone per-user installation,
select a writable path explicitly:

```sh
PIG_CODEX_AUTH_PATH="$HOME/.pig/codex_auth.json" \
  nix run github:kasuboski/pig#pig-proxy-login
```

### NixOS module

Import the flake module and enable the service:

```nix
{
  inputs.pig.url = "github:kasuboski/pig";

  outputs = { nixpkgs, pig, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        pig.nixosModules.pig-proxy
        {
          services.pig-proxy = {
            enable = true;
            codex = true;
            upstreamBaseUrl = "https://chatgpt.com/backend-api/codex";
          };
        }
      ];
    };
  };
}
```

The module runs as the `pig-proxy` system user and stores rotating Codex
credentials at `<stateDirectory>/codex_auth.json`. With the default
`stateDirectory`, this is `/var/lib/pig-proxy/codex_auth.json`. After activating
the service, log in with the packaged device-code flow:

```sh
sudo systemctl stop pig-proxy
sudo -u pig-proxy pig-proxy-login
sudo systemctl start pig-proxy
```

The login helper installed by the module follows its configured
`stateDirectory`, so no environment variable is needed even when it is
customized. Outside the NixOS service, the package-level executable defaults to
`/var/lib/pig-proxy/codex_auth.json`; override `PIG_CODEX_AUTH_PATH` when a
per-user path is preferred.

Static API keys must be supplied through a runtime environment file rather
than a Nix string, which would expose the secret in the Nix store:

```nix
services.pig-proxy.environmentFile = "/run/secrets/pig-proxy.env";
```

The file uses systemd environment syntax, for example
`OPENAI_COMPAT_API_KEY=sk-...`. It can be provisioned by sops-nix, agenix, or
another secret manager.

Common module options:

| Option | Default | Purpose |
|---|---|---|
| `services.pig-proxy.stateDirectory` | `/var/lib/pig-proxy` | Persistent credentials and service state. |
| `services.pig-proxy.bind` | `127.0.0.1` | Listening address. |
| `services.pig-proxy.port` | `8080` | Listening port. |
| `services.pig-proxy.upstreamBaseUrl` | `http://localhost:11434/v1` | OpenAI-compatible upstream URL. |
| `services.pig-proxy.provider` | `null` | Optional models.dev provider key for cost metrics. |
| `services.pig-proxy.codex` | `false` | Enable persisted ChatGPT/Codex OAuth credentials. |
| `services.pig-proxy.retriesPerTarget` | `1` | Additional attempts to the selected upstream target. |
| `services.pig-proxy.modelsDevUrl` | `https://models.dev/api.json` | Model and pricing catalog URL. |
| `services.pig-proxy.modelsRefreshMs` | `3600000` | Catalog refresh interval in milliseconds. |
| `services.pig-proxy.environmentFile` | `null` | Runtime secrets file outside the Nix store. |
| `services.pig-proxy.openFirewall` | `false` | Open the configured TCP port. |

`stateDirectory` accepts any absolute path. The module creates it with mode
`0700`, grants the hardened service write access, and uses it for credentials,
the service user's home, and the packaged login command. It can point directly
at persistent storage:

```nix
services.pig-proxy.stateDirectory = "/persist/pig-proxy";
```

Alternatively, an impermanence configuration can consume the default path as
the single value to persist:

```nix
environment.persistence."/persist".directories = [
  {
    directory = config.services.pig-proxy.stateDirectory;
    user = "pig-proxy";
    group = "pig-proxy";
    mode = "0700";
  }
];
```

## Programmatic configuration

For multiple upstreams, exact model routing, or API-specific targets, build
`ProxyConfig` directly instead of using `from_env`, then hand it to
`runtime.start` (which brings up the supervisor tree and returns the
`ServerState`) and `server.start`:

```gleam
import gleam/erlang/process
import pig_otel
import pig_proxy/config
import pig_proxy/runtime
import pig_proxy/server

pub fn main() {
  let openai =
    config.openai_target("openai", "https://api.openai.com/v1", "sk-...")

  let codex =
    config.codex_target("codex", "https://chatgpt.com/backend-api/codex")

  let cfg =
    config.new([openai, codex])
    |> config.with_routes([
      config.model_route(pig_otel.ChatCompletions, "gpt-4o", "openai"),
      config.model_route(pig_otel.Responses, "o3", "codex"),
    ])
    |> config.with_port(8080)
    |> config.with_retries_per_target(1)

  let state = runtime.start(cfg)
  server.start(state)
  process.sleep_forever()
}
```

`config.with_routes` installs exact API/model-to-target routes. Every strict
route must reference an existing target that supports that API, and an empty
route table is invalid. Configurations without explicit routes accept requests
only when exactly one target is configured. Retries may repeat attempts to the
selected target; the proxy does not advertise cross-provider fallback.

## Responses prompt-cache compatibility

Pi may send `prompt_cache_options: {"mode":"explicit"}` during compaction,
even when ordinary requests omit it. Some Responses backends reject this
parameter. Pig applies a target-specific policy **after selecting the upstream,
on every physical attempt**, for both buffered and streaming Responses requests:

- API-key targets preserve the parameter by default.
- Codex OAuth targets omit it by default, including targets converted with
  `config.with_codex`. This default follows direct ChatGPT sign-in behavior;
  it is not a claim that every custom Codex backend rejects the parameter.
- Explicit target defaults and exact-model overrides take precedence over
  these authentication-based defaults. Model names are matched exactly, not
  by prefix or provider-wide heuristics.

```gleam
import pig_proxy/compatibility
import pig_proxy/config

let upstream =
  config.openai_target("gateway", "https://your-gateway/v1", "your-key")
  |> config.with_model_prompt_cache_options(
    "verified-incompatible-model",
    compatibility.Omit,
  )

// For a custom Codex backend verified to support the option:
let custom_codex =
  config.codex_target("custom-codex", "https://your-backend/v1")
  |> config.with_prompt_cache_options(compatibility.Preserve)
```

These builders configure `UpstreamTarget` values programmatically; they do not
change Pi's model registry or infer capabilities from model names. Only the
**top-level** `prompt_cache_options` field is removed. Cache keys, retention,
and nested fields are retained; Chat Completions requests are untouched.
Requests needing no removal remain byte-for-byte unchanged. Execution retries
and fallback always start from the original body, so an omission for one target
cannot leak into a subsequent supporting target. An upstream 400 is forwarded,
not automatically retried with different parameters.

**Limitation:** omitting the unsupported option restores the backend's default
caching behavior. It cannot enforce Pi's request to suppress cache writes on a
backend that does not implement explicit prompt-cache mode. Configure exceptions
only for routes whose incompatibility has been verified.

Verification commands:

```sh
# Real loopback HTTP; buffered/streaming rejection, omission, preservation.
mise run test-integration-prompt-cache

# Opt-in real inference; requires uv, defaults to http://llms/v1.
# Uses gpt-6-luna, low reasoning, and records/asserts effective wire bodies
# in memory. Override UPSTREAM_BASE_URL / UPSTREAM_API_KEY if needed.
mise run test-live-prompt-cache
```

The live service currently requires `stream:true`; the live probe verifies
streaming completion and the loopback suite verifies both request paths.
Neither test claims to exercise Pi's automatic token-threshold trigger. See the
[verification record](../../knowledge/PROMPT_CACHE_COMPATIBILITY_VALIDATION.md)
for observed live output, regression coverage, and limits.

## OpenTelemetry

Both POST inference routes have server, logical GenAI, and physical HTTP attempt
spans in buffered and streaming mode. Metadata-only is the default. Opt eligible
proxy requests into bounded structured capture by supplying the shared policy to
`config.with_tracing`:

```gleam
import pig_otel
import pig_otel/content/options

let cfg =
  config.new(targets)
  |> config.with_tracing(pig_otel.Conversation(options.defaults()))
```

`pig.with_tracing` accepts the same policy and uses the same private
`pig_otel_content_ffi` decoder/redactor/limiting boundary for normalized protocol
input/output. The proxy uses that module for observed upstream JSON/SSE. This
removes duplicated projection logic and fixtures, not OTP lifecycle ownership:
Pig owns run/inference/tool spans, while the proxy owns server/logical/attempt
spans and stream workers. Capture is not raw-body recording and does not alter
upstream/downstream payloads or translate Responses requests to Chat Completions.
See the [conversation capture guide](../../knowledge/OPENTELEMETRY_CONTENT_CAPTURE.md)
for projection, limits, synchronous capture overhead, and privacy requirements.
The embedded library does not start an SDK/exporter. The host must configure the official composite
Trace Context/Baggage propagator and disable overlapping HTTP auto-instrumentation
for proxy-owned sends. Baggage is stripped; duplicate propagation headers are
scrubbed before explicit-context injection.

`config.with_tracing(cfg, pig_otel.Disabled)` creates no Pig spans or tracer lookup,
but preserves sanitized explicit-parent propagation. Since there is only one
tracing-policy builder, the last call replaces the previous policy.
Health/metrics/unmatched routes and pre-handler HTTP rejection are not traced.
Body-read rejection on the
two inference routes is traced.

Temporary supervised owners hold stream spans across request retirement. The
physical attempt ends on upstream terminal, the logical span ends after incremental
metadata finalization, and the server span ends on downstream application terminal.
Buffered server completion is response construction. Streaming server completion
excludes Mist's private terminating-chunk write; neither claims wire-delivered
completion. Stop HTTP ingress, call `pig_proxy/runtime.stop(state)` for states
returned by `runtime.start`, then flush/stop the host SDK. This acknowledges
supervised cancellation cleanup, not successful completion or physical connection
drain. Manually assembled states with `supervisor: None` remain host-managed.
Owner hard kill/VM death cannot guarantee span delivery.

Metric emitters explicitly carry each runtime's trusted identity policy and named
catalog snapshot, independently of tracing, with unknown sentinels for untrusted
labels. Rich typed audit events retain their original facts.

The [local host runbook](../pig_otel/examples/local_validation/README.md) needs no
model credentials. See the [validation runbook](../../knowledge/OPENTELEMETRY_VALIDATION.md)
for official SDK recording, actual OTLP delivery, and the narrowly accepted
third-party Mist/Gramps warning policy.

## Observability

Every request emits typed `:telemetry` events (`pig_proxy/telemetry`):
`RequestStart`, `RequestStop`, `RequestError`, `StreamChunk`,
`CircuitStateChange`. The background metrics aggregator
(`pig_proxy/metrics`) attaches as a handler and exposes P50/P95/P99 latency,
request/error counts, bytes streamed, and token counts per model at
`/metrics`, in Prometheus text format:

```text
pig_proxy_requests_total{model="gpt-4o-mini"} 42
pig_proxy_latency_p95_ms{model="gpt-4o-mini"} 812
pig_proxy_cost_usd{model="gpt-4o-mini"} 0.003120
```

Cost is computed from live pricing pulled from models.dev
(`pig_proxy/model_catalog`), refreshed on the interval configured by
`PIG_PROXY_MODELS_REFRESH_MS` (one hour by default). The actor fetches once
immediately at startup. Successful fetches continue at that configured
interval; failed fetches retain the last-good catalog and retry with equal
jitter in `[half the exponential delay, the full delay]`: nominal caps grow
from 5s, 10s, 20s, and so on up to the configured interval. Runtime randomness
is used for each attempt so separate deployments do not share deterministic
retry timings. For HTTP 429/503 responses, a valid `Retry-After` delta-seconds
or HTTP-date is a minimum delay and can exceed the normal interval/backoff cap.
Any successful refresh resets the failure sequence.

## Development

From this package directory:

```sh
gleam test
gleam build --warnings-as-errors
```

From the repository root, build and test every package:

```sh
mise run build
mise run test
```

## License

Apache-2.0

## Optional MCP ingress

Set `PIG_PROXY_MCP_CONFIG` to an operator-owned JSON file and restart the
standalone CLI or subscriptions host. An unset variable keeps `/mcp` disabled.
An unreadable or invalid file prevents startup. For example:

```json
{
  "origins": [],
  "grants": [{"id":"docs-client","profile":"docs","secret_env":"PIG_MCP_DOCS_CLIENT"}],
  "profiles": [{"name":"docs","body_bytes":262144,"tools":["docs.search"]}],
  "sources": [{"name":"docs","url":"https://docs.example/mcp","bearer_env":null}],
  "routes": [{"profile":"docs","name":"docs.search","source":"docs","upstream_name":"search"}]
}
```

Generate an independent random, base64url-style token for each grant and place
it in the named environment variable. Use a separate token from any inference
or upstream credentials. Set `bearer_env` to the name of a server-side
upstream secret for authenticated upstreams. Profiles allow exact tool names
with a maximum of 100 entries and an ingress body limit of at most 256 KiB.
Use exact HTTPS origins for clients that send an `Origin` header. Restart to
apply a grant revocation, rotation, or policy change.

### TLS reverse proxy contract

MCP requires Pig Proxy to bind to `127.0.0.1`. Run the TLS reverse proxy on
the same host or in the same network namespace, with only trusted processes
able to reach Pig's backend listener. Publish only the reverse proxy.

- Accept `/mcp` over HTTPS. Remove every incoming
  `X-Pig-MCP-Transport` header and set exactly one to `https` on that route
  after TLS termination. The marker attests to the edge policy and depends on
  the backend listener being private.
- Reject repeated `Authorization`, `Origin`, `Content-Type`,
  `MCP-Protocol-Version`, `Mcp-Method`, and `Mcp-Name` fields before your HTTP stack
  collapses them. Mist can collapse repeated header names before Pig receives
  them. Reject ambiguous body framing, including repeated Content-Length and
  simultaneous Content-Length and Transfer-Encoding.
- Limit request bodies to 256 KiB and forward POST with one accurate
  Content-Length and no Transfer-Encoding. Set header and body timeouts.
  Keep bearer credentials, request bodies, and upstream secrets off access logs.

| MCP leg | Revision | Methods and responses |
|---|---|---|
| Client → `/mcp` | `2026-07-28`, `2025-11-25` | JSON; modern requests are independent, older clients use stateless Streamable HTTP initialization |
| Pig → ordinary MCP endpoint | `2026-07-28` | Discover tools capability, list, and call once |
| Pig → managed Composio Tool Router | `2025-11-25` | Initialize and acknowledge, list the exact pinned catalog, and call once |

For `2026-07-28`, each POST sends `Content-Type: application/json`, `Accept: application/json, text/event-stream`, `MCP-Protocol-Version` and `Mcp-Method`; calls also mirror the tool name in `Mcp-Name`. `params._meta` carries `io.modelcontextprotocol/protocolVersion` and `io.modelcontextprotocol/clientCapabilities`. Client discovery is optional. Pig does not advertise parameter routing headers to callers. For a `2026-07-28` upstream tool with `x-mcp-header`, Pig derives `Mcp-Param-*` values from validated call arguments, not caller headers. Invalid annotations exclude the tool from the exposed catalog.

For `2025-11-25`, clients may omit the version header on `initialize` and must send `MCP-Protocol-Version: 2025-11-25` on subsequent requests, including `notifications/initialized`. Pig does not allocate transport sessions. As a client, it requires the configured revision and rejects an upstream that issues an MCP session ID. Neither path automatically downgrades or retries a tool call. Upstream responses can be JSON or request-scoped SSE; standalone streams are not supported, and authenticated GET and DELETE return 405. Discovery, handshake and catalog reads share the cumulative byte budget.

Pig's outbound client completed authenticated TLS, the `2025-11-25` handshake, and `tools/list` against a disposable hosted Composio session. That run returned exactly the requested action but used no connected-account pin and did not execute any tools. Earlier hosted probes rejected `2026-07-28`. Deployed Hermes and account isolation remain unverified; complete the activation gates below before enabling managed work bindings. Composio Platform sessions are operator-owned account/action bindings, not MCP transport sessions.

### Managed Composio sessions

One Composio project can coexist with ordinary HTTPS sources in the same
configuration. Add a top-level `composio` object. Use a separate project key
in the environment and a distinct Composio owner for each account boundary.

```json
{
  "source": "integrations",
  "key_env": "PIG_MCP_COMPOSIO_KEY",
  "inventory": "/var/lib/pig/composio-sessions.json",
  "origin": "backend",
  "bindings": [
    {
      "profile": "work",
      "id": "work-github",
      "revision": "1",
      "owner": "workspace:user",
      "pins": [
        {"toolkit":"github","account":"ca_example","actions":["GITHUB_GET_AN_ISSUE"]}
      ]
    }
  ]
}
```

**Activation gate (not yet live-verified): keep real work accounts disconnected.**
Before connecting one, the operator must record both of the following in a
restricted deployment record:

- Written work-data approval covering the provider, Composio project, data
  classes, and intended operations. Record the approved provider identity,
  organization, exact repositories/resources and provider-side OAuth/app
  permissions. An action allowlist does not restrict which repository an action
  can read. Confirm the actual provider login and installation/resource grants
  against this record when connecting; a Composio `user_id` alone is not proof.
- A redacted disposable-account acceptance run from the deployed Hermes/Murmur
  client and a second MCP client. Record client versions, observed MCP revision,
  distinct grants at the same URL, expected list/read canaries, and denial of
  guessed cross-profile tools. With a second active account for the **same
  Composio user and toolkit**, revoke the selected pin and repeat the read: it
  must fail, never return the other account's canary. Record outcomes, not
  tokens, session URLs, raw payloads or customer data. If either client or the
  no-fallback check fails, keep work disabled.

1. Connect the account in the Composio project and verify its owner, toolkit,
   and active `ca_…` ID. Create one fixed Platform session per profile using
   `POST /api/v3.1/tool_router/session` on `https://backend.composio.dev`.
   For the example binding, send the following payload. The library also
   provides `composio.provisioning_body` to generate this payload.

   ```json
   {
     "user_id": "workspace:user",
     "toolkits": {"enable":["github"]},
     "tools": {"github":{"enable":["GITHUB_GET_AN_ISSUE"]}},
     "connected_accounts": {"github":["ca_example"]},
     "manage_connections": {"enable":false},
     "workbench": {"enable":false,"enable_proxy_execution":false},
     "search": {"enable":false},
     "multi_account": {"enable":false},
     "proxy_execute": {"enable":false},
     "execute": {"enable_multi_execute":false},
     "instant": false,
     "preload": {"tools":["GITHUB_GET_AN_ISSUE"]}
   }
   ```

2. Record the returned session ID in a regular file with mode `0600` in a
   trusted directory. The inventory is a JSON array such as
   `[{"profile":"work","revision":"1","session_id":"trs_example"}]`.
   Keep one current row per binding. Select `backend` or `app` to match the
   exact MCP origin returned by Composio. The accepted hosts are
   `backend.composio.dev` and `app.composio.dev`, respectively.
3. Add a route such as
   `{"profile":"work","name":"issue.read","source":"integrations","upstream_name":"GITHUB_GET_AN_ISSUE","binding":"work-github"}`.
   Include `issue.read` in the profile's `tools` and configure its ingress
   grant. Each binding's actions must exactly match the upstream names of its
   profile's granted routes using that binding. Restart the host. Pig rechecks the remote session configuration,
   account status, and exact MCP catalog before each managed list or call.
   Missing or mismatched pins prevent managed dispatch.
4. For a binding change, bump the revision, provision the replacement, and
   add its row before restart. Keep retired rows until startup reconciliation
   succeeds. Before deleting anything Pig requires the complete current local
   mapping and verifies each current remote session and its account pins. It
   then deletes retired sessions through the Platform API and accepts
   an already absent session. Then remove the retired rows. If removing the
   entire Composio configuration or changing projects, retire the old
   sessions with the original project key before dropping its inventory.
