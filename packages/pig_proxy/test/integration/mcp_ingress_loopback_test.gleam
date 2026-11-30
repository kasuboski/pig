import gleam/erlang/process
import gleam/int
import gleam/string
import mist
import pig_proxy/mcp/ingress
import pig_proxy/mcp/settings
import simplifile

const token = "abcdefghijklmnopqrstuvwxyzABCDEF"

pub fn mcp_loopback_rejects_before_body_and_serves_protocol_test() {
  let assert Ok(contents) =
    simplifile.read("test_data/mcp_ingress/settings.json")
  let assert Ok(settings) =
    settings.parse(
      string.replace(contents, "\"body_bytes\": 2", "\"body_bytes\": 1024"),
      fn(key) {
        case key {
          "WORK_TOKEN" -> Ok(token)
          "PERSONAL_TOKEN" -> Ok("ABCDEFabcdefghijklmnopqrstuvwxyz")
          _ -> Error(Nil)
        }
      },
    )
  let assert Ok(handler) = ingress.with_gateway(settings)
  let ports = process.new_subject()
  let assert Ok(listener) =
    mist.new(ingress.handle(handler, _))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ports, port) })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 1000)
  use <- with_listener(listener.pid)
  let auth = "Authorization: Bearer " <> token <> "\r\n"
  let _ = check(port, "", "3", "", "401")
  let _ = check(port, auth, "1025", "", "413")
  let assert Ok(body) = simplifile.read("test_data/mcp_ingress/discover.json")
  let check_rpc = fn(auth, method, mirrors, body, status, expected) {
    let response =
      check(
        port,
        auth <> mirrors <> "Mcp-Method: " <> method <> "\r\n",
        int.to_string(string.byte_size(body)),
        body,
        status,
      )
    assert string.contains(response, expected)
    assert !string.contains(string.lowercase(response), "mcp-session-id:")
  }
  let version = "MCP-Protocol-Version: 2026-07-28\r\n"
  check_rpc(
    auth,
    "server/discover",
    version <> "Mcp-Session-Id: ignored\r\n",
    body,
    "200",
    "\"supportedVersions\":[\"2026-07-28\",\"2025-11-25\"]",
  )
  let personal = "Authorization: Bearer ABCDEFabcdefghijklmnopqrstuvwxyz\r\n"
  let list_body = string.replace(body, "server/discover", "tools/list")
  check_rpc(personal, "tools/list", version, list_body, "200", "\"tools\":[]")
  let call =
    string.replace(body, "server/discover", "tools/call")
    |> string.replace("\"params\":{", "\"params\":{\"name\":\"docs.search\",")
  check_rpc(
    personal,
    "tools/call",
    version <> "Mcp-Name: docs.search\r\n",
    call,
    "200",
    "Unknown tool",
  )
  check_rpc(personal, "tools/call", version, call, "400", "-32020")
  check_rpc(auth, "server/discover", "", body, "400", "-32020")
  check_rpc(
    auth,
    "server/discover",
    string.replace(version, "2026-07-28", "2025-06-18"),
    string.replace(body, "2026-07-28", "2025-06-18"),
    "400",
    "-32022",
  )
  check_rpc(
    auth,
    "initialize",
    version,
    string.replace(body, "server/discover", "initialize"),
    "404",
    "-32601",
  )
}

fn check(
  port: Int,
  auth: String,
  length: String,
  body: String,
  status: String,
) -> String {
  let request =
    "POST /mcp HTTP/1.1\r\n"
    <> "Host: localhost\r\nConnection: close\r\n"
    <> "X-Pig-MCP-Transport: https\r\n"
    <> "Accept: application/json, text/event-stream\r\n"
    <> "Content-Type: application/json\r\n"
    <> "Content-Length: "
    <> length
    <> "\r\n"
    <> auth
    <> "\r\n"
    <> body
  let assert Ok(response) = exchange(port, request)
  assert string.starts_with(response, "HTTP/1.1 " <> status <> " ")
  response
}

@external(erlang, "pig_proxy_mcp_ingress_loopback_test_ffi", "exchange")
fn exchange(port: Int, request: String) -> Result(String, Nil)

@external(erlang, "pig_proxy_mcp_ingress_loopback_test_ffi", "with_listener")
fn with_listener(pid: process.Pid, run: fn() -> Nil) -> Nil
