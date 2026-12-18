-module(golem_ffi).
-export([read_line/0]).

%% Read one line from standard input as UTF-8. Returns {error, nil} at the end.
read_line() ->
    ok = io:setopts(standard_io, [{encoding, unicode}]),
    case io:get_line("") of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Line -> {ok, unicode:characters_to_binary(Line)}
    end.
