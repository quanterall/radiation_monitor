-module(radmon_config).

-export([data_dir/0, http_port/0, admin_token/0, frame_ancestors/0,
         region/0, in_region/2, model/1]).

data_dir() ->
    case os:getenv("RADMON_DATA_DIR") of
        false -> application:get_env(radmon, data_dir, "data");
        D     -> D
    end.

http_port() ->
    case os:getenv("RADMON_PORT") of
        false -> application:get_env(radmon, http_port, 8090);
        P     -> list_to_integer(P)
    end.

%% An empty token is no token: writes are refused, never open.
admin_token() ->
    case os:getenv("RADMON_ADMIN_TOKEN") of
        V when V =:= false; V =:= "" -> case application:get_env(radmon, admin_token, undefined) of
                     undefined -> undefined;
                     T         -> iolist_to_binary(T)
                 end;
        T     -> list_to_binary(T)
    end.

frame_ancestors() -> application:get_env(radmon, frame_ancestors, <<"*">>).

region() ->
    application:get_env(radmon, region,
                        #{lat_min => 28.0, lat_max => 72.0, lng_min => -25.0, lng_max => 45.0}).

in_region(Lat, Lng) ->
    #{lat_min := A, lat_max := B, lng_min := C, lng_max := D} = region(),
    Lat >= A andalso Lat =< B andalso Lng >= C andalso Lng =< D.

model(Key) ->
    Defaults = #{horizon_h => 48, source_tau_h => 12.0, depletion_tau_h => 48.0,
                 puff_sigma_y0_m => 5000.0, puff_sigma_z0_m => 200.0,
                 rain_bump_max => 0.08, rain_bump_k => 0.02, default_baseline => 0.10},
    maps:get(Key, maps:merge(Defaults, application:get_env(radmon, model, #{}))).
