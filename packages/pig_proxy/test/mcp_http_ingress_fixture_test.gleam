import gleam/bit_array
import gleam/dynamic/decode
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import pig_proxy/mcp/ingress
import pig_proxy/mcp/settings
import pig_proxy/mcp/wire
import simplifile

const work = "abcdefghijklmnopqrstuvwxyzABCDEF"

const personal = "ABCDEFabcdefghijklmnopqrstuvwxyz"

type Fixture {
  Fixture(
    headers: List(#(String, String)),
    status: Int,
    profile: Option(String),
  )
}

fn fixture_decoder() -> decode.Decoder(Fixture) {
  use headers <- decode.field(
    "headers",
    decode.list(
      decode.then(decode.list(decode.string), fn(parts) {
        case parts {
          [key, value] -> decode.success(#(key, value))
          _ -> decode.failure(#("", ""), "header pair")
        }
      }),
    ),
  )
  use status <- decode.field("status", decode.int)
  use profile <- decode.field("profile", decode.optional(decode.string))
  decode.success(Fixture(headers, status, profile))
}

pub fn authenticated_http_envelopes_test() {
  let assert Ok(config) = simplifile.read("test_data/mcp_ingress/settings.json")
  let assert Ok(config) = settings.parse(config, resolve)
  let assert Ok(contents) = simplifile.read("test_data/mcp_ingress/http.json")
  let assert Ok(fixtures) = json.parse(contents, decode.list(fixture_decoder()))
  list.each(fixtures, check_http(config, _))
}

fn check_http(config: settings.Settings, fixture: Fixture) -> Nil {
  let assert Ok(body) = simplifile.read("test_data/mcp_ingress/discover.json")
  let handler =
    ingress.new(config, fn(call) {
      assert Some(call.profile.name) == fixture.profile
      assert call.grant_id == "work-client"
      let assert wire.Discover(wire.IntegerId(17)) = call.request
      ingress.Json(200, json.object([]))
    })
  let headers =
    list.map(fixture.headers, fn(header) {
      case header {
        #(name, "WORK") -> #(name, "Bearer " <> work)
        #(name, "PERSONAL") -> #(name, "Bearer " <> personal)
        _ -> header
      }
    })
  let response =
    ingress.serve(
      handler,
      http.Post,
      [
        #("content-length", int.to_string(string.byte_size(body))),
        #("mcp-method", "server/discover"),
        #("mcp-protocol-version", wire.revision),
        #("content-type", "application/json"),
        #("accept", "application/json, text/event-stream"),
        ..headers
      ],
      fn(limit) {
        assert fixture.profile != None
        assert limit == string.byte_size(body)
        Ok(bit_array.from_string(body))
      },
    )
  assert response.status == fixture.status
}

pub fn compatibility_handshake_is_stateless_and_authenticated_test() {
  let assert Ok(config) = simplifile.read("test_data/mcp_ingress/settings.json")
  let assert Ok(config) = settings.parse(config, resolve)
  let handler =
    ingress.new(config, fn(call) {
      assert call.revision == wire.Stateless2025
      assert call.profile.name == "work"
      let #(id, value) = case call.request {
        wire.ToolsList(id, None) -> #(id, wire.tools_result(call.revision, []))
        wire.ToolsCall(id, "docs.search", _) -> {
          let assert Ok(value) =
            wire.tool_result(
              call.revision,
              "{\"content\":[],\"resultType\":\"complete\"}",
            )
          #(id, value)
        }
        _ -> panic as "Unexpected compatibility request"
      }
      ingress.Json(200, wire.encode_result(id, value))
    })
  let init =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}"
  let notification =
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
  let catalog = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}"
  let headers = [#("mcp-protocol-version", wire.compatibility_revision)]
  let send = fn(body, extra) {
    ingress.serve(
      handler,
      http.Post,
      [
        #("content-length", int.to_string(string.byte_size(body))),
        #("content-type", "application/json"),
        #("accept", "application/json, text/event-stream"),
        #("x-pig-mcp-transport", "https"),
        #("authorization", "Bearer " <> work),
        ..extra
      ],
      fn(_) { Ok(bit_array.from_string(body)) },
    )
  }
  let initialized = send(init, [])
  assert initialized.status == 200
  assert string.contains(initialized.body, "\"protocolVersion\":\"2025-11-25\"")
  assert list.key_find(initialized.headers, "mcp-session-id") == Error(Nil)
  let accepted = send(notification, headers)
  assert accepted.status == 202
  assert accepted.body == ""
  let listed = send(catalog, headers)
  assert listed.status == 200
  assert listed.body
    == "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}"
  let call =
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"docs.search\"}}"
  let called = send(call, headers)
  assert called.status == 200
  assert called.body
    == "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[]}}"
  assert send(catalog, []).status == 400
  assert send(catalog, [#("mcp-protocol-version", "2025-06-18")]).status == 400
  assert send(catalog, [#("mcp-method", "tools/list"), ..headers]).status == 400
  assert send(catalog, [#("mcp-session-id", "unexpected"), ..headers]).status
    == 400
  assert send(catalog, [#("authorization", "Bearer invalid"), ..headers]).status
    == 401
}

pub fn static_settings_fail_closed_test() {
  let assert Ok(contents) =
    simplifile.read("test_data/mcp_ingress/settings.json")
  let cases = [
    #("PERSONAL_TOKEN", "MISSING_TOKEN"),
    #("PERSONAL_TOKEN", "WORK_TOKEN"),
    #("PERSONAL_TOKEN", "SAME_TOKEN"),
    #("https://client.example", "https://client.example/"),
    #("\"source\": \"docs\"", "\"source\": \"unknown\""),
    #("\"body_bytes\": 2", "\"body_bytes\": 0"),
    #("\"body_bytes\": 2", "\"body_bytes\": 2, \"unsupported\": true"),
  ]
  list.each(cases, fn(replacement) {
    let #(from, to) = replacement
    let changed = string.replace(contents, from, to)
    assert changed != contents
    let assert Error(_) = settings.parse(changed, resolve)
    Nil
  })
}

fn resolve(key: String) -> Result(String, Nil) {
  case key {
    "WORK_TOKEN" | "SAME_TOKEN" -> Ok(work)
    "PERSONAL_TOKEN" -> Ok(personal)
    _ -> Error(Nil)
  }
}
