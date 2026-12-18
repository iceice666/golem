-module(golem_config_ffi).
-export([home/0]).

%% The user's home folder, or "" if HOME is not set.
home() ->
    case os:getenv("HOME") of
        false -> <<>>;
        Home -> unicode:characters_to_binary(Home)
    end.
