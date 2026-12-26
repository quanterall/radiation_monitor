-module(radmon_h_api).

-export([init/2]).

init(Req0, Opts) ->
    Method = cowboy_req:method(Req0),
    Path = cowboy_req:path_info(Req0),
    Req = try route(Method, Path, Req0)
          catch C:E:St ->
              logger:error("[api] ~s ~p: ~p:~p ~p", [Method, Path, C, E, St]),
              reply(500, #{error => <<"internal">>}, Req0)
          end,
    {ok, Req, Opts}.

route(<<"OPTIONS">>, _, Req) ->
    cowboy_req:reply(204, Req);
route(<<"GET">>, [<<"health">>], Req) ->
    reply(200, #{ok => true, wind => radmon_wind:field() =/= undefined,
                 stations => length(radmon_stations:all()),
                 points => length(radmon_points:list())}, Req);
route(<<"GET">>, [<<"sources">>], Req) ->
    reply(200, radmon_stations:status(), Req);
route(<<"GET">>, [<<"stations">>], Req) ->
    Fields = [id, source, name, lat, lng, usv_h, ts, quality, baseline, excess, level, country],
    reply(200, [maps:with(Fields, S) || S <- radmon_stations:all()], Req);
route(<<"GET">>, [<<"wind">>], Req) ->
    #{t := T, scope := Scope} = cowboy_req:match_qs([{t, int, erlang:system_time(second)},
                                                     {scope, [], <<"europe">>}], Req),
    case radmon_wind:grid_at(T, case Scope of <<"world">> -> world; _ -> europe end) of
        undefined -> reply(503, #{error => <<"wind forecast not loaded yet">>}, Req);
        G         -> reply(200, G, Req)
    end;
route(<<"GET">>, [<<"plume">>], Req) ->
    reply(200, case radmon_plume:meta() of undefined -> #{}; M -> M end, Req);
route(<<"GET">>, [<<"points">>], Req) ->
    reply(200, radmon_points:list(), Req);
route(<<"POST">>, [<<"points">>], Req0) ->
    with_admin(Req0, fun(Req) ->
        {ok, Body, Req1} = cowboy_req:read_body(Req),
        Spec = try json:decode(Body) catch _:_ -> bad end,
        case radmon_points:add(Spec) of
            {ok, P}       -> reply(201, P, Req1);
            {error, Why}  -> reply(400, #{error => Why}, Req1)
        end
    end);
route(<<"DELETE">>, [<<"points">>, Id], Req0) ->
    with_admin(Req0, fun(Req) ->
        case radmon_points:remove(Id) of
            ok        -> cowboy_req:reply(204, Req);
            not_found -> reply(404, #{error => not_found}, Req)
        end
    end);
route(<<"GET">>, [<<"forecasts">>], Req) ->
    reply(200, radmon_points:forecasts(), Req);
route(<<"GET">>, [<<"forecasts">>, Id], Req) ->
    case radmon_points:forecast(Id) of
        {ok, F}   -> reply(200, F, Req);
        not_found -> reply(404, #{error => not_found}, Req)
    end;
route(<<"GET">>, [<<"alerts">>], Req) ->
    reply(200, radmon_alerts:current(), Req);
route(<<"GET">>, [<<"alerts">>, <<"history">>], Req) ->
    reply(200, radmon_alerts:recent(200), Req);
route(<<"GET">>, [<<"regions">>], Req) ->
    reply(200, [region(R) || R <- radmon_swarm:regions()], Req);
route(<<"GET">>, [<<"nuclides">>], Req) ->
    reply(200, [maps:with([id, name, half_life_s], N) || N <- radmon_nuclides:all()], Req);
route(<<"GET">>, [<<"simulations">>], Req) ->
    reply(200, [maps:without([frames, points], M) || M <- radmon_sims:list()], Req);
route(<<"POST">>, [<<"simulations">>], Req0) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    Params = try json:decode(Body) catch _:_ -> bad end,
    case radmon_sims:start(Params) of
        {ok, Meta}        -> reply(202, Meta, Req);
        {error, busy}     -> reply(429, #{error => <<"a simulation is already running">>}, Req);
        {error, Why}      -> reply(400, #{error => Why}, Req)
    end;
route(<<"GET">>, [<<"simulations">>, Id], Req) ->
    case radmon_sims:get(Id) of
        {ok, M}   -> reply(200, M, Req);
        not_found -> reply(404, #{error => not_found}, Req)
    end;
route(<<"GET">>, [<<"simulations">>, Id, <<"particles">>], Req) ->
    case radmon_sims:particles(Id) of
        {ok, Json} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Json, Req);
        not_found  -> reply(404, #{error => not_found}, Req)
    end;
route(<<"GET">>, [<<"simulations">>, Id, <<"frames">>, K], Req) ->
    case catch radmon_sims:frame(Id, binary_to_integer(K)) of
        {ok, #{t := T, cells := Cs} = Fr} ->
            reply(200, #{t => T, cells => [[r(La, 2), r(Lo, 2), sig(D), sig(A), sig(G)]
                                           || {La, Lo, D, A, G} <- Cs],
                         particles => [[La, Lo, In] || {La, Lo, In} <- maps:get(particles, Fr, [])]}, Req);
        _ -> reply(404, #{error => not_found}, Req)
    end;
route(_, _, Req) ->
    reply(404, #{error => not_found}, Req).

r(X, N) -> P = math:pow(10, N), round(X * P) / P.

%% Three significant digits: the cells span many orders of magnitude.
sig(+0.0) -> 0;
sig(X) when X == 0 -> 0;
sig(X) ->
    E = floor(math:log10(abs(X))) - 2,
    P = math:pow(10, -E),
    round(X * P) / P.

%% A regional cluster manager's latest aggregate and incident (eSE).
region(R) ->
    I = ese_mgr:info(R),
    Latest = case maps:get(latest, I, undefined) of
                 {SimNs, Agg, _Wall} -> Agg#{at => SimNs div 1_000_000_000};
                 _ -> null
             end,
    Incident = case maps:get(incident, I, undefined) of
                   undefined -> null;
                   Inc when is_map(Inc) -> Inc;
                   Inc -> iolist_to_binary(io_lib:format("~p", [Inc]))
               end,
    #{id => R, latest => Latest, incident => Incident, incidents => maps:get(incidents, I, 0)}.

with_admin(Req, Fun) ->
    case radmon_config:admin_token() of
        undefined -> reply(403, #{error => <<"admin token not configured">>}, Req);
        Token ->
            case cowboy_req:header(<<"authorization">>, Req) of
                <<"Bearer ", T/binary>> when T =:= Token -> Fun(Req);
                _ -> reply(401, #{error => unauthorized}, Req)
            end
    end.

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>},
                     json:encode(Body, fun encode/2), Req).

encode(null, _) -> <<"null">>;
encode(undefined, _) -> <<"null">>;
encode(A, Enc) when is_atom(A) -> json:encode_value(A, Enc);
encode(T, Enc) when is_tuple(T) -> json:encode_value(iolist_to_binary(io_lib:format("~p", [T])), Enc);
encode(V, Enc) -> json:encode_value(V, Enc).
