%%% A public radiation data source.
%%%
%%% A reading is a map:
%%%   #{id, source, name, lat, lng, usv_h, ts, quality, country}
%%% `ts` is unix seconds of the measurement (or of the fetch when the source gives none),
%%% `quality` is 0..1: 1.0 an official calibrated network, lower for citizen networks.
%%% A station of quality < 0.9 is a plume source only when another station corroborates it.
%%%
%%% Sources, each queried on its own interval:
%%%   official   BfS ODL (DE), ASNR Téléray (FR), STUK via FMI (FI)
%%%   citizen    Safecast real-time sensors, Radmon.org
%%% EURDEP is not used: its data may not be reused without the providers' written agreement
%%% (see https://remon.jrc.ec.europa.eu/About/Contact-Points). A new source is one module here
%%% plus a line in radmon_stations:sources/0.
-module(radmon_source).

-callback name() -> binary().
-callback interval_s() -> pos_integer().
-callback fetch() -> {ok, [map()]} | {error, term()}.
