import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import pig_proxy/mcp/wire
import simplifile

pub fn request_errors_are_correlated_test() {
  let decoder = {
    use body <- decode.field("body", decode.string)
    use method <- decode.field("method", decode.string)
    use version <- decode.field("version", decode.string)
    use response <- decode.field("response", decode.dynamic)
    decode.success(#(body, method, version, response))
  }
  let assert Ok(fixture) = simplifile.read("test_data/mcp/wire_errors.json")
  let assert Ok(cases) = json.parse(fixture, decode.list(decoder))
  list.each(cases, fn(scenario) {
    let #(body, method, version, expected) = scenario
    let assert Error(failure) =
      wire.decode_request(body, [
        #("mcp-method", method),
        #("mcp-protocol-version", version),
      ])
    assert wire.read_json(json.to_string(wire.encode_request_error(failure)))
      == Ok(expected)
  })
}

pub fn tool_name_mirror_is_checked_after_decoding_test() {
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"hello\",\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
  let headers = [
    #("Mcp-Method", "tools/call"),
    #("Mcp-Protocol-Version", wire.revision),
  ]
  let assert Ok(wire.ToolsCall(wire.IntegerId(7), "hello", _)) =
    wire.decode_request(body, [#("Mcp-Name", "=?base64?aGVsbG8=?="), ..headers])
  list.each(
    [
      [],
      [#("mcp-name", "other")],
      [#("mcp-name", "hello"), #("MCP-NAME", "hello")],
    ],
    fn(mirrors) {
      let assert Error(wire.RequestError(
        Some(wire.IntegerId(7)),
        wire.HeaderMismatch,
      )) = wire.decode_request(body, list.append(mirrors, headers))
      Nil
    },
  )
}

pub fn discovery_advertises_only_the_tools_capability_test() {
  let expected =
    "{\"resultType\":\"complete\",\"cacheScope\":\"private\",\"ttlMs\":0,\"supportedVersions\":[\"2026-07-28\",\"2025-11-25\"],\"capabilities\":{\"tools\":{}},\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"pig-proxy\",\"version\":\"1\"}}}"
  let assert Ok(shape) = wire.read_json(expected)
  assert wire.read_json(json.to_string(wire.discover_result())) == Ok(shape)
}

pub fn discovery_and_list_can_bootstrap_independently_test() {
  let assert Ok(body) = simplifile.read("test_data/mcp_ingress/discover.json")
  let assert Ok(wire.Discover(wire.IntegerId(17))) =
    wire.decode_request(body, [
      #("mcp-method", "server/discover"),
      #("mcp-protocol-version", wire.revision),
    ])
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
  let assert Ok(wire.ToolsList(wire.IntegerId(1), None)) =
    wire.decode_request(body, [
      #("mcp-method", "tools/list"),
      #("mcp-protocol-version", wire.revision),
    ])
  Nil
}
