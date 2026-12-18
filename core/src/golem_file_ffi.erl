-module(golem_file_ffi).
-export([read_regular/2]).

-include_lib("kernel/include/file.hrl").

%% Read a regular file of at most Max bytes. Links, folders, FIFOs and
%% devices are refused before opening, and the file must be the same one
%% (same inode) after the read. Reads at most Max + 1 bytes, so a huge or
%% growing file costs little.
read_regular(Path, Max) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = regular, size = Size} = Before} when Size =< Max ->
            case file:open(Path, [read, raw, binary]) of
                {ok, Fd} ->
                    Read = file:read(Fd, Max + 1),
                    file:close(Fd),
                    After = file:read_link_info(Path, [raw]),
                    case {Read, After} of
                        {eof, {ok, A}} when A#file_info.inode =:= Before#file_info.inode,
                                            A#file_info.type =:= regular ->
                            {ok, <<>>};
                        {{ok, Bin}, {ok, A}} when byte_size(Bin) =< Max,
                                                  A#file_info.inode =:= Before#file_info.inode,
                                                  A#file_info.major_device =:= Before#file_info.major_device,
                                                  A#file_info.type =:= regular ->
                            {ok, Bin};
                        {{ok, _}, _} -> {error, <<"changed or grew while it was read">>};
                        _ -> {error, <<"changed while it was read">>}
                    end;
                {error, _} -> {error, <<"cannot open it">>}
            end;
        {ok, #file_info{type = regular}} -> {error, <<"too big">>};
        {ok, _} -> {error, <<"not a plain file">>};
        {error, _} -> {error, <<"cannot read it">>}
    end.
