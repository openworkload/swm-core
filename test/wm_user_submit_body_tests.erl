-module(wm_user_submit_body_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_user_submit_body_tests

-spec classify_submit_body_accepts_complete_body_test() -> ok.
classify_submit_body_accepts_complete_body_test() ->
    ?assertEqual({ok, <<"#!/bin/sh\n">>},
                 wm_user_rest:classify_submit_body({ok, <<"#!/bin/sh\n">>, req})),
    ok.

-spec classify_submit_body_rejects_oversized_body_test() -> ok.
classify_submit_body_rejects_oversized_body_test() ->
    ?assertEqual({error, payload_too_large},
                 wm_user_rest:classify_submit_body({more, <<"partial">>, req})),
    ok.
