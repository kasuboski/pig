//// Profile-scoped MCP route and catalog policy.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Route {
  Ordinary(
    profile: String,
    public_name: String,
    source: String,
    upstream_name: String,
  )
  Pinned(
    profile: String,
    public_name: String,
    source: String,
    upstream_name: String,
    binding: String,
  )
}

pub type Tool {
  Tool(name: String, description: String, schema: String)
}

pub type Profile {
  Profile(name: String, allowed: List(String), bindings: List(String))
}

pub type PolicyError {
  DuplicateName(String)
  InvalidReference(String)
}

pub opaque type Policy {
  Policy(routes: List(Route), profiles: List(Profile))
}

pub fn validate(
  routes: List(Route),
  profiles: List(Profile),
) -> Result(Policy, PolicyError) {
  let profile_names =
    list.map(profiles, fn(p) {
      let Profile(n, _, _) = p
      n
    })
  case list.length(profile_names) != list.length(list.unique(profile_names)) {
    True -> Error(DuplicateName("profile"))
    False ->
      case validate_profiles(profiles, routes) {
        Error(error) -> Error(error)
        Ok(Nil) ->
          case validate_routes(routes, profiles) {
            Ok(Nil) -> Ok(Policy(routes, profiles))
            Error(error) -> Error(error)
          }
      }
  }
}

fn validate_profiles(
  profiles: List(Profile),
  routes: List(Route),
) -> Result(Nil, PolicyError) {
  case profiles {
    [] -> Ok(Nil)
    [Profile(name, allowed, _), ..rest] ->
      case
        name == ""
        || list.any(allowed, fn(a) {
          a == ""
          || !list.any(routes, fn(r) {
            route_profile(r) == name && route_name(r) == a
          })
        })
      {
        True -> Error(InvalidReference(name))
        False -> validate_profiles(rest, routes)
      }
  }
}

fn validate_routes(
  routes: List(Route),
  profiles: List(Profile),
) -> Result(Nil, PolicyError) {
  case routes {
    [] -> Ok(Nil)
    [route, ..rest] -> {
      let profile = route_profile(route)
      let name = route_name(route)
      let duplicate =
        list.any(rest, fn(other) {
          route_profile(other) == profile && route_name(other) == name
        })
      let profile_record =
        list.find(profiles, fn(p) {
          let Profile(n, _, _) = p
          n == profile
        })
      case duplicate {
        True -> Error(DuplicateName(name))
        False ->
          case profile_record {
            Error(_) -> Error(InvalidReference(name))
            Ok(Profile(_, _, bindings)) ->
              case route {
                Pinned(_, _, _, _, binding) ->
                  case binding == "" || !list.contains(bindings, binding) {
                    True -> Error(InvalidReference(name))
                    False -> validate_routes(rest, profiles)
                  }
                Ordinary(_, _, _, _) -> validate_routes(rest, profiles)
              }
          }
      }
    }
  }
}

pub fn authorize(
  policy: Policy,
  profile: String,
  name: String,
) -> Result(Route, PolicyError) {
  let Policy(routes, profiles) = policy
  case
    list.find(profiles, fn(p) {
      let Profile(n, _, _) = p
      n == profile
    })
  {
    Error(_) -> Error(InvalidReference(name))
    Ok(Profile(_, allowed, bindings)) ->
      case list.contains(allowed, name) {
        False -> Error(InvalidReference(name))
        True ->
          case
            list.find(routes, fn(r) {
              route_profile(r) == profile && route_name(r) == name
            })
          {
            Error(_) -> Error(InvalidReference(name))
            Ok(r) ->
              case r {
                Pinned(_, _, _, _, b) ->
                  case list.contains(bindings, b) {
                    True -> Ok(r)
                    False -> Error(InvalidReference(name))
                  }
                _ -> Ok(r)
              }
          }
      }
  }
}

pub fn resolve_call(
  policy: Policy,
  profile: String,
  name: String,
  tools: List(#(String, String, Tool)),
) -> Result(#(Route, Tool), PolicyError) {
  use route <- result.try(authorize(policy, profile, name))
  case exact_tool(route, tools) {
    Some(tool) -> Ok(#(route, tool))
    None -> Error(InvalidReference(name))
  }
}

fn exact_tool(
  route: Route,
  tools: List(#(String, String, Tool)),
) -> Option(Tool) {
  case
    list.filter(tools, fn(entry) {
      let #(source, binding, Tool(name, _, _)) = entry
      source == route_source(route)
      && binding == route_binding(route)
      && name == route_upstream(route)
    })
  {
    [#(_, _, tool)] -> Some(tool)
    _ -> None
  }
}

pub fn visible(
  policy: Policy,
  profile: String,
  tools: List(#(String, String, Tool)),
) -> List(Tool) {
  let Policy(routes, _) = policy
  list.fold(
    list.filter(routes, fn(route) { route_profile(route) == profile }),
    [],
    fn(acc, route) {
      case resolve_call(policy, profile, route_name(route), tools) {
        Error(_) -> acc
        Ok(#(authorized_route, Tool(_, description, schema))) -> [
          Tool(route_name(authorized_route), description, schema),
          ..acc
        ]
      }
    },
  )
  |> list.sort(fn(a, b) {
    let Tool(an, _, _) = a
    let Tool(bn, _, _) = b
    string.compare(an, bn)
  })
}

fn route_name(r: Route) -> String {
  case r {
    Ordinary(_, n, _, _) -> n
    Pinned(_, n, _, _, _) -> n
  }
}

fn route_profile(r: Route) -> String {
  case r {
    Ordinary(p, _, _, _) -> p
    Pinned(p, _, _, _, _) -> p
  }
}

fn route_source(r: Route) -> String {
  case r {
    Ordinary(_, _, s, _) -> s
    Pinned(_, _, s, _, _) -> s
  }
}

fn route_upstream(r: Route) -> String {
  case r {
    Ordinary(_, _, _, n) -> n
    Pinned(_, _, _, n, _) -> n
  }
}

fn route_binding(r: Route) -> String {
  case r {
    Ordinary(_, _, _, _) -> ""
    Pinned(_, _, _, _, b) -> b
  }
}

/// Return the exact routes granted to the profile for source discovery.
pub fn authorized_routes(policy: Policy, profile: String) -> List(Route) {
  let Policy(routes, _) = policy
  list.filter(routes, fn(route) {
    route_profile(route) == profile
    && authorize(policy, profile, route_name(route)) == Ok(route)
  })
}

/// Enumerate configured profiles for gateway configuration validation.
pub fn profile_names(policy: Policy) -> List(String) {
  let Policy(_, profiles) = policy
  list.map(profiles, fn(profile) {
    let Profile(name, _, _) = profile
    name
  })
}
