%%% The selected prediction points, kept in dets; one eSE entity each (radmon_point_entity).
%%% The first start seeds a set of cities across Europe and the Mediterranean.
-module(radmon_points).
-behaviour(gen_server).

-export([start_link/0, list/0, get/1, add/1, remove/1, forecast/1, forecasts/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(DETS, radmon_points_dets).

-define(SEED, [
    {<<"Sofia">>, 42.698, 23.322},   {<<"Kozloduy">>, 43.778, 23.720},
    {<<"Bucharest">>, 44.426, 26.103}, {<<"Vienna">>, 48.208, 16.373},
    {<<"Berlin">>, 52.520, 13.405},  {<<"Paris">>, 48.857, 2.352},
    {<<"London">>, 51.507, -0.128},  {<<"Madrid">>, 40.417, -3.704},
    {<<"Rome">>, 41.903, 12.496},    {<<"Athens">>, 37.984, 23.728},
    {<<"Istanbul">>, 41.008, 28.978}, {<<"Kyiv">>, 50.450, 30.523},
    {<<"Warsaw">>, 52.230, 21.012},  {<<"Valletta">>, 35.899, 14.514},
    {<<"Tunis">>, 36.806, 10.181},   {<<"Nicosia">>, 35.186, 33.382}
]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

list() -> [P || {_, P} <- dets:match_object(?DETS, '_')].

get(Id) ->
    case dets:lookup(?DETS, Id) of
        [{_, P}] -> {ok, P};
        []       -> not_found
    end.

add(Spec) -> gen_server:call(?MODULE, {add, Spec}).
remove(Id) -> gen_server:call(?MODULE, {remove, Id}).

forecast(Id) ->
    case ets:lookup(radmon_forecasts, Id) of
        [{_, F}] -> {ok, F};
        []       -> not_found
    end.

forecasts() -> [F || {_, F} <- ets:tab2list(radmon_forecasts)].

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    process_flag(trap_exit, true),
    File = filename:join(radmon_config:data_dir(), "points.dets"),
    {ok, _} = dets:open_file(?DETS, [{file, File}, {type, set}]),
    case dets:info(?DETS, size) of
        0 -> [store(new_point(N, La, Lo)) || {N, La, Lo} <- ?SEED];
        _ -> ok
    end,
    [ok = radmon_swarm:start_point(P) || P <- list()],
    {ok, #{}}.

handle_call({add, Spec}, _From, S) ->
    case validate(Spec) of
        {ok, Name, Lat, Lng} ->
            P = new_point(Name, Lat, Lng),
            store(P),
            ok = radmon_swarm:start_point(P),
            {reply, {ok, P}, S};
        {error, _} = E -> {reply, E, S}
    end;
handle_call({remove, Id}, _From, S) ->
    case dets:lookup(?DETS, Id) of
        [] -> {reply, not_found, S};
        [{_, P}] ->
            ok = dets:delete(?DETS, Id),
            radmon_swarm:stop_point(P),
            ets:delete(radmon_forecasts, Id),
            {reply, ok, S}
    end.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.

terminate(_, _) -> dets:close(?DETS).

%% ── Helpers ───────────────────────────────────────────────────────────────

validate(#{<<"name">> := N, <<"lat">> := La, <<"lng">> := Lo})
  when is_binary(N), byte_size(N) > 0, byte_size(N) =< 80, is_number(La), is_number(Lo) ->
    case radmon_config:in_region(float(La), float(Lo)) of
        true  -> {ok, N, float(La), float(Lo)};
        false -> {error, outside_region}
    end;
validate(_) -> {error, bad_point}.

new_point(Name, Lat, Lng) ->
    #{id => binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
      name => Name, lat => Lat, lng => Lng, created => erlang:system_time(second)}.

store(#{id := Id} = P) -> ok = dets:insert(?DETS, {Id, P}).
