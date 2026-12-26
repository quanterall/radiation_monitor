%%% The published alerts: the last 1000, newest first. Written by a point's approved
%%% publish_alert. current/0 is what still holds: each point's latest alert while its forecast
%%% stays raised, with the forecast's level and peak of now. The place to push them on (Averato
%%% messenger, webhooks).
-module(radmon_alerts).

-export([init/0, publish/3, recent/1, current/0]).

-define(TAB, radmon_alerts).
-define(MAX, 1000).

init() ->
    ets:new(?TAB, [named_table, public, ordered_set]),
    ok.

publish(SimNs, Id, Alert) ->
    A = Alert#{id => Id, at => SimNs div 1_000_000_000},
    ets:insert(?TAB, {{-SimNs, Id}, A}),
    logger:warning("[alert] ~s: ~p", [maps:get(name, Alert, Id), maps:with([level, max, peak_t], Alert)]),
    case ets:info(?TAB, size) > ?MAX of
        true -> ets:delete(?TAB, ets:last(?TAB));
        false -> ok
    end,
    ok.

current() ->
    {As, _} = lists:foldl(fun(#{id := Id} = A, {Acc, Seen}) ->
        case Seen of
            #{Id := _} -> {Acc, Seen};
            _          -> {still(A) ++ Acc, Seen#{Id => true}}
        end
    end, {[], #{}}, recent(?MAX)),
    lists:reverse(As).

%% A point removed since has no forecast.
still(#{id := Id} = A) ->
    case radmon_points:forecast(Id) of
        {ok, #{peak := #{level := L, max := M, t := T}}} when L =/= none ->
            [A#{level := L, max := M, peak_t := T}];
        _ -> []
    end.

recent(N) ->
    recent(ets:first(?TAB), N, []).

recent('$end_of_table', _, Acc) -> lists:reverse(Acc);
recent(_, 0, Acc) -> lists:reverse(Acc);
recent(K, N, Acc) ->
    [{_, A}] = ets:lookup(?TAB, K),
    recent(ets:next(?TAB, K), N - 1, [A | Acc]).
