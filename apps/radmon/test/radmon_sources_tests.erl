%% The parsers of the official and real-time sources, on slices of their real responses
%% (2026-12-24).
-module(radmon_sources_tests).
-include_lib("eunit/include/eunit.hrl").

fixture(Name) ->
    {ok, B} = file:read_file(filename:join([code:lib_dir(radmon), "test", "fixtures", Name])),
    B.

stuk_test() ->
    Rs = radmon_src_stuk:parse(fixture("stuk.xml")),
    ?assert(length(Rs) >= 1),
    [#{id := <<"STUK-", _/binary>>, lat := La, lng := Lo, usv_h := U, quality := 1.0} | _] = Rs,
    ?assert(La > 59 andalso La < 71 andalso Lo > 19 andalso Lo < 32),
    ?assert(U > 0.01 andalso U < 1.0),
    %% every source's readings go out as JSON: names must be valid UTF-8
    _ = iolist_to_binary(json:encode(Rs)).

teleray_test() ->
    #{<<"features">> := Fs} = json:decode(fixture("teleray.json")),
    Rs = radmon_src_teleray:parse(Fs),
    %% the older reading of the first station and the invalid one are dropped
    ?assertEqual(2, length(Rs)),
    [?assert(U > 0.01 andalso U < 1.0) || #{usv_h := U} <- Rs],
    [?assertMatch(#{country := <<"FR">>, quality := 1.0}, R) || R <- Rs],
    _ = iolist_to_binary(json:encode(Rs)).

safecast_rt_test() ->
    L = json:decode(fixture("safecast_rt.json")),
    Captured = [radmon_geo:parse_ts(maps:get(<<"when_captured">>, D)) || D <- L],
    Now = lists:max(Captured) + 60,
    Rs = radmon_src_safecast_rt:parse(L, Now),
    %% the device with another tube is skipped; µSv/h = CPM / 334
    ?assert(length(Rs) >= 1 andalso length(Rs) < length(L)),
    [#{usv_h := U} | _] = Rs,
    ?assert(U > 0.02 andalso U < 1.0),
    _ = iolist_to_binary(json:encode(Rs)),
    ?assertEqual([], radmon_src_safecast_rt:parse(L, Now + 4 * 3600)).
