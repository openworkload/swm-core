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
            CrlFile = filename:join(ClusterDir, "crl.pem"),
            ?assertMatch({_, {CaFile, CrlFile}}, proplists:get_value(verify_fun, Opts)),
            ?assert(filelib:is_regular(
                        filename:join(ClusterDir, "crl.pem")))
    end,
    ok.

-spec create_chain_returns_ok_test_() -> term().
create_chain_returns_ok_test_() ->
    {timeout, 120, fun create_chain_returns_ok/0}.

-spec create_chain_returns_ok() -> ok.
create_chain_returns_ok() ->
    Spool = filename:join("/tmp", "swm-cert-test-" ++ wm_utils:uuid(v4)),
    ok = file:make_dir(Spool),
    Env = [{"SWM_SPOOL", Spool},
           {"SWM_UNIT_NAME", "unit"},
           {"SWM_ORG_NAME", "org"},
           {"SWM_LOCALITY", "local"},
           {"SWM_COUNTRY", "US"},
           {"SWM_ADMIN_EMAIL", "test@localhost"}],
    Saved = [{K, os:getenv(K)} || {K, _} <- Env],
    [os:putenv(K, V) || {K, V} <- Env],
    try
        [?assertEqual(ok, wm_cert:create(Kind, wm_utils:uuid(v4), Name))
         || {Kind, Name} <- [{grid, "grid"}, {cluster, "cluster"}, {node, "node"}, {user, "alice"}]],
        [?assert(filelib:is_regular(
                     filename:join([Spool, "secure", Dir, "cert.pem"])))
         || Dir <- ["grid", "cluster", "node", "users/alice"]],
        check_crl_handshake(filename:join(Spool, "secure"))
    after
        [case V of
             false ->
                 os:unsetenv(K);
             _ ->
                 os:putenv(K, V)
         end
         || {K, V} <- Saved],
        file:del_dir_r(Spool)
    end,
    ok.

-spec check_crl_handshake(string()) -> ok.
check_crl_handshake(Secure) ->
    {ok, _} = application:ensure_all_started(ssl),
    Cluster = filename:join(Secure, "cluster"),
    CaFile = filename:join(Cluster, "cert.pem"),
    CrlFile = filename:join(Cluster, "crl.pem"),
    ChainFile = filename:join(Cluster, "ca-chain-cert.pem"),
    {ok, Ca} = file:read_file(CaFile),
    {ok, Grid} =
        file:read_file(
            filename:join([Secure, "grid", "cert.pem"])),
    ok = file:write_file(ChainFile, [Ca, Grid]),
    User = filename:join([Secure, "users", "alice"]),
    Node = filename:join(Secure, "node"),
    Opts = wm_cert:tls_crl_options(CaFile),
    DistOpts = [{depth, 3}, {verify_fun, {fun wm_ssl_dist:verify_fun/3, {ChainFile, CrlFile}}}],
    ?assertEqual({ok, ok}, handshake(Node, User, CaFile, Opts)),
    ?assertEqual({ok, ok}, handshake(Node, User, ChainFile, wm_cert:tls_crl_options(ChainFile))),
    ?assertEqual({ok, ok}, handshake(Node, Node, ChainFile, DistOpts)),
    {ok, GoodCrl} = file:read_file(CrlFile),
    ok = file:delete(CrlFile),
    ?assertMatch({{error, {tls_alert, {bad_certificate, _}}}, error}, handshake(Node, User, CaFile, Opts)),
    ok = file:write_file(CrlFile, GoodCrl),
    [revoke(Secure, filename:join(Dir, "cert.pem")) || Dir <- [User, Node]],
    ?assertEqual(ok, wm_cert:ensure_cluster_crl(Cluster)),
    ?assertMatch({{error, {tls_alert, {certificate_revoked, _}}}, error}, handshake(Node, User, CaFile, Opts)),
    ?assertMatch({{error, {tls_alert, {certificate_revoked, _}}}, error}, handshake(Node, Node, ChainFile, DistOpts)),
    ok.

-spec revoke(string(), string()) -> ok.
revoke(Secure, Cert) ->
    Cnf = filename:join([Secure, "cluster", "ca.cnf"]),
    Port =
        open_port({spawn_executable, os:find_executable("openssl")},
                  [exit_status,
                   stderr_to_stdout,
                   {args, ["ca", "-config", Cnf, "-revoke", Cert]},
                   {env, [{"ROOTDIR", Secure}]}]),
    receive
        {Port, {exit_status, Status}} ->
            ?assertEqual(0, Status)
    end.

-spec handshake(string(), string(), string(), list()) -> {term(), term()}.
handshake(Server, Client, CaFile, Opts) ->
    Base =
        [{verify, verify_peer},
         {versions, ['tlsv1.3']},
         {cacertfile, CaFile},
         {partial_chain, wm_utils:get_cert_partial_chain_fun(CaFile)},
         {log_level, none}
         | Opts],
    Id = fun(Dir) -> [{certfile, filename:join(Dir, "cert.pem")}, {keyfile, filename:join(Dir, "key.pem")}] end,
    {ok, L} = ssl:listen(0, [{fail_if_no_peer_cert, true} | Id(Server) ++ Base]),
    {ok, {_, Port}} = ssl:sockname(L),
    Self = self(),
    spawn(fun() ->
             {ok, T} = ssl:transport_accept(L),
             R = ssl:handshake(T, 10000),
             Self ! {server, R},
             close(R)
          end),
    C = ssl:connect("127.0.0.1", Port, [{server_name_indication, disable} | Id(Client) ++ Base], 10000),
    S = receive
            {server, R} ->
                R
        end,
    close(C),
    ssl:close(L),
    {case C of
         {ok, _} ->
             ok;
         Err ->
             Err
     end,
     element(1, S)}.

-spec close(term()) -> ok.
close({ok, Sock}) ->
    _ = ssl:close(Sock),
    ok;
close(_) ->
    ok.
