-module(wm_ssh_client_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_ssh_client_tests

-spec password_options_reject_unknown_hosts_test() -> ok.
password_options_reject_unknown_hosts_test() ->
    Opts = wm_ssh_client:password_options("root", "", "/home/swm/.ssh"),
    ?assertEqual(false, proplists:get_value(silently_accept_hosts, Opts)),
    ?assertEqual(false, proplists:get_value(user_interaction, Opts)),
    ?assertEqual("root", proplists:get_value(user, Opts)),
    ?assertEqual("", proplists:get_value(password, Opts)),
    ?assertEqual("/home/swm/.ssh", proplists:get_value(user_dir, Opts)),
    ok.

-spec tunnel_endpoints_stay_on_loopback_test() -> ok.
tunnel_endpoints_stay_on_loopback_test() ->
    ?assert(wm_ssh_client:tunnel_endpoint_allowed("localhost")),
    ?assert(wm_ssh_client:tunnel_endpoint_allowed({127, 0, 0, 1})),
    ?assert(wm_ssh_client:tunnel_endpoint_allowed("::1")),
    ?assertNot(wm_ssh_client:tunnel_endpoint_allowed("0.0.0.0")),
    ?assertNot(wm_ssh_client:tunnel_endpoint_allowed("10.1.2.3")),
    ?assertNot(wm_ssh_client:tunnel_endpoint_allowed(any)),
    ok.
