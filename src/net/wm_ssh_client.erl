-module(wm_ssh_client).

-behaviour(gen_server).

-export([start_link/0, connect/5, connect/6, disconnect/1, make_tunnel/5]).
-export([password_options/3, tunnel_endpoint_allowed/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3, format_status/1]).

-include("../lib/wm_log.hrl").

-define(TCPIP_CONN_TIMEOUT, 5000).
-define(DEFAULT_SSH_CONN_TIMEOUT, 20000).

-record(mstate, {connection = undefined :: reference()}).

%% ============================================================================
%% Module API
%% ============================================================================

-spec start_link() -> {ok, pid()}.
start_link() ->
    gen_server:start_link(?MODULE, [], []).

%% @doc Connect to a SWM SSH daemon with CA-backed publickey auth.
-spec connect(pid(), inet:ip_address() | string(), inet:port_number(), string(), string()) -> ok | {error, term()}.
connect(ProcessPid, Host, Port, Username, Spool) ->
    Timeout = wm_conf:g(conn_timeout, {?DEFAULT_SSH_CONN_TIMEOUT, integer}),
    gen_server:call(ProcessPid, {connect_pubkey, Host, Port, Username, Spool}, Timeout).

%% @doc Connect with password auth (OpenSSH provisioning only).
-spec connect(pid(), inet:ip_address() | string(), inet:port_number(), string(), string(), string()) ->
                 ok | {error, term()}.
connect(ProcessPid, Host, Port, Username, Password, UserDir) ->
    Timeout = wm_conf:g(conn_timeout, {?DEFAULT_SSH_CONN_TIMEOUT, integer}),
    gen_server:call(ProcessPid, {connect_password, Host, Port, Username, Password, UserDir}, Timeout).

-spec disconnect(pid()) -> ok | {error, term()}.
disconnect(ProcessPid) ->
    gen_server:call(ProcessPid, disconnect).

-spec make_tunnel(pid(), inet:ip_address(), inet:port_number(), inet:ip_address(), inet:port_number()) ->
                     {ok, inet:port_number()} | {error, term()}.
make_tunnel(ProcessPid, ListenHost, ListenPort, ConnectToHost, ConnectToPort) ->
    gen_server:call(ProcessPid, {make_tunnel, ListenHost, ListenPort, ConnectToHost, ConnectToPort}).

%% ============================================================================
%% Server callbacks
%% ============================================================================

-spec init(term()) -> {ok, term()} | {ok, term(), hibernate | infinity | non_neg_integer()} | {stop, term()} | ignore.
-spec handle_call(term(), term(), term()) ->
                     {reply, term(), term()} |
                     {reply, term(), term(), hibernate | infinity | non_neg_integer()} |
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()} |
                     {stop, term(), term(), term()}.
-spec handle_cast(term(), term()) ->
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()}.
-spec handle_info(term(), term()) ->
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()}.
-spec terminate(term(), term()) -> ok.
-spec code_change(term(), term(), term()) -> {ok, term()}.
-spec format_status(map()) -> map().
init(Args) ->
    MState = parse_args(Args, #mstate{}),
    ?LOG_INFO("SSH client has been started"),
    {ok, MState}.

%% Redact password from OTP crash / sys:get_status reports.
format_status(Status) when is_map(Status) ->
    Status1 =
        case maps:find(message, Status) of
            {ok, Msg} ->
                Status#{message := redact_ssh_message(Msg)};
            error ->
                Status
        end,
    case maps:find(log, Status1) of
        {ok, Log} when is_list(Log) ->
            Status1#{log := [redact_ssh_log_entry(E) || E <- Log]};
        _ ->
            Status1
    end;
format_status(Status) ->
    Status.

-spec redact_ssh_message(term()) -> term().
redact_ssh_message({connect_password, Host, Port, Username, _Password, UserDir}) ->
    {connect_password, Host, Port, Username, "***", UserDir};
redact_ssh_message(Other) ->
    Other.

-spec redact_ssh_log_entry(term()) -> term().
redact_ssh_log_entry({Time, Msg}) ->
    {Time, redact_ssh_message(Msg)};
redact_ssh_log_entry(Other) ->
    redact_ssh_message(Other).

handle_call({connect_pubkey, Host, Port, Username, Spool}, _From, #mstate{} = MState) ->
    {Result, MState2} = do_connect_pubkey(Host, Port, Username, Spool, MState),
    {reply, Result, MState2};
handle_call({connect_password, Host, Port, Username, Password, UserDir}, _From, #mstate{} = MState) ->
    {Result, MState2} = do_connect_password(Host, Port, Username, Password, UserDir, MState),
    {reply, Result, MState2};
handle_call(disconnect, _From, #mstate{connection = Connection} = MState) ->
    {reply, ssh:close(Connection), MState};
handle_call({make_tunnel, ListenHost, ListenPort, ConnectToHost, ConnectToPort}, _, #mstate{} = MState) ->
    Result = do_make_tunnel(ListenHost, ListenPort, ConnectToHost, ConnectToPort, MState),
    {reply, Result, MState};
handle_call(_Msg, _From, #mstate{} = MState) ->
    {reply, {error, not_handled}, MState}.

handle_cast(_, #mstate{} = MState) ->
    {noreply, MState}.

handle_info(_Info, #mstate{} = MState) ->
    {noreply, MState}.

terminate(Reason, #mstate{} = MState) ->
    do_close_connection(MState),
    wm_utils:terminate_msg(?MODULE, Reason).

code_change(_OldVsn, MState, _Extra) ->
    {ok, MState}.

%% ============================================================================
%% Implementation functions
%% ============================================================================

-spec parse_args(list(), #mstate{}) -> #mstate{}.
parse_args([], MState) ->
    MState;
parse_args([{_, _} | T], MState) ->
    parse_args(T, MState).

-spec do_connect_pubkey(any | string() | inet:ip_address(), inet:port_number(), string(), string(), #mstate{}) ->
                           {term(), #mstate{}}.
do_connect_pubkey(any, Port, Username, Spool, #mstate{} = MState) ->
    do_connect_pubkey(wm_utils:get_my_hostname(), Port, Username, Spool, MState);
do_connect_pubkey(Host, Port, Username, Spool, #mstate{} = MState) ->
    Options = wm_ssh_key_cb:client_options(Spool, Username),
    Timeout = wm_conf:g(conn_timeout, {?DEFAULT_SSH_CONN_TIMEOUT, integer}),
    case ssh:connect(Host, Port, Options, Timeout) of
        {ok, Connection} ->
            ?LOG_DEBUG("SSH client connection to ~p:~p returned connection reference: ~p", [Host, Port, Connection]),
            {ok, MState#mstate{connection = Connection}};
        {error, Error} ->
            ?LOG_DEBUG("SSH client connection to ~p:~p failed: ~p", [Host, Port, Error]),
            {{error, Error}, MState}
    end.

%% @doc Password SSH options for OpenSSH provisioning.
%% Unknown host keys are rejected. The operator must pin the VM host key
%% in UserDir/known_hosts before the control plane uploads key material.
-spec password_options(string(), string(), string()) -> [term()].
password_options(Username, Password, UserDir) ->
    [{silently_accept_hosts, false},
     {user_dir, UserDir},
     {user, Username},
     {password, Password},
     {user_interaction, false}].

-spec do_connect_password(any | string() | inet:ip_address(),
                          inet:port_number(),
                          string(),
                          string(),
                          string(),
                          #mstate{}) ->
                             {term(), #mstate{}}.
do_connect_password(any, Port, Username, Password, UserDir, #mstate{} = MState) ->
    do_connect_password(wm_utils:get_my_hostname(), Port, Username, Password, UserDir, MState);
do_connect_password(Host, Port, Username, Password, UserDir, #mstate{} = MState) ->
    %% OpenSSH provisioning. Accept only keys already in UserDir/known_hosts.
    %% This channel is used before the worker archive and the per-VM node key
    %% are uploaded, so an unknown host must not be trusted or recorded.
    Options = password_options(Username, Password, UserDir),
    Timeout = wm_conf:g(conn_timeout, {?DEFAULT_SSH_CONN_TIMEOUT, integer}),
    case ssh:connect(Host, Port, Options, Timeout) of
        {ok, Connection} ->
            ?LOG_DEBUG("SSH client connection to ~p:~p returned connection reference: ~p", [Host, Port, Connection]),
            {ok, MState#mstate{connection = Connection}};
        {error, Error} ->
            ?LOG_DEBUG("SSH client connection to ~p:~p failed: ~p", [Host, Port, Error]),
            {{error, Error}, MState}
    end.

-spec do_make_tunnel(any | string() | inet:ip_address(),
                     inet:port_number(),
                     any | string() | inet:ip_address(),
                     inet:port_number(),
                     #mstate{}) ->
                        {ok, inet:port_number()} | {error, term()}.
do_make_tunnel(ListenHost, ListenPort, ConnectToHost, ConnectToPort, #mstate{connection = Connection}) ->
    ?LOG_DEBUG("Open ssh tunnel: ~p:~p <=> ~p:~p", [ListenHost, ListenPort, ConnectToHost, ConnectToPort]),
    case {tunnel_endpoint_allowed(ListenHost), tunnel_endpoint_allowed(ConnectToHost)} of
        {true, true} ->
            ssh:tcpip_tunnel_from_server(Connection,
                                         ListenHost,
                                         ListenPort,
                                         ConnectToHost,
                                         ConnectToPort,
                                         ?TCPIP_CONN_TIMEOUT);
        _ ->
            ?LOG_ERROR("Refuse SSH tunnel ~p:~p <=> ~p:~p", [ListenHost, ListenPort, ConnectToHost, ConnectToPort]),
            {error, tunnel_target_denied}
    end.

%% Reverse-tunnel ends stay on loopback. The daemon listens there and the
%% control plane connects there. Non-local targets are refused.
-spec tunnel_endpoint_allowed(inet:ip_address() | string() | atom()) -> boolean().
tunnel_endpoint_allowed(localhost) ->
    true;
tunnel_endpoint_allowed("localhost") ->
    true;
tunnel_endpoint_allowed("127.0.0.1") ->
    true;
tunnel_endpoint_allowed("::1") ->
    true;
tunnel_endpoint_allowed({127, 0, 0, 1}) ->
    true;
tunnel_endpoint_allowed({0, 0, 0, 0, 0, 0, 0, 1}) ->
    true;
tunnel_endpoint_allowed(Host) when is_list(Host) ->
    case inet:parse_address(Host) of
        {ok, IP} ->
            tunnel_endpoint_allowed(IP);
        {error, _} ->
            false
    end;
tunnel_endpoint_allowed(_) ->
    false.

-spec do_close_connection(#mstate{}) -> ok | {error, term()}.
do_close_connection(#mstate{connection = Connection}) ->
    ssh:close(Connection).
