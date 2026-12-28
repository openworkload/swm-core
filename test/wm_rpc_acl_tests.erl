-module(wm_rpc_acl_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-include("../src/lib/wm_entity.hrl").

%% ./rebar3 eunit --module=wm_rpc_acl_tests

-spec allowed_node_mesh_test() -> ok.
allowed_node_mesh_test() ->
    ?assert(wm_rpc_acl:allowed(node, wm_compute, job_arrived)),
    ?assert(wm_rpc_acl:allowed(node, wm_pinger, route)),
    ?assert(wm_rpc_acl:allowed(node, wm_pinger, recv)),
    ?assert(wm_rpc_acl:allowed(node, wm_conf, sync_schema_request)),
    ?assert(wm_rpc_acl:allowed(node, wm_conf, sync_schema_reply)),
    ?assert(wm_rpc_acl:allowed(node, wm_conf, sync_config_request)),
    ?assert(wm_rpc_acl:allowed(node, wm_conf, sync_config_reply)),
    ?assert(wm_rpc_acl:allowed(node, wm_conf, event)),
    ?assert(wm_rpc_acl:allowed(node, wm_db, reset_db_request)),
    ?assert(wm_rpc_acl:allowed(node, wm_db, reset_db_reply)),
    ?assert(wm_rpc_acl:allowed(node, wm_db, reset_tabs_request)),
    ?assert(wm_rpc_acl:allowed(node, wm_db, reset_tabs_reply)),
    ?assert(wm_rpc_acl:allowed(node, wm_factory_commit, send_event)),
    ?assert(wm_rpc_acl:allowed(node, wm_api, recv)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_admin, global)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_admin, node)),
    %% Write / non-mesh Funs on conf/db must be denied for the node role.
    ?assertNot(wm_rpc_acl:allowed(node, wm_conf, set)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_conf, delete)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_conf, update)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_conf, recv)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_conf, propagate)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_db, set)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_db, delete)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_db, update)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_db, recv)),
    ?assertNot(wm_rpc_acl:allowed(node, wm_db, propagate)),
    ok.

-spec allowed_admin_only_wm_admin_test() -> ok.
allowed_admin_only_wm_admin_test() ->
    ?assert(wm_rpc_acl:allowed(admin, wm_admin, global)),
    ?assert(wm_rpc_acl:allowed(admin, wm_admin, node)),
    ?assert(wm_rpc_acl:allowed(admin, wm_admin, user)),
    ?assertNot(wm_rpc_acl:allowed(admin, wm_db, reset_db_request)),
    ?assertNot(wm_rpc_acl:allowed(admin, wm_compute, job_arrived)),
    ?assertNot(wm_rpc_acl:allowed(admin, wm_conf, sync_schema_request)),
    ok.

-spec allowed_user_and_unknown_deny_all_test() -> ok.
allowed_user_and_unknown_deny_all_test() ->
    ?assertNot(wm_rpc_acl:allowed(user, wm_admin, global)),
    ?assertNot(wm_rpc_acl:allowed(user, wm_compute, job_arrived)),
    ?assertNot(wm_rpc_acl:allowed(user, wm_db, reset_tabs_request)),
    ?assertNot(wm_rpc_acl:allowed(unknown, wm_admin, global)),
    ?assertNot(wm_rpc_acl:allowed(unknown, wm_pinger, route)),
    ok.

-spec is_admin_acl_test() -> ok.
is_admin_acl_test() ->
    ?assert(wm_rpc_acl:is_admin_acl("admin")),
    ?assert(wm_rpc_acl:is_admin_acl("admin,other")),
    ?assert(wm_rpc_acl:is_admin_acl(" other , admin ")),
    ?assertNot(wm_rpc_acl:is_admin_acl("")),
    ?assertNot(wm_rpc_acl:is_admin_acl("user")),
    ?assertNot(wm_rpc_acl:is_admin_acl(undefined)),
    ok.

-spec is_admin_user_acl_and_env_test() -> ok.
is_admin_user_acl_and_env_test() ->
    AdminUser = wm_entity:set([{id, "id-admin"}, {name, "alice"}, {acl, "admin"}], wm_entity:new(user)),
    NormalUser = wm_entity:set([{id, "id-user"}, {name, "bob"}, {acl, ""}], wm_entity:new(user)),
    ?assert(wm_rpc_acl:is_admin_user(AdminUser)),
    ?assertNot(wm_rpc_acl:is_admin_user(NormalUser)),
    Old = os:getenv("SWM_ADMIN_USER"),
    true = os:putenv("SWM_ADMIN_USER", "bob"),
    try
        ?assert(wm_rpc_acl:is_admin_user(NormalUser))
    after
        case Old of
            false ->
                os:unsetenv("SWM_ADMIN_USER");
            _ ->
                os:putenv("SWM_ADMIN_USER", Old)
        end
    end,
    ok.

-spec require_admin_rejects_missing_cert_test() -> ok.
require_admin_rejects_missing_cert_test() ->
    ?assertEqual({error, 401, <<"{\"error\":\"unauthorized\"}">>}, wm_rpc_acl:require_admin(#{})),
    ?assertEqual({error, 401, <<"{\"error\":\"unauthorized\"}">>}, wm_rpc_acl:require_admin(#{cert => <<"not-a-cert">>})),
    ok.

-spec require_admin_allows_only_admin_test() -> ok.
require_admin_allows_only_admin_test() ->
    Admin = wm_entity:set([{id, "adm"}, {name, "alice"}, {acl, "admin"}], wm_entity:new(user)),
    User = wm_entity:set([{id, "usr"}, {name, "bob"}, {acl, ""}], wm_entity:new(user)),
    meck:new(wm_conf, [passthrough, no_link]),
    meck:new(public_key, [passthrough, no_link]),
    meck:new(wm_cert, [passthrough, no_link]),
    try
        meck:expect(public_key, pkix_decode_cert, fun(<<"admin-der">>, otp) -> admin; (<<"user-der">>, otp) -> user end),
        meck:expect(wm_cert, get_uid, fun(admin) -> "adm"; (user) -> "usr" end),
        meck:expect(wm_conf,
                    select,
                    fun (user, {id, "adm"}) ->
                            {ok, Admin};
                        (user, {id, "usr"}) ->
                            {ok, User};
                        (Tab, Key) ->
                            meck:passthrough([Tab, Key])
                    end),
        ?assertEqual(ok, wm_rpc_acl:require_admin(#{cert => <<"admin-der">>})),
        ?assertEqual({error, 403, <<"{\"error\":\"forbidden\"}">>}, wm_rpc_acl:require_admin(#{cert => <<"user-der">>}))
    after
        meck:unload(wm_cert),
        meck:unload(public_key),
        meck:unload(wm_conf)
    end,
    ok.

-spec classify_uid_with_meck_test() -> ok.
classify_uid_with_meck_test() ->
    meck:new(wm_conf, [passthrough, no_link]),
    try
        NodeId = "node-uid-1",
        AdminId = "admin-uid-1",
        UserId = "user-uid-1",
        NodeRec = wm_entity:set([{id, NodeId}, {name, "n1"}], wm_entity:new(node)),
        AdminRec = wm_entity:set([{id, AdminId}, {name, "adm"}, {acl, "admin"}], wm_entity:new(user)),
        UserRec = wm_entity:set([{id, UserId}, {name, "usr"}, {acl, ""}], wm_entity:new(user)),
        meck:expect(wm_conf,
                    select,
                    fun (node, {id, Id}) when Id =:= NodeId ->
                            {ok, NodeRec};
                        (node, {id, _}) ->
                            {error, not_found};
                        (user, {id, Id}) when Id =:= AdminId ->
                            {ok, AdminRec};
                        (user, {id, Id}) when Id =:= UserId ->
                            {ok, UserRec};
                        (user, {id, _}) ->
                            {error, not_found};
                        (Tab, Key) ->
                            meck:passthrough([Tab, Key])
                    end),
        ?assertEqual(node, wm_rpc_acl:classify_uid(NodeId)),
        ?assertEqual(admin, wm_rpc_acl:classify_uid(AdminId)),
        ?assertEqual(user, wm_rpc_acl:classify_uid(UserId)),
        %% Unknown UID with no spool match -> unknown
        true = os:unsetenv("SWM_SPOOL"),
        ?assertEqual(unknown, wm_rpc_acl:classify_uid("no-such-uid")),
        ?assertEqual(unknown, wm_rpc_acl:classify_uid(unknown))
    after
        meck:unload(wm_conf)
    end,
    ok.

-spec classify_uid_bootstrap_only_when_user_table_empty_test() -> ok.
classify_uid_bootstrap_only_when_user_table_empty_test() ->
    Src = "/opt/swm/spool/secure/users/taras/cert.pem",
    case filelib:is_regular(Src) of
        false ->
            ok;
        true ->
            {ok, Bin} = file:read_file(Src),
            [{'Certificate', Der, _} | _] = public_key:pem_decode(Bin),
            Cert = public_key:pkix_decode_cert(Der, otp),
            Uid = wm_cert:get_uid(Cert),
            Tmp = filename:join(["/tmp", "swm-acl-bootstrap-" ++ integer_to_list(erlang:unique_integer([positive]))]),
            DestDir = filename:join([Tmp, "secure", "users", "taras"]),
            ok = filelib:ensure_dir(filename:join(DestDir, "cert.pem")),
            ok = file:write_file(filename:join(DestDir, "cert.pem"), Bin),
            OldSpool = os:getenv("SWM_SPOOL"),
            OldAdmin = os:getenv("SWM_ADMIN_USER"),
            true = os:putenv("SWM_SPOOL", Tmp),
            true = os:putenv("SWM_ADMIN_USER", "taras"),
            meck:new(wm_conf, [passthrough, no_link]),
            try
                meck:expect(wm_conf,
                            select,
                            fun (node, {id, _}) ->
                                    {error, not_found};
                                (user, {id, _}) ->
                                    {error, not_found};
                                (user, Fun) when is_function(Fun) ->
                                    {error, not_found};
                                (Tab, Key) ->
                                    meck:passthrough([Tab, Key])
                            end),
                ?assertEqual(admin, wm_rpc_acl:classify_uid(Uid)),
                Existing = wm_entity:set([{id, "other-user"}, {name, "bob"}, {acl, ""}], wm_entity:new(user)),
                meck:expect(wm_conf,
                            select,
                            fun (node, {id, _}) ->
                                    {error, not_found};
                                (user, {id, _}) ->
                                    {error, not_found};
                                (user, Fun) when is_function(Fun) ->
                                    {ok, [Existing]};
                                (Tab, Key) ->
                                    meck:passthrough([Tab, Key])
                            end),
                ?assertEqual(unknown, wm_rpc_acl:classify_uid(Uid))
            after
                meck:unload(wm_conf),
                restore_env("SWM_SPOOL", OldSpool),
                restore_env("SWM_ADMIN_USER", OldAdmin),
                _ = file:del_dir_r(Tmp)
            end
    end,
    ok.

-spec restore_env(string(), string() | false) -> true.
restore_env(Name, false) ->
    os:unsetenv(Name);
restore_env(Name, Value) ->
    os:putenv(Name, Value).

-spec check_node_rpc_shapes_test() -> ok.
check_node_rpc_shapes_test() ->
    Uid = "node-uid-1",
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_conf, sync_schema_request, {[], {"127.0.0.1", 10001}}, Uid)),
    ?assert(wm_rpc_acl:check_node_rpc(wm_core, reload_services, [], Uid)),
    ?assert(wm_rpc_acl:check_node_rpc(wm_compute, recv, {wm_compute, {checkpoint_now, "job-1"}}, Uid)),
    ?assert(wm_rpc_acl:check_node_rpc(wm_pinger, recv, {wm_pinger, ping}, Uid)),
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_conf, sync_schema_request, bad, Uid)),
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_conf, set, {record}, Uid)),
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_db, reset_db_request, {"parent", 10001}, unknown)),
    ok.

-spec check_node_rpc_reset_requires_parent_test() -> ok.
check_node_rpc_reset_requires_parent_test() ->
    %% No parent identity is available in this unit process, so a node peer
    %% must not be allowed to request a DB reset.
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_db, reset_db_request, {{"127.0.0.1", 10001}}, "child-uid")),
    ?assertNot(wm_rpc_acl:check_node_rpc(wm_conf, sync_schema_reply, {[], {"127.0.0.1", 10001}}, "child-uid")),
    ok.
