-module(wm_tunnel_SUITE).

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([one_server_two_clients/1, password_auth_rejected/1, foreign_key_rejected/1, direct_tcpip_rejected/1]).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(SPOOL, "/opt/swm/spool").

%% ============================================================================
%% Common test callbacks
%% ============================================================================

-spec suite() -> list().
suite() ->
    [{timetrap, {seconds, 60}}].

-spec all() -> list().
all() ->
    [{group, common}].

-spec groups() -> list().
groups() ->
    [{common, [], [one_server_two_clients, password_auth_rejected, foreign_key_rejected, direct_tcpip_rejected]}].

-spec init_per_suite(list()) -> list().
init_per_suite(Config) ->
    ResultSsh = application:start(ssh),
    ct:print("Application ssh has been started: ~p", [ResultSsh]),
    %% Use ephemeral ports so CT does not collide with a running skyport.
    meck:new(wm_conf, [no_link]),
    meck:expect(wm_conf,
                g,
                fun(Name, {Default, Type}) ->
                   case {Name, Type} of
                       {ssh_daemon_listen_port, integer} ->
                           0;
                       {"ssh_daemon_listen_port", integer} ->
                           0;
                       {ssh_daemon_listen_ip, string} ->
                           "127.0.0.1";
                       {"ssh_daemon_listen_ip", string} ->
                           "127.0.0.1";
                       _ ->
                           Default
                   end
                end),
    Config.

-spec end_per_suite(list()) -> list().
end_per_suite(Config) ->
    meck:unload(wm_conf),
    ok = application:stop(ssh),
    Config.

%% ============================================================================
%% Tests
%% ============================================================================

-spec one_server_two_clients(list()) -> atom().
one_server_two_clients(_Config) ->
    Args = [{spool, ?SPOOL}],
    {ok, ServerModulePid} = wm_ssh_server:start_link(Args),
    {ok, ClientModulePid} = wm_ssh_client:start_link(),

    {ok, RemoteHost, RemotePort} = wm_ssh_server:get_address(),
    ?assertEqual({127, 0, 0, 1}, RemoteHost),
    ok = wm_ssh_client:connect(ClientModulePid, RemoteHost, RemotePort, "swm", ?SPOOL),

    {JobSock1, LocalHost1, JobPort1} = tunnel_local_listner(),

    ListenHost = {127, 0, 0, 1},
    {ok, JobPort1_2} = wm_ssh_client:make_tunnel(ClientModulePid, ListenHost, 0, RemoteHost, JobPort1),
    % We use 2 job ports in the test because the both daemon and client are running on the same machine.
    % In this case JobPort1_2 is selected randomly (we pass 0 to tcpip_tunnel_to_server).
    test_tunneling(JobSock1, LocalHost1, JobPort1_2),

    {JobSock2, LocalHost2, JobPort2} = tunnel_local_listner(),
    {ok, JobPort2_2} = wm_ssh_client:make_tunnel(ClientModulePid, ListenHost, 0, RemoteHost, JobPort2),
    test_tunneling(JobSock2, LocalHost2, JobPort2_2),

    gen_server:stop(ClientModulePid),
    gen_server:stop(ServerModulePid).

-spec password_auth_rejected(list()) -> ok.
password_auth_rejected(_Config) ->
    Args = [{spool, ?SPOOL}],
    {ok, ServerModulePid} = wm_ssh_server:start_link(Args),
    {ok, RemoteHost, RemotePort} = wm_ssh_server:get_address(),
    Opts =
        [{user, "swm"},
         {password, "swm"},
         {auth_methods, "password"},
         {silently_accept_hosts, true},
         {user_interaction, false}],
    ?assertMatch({error, _}, ssh:connect(RemoteHost, RemotePort, Opts, 5000)),
    gen_server:stop(ServerModulePid),
    ok.

-spec foreign_key_rejected(list()) -> ok.
foreign_key_rejected(Config) ->
    Args = [{spool, ?SPOOL}],
    {ok, ServerModulePid} = wm_ssh_server:start_link(Args),
    {ok, RemoteHost, RemotePort} = wm_ssh_server:get_address(),
    TmpDir =
        filename:join(
            proplists:get_value(priv_dir, Config), "bad_ssh_keys"),
    ok =
        filelib:ensure_dir(
            filename:join(TmpDir, "x")),
    KeyFile = filename:join(TmpDir, "id_ed25519"),
    Cmd = lists:flatten(
              io_lib:format("ssh-keygen -t ed25519 -N '' -f ~s -q", [KeyFile])),
    "" = os:cmd(Cmd),
    true = filelib:is_regular(KeyFile),
    Opts =
        [{user, "swm"},
         {auth_methods, "publickey"},
         {user_dir, TmpDir},
         {silently_accept_hosts, true},
         {user_interaction, false}],
    ?assertMatch({error, _}, ssh:connect(RemoteHost, RemotePort, Opts, 5000)),
    gen_server:stop(ServerModulePid),
    ok.

-spec direct_tcpip_rejected(list()) -> ok.
direct_tcpip_rejected(_Config) ->
    ?assertEqual(false, wm_ssh_server:direct_tcpip_allowed("10.1.2.3", 22)),
    ?assertEqual(false, wm_ssh_server:direct_tcpip_allowed("127.0.0.1", 10001)),
    InOpt = proplists:get_value(tcpip_tunnel_in, wm_ssh_server:tunnel_options()),
    ?assert(is_function(InOpt, 2)),
    ?assertEqual(false, InOpt("10.1.2.3", 443)),
    Args = [{spool, ?SPOOL}],
    {ok, ServerModulePid} = wm_ssh_server:start_link(Args),
    {ok, RemoteHost, RemotePort} = wm_ssh_server:get_address(),
    Opts = wm_ssh_key_cb:client_options(?SPOOL, "swm"),
    {ok, Conn} = ssh:connect(RemoteHost, RemotePort, Opts, 5000),
    {ok, Listen} = gen_tcp:listen(0, [{active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, {_H, TargetPort}} = inet:sockname(Listen),
    %% The call only starts a local listener. The daemon is asked to connect
    %% when a client uses that listener. A denied direct-tcpip never reaches
    %% the target socket.
    {ok, LocalPort} = ssh:tcpip_tunnel_to_server(Conn, "127.0.0.1", 0, "127.0.0.1", TargetPort, 5000),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, LocalPort, [{active, false}]),
    ?assertMatch({error, timeout}, gen_tcp:accept(Listen, 1000)),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(Listen),
    ok = ssh:close(Conn),
    gen_server:stop(ServerModulePid),
    ok.

%% ============================================================================
%% Helpers
%% ============================================================================

tunnel_local_listner() ->
    {ok, LSock} = gen_tcp:listen(0, [{active, false}]),
    {ok, {LHost, LPort}} = inet:sockname(LSock),
    {LSock, LHost, LPort}.

test_tunneling(ListenSocket, Host, Port) ->
    {ok, Client1} = gen_tcp:connect(Host, Port, [{active, false}]),
    {ok, Server1} = gen_tcp:accept(ListenSocket),
    {ok, Client2} = gen_tcp:connect(Host, Port, [{active, false}]),
    {ok, Server2} = gen_tcp:accept(ListenSocket),
    send_rcv("Hello!", Client1, Server1),
    send_rcv("Happy to see you!", Server1, Client1),
    send_rcv("Hello, you to!", Client2, Server2),
    send_rcv("Happy to see you too!", Server2, Client2),
    close_and_check(Client1, Server1),
    send_rcv("Still there?", Client2, Server2),
    send_rcv("Yes!", Server2, Client2),
    close_and_check(Server2, Client2).

send_rcv(Txt, From, To) ->
    ct:log("Send ~p from ~p to ~p", [Txt, From, To]),
    ok = gen_tcp:send(From, Txt),
    ct:log("Recv ~p on ~p", [Txt, To]),
    {ok, Txt} = gen_tcp:recv(To, 0, 5000),
    ok.

close_and_check(OneSide, OtherSide) ->
    ok = gen_tcp:close(OneSide),
    ok = chk_closed(OtherSide).

chk_closed(Sock) ->
    chk_closed(Sock, 0).

chk_closed(Sock, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {error, closed} ->
            ok;
        {error, timeout} ->
            chk_closed(Sock, 2 * max(Timeout, 250));
        Other ->
            Other
    end.
