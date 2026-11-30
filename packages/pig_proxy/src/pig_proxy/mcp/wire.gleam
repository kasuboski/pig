//// JSON-RPC messages for the stateless MCP gateway.
//// Validate mirrored transport metadata together with its JSON-RPC source fields.

import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Native stateless revision.
pub const revision = "2026-07-28"

/// Previous Streamable HTTP revision, served without transport sessions.
pub const compatibility_revision = "2025-11-25"

/// Supported wire formats, selected independently for each HTTP message.
pub type Revision {
  Stateless2026
  Stateless2025
}

/// A compatible stateless handshake or shared tool request.
pub type CompatibilityRequest {
  Initialize(RpcId)
  Initialized
  ToolRequest(Request)
}

/// An MCP request identifier.
pub type RpcId {
  StringId(String)
  IntegerId(Int)
}

/// The three supported tools-only request methods.
pub type Request {
  Discover(id: RpcId)
  ToolsList(id: RpcId, cursor: Option(String))
  ToolsCall(id: RpcId, name: String, arguments: Json)
}

/// Standard JSON-RPC protocol failures.
pub type RpcError {
  ParseError
  InvalidRequest
  MethodNotFound
  InvalidParams
  HeaderMismatch
  UnsupportedVersion(requested: String)
}

/// A decoding failure with the detectable request ID.
pub type RequestError {
  RequestError(id: Option(RpcId), error: RpcError)
}

/// Parse an arbitrary JSON value for inspection with Gleam decoders.
pub fn read_json(body: String) -> Result(Dynamic, json.DecodeError) {
  json.parse(body, decode.dynamic)
}

/// Convert a decoded JSON value into an encodable JSON value.
pub fn encode_json(value: Dynamic) -> Result(Json, List(decode.DecodeError)) {
  decode.run(value, json_decoder())
}

fn json_decoder() -> Decoder(Json) {
  decode.recursive(fn() {
    let null = {
      use value <- decode.then(decode.optional(decode.dynamic))
      case value {
        None -> decode.success(json.null())
        Some(_) -> decode.failure(json.null(), "Null")
      }
    }
    decode.one_of(null, [
      decode.map(decode.string, json.string),
      decode.map(decode.bool, json.bool),
      decode.map(decode.int, json.int),
      decode.map(decode.float, json.float),
      decode.map(decode.list(json_decoder()), json.preprocessed_array),
      decode.map(decode.dict(decode.string, json_decoder()), fn(fields) {
        json.object(dict.to_list(fields))
      }),
    ])
  })
}

fn object() -> Decoder(Dict(String, Dynamic)) {
  decode.dict(decode.string, decode.dynamic)
}

fn json_object() -> Decoder(Json) {
  decode.map(decode.dict(decode.string, json_decoder()), fn(fields) {
    json.object(dict.to_list(fields))
  })
}

fn id_decoder() -> Decoder(RpcId) {
  decode.one_of(decode.map(decode.string, StringId), [
    decode.map(decode.int, IntegerId),
  ])
}

/// Validate the body and its HTTP mirrors together before selecting an operation.
pub fn decode_request(
  body body: String,
  headers headers: List(#(String, String)),
) -> Result(Request, RequestError) {
  use raw <- result.try(result.replace_error(
    read_json(body),
    RequestError(None, ParseError),
  ))
  let id =
    decode.run(raw, decode.at(["id"], id_decoder())) |> option.from_result
  let mismatch = RequestError(id, HeaderMismatch)
  let invalid = RequestError(id, InvalidParams)
  use method <- result.try(result.replace_error(
    decode.run(raw, decode.at(["method"], decode.string)),
    RequestError(id, InvalidRequest),
  ))
  use _ <- result.try(
    case decode.run(raw, decode.at(["jsonrpc"], decode.string)) {
      Ok("2.0") -> Ok(Nil)
      _ -> Error(RequestError(id, InvalidRequest))
    },
  )
  use version <- result.try(
    case
      values(headers, "mcp-protocol-version"),
      values(headers, "mcp-method")
    {
      [version], [mirror] if mirror == method && version != "" -> Ok(version)
      _, _ -> Error(mismatch)
    },
  )
  use rpc_id <- result.try(option.to_result(
    id,
    RequestError(None, InvalidRequest),
  ))
  use requested <- result.try(result.replace_error(
    decode.run(
      raw,
      decode.at(
        ["params", "_meta", "io.modelcontextprotocol/protocolVersion"],
        decode.string,
      ),
    ),
    invalid,
  ))
  use _ <- result.try(case version == requested, requested == revision {
    False, _ -> Error(mismatch)
    True, False -> Error(RequestError(id, UnsupportedVersion(requested)))
    True, True -> Ok(Nil)
  })
  use _ <- result.try(result.replace_error(
    decode.run(
      raw,
      decode.at(
        ["params", "_meta", "io.modelcontextprotocol/clientCapabilities"],
        object(),
      ),
    ),
    invalid,
  ))
  let client_info = {
    use _ <- decode.field("name", decode.string)
    use _ <- decode.field("version", decode.string)
    decode.success(Nil)
  }
  use _ <- result.try(result.replace_error(
    decode.run(
      raw,
      decode.at(
        ["params", "_meta"],
        decode.optional_field(
          "io.modelcontextprotocol/clientInfo",
          Nil,
          client_info,
          fn(_) { decode.success(Nil) },
        ),
      ),
    ),
    invalid,
  ))
  let mirror = values(headers, "mcp-name")
  use _ <- result.try(case method {
    "tools/call" | "prompts/get" | "resources/read" -> {
      let field = case method {
        "resources/read" -> "uri"
        _ -> "name"
      }
      use name <- result.try(result.replace_error(
        decode.run(raw, decode.at(["params", field], decode.string)),
        invalid,
      ))
      case mirror {
        [value] ->
          case decoded_name(value) == Ok(name) {
            True -> Ok(Nil)
            False -> Error(mismatch)
          }
        _ -> Error(mismatch)
      }
    }
    _ ->
      case mirror {
        [] -> Ok(Nil)
        _ -> Error(mismatch)
      }
  })
  case method {
    "server/discover" -> Ok(Discover(rpc_id))
    _ -> decode_tool_request(raw:, rpc_id:, method:)
  }
}

/// Select the older format only by explicit version header or an unversioned POST.
/// The unversioned branch is allowed to initialize, never to dispatch a tool.
pub fn uses_compatibility(headers: List(#(String, String))) -> Bool {
  case values(headers, "mcp-protocol-version") {
    [] | ["2025-11-25"] -> True
    _ -> False
  }
}

/// Decode an older stateless request without treating modern mirrors as legacy input.
pub fn decode_compatibility(
  body body: String,
  headers headers: List(#(String, String)),
) -> Result(CompatibilityRequest, RequestError) {
  use raw <- result.try(result.replace_error(
    read_json(body),
    RequestError(None, ParseError),
  ))
  let id = option.from_result(decode.run(raw, decode.at(["id"], id_decoder())))
  let invalid = RequestError(id, InvalidRequest)
  let params = RequestError(id, InvalidParams)
  use _ <- result.try(
    case decode.run(raw, decode.at(["jsonrpc"], decode.string)) {
      Ok("2.0") -> Ok(Nil)
      _ -> Error(invalid)
    },
  )
  use method <- result.try(result.replace_error(
    decode.run(raw, decode.at(["method"], decode.string)),
    invalid,
  ))
  use fields <- result.try(result.replace_error(
    decode.run(raw, object()),
    invalid,
  ))
  let versions = values(headers, "mcp-protocol-version")
  let mismatch = RequestError(id, HeaderMismatch)
  use _ <- result.try(
    case
      values(headers, "mcp-method"),
      values(headers, "mcp-name"),
      values(headers, "mcp-session-id"),
      option.from_result(decode.run(
        raw,
        decode.at(["params", "_meta"], object()),
      ))
    {
      [], [], [], Some(meta) ->
        case dict.has_key(meta, "io.modelcontextprotocol/protocolVersion") {
          True -> Error(mismatch)
          False -> Ok(Nil)
        }
      [], [], [], None -> Ok(Nil)
      _, _, _, _ -> Error(mismatch)
    },
  )
  case method, versions {
    "initialize", [] | "initialize", ["2025-11-25"] -> {
      use rpc_id <- result.try(option.to_result(id, invalid))
      let initialize = {
        use version <- decode.field("protocolVersion", decode.string)
        use _ <- decode.field("capabilities", object())
        use _ <- decode.field("clientInfo", {
          use _ <- decode.field("name", decode.string)
          use _ <- decode.field("version", decode.string)
          decode.success(Nil)
        })
        decode.success(version)
      }
      // This handshake offers 2025-11-25 even if the client proposed a
      // different revision. Tools still require the exact selected header.
      use _ <- result.try(result.replace_error(
        decode.run(raw, decode.at(["params"], initialize)),
        params,
      ))
      Ok(Initialize(rpc_id))
    }
    "notifications/initialized", ["2025-11-25"] -> {
      use _ <- result.try(result.replace_error(
        decode.run(
          raw,
          decode.optional_field("params", dict.new(), object(), decode.success),
        ),
        params,
      ))
      case dict.has_key(fields, "id") {
        True -> Error(invalid)
        False -> Ok(Initialized)
      }
    }
    _, ["2025-11-25"] -> {
      use rpc_id <- result.try(option.to_result(id, invalid))
      result.map(decode_tool_request(raw:, rpc_id:, method:), ToolRequest)
    }
    _, _ -> Error(mismatch)
  }
}

fn decode_tool_request(
  raw raw: Dynamic,
  rpc_id rpc_id: RpcId,
  method method: String,
) -> Result(Request, RequestError) {
  let id = Some(rpc_id)
  let invalid = RequestError(id, InvalidParams)
  case method {
    "tools/list" ->
      decode.run(
        raw,
        decode.optional_field(
          "params",
          None,
          cursor_decoder("cursor"),
          decode.success,
        ),
      )
      |> result.map(ToolsList(rpc_id, _))
      |> result.replace_error(invalid)
    "tools/call" -> {
      let call = {
        use name <- decode.field("name", decode.string)
        use args <- decode.optional_field(
          "arguments",
          json.object([]),
          json_object(),
        )
        decode.success(ToolsCall(rpc_id, name, args))
      }
      decode.run(raw, decode.at(["params"], call))
      |> result.replace_error(invalid)
    }
    _ -> Error(RequestError(id, MethodNotFound))
  }
}

fn values(headers: List(#(String, String)), key: String) -> List(String) {
  list.filter_map(headers, fn(header) {
    case string.lowercase(header.0) == key {
      True -> Ok(header.1)
      False -> Error(Nil)
    }
  })
}

fn decoded_name(value: String) -> Result(String, Nil) {
  case value {
    "=?base64?" <> rest ->
      case string.ends_with(rest, "?=") {
        True ->
          bit_array.base64_decode(string.drop_end(rest, 2))
          |> result.try(bit_array.to_string)
        False -> plain_name(value)
      }
    _ -> plain_name(value)
  }
}

fn plain_name(value: String) -> Result(String, Nil) {
  use <- bool.guard(
    when: value != string.trim(value) || !visible(bit_array.from_string(value)),
    return: Error(Nil),
  )
  Ok(value)
}

fn visible(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<char, rest:bytes>> if char >= 32 && char <= 126 -> visible(rest)
    _ -> False
  }
}

fn cursor_decoder(key: String) -> Decoder(Option(String)) {
  use cursor <- decode.optional_field(
    key,
    None,
    decode.map(decode.string, Some),
  )
  decode.success(cursor)
}

fn message(id: Option(RpcId), fields: List(#(String, Json))) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    ..list.append(optional_field("id", option.map(id, encode_id)), fields)
  ])
}

fn optional_field(key: String, value: Option(Json)) -> List(#(String, Json)) {
  case value {
    Some(value) -> [#(key, value)]
    None -> []
  }
}

/// Encode a successful JSON-RPC response.
pub fn encode_result(id id: RpcId, result_value result_value: Json) -> Json {
  message(Some(id), [#("result", result_value)])
}

/// Encode a JSON-RPC error response, omitting an unavailable ID.
pub fn encode_error(
  id id: Option(RpcId),
  code code: Int,
  message message: String,
  data data: Option(Json),
) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #(
      "error",
      json.object([
        #("code", json.int(code)),
        #("message", json.string(message)),
        ..optional_field("data", data)
      ]),
    ),
    ..optional_field("id", option.map(id, encode_id))
  ])
}

fn encode_id(id: RpcId) -> Json {
  case id {
    StringId(value) -> json.string(value)
    IntegerId(value) -> json.int(value)
  }
}

/// Encode a request decoding failure.
pub fn encode_request_error(failure: RequestError) -> Json {
  let #(code, message) = protocol_error(failure.error)
  let data = case failure.error {
    UnsupportedVersion(value) ->
      Some(
        json.object([
          #("supported", json.array([revision], json.string)),
          #("requested", json.string(value)),
        ]),
      )
    _ -> None
  }
  encode_error(id: failure.id, code:, message:, data:)
}

// Return the standard JSON-RPC code and message for a protocol failure.
fn protocol_error(error: RpcError) -> #(Int, String) {
  case error {
    ParseError -> #(-32_700, "Parse error")
    InvalidRequest -> #(-32_600, "Invalid request")
    MethodNotFound -> #(-32_601, "Method not found")
    InvalidParams -> #(-32_602, "Invalid params")
    HeaderMismatch -> #(-32_020, "Header mismatch")
    UnsupportedVersion(_) -> #(-32_022, "Unsupported protocol version")
  }
}

fn server_info() -> Json {
  json.object([
    #("name", json.string("pig-proxy")),
    #("version", json.string("1")),
  ])
}

/// Reply to a 2025-11-25 initialize without allocating a transport session.
pub fn initialize_result() -> Json {
  json.object([
    #("protocolVersion", json.string(compatibility_revision)),
    #("capabilities", json.object([#("tools", json.object([]))])),
    #("serverInfo", server_info()),
  ])
}

fn complete(fields: List(#(String, Json))) -> Json {
  json.object([
    #("resultType", json.string("complete")),
    #(
      "_meta",
      json.object([
        #("io.modelcontextprotocol/serverInfo", server_info()),
      ]),
    ),
    ..fields
  ])
}

fn cacheable(fields: List(#(String, Json))) -> Json {
  complete([
    #("ttlMs", json.int(0)),
    #("cacheScope", json.string("private")),
    ..fields
  ])
}

/// Adapt a validated tool result to the caller without forwarding upstream metadata.
pub fn tool_result(
  version version: Revision,
  body body: String,
) -> Result(Json, Nil) {
  use fields <- result.try(
    json.parse(body, decode.dict(decode.string, json_decoder()))
    |> result.replace_error(Nil),
  )
  fields
  |> dict.delete("_meta")
  |> dict.delete("resultType")
  |> dict.to_list
  |> tool_fields(version, _)
  |> Ok
}

fn tool_fields(version: Revision, fields: List(#(String, Json))) -> Json {
  case version {
    Stateless2026 -> complete(fields)
    Stateless2025 -> json.object(fields)
  }
}

/// Encode input schema failures as tool execution errors in the caller's revision.
pub fn invalid_arguments_result(version: Revision) -> Json {
  tool_fields(version, [
    #("isError", json.bool(True)),
    #(
      "content",
      json.preprocessed_array([
        json.object([
          #("type", json.string("text")),
          #("text", json.string("Arguments do not match the tool input schema")),
        ]),
      ]),
    ),
  ])
}

/// Encode a profile-scoped list in the caller's revision.
pub fn tools_result(
  version version: Revision,
  tools tools: List(Json),
) -> Json {
  let fields = [#("tools", json.preprocessed_array(tools))]
  case version {
    Stateless2026 -> cacheable(fields)
    Stateless2025 -> json.object(fields)
  }
}

/// Advertise the supported revisions and tools capability.
pub fn discover_result() -> Json {
  cacheable([
    #(
      "supportedVersions",
      json.array([revision, compatibility_revision], json.string),
    ),
    #("capabilities", json.object([#("tools", json.object([]))])),
  ])
}
