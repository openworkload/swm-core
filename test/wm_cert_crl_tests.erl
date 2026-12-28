-module(wm_cert_crl_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_cert_crl_tests

-spec cert_name_rejects_shell_metacharacters_test() -> ok.
cert_name_rejects_shell_metacharacters_test() ->
    ?assert(wm_cert:cert_name_ok("alice")),
    ?assert(wm_cert:cert_name_ok("skyport.example")),
    ?assertNot(wm_cert:cert_name_ok("alice;id")),
    ?assertNot(wm_cert:cert_name_ok("../etc")),
    ?assertNot(wm_cert:cert_name_ok("a b")),
    ?assertMatch({error, _}, wm_cert:create(user, "not-a-uuid;rm", "alice")),
    ok.

-spec cluster_crl_options_test() -> ok.
cluster_crl_options_test() ->
    Spool = os:getenv("SWM_SPOOL", "/opt/swm/spool"),
    ClusterDir = filename:join([Spool, "secure", "cluster"]),
    CaFile = filename:join(ClusterDir, "cert.pem"),
    case filelib:is_regular(CaFile) of
        false ->
            ok;
        true ->
            ?assertEqual(ok, wm_cert:ensure_cluster_crl(ClusterDir)),
            Opts = wm_cert:tls_crl_options(CaFile),
            ?assertEqual(3, proplists:get_value(depth, Opts)),
            ?assertEqual(peer, proplists:get_value(crl_check, Opts)),
            HashDir = filename:join(ClusterDir, "crl_hash"),
            ?assert(filelib:is_dir(HashDir)),
            ?assert(filelib:is_regular(filename:join(ClusterDir, "crl.pem")))
    end,
    ok.
