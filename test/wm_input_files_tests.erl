-module(wm_input_files_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_input_files_tests

-spec confine_allows_file_under_home_test() -> ok.
confine_allows_file_under_home_test() ->
    User = current_user(),
    {ok, Home} = wm_posix_utils:get_user_home(User),
    Path = filename:join(Home, "swm-input-files-ok.txt"),
    ok = file:write_file(Path, <<"ok\n">>),
    try
        ?assertMatch({ok, [_]}, wm_input_files:confine_for_user([Path], User)),
        ?assertMatch({ok, [_]}, wm_input_files:confine_for_user(["~/swm-input-files-ok.txt"], User))
    after
        _ = file:delete(Path)
    end,
    ok.

-spec confine_empty_list_skips_home_lookup_test() -> ok.
confine_empty_list_skips_home_lookup_test() ->
    ?assertEqual({ok, []}, wm_input_files:confine_for_user([], "nosuch-swm-user")),
    ok.

-spec confine_rejects_path_outside_home_test() -> ok.
confine_rejects_path_outside_home_test() ->
    User = current_user(),
    ?assertMatch({error, {"/etc/passwd", outside_home}},
                 wm_input_files:confine_for_user(["/etc/passwd"], User)),
    ?assertMatch({error, {"../etc/passwd", parent_segment}},
                 wm_input_files:confine_for_user(["../etc/passwd"], User)),
    ok.

-spec confine_rejects_symlink_escape_test() -> ok.
confine_rejects_symlink_escape_test() ->
    User = current_user(),
    {ok, Home} = wm_posix_utils:get_user_home(User),
    Link = filename:join(Home, "swm-input-files-link"),
    _ = file:delete(Link),
    ok = file:make_symlink("/etc/passwd", Link),
    try
        ?assertMatch({error, {_, outside_home}}, wm_input_files:confine_for_user([Link], User))
    after
        _ = file:delete(Link)
    end,
    ok.

-spec confine_rejects_unreadable_file_test() -> ok.
confine_rejects_unreadable_file_test() ->
    User = current_user(),
    {ok, Home} = wm_posix_utils:get_user_home(User),
    Path = filename:join(Home, "swm-input-files-noread.txt"),
    ok = file:write_file(Path, <<"secret\n">>),
    ok = file:change_mode(Path, 8#000),
    try
        case wm_posix_utils:get_system_uid_gid(User) of
            {ok, "0", _} ->
                %% Root bypasses mode bits.
                ?assertMatch({ok, [_]}, wm_input_files:confine_for_user([Path], User));
            _ ->
                ?assertMatch({error, {_, not_readable}}, wm_input_files:confine_for_user([Path], User))
        end
    after
        _ = file:change_mode(Path, 8#644),
        _ = file:delete(Path)
    end,
    ok.

-spec current_user() -> string().
current_user() ->
    wm_posix_utils:get_current_user().
