import gleam/list
import gleam/option.{Some}
import gleam/string
import pig_proxy/mcp/gateway
import pig_proxy/mcp/policy
import pig_proxy/mcp/upstream
import pig_proxy/mcp/wire

@external(erlang, "pig_proxy_mcp_upstream_tls_test_ffi", "check")
fn check_tls() -> Nil

pub fn tls_verifies_trust_hostname_and_response_cap_test() {
  check_tls()
}

pub fn catalog_and_call_share_exact_paginated_resolution_test() {
  check(
    list.flatten([
      discovery(),
      [
        #("tools/list", "next", "final"),
      ],
      discovery(),
      [
        #("tools/list", "next", "final"),
        #("tools/call", "", "sse"),
      ],
    ]),
    False,
    fn(runtime) {
      let assert gateway.Catalog(
        [upstream.Tool("docs.read", "", input_schema, Some(_), _)],
        [],
      ) = gateway.catalog(runtime, "work")
      assert !string.contains(input_schema, "x-mcp-header")
      let assert Ok(body) =
        gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
      assert string.contains(body, "\"isError\":true")
    },
  )
}

pub fn compatibility_handshake_keeps_exact_managed_catalog_and_dispatches_once_test() {
  let discovery = [
    #("initialize", "", "initialize_2025"),
    #("notifications/initialized", "", "accepted"),
    #("tools/list", "", "catalog_2025"),
  ]
  compatibility_fixture(
    list.flatten([
      discovery,
      discovery,
      [#("tools/call", "", "call_2025")],
      discovery,
      [#("tools/call", "", "disconnect")],
      [
        #("initialize", "", "initialize_2025"),
        #("notifications/initialized", "", "accepted"),
        #("tools/list", "", "extra_tool_2025"),
      ],
    ]),
    fn(endpoint) {
      let assert Ok(policy) =
        policy.validate(
          [policy.Pinned("work", "docs.read", "remote", "read_exact", "pin")],
          [policy.Profile("work", ["docs.read"], ["pin"])],
        )
      let assert Ok(runtime) =
        gateway.new(policy, [
          gateway.Managed("remote", fn(_, _) {
            Ok(gateway.ManagedEndpoint(endpoint, ["read_exact"]))
          }),
        ])
      assert gateway.call(runtime, "personal", "docs.read", "{}")
        == Error(gateway.Denied)
      let assert gateway.Catalog([upstream.Tool(name: "docs.read", ..)], []) =
        gateway.catalog(runtime, "work")
      let assert Ok(body) =
        gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
      assert string.contains(body, "\"content\":[]")
      assert gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
        == Error(gateway.Upstream(upstream.OutcomeUnknown))
      assert gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
        == Error(gateway.Upstream(upstream.InvalidResponse))
    },
  )
}

pub fn compatibility_rejects_other_revisions_and_transport_sessions_test() {
  list.each(["initialize_older", "initialize_sessionful"], fn(reply) {
    compatibility_fixture([#("initialize", "", reply)], fn(endpoint) {
      let assert Error(_) =
        upstream.selected_catalog(endpoint, upstream.catalog_bytes, [])
      Nil
    })
  })
}

pub fn compatibility_initialization_consumes_catalog_budget_test() {
  compatibility_fixture([#("initialize", "", "initialize_2025")], fn(endpoint) {
    let assert Error(upstream.InvalidResponse) =
      upstream.selected_catalog(endpoint, 32, [])
    Nil
  })
  compatibility_fixture(
    [
      #("initialize", "", "initialize_2025"),
      #("notifications/initialized", "", "accepted"),
      #("tools/list", "", "catalog_2025"),
    ],
    fn(endpoint) {
      let assert Error(upstream.InvalidResponse) =
        upstream.selected_catalog(endpoint, 320, ["read_exact"])
      Nil
    },
  )
}

@external(erlang, "pig_proxy_mcp_upstream_test_ffi", "fixture_2025")
fn fixture_2025(
  steps: List(#(String, String, String)),
  run: fn(String) -> a,
) -> a

fn compatibility_fixture(
  steps: List(#(String, String, String)),
  run: fn(upstream.Endpoint) -> a,
) -> a {
  fixture_2025(steps, fn(url) {
    let assert Ok(endpoint) =
      upstream.endpoint_with_revision(
        url,
        upstream.Header("x-api-key", "fixture-token"),
        wire.Stateless2025,
      )
    run(endpoint)
  })
}

pub fn unauthorized_call_skips_network_test() {
  check([], False, fn(runtime) {
    assert gateway.call(runtime, "work", "read_exact", "{}")
      == Error(gateway.Denied)
    assert gateway.call(runtime, "personal", "docs.read", "{}")
      == Error(gateway.Denied)
  })
}

pub fn redirect_is_never_followed_test() {
  check([#("server/discover", "", "redirect")], False, fn(runtime) {
    assert gateway.catalog(runtime, "work") == gateway.Catalog([], ["remote"])
  })
}

pub fn oversized_http_chunk_is_rejected_before_payload_test() {
  check([#("server/discover", "", "oversized")], False, fn(runtime) {
    assert gateway.catalog(runtime, "work") == gateway.Catalog([], ["remote"])
  })
}

pub fn cumulative_page_budget_charges_unretained_response_bytes_test() {
  check(
    [
      #("server/discover", "", "discover"),
      #("tools/list", "", "padded_page"),
      #("tools/list", "next", "one_mib_plus"),
    ],
    False,
    fn(runtime) {
      assert gateway.catalog(runtime, "work") == gateway.Catalog([], ["remote"])
    },
  )
}

pub fn incompatible_discovery_prevents_catalog_test() {
  check([#("server/discover", "", "legacy")], False, fn(runtime) {
    assert gateway.catalog(runtime, "work") == gateway.Catalog([], ["remote"])
  })
}

pub fn repeating_cursor_discards_the_whole_source_test() {
  check(
    list.append(discovery(), [
      #("tools/list", "next", "page"),
    ]),
    False,
    fn(runtime) {
      assert gateway.catalog(runtime, "work") == gateway.Catalog([], ["remote"])
    },
  )
}

pub fn disconnected_tool_call_is_not_replayed_test() {
  check(
    list.append(one_page(), [
      #("tools/call", "", "disconnect"),
    ]),
    False,
    fn(runtime) {
      assert gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
        == Error(gateway.Upstream(upstream.OutcomeUnknown))
    },
  )
}

pub fn correlated_http_rejection_is_not_an_ambiguous_write_or_retried_test() {
  check(
    list.append(one_page(), [#("tools/call", "", "rejected")]),
    False,
    fn(runtime) {
      assert gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
        == Error(gateway.Upstream(upstream.Rejected))
    },
  )
}

pub fn invalid_arguments_never_dispatch_test() {
  check(one_page(), False, fn(runtime) {
    assert gateway.call(runtime, "work", "docs.read", "{\"id\":\"7\"}")
      == Error(gateway.Upstream(upstream.InvalidArguments))
  })
}

pub fn unexpected_managed_action_prevents_dispatch_test() {
  check(
    list.append(discovery(), [
      #("tools/list", "next", "final"),
    ]),
    True,
    fn(runtime) {
      assert gateway.call(runtime, "work", "docs.read", "{\"id\":7}")
        == Error(gateway.Upstream(upstream.InvalidResponse))
    },
  )
}

pub fn managed_verification_includes_names_without_retaining_their_schemas_test() {
  fixture(list.append(discovery(), [#("tools/list", "next", "final")]), fn(url) {
    let assert Ok(endpoint) =
      upstream.endpoint(url, upstream.Bearer("fixture-token"))
    let assert Ok(policy) =
      policy.validate(
        [policy.Pinned("work", "docs.read", "remote", "read_exact", "pin")],
        [policy.Profile("work", ["docs.read"], ["pin"])],
      )
    let assert Ok(runtime) =
      gateway.new(policy, [
        gateway.Managed("remote", fn(_, _) {
          Ok(gateway.ManagedEndpoint(endpoint, ["other", "read_exact"]))
        }),
      ])
    let assert gateway.Catalog([upstream.Tool("docs.read", _, _, _, _)], []) =
      gateway.catalog(runtime, "work")
    Nil
  })
}

fn discovery() -> List(#(String, String, String)) {
  [
    #("server/discover", "", "discover"),
    #("tools/list", "", "page"),
  ]
}

fn one_page() -> List(#(String, String, String)) {
  [
    #("server/discover", "", "discover"),
    #("tools/list", "", "final"),
  ]
}

fn check(
  steps: List(#(String, String, String)),
  managed: Bool,
  run: fn(gateway.Gateway) -> Nil,
) -> Nil {
  fixture(steps, fn(url) {
    let assert Ok(endpoint) =
      upstream.endpoint(url, upstream.Bearer("fixture-token"))
    let #(route, source) = case managed {
      False -> #(
        policy.Ordinary("work", "docs.read", "remote", "read_exact"),
        gateway.Ordinary("remote", endpoint),
      )
      True -> #(
        policy.Pinned("work", "docs.read", "remote", "read_exact", "pin"),
        gateway.Managed("remote", fn(profile, binding) {
          assert profile == "work"
          assert binding == "pin"
          Ok(gateway.ManagedEndpoint(endpoint, ["read_exact"]))
        }),
      )
    }
    let assert Ok(policy) =
      policy.validate([route], [policy.Profile("work", ["docs.read"], ["pin"])])
    let assert Ok(runtime) = gateway.new(policy, [source])
    run(runtime)
  })
}

@external(erlang, "pig_proxy_mcp_upstream_test_ffi", "fixture")
fn fixture(
  steps: List(#(String, String, String)),
  run: fn(String) -> Nil,
) -> Nil

pub fn deadline_closes_a_stalled_response_test() {
  fixture([#("server/discover", "", "timeout")], fn(url) {
    let assert Ok(endpoint) =
      upstream.endpoint(url, upstream.Bearer("fixture-token"))
    assert short_deadline(fn() {
        upstream.selected_catalog(endpoint, upstream.catalog_bytes, [])
      })
      == Error(upstream.TimedOut)
  })
}

pub fn request_budget_is_partitioned_and_preserves_healthy_source_test() {
  fixture(
    [
      #("server/discover", "", "discover"),
      #("tools/list", "", "one_mib_plus"),
    ],
    fn(failed_url) {
      fixture(one_page(), fn(healthy_url) {
        let credential = upstream.Bearer("fixture-token")
        let assert Ok(failed) = upstream.endpoint(failed_url, credential)
        let assert Ok(healthy) = upstream.endpoint(healthy_url, credential)
        let assert Ok(policy) =
          policy.validate(
            [
              policy.Ordinary("work", "docs.failed", "failed", "read_exact"),
              policy.Ordinary("work", "docs.healthy", "healthy", "read_exact"),
            ],
            [policy.Profile("work", ["docs.failed", "docs.healthy"], [])],
          )
        let assert Ok(runtime) =
          gateway.new(policy, [
            gateway.Ordinary("failed", failed),
            gateway.Ordinary("healthy", healthy),
          ])
        let assert gateway.Catalog(
          [upstream.Tool("docs.healthy", _, _, _, _)],
          ["failed"],
        ) = gateway.catalog(runtime, "work")
        Nil
      })
    },
  )
}

@external(erlang, "pig_proxy_mcp_upstream_test_ffi", "short_deadline")
fn short_deadline(
  run: fn() -> Result(a, upstream.Failure),
) -> Result(a, upstream.Failure)

pub fn rejected_managed_pin_keeps_ordinary_tools_and_other_profiles_isolated_test() {
  fixture(one_page(), fn(url) {
    let assert Ok(endpoint) =
      upstream.endpoint(url, upstream.Bearer("fixture-token"))
    let assert Ok(policy) =
      policy.validate(
        [
          policy.Ordinary("work", "docs.read", "docs", "read_exact"),
          policy.Pinned(
            "work",
            "issue.read",
            "managed",
            "read_exact",
            "work-pin",
          ),
          policy.Pinned(
            "personal",
            "issue.read",
            "managed",
            "read_exact",
            "personal-pin",
          ),
        ],
        [
          policy.Profile("work", ["docs.read", "issue.read"], ["work-pin"]),
          policy.Profile("personal", ["issue.read"], ["personal-pin"]),
        ],
      )
    let assert Ok(runtime) =
      gateway.new(policy, [
        gateway.Ordinary("docs", endpoint),
        gateway.Managed("managed", fn(profile, binding) {
          case profile, binding {
            "work", "work-pin" -> Error(upstream.Unavailable)
            "personal", "personal-pin" ->
              Ok(gateway.ManagedEndpoint(endpoint, ["read_exact"]))
            _, _ -> panic
          }
        }),
      ])
    let assert gateway.Catalog([tool], ["managed"]) =
      gateway.catalog(runtime, "work")
    assert tool.name == "docs.read"
    assert gateway.call(runtime, "work", "issue.read", "{}")
      == Error(gateway.Upstream(upstream.Unavailable))
    assert gateway.call(runtime, "personal", "docs.read", "{}")
      == Error(gateway.Denied)
  })
}
