//// Bounded, stateless Streamable HTTP calls to operator-selected MCP servers.

import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import pig_proxy/mcp/wire

/// Connection credentials supplied by the host.
pub type Credential {
  Anonymous
  Bearer(String)
  Basic(username: String, password: String)
  Header(name: String, value: String)
}

/// An operator-approved endpoint and its credentials.
pub opaque type Endpoint {
  Endpoint(
    url: String,
    headers: List(#(String, String)),
    revision: wire.Revision,
  )
}

/// Public schema plus the upstream-only HTTP parameter mappings derived from it.
pub type Tool {
  Tool(
    name: String,
    description: String,
    input_schema: String,
    output_schema: Option(String),
    parameter_headers: List(#(String, List(String))),
  )
}

/// Sanitized upstream and admission failures.
pub type Failure {
  Unavailable
  InvalidResponse
  TimedOut
  OutcomeUnknown
  Rejected
  Busy
  InvalidArguments
}

/// Maximum cumulative discovery and catalog response bytes per operation.
pub const catalog_bytes = 2_097_152

/// Validate the endpoint before attaching credentials. HTTP is loopback only.
pub fn endpoint(
  url url: String,
  credential credential: Credential,
) -> Result(Endpoint, Failure) {
  endpoint_with_revision(url:, credential:, revision: wire.Stateless2026)
}

/// Validate an endpoint for a fixed revision; never negotiate a downgrade.
pub fn endpoint_with_revision(
  url url: String,
  credential credential: Credential,
  revision revision: wire.Revision,
) -> Result(Endpoint, Failure) {
  use headers <- result.try(validate_endpoint(url, credential))
  Ok(Endpoint(url, headers, revision))
}

/// Check the tools capability and inspect every catalog name. Retain only routed schemas.
pub fn selected_catalog(
  endpoint endpoint: Endpoint,
  allowance allowance: Int,
  retain retain: List(String),
) -> Result(#(List(String), List(Tool)), Failure) {
  let allowance = int.clamp(allowance, 0, catalog_bytes)
  let limit = int.min(65_536, allowance)
  use left <- result.try(prepare(endpoint, limit))
  pages(
    endpoint:,
    cursor: None,
    seen: [],
    names: [],
    tools: [],
    page: 0,
    remaining: allowance - limit + left,
    retain:,
  )
}

fn prepare(endpoint: Endpoint, limit: Int) -> Result(Int, Failure) {
  case endpoint.revision {
    wire.Stateless2025 ->
      initialize_compatibility(endpoint.url, endpoint.headers, limit)
    wire.Stateless2026 -> {
      use #(discovery, left) <- result.try(post(
        endpoint.url,
        endpoint.headers,
        wire.revision,
        1,
        "server/discover",
        "{}",
        limit,
      ))
      use _ <- result.try(check_discovery(discovery, wire.revision))
      Ok(left)
    }
  }
}

fn protocol_version(endpoint: Endpoint) -> String {
  case endpoint.revision {
    wire.Stateless2026 -> wire.revision
    wire.Stateless2025 -> wire.compatibility_revision
  }
}

fn pages(
  endpoint endpoint: Endpoint,
  cursor cursor: Option(String),
  seen seen: List(String),
  names names: List(String),
  tools tools: List(Tool),
  page page: Int,
  remaining remaining: Int,
  retain retain: List(String),
) -> Result(#(List(String), List(Tool)), Failure) {
  use <- bool.guard(
    when: page >= 8 || remaining <= 0,
    return: Error(InvalidResponse),
  )
  let params = case cursor {
    None -> "{}"
    Some(value) ->
      json.object([#("cursor", json.string(value))]) |> json.to_string
  }
  use #(body, left) <- result.try(post(
    endpoint.url,
    endpoint.headers,
    protocol_version(endpoint),
    page + 2,
    "tools/list",
    params,
    remaining,
  ))
  use #(next, page_names, additions) <- result.try(decode_page(
    body,
    retain,
    endpoint.revision,
  ))
  let names = list.append(names, page_names)
  let tools = list.append(tools, additions)
  use <- bool.guard(
    when: list.length(names) > 256
      || list.length(names) != list.length(list.unique(names)),
    return: Error(InvalidResponse),
  )
  case next {
    None -> Ok(#(names, tools))
    Some(value) -> {
      use <- bool.guard(
        when: list.contains(seen, value),
        return: Error(InvalidResponse),
      )
      pages(
        endpoint:,
        cursor: next,
        seen: [value, ..seen],
        names:,
        tools:,
        page: page + 1,
        remaining: left,
        retain:,
      )
    }
  }
}

/// Validate arguments and dispatch once. Never replay an ambiguous outcome.
pub fn call(
  endpoint endpoint: Endpoint,
  tool tool: Tool,
  arguments arguments: String,
) -> Result(String, Failure) {
  use #(params, mirrors) <- result.try(call_params(
    tool.name,
    tool.input_schema,
    arguments,
    tool.parameter_headers,
  ))
  call_post(
    endpoint.url,
    list.append(endpoint.headers, mirrors),
    protocol_version(endpoint),
    params,
  )
}

@external(erlang, "pig_proxy_mcp_upstream_ffi", "validate_endpoint")
fn validate_endpoint(
  url: String,
  credential: Credential,
) -> Result(List(#(String, String)), Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "post")
fn post(
  url: String,
  headers: List(#(String, String)),
  revision: String,
  id: Int,
  method: String,
  params: String,
  limit: Int,
) -> Result(#(String, Int), Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "check_discovery")
fn check_discovery(body: String, revision: String) -> Result(Nil, Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "initialize_compatibility")
fn initialize_compatibility(
  url: String,
  headers: List(#(String, String)),
  limit: Int,
) -> Result(Int, Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "decode_page")
fn decode_page(
  body: String,
  retain: List(String),
  revision: wire.Revision,
) -> Result(#(Option(String), List(String), List(Tool)), Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "call_params")
fn call_params(
  name: String,
  schema: String,
  arguments: String,
  mirrors: List(#(String, List(String))),
) -> Result(#(String, List(#(String, String))), Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "call_post")
fn call_post(
  url: String,
  headers: List(#(String, String)),
  version: String,
  params: String,
) -> Result(String, Failure)
