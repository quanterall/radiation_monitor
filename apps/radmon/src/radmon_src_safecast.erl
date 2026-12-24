%%% Safecast, crowd-sourced, CC0. The API is queried by centre + radius, so a set of anchors
%%% covers Europe and the Mediterranean. Only µSv/h readings of the last 72 h are kept
%%% (raw CPM needs a device calibration we do not have; old drive logs are not "now").
-module(radmon_src_safecast).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0]).

-define(URL, "https://api.safecast.org/measurements.json").
-define(MAX_AGE_S, 72 * 3600).

%% {Lat, Lng, RadiusKm}
-define(ANCHORS, [
    {48.0,   2.0, 700}, {52.0,  13.0, 700}, {45.0,  12.0, 600}, {40.0,  -4.0, 700},
    {38.0,  23.0, 600}, {40.0,  32.0, 700}, {55.0,  25.0, 700}, {61.0,  15.0, 900},
    {50.0,  30.0, 700}, {34.0,  10.0, 700}, {33.0,  35.0, 500}, {54.0,  -3.0, 600}
]).

name() -> <<"Safecast">>.
interval_s() -> 1800.

fetch() ->
    Now = erlang:system_time(second),
    Rs = lists:flatmap(fun(A) -> timer:sleep(500), region(A, Now) end, ?ANCHORS),
    {ok, dedupe(Rs)}.

region({Lat, Lng, Km}, Now) ->
    Url = lists:flatten(io_lib:format(
        "~s?latitude=~.2f&longitude=~.2f&distance=~b&order=captured_at+desc&per_page=100",
        [?URL, Lat, Lng, Km])),
    case radmon_http:get_json(Url) of
        {ok, L} when is_list(L) -> lists:filtermap(fun(M) -> parse(M, Now) end, L);
        Err ->
            logger:debug("[safecast] anchor ~p failed: ~p", [{Lat, Lng}, Err]),
            []
    end.

parse(#{<<"unit">> := Unit, <<"value">> := V, <<"latitude">> := Lat,
        <<"longitude">> := Lng} = M, Now) when is_number(V), V > 0 ->
    Ts = radmon_geo:parse_ts(maps:get(<<"captured_at">>, M, <<>>)),
    Fresh = is_integer(Ts) andalso Now - Ts =< ?MAX_AGE_S,
    case lists:member(Unit, [<<"usv">>, <<"usv/h">>, <<"microsv">>]) andalso Fresh of
        true ->
            Dev = case maps:get(<<"device_id">>, M, null) of
                      D when is_integer(D) -> integer_to_binary(D);
                      _ -> integer_to_binary(erlang:phash2({Lat, Lng}))
                  end,
            Name = case maps:get(<<"location_name">>, M, null) of
                       N when is_binary(N), N =/= <<>> -> N;
                       _ -> <<"Safecast ", Dev/binary>>
                   end,
            {true, #{id => <<"SC-", Dev/binary>>, source => name(), name => Name,
                     lat => radmon_geo:f(Lat), lng => radmon_geo:f(Lng),
                     usv_h => radmon_geo:f(V), ts => Ts, quality => 0.5, country => <<>>}};
        false -> false
    end;
parse(_, _) -> false.

%% Newest reading per device (the API is ordered newest first).
dedupe(Rs) ->
    {_, Out} = lists:foldl(fun(#{id := Id} = R, {Seen, Acc}) ->
        case maps:is_key(Id, Seen) of
            true  -> {Seen, Acc};
            false -> {Seen#{Id => true}, [R | Acc]}
        end
    end, {#{}, []}, Rs),
    lists:reverse(Out).
