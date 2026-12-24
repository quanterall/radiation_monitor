%%% The simulation domain's Safety Validator rules: a release source has no actuations, so every
%%% request is refused as malformed.
-module(radmon_src_rules).
-behaviour(ese_rules).

-export([default_policy/0, schema/2, checks/4, violations/0]).

default_policy() -> #{version => <<"radmon-sim-1">>}.
schema(_Request, _Policy) -> {error, [malformed]}.
checks(_Request, _State, _Args, _Policy) -> {[], #{}}.
violations() -> [malformed].
