import gleeunit/should
import pig_proxy/mcp/policy

pub fn same_public_name_resolves_account_scoped_bindings_test() {
  let routes = [
    policy.Pinned("one", "lookup", "github", "search", "account-one"),
    policy.Pinned("two", "lookup", "github", "search", "account-two"),
  ]
  let profiles = [
    policy.Profile("one", ["lookup"], ["account-one"]),
    policy.Profile("two", ["lookup"], ["account-two"]),
  ]
  let assert Ok(validated) = policy.validate(routes, profiles)
  let tools = [
    #("github", "account-one", policy.Tool("search", "first", "{}")),
    #("github", "account-two", policy.Tool("search", "second", "{}")),
  ]
  should.equal(policy.visible(validated, "one", tools), [
    policy.Tool("lookup", "first", "{}"),
  ])
  should.equal(policy.visible(validated, "two", tools), [
    policy.Tool("lookup", "second", "{}"),
  ])
  should.equal(
    policy.authorize(validated, "one", "lookup"),
    Ok(policy.Pinned("one", "lookup", "github", "search", "account-one")),
  )
}

pub fn wrong_source_binding_and_guessed_update_do_not_resolve_test() {
  let routes = [
    policy.Pinned("one", "lookup", "github", "search", "account-one"),
  ]
  let profiles = [policy.Profile("one", ["lookup"], ["account-one"])]
  let assert Ok(validated) = policy.validate(routes, profiles)
  let tools = [
    #("other", "account-one", policy.Tool("search", "wrong source", "{}")),
    #("github", "account-two", policy.Tool("search", "wrong binding", "{}")),
    #("github", "account-one", policy.Tool("update", "guessed", "{}")),
  ]
  should.equal(policy.visible(validated, "one", tools), [])
  should.equal(
    policy.authorize(validated, "one", "update"),
    Error(policy.InvalidReference("update")),
  )
}

pub fn duplicate_matching_catalog_entries_are_not_resolvable_test() {
  let routes = [
    policy.Pinned("one", "lookup", "github", "search", "account"),
  ]
  let profiles = [policy.Profile("one", ["lookup"], ["account"])]
  let assert Ok(validated) = policy.validate(routes, profiles)
  let tool = policy.Tool("search", "search", "{}")
  let duplicate_tools = [
    #("github", "account", tool),
    #("github", "account", tool),
  ]

  should.equal(policy.visible(validated, "one", duplicate_tools), [])
  let assert Error(_) =
    policy.resolve_call(validated, "one", "lookup", duplicate_tools)
  let assert Ok(#(_, resolved)) =
    policy.resolve_call(validated, "one", "lookup", [
      #("github", "account", tool),
    ])
  should.equal(resolved, tool)
}

pub fn validation_rejects_empty_binding_test() {
  should.equal(
    policy.validate([policy.Pinned("one", "lookup", "github", "search", "")], [
      policy.Profile("one", ["lookup"], []),
    ]),
    Error(policy.InvalidReference("lookup")),
  )
}

pub fn validation_rejects_unapproved_binding_test() {
  should.equal(
    policy.validate(
      [policy.Pinned("one", "lookup", "github", "search", "other")],
      [
        policy.Profile("one", ["lookup"], ["approved"]),
      ],
    ),
    Error(policy.InvalidReference("lookup")),
  )
}

pub fn visible_tools_are_sorted_by_public_name_test() {
  let routes = [
    policy.Pinned("one", "zebra", "github", "z", "account"),
    policy.Pinned("one", "alpha", "github", "a", "account"),
  ]
  let assert Ok(validated) =
    policy.validate(routes, [
      policy.Profile("one", ["zebra", "alpha"], ["account"]),
    ])
  let visible =
    policy.visible(validated, "one", [
      #("github", "account", policy.Tool("z", "z", "{}")),
      #("github", "account", policy.Tool("a", "a", "{}")),
    ])
  should.equal(visible, [
    policy.Tool("alpha", "a", "{}"),
    policy.Tool("zebra", "z", "{}"),
  ])
}
