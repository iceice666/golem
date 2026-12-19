-module(golem_ffi).
-export([read_line/0, neuter_tags/1]).

%% Read one line from standard input as UTF-8. Returns {error, nil} at the end.
read_line() ->
    ok = io:setopts(standard_io, [{encoding, unicode}]),
    case io:get_line("") of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Line -> {ok, unicode:characters_to_binary(Line)}
    end.

%% Turn the start of these tags (any case) into text, so a view has no
%% link, refresh, name lookup, base address, shadow root or inner document.
neuter_tags(Html) ->
    re:replace(Html,
               "<(?=(a|area|base|embed|fencedframe|frame|frameset|iframe|link|math"
               "|meta|object|portal|template)\\b)",
               "\\&lt;",
               [global, caseless, unicode, {return, binary}]).
