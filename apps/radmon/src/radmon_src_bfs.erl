%%% BfS Germany ODL network, ~1700 stations, official open data (WFS GeoJSON), hourly values.
-module(radmon_src_bfs).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0]).

-define(URL,
    "https://www.imis.bfs.de/ogc/opendata/ows?service=WFS&version=1.1.0"
    "&request=GetFeature&typeName=opendata:odlinfo_odl_1h_latest"
    "&outputFormat=application/json").

name() -> <<"BfS-ODL">>.
interval_s() -> 600.

fetch() ->
    case radmon_http:get_json(?URL, 60_000) of
        {ok, #{<<"features">> := Fs}} when is_list(Fs) ->
            {ok, lists:filtermap(fun parse/1, Fs)};
        {ok, _}   -> {error, unexpected_format};
        Err       -> Err
    end.

parse(#{<<"geometry">> := #{<<"coordinates">> := [Lng, Lat | _]}, <<"properties">> := P}) ->
    Id = maps:get(<<"kenn">>, P, undefined),
    Value = maps:get(<<"value">>, P, undefined),
    Ok = is_binary(Id) andalso is_number(Value) andalso Value > 0
         andalso maps:get(<<"site_status">>, P, 0) =:= 1,
    case Ok of
        true ->
            {true, #{id      => <<"BFS-", Id/binary>>,
                     source  => name(),
                     name    => maps:get(<<"name">>, P, Id),
                     lat     => radmon_geo:f(Lat),
                     lng     => radmon_geo:f(Lng),
                     usv_h   => radmon_geo:f(Value),
                     ts      => ts(maps:get(<<"end_measure">>, P, <<>>)),
                     quality => 1.0,
                     country => <<"DE">>}};
        false -> false
    end;
parse(_) -> false.

ts(B) ->
    case radmon_geo:parse_ts(B) of
        undefined -> erlang:system_time(second);
        T         -> T
    end.
