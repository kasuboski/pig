//// Profile-scoped MCP route and catalog policy.

import gleam/bool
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
  routes routes: List(Route),
  profiles profiles: List(Profile),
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
      use <- bool.guard(when: duplicate, return: Error(DuplicateName(name)))
      use Profile(_, _, bindings) <- result.try(find_profile(
        profiles:,
        profile:,
        name:,
      ))
      use _ <- result.try(check_binding(route, bindings))
      validate_routes(rest, profiles)
    }
  }
}

pub fn authorize(
  policy policy: Policy,
  profile profile: String,
  name name: String,
) -> Result(Route, PolicyError) {
  let Policy(routes, profiles) = policy
  use Profile(_, allowed, bindings) <- result.try(find_profile(
    profiles:,
    profile:,
    name:,
  ))
  use <- bool.guard(
    when: !list.contains(allowed, name),
    return: Error(InvalidReference(name)),
  )
  use route <- result.try(
    list.find(routes, fn(route) {
      route_profile(route) == profile && route_name(route) == name
    })
    |> result.replace_error(InvalidReference(name)),
  )
  use _ <- result.try(check_binding(route, bindings))
  Ok(route)
}

fn find_profile(
  profiles profiles: List(Profile),
  profile profile: String,
  name name: String,
) -> Result(Profile, PolicyError) {
  list.find(profiles, fn(candidate) {
    let Profile(n, _, _) = candidate
    n == profile
  })
  |> result.replace_error(InvalidReference(name))
}

fn check_binding(
  route: Route,
  bindings: List(String),
) -> Result(Nil, PolicyError) {
  case route {
    Ordinary(_, _, _, _) -> Ok(Nil)
    Pinned(_, name, _, _, binding) -> {
      use <- bool.guard(
        when: binding == "" || !list.contains(bindings, binding),
        return: Error(InvalidReference(name)),
      )
      Ok(Nil)
    }
  }
}

pub fn resolve_call(
  policy policy: Policy,
  profile profile: String,
  name name: String,
  tools tools: List(#(String, String, Tool)),
) -> Result(#(Route, Tool), PolicyError) {
  use route <- result.try(authorize(policy:, profile:, name:))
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
  policy policy: Policy,
  profile profile: String,
  tools tools: List(#(String, String, Tool)),
) -> List(Tool) {
  let Policy(routes, _) = policy
  list.fold(
    list.filter(routes, fn(route) { route_profile(route) == profile }),
    [],
    fn(acc, route) {
      case
        option.from_result(resolve_call(
          policy:,
          profile:,
          name: route_name(route),
          tools:,
        ))
      {
        None -> acc
        Some(#(authorized_route, Tool(_, description, schema))) -> [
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
pub fn authorized_routes(
  policy policy: Policy,
  profile profile: String,
) -> List(Route) {
  let Policy(routes, _) = policy
  list.filter(routes, fn(route) {
    route_profile(route) == profile
    && authorize(policy:, profile:, name: route_name(route)) == Ok(route)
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
