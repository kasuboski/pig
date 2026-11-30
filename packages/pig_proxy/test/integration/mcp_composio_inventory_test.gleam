//// Real inventory file and permissions; Platform responses are local fixtures.

import envoy
import gleam/io
import gleam/list
import gleam/string
import pig_proxy/mcp/composio
import pig_proxy/mcp/gateway
import pig_proxy/mcp/policy
import pig_proxy/mcp/settings
import pig_proxy/mcp/upstream
import simplifile

const action = "GITHUB_GET_AN_ISSUE"

const key = "fixture-key"

const url = "https://app.composio.dev/tool_router/v3/trs_fixture/mcp"

const current = "{\"profile\":\"work\",\"revision\":\"2\",\"session_id\":\"trs_fixture\"}"

const stale = "{\"profile\":\"work\",\"revision\":\"1\",\"session_id\":\"trs_retired\"}"

const personal = "{\"profile\":\"personal\",\"revision\":\"2\",\"session_id\":\"trs_personal\"}"

fn gated(run: fn() -> Nil) {
  case envoy.get("PIG_RUN_MODEL_CATALOG_INTEGRATION") {
    Ok("1") -> run()
    _ ->
      io.println(
        "[SKIP] Composio private inventory (run mise run test-integration-catalog)",
      )
  }
}

@external(erlang, "pig_proxy_composio_test_ffi", "with_inventory")
fn with_inventory(contents: String, mode: Int, run: fn(String) -> a) -> a

fn binding(profile, owner, account) {
  let assert Ok(binding) =
    composio.binding(profile, "2", owner, [
      composio.Pin("github", account, [action]),
    ])
  binding
}

fn platform_fixture(method, endpoint, headers, timeout, bound) {
  assert method == composio.Get
  assert headers == [#("x-api-key", key)]
  assert timeout > 0 && bound > 0
  case endpoint {
    "https://backend.composio.dev/api/v3.1/tool_router/session/trs_fixture" -> {
      let assert Ok(body) = simplifile.read("test_data/composio/session.json")
      Ok(#(200, body))
    }
    "https://backend.composio.dev/api/v3.1/connected_accounts/ca_fixture" -> {
      let assert Ok(body) = simplifile.read("test_data/composio/account.json")
      Ok(#(200, body))
    }
    _ -> Ok(#(404, ""))
  }
}

pub fn rotation_preflight_never_mutates_on_missing_replacements_test() {
  use <- gated
  let bindings = [
    binding("work", "workspace:user", "ca_fixture"),
    binding("personal", "personal:user", "ca_personal"),
  ]
  // An entire current mapping is required before even the first GET.
  with_inventory("[" <> stale <> "," <> current <> "]", 0o600, fn(path) {
    assert composio.start(
        path,
        bindings,
        key,
        composio.AppOrigin,
        fn(_, _, _, _, _) { panic },
      )
      == Error(composio.MissingSession)
  })
  // The first replacement is valid. Its stale predecessor must survive
  // a missing second replacement (the injected transport rejects any DELETE).
  with_inventory(
    "[" <> stale <> "," <> current <> "," <> personal <> "]",
    0o600,
    fn(path) {
      assert composio.start(
          path,
          bindings,
          key,
          composio.AppOrigin,
          platform_fixture,
        )
        == Error(composio.UnexpectedStatus(404))
    },
  )
}

pub fn wrong_remote_identity_never_retires_stale_session_test() {
  use <- gated
  with_inventory("[" <> stale <> "," <> current <> "]", 0o600, fn(path) {
    let bindings = [binding("work", "workspace:user", "ca_fixture")]
    let get_only = fn(method, endpoint, headers, timeout, bound) {
      let assert Ok(#(status, body)) =
        platform_fixture(method, endpoint, headers, timeout, bound)
      case string.contains(endpoint, "connected_accounts") {
        True ->
          Ok(#(status, string.replace(body, "workspace:user", "wrong-user")))
        False -> Ok(#(status, body))
      }
    }
    assert composio.start(path, bindings, key, composio.AppOrigin, get_only)
      == Error(composio.AccountMismatch)
  })
}

pub fn retired_session_must_be_deleted_before_activation_test() {
  use <- gated
  let bindings = [binding("work", "workspace:user", "ca_fixture")]
  with_inventory("[" <> stale <> "," <> current <> "]", 0o600, fn(path) {
    list.each([404, 503], fn(status) {
      let result =
        composio.start(
          path,
          bindings,
          key,
          composio.AppOrigin,
          fn(method, endpoint, headers, timeout, bound) {
            case method {
              composio.Get ->
                platform_fixture(method, endpoint, headers, timeout, bound)
              composio.Delete -> {
                assert string.ends_with(endpoint, "/trs_retired")
                Ok(#(status, ""))
              }
            }
          },
        )
      case status {
        404 -> {
          let assert Ok(_) = result
          Nil
        }
        _ -> {
          assert result == Error(composio.UnexpectedStatus(status))
          Nil
        }
      }
    })
  })
}

pub fn private_inventory_is_required_test() {
  use <- gated
  with_inventory("[" <> current <> "]", 0o644, fn(path) {
    assert composio.start(
        path,
        [binding("work", "workspace:user", "ca_fixture")],
        key,
        composio.AppOrigin,
        fn(_, _, _, _, _) { panic },
      )
      == Error(composio.InvalidInventory)
  })
}

pub fn call_time_checks_are_not_cached_after_rotation_test() {
  use <- gated
  let binding = binding("work", "workspace:user", "ca_fixture")
  with_inventory("[" <> current <> "," <> stale <> "]", 0o600, fn(path) {
    let assert Ok(instance) =
      composio.start(
        path,
        [binding],
        key,
        composio.AppOrigin,
        fn(method, endpoint, headers, timeout, bound) {
          case method {
            composio.Get ->
              platform_fixture(method, endpoint, headers, timeout, bound)
            composio.Delete -> Ok(#(404, ""))
          }
        },
      )
    let discover = fn(endpoint, _) {
      assert composio.credentials(endpoint) == #(url, [#("x-api-key", key)])
      Ok([action])
    }
    let assert Ok(_) =
      composio.resolve(
        instance,
        binding,
        composio.AppOrigin,
        platform_fixture,
        discover,
      )
    let cases = [
      #(url, url <> "?extra=true", composio.SessionMismatch),
      #(
        url,
        "https://app.composio.dev.evil.test/tool_router/v3/trs_fixture/mcp",
        composio.SessionMismatch,
      ),
      #(
        "\"github\": [\"ca_fixture\"]",
        "\"github\": [\"ca_other\"]",
        composio.SessionMismatch,
      ),
      #(
        "\"enable_multi_execute\": false",
        "\"enable_multi_execute\": true",
        composio.SessionMismatch,
      ),
      #("ACTIVE", "EXPIRED", composio.AccountMismatch),
      #("workspace:user", "another-user", composio.AccountMismatch),
      #("github", "slack", composio.AccountMismatch),
    ]
    list.each(cases, fn(change) {
      let http = fn(method, endpoint, headers, timeout, bound) {
        let assert Ok(#(status, body)) =
          platform_fixture(method, endpoint, headers, timeout, bound)
        case
          string.contains(endpoint, "connected_accounts")
          == { change.2 == composio.AccountMismatch }
        {
          True -> Ok(#(status, string.replace(body, change.0, change.1)))
          False -> Ok(#(status, body))
        }
      }
      assert composio.resolve(
          instance,
          binding,
          composio.AppOrigin,
          http,
          discover,
        )
        == Error(change.2)
    })
    assert composio.resolve(
        instance,
        binding,
        composio.AppOrigin,
        fn(_, _, _, _, _) { Ok(#(302, "")) },
        discover,
      )
      == Error(composio.UnexpectedStatus(302))
    assert composio.resolve(
        instance,
        binding,
        composio.AppOrigin,
        platform_fixture,
        fn(_, _) { Ok([action, "GITHUB_CREATE_ISSUE"]) },
      )
      == Error(composio.CatalogMismatch)
  })
}

pub fn configured_bindings_keep_profiles_and_sources_isolated_test() {
  use <- gated
  let assert Ok(rows) = simplifile.read("test_data/composio/inventory.json")
  with_inventory(rows, 0o600, fn(path) {
    let assert Ok(config) = simplifile.read("test_data/composio/config.json")
    let assert Ok(config) =
      settings.parse(string.replace(config, "INVENTORY_PATH", path), fn(name) {
        case name {
          "FIXTURE_PROJECT" -> Ok(key)
          _ -> Ok("fixture-token-distinct-0000000000" <> name)
        }
      })
    let assert Ok([gateway.Managed("integrations", resolve)]) =
      settings.managed_upstreams(config, platform_fixture)
    let assert Ok(gateway.ManagedEndpoint(_, [pinned])) =
      resolve("work", "work-pin")
    assert pinned == action
    assert resolve("work", "personal-pin") == Error(upstream.Unavailable)
    assert resolve("personal", "personal-pin") == Error(upstream.Unavailable)
    let policy = settings.tool_policy(config)
    let assert Ok(policy.Ordinary(_, _, "docs", _)) =
      policy.authorize(policy, "work", "docs.read")
    let assert Error(_) = policy.authorize(policy, "personal", "docs.read")
    Nil
  })
}
