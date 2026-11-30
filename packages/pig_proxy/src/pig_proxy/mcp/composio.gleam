//// Fixed Composio sessions provisioned by the operator. One inventory per
//// project and one host startup snapshot. Keep retired rows until reconciliation
//// succeeds. Apply revision changes by replacing the host snapshot on restart.

import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

const api_origin = "https://backend.composio.dev"

const sessions_path = "/api/v3.1/tool_router/session/"

const max_body_bytes = 262_144

const timeout_ms = 2500

/// An exact toolkit grant with one connected account.
pub type Pin {
  Pin(toolkit: String, account: String, actions: List(String))
}

/// Server-owned profile binding. Bump revision on any policy change.
pub opaque type Binding {
  Binding(profile: String, revision: String, owner: String, pins: List(Pin))
}

/// The only approved endpoint origins. AppOrigin explicitly opts in to the
/// cross-origin REST example published by Composio.
pub type McpOrigin {
  BackendOrigin
  AppOrigin
}

/// Sensitive MCP destination and credential. Use only for TLS-verified POST
/// with redirects and automatic retries disabled. Never log either field.
pub opaque type Endpoint {
  Endpoint(url: String, key: String)
}

/// Redacted adapter failures.
pub type Error {
  InvalidBinding
  InvalidInventory
  MissingSession
  TransportFailed
  UnexpectedStatus(Int)
  InvalidResponse
  SessionMismatch
  AccountMismatch
  CatalogMismatch
}

/// The HTTP operations used by the adapter.
pub type Method {
  Get
  Delete
}

/// Single-request transport. Must verify TLS, disable redirects and retries,
/// and enforce the supplied total timeout and maximum response bytes while
/// reading. Keep request and response material out of logs.
pub type Http =
  fn(Method, String, List(#(String, String)), Int, Int) ->
    Result(#(Int, String), Nil)

/// Complete MCP tools/list result, including all pages. The supplied transport
/// must enforce the total timeout and bound pagination, bytes and concurrency.
pub type Discover =
  fn(Endpoint, Int) -> Result(List(String), Nil)

/// Immutable server snapshot. HTTP responses and MCP credentials are uncached.
pub opaque type Inventory {
  Inventory(bindings: dict.Dict(String, #(Binding, String)), key: String)
}

type Row {
  Row(profile: String, revision: String, session_id: String)
}

/// Validate the operator's profile, revision, owner and exact action grants.
pub fn binding(
  profile profile: String,
  revision revision: String,
  owner owner: String,
  pins pins: List(Pin),
) -> Result(Binding, Error) {
  let tools = actions(pins)
  case
    token(profile, "._-")
    && token(revision, "._-")
    && token(owner, "@:._-")
    && pins != []
    && list.length(pins) <= 8
    && list.length(tools) <= 64
    && unique(tools)
    && unique(list.map(pins, fn(pin) { pin.toolkit }))
    && unique(list.map(pins, fn(pin) { pin.account }))
    && list.all(pins, fn(pin) {
      token(pin.toolkit, "_-")
      && identifier(pin.account, "ca_")
      && pin.actions != []
      && list.all(pin.actions, fn(action) {
        token(action, "_-") && !string.starts_with(action, "COMPOSIO_")
      })
    })
  {
    True -> Ok(Binding(profile, revision, owner, pins))
    False -> Error(InvalidBinding)
  }
}

/// Exact v3.1 POST body for operator pre-provisioning. Use the returned ID in
/// the project inventory. Pig never issues create or patches a session.
pub fn provisioning_body(binding: Binding) -> String {
  let pins = binding.pins
  json.object([
    #("user_id", json.string(binding.owner)),
    #("toolkits", enabled_request(list.map(pins, fn(pin) { pin.toolkit }))),
    #(
      "tools",
      json.object(
        list.map(pins, fn(pin) { #(pin.toolkit, enabled_request(pin.actions)) }),
      ),
    ),
    #(
      "connected_accounts",
      json.object(
        list.map(pins, fn(pin) {
          #(pin.toolkit, json.array([pin.account], json.string))
        }),
      ),
    ),
    #("manage_connections", disabled("enable")),
    #(
      "workbench",
      json.object([
        #("enable", json.bool(False)),
        #("enable_proxy_execution", json.bool(False)),
      ]),
    ),
    #("search", disabled("enable")),
    #("multi_account", disabled("enable")),
    #("proxy_execute", disabled("enable")),
    #("execute", disabled("enable_multi_execute")),
    #("instant", json.bool(False)),
    #(
      "preload",
      json.object([#("tools", json.array(actions(pins), json.string))]),
    ),
  ])
  |> json.to_string
}

fn enabled_request(values: List(String)) -> json.Json {
  json.object([#("enable", json.array(values, json.string))])
}

fn disabled(field: String) -> json.Json {
  json.object([#(field, json.bool(False))])
}

/// Read and reconcile an operator-managed JSON array of rows with profile,
/// revision and session_id fields. Use a private file in a trusted directory.
/// Use the same project key for this inventory and all subsequent resolution.
/// Stale IDs are deleted through the Platform API. Failed retirement prevents
/// publishing a new snapshot and can be retried on restart.
pub fn start(
  path path: String,
  bindings bindings: List(Binding),
  key key: String,
  origin origin: McpOrigin,
  http http: Http,
) -> Result(Inventory, Error) {
  use _ <- result.try(require(token(key, "._-"), InvalidBinding))
  use contents <- result.try(
    read_inventory(path) |> result.replace_error(InvalidInventory),
  )
  use rows <- result.try(parse(
    body: contents,
    decoder: decode.list(row_decoder()),
    error: InvalidInventory,
  ))
  let binding_map =
    dict.from_list(
      list.map(bindings, fn(binding) { #(binding.profile, binding) }),
    )
  use _ <- result.try(require(
    list.length(rows) <= 32
      && dict.size(binding_map) == list.length(bindings)
      && unique(list.map(rows, fn(row) { row.session_id }))
      && unique(list.map(rows, fn(row) { #(row.profile, row.revision) }))
      && list.all(rows, fn(row) {
      token(row.profile, "._-")
      && token(row.revision, "._-")
      && identifier(row.session_id, "trs_")
    }),
    InvalidInventory,
  ))
  let #(current, stale) =
    list.partition(rows, fn(row) {
      case dict.get(binding_map, row.profile) {
        Ok(binding) -> row.revision == binding.revision
        Error(Nil) -> False
      }
    })
  use entries <- result.try(
    list.try_map(current, fn(row) {
      use binding <- result.try(
        dict.get(binding_map, row.profile)
        |> result.replace_error(InvalidInventory),
      )
      Ok(#(row.profile, #(binding, row.session_id)))
    }),
  )
  use _ <- result.try(require(
    list.length(entries) == list.length(bindings),
    MissingSession,
  ))
  let snapshot = Inventory(dict.from_list(entries), key)
  // No mutation until every replacement is accounted for and its remote
  // session and connected accounts match. Do not cache this verification.
  use _ <- result.try(case stale {
    [] -> Ok(Nil)
    _ ->
      list.try_fold(bindings, Nil, fn(_, binding) {
        verify_pins(inventory: snapshot, binding:, origin:, http:)
        |> result.map(fn(_) { Nil })
      })
  })
  use _ <- result.try(
    list.try_fold(stale, Nil, fn(_, row) {
      use response <- result.try(request(
        http:,
        method: Delete,
        path: sessions_path <> row.session_id,
        key:,
      ))
      case response {
        #(404, _) -> Ok(Nil)
        #(200, body) -> {
          use deleted <- result.try(parse(
            body:,
            decoder: {
              use id <- decode.field("session_id", decode.string)
              use deleted <- decode.field("deleted", decode.bool)
              decode.success(id == row.session_id && deleted)
            },
            error: InvalidResponse,
          ))
          require(deleted, InvalidResponse)
        }
        #(status, _) -> Error(UnexpectedStatus(status))
      }
    }),
  )
  Ok(snapshot)
}

/// Resolve only an exact current binding. Revalidate session policy, account
/// status and the entire MCP catalog before returning credentials. The caller
/// must still authorize each invocation against its current ingress policy and
/// run this within its bounded upstream admission pool.
pub fn resolve(
  inventory inventory: Inventory,
  binding binding: Binding,
  origin origin: McpOrigin,
  http http: Http,
  discover discover: Discover,
) -> Result(Endpoint, Error) {
  use endpoint <- result.try(verify_pins(inventory:, binding:, origin:, http:))
  use names <- result.try(
    discover(endpoint, timeout_ms) |> result.replace_error(TransportFailed),
  )
  use _ <- result.try(require(
    same_entries(names, pinned_actions(binding)),
    CatalogMismatch,
  ))
  Ok(endpoint)
}

/// Revalidate the Platform session and account pins. The caller must compare
/// the complete MCP catalog against pinned_actions before listing or dispatching.
pub fn verify_pins(
  inventory inventory: Inventory,
  binding binding: Binding,
  origin origin: McpOrigin,
  http http: Http,
) -> Result(Endpoint, Error) {
  let key = inventory.key
  use entry <- result.try(
    dict.get(inventory.bindings, binding.profile)
    |> result.replace_error(MissingSession),
  )
  let #(current, id) = entry
  use _ <- result.try(require(current == binding, MissingSession))
  use body <- result.try(get(http:, path: sessions_path <> id, key:))
  let expected_url =
    case origin {
      BackendOrigin -> api_origin
      AppOrigin -> "https://app.composio.dev"
    }
    <> "/tool_router/v3/"
    <> id
    <> "/mcp"
  use valid <- result.try(parse(
    body:,
    decoder: session_decoder(binding:, id:, url: expected_url),
    error: InvalidResponse,
  ))
  use _ <- result.try(require(valid, SessionMismatch))
  use _ <- result.try(
    list.try_fold(binding.pins, Nil, fn(_, pin) {
      use body <- result.try(get(
        http:,
        path: "/api/v3.1/connected_accounts/" <> pin.account,
        key:,
      ))
      use valid <- result.try(parse(
        body:,
        decoder: account_decoder(binding.owner, pin),
        error: InvalidResponse,
      ))
      require(valid, AccountMismatch)
    }),
  )
  Ok(Endpoint(expected_url, key))
}

/// Return the exact set of actions required in the MCP catalog.
pub fn pinned_actions(binding: Binding) -> List(String) {
  actions(binding.pins)
}

/// Bounded, TLS-verified production Platform transport.
@external(erlang, "pig_proxy_mcp_upstream_ffi", "platform_request")
pub fn production_http(
  method: Method,
  url: String,
  headers: List(#(String, String)),
  timeout: Int,
  limit: Int,
) -> Result(#(Int, String), Nil)

/// Unpack for the private upstream HTTP transport.
pub fn endpoint_key(endpoint: Endpoint) -> #(String, String) {
  #(endpoint.url, endpoint.key)
}

fn session_decoder(
  binding binding: Binding,
  id id: String,
  url url: String,
) -> decode.Decoder(Bool) {
  use actual_id <- decode.field("session_id", decode.string)
  use actual_url <- decode.subfield(["mcp", "url"], decode.string)
  use kind <- decode.subfield(["mcp", "type"], decode.string)
  use owner <- decode.subfield(["config", "user_id"], decode.string)
  use kits <- decode.subfield(
    ["config", "toolkits", "enabled"],
    decode.list(decode.string),
  )
  use tools <- decode.subfield(
    ["config", "tools"],
    decode.dict(decode.string, {
      use enabled <- decode.field("enabled", decode.list(decode.string))
      decode.success(list.sort(enabled, string.compare))
    }),
  )
  use pins <- decode.subfield(
    ["config", "connected_accounts"],
    decode.dict(decode.string, decode.list(decode.string)),
  )
  use preload <- decode.subfield(
    ["config", "preload", "tools"],
    decode.list(decode.string),
  )
  use instant <- decode.subfield(["config", "instant"], decode.bool)
  use connections <- decode.subfield(
    ["config", "manage_connections", "enabled"],
    decode.bool,
  )
  use workbench <- decode.subfield(
    ["config", "workbench", "enable"],
    decode.bool,
  )
  use proxy_workbench <- decode.subfield(
    ["config", "workbench", "proxy_execution_enabled"],
    decode.bool,
  )
  use proxy <- decode.subfield(
    ["config", "proxy_execute", "enable"],
    decode.bool,
  )
  use multi <- decode.subfield(
    ["config", "multi_account", "enable"],
    decode.bool,
  )
  use search <- decode.subfield(["config", "search", "enable"], decode.bool)
  use execute <- decode.subfield(
    ["config", "execute", "enable_multi_execute"],
    decode.bool,
  )
  decode.success(
    actual_id == id
    && actual_url == url
    && kind == "http"
    && owner == binding.owner
    && !instant
    && !connections
    && !workbench
    && !proxy_workbench
    && !proxy
    && !multi
    && !search
    && !execute
    && same_entries(preload, actions(binding.pins))
    && same_entries(kits, list.map(binding.pins, fn(pin) { pin.toolkit }))
    && tools
    == dict.from_list(
      list.map(binding.pins, fn(pin) {
        #(pin.toolkit, list.sort(pin.actions, string.compare))
      }),
    )
    && pins
    == dict.from_list(
      list.map(binding.pins, fn(pin) { #(pin.toolkit, [pin.account]) }),
    ),
  )
}

fn account_decoder(owner: String, pin: Pin) -> decode.Decoder(Bool) {
  use id <- decode.field("id", decode.string)
  use user <- decode.field("user_id", decode.string)
  use toolkit <- decode.subfield(["toolkit", "slug"], decode.string)
  use status <- decode.field("status", decode.string)
  use disabled <- decode.field("is_disabled", decode.bool)
  use auth_disabled <- decode.subfield(
    ["auth_config", "is_disabled"],
    decode.bool,
  )
  decode.success(
    id == pin.account
    && user == owner
    && toolkit == pin.toolkit
    && status == "ACTIVE"
    && !disabled
    && !auth_disabled,
  )
}

fn row_decoder() -> decode.Decoder(Row) {
  use profile <- decode.field("profile", decode.string)
  use revision <- decode.field("revision", decode.string)
  use id <- decode.field("session_id", decode.string)
  decode.success(Row(profile, revision, id))
}

fn get(
  http http: Http,
  path path: String,
  key key: String,
) -> Result(String, Error) {
  use response <- result.try(request(http:, method: Get, path:, key:))
  case response {
    #(200, body) -> Ok(body)
    #(status, _) -> Error(UnexpectedStatus(status))
  }
}

fn request(
  http http: Http,
  method method: Method,
  path path: String,
  key key: String,
) -> Result(#(Int, String), Error) {
  use _ <- result.try(require(token(key, "._-"), InvalidBinding))
  use response <- result.try(
    http(
      method,
      api_origin <> path,
      [#("x-api-key", key)],
      timeout_ms,
      max_body_bytes,
    )
    |> result.replace_error(TransportFailed),
  )
  use _ <- result.try(require(
    string.byte_size(response.1) <= max_body_bytes,
    InvalidResponse,
  ))
  Ok(response)
}

fn parse(
  body body: String,
  decoder decoder: decode.Decoder(a),
  error error: Error,
) -> Result(a, Error) {
  json.parse(body, decoder) |> result.replace_error(error)
}

fn require(condition: Bool, error: Error) -> Result(Nil, Error) {
  use <- bool.guard(when: !condition, return: Error(error))
  Ok(Nil)
}

fn actions(pins: List(Pin)) -> List(String) {
  list.flat_map(pins, fn(pin) { pin.actions })
}

fn same_entries(left: List(String), right: List(String)) -> Bool {
  list.sort(left, string.compare) == list.sort(right, string.compare)
}

fn unique(values: List(a)) -> Bool {
  list.length(values) == list.length(list.unique(values))
}

fn identifier(value: String, prefix: String) -> Bool {
  string.starts_with(value, prefix) && value != prefix && token(value, "_-")
}

fn token(value: String, extra: String) -> Bool {
  value != ""
  && string.byte_size(value) <= 256
  && list.all(string.to_graphemes(value), fn(char) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" <> extra,
      char,
    )
  })
}

@external(erlang, "pig_proxy_composio_ffi", "read_inventory")
fn read_inventory(path: String) -> Result(String, Nil)
