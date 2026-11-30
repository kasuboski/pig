//// Static MCP configuration and credential resolution.

import envoy
import gleam/bool
import gleam/dict
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/uri
import pig_proxy/mcp/composio
import pig_proxy/mcp/gateway
import pig_proxy/mcp/policy
import pig_proxy/mcp/upstream
import pig_proxy/mcp/wire
import simplifile

/// Limits attached to an authenticated profile.
pub type Profile {
  Profile(name: String, body_bytes: Int)
}

/// A configured ordinary remote MCP source.
pub opaque type Source {
  Source(name: String, url: String, bearer: Option(String))
}

/// Validated configuration and resolved credentials.
pub opaque type Settings {
  Settings(
    origins: List(String),
    grants: List(#(String, Profile, BitArray)),
    policy: policy.Policy,
    sources: List(Source),
    managed: Option(#(ManagedConfig, String)),
  )
}

/// Validated tool policy for the gateway.
pub fn tool_policy(settings: Settings) -> policy.Policy {
  settings.policy
}

/// Access server-owned upstream credentials when constructing adapters.
pub fn upstreams(
  settings: Settings,
) -> List(#(String, String, Option(String))) {
  list.map(settings.sources, fn(source) {
    #(source.name, source.url, source.bearer)
  })
}

/// Match a browser origin against the exact configured allowlist.
pub fn allows_origin(
  settings settings: Settings,
  origin origin: String,
) -> Bool {
  list.contains(settings.origins, origin)
}

/// Resolve a bearer token without returning the credential to the caller.
pub fn authenticate(
  settings settings: Settings,
  token token: String,
) -> Result(#(String, Profile), Nil) {
  use _ <- result.try(require(opaque_token(token)))
  let digest = hash(token)
  list.fold(settings.grants, Error(Nil), fn(found, grant) {
    let #(id, profile, expected) = grant
    case equal_digest(digest, expected) {
      True -> Ok(#(id, profile))
      False -> found
    }
  })
}

/// Safe startup diagnostics; these never contain configuration or credentials.
pub type Error {
  UnreadableConfig
  InvalidStructure
  InvalidConfiguration
  InvalidPolicy
  InvalidBindingActions
  InvalidGrant
  InvalidUpstream
  InvalidComposio
  DuplicateCredential
  InvalidInventory
}

/// Render a configuration error without exposing secrets.
pub fn error_message(error: Error) -> String {
  case error {
    UnreadableConfig -> "cannot read MCP configuration file"
    InvalidStructure -> "invalid MCP configuration structure"
    InvalidConfiguration ->
      "invalid MCP grants, profiles, routes, sources or origins"
    InvalidPolicy -> "invalid MCP tool policy"
    InvalidBindingActions ->
      "Composio binding actions must match granted routes"
    InvalidGrant -> "invalid MCP grant profile or missing or invalid secret"
    InvalidUpstream -> "invalid MCP upstream endpoint or secret"
    InvalidComposio -> "invalid Composio configuration or project key"
    DuplicateCredential -> "MCP ingress credentials must be distinct"
    InvalidInventory -> "cannot initialize Composio session inventory"
  }
}

/// Load the optional operator file. An explicitly set invalid path fails startup.
pub fn from_env() -> Result(Option(Settings), Error) {
  case envoy.get("PIG_PROXY_MCP_CONFIG") {
    Error(Nil) -> Ok(None)
    Ok(path) -> {
      use contents <- result.try(
        simplifile.read(path)
        |> result.replace_error(UnreadableConfig),
      )
      result.map(parse(contents, envoy.get), Some)
    }
  }
}

type FileConfig {
  FileConfig(
    origins: List(String),
    grants: List(Grant),
    profiles: List(#(Profile, List(String))),
    sources: List(#(String, String, Option(String))),
    routes: List(policy.Route),
    managed: Option(ManagedConfig),
  )
}

type ManagedConfig {
  ManagedConfig(
    source: String,
    key_env: String,
    inventory: String,
    origin: composio.McpOrigin,
    bindings: List(ManagedBinding),
  )
}

type ManagedBinding {
  ManagedBinding(profile: String, id: String, binding: composio.Binding)
}

type Grant {
  Grant(id: String, profile: String, secret_env: String)
}

/// Decode and validate static configuration using a named secret resolver.
pub fn parse(
  contents: String,
  secret: fn(String) -> Result(String, Nil),
) -> Result(Settings, Error) {
  use config <- result.try(
    json.parse(contents, file_decoder())
    |> result.replace_error(InvalidStructure),
  )
  let ids = list.map(config.grants, fn(grant) { grant.id })
  let source_names = list.map(config.sources, fn(source) { source.0 })
  let bindings = case config.managed {
    None -> []
    Some(managed) -> managed.bindings
  }
  let ingress_refs = list.map(config.grants, fn(grant) { grant.secret_env })
  use _ <- result.try(
    require(
      ids != []
      && distinct_ids(ids)
      && distinct_ids(source_names)
      && list.length(ingress_refs) == list.length(list.unique(ingress_refs))
      && list.all(ingress_refs, env_name)
      && list.all(config.origins, valid_origin)
      && list.all(config.profiles, valid_profile)
      && list.all(config.routes, valid_route(_, source_names, config.managed)),
    )
    |> result.replace_error(InvalidConfiguration),
  )
  use validated_policy <- result.try(
    policy.validate(
      config.routes,
      list.map(config.profiles, fn(entry) {
        let #(profile, tools) = entry
        let allowed_bindings =
          list.filter_map(bindings, fn(binding) {
            case binding.profile == profile.name {
              True -> Ok(binding.id)
              False -> Error(Nil)
            }
          })
        policy.Profile(profile.name, tools, allowed_bindings)
      }),
    )
    |> result.replace_error(InvalidPolicy),
  )
  use _ <- result.try(
    require(
      list.all(bindings, fn(binding) {
        list.any(config.grants, fn(grant) { grant.profile == binding.profile })
        && exact_binding_actions(binding, validated_policy)
      }),
    )
    |> result.replace_error(InvalidBindingActions),
  )
  use grants <- result.try(
    list.try_map(config.grants, fn(grant) {
      use entry <- result.try(
        list.find(config.profiles, fn(entry) { entry.0.name == grant.profile }),
      )
      use token <- result.try(secret(grant.secret_env))
      use _ <- result.try(require(opaque_token(token)))
      Ok(#(grant.id, entry.0, hash(token)))
    })
    |> result.replace_error(InvalidGrant),
  )
  let digests = list.map(grants, fn(grant) { grant.2 })
  use sources <- result.try(
    list.try_map(config.sources, fn(source) {
      let #(name, url, reference) = source
      use _ <- result.try(require(valid_endpoint(url)))
      case reference {
        None -> Ok(Source(name, url, None))
        Some(key) -> {
          use _ <- result.try(require(
            env_name(key) && !list.contains(ingress_refs, key),
          ))
          use value <- result.try(secret(key))
          use _ <- result.try(require(
            valid_bearer(value) && !list.contains(digests, hash(value)),
          ))
          Ok(Source(name, url, Some(value)))
        }
      }
    })
    |> result.replace_error(InvalidUpstream),
  )
  use managed <- result.try(
    case config.managed {
      None -> Ok(None)
      Some(managed) -> {
        use _ <- result.try(require(
          identifier(managed.source)
          && !list.contains(source_names, managed.source)
          && list.length(source_names) < 16
          && managed.inventory != ""
          && managed.bindings != []
          && list.length(managed.bindings) <= 32
          && distinct_ids(list.map(bindings, fn(binding) { binding.profile }))
          && env_name(managed.key_env)
          && !list.contains(ingress_refs, managed.key_env)
          && !list.any(config.sources, fn(source) {
            source.2 == Some(managed.key_env)
          }),
        ))
        use key <- result.try(secret(managed.key_env))
        use _ <- result.try(require(
          !list.contains(digests, hash(key))
          && !list.any(sources, fn(source) { source.bearer == Some(key) }),
        ))
        Ok(Some(#(managed, key)))
      }
    }
    |> result.replace_error(InvalidComposio),
  )
  use <- bool.guard(
    when: list.length(digests) != list.length(list.unique(digests)),
    return: Error(DuplicateCredential),
  )
  Ok(Settings(config.origins, grants, validated_policy, sources, managed))
}

fn require(condition: Bool) -> Result(Nil, Nil) {
  use <- bool.guard(when: !condition, return: Error(Nil))
  Ok(Nil)
}

fn distinct_ids(values: List(String)) -> Bool {
  list.all(values, identifier)
  && list.length(values) == list.length(list.unique(values))
}

fn valid_profile(entry: #(Profile, List(String))) -> Bool {
  let #(profile, tools) = entry
  identifier(profile.name)
  && profile.body_bytes > 0
  && profile.body_bytes <= 262_144
  && list.length(tools) <= 100
  && distinct_ids(tools)
}

fn valid_origin(origin: String) -> Bool {
  case uri.parse(origin) {
    Ok(uri.Uri(Some("https"), None, Some(host), port, "", None, None) as parsed) ->
      valid_host(host, port) && uri.origin(parsed) == Ok(origin)
    _ -> False
  }
}

fn valid_endpoint(url: String) -> Bool {
  case uri.parse(url) {
    Ok(uri.Uri(Some("https"), None, Some(host), port, _, None, None)) ->
      valid_host(host, port) && safe_url(url)
    _ -> False
  }
}

fn valid_host(host: String, port: Option(Int)) -> Bool {
  dns_host(host)
  && case port {
    None -> True
    Some(port) -> port > 0 && port <= 65_535
  }
}

fn file_decoder() -> Decoder(FileConfig) {
  use <- exact_keys([
    "origins",
    "grants",
    "profiles",
    "sources",
    "routes",
    "composio",
  ])
  use origins <- decode.field("origins", decode.list(decode.string))
  use grants <- decode.field("grants", decode.list(grant_decoder()))
  use profiles <- decode.field("profiles", decode.list(profile_decoder()))
  use sources <- decode.field("sources", decode.list(source_decoder()))
  use routes <- decode.field("routes", decode.list(route_decoder()))
  use managed <- decode.optional_field(
    "composio",
    None,
    decode.optional(managed_decoder()),
  )
  decode.success(FileConfig(origins, grants, profiles, sources, routes, managed))
}

fn grant_decoder() -> Decoder(Grant) {
  use <- exact_keys(["id", "profile", "secret_env"])
  use id <- decode.field("id", decode.string)
  use profile <- decode.field("profile", decode.string)
  use secret_env <- decode.field("secret_env", decode.string)
  decode.success(Grant(id, profile, secret_env))
}

fn profile_decoder() -> Decoder(#(Profile, List(String))) {
  use <- exact_keys(["name", "body_bytes", "tools"])
  use name <- decode.field("name", decode.string)
  use body_bytes <- decode.field("body_bytes", decode.int)
  use tools <- decode.field("tools", decode.list(decode.string))
  decode.success(#(Profile(name, body_bytes), tools))
}

fn source_decoder() -> Decoder(#(String, String, Option(String))) {
  use <- exact_keys(["name", "url", "bearer_env"])
  use name <- decode.field("name", decode.string)
  use url <- decode.field("url", decode.string)
  use bearer <- decode.field("bearer_env", decode.optional(decode.string))
  decode.success(#(name, url, bearer))
}

fn route_decoder() -> Decoder(policy.Route) {
  use <- exact_keys(["profile", "name", "source", "upstream_name", "binding"])
  use profile <- decode.field("profile", decode.string)
  use name <- decode.field("name", decode.string)
  use source <- decode.field("source", decode.string)
  use upstream_name <- decode.field("upstream_name", decode.string)
  use binding <- decode.optional_field(
    "binding",
    None,
    decode.map(decode.string, Some),
  )
  decode.success(case binding {
    None -> policy.Ordinary(profile, name, source, upstream_name)
    Some(id) -> policy.Pinned(profile, name, source, upstream_name, id)
  })
}

fn managed_decoder() -> Decoder(ManagedConfig) {
  use <- exact_keys(["source", "key_env", "inventory", "origin", "bindings"])
  use source <- decode.field("source", decode.string)
  use key_env <- decode.field("key_env", decode.string)
  use inventory <- decode.field("inventory", decode.string)
  use origin <- decode.field(
    "origin",
    decode.then(decode.string, fn(origin) {
      case origin {
        "backend" -> decode.success(composio.BackendOrigin)
        "app" -> decode.success(composio.AppOrigin)
        _ -> decode.failure(composio.BackendOrigin, "Composio origin")
      }
    }),
  )
  use bindings <- decode.field("bindings", decode.list(binding_decoder()))
  case list.try_map(bindings, fn(binding) { binding }) {
    Ok(bindings) ->
      decode.success(ManagedConfig(source, key_env, inventory, origin, bindings))
    Error(Nil) ->
      decode.failure(
        ManagedConfig(source, key_env, inventory, origin, []),
        "valid Composio bindings",
      )
  }
}

fn binding_decoder() -> Decoder(Result(ManagedBinding, Nil)) {
  use <- exact_keys(["profile", "id", "revision", "owner", "pins"])
  use profile <- decode.field("profile", decode.string)
  use id <- decode.field("id", decode.string)
  use revision <- decode.field("revision", decode.string)
  use owner <- decode.field("owner", decode.string)
  use pins <- decode.field("pins", decode.list(pin_decoder()))
  decode.success({
    use _ <- result.try(require(identifier(id)))
    use binding <- result.try(
      composio.binding(profile, revision, owner, pins)
      |> result.replace_error(Nil),
    )
    Ok(ManagedBinding(profile, id, binding))
  })
}

fn pin_decoder() -> Decoder(composio.Pin) {
  use <- exact_keys(["toolkit", "account", "actions"])
  use toolkit <- decode.field("toolkit", decode.string)
  use account <- decode.field("account", decode.string)
  use actions <- decode.field("actions", decode.list(decode.string))
  decode.success(composio.Pin(toolkit, account, actions))
}

fn exact_binding_actions(
  binding: ManagedBinding,
  policy: policy.Policy,
) -> Bool {
  let granted =
    policy.authorized_routes(policy, binding.profile)
    |> list.filter_map(fn(route) {
      case route {
        policy.Pinned(_, _, _, action, id) if id == binding.id -> Ok(action)
        _ -> Error(Nil)
      }
    })
  set.from_list(granted)
  == set.from_list(composio.pinned_actions(binding.binding))
}

fn valid_route(
  route route: policy.Route,
  ordinary ordinary: List(String),
  managed managed: Option(ManagedConfig),
) -> Bool {
  case route, managed {
    policy.Ordinary(_, name, source, action), _ ->
      identifier(name) && identifier(action) && list.contains(ordinary, source)
    policy.Pinned(profile, name, source, action, id), Some(managed) ->
      identifier(name)
      && source == managed.source
      && list.any(managed.bindings, fn(binding) {
        binding.profile == profile
        && binding.id == id
        && list.contains(composio.pinned_actions(binding.binding), action)
      })
    _, _ -> False
  }
}

/// Reconcile the private inventory and construct the profile-scoped adapter.
pub fn managed_upstreams(
  settings settings: Settings,
  http http: composio.Http,
) -> Result(List(gateway.Source), Error) {
  case settings.managed {
    None -> Ok([])
    Some(#(config, key)) -> {
      use inventory <- result.try(
        composio.start(
          config.inventory,
          list.map(config.bindings, fn(binding) { binding.binding }),
          key,
          config.origin,
          http,
        )
        |> result.replace_error(InvalidInventory),
      )
      Ok([
        gateway.Managed(config.source, fn(profile, id) {
          use binding <- result.try(
            list.find(config.bindings, fn(binding) {
              binding.profile == profile && binding.id == id
            })
            |> result.replace_error(upstream.Unavailable),
          )
          use verified <- result.try(
            composio.verify_pins(
              inventory,
              binding.binding,
              config.origin,
              http,
            )
            |> result.replace_error(upstream.Unavailable),
          )
          let #(url, key) = composio.endpoint_key(verified)
          use endpoint <- result.try(upstream.endpoint_with_revision(
            url,
            upstream.Header("x-api-key", key),
            wire.Stateless2025,
          ))
          Ok(gateway.ManagedEndpoint(
            endpoint,
            composio.pinned_actions(binding.binding),
          ))
        }),
      ])
    }
  }
}

fn exact_keys(keys: List(String), next: fn() -> Decoder(a)) -> Decoder(a) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  case list.all(dict.keys(fields), fn(key) { list.contains(keys, key) }) {
    True -> next()
    False ->
      decode.then(decode.failure(Nil, "supported MCP settings"), fn(_) {
        next()
      })
  }
}

@external(erlang, "pig_proxy_mcp_settings_ffi", "identifier")
fn identifier(value: String) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "opaque_token")
fn opaque_token(value: String) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "valid_bearer")
fn valid_bearer(value: String) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "safe_url")
fn safe_url(value: String) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "hash")
fn hash(value: String) -> BitArray

@external(erlang, "crypto", "hash_equals")
fn equal_digest(left: BitArray, right: BitArray) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "env_name")
fn env_name(value: String) -> Bool

@external(erlang, "pig_proxy_mcp_settings_ffi", "dns_host")
fn dns_host(value: String) -> Bool
