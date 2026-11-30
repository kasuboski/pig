-module(pig_proxy_composio_ffi).
-export([read_inventory/1]).
-include_lib("kernel/include/file.hrl").

-define(MAX_BYTES, 65536).

%% The operator supplies a path in a trusted directory. Refuse symlinks and
%% check the opened file's inode and permissions before reading its contents.
read_inventory(Path) ->
    case file:read_link_info(Path) of
        {ok, Info = #file_info{type = regular, mode = Mode}}
          when Mode band 8#077 =:= 0 ->
            read_regular(Path, Info);
        _ -> {error, nil}
    end.

read_regular(Path, #file_info{inode = Inode, major_device = Device}) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, File} ->
            try
                case file:read_file_info(File) of
                    {ok, #file_info{type = regular, inode = Inode,
                                    major_device = Device, mode = Mode}}
                      when Mode band 8#077 =:= 0 ->
                        case file:read(File, ?MAX_BYTES + 1) of
                            {ok, Data} when byte_size(Data) =< ?MAX_BYTES ->
                                case unicode:characters_to_binary(Data) of
                                    Text when is_binary(Text) -> {ok, Text};
                                    _ -> {error, nil}
                                end;
                            _ -> {error, nil}
                        end;
                    _ -> {error, nil}
                end
            after file:close(File)
            end;
        _ -> {error, nil}
    end.
