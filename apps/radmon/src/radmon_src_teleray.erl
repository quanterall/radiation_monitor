%%% ASNR Téléray (France): over 450 official ambient gamma dose-rate stations, 10-minute values.
%%% Open data, Licence Ouverte / Open Licence 2.0 (data.gouv.fr, "Mesures de la radioactivité
%%% gamma ambiante TELERAY"). OGC API Features at api.teleray.asnr.fr; the measures collection
%%% keeps the last 24 h, so the last 40 minutes are asked for and the newest valid value of
%%% each station kept. doseRateRaw (nSv/h) is the ambient dose rate, comparable with the other
%%% networks; doseRateNet already has the station's background removed, which radmon does itself.
-module(radmon_src_teleray).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0, parse/1]).

-define(URL, "https://api.teleray.asnr.fr/wfs/collections/measures/items").

name() -> <<"ASNR-Teleray">>.
interval_s() -> 600.

fetch() ->
    Since = calendar:system_time_to_rfc3339(erlang:system_time(second) - 2400, [{offset, "Z"}]),
    Url = ?URL ++ "?limit=5000&datetime=" ++ Since ++ "/..",
    case radmon_http:get_json(Url, 60_000) of
        {ok, #{<<"features">> := Fs}} when is_list(Fs) -> {ok, parse(Fs)};
        {ok, _} -> {error, unexpected_format};
        Err     -> Err
    end.

%% Newest valid reading per station.
parse(Features) ->
    Latest = lists:foldl(fun(F, Acc) ->
        case reading(F) of
            #{id := Id, ts := T} = R ->
                case Acc of
                    #{Id := #{ts := T0}} when T0 >= T -> Acc;
                    _ -> Acc#{Id => R}
                end;
            skip -> Acc
        end
    end, #{}, Features),
    maps:values(Latest).

reading(#{<<"geometry">> := #{<<"coordinates">> := [Lng, Lat | _]},
          <<"properties">> := #{<<"irsnId">> := Id, <<"doseRateRaw">> := Raw,
                                <<"validation">> := <<"valide">>} = P})
  when is_number(Raw), Raw > 0, is_integer(Id) ->
    case radmon_geo:parse_ts(maps:get(<<"measurementDate">>, P, <<>>)) of
        undefined -> skip;
        Ts ->
            Sid = integer_to_binary(Id),
            #{id => <<"TLR-", Sid/binary>>, source => name(),
              name => maps:get(<<"publicName">>, P, Sid),
              lat => radmon_geo:f(Lat), lng => radmon_geo:f(Lng),
              usv_h => Raw / 1000, ts => Ts, quality => 1.0, country => <<"FR">>}
    end;
reading(_) -> skip.
