-module(pig_proxy_composio_test_ffi).
-export([with_inventory/3]).

with_inventory(Contents, Mode, Run) ->
    Path = <<"/tmp/pig-composio-fixture-", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>,
    ok = file:write_file(Path, Contents, [exclusive]),
    try
        ok = file:change_mode(Path, Mode),
        Run(Path)
    after
        ok = file:delete(Path)
    end.
