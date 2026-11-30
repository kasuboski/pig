-module(pig_proxy_mcp_ingress_loopback_test_ffi).
-export([exchange/2, with_listener/2]).

exchange(Port, Request) ->
    case gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000) of
        {ok, Socket} ->
            try
                ok = gen_tcp:send(Socket, Request),
                case gen_tcp:recv(Socket, 0, 2000) of
                    {ok, Response} -> {ok, Response};
                    _ -> {error, nil}
                end
            after gen_tcp:close(Socket)
            end;
        _ -> {error, nil}
    end.

with_listener(Pid, Test) ->
    unlink(Pid),
    try Test()
    after pig_proxy_server_ffi:stop_listener(Pid)
    end.
