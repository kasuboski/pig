-module(pig_proxy_mcp_upstream_test_ffi).
-export([fixture/2, fixture_2025/2, short_deadline/1]).

fixture(Steps, Run) -> fixture(Steps, Run, modern).
fixture_2025(Steps, Run) -> fixture(Steps, Run, compatibility).

fixture(Steps, Run, Revision) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127,0,0,1}}]),
    {ok, Port} = inet:port(Listener),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/mcp?fixture=1">>,
    Parent = self(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        serve(Listener, Steps, Revision),
        Parent ! {self(), done}
    end),
    try
        Value = Run(Url),
        Pid ! check_backlog,
        receive
            {Pid, done} ->
                demonitor(Monitor, [flush]),
                Value;
            {'DOWN', Monitor, process, Pid, Reason} -> error({fixture_failed, Reason})
        after 3000 -> error(fixture_incomplete)
        end
    after
        gen_tcp:close(Listener),
        exit(Pid, kill),
        demonitor(Monitor, [flush])
    end.

serve(Listener, [], _) ->
    %% Assert that no request is queued after the expected sequence.
    receive
        check_backlog -> ok
    end,
    case gen_tcp:accept(Listener, 0) of
        {error, timeout} -> ok;
        {ok, Socket} -> gen_tcp:close(Socket), error(unexpected_request)
    end;
serve(Listener, [{Method, Cursor, Response} | Rest], Revision) ->
    {ok, Socket} = gen_tcp:accept(Listener, 3000),
    try
        ok = inet:setopts(Socket, [{packet, http_bin}]),
        {ok, {http_request, 'POST', {abs_path, <<"/mcp?fixture=1">>}, _}} = gen_tcp:recv(Socket, 0, 2000),
        Headers = headers(Socket, #{}),
        false = maps:is_key(<<"mcp-session-id">>, Headers),
        ok = inet:setopts(Socket, [{packet, raw}]),
        Size = binary_to_integer(maps:get(<<"content-length">>, Headers)),
        {ok, Body} = gen_tcp:recv(Socket, Size, 2000),
        #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := Method} = Frame = json:decode(Body),
        Params = maps:get(<<"params">>, Frame, #{}),
        Cursor = maps:get(<<"cursor">>, Params, <<>>),
        check_request(Revision, Method, Headers, Frame, Params),
        respond(Socket, Response, maps:get(<<"id">>, Frame, 0))
    after
        gen_tcp:close(Socket)
    end,
    serve(Listener, Rest, Revision).

check_request(modern, Method, Headers, _Frame, Params) ->
    <<"Bearer fixture-token">> = maps:get(<<"authorization">>, Headers),
    Method = maps:get(<<"mcp-method">>, Headers),
    <<"2026-07-28">> = maps:get(<<"mcp-protocol-version">>, Headers),
    #{<<"io.modelcontextprotocol/protocolVersion">> := <<"2026-07-28">>,
      <<"io.modelcontextprotocol/clientCapabilities">> := Caps} = maps:get(<<"_meta">>, Params),
    0 = map_size(Caps),
    case Method of
        <<"tools/call">> ->
            <<"read_exact">> = maps:get(<<"mcp-name">>, Headers),
            <<"7">> = maps:get(<<"mcp-param-ref">>, Headers),
            check_arguments(Params);
        _ -> false = maps:is_key(<<"mcp-name">>, Headers)
    end;
check_request(compatibility, Method, Headers, Frame, Params) ->
    <<"fixture-token">> = maps:get(<<"x-api-key">>, Headers),
    false = maps:is_key(<<"authorization">>, Headers),
    false = maps:is_key(<<"mcp-method">>, Headers),
    false = maps:is_key(<<"mcp-name">>, Headers),
    false = maps:is_key(<<"mcp-param-ref">>, Headers),
    false = maps:is_key(<<"_meta">>, Params),
    case Method of
        <<"initialize">> ->
            false = maps:is_key(<<"mcp-protocol-version">>, Headers),
            #{<<"protocolVersion">> := <<"2025-11-25">>, <<"clientInfo">> := #{},
              <<"capabilities">> := #{}} = Params;
        _ ->
            <<"2025-11-25">> = maps:get(<<"mcp-protocol-version">>, Headers),
            case Method of
                <<"notifications/initialized">> -> false = maps:is_key(<<"id">>, Frame);
                <<"tools/call">> -> check_arguments(Params);
                <<"tools/list">> -> ok
            end
    end.

check_arguments(Params) ->
    #{<<"name">> := <<"read_exact">>, <<"arguments">> := #{<<"id">> := 7}} = Params.

headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 2000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, Key, _, Value}} ->
            Name = case is_atom(Key) of true -> atom_to_binary(Key); false -> Key end,
            headers(Socket, Acc#{string:lowercase(Name) => Value})
    end.

respond(Socket, <<"initialize_2025">>, Id) ->
    initialize(Socket, Id, <<"2025-11-25">>, <<>>);
respond(Socket, <<"initialize_older">>, Id) ->
    initialize(Socket, Id, <<"2025-06-18">>, <<>>);
respond(Socket, <<"initialize_sessionful">>, Id) ->
    initialize(Socket, Id, <<"2025-11-25">>, <<"Mcp-Session-Id: unwanted\r\n">>);
respond(Socket, <<"accepted">>, _) ->
    gen_tcp:send(Socket, <<"HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\n\r\n">>);
respond(Socket, <<"catalog_2025">>, Id) ->
    legacy_reply(Socket, Id, #{<<"tools">> => [tool(<<"read_exact">>)]}, <<>>);
respond(Socket, <<"extra_tool_2025">>, Id) ->
    legacy_reply(Socket, Id, #{<<"tools">> => [tool(<<"read_exact">>), tool(<<"unexpected">>)]}, <<>>);
respond(Socket, <<"call_2025">>, Id) ->
    legacy_reply(Socket, Id, #{<<"isError">> => false, <<"content">> => []}, <<>>);
respond(Socket, <<"legacy">>, Id) ->
    json_reply(Socket, Id, #{<<"supportedVersions">> => [<<"2025-11-25">>], <<"capabilities">> => #{<<"tools">> => #{}}}, <<>>);
respond(Socket, <<"discover">>, Id) ->
    json_reply(Socket, Id, #{<<"supportedVersions">> => [<<"2026-07-28">>], <<"capabilities">> => #{<<"tools">> => #{}}}, <<>>);
respond(Socket, <<"padded_page">>, Id) ->
    json_reply(Socket, Id, #{<<"tools">> => [], <<"nextCursor">> => <<"next">>,
        <<"ignored">> => binary:copy(<<"x">>, 1 bsl 20)}, <<>>);
respond(Socket, <<"one_mib_plus">>, _) ->
    gen_tcp:send(Socket, <<"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n",
        "content-length: 1048577\r\n\r\n">>),
    {error, closed} = gen_tcp:recv(Socket, 0, 1000);
respond(Socket, <<"page">>, Id) ->
    json_reply(Socket, Id, #{<<"tools">> => [tool(<<"other">>)], <<"nextCursor">> => <<"next">>}, <<>>);
respond(Socket, <<"final">>, Id) ->
    json_reply(Socket, Id, #{<<"tools">> => [tool(<<"read_exact">>)]}, <<>>);
respond(Socket, <<"sse">>, Id) ->
    Data = iolist_to_binary([<<": heartbeat\r\n\r\ndata: ">>,
        json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"method">> => <<"notifications/progress">>,
                      <<"params">> => #{<<"progressToken">> => 1, <<"progress">> => 1}}), <<"\r\n\r\ndata: ">>,
        frame(Id, #{<<"isError">> => true, <<"content">> => []}), <<"\r\n\r\n">>]),
    gen_tcp:send(Socket, [<<"HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
        "transfer-encoding: chunked\r\n\r\n">>, integer_to_binary(byte_size(Data), 16),
        <<"\r\n">>, Data, <<"\r\n">>]),
    %% Leave the stream open until the client closes after the correlated frame.
    {error, closed} = gen_tcp:recv(Socket, 0, 2000);
respond(Socket, <<"redirect">>, _) ->
    gen_tcp:send(Socket, <<"HTTP/1.1 307 Temporary Redirect\r\nlocation: /mcp?fixture=1\r\n",
        "content-length: 0\r\n\r\n">>);
respond(Socket, <<"oversized">>, _) ->
    gen_tcp:send(Socket, <<"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n",
        "transfer-encoding: chunked\r\n\r\n200001\r\n">>),
    %% No bytes of the oversized chunk are needed to reject it.
    {error, closed} = gen_tcp:recv(Socket, 0, 2000);
respond(Socket, <<"rejected">>, Id) ->
    Body = json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id,
        <<"error">> => #{<<"code">> => -32020, <<"message">> => <<"Header mismatch">>}}),
    gen_tcp:send(Socket, [<<"HTTP/1.1 400 Bad Request\r\ncontent-type: application/json\r\ncontent-length: ">>,
        integer_to_binary(iolist_size(Body)), <<"\r\n\r\n">>, Body]);
respond(_, <<"disconnect">>, _) -> ok;
respond(Socket, <<"timeout">>, _) ->
    {error, closed} = gen_tcp:recv(Socket, 0, 8000).

tool(Name) ->
    #{<<"name">> => Name, <<"inputSchema">> =>
        #{<<"type">> => <<"object">>, <<"required">> => [<<"id">>],
          <<"properties">> => #{<<"id">> => #{<<"type">> => <<"integer">>, <<"x-mcp-header">> => <<"Ref">>}},
          <<"additionalProperties">> => false},
      <<"outputSchema">> => #{<<"type">> => <<"object">>}}.

initialize(Socket, Id, Version, Extra) ->
    legacy_reply(Socket, Id, #{<<"protocolVersion">> => Version,
        <<"serverInfo">> => #{<<"name">> => <<"fixture">>, <<"version">> => <<"1">>},
        <<"capabilities">> => #{<<"tools">> => #{}}}, Extra).

legacy_reply(Socket, Id, Result, Extra) ->
    Body = json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}),
    json_response(Socket, Body, Extra).

json_reply(Socket, Id, Result, Extra) ->
    Body = frame(Id, Result#{<<"ttlMs">> => 0, <<"cacheScope">> => <<"private">>}),
    json_response(Socket, Body, Extra).

json_response(Socket, Body, Extra) ->
    gen_tcp:send(Socket, [<<"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n">>, Extra,
        <<"content-length: ">>, integer_to_binary(iolist_size(Body)), <<"\r\n\r\n">>, Body]).

frame(Id, Result) -> json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result#{<<"resultType">> => <<"complete">>}}).

short_deadline(Run) ->
    Slots = pig_proxy_mcp_upstream_ffi:new_slots(),
    pig_proxy_mcp_upstream_ffi:bounded(Slots, 300, Run).
