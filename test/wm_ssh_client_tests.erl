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
