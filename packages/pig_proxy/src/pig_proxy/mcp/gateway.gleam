//// Profile-scoped discovery and dispatch through the same upstream snapshot.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pig_proxy/mcp/policy
import pig_proxy/mcp/upstream.{type Endpoint, type Failure, type Tool}

/// A source occupies a separate admission pool within the gateway.
pub type Source {
  Ordinary(name: String, endpoint: Endpoint)
  Managed(name: String, resolve: ManagedResolver)
}

/// Resolve a pinned endpoint for the exact profile and binding.
/// The resolver attests to current pin readiness and supplies the complete
/// expected set of executable actions for that endpoint.
pub type ManagedResolver =
  fn(String, String) -> Result(ManagedEndpoint, Failure)

/// The endpoint and exact expected executable catalog for a managed binding.
pub type ManagedEndpoint {
  ManagedEndpoint(endpoint: Endpoint, expected_actions: List(String))
}

/// Discovery data and source identifiers suitable for operator diagnostics.
pub type Catalog {
  Catalog(tools: List(Tool), degraded_sources: List(String))
}

/// Gateway construction errors.
pub type ConfigError {
  InvalidSources
}

/// Call failures for ingress to map to sanitized protocol errors.
pub type CallError {
  Denied
  Upstream(Failure)
}

/// The immutable policy and per-source admission state.
pub opaque type Gateway {
  Gateway(policy: policy.Policy, sources: List(#(String, Source, Slots)))
}

type Key {
  Key(source: String, binding: String)
}

type Operation {
  Discover
  Invoke
}

type Slots

/// Configure at most 16 sources with two concurrent operations per source.
pub fn new(
  policy policy: policy.Policy,
  sources sources: List(Source),
) -> Result(Gateway, ConfigError) {
  let names = list.map(sources, source_name)
  case
    list.length(names) > 16
    || list.contains(names, "")
    || list.length(names) != list.length(list.unique(names))
    || !list.all(policy.profile_names(policy), fn(profile) {
      valid_profile(policy:, profile:, sources:)
    })
  {
    True -> Error(InvalidSources)
    False ->
      Ok(Gateway(
        policy,
        list.map(sources, fn(source) {
          #(source_name(source), source, new_slots())
        }),
      ))
  }
}

/// List the authorized profile's available tools in public-name order.
/// Each source/binding has an independent share of the discovery budget.
pub fn catalog(gateway gateway: Gateway, profile profile: String) -> Catalog {
  let Gateway(policy, _) = gateway
  let routes = policy.authorized_routes(policy, profile)
  let keys = list.unique(list.map(routes, route_key))
  // Partition before fan-out: one slow or over-budget source cannot spend
  // another source's allowance. An empty profile never starts a worker.
  let allowance = upstream.catalog_bytes / list.length(keys)
  let snapshots =
    parallel(keys, fn(key) {
      let names =
        routes
        |> list.filter(fn(route) { route_key(route) == key })
        |> list.map(upstream_name)
      #(
        key,
        with_source(
          gateway,
          profile,
          key,
          Discover,
          allowance,
          names,
          fn(_, tools) {
            // Aliases are cheap here but ingress encodes a separate schema
            // for each public name. Charge retained bytes per visible copy.
            let projected =
              list.fold(tools, 0, fn(sum, tool) {
                let output = case tool.output_schema {
                  Some(schema) -> string.byte_size(schema)
                  None -> 0
                }
                let bytes =
                  string.byte_size(tool.description)
                  + string.byte_size(tool.input_schema)
                  + output
                sum + bytes * list.count(names, fn(name) { name == tool.name })
              })
            case projected <= allowance {
              True -> Ok(tools)
              False -> Error(upstream.InvalidResponse)
            }
          },
        ),
      )
    })
  let #(entries, degraded) =
    list.fold(snapshots, #([], []), fn(acc, snapshot) {
      let #(key, outcome) = snapshot
      // Listing reports failed source names, not upstream failure details.
      case option.from_result(outcome) {
        Some(tools) -> #(
          list.append(acc.0, list.map(tools, fn(tool) { entry(key, tool) })),
          acc.1,
        )
        None -> #(acc.0, [key.source, ..acc.1])
      }
    })
  let tools =
    policy.visible(policy, profile, list.map(entries, fn(item) { item.0 }))
    |> list.filter_map(fn(visible) {
      let policy.Tool(name, ..) = visible
      use route <- result.try(policy.authorize(policy, profile, name))
      let key = route_key(route)
      case
        list.find(entries, fn(item) {
          let #(#(source, binding, _), tool) = item
          source == key.source
          && binding == key.binding
          && tool.name == upstream_name(route)
        })
      {
        Ok(#(_, tool)) -> Ok(upstream.Tool(..tool, name: name))
        Error(_) -> Error(policy.InvalidReference(name))
      }
    })
  let degraded = list.unique(list.reverse(degraded))
  observe_catalog(profile, list.length(tools), list.length(degraded))
  Catalog(tools, degraded)
}

/// Authorize before any upstream I/O, then resolve and call the same endpoint.
pub fn call(
  gateway gateway: Gateway,
  profile profile: String,
  name name: String,
  arguments arguments: String,
) -> Result(String, CallError) {
  let Gateway(policy, _) = gateway
  let authorization = policy.authorize(policy, profile, name)
  use route <- result.try(case authorization {
    Error(_) -> {
      observe_authorization(profile, False)
      Error(Denied)
    }
    Ok(route) -> {
      observe_authorization(profile, True)
      Ok(route)
    }
  })
  let key = route_key(route)
  with_source(
    gateway,
    profile,
    key,
    Invoke,
    upstream.catalog_bytes,
    [upstream_name(route)],
    fn(endpoint, tools) {
      let entries = list.map(tools, fn(tool) { entry(key, tool).0 })
      case policy.resolve_call(policy, profile, name, entries) {
        Error(_) -> Error(upstream.Unavailable)
        Ok(#(_, policy.Tool(resolved_name, ..))) -> {
          use tool <- result.try(result.replace_error(
            list.find(tools, fn(tool) { tool.name == resolved_name }),
            upstream.Unavailable,
          ))
          upstream.call(endpoint, tool, arguments)
        }
      }
    },
  )
  |> result.map_error(Upstream)
}

fn with_source(
  gateway: Gateway,
  profile: String,
  key: Key,
  operation: Operation,
  allowance: Int,
  retain: List(String),
  run: fn(Endpoint, List(Tool)) -> Result(a, Failure),
) -> Result(a, Failure) {
  let Gateway(_, sources) = gateway
  use #(_, source, slots) <- result.try(result.replace_error(
    list.find(sources, fn(item) { item.0 == key.source }),
    upstream.Unavailable,
  ))
  use <- observe_source(operation, key.source, profile)
  let timeout = case operation {
    Discover -> 5000
    Invoke -> 30_000
  }
  use <- bounded(slots, timeout)
  use resolved <- result.try(resolve_endpoint(
    source:,
    profile:,
    binding: key.binding,
  ))
  let #(endpoint, expected) = resolved
  use #(names, tools) <- result.try(upstream.selected_catalog(
    endpoint,
    allowance,
    retain,
  ))
  case expected {
    None -> run(endpoint, tools)
    Some(actions) -> {
      case
        list.length(names) == list.length(actions)
        && list.length(list.unique(actions)) == list.length(actions)
        && list.all(names, fn(name) { list.contains(actions, name) })
      {
        True -> run(endpoint, tools)
        False -> Error(upstream.InvalidResponse)
      }
    }
  }
}

fn resolve_endpoint(
  source source: Source,
  profile profile: String,
  binding binding: String,
) -> Result(#(Endpoint, Option(List(String))), Failure) {
  case source, binding {
    Ordinary(_, endpoint), "" -> Ok(#(endpoint, None))
    Managed(_, resolve), binding if binding != "" -> {
      use ManagedEndpoint(endpoint, expected) <- result.try(resolve(
        profile,
        binding,
      ))
      Ok(#(endpoint, Some(expected)))
    }
    _, _ -> Error(upstream.Unavailable)
  }
}

fn entry(key: Key, tool: Tool) -> #(#(String, String, policy.Tool), Tool) {
  #(
    #(
      key.source,
      key.binding,
      policy.Tool(tool.name, tool.description, tool.input_schema),
    ),
    tool,
  )
}

fn source_name(source: Source) -> String {
  case source {
    Ordinary(name, _) | Managed(name, _) -> name
  }
}

fn route_key(route: policy.Route) -> Key {
  case route {
    policy.Ordinary(_, _, source, _) -> Key(source, "")
    policy.Pinned(_, _, source, _, binding) -> Key(source, binding)
  }
}

fn upstream_name(route: policy.Route) -> String {
  case route {
    policy.Ordinary(_, _, _, name) | policy.Pinned(_, _, _, name, _) -> name
  }
}

@external(erlang, "pig_proxy_mcp_upstream_ffi", "new_slots")
fn new_slots() -> Slots

@external(erlang, "pig_proxy_mcp_upstream_ffi", "bounded")
fn bounded(
  slots: Slots,
  timeout: Int,
  run: fn() -> Result(a, Failure),
) -> Result(a, Failure)

fn valid_profile(
  policy policy: policy.Policy,
  profile profile: String,
  sources sources: List(Source),
) -> Bool {
  let routes = policy.authorized_routes(policy, profile)
  let keys = list.unique(list.map(routes, route_key))
  list.length(routes) <= 100
  && list.length(keys) <= 16
  && list.all(keys, fn(key) {
    list.any(sources, fn(source) {
      case source {
        Ordinary(name, _) -> name == key.source && key.binding == ""
        Managed(name, _) -> name == key.source && key.binding != ""
      }
    })
  })
}

@external(erlang, "pig_proxy_mcp_upstream_ffi", "parallel")
fn parallel(items: List(a), run: fn(a) -> b) -> List(b)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "observe_source")
fn observe_source(
  operation: Operation,
  source: String,
  profile: String,
  run: fn() -> Result(a, Failure),
) -> Result(a, Failure)

@external(erlang, "pig_proxy_mcp_upstream_ffi", "observe_authorization")
fn observe_authorization(profile: String, allowed: Bool) -> Nil

@external(erlang, "pig_proxy_mcp_upstream_ffi", "observe_catalog")
fn observe_catalog(profile: String, tools: Int, degraded: Int) -> Nil
