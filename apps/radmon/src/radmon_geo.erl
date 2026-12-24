-module(radmon_geo).

-export([distance_km/4, bearing_deg/4, displace/4, uv/2, f/1, iso8601/1, parse_ts/1]).

-define(R_EARTH_KM, 6371.0).
-define(DEG, 0.017453292519943295).

distance_km(Lat1, Lng1, Lat2, Lng2) ->
    DLa = (Lat2 - Lat1) * ?DEG,
    DLo = (Lng2 - Lng1) * ?DEG,
    A = math:pow(math:sin(DLa / 2), 2) +
        math:cos(Lat1 * ?DEG) * math:cos(Lat2 * ?DEG) * math:pow(math:sin(DLo / 2), 2),
    2.0 * ?R_EARTH_KM * math:asin(math:sqrt(min(1.0, A))).

bearing_deg(Lat1, Lng1, Lat2, Lng2) ->
    DLo = (Lng2 - Lng1) * ?DEG,
    X = math:cos(Lat2 * ?DEG) * math:sin(DLo),
    Y = math:cos(Lat1 * ?DEG) * math:sin(Lat2 * ?DEG)
        - math:sin(Lat1 * ?DEG) * math:cos(Lat2 * ?DEG) * math:cos(DLo),
    mod360(math:atan2(X, Y) / ?DEG).

%% Move a point by eastward U and northward V (m/s) for Dt seconds.
displace(Lat, Lng, {U, V}, Dt) ->
    NLat = max(-89.9, min(89.9, Lat + V * Dt / 111_195.0)),
    NLng = Lng + U * Dt / (111_195.0 * max(0.01, math:cos(Lat * ?DEG))),
    {NLat, NLng}.

%% Meteorological speed/direction (direction the wind comes FROM) to U/V.
uv(Speed, DirDeg) ->
    R = DirDeg * ?DEG,
    {-Speed * math:sin(R), -Speed * math:cos(R)}.

f(V) when is_float(V)   -> V;
f(V) when is_integer(V) -> float(V);
f(V) when is_binary(V)  ->
    try binary_to_float(V) catch _:_ ->
        try float(binary_to_integer(V)) catch _:_ -> undefined end
    end;
f(_) -> undefined.

iso8601(UnixS) ->
    list_to_binary(calendar:system_time_to_rfc3339(UnixS, [{offset, "Z"}])).

parse_ts(<<>>) -> undefined;
parse_ts(B) when is_binary(B) ->
    try calendar:rfc3339_to_system_time(binary_to_list(B))
    catch _:_ -> undefined
    end;
parse_ts(_) -> undefined.

mod360(V) when V < 0.0    -> mod360(V + 360.0);
mod360(V) when V >= 360.0 -> mod360(V - 360.0);
mod360(V)                 -> V.
