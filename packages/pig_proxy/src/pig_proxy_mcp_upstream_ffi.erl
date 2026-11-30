-module(pig_proxy_mcp_upstream_ffi).
-export([platform_request/5, validate_endpoint/2, post/7, check_discovery/2, initialize_compatibility/3, decode_page/3,
         call_params/4, new_slots/0, bounded/3, call_post/4, parallel/2,
         observe_source/4, observe_authorization/2, observe_catalog/3]).

-define(MAX_BODY, 2097152).
-define(COMPATIBILITY, <<"2025-11-25">>).

validate_endpoint(Url, Credential) ->
    try
        #{scheme := Scheme, host := Host} = Parsed = uri_string:parse(Url),
        true = byte_size(Host) > 0 andalso byte_size(Url) =< 8192 andalso visible(Url, 33),
        false = maps:is_key(userinfo, Parsed) orelse maps:is_key(fragment, Parsed),
        true = Scheme =:= <<"https">> orelse
            (Scheme =:= <<"http">> andalso lists:member(Host, [<<"127.0.0.1">>, <<"::1">>])),
        {ok, credential_headers(Credential)}
    catch _:_ -> {error, unavailable}
    end.

credential_headers(anonymous) -> [];
credential_headers({bearer, Token}) ->
    checked_header(<<"authorization">>, <<"Bearer ", Token/binary>>);
credential_headers({basic, User, Password}) ->
    nomatch = binary:match(User, <<":">>),
    Encoded = base64:encode(<<User/binary, ":", Password/binary>>),
    checked_header(<<"authorization">>, <<"Basic ", Encoded/binary>>);
credential_headers({header, Name, Value}) ->
    Lower = string:lowercase(Name),
    nomatch = string:prefix(Lower, <<"mcp-">>),
    false = lists:member(Lower, [<<"host">>, <<"connection">>, <<"content-length">>,
        <<"transfer-encoding">>, <<"upgrade">>, <<"accept">>, <<"content-type">>,
        <<"accept-encoding">>,
        <<"proxy-authorization">>, <<"expect">>, <<"te">>, <<"trailer">>,
        <<"keep-alive">>, <<"proxy-connection">>, <<"last-event-id">>]),
    checked_header(Lower, Value).

checked_header(Name, Value) ->
    match = re:run(Name, <<"^[a-z0-9!#$%&'*+.^_`|~-]+$">>, [{capture, none}, dollar_endonly]),
    true = byte_size(Value) =< 8192 andalso visible(Value, 32),
    [{Name, Value}].

visible(Value, Min) ->
    byte_size(Value) > 0 andalso
        lists:all(fun(C) -> C >= Min andalso C =< 126 end, binary_to_list(Value)).

post(Url, Credentials, Version, Id, Method, ParamsJson, Limit) ->
    try
        {Body, ProtocolHeaders} = rpc_request(Version, Id, Method, decode_json(ParamsJson)),
        #{scheme := Scheme, host := Host} = Parsed = uri_string:parse(Url),
        DefaultPort = case Scheme of <<"https">> -> 443; <<"http">> -> 80 end,
        Port = maps:get(port, Parsed, DefaultPort),
        Path = case maps:get(path, Parsed, <<>>) of <<>> -> <<"/">>; P -> P end,
        Target = case maps:find(query, Parsed) of
            {ok, Query} -> <<Path/binary, "?", Query/binary>>;
            error -> Path
        end,
        Headers = Credentials ++ [
            {<<"host">>, authority(Host, Port)},
            {<<"accept">>, <<"application/json, text/event-stream">>},
            {<<"content-type">>, <<"application/json">>},
            {<<"content-length">>, integer_to_binary(byte_size(Body))},
            {<<"connection">>, <<"close">>}
        ] ++ ProtocolHeaders,
        {ok, Socket} = connect(Scheme, Host, Port),
        try
            case Method of <<"tools/call">> -> dispatch_started(); _ -> ok end,
            ok = send(Socket, [<<"POST ">>, Target, <<" HTTP/1.1\r\n">>,
                [[Key, <<": ">>, Value, <<"\r\n">>] || {Key, Value} <- Headers],
                <<"\r\n">>, Body]),
            {ok, {http_response, _, Status, _}} = recv(Socket, 0),
            {ok, ResponseHeaders} = read_headers(Socket, [], 32768),
            case Version of
                ?COMPATIBILITY -> [] = header(ResponseHeaders, <<"mcp-session-id">>);
                _ -> ok
            end,
            case {Version, Method, Status} of
                {?COMPATIBILITY, <<"notifications/initialized">>, 202} ->
                    case chunk(body_reader(Socket, ResponseHeaders, Limit), Limit) of
                        done -> {ok, {<<>>, Limit}};
                        _ -> {error, invalid_response}
                    end;
                {?COMPATIBILITY, <<"notifications/initialized">>, _} ->
                    {error, invalid_response};
                _ -> response(Socket, Status, ResponseHeaders, {Id, Method, Version}, Limit)
            end
        after
            close(Socket)
        end
    catch
        error:{badmatch, {error, timeout}} -> {error, timed_out};
        error:{badmatch, {error, invalid_response}} -> {error, invalid_response};
        error:invalid_response -> {error, invalid_response};
        _:_ -> {error, unavailable}
    end.

rpc_request(?COMPATIBILITY, Id, Method, Params) ->
    Frame = #{<<"jsonrpc">> => <<"2.0">>, <<"method">> => Method},
    VersionHeader = [{<<"mcp-protocol-version">>, ?COMPATIBILITY}],
    case Method of
        <<"initialize">> -> {encode(Frame#{<<"id">> => Id, <<"params">> => Params}), []};
        <<"notifications/initialized">> -> {encode(Frame), VersionHeader};
        _ -> {encode(Frame#{<<"id">> => Id, <<"params">> => Params}), VersionHeader}
    end;
rpc_request(Version, Id, Method, Params) ->
    Meta = #{<<"io.modelcontextprotocol/protocolVersion">> => Version,
             <<"io.modelcontextprotocol/clientCapabilities">> => #{},
             <<"io.modelcontextprotocol/clientInfo">> => client_info()},
    Body = encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"method">> => Method,
                    <<"params">> => Params#{<<"_meta">> => Meta}}),
    Mirrored = case Method of
        <<"tools/call">> -> [{<<"mcp-name">>, header_value(maps:get(<<"name">>, Params))}];
        _ -> []
    end,
    {Body, [{<<"mcp-method">>, Method}, {<<"mcp-protocol-version">>, Version} | Mirrored]}.

client_info() -> #{<<"name">> => <<"pig-proxy">>, <<"version">> => <<"1">>}.

initialize_compatibility(Url, Headers, Limit) ->
    Params = encode(#{<<"protocolVersion">> => ?COMPATIBILITY,
        <<"capabilities">> => #{}, <<"clientInfo">> => client_info()}),
    case post(Url, Headers, ?COMPATIBILITY, 1, <<"initialize">>, Params, Limit) of
        {ok, {Body, Left}} ->
            case decode_json(Body) of
                #{<<"protocolVersion">> := ?COMPATIBILITY,
                  <<"capabilities">> := #{<<"tools">> := Tools},
                  <<"serverInfo">> := #{<<"name">> := Name, <<"version">> := Version}}
                  when is_map(Tools), is_binary(Name), is_binary(Version) ->
                    case post(Url, Headers, ?COMPATIBILITY, nil,
                              <<"notifications/initialized">>, <<"{}">>, Left) of
                        {ok, {<<>>, Remaining}} -> {ok, Remaining};
                        {error, _} = Error -> Error
                    end;
                _ -> {error, invalid_response}
            end;
        {error, _} = Error -> Error
    end.

%% The worker owns the socket. The total deadline includes DNS and TLS.
platform_request(Method, Url, [{<<"x-api-key">>, Key}], Timeout, Limit)
  when Timeout > 0, Timeout =< 2500, Limit > 0, Limit =< 262144 ->
    Reply = bounded(new_slots(), Timeout, fun() ->
        Verb = case Method of get -> <<"GET">>; delete -> <<"DELETE">> end,
        Host = <<"backend.composio.dev">>,
        <<"https://backend.composio.dev/", Rest/binary>> = Url,
        true = visible(Rest, 33) andalso byte_size(Rest) =< 8192,
        nomatch = binary:match(Rest, [<<"?">>, <<"#">>]),
        Headers = checked_header(<<"x-api-key">>, Key),
        {ok, Socket} = connect(<<"https">>, Host, 443),
        try
            ok = send(Socket, [Verb, <<" /">>, Rest, <<" HTTP/1.1\r\n">>,
                <<"host: backend.composio.dev\r\naccept: application/json\r\nconnection: close\r\n">>,
                [[Name, <<": ">>, Value, <<"\r\n">>] || {Name, Value} <- Headers],
                <<"\r\n">>]),
            {ok, {http_response, _, Status, _}} = recv(Socket, 0),
            {ok, ResponseHeaders} = read_headers(Socket, [], 32768),
            Body = case Status of
                204 -> <<>>;
                304 -> <<>>;
                _ -> read_platform_body(body_reader(Socket, ResponseHeaders, Limit), Limit, [])
            end,
            Body = unicode:characters_to_binary(Body),
            {ok, {Status, Body}}
        after close(Socket)
        end
    end),
    case Reply of {ok, _} -> Reply; _ -> {error, nil} end;
platform_request(_, _, _, _, _) -> {error, nil}.

read_platform_body(Reader, Remaining, Acc) ->
    case chunk(Reader, Remaining) of
        {ok, Bytes, Left, Next} -> read_platform_body(Next, Left, [Bytes | Acc]);
        done -> iolist_to_binary(lists:reverse(Acc));
        _ -> error(invalid_response)
    end.

authority(Host, Port) ->
    Name = case binary:match(Host, <<":">>) of
        nomatch -> Host;
        _ -> <<"[", Host/binary, "]">>
    end,
    <<Name/binary, ":", (integer_to_binary(Port))/binary>>.

connect(Scheme, HostBin, Port) ->
    Host = binary_to_list(HostBin),
    Family = case inet:parse_address(Host) of
        {ok, Address} when tuple_size(Address) =:= 8 -> [inet6];
        _ -> []
    end,
    Options = [binary, {active, false}, {packet, http_bin}, {packet_size, 8192},
               {recbuf, 16384}, {send_timeout, 5000} | Family],
    case Scheme of
        <<"http">> ->
            {ok, Socket} = gen_tcp:connect(Host, Port, Options, 5000),
            {ok, {gen_tcp, Socket}};
        <<"https">> ->
            {ok, _} = application:ensure_all_started(ssl),
            Tls = [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
                   {customize_hostname_check,
                    [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
            {ok, Socket} = ssl:connect(Host, Port, Options ++ Tls, 5000),
            {ok, {ssl, Socket}}
    end.

recv({Mod, Socket}, Length) -> Mod:recv(Socket, Length, 5000).
send({Mod, Socket}, Bytes) -> Mod:send(Socket, Bytes).
close({Mod, Socket}) -> Mod:close(Socket).
setopts({gen_tcp, Socket}, Options) -> inet:setopts(Socket, Options);
setopts({ssl, Socket}, Options) -> ssl:setopts(Socket, Options).

read_headers(_, _, Left) when Left < 0 -> {error, invalid_response};
read_headers(Socket, Acc, Left) ->
    case recv(Socket, 0) of
        {ok, http_eoh} ->
            ok = setopts(Socket, [{packet, raw}]),
            {ok, Acc};
        {ok, {http_header, _, Key, _, Value}} ->
            Name = case is_atom(Key) of true -> atom_to_binary(Key); false -> Key end,
            read_headers(Socket, [{string:lowercase(Name), Value} | Acc],
                         Left - byte_size(Name) - byte_size(Value) - 4);
        {error, _} = Error -> Error;
        _ -> {error, invalid_response}
    end.

body_reader(Socket, Headers, Limit) ->
    case {header(Headers, <<"transfer-encoding">>), header(Headers, <<"content-length">>),
          header(Headers, <<"content-encoding">>)} of
        {[], [], []} -> {Socket, until_close};
        {[], [Length], []} ->
            Size = binary_to_integer(Length),
            case Size >= 0 andalso Size =< Limit of
                true -> {Socket, {length, Size}};
                false -> error(invalid_response)
            end;
        {[Encoding], [], []} ->
            <<"chunked">> = string:lowercase(Encoding),
            {Socket, chunk_size};
        _ -> error(invalid_response)
    end.
header_value(Value) ->
    Sentinel = case Value of
        <<"=?base64?", Rest/binary>> when byte_size(Rest) >= 2 -> binary:part(Rest, byte_size(Rest)-2, 2) =:= <<"?=">>;
        _ -> false
    end,
    case visible(Value, 32) andalso Value =:= string:trim(Value) andalso not Sentinel of
        true -> Value;
        false -> <<"=?base64?", (base64:encode(Value))/binary, "?=">>
    end.

response(Conn, 200, Headers, Id, Limit) ->
    case header(Headers, <<"content-type">>) of
        [Media] ->
            [Mime | _] = binary:split(Media, <<";">>),
            Reader = body_reader(Conn, Headers, Limit),
            case string:lowercase(string:trim(Mime)) of
                <<"application/json">> -> read_json(Reader, Id, Limit, []);
                <<"text/event-stream">> -> read_sse(Reader, Id, Limit, <<>>, []);
                _ -> {error, invalid_response}
            end;
        _ -> {error, invalid_response}
    end;
response(Conn, Status, Headers, Id, Limit) when Status =:= 400; Status =:= 404 ->
    %% Modern protocol rejections carry a correlated error. A bare HTTP failure
    %% does not prove whether a dispatched tool actually ran.
    case response(Conn, 200, Headers, Id, Limit) of
        {error, rejected} = Rejected -> Rejected;
        _ -> {error, unavailable}
    end;
response(_, _, _, _, _) -> {error, unavailable}.

header(Headers, Name) ->
    [Value || {Key, Value} <- Headers, string:lowercase(Key) =:= Name].

read_json(Conn, Id, Remaining, Acc) ->
    case chunk(Conn, Remaining) of
        {ok, Bytes, Left, Next} -> read_json(Next, Id, Left, [Bytes | Acc]);
        done ->
            case rpc_result(iolist_to_binary(lists:reverse(Acc)), Id, Remaining) of
                unrelated -> {error, invalid_response};
                Reply -> Reply
            end;
        Error -> Error
    end.

read_sse(Conn, Id, Remaining, Partial, Data) ->
    case chunk(Conn, Remaining) of
        {ok, Bytes, Left, Next} ->
            sse_lines(Next, Id, Left, <<Partial/binary, Bytes/binary>>, Data);
        done -> {error, invalid_response};
        Error -> Error
    end.

sse_lines(Conn, Id, Remaining, Bytes, Data) ->
    case binary:split(Bytes, <<"\n">>) of
        [Partial] -> read_sse(Conn, Id, Remaining, Partial, Data);
        [Line0, Rest] ->
            Line = string:trim(Line0, trailing, "\r"),
            case Line of
                <<>> when Data =/= [] ->
                    Payload = iolist_to_binary(lists:join(<<"\n">>, lists:reverse(Data))),
                    case rpc_result(Payload, Id, Remaining) of
                        unrelated -> sse_lines(Conn, Id, Remaining, Rest, []);
                        Reply -> Reply
                    end;
                <<"data:", Value/binary>> ->
                    Field = case Value of <<" ", Tail/binary>> -> Tail; _ -> Value end,
                    sse_lines(Conn, Id, Remaining, Rest, [Field | Data]);
                <<"data">> -> sse_lines(Conn, Id, Remaining, Rest, [<<>> | Data]);
                _ -> sse_lines(Conn, Id, Remaining, Rest, Data)
            end
    end.

chunk({Socket, until_close}, Remaining) ->
    case recv(Socket, 0) of
        {ok, Bytes} when byte_size(Bytes) =< Remaining ->
            {ok, Bytes, Remaining - byte_size(Bytes), {Socket, until_close}};
        {error, closed} -> done;
        {error, timeout} -> {error, timed_out};
        _ -> {error, invalid_response}
    end;
chunk({_, {length, 0}}, _) -> done;
chunk({Socket, {length, Length}}, Remaining) ->
    read_part(Socket, Length, Remaining, length);
chunk({Socket, {chunk, 0}}, Remaining) ->
    case recv(Socket, 2) of
        {ok, <<"\r\n">>} -> chunk({Socket, chunk_size}, Remaining);
        {error, timeout} -> {error, timed_out};
        _ -> {error, invalid_response}
    end;
chunk({Socket, {chunk, Size}}, Remaining) ->
    read_part(Socket, Size, Remaining, chunk);
chunk({Socket, chunk_size}, Remaining) ->
    ok = setopts(Socket, [{packet, line}, {packet_size, 1024}]),
    Line = recv(Socket, 0),
    ok = setopts(Socket, [{packet, raw}]),
    case Line of
        {ok, Bytes} ->
            [Hex | _] = binary:split(strip_crlf(Bytes), <<";">>),
            case re:run(Hex, <<"^[0-9A-Fa-f]{1,8}$">>, [{capture, none}]) of
                match ->
                    case binary_to_integer(Hex, 16) of
                        0 -> done;
                        Size when Size =< Remaining ->
                            chunk({Socket, {chunk, Size}}, Remaining);
                        _ -> {error, invalid_response}
                    end;
                nomatch -> {error, invalid_response}
            end;
        {error, timeout} -> {error, timed_out};
        _ -> {error, invalid_response}
    end.

read_part(Socket, Size, Remaining, Kind) ->
    Count = min(Size, 16384),
    case recv(Socket, Count) of
        {ok, Bytes} -> {ok, Bytes, Remaining - Count, {Socket, {Kind, Size - Count}}};
        {error, timeout} -> {error, timed_out};
        _ -> {error, invalid_response}
    end.
rpc_result(Bytes, {Id, Method, Version}, Remaining) ->
    try
        case decode_json(Bytes) of
            #{<<"jsonrpc">> := <<"2.0">>, <<"id">> := Id} = Frame ->
                case {maps:find(<<"result">>, Frame), maps:find(<<"error">>, Frame)} of
                    {{ok, Value}, error} when is_map(Value) ->
                        true = Version =:= ?COMPATIBILITY orelse
                            maps:get(<<"resultType">>, Value, undefined) =:= <<"complete">>,
                        true = Method =/= <<"tools/call">> orelse is_list(maps:get(<<"content">>, Value)),
                        {ok, {encode(Value), Remaining}};
                    {error, {ok, #{<<"code">> := Code, <<"message">> := Message}}}
                      when is_integer(Code), is_binary(Message) -> {error, rejected};
                    _ -> {error, invalid_response}
                end;
            #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := <<"notifications/", _/binary>>} = Notice
              when not is_map_key(<<"id">>, Notice) -> unrelated;
            _ -> {error, invalid_response}
        end
    catch _:_ -> {error, invalid_response}
    end.

cacheable(#{<<"ttlMs">> := TTL, <<"cacheScope">> := Scope}) ->
    is_integer(TTL) andalso TTL >= 0 andalso lists:member(Scope, [<<"private">>, <<"public">>]).

check_discovery(Body, Revision) ->
    try
        #{<<"supportedVersions">> := Versions, <<"capabilities">> := #{<<"tools">> := Tools}} = Reply = decode_json(Body),
        true = cacheable(Reply) andalso is_map(Tools) andalso lists:all(fun is_binary/1, Versions) andalso lists:member(Revision, Versions),
        {ok, nil}
    catch _:_ -> {error, invalid_response} end.

decode_page(Body, Retain, Revision) ->
    try
        #{<<"tools">> := Raw} = Page = decode_json(Body),
        true = (Revision =:= stateless2025 orelse cacheable(Page))
            andalso is_list(Raw) andalso length(Raw) =< 256,
        Cursor = case maps:find(<<"nextCursor">>, Page) of
            error -> none;
            {ok, C} when is_binary(C), byte_size(C) > 0, byte_size(C) =< 4096 -> {some, C}
        end,
        {Names, Tools} = lists:foldr(fun(T, {Ns, Ts}) ->
            {Name, Kept} = decode_tool(T, Retain, Revision),
            {[Name | Ns], Kept ++ Ts}
        end, {[], []}, Raw),
        {ok, {Cursor, Names, Tools}}
    catch _:_ -> {error, invalid_response}
    end.

decode_tool(#{<<"name">> := Name, <<"inputSchema">> := #{<<"type">> := <<"object">>} = Schema} = Tool, Retain, Revision)
  when is_binary(Name), byte_size(Name) > 0, byte_size(Name) =< 256 ->
    Description = maps:get(<<"description">>, Tool, <<>>),
    true = is_binary(Description),
    Output = case maps:find(<<"outputSchema">>, Tool) of
        error -> none;
        {ok, #{<<"type">> := <<"object">>} = Out} -> {some, Out}
    end,
    case lists:member(Name, Retain) of
        false -> {binary:copy(Name), []};
        true ->
            %% Extract the upstream's HTTP annotations; Pig itself advertises none.
            %% Invalid annotations exclude the tool, not its name from pin verification.
            try tool_schema(Schema, Revision) of
                {Public, Mirrors} ->
                    Encoded = case Output of none -> none; {some, O} -> {some, encode(O)} end,
                    {Name, [{tool, Name, Description, encode(Public), Encoded, maps:to_list(Mirrors)}]}
            catch throw:invalid_annotation -> {binary:copy(Name), []} end
    end.

tool_schema(Schema, stateless2025) ->
    {Public, _} = schema_headers(Schema, [], #{}),
    {Public, #{}};
tool_schema(Schema, stateless2026) -> schema_headers(Schema, [], #{}).

schema_headers(Schema, Path, Seen) when is_map(Schema) ->
    maps:fold(fun
        (<<"x-mcp-header">>, Header, {Public, Acc}) ->
            Valid = Path =/= [] andalso is_binary(Header) andalso
                lists:member(maps:get(<<"type">>, Schema, none), [<<"boolean">>, <<"string">>, <<"integer">>]) andalso
                re:run(Header, <<"^[a-zA-Z0-9!#$%&'*+.^_`|~-]+$">>, [{capture, none}, dollar_endonly]) =:= match,
            Valid orelse throw(invalid_annotation),
            Key = string:lowercase(Header),
            maps:is_key(Key, Acc) andalso throw(invalid_annotation),
            {Public, Acc#{Key => lists:reverse(Path)}};
        (<<"properties">> = Key, Props, {Public, Acc}) when is_map(Props) ->
            {Clean, Next} = maps:fold(fun(Name, Rule, {P, A}) ->
                {Child, A1} = schema_headers(Rule, [Name | Path], A),
                {P#{Name => Child}, A1}
            end, {#{}, Acc}, Props),
            {Public#{Key => Clean}, Next};
        (Key, Value, {Public, Acc}) ->
            annotated(Value) andalso throw(invalid_annotation),
            {Public#{Key => Value}, Acc}
    end, {#{}, Seen}, Schema);
schema_headers(Value, _, Seen) ->
    annotated(Value) andalso throw(invalid_annotation), {Value, Seen}.

annotated(Map) when is_map(Map) -> maps:is_key(<<"x-mcp-header">>, Map) orelse lists:any(fun annotated/1, maps:values(Map));
annotated(List) when is_list(List) -> lists:any(fun annotated/1, List);
annotated(_) -> false.

call_params(Name, Schema, Arguments, Mirrors) ->
    try
        Args = decode_json(Arguments),
        true = is_map(Args) andalso matches(decode_json(Schema), Args, 0),
        Headers = lists:flatmap(fun({Header, Path}) ->
            case lists:foldl(fun(K, M) when is_map(M) -> maps:get(K, M, null); (_, _) -> null end, Args, Path) of
                null -> [];
                V -> checked_header(<<"mcp-param-", Header/binary>>, header_value(parameter_value(V)))
            end
        end, Mirrors),
        {ok, {encode(#{<<"name">> => Name, <<"arguments">> => Args}), Headers}}
    catch _:_ -> {error, invalid_arguments}
    end.

parameter_value(Value) when is_binary(Value) -> Value;
parameter_value(Value) when is_integer(Value), abs(Value) < 9007199254740992 -> integer_to_binary(Value);
parameter_value(Value) when is_boolean(Value) -> atom_to_binary(Value).

%% Reject unknown assertions. Annotation fields have no effect on validation.
matches(Schema, Value, Depth) when is_map(Schema), Depth < 32 ->
    maps:fold(fun(Key, Rule, Valid) ->
        Valid andalso constraint(Key, Rule, Value, Schema, Depth + 1)
    end, true, Schema);
matches(true, _, _) -> true;
matches(_, _, _) -> false.

constraint(<<"type">>, <<"object">>, Value, _, _) -> is_map(Value);
constraint(<<"type">>, <<"array">>, Value, _, _) -> is_list(Value);
constraint(<<"type">>, <<"string">>, Value, _, _) -> is_binary(Value);
constraint(<<"type">>, <<"integer">>, Value, _, _) -> is_integer(Value);
constraint(<<"type">>, <<"number">>, Value, _, _) -> is_number(Value);
constraint(<<"type">>, <<"boolean">>, Value, _, _) -> is_boolean(Value);
constraint(<<"type">>, <<"null">>, Value, _, _) -> Value =:= null;
constraint(<<"properties">>, Rules, Value, _, Depth) when is_map(Rules), is_map(Value) ->
    maps:fold(fun(Key, Rule, Valid) ->
        Valid andalso case maps:find(Key, Value) of
            {ok, Actual} -> matches(Rule, Actual, Depth);
            error -> true
        end
    end, true, Rules);
constraint(<<"required">>, Keys, Value, _, _) when is_list(Keys), is_map(Value) ->
    lists:all(fun(Key) -> is_binary(Key) andalso maps:is_key(Key, Value) end, Keys);
constraint(<<"additionalProperties">>, Rule, Value, Schema, Depth) when is_map(Value) ->
    Known = maps:get(<<"properties">>, Schema, #{}),
    maps:fold(fun(Key, Actual, Valid) ->
        Valid andalso (maps:is_key(Key, Known) orelse matches(Rule, Actual, Depth))
    end, true, Value);
constraint(<<"items">>, Rule, Value, _, Depth) when is_list(Value) ->
    lists:all(fun(Item) -> matches(Rule, Item, Depth) end, Value);
constraint(<<"enum">>, Values, Value, _, _) when is_list(Values) ->
    lists:member(Value, Values);
constraint(<<"const">>, Expected, Value, _, _) -> Value =:= Expected;
constraint(Key, _, _, _, _) ->
    lists:member(Key, [<<"title">>, <<"description">>, <<"default">>, <<"examples">>,
                       <<"deprecated">>, <<"readOnly">>, <<"writeOnly">>]).

encode(Value) -> iolist_to_binary(json:encode(Value)).

new_slots() -> atomics:new(1, [{signed, false}]).

bounded(Slots, Timeout, Run) ->
    Caller = self(),
    Ref = make_ref(),
    {Coordinator, Monitor} = spawn_monitor(fun() -> coordinate(Caller, Ref, Slots, Timeout, Run) end),
    receive
        {Ref, Reply} ->
            demonitor(Monitor, [flush]),
            Reply;
        {'DOWN', Monitor, process, Coordinator, _} -> {error, unavailable}
    end.

coordinate(Caller, Ref, Slots, Timeout, Run) ->
    CallerMon = monitor(process, Caller),
    Reply = case take_slot(Slots) of
        false -> {error, busy};
        true ->
            try
                Coordinator = self(),
                {Worker, WorkerMon} = spawn_monitor(fun() ->
                    put(mcp_dispatch_observer, {Coordinator, Ref}),
                    Result = try Run() catch _:_ -> {error, unavailable} end,
                    Coordinator ! {Ref, Result}
                end),
                Deadline = erlang:monotonic_time(millisecond) + Timeout,
                await(Ref, Worker, WorkerMon, CallerMon, Deadline, false)
            after
                atomics:sub(Slots, 1, 1)
            end
    end,
    Caller ! {Ref, Reply}.

take_slot(Slots) ->
    case atomics:get(Slots, 1) of
        Count when Count < 2 ->
            case atomics:compare_exchange(Slots, 1, Count, Count + 1) of
                ok -> true;
                _ -> take_slot(Slots)
            end;
        _ -> false
    end.

await(Ref, Worker, WorkerMon, CallerMon, Deadline, Sent) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, dispatch_started} -> await(Ref, Worker, WorkerMon, CallerMon, Deadline, true);
        {Ref, Result} ->
            demonitor(WorkerMon, [flush]),
            Result;
        {'DOWN', WorkerMon, process, Worker, _} -> timeout_result(Sent, unavailable);
        {'DOWN', CallerMon, process, _, _} ->
            stop_worker(Worker, WorkerMon),
            timeout_result(Sent, unavailable)
    after Left ->
        stop_worker(Worker, WorkerMon),
        %% A dispatch signal can arrive while the worker is being stopped.
        receive {Ref, dispatch_started} -> timeout_result(true, timed_out)
        after 0 -> timeout_result(Sent, timed_out)
        end
    end.

stop_worker(Worker, Monitor) ->
    exit(Worker, kill),
    receive {'DOWN', Monitor, process, Worker, _} -> ok end.

timeout_result(true, _) -> {error, outcome_unknown};
timeout_result(false, Reason) -> {error, Reason}.

dispatch_started() ->
    put(mcp_dispatched, true),
    case get(mcp_dispatch_observer) of
        {Coordinator, Ref} -> Coordinator ! {Ref, dispatch_started};
        undefined -> ok
    end,
    nil.

%% The gateway validates the maximum fan-out at construction time.
parallel(Items, Run) ->
    Caller = self(),
    Workers = lists:map(fun(Item) ->
        spawn_monitor(fun() -> Caller ! {self(), Run(Item)} end)
    end, Items),
    lists:map(fun({Pid, Monitor}) ->
        receive
            {Pid, Value} ->
                demonitor(Monitor, [flush]),
                Value;
            {'DOWN', Monitor, process, Pid, _} -> error(discovery_worker_failed)
        end
    end, Workers).

strip_crlf(Bytes) when byte_size(Bytes) >= 2 ->
    Size = byte_size(Bytes) - 2,
    <<Content:Size/binary, "\r\n">> = Bytes,
    Content.

call_post(Url, Headers, Version, Params) ->
    erase(mcp_dispatched),
    Reply = post(Url, Headers, Version, 10, <<"tools/call">>, Params, ?MAX_BODY),
    case {erase(mcp_dispatched), Reply} of
        {_, {ok, {Result, _}}} -> {ok, Result};
        {_, {error, rejected}} -> Reply;
        {true, {error, _}} -> {error, outcome_unknown};
        _ -> Reply
    end.

decode_json(Bytes) ->
    Push = fun(Key, Value, Acc) ->
        false = maps:is_key(Key, Acc),
        Acc#{Key => Value}
    end,
    {Value, _, Rest} = json:decode(Bytes, nil, #{
        object_start => fun(_) -> #{} end,
        object_push => Push,
        object_finish => fun(Acc, Outer) -> {Acc, Outer} end
    }),
    <<>> = string:trim(Rest),
    Value.

observe_source(Operation, Source, Profile, Run) ->
    Start = erlang:monotonic_time(),
    Reply = Run(),
    Outcome = case Reply of {ok, _} -> ok; {error, Failure} -> Failure end,
    telemetry:execute([pig, mcp, upstream, stop],
        #{duration => erlang:monotonic_time() - Start},
        #{operation => Operation, source => Source, profile => Profile, outcome => Outcome}),
    Reply.

observe_authorization(Profile, Allowed) ->
    telemetry:execute([pig, mcp, authorize], #{count => 1},
        #{profile => Profile, allowed => Allowed}),
    nil.

observe_catalog(Profile, Tools, Degraded) ->
    telemetry:execute([pig, mcp, catalog], #{tools => Tools, degraded_sources => Degraded},
        #{profile => Profile}),
    nil.
