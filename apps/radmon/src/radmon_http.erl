%%% Outbound HTTPS with JSON bodies (httpc + OTP 27 json, no extra deps).
-module(radmon_http).

-export([get_json/1, get_json/2, get_body/2]).

get_json(Url) -> get_json(Url, 30_000).

get_json(Url, Timeout) ->
    case get_body(Url, Timeout) of
        {ok, Body} ->
            try {ok, json:decode(Body)}
            catch _:_ -> {error, bad_json}
            end;
        Err -> Err
    end.

%% The raw body of a 200 response (XML sources).
get_body(Url, Timeout) ->
    Req = {Url, [{"user-agent", "radiation-monitor/0.1"}, {"accept", "application/json, application/xml"}]},
    HttpOpts = [{timeout, Timeout}, {connect_timeout, 10_000}, {ssl, ssl_opts()}],
    case httpc:request(get, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} -> {ok, Body};
        {ok, {{_, Code, _}, _, _}}   -> {error, {http, Code}};
        {error, Reason}              -> {error, Reason}
    end.

ssl_opts() ->
    [{verify, verify_peer},
     {cacerts, public_key:cacerts_get()},
     {depth, 4},
     {customize_hostname_check,
      [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].
