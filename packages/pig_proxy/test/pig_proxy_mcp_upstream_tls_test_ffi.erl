-module(pig_proxy_mcp_upstream_tls_test_ffi).
-include_lib("public_key/include/public_key.hrl").
-export([check/0, isolated_check/0]).

%% Never replace the trust store of the test runner or the production host.
check() ->
    Dir = filename:dirname(code:which(?MODULE)),
    {ok, Peer, _} = peer:start_link(#{connection => standard_io,
        args => ["+S", "2:2", "-pa", Dir]}),
    try peer:call(Peer, ?MODULE, isolated_check, [])
    after peer:stop(Peer) end.

isolated_check() ->
    {ok, _} = application:ensure_all_started(ssl),
    Root = public_key:pkix_test_root_cert("Pig loopback test CA", cert_options()),
    File = filename:join("/tmp", "pig-test-ca-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    ok = file:write_file(File, public_key:pem_encode([{'Certificate', maps:get(cert, Root), not_encrypted}]), [exclusive]),
    try ok = public_key:cacerts_load(File) after file:delete(File) end,
    Good = server_config(Root, "localhost"),
    Matching = <<"{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\"}}">>,
    {ok, {<<"{\"resultType\":\"complete\"}">>, _}} = exchange(Good, {body, Matching}),
    {error, invalid_response} = exchange(Good, oversized),
    {error, unavailable} = exchange(server_config(Root, "different.invalid"), reject),
    {error, unavailable} = exchange(server_config(cert_options(), "localhost"), reject),
    nil.

cert_options() -> [{key, {namedCurve, secp256r1}}, {digest, sha256}].

server_config(Root, Name) ->
    Ext = #'Extension'{extnID = ?'id-ce-subjectAltName', extnValue = [{dNSName, Name}], critical = false},
    public_key:pkix_test_data(#{root => Root, intermediates => [], peer => [{extensions, [Ext]} | cert_options()]}).

exchange(Config, Mode) ->
    {ok, L} = ssl:listen(0, [binary, {active, false}, {ip, {127,0,0,1}} | Config]),
    {ok, {_, Port}} = ssl:sockname(L),
    {Pid, Mon} = spawn_monitor(fun() ->
        {ok, S} = ssl:transport_accept(L, 3000),
        case {ssl:handshake(S, 3000), Mode} of
            {{error, _}, reject} -> ok;
            {{ok, T}, _} ->
                try
                    {ok, _} = ssl:recv(T, 0, 2000),
                    Headers = <<"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: ">>,
                    case Mode of
                        oversized ->
                            ok = ssl:send(T, [Headers, <<"65\r\n\r\n">>]),
                            {error, closed} = ssl:recv(T, 0, 1000);
                        {body, B} -> ok = ssl:send(T, [Headers, integer_to_binary(byte_size(B)), <<"\r\n\r\n">>, B])
                    end
                after ssl:close(T) end
        end
    end),
    try
        URL = <<"https://localhost:", (integer_to_binary(Port))/binary, "/mcp">>,
        Result = pig_proxy_mcp_upstream_ffi:post(URL, [], <<"2026-07-28">>, 2, <<"tools/list">>, <<"{}">>, 64),
        receive {'DOWN', Mon, process, Pid, Reason} -> normal = Reason after 4000 -> error(tls_fixture_timeout) end,
        Result
    after ssl:close(L) end.
