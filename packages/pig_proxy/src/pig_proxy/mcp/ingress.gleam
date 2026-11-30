//// Authenticated, stateless HTTP ingress for the MCP gateway.

import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist
import pig_proxy/mcp/composio
import pig_proxy/mcp/gateway
import pig_proxy/mcp/settings
import pig_proxy/mcp/upstream
import pig_proxy/mcp/wire

/// The only caller information passed into the gateway.
pub type Call {
  Call(
    grant_id: String,
    profile: settings.Profile,
    request: wire.Request,
    revision: wire.Revision,
  )
}

/// HTTP outcomes the gateway can produce after authentication.
pub type Reply {
  Json(status: Int, value: json.Json)
}

/// A validated ingress paired with a host-owned gateway handler.
pub opaque type Ingress {
  Ingress(settings: settings.Settings, dispatch: fn(Call) -> Reply)
}

/// Attach a request dispatcher. The caller owns the gateway lifecycle.
pub fn new(
  settings: settings.Settings,
  dispatch: fn(Call) -> Reply,
) -> Ingress {
  Ingress(settings, dispatch)
}

/// Safe diagnostics for constructing the MCP ingress.
pub type StartupError {
  Configuration(settings.Error)
  NonLoopbackBind
  InvalidEndpoint
  InvalidGatewaySources
}

/// Render an ingress startup error without exposing secrets.
pub fn startup_error_message(error: StartupError) -> String {
  case error {
    Configuration(error) -> settings.error_message(error)
    NonLoopbackBind ->
      "MCP requires a loopback listener behind the trusted TLS reverse proxy"
    InvalidEndpoint -> "invalid MCP upstream endpoint"
    InvalidGatewaySources -> "invalid MCP gateway sources"
  }
}

/// Require a loopback listener when ingress relies on the trusted TLS edge.
pub fn validate_bind(bind: String) -> Result(Nil, StartupError) {
  case bind {
    "127.0.0.1" -> Ok(Nil)
    _ -> Error(NonLoopbackBind)
  }
}

/// Handle a request already routed to the exact /mcp path.
pub fn handle(
  ingress ingress: Ingress,
  req req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let rendered =
    serve(ingress, req.method, req.headers, fn(limit) {
      result.map(mist.read_body(req, limit), fn(read) { read.body })
    })
  response.map(rendered, fn(body) { mist.Bytes(bytes_tree.from_string(body)) })
}

/// Process an HTTP envelope using a lazy bounded body reader.
pub fn serve(
  ingress: Ingress,
  method: http.Method,
  headers: List(#(String, String)),
  read: fn(Int) -> Result(BitArray, mist.ReadError),
) -> response.Response(String) {
  case authorize(ingress.settings, headers) {
    Error(status) -> reject(status)
    Ok(#(grant_id, profile)) ->
      case method {
        http.Post -> post(ingress, grant_id, profile, headers, read)
        _ -> reject(405)
      }
  }
}

fn authorize(
  settings: settings.Settings,
  headers: List(#(String, String)),
) -> Result(#(String, settings.Profile), Int) {
  // The trusted reverse proxy strips this request header and sets it only
  // for TLS transport. The listener is inaccessible remotely.
  use edge <- result.try(single_header(headers, "x-pig-mcp-transport"))
  use _ <- result.try(require(edge == Some("https"), 403))
  use origin <- result.try(single_header(headers, "origin"))
  use _ <- result.try(require(
    case origin {
      Some(value) -> settings.allows_origin(settings, value)
      None -> True
    },
    403,
  ))
  use credential <- result.try(
    single_header(headers, "authorization") |> result.replace_error(401),
  )
  case credential {
    Some(value) ->
      case string.split_once(value, " ") {
        Ok(#(scheme, token)) if scheme != "" ->
          case string.lowercase(scheme) {
            "bearer" ->
              settings.authenticate(settings, token)
              |> result.replace_error(401)
            _ -> Error(401)
          }
        _ -> Error(401)
      }
    None -> Error(401)
  }
}

fn post(
  ingress: Ingress,
  grant_id: String,
  profile: settings.Profile,
  headers: List(#(String, String)),
  read: fn(Int) -> Result(BitArray, mist.ReadError),
) -> response.Response(String) {
  case read_body(profile, headers, read) {
    Error(status) -> reject(status)
    Ok(body) -> {
      case wire.uses_compatibility(headers) {
        True ->
          case wire.decode_compatibility(body, headers) {
            Ok(wire.Initialize(id)) ->
              render(success(id, wire.initialize_result()))
            Ok(wire.Initialized) -> base_response(202)
            Ok(wire.ToolRequest(request)) ->
              render(
                ingress.dispatch(Call(
                  grant_id,
                  profile,
                  request,
                  wire.Stateless2025,
                )),
              )
            Error(error) -> render(request_error(error))
          }
        False ->
          case wire.decode_request(body, headers) {
            Ok(request) ->
              render(
                ingress.dispatch(Call(
                  grant_id,
                  profile,
                  request,
                  wire.Stateless2026,
                )),
              )
            Error(error) -> render(request_error(error))
          }
      }
    }
  }
}

fn request_error(error: wire.RequestError) -> Reply {
  let status = case error.error {
    wire.MethodNotFound -> 404
    _ -> 400
  }
  Json(status, wire.encode_request_error(error))
}

fn render(reply: Reply) -> response.Response(String) {
  let Json(status, value) = reply
  base_response(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(json.to_string(value))
}

fn read_body(
  profile: settings.Profile,
  headers: List(#(String, String)),
  read: fn(Int) -> Result(BitArray, mist.ReadError),
) -> Result(String, Int) {
  // Mist's buffered chunked reader does not enforce its body limit.
  // The trusted edge normalizes inbound framing to a single Content-Length.
  use transfer <- result.try(single_header(headers, "transfer-encoding"))
  use _ <- result.try(require(transfer == None, 400))
  use raw_length <- result.try(single_header(headers, "content-length"))
  use length <- result.try(case raw_length {
    None -> Error(411)
    Some(value) -> {
      use length <- result.try(int.parse(value) |> result.replace_error(400))
      use _ <- result.try(require(
        length > 0 && int.to_string(length) == value,
        400,
      ))
      Ok(length)
    }
  })
  use _ <- result.try(require(length <= profile.body_bytes, 413))
  use content_type <- result.try(single_header(headers, "content-type"))
  use _ <- result.try(require(
    case content_type {
      None -> False
      Some(value) ->
        list.first(string.split(string.lowercase(value), ";"))
        == Ok("application/json")
    },
    415,
  ))
  use _ <- result.try(require(accepts_post(headers), 406))
  use bytes <- result.try(
    read(length)
    |> result.map_error(fn(error) {
      case error {
        mist.ExcessBody -> 413
        mist.MalformedBody -> 400
      }
    }),
  )
  use _ <- result.try(require(bit_array.byte_size(bytes) == length, 400))
  bit_array.to_string(bytes) |> result.replace_error(400)
}

fn single_header(
  headers: List(#(String, String)),
  name: String,
) -> Result(Option(String), Int) {
  case list.filter(headers, fn(header) { string.lowercase(header.0) == name }) {
    [] -> Ok(None)
    [#(_, value)] ->
      case string.contains(value, ",") {
        True -> Error(400)
        False -> Ok(Some(value))
      }
    _ -> Error(400)
  }
}

fn require(condition: Bool, status: Int) -> Result(Nil, Int) {
  use <- bool.guard(when: !condition, return: Error(status))
  Ok(Nil)
}

fn base_response(status: Int) -> response.Response(String) {
  response.new(status)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body("")
}

fn reject(status: Int) -> response.Response(String) {
  let rendered =
    base_response(status)
    |> response.set_header("connection", "close")
  case status {
    401 ->
      response.set_header(
        rendered,
        "www-authenticate",
        "Bearer realm=\"pig-mcp\"",
      )
    405 -> response.set_header(rendered, "allow", "POST")
    _ -> rendered
  }
}

fn accepts_post(headers: List(#(String, String))) -> Bool {
  let media =
    list.flat_map(headers, fn(header) {
      case string.lowercase(header.0) {
        "accept" ->
          list.map(string.split(header.1, ","), fn(value) {
            string.lowercase(string.trim(value))
          })
        _ -> []
      }
    })
  list.contains(media, "application/json")
  && list.contains(media, "text/event-stream")
}

/// Load the optional operator configuration and construct its adapters.
pub fn from_env(bind: String) -> Result(Option(Ingress), StartupError) {
  use configured <- result.try(result.map_error(
    settings.from_env(),
    Configuration,
  ))
  case configured {
    None -> Ok(None)
    Some(configured) -> {
      use _ <- result.try(validate_bind(bind))
      result.map(with_gateway(configured), Some)
    }
  }
}

/// Pair validated static configuration with the upstream gateway.
pub fn with_gateway(
  configured: settings.Settings,
) -> Result(Ingress, StartupError) {
  use sources <- result.try(
    list.try_map(settings.upstreams(configured), fn(source) {
      let #(name, url, bearer) = source
      let credential = case bearer {
        Some(token) -> upstream.Bearer(token)
        None -> upstream.Anonymous
      }
      result.map(upstream.endpoint(url, credential), gateway.Ordinary(name, _))
    })
    |> result.replace_error(InvalidEndpoint),
  )
  use managed <- result.try(
    settings.managed_upstreams(configured, composio.production_http)
    |> result.map_error(Configuration),
  )
  use gateway <- result.try(
    gateway.new(settings.tool_policy(configured), list.append(sources, managed))
    |> result.replace_error(InvalidGatewaySources),
  )
  Ok(new(configured, fn(call) { dispatch(gateway, call) }))
}

fn dispatch(gateway: gateway.Gateway, call: Call) -> Reply {
  let profile = call.profile.name
  case call.request {
    wire.Discover(id) -> success(id, wire.discover_result())
    wire.ToolsList(id, Some(_)) ->
      rpc_error(id:, code: -32_602, message: "Invalid cursor")
    wire.ToolsList(id, None) -> {
      let gateway.Catalog(tools, _) = gateway.catalog(gateway, profile)
      case list.try_map(tools, encode_tool) {
        Error(Nil) ->
          rpc_error(id:, code: -32_603, message: "Tool catalog unavailable")
        Ok(tools) -> success(id, wire.tools_result(call.revision, tools))
      }
    }
    wire.ToolsCall(id, name, arguments) ->
      case gateway.call(gateway, profile, name, json.to_string(arguments)) {
        Ok(body) ->
          case wire.tool_result(call.revision, body) {
            Ok(value) -> success(id, value)
            Error(Nil) ->
              rpc_error(id:, code: -32_603, message: "Tool outcome unknown")
          }
        Error(gateway.Denied) ->
          rpc_error(id:, code: -32_602, message: "Unknown tool")
        Error(gateway.Upstream(upstream.InvalidArguments)) ->
          success(id, wire.invalid_arguments_result(call.revision))
        Error(gateway.Upstream(upstream.OutcomeUnknown)) ->
          rpc_error(id:, code: -32_603, message: "Tool outcome unknown")
        Error(gateway.Upstream(_)) ->
          rpc_error(id:, code: -32_603, message: "Tool unavailable")
      }
  }
}

fn encode_tool(tool: upstream.Tool) -> Result(json.Json, Nil) {
  use input <- result.try(parse_object(tool.input_schema))
  let fields = [
    #("name", json.string(tool.name)),
    #("description", json.string(tool.description)),
    #("inputSchema", input),
  ]
  case tool.output_schema {
    None -> Ok(json.object(fields))
    Some(schema) -> {
      use output <- result.try(parse_object(schema))
      Ok(json.object([#("outputSchema", output), ..fields]))
    }
  }
}

fn parse_object(body: String) -> Result(json.Json, Nil) {
  use value <- result.try(wire.read_json(body) |> result.replace_error(Nil))
  use _ <- result.try(
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil),
  )
  wire.encode_json(value) |> result.replace_error(Nil)
}

fn success(id: wire.RpcId, value: json.Json) -> Reply {
  Json(200, wire.encode_result(id, value))
}

fn rpc_error(
  id id: wire.RpcId,
  code code: Int,
  message message: String,
) -> Reply {
  Json(200, wire.encode_error(Some(id), code, message, None))
}
