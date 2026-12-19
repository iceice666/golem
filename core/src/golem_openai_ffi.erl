-module(golem_openai_ffi).
-export([post_stream/5, stopped/0, with_lock/2, monotonic_ms/0]).

monotonic_ms() -> erlang:monotonic_time(millisecond).

%% POST Body as JSON to Url and read the answer as server-sent events. Each
%% event's data goes to OnEvent as it comes. Returns {ok, nil} when the
%% stream ends; {error, {http_status, Status, Body}} when the server did not
%% answer 200; {error, {unreachable, Reason}} when it could not be reached, took
%% longer than TimeoutMs in all, or the run was stopped (`golem_stop`, see
%% golem_port_ffi:stop/1).
post_stream(Url, Headers, Body, TimeoutMs, OnEvent) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    U = unicode:characters_to_list(Url),
    Hs = [{unicode:characters_to_list(K), unicode:characters_to_list(V)}
          || {K, V} <- Headers],
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, 15000},
                {autoredirect, false} | ssl_opts(U)],
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    case httpc:request(post, {U, Hs, "application/json", Body}, HttpOpts,
                       [{sync, false}, {stream, self}, {body_format, binary}]) of
        {ok, Ref} -> wait(Ref, Deadline, OnEvent, <<>>);
        {error, Reason} -> {error, {unreachable, describe(Reason)}}
    end.

wait(Ref, Deadline, OnEvent, Buffer) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {http, {Ref, stream_start, _}} ->
            wait(Ref, Deadline, OnEvent, Buffer);
        {http, {Ref, stream, Chunk}} ->
            Rest = events(<<Buffer/binary, Chunk/binary>>, OnEvent),
            wait(Ref, Deadline, OnEvent, Rest);
        {http, {Ref, stream_end, _}} ->
            _ = events(<<Buffer/binary, "\n\n">>, OnEvent),
            {ok, nil};
        {http, {Ref, {{_, Status, _}, _, RBody}}} ->
            {error, {http_status, Status, to_binary(RBody)}};
        {http, {Ref, {error, Reason}}} ->
            {error, {unreachable, describe(Reason)}};
        golem_stop ->
            httpc:cancel_request(Ref),
            {error, {unreachable, <<"stopped">>}}
    after Left ->
        httpc:cancel_request(Ref),
        {error, {unreachable, <<"timed out">>}}
    end.

%% Hand each complete event (it ends with a blank line) to OnEvent; return
%% what is left, the start of the next event.
events(Buffer, OnEvent) ->
    Normal = binary:replace(Buffer, <<"\r\n">>, <<"\n">>, [global]),
    case binary:split(Normal, <<"\n\n">>) of
        [Event, Rest] ->
            case data_of(Event) of
                <<>> -> ok;
                Data -> OnEvent(Data)
            end,
            events(Rest, OnEvent);
        [Partial] -> Partial
    end.

data_of(Event) ->
    Lines = binary:split(Event, <<"\n">>, [global]),
    Data = [strip_space(L) || <<"data:", L/binary>> <- Lines],
    iolist_to_binary(lists:join(<<"\n">>, Data)).

strip_space(<<" ", L/binary>>) -> L;
strip_space(L) -> L.

%% True if the run was asked to stop since the last look.
stopped() ->
    receive
        golem_stop -> true
    after 0 -> false
    end.

%% Run Fun while holding the lock Name, so two processes never run it at
%% the same time (the token refresh: a refresh token works only once).
with_lock(Name, Fun) ->
    global:trans({{golem_lock, Name}, self()}, Fun, [node()], infinity).

ssl_opts("https://" ++ _) ->
    [{ssl, [{verify, verify_peer},
            {cacerts, public_key:cacerts_get()},
            {depth, 5},
            {customize_hostname_check,
             [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]}];
ssl_opts(_) ->
    [].

to_binary(B) when is_binary(B) -> B;
to_binary(L) when is_list(L) -> unicode:characters_to_binary(L);
to_binary(_) -> <<>>.

describe(Reason) ->
    unicode:characters_to_binary(io_lib:format("~0p", [Reason])).
