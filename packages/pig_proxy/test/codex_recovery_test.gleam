import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import pig_proxy/codex_credentials
import pig_proxy/codex_refresh
import pig_proxy/vault

pub fn concurrent_stale_rejections_reuse_the_rotated_token_test() {
  let name = process.new_name("recovery_test")
  let assert Ok(_) =
    vault.start_named(
      vault.initial_credentials([#("codex", vault.CodexToken("fresh"))]),
      name,
    )
  let assert Ok(worker) =
    codex_refresh.start(
      name,
      "codex",
      "/unused",
      codex_credentials.CodexCredentials(
        access_token: "fresh",
        refresh_token: "unused",
        expires_at_ms: 9_000_000_000_000,
        account_id: "test",
      ),
      60_000,
      300_000,
    )
  // All requests failed using the same old token, before another request
  // completed rotation. Recovery must reuse the current token, not call OAuth.
  let replies =
    list.map(list.repeat(Nil, 10), fn(_) {
      let reply = process.new_subject()
      process.send(worker, codex_refresh.Rejected("old", reply))
      reply
    })
  list.each(replies, fn(reply) {
    let assert Ok(vault.CredentialFound(vault.CodexToken("fresh"))) =
      process.receive(reply, 1000)
  })
  let assert Some("fresh") =
    vault.recover_credential(process.named_subject(name), "codex", "old")
}

pub fn seed_only_credentials_cannot_be_refreshed_test() {
  let assert Ok(v) =
    vault.start(
      vault.initial_credentials([
        #("codex", vault.CodexToken("seed")),
      ]),
    )
  let assert None = vault.recover_credential(v, "codex", "seed")
}
