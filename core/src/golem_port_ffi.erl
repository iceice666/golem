-module(golem_port_ffi).
-export([run/6, stop/1, rescue/1, find_executable/1, unique_id/0]).

%% Run Argv (a list of binaries; the first is the program) with standard input
%% read from StdinPath, in Cwd, with Env added to the environment.
%%
%% Standard input comes from a file through /bin/sh, because an Erlang port
%% cannot close the child's standard input by itself, and the CLI waits for it.
%% The arguments go to sh as "$0" "$@", so they are never parsed by the shell.
%%
%% Each line of output (standard error included) is given to OnLine, a fun of
%% one binary, as valid UTF-8. Returns {ok, ExitStatus}, or {error, Text} on
%% timeout, on stop/1, or if the program cannot start. Then the program is
%% killed.
run([Program | Args], StdinPath, Cwd, Env, TimeoutMs, OnLine) ->
    case find_executable(Program) of
        {error, _} ->
            {error, <<"cannot find the program ", Program/binary>>};
        {ok, Path} ->
            Script = <<"exec \"$0\" \"$@\" < \"$GOLEM_STDIN\"">>,
            EnvList = [{"GOLEM_STDIN", binary_to_list(StdinPath)}
                       | [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Env]],
            try
                Port = open_port({spawn_executable, "/bin/sh"},
                                 [{args, [<<"-c">>, Script, Path | Args]},
                                  {cd, binary_to_list(Cwd)},
                                  {env, EnvList},
                                  {line, 1048576},
                                  binary, exit_status, use_stdio,
                                  stderr_to_stdout, hide]),
                Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
                %% If OnLine crashes, the program must not keep running.
                try loop(Port, Deadline, OnLine, <<>>)
                catch Class:Why:Stack ->
                    kill(Port),
                    erlang:raise(Class, Why, Stack)
                end
            catch
                error:Reason ->
                    {error, iolist_to_binary(io_lib:format("cannot start: ~p", [Reason]))}
            end
    end.

loop(Port, Deadline, OnLine, Partial) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, Line}}} ->
            OnLine(utf8(<<Partial/binary, Line/binary>>)),
            loop(Port, Deadline, OnLine, <<>>);
        {Port, {data, {noeol, Chunk}}} ->
            loop(Port, Deadline, OnLine, <<Partial/binary, Chunk/binary>>);
        {Port, {exit_status, Status}} ->
            case Partial of
                <<>> -> ok;
                _ -> OnLine(utf8(Partial))
            end,
            {ok, Status};
        golem_stop ->
            kill(Port),
            {error, <<"stopped by the core">>}
    after Left ->
        kill(Port),
        {error, <<"timed out">>}
    end.

%% Ask a run's process to stop its program.
stop(Pid) ->
    Pid ! golem_stop,
    nil.

%% Kill the program and the processes it started. SIGTERM first: sudo passes
%% it on to the program it runs as another user, which the core cannot signal
%% itself. Then SIGKILL for whatever is left.
kill(Port) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, OsPid} ->
            P = integer_to_list(OsPid),
            _ = os:cmd("pkill -TERM -P " ++ P ++ "; kill -TERM " ++ P),
            timer:sleep(2000),
            _ = os:cmd("pkill -KILL -P " ++ P ++ "; kill -KILL " ++ P),
            ok;
        undefined -> ok
    end,
    catch port_close(Port),
    ok.

%% Output that is not valid UTF-8 (a message on standard error, say) is read
%% as Latin-1, so the Gleam side always gets a valid string.
utf8(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Good when is_binary(Good) -> Good;
        _ -> unicode:characters_to_binary(Bin, latin1)
    end.

%% Call Fun. A crash becomes {error, Text}, so the caller can still report.
rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason:Stack ->
        {error, iolist_to_binary(io_lib:format("~p: ~p ~P", [Class, Reason, Stack, 10]))}
    end.

find_executable(Program) ->
    Name = binary_to_list(Program),
    case lists:member($/, Name) of
        true ->
            case filelib:is_regular(Name) of
                true -> {ok, list_to_binary(filename:absname(Name))};
                false -> {error, nil}
            end;
        false ->
            case os:find_executable(Name) of
                false -> {error, nil};
                Path -> {ok, list_to_binary(Path)}
            end
    end.

%% A random version 4 UUID, for a new backend session.
unique_id() ->
    <<A:32, B:16, _:4, C:12, _:2, D:14, E:48>> = crypto:strong_rand_bytes(16),
    list_to_binary(io_lib:format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
                                 [A, B, C, 16#8000 bor D, E])).
