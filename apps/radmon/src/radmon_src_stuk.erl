%%% STUK (Finland): the official external-radiation network, 10-minute mean dose rates in µSv/h,
%%% through the Finnish Meteorological Institute's open data WFS (CC BY 4.0, "STUK / FMI").
%%% The stored query's simple format gives position, time, parameter and value per element;
%%% DR_PT10M_avg is the dose rate. It has no station names, so a station is named by place.
-module(radmon_src_stuk).
-behaviour(radmon_source).

-export([name/0, interval_s/0, fetch/0, parse/1]).

-define(URL, "https://opendata.fmi.fi/wfs?service=WFS&version=2.0.0&request=getFeature"
             "&storedquery_id=stuk::observations::external-radiation::latest::simple").

name() -> <<"STUK">>.
interval_s() -> 600.

fetch() ->
    case radmon_http:get_body(?URL, 60_000) of
        {ok, Xml} -> {ok, parse(Xml)};
        Err       -> Err
    end.

parse(Xml) ->
    {ok, Re} = re:compile(
        "<gml:pos>\\s*([-0-9.]+)\\s+([-0-9.]+)\\s*</gml:pos>.*?"
        "<BsWfs:Time>([^<]+)</BsWfs:Time>.*?"
        "<BsWfs:ParameterName>DR_PT10M_avg</BsWfs:ParameterName>.*?"
        "<BsWfs:ParameterValue>([^<]+)</BsWfs:ParameterValue>", [dotall]),
    Elements = binary:split(Xml, <<"<BsWfs:BsWfsElement ">>, [global]),
    lists:filtermap(fun(E) ->
        case re:run(E, Re, [{capture, all_but_first, binary}]) of
            {match, [La, Lo, T, V]} ->
                case {radmon_geo:f(La), radmon_geo:f(Lo), radmon_geo:f(V), radmon_geo:parse_ts(T)} of
                    {Lat, Lng, U, Ts} when is_float(Lat), is_float(Lng), is_float(U), U > 0,
                                           is_integer(Ts) ->
                        Id = iolist_to_binary(io_lib:format("~.3f_~.3f", [Lat, Lng])),
                        {true, #{id => <<"STUK-", Id/binary>>, source => name(),
                                 name => unicode:characters_to_binary(
                                             io_lib:format("STUK ~.2f°N ~.2f°E", [Lat, Lng])),
                                 lat => Lat, lng => Lng, usv_h => U, ts => Ts,
                                 quality => 1.0, country => <<"FI">>}};
                    _ -> false
                end;
            nomatch -> false
        end
    end, Elements).
