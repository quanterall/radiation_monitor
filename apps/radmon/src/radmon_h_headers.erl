%%% Headers on every response: CORS for the API, and who may frame the map.
-module(radmon_h_headers).
-behaviour(cowboy_middleware).

-export([execute/2]).

execute(Req, Env) ->
    Fa = radmon_config:frame_ancestors(),
    Req1 = cowboy_req:set_resp_headers(#{
        <<"access-control-allow-origin">> => <<"*">>,
        <<"access-control-allow-methods">> => <<"GET, POST, DELETE, OPTIONS">>,
        <<"access-control-allow-headers">> => <<"authorization, content-type">>,
        <<"content-security-policy">> => <<"frame-ancestors ", Fa/binary>>
    }, Req),
    {ok, Req1, Env}.
