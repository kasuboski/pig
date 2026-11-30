import gleam/list
import gleam/string
import pig_proxy/mcp/composio
import pig_proxy/mcp/settings
import simplifile

const action = "GITHUB_GET_AN_ISSUE"

pub fn provisioning_body_pins_one_account_and_disables_meta_tools_test() {
  let assert Ok(binding) =
    composio.binding("work", "2", "workspace:user", [
      composio.Pin("github", "ca_fixture", [action]),
    ])
  let body = composio.provisioning_body(binding)
  assert string.contains(body, "\"toolkits\":{\"enable\":[\"github\"]}")
  assert string.contains(
    body,
    "\"connected_accounts\":{\"github\":[\"ca_fixture\"]}",
  )
  assert string.contains(
    body,
    "\"tools\":{\"github\":{\"enable\":[\"GITHUB_GET_AN_ISSUE\"]}}",
  )
  assert string.contains(
    body,
    "\"preload\":{\"tools\":[\"GITHUB_GET_AN_ISSUE\"]}",
  )
  assert string.contains(body, "\"manage_connections\":{\"enable\":false}")
  assert string.contains(body, "\"proxy_execute\":{\"enable\":false}")
  assert string.contains(body, "\"instant\":false")
}

pub fn duplicate_toolkit_pin_is_rejected_test() {
  assert composio.binding("work", "2", "workspace:user", [
      composio.Pin("github", "ca_fixture", [action]),
      composio.Pin("github", "ca_other", ["GITHUB_LIST_ISSUES"]),
    ])
    == Error(composio.InvalidBinding)
}

pub fn binding_actions_must_equal_effective_profile_route_actions_test() {
  let assert Ok(config) = simplifile.read("test_data/composio/config.json")
  let secret = fn(name) { Ok("fixture-token-distinct-0000000000" <> name) }
  let assert Ok(_) = settings.parse(config, secret)
  let changes = [
    #("\"binding\":\"work-pin\"", "\"binding\":\"personal-pin\""),
    #("\"source\":\"integrations\"", "\"source\":\"docs\""),
    #(
      "\"upstream_name\":\"GITHUB_GET_AN_ISSUE\"",
      "\"upstream_name\":\"GITHUB_CREATE_ISSUE\"",
    ),
    #("ca_fixture", "ac_fixture"),
    #(
      "\"actions\":[\"GITHUB_GET_AN_ISSUE\"]",
      "\"actions\":[\"GITHUB_GET_AN_ISSUE\",\"GITHUB_CREATE_ISSUE\"]",
    ),
    #("\"tools\":[\"issue.read\",\"docs.read\"]", "\"tools\":[\"docs.read\"]"),
    #(
      "\"source\":\"integrations\",\"upstream_name\":\"GITHUB_GET_AN_ISSUE\",\"binding\":\"work-pin\"",
      "\"source\":\"docs\",\"upstream_name\":\"read_exact\"",
    ),
  ]
  list.each(changes, fn(change) {
    let changed = string.replace(config, change.0, change.1)
    assert changed != config
    let assert Error(_) = settings.parse(changed, secret)
    Nil
  })
}

pub fn production_platform_transport_rejects_invalid_inputs_before_connect_test() {
  let endpoint =
    "https://backend.composio.dev/api/v3.1/tool_router/session/trs_fixture"
  let headers = [#("x-api-key", "fixture-key")]
  assert composio.production_http(
      composio.Get,
      endpoint,
      [#("x-api-key", "x\r\ny")],
      2500,
      1024,
    )
    == Error(Nil)
  assert composio.production_http(
      composio.Delete,
      "http://127.0.0.1",
      headers,
      2500,
      1024,
    )
    == Error(Nil)
  assert composio.production_http(composio.Get, endpoint, headers, 2501, 1024)
    == Error(Nil)
  assert composio.production_http(
      composio.Get,
      endpoint,
      headers,
      2500,
      262_145,
    )
    == Error(Nil)
}
