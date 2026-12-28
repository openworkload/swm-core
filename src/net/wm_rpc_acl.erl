-module(wm_rpc_acl).

%% RPC authorization for the mTLS API port (wm_session).
%% Default deny. Roles: node | admin | user | unknown.

-export([peer_uid/1, peer_profile/1, classify_uid/1, classify_peer/1, role_after_profile/2, allowed/3, check_node_rpc/4,
         is_admin_acl/1, is_admin_user/1, require_admin/1]).

-include("../lib/wm_entity.hrl").
-include("../lib/wm_log.hrl").

-include_lib("public_key/include/public_key.hrl").

-type rpc_role() :: node | admin | user | unknown.

%% ============================================================================
%% API
%% ============================================================================

%% @doc Entity UUID from the peer certificate on an SSL socket.
-spec peer_uid(ssl:sslsocket()) -> string() | unknown.
peer_uid(Socket) ->
    try
        case ssl:peercert(Socket) of
            {ok, CertBin} ->
                Cert = public_key:pkix_decode_cert(CertBin, otp),
                case wm_cert:get_uid(Cert) of
                    Uid when is_list(Uid), Uid =/= "" ->
                        Uid;
                    _ ->
                        unknown
                end;
            _ ->
                unknown
        end
    catch
        _:_ ->
            unknown
    end.

%% @doc Certificate profile (node | user | legacy) from the peer certificate.
-spec peer_profile(ssl:sslsocket()) -> wm_cert:cert_profile() | unknown.
peer_profile(Socket) ->
    try
        case ssl:peercert(Socket) of
            {ok, CertBin} ->
                wm_cert:profile_from_der(CertBin);
            _ ->
                unknown
        end
    catch
        _:_ ->
            unknown
    end.

%% @doc Classify peer: UID role, then reject user-profile certs for node role.
-spec classify_peer(ssl:sslsocket()) -> rpc_role().
classify_peer(Socket) ->
    role_after_profile(classify_uid(peer_uid(Socket)), peer_profile(Socket)).

%% @doc User-profile certificates cannot assume the node RPC role.
-spec role_after_profile(rpc_role(), wm_cert:cert_profile() | unknown) -> rpc_role().
role_after_profile(node, user) ->
    unknown;
role_after_profile(Role, _) ->
    Role.

%% @doc Classify a cert UID: node table, user table (+ admin), or initial bootstrap.
-spec classify_uid(string() | unknown) -> rpc_role().
classify_uid(unknown) ->
    unknown;
classify_uid(Uid) when is_list(Uid) ->
    case node_uid_known(Uid) of
        true ->
            node;
        false ->
            case user_by_uid(Uid) of
                {ok, User} ->
                    case is_admin_user(User) of
                        true ->
                            admin;
                        false ->
                            user
                    end;
                not_found ->
                    case uid_matches_node_cert(Uid) orelse uid_matches_parent_cert(Uid) of
                        true ->
                            node;
                        false ->
                            case bootstrap_admin_cert(Uid) of
                                true ->
                                    %% Initial setup only: no user row exists yet.
                                    admin;
                                false ->
                                    unknown
                            end
                    end
            end
    end.

%% @doc Whether role may invoke Module:Fun over RPC.
%% Node role uses an explicit {Module, Fun} allowlist of mesh messages.
-spec allowed(rpc_role(), atom(), atom()) -> boolean().
allowed(node, Module, Fun) when is_atom(Module), is_atom(Fun) ->
    lists:member(Fun, node_funs(Module));
allowed(admin, wm_admin, _Fun) ->
    true;
allowed(admin, _, _) ->
    false;
allowed(user, _, _) ->
    false;
allowed(unknown, _, _) ->
    false.

%% @doc Shape and parent/child checks for a node-role RPC.
%% Msg is the cast argument tuple, [] for an atom cast, or {Module, Call}
%% for a wm_api:recv call.
-spec check_node_rpc(atom(), atom(), term(), string() | unknown) -> boolean().
check_node_rpc(Module, Fun, Msg, PeerUid) when is_atom(Module), is_atom(Fun) ->
    shape_ok(Module, Fun, Msg) andalso relation_ok(Module, Fun, Msg, PeerUid);
check_node_rpc(_, _, _, _) ->
    false.

%% @doc True if acl string grants RPC admin (token "admin").
-spec is_admin_acl(term()) -> boolean().
is_admin_acl(Acl) when is_list(Acl) ->
    Tokens = string:tokens(Acl, ", \t"),
    lists:member("admin", Tokens);
is_admin_acl(_) ->
    false.

%% @doc Admin if acl says so, or name matches SWM_ADMIN_USER (legacy installs).
-spec is_admin_user(#user{}) -> boolean().
is_admin_user(User) ->
    is_admin_acl(wm_entity:get(acl, User)) orelse name_is_env_admin(wm_entity:get(name, User)).

%% @doc Control-plane read (grid topology, mon metrics): registered admin only.
-spec require_admin(map()) -> ok | {error, 401 | 403, binary()}.
require_admin(Req) when is_map(Req) ->
    case peer_user(maps:get(cert, Req, undefined)) of
        {ok, User} ->
            case is_admin_user(User) of
                true ->
                    ok;
                false ->
                    {error, 403, <<"{\"error\":\"forbidden\"}">>}
            end;
        {error, _} ->
            {error, 401, <<"{\"error\":\"unauthorized\"}">>}
    end.

-spec peer_user(binary() | undefined) -> {ok, #user{}} | {error, term()}.
peer_user(CertBin) when is_binary(CertBin) ->
    try
        Cert = public_key:pkix_decode_cert(CertBin, otp),
        UserID = wm_cert:get_uid(Cert),
        wm_conf:select(user, {id, UserID})
    catch
        Class:Reason ->
            {error, {Class, Reason}}
    end;
peer_user(_) ->
    {error, no_cert}.

%% ============================================================================
%% Allowlists
%% ============================================================================

-spec node_funs(atom()) -> [atom()].
node_funs(wm_api) ->
    [recv];
node_funs(wm_core) ->
    [event, reload_services];
node_funs(wm_compute) ->
    [recv, job_arrived, pmix_start_rank, job_metrics, event];
node_funs(wm_pmix) ->
    [pmix_start_rank, rank_done, pmix_fence_contrib, pmix_fence_result, job_metrics];
node_funs(wm_data) ->
    [data_sending];
node_funs(wm_event) ->
    [cast_subscribers, forward_event_locally];
node_funs(wm_factory) ->
    factory_funs();
node_funs(wm_factory_mst) ->
    factory_funs();
node_funs(wm_factory_commit) ->
    factory_funs();
node_funs(wm_factory_proc) ->
    factory_funs();
node_funs(wm_factory_virtres) ->
    factory_funs();
node_funs(wm_pinger) ->
    [recv, ping, route];
node_funs(wm_conf) ->
    [sync_schema_request, sync_schema_reply, sync_config_request, sync_config_reply, event];
node_funs(wm_db) ->
    [reset_db_request, reset_db_reply, reset_tabs_request, reset_tabs_reply];
node_funs(_) ->
    [].

-spec factory_funs() -> [atom()].
factory_funs() ->
    [get_task_nodes, task_nodes, send_event, event].

%% ============================================================================
%% Node RPC shape and relationship checks
%% ============================================================================

-spec shape_ok(atom(), atom(), term()) -> boolean().
shape_ok(_Module, recv, {Module, Call}) when is_atom(Module) ->
    call_shape_ok(Module, Call);
shape_ok(wm_pinger, recv, ping) ->
    true;
shape_ok(wm_pinger, ping, _) ->
    true;
shape_ok(wm_pinger, route, {_, _, _, _, _, Route}) ->
    is_list(Route);
shape_ok(wm_conf, sync_schema_request, {Hashes, From}) ->
    is_list(Hashes) andalso is_addr(From);
shape_ok(wm_conf, sync_schema_reply, {Meta, Parent}) ->
    (Meta =:= not_ready orelse is_list(Meta)) andalso is_addr(Parent);
shape_ok(wm_conf, sync_config_request, {Hashes, From, Me}) ->
    is_list(Hashes) andalso is_addr(From) andalso is_addr(Me);
shape_ok(wm_conf, sync_config_reply, {Tabs, Parent}) ->
    (Tabs =:= not_ready orelse is_list(Tabs)) andalso is_addr(Parent);
shape_ok(wm_conf, event, {need_tabs_update, _Data}) ->
    true;
shape_ok(wm_conf, event, {Type, _Data}) ->
    is_atom(Type);
shape_ok(wm_db, reset_db_request, {From}) ->
    is_addr(From);
shape_ok(wm_db, reset_db_reply, {_Result, From}) ->
    is_addr(From);
shape_ok(wm_db, reset_tabs_request, {Tabs, From}) ->
    is_list(Tabs) andalso is_addr(From);
shape_ok(wm_db, reset_tabs_reply, {_Result, From}) ->
    is_addr(From);
shape_ok(wm_core, reload_services, []) ->
    true;
shape_ok(wm_core, event, {Type, _Data}) ->
    is_atom(Type);
shape_ok(wm_compute, job_arrived, {_Nodes, JobId}) ->
    is_list(JobId) orelse is_binary(JobId);
shape_ok(wm_compute, event, {Type, _Data}) ->
    is_atom(Type);
shape_ok(wm_compute, job_metrics, {JobId, Map, _Node}) ->
    (is_list(JobId) orelse is_binary(JobId)) andalso is_map(Map);
shape_ok(wm_compute, pmix_start_rank, Args) ->
    is_tuple(Args) andalso tuple_size(Args) >= 5;
shape_ok(wm_pmix, Fun, Args) when Fun =:= pmix_start_rank; Fun =:= rank_done; Fun =:= pmix_fence_contrib;
                                 Fun =:= pmix_fence_result; Fun =:= job_metrics ->
    is_tuple(Args);
shape_ok(wm_data, data_sending, {Module, Binary, _Meta}) ->
    is_atom(Module) andalso is_binary(Binary);
shape_ok(wm_event, cast_subscribers, {Type, _Data}) ->
    is_atom(Type);
shape_ok(wm_event, forward_event_locally, {Module, _Msg}) ->
    is_atom(Module);
shape_ok(Module, get_task_nodes, {_Id, From}) ->
    is_factory(Module) andalso is_addr(From);
shape_ok(Module, task_nodes, {_Id, Nodes}) ->
    is_factory(Module) andalso is_list(Nodes);
shape_ok(Module, send_event, {From, _Id, _Msg}) ->
    is_factory(Module) andalso is_addr(From);
shape_ok(Module, event, {Type, _Data}) ->
    is_factory(Module) andalso is_atom(Type);
shape_ok(_, _, _) ->
    false.

-spec call_shape_ok(atom(), term()) -> boolean().
call_shape_ok(wm_pinger, ping) ->
    true;
call_shape_ok(wm_compute, {checkpoint_now, JobId}) ->
    is_list(JobId) orelse is_binary(JobId);
call_shape_ok(_, _) ->
    false.

-spec relation_ok(atom(), atom(), term(), string() | unknown) -> boolean().
relation_ok(wm_db, reset_db_request, _Msg, PeerUid) ->
    peer_is_parent(PeerUid);
relation_ok(wm_db, reset_tabs_request, _Msg, PeerUid) ->
    peer_is_parent(PeerUid);
relation_ok(wm_db, reset_db_reply, _Msg, PeerUid) ->
    peer_is_child(PeerUid);
relation_ok(wm_db, reset_tabs_reply, _Msg, PeerUid) ->
    peer_is_child(PeerUid);
relation_ok(wm_conf, sync_schema_request, _Msg, PeerUid) ->
    peer_is_child(PeerUid);
relation_ok(wm_conf, sync_config_request, _Msg, PeerUid) ->
    peer_is_child(PeerUid);
relation_ok(wm_conf, sync_schema_reply, _Msg, PeerUid) ->
    peer_is_parent(PeerUid);
relation_ok(wm_conf, sync_config_reply, _Msg, PeerUid) ->
    peer_is_parent(PeerUid);
relation_ok(wm_conf, event, {need_tabs_update, _}, PeerUid) ->
    peer_is_child(PeerUid);
relation_ok(_Module, _Fun, _Msg, PeerUid) ->
    is_list(PeerUid) andalso PeerUid =/= "".

-spec peer_is_parent(string() | unknown) -> boolean().
peer_is_parent(PeerUid) when is_list(PeerUid), PeerUid =/= "" ->
    case parent_uid_from_table() of
        PeerUid ->
            true;
        TableUid when is_list(TableUid), TableUid =/= "" ->
            false;
        _ ->
            %% Bootstrap before the parent row is synced.
            parent_cert_uid() =:= PeerUid
            orelse (has_parent() andalso local_cert_uid() =:= PeerUid)
    end;
peer_is_parent(_) ->
    false.

-spec peer_is_child(string() | unknown) -> boolean().
peer_is_child(PeerUid) when is_list(PeerUid), PeerUid =/= "" ->
    case topology_child(PeerUid) of
        true ->
            true;
        false ->
            %% Shared node identity: on-prem children and job compute nodes
            %% present the same UID as this node's certificate.
            local_cert_uid() =:= PeerUid
    end;
peer_is_child(_) ->
    false.

-spec topology_child(string()) -> boolean().
topology_child(PeerUid) ->
    try wm_topology:is_my_direct_child(PeerUid) of
        true ->
            true;
        _ ->
            false
    catch
        _:_ ->
            false
    end.

-spec has_parent() -> boolean().
has_parent() ->
    try wm_core:get_parent() of
        not_found ->
            false;
        _Addr ->
            true
    catch
        _:_ ->
            false
    end.

-spec local_cert_uid() -> string() | undefined.
local_cert_uid() ->
    case spool_dir() of
        undefined ->
            undefined;
        Spool ->
            {_Ca, _Key, CertFile} = wm_utils:get_node_cert_paths(Spool),
            case cert_file_uid(CertFile) of
                Uid when is_list(Uid), Uid =/= "" ->
                    Uid;
                _ ->
                    undefined
            end
    end.

-spec parent_cert_uid() -> string() | undefined.
parent_cert_uid() ->
    case spool_dir() of
        undefined ->
            undefined;
        Spool ->
            Cert = filename:join([Spool, "secure", "peers", "parent-cert.pem"]),
            case cert_file_uid(Cert) of
                Uid when is_list(Uid), Uid =/= "" ->
                    Uid;
                _ ->
                    undefined
            end
    end.

-spec parent_uid_from_table() -> string() | undefined.
parent_uid_from_table() ->
    try wm_core:get_parent() of
        not_found ->
            undefined;
        Addr ->
            case wm_conf:select_node(Addr) of
                {ok, Node} ->
                    case wm_entity:get(id, Node) of
                        Id when is_list(Id), Id =/= "" ->
                            Id;
                        _ ->
                            undefined
                    end;
                _ ->
                    undefined
            end
    catch
        _:_ ->
            undefined
    end.

-spec is_addr(term()) -> boolean().
is_addr({Host, Port}) ->
    (is_list(Host) orelse is_binary(Host)) andalso is_integer(Port);
is_addr(Addr) ->
    is_list(Addr) orelse is_atom(Addr).

-spec is_factory(atom()) -> boolean().
is_factory(Module) ->
    lists:member(Module, [wm_factory, wm_factory_mst, wm_factory_commit, wm_factory_proc, wm_factory_virtres]).

%% ============================================================================
%% Classification helpers
%% ============================================================================

-spec node_uid_known(string()) -> boolean().
node_uid_known(Uid) ->
    case safe_select(node, Uid) of
        {ok, _} ->
            true;
        _ ->
            false
    end.

-spec user_by_uid(string()) -> {ok, #user{}} | not_found.
user_by_uid(Uid) ->
    case safe_select(user, Uid) of
        {ok, User} ->
            {ok, User};
        _ ->
            not_found
    end.

-spec safe_select(atom(), string()) -> {ok, term()} | {error, term()}.
safe_select(Tab, Uid) ->
    try
        case wm_conf:select(Tab, {id, Uid}) of
            {ok, Rec} ->
                {ok, Rec};
            Other ->
                {error, Other}
        end
    catch
        _:_ ->
            {error, unavailable}
    end.

-spec name_is_env_admin(string()) -> boolean().
name_is_env_admin(Name) when is_list(Name) ->
    case os:getenv("SWM_ADMIN_USER") of
        false ->
            false;
        Name ->
            true;
        _ ->
            false
    end;
name_is_env_admin(_) ->
    false.

-spec spool_dir() -> string() | undefined.
spool_dir() ->
    case os:getenv("SWM_SPOOL") of
        false ->
            undefined;
        "" ->
            undefined;
        Spool ->
            Spool
    end.

-spec uid_matches_node_cert(string()) -> boolean().
uid_matches_node_cert(Uid) ->
    local_cert_uid() =:= Uid.

%% @doc Parent node cert uploaded for job VMs (secure/peers/parent-cert.pem).
-spec uid_matches_parent_cert(string()) -> boolean().
uid_matches_parent_cert(Uid) ->
    parent_cert_uid() =:= Uid.

%% @doc Bootstrap admin only before any user row exists.
-spec bootstrap_admin_cert(string()) -> boolean().
bootstrap_admin_cert(Uid) ->
    user_table_empty() andalso uid_matches_bootstrap_admin_cert(Uid).

-spec user_table_empty() -> boolean().
user_table_empty() ->
    try wm_conf:select(user, fun(_) -> true end) of
        {error, not_found} ->
            true;
        [] ->
            true;
        {ok, []} ->
            true;
        _ ->
            false
    catch
        _:_ ->
            false
    end.

%% @doc Match the initial admin cert. Prefer SWM_ADMIN_USER when it is set.
-spec uid_matches_bootstrap_admin_cert(string()) -> boolean().
uid_matches_bootstrap_admin_cert(Uid) ->
    case os:getenv("SWM_ADMIN_USER") of
        Name when is_list(Name), Name =/= "" ->
            uid_matches_named_user_cert(Name, Uid);
        _ ->
            uid_matches_spool_user_cert(Uid)
    end.

-spec uid_matches_named_user_cert(string(), string()) -> boolean().
uid_matches_named_user_cert(Name, Uid) ->
    case wm_posix_utils:validate_username(Name) of
        ok ->
            case spool_dir() of
                undefined ->
                    false;
                Spool ->
                    Cert = filename:join([Spool, "secure", "users", Name, "cert.pem"]),
                    cert_file_uid(Cert) =:= Uid
            end;
        _ ->
            false
    end.

%% @doc Any end-entity under secure/users/<name>/cert.pem with matching UID.
-spec uid_matches_spool_user_cert(string()) -> boolean().
uid_matches_spool_user_cert(Uid) ->
    case spool_dir() of
        undefined ->
            false;
        Spool ->
            UsersDir = filename:join([Spool, "secure", "users"]),
            case file:list_dir(UsersDir) of
                {ok, Names} ->
                    lists:any(fun(Name) ->
                                 Cert = filename:join([UsersDir, Name, "cert.pem"]),
                                 cert_file_uid(Cert) =:= Uid
                              end,
                              Names);
                _ ->
                    false
            end
    end.

-spec cert_file_uid(string()) -> string() | unknown.
cert_file_uid(Path) ->
    try
        case file:read_file(Path) of
            {ok, Bin} ->
                case public_key:pem_decode(Bin) of
                    [{'Certificate', Der, _} | _] ->
                        Cert = public_key:pkix_decode_cert(Der, otp),
                        case wm_cert:get_uid(Cert) of
                            Uid when is_list(Uid), Uid =/= "" ->
                                Uid;
                            _ ->
                                unknown
                        end;
                    _ ->
                        unknown
                end;
            _ ->
                unknown
        end
    catch
        _:_ ->
            unknown
    end.
