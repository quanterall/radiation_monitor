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
    #{t := T} = cowboy_req:match_qs([{t, int, erlang:system_time(second)}], Req),
    case radmon_wind:grid_at(T) of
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
    reply(200, radmon_alerts:recent(200), Req);
route(<<"GET">>, [<<"regions">>], Req) ->
    reply(200, [region(R) || R <- radmon_swarm:regions()], Req);
route(_, _, Req) ->
    reply(404, #{error => not_found}, Req).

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
