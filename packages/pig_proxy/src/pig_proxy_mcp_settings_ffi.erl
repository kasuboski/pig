-module(pig_proxy_mcp_settings_ffi).
-export([identifier/1, env_name/1, dns_host/1, opaque_token/1, valid_bearer/1, safe_url/1, hash/1]).

identifier(Value) ->
    matches(Value, <<"\\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\\z">>).

opaque_token(Value) ->
    matches(Value, <<"\\A[A-Za-z0-9_-]{32,256}\\z">>).

valid_bearer(Value) ->
    matches(Value, <<"\\A[A-Za-z0-9._~+/-]{1,4096}={0,8}\\z">>).

safe_url(Value) ->
    matches(Value, <<"\\A[!-~]+\\z">>) andalso binary:match(Value, <<"\\\\">>) =:= nomatch.

hash(Value) ->
    crypto:hash(sha256, Value).

matches(Value, Pattern) ->
    re:run(Value, Pattern, [{capture, none}]) =:= match.

env_name(Value) ->
    matches(Value, <<"\\A[A-Za-z_][A-Za-z0-9_]{0,127}\\z">>).

dns_host(Value) ->
    byte_size(Value) =< 253 andalso
    lists:all(fun(Label) ->
        matches(Label, <<"\\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\z">>)
    end, binary:split(Value, <<".">>, [global])).
