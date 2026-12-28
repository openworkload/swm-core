-module(wm_cert_crl_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_cert_crl_tests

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
