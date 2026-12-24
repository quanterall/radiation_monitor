%%% Radmon.org, citizen science. `getcombinedlistjson` returns parallel arrays (checked
%%% against the live API on 2026-12-24; Osiris read the wrong columns and got no stations):
%%%   1 users  2 place names  3 descriptions  4 warning  5 alert  6 alert enabled  7 links
%%%   8 cpm (string)  9 dormant (0/1)  10 row index  11 lat  12 lng  13 count
%%%   14 conversion factor (µSv/h per CPM, string)  15 time
%%% µSv/h = CPM × factor. Stations without a factor are skipped.
-module(radmon_src_radmon).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0]).

-define(URL, "https://radmon.org/radmon.php?function=getcombinedlistjson").

name() -> <<"Radmon.org">>.
interval_s() -> 600.

fetch() ->
    case radmon_http:get_json(?URL) of
        {ok, Raw} when is_list(Raw), length(Raw) >= 14 -> {ok, parse(Raw)};
        {ok, _} -> {error, unexpected_format};
        Err     -> Err
    end.

parse(Raw) ->
    Users = col(1, Raw), Cpms = col(8, Raw), Dormants = col(9, Raw),
    Lats = col(11, Raw), Lngs = col(12, Raw), Convs = col(14, Raw),
    Now = erlang:system_time(second),
    lists:filtermap(fun({I, User}) ->
        station(User, num(at(I, Lats)), num(at(I, Lngs)), num(at(I, Cpms)),
                at(I, Dormants), num(at(I, Convs)), Now)
    end, lists:enumerate(Users)).

station(User, Lat, Lng, Cpm, Dormant, Conv, Now)
  when is_binary(User), is_float(Lat), is_float(Lng), is_float(Cpm), Cpm > 0,
       is_float(Conv), Conv > 0 ->
    case lists:member(Dormant, [1, <<"1">>, true]) of
        true -> false;
        false ->
            {true, #{id => <<"RM-", User/binary>>, source => name(), name => User,
                     lat => Lat, lng => Lng, usv_h => Cpm * Conv, ts => Now,
                     quality => 0.3, country => <<>>}}
    end;
station(_, _, _, _, _, _, _) -> false.

col(N, L) ->
    case lists:nth(N, L) of
        V when is_list(V) -> V;
        _ -> []
    end.

at(I, L) when I =< length(L) -> lists:nth(I, L);
at(_, _) -> undefined.

num(V) -> radmon_geo:f(V).
