%%% Safecast's real-time sensors (Solarcast, bGeigie stations, rad notes), CC0, from
%%% tt.safecast.org/devices: every device's latest report. Dense in Ukraine. Counts from the
%%% LND 7317/7318 tubes (lnd_7318c compensated, lnd_7318u uncompensated) become µSv/h with
%%% Safecast's own factor, 334 CPM per µSv/h; other tubes are skipped, as their factor differs.
%%% Reports older than 3 h are not "now" and are skipped.
-module(radmon_src_safecast_rt).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0, parse/2]).

-define(URL, "https://tt.safecast.org/devices").
-define(CPM_PER_USV, 334.0).
-define(MAX_AGE_S, 3 * 3600).

name() -> <<"Safecast-RT">>.
interval_s() -> 900.

fetch() ->
    case radmon_http:get_json(?URL, 60_000) of
        {ok, L} when is_list(L) -> {ok, parse(L, erlang:system_time(second))};
        {ok, _} -> {error, unexpected_format};
        Err     -> Err
    end.

parse(Devices, Now) -> lists:filtermap(fun(D) -> device(D, Now) end, Devices).

device(#{<<"loc_lat">> := Lat, <<"loc_lon">> := Lng} = D, Now) when is_number(Lat), is_number(Lng) ->
    Cpm = case D of
              #{<<"lnd_7318c">> := C} when is_number(C) -> C;
              #{<<"lnd_7318u">> := C} when is_number(C) -> C;
              _ -> undefined
          end,
    Ts = radmon_geo:parse_ts(maps:get(<<"when_captured">>, D, <<>>)),
    case is_number(Cpm) andalso Cpm > 0 andalso is_integer(Ts) andalso Now - Ts =< ?MAX_AGE_S of
        true ->
            Dev = case maps:get(<<"device">>, D, null) of
                      N when is_integer(N) -> integer_to_binary(N);
                      _ -> maps:get(<<"device_urn">>, D, <<"?">>)
                  end,
            Name = case maps:get(<<"loc_name">>, D, null) of
                       B when is_binary(B), B =/= <<>> -> <<B/binary, " (Safecast)">>;
                       _ -> <<"Safecast ", Dev/binary>>
                   end,
            Country = case maps:get(<<"loc_country">>, D, null) of
                          C2 when is_binary(C2) -> C2;
                          _ -> <<>>
                      end,
            {true, #{id => <<"SCRT-", Dev/binary>>, source => name(), name => Name,
                     lat => float(Lat), lng => float(Lng), usv_h => Cpm / ?CPM_PER_USV, ts => Ts,
                     quality => 0.5, country => Country}};
        false -> false
    end;
device(_, _) -> false.
