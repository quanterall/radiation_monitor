%%% A point's dose-rate forecast, hour by hour: a pure function of the point, the plume run
%%% and the current stations and wind (radmon_point_entity calls it on its clock steps).
%%%
%%%   forecast(h) = baseline + rain bump(h) + plume(h)
%%%
%%%   baseline : inverse-distance weighted median of the baselines of stations within 150 km,
%%%              weighted by station quality (the configured default when there is none)
%%%   rain bump: radon-progeny washout from the forecast precipitation at the point
%%%   plume    : per ensemble member, the sum over source stations of the strongest puff
%%%              of that source at the point; mean, min and max over the members
-module(radmon_forecast).

-export([compute/2, plume_at/3]).

-define(BASELINE_KM, 150.0).

%% ── Forecast ──────────────────────────────────────────────────────────────

compute(#{id := Id, name := Name, lat := Lat, lng := Lng}, Meta) ->
    {Base, BaseFrom} = baseline(Lat, Lng),
    Field = radmon_wind:field(),
    {Hours, Contributors} = case Meta of
        #{version := V, t0 := T0, horizon := H, members := NM} when H > 0 ->
            hours(V, T0, H, NM, Lat, Lng, Base, Field);
        _ ->
            Now = erlang:system_time(second),
            {[hour(Now - Now rem 3600, Base, 0.0, [0.0])], #{}}
    end,
    Peak = lists:foldl(fun(#{max := M} = Hr, #{max := Best} = Acc) ->
        case M > Best of true -> Hr; false -> Acc end
    end, hd(Hours), Hours),
    Sources = maps:get(sources, case Meta of undefined -> #{sources => []}; _ -> Meta end),
    #{id => Id, name => Name, lat => Lat, lng => Lng,
      baseline => r3(Base), baseline_from => BaseFrom,
      updated_at => erlang:system_time(second),
      plume_version => maps:get(version, case Meta of undefined -> #{}; _ -> Meta end, 0),
      hours => Hours,
      peak => #{t => maps:get(t, Peak), max => maps:get(max, Peak),
                level => radmon_stations:level(maps:get(max, Peak))},
      affected_by => [maps:get(id, lists:nth(Si, Sources))
                      || Si <- maps:keys(Contributors), Si =< length(Sources)]}.

hours(V, T0, H, NM, Lat, Lng, Base, Field) ->
    lists:mapfoldl(fun(Hr, Contrib) ->
        T = T0 + Hr * 3600,
        {Plumes, Contrib2} = lists:mapfoldl(fun(M, C) ->
            BySrc = plume_at(radmon_plume:puffs(V, M, Hr), Lat, Lng),
            C2 = maps:fold(fun(Si, X, A) when X >= 0.005 -> A#{Si => true};
                              (_, _, A) -> A end, C, BySrc),
            {lists:sum(maps:values(BySrc)), C2}
        end, Contrib, lists:seq(1, NM)),
        Rain = case Field of
                   undefined -> 0.0;
                   _ -> {_, _, P, _, _} = radmon_wind:sample(Field, Lat, Lng, T),
                        radmon_dispersion:rain_bump(P)
               end,
        {hour(T, Base, Rain, Plumes), Contrib2}
    end, #{}, lists:seq(0, H)).

hour(T, Base, Rain, Plumes) ->
    Mean = lists:sum(Plumes) / max(1, length(Plumes)),
    #{t => T, base => r3(Base), rain => r3(Rain), plume => r3(Mean),
      mean => r3(Base + Rain + Mean),
      min => r3(Base + Rain + lists:min(Plumes)),
      max => r3(Base + Rain + lists:max(Plumes))}.

%% Strongest puff of each source at the point.
plume_at(Puffs, Lat, Lng) ->
    lists:foldl(fun({Si, La, Lo, Sy, Amp}, Acc) ->
        D = radmon_geo:distance_km(Lat, Lng, La, Lo) * 1000,
        case D < 5 * Sy of
            false -> Acc;
            true ->
                X = Amp * math:exp(-D * D / (2 * Sy * Sy)),
                case X > maps:get(Si, Acc, 0.0) of
                    true  -> Acc#{Si => X};
                    false -> Acc
                end
        end
    end, #{}, Puffs).

%% A station still warming up (no baseline yet) counts with its current reading, and the
%% result is labelled provisional.
baseline(Lat, Lng) ->
    Near = [{Q / math:pow(D + 5.0, 2), B, is_float(B0)}
            || #{lat := La, lng := Lo, baseline := B0, usv_h := U, quality := Q}
                   <- radmon_stations:all(),
               (D = radmon_geo:distance_km(Lat, Lng, La, Lo)) =< ?BASELINE_KM,
               B <- [case B0 of null -> U; _ -> B0 end]],
    case Near of
        [] -> {radmon_config:model(default_baseline), <<"default">>};
        _  ->
            Prov = case lists:all(fun({_, _, Ok}) -> Ok end, Near) of
                       true -> ""; false -> ", provisional"
                   end,
            {weighted_median([{B, Wi} || {Wi, B, _} <- Near]),
             iolist_to_binary(io_lib:format("~b stations~s", [length(Near), Prov]))}
    end.

%% Robust against a single faulty station, unlike a weighted mean.
weighted_median(VWs) ->
    Sorted = lists:sort(VWs),
    Half = lists:sum([W || {_, W} <- Sorted]) / 2,
    wm(Sorted, Half, 0.0).

wm([{V, _}], _, _) -> V;
wm([{V, W} | T], Half, Acc) ->
    case Acc + W >= Half of
        true  -> V;
        false -> wm(T, Half, Acc + W)
    end.

r3(X) -> round(X * 1000) / 1000.
