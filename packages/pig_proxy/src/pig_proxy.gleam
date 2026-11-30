//// Standalone executable proxy server for the pig agent ecosystem.
////
//// An OpenRouter-style LLM proxy that:
////   - Strips client credentials and injects upstream keys (security perimeter).
////   - Pipes SSE streaming responses in real time without buffering.
////   - Retries transient failures with exponential backoff and jitter.
////   - Opens circuit breakers on consecutive upstream failures.
////   - Routes exact API/model pairs to one configured upstream target.
////   - Emits typed telemetry events and exposes a Prometheus `/metrics` endpoint.
////
//// Start with default config from environment variables:
////
////   ```gleam
////   pig_proxy.main()
////   ```
////
//// Or programmatically — `runtime.start` brings up the actors (metrics,
//// catalog, circuit, credential vault + refresh) and returns the
//// `ServerState`, which `server.start` serves:
////
////   ```gleam
////   pig_proxy.config.from_env()
////   |> pig_proxy.runtime.start
////   |> pig_proxy.server.start
////   ```

import gleam/erlang/process
import gleam/io
import pig_proxy/config
import pig_proxy/mcp/ingress
import pig_proxy/runtime
import pig_proxy/server

/// Entry point: load config from the environment, bring up the proxy
/// runtime (actors + supervision), serve, and block forever.
pub fn main() -> Nil {
  let proxy = config.from_env()
  case ingress.from_env(proxy.bind) {
    Error(error) -> startup_error(ingress.startup_error_message(error))
    Ok(mcp) -> {
      let state = runtime.start(proxy)
      case server.start_managed_with_mcp(state, mcp) {
        Ok(_) -> process.sleep_forever()
        Error(error) -> {
          runtime.stop(state)
          startup_error(server.listener_error_message(error))
        }
      }
    }
  }
}

fn startup_error(message: String) -> Nil {
  io.println_error("pig_proxy startup failed: " <> message)
  halt(1)
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
