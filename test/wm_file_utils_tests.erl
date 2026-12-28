-module(wm_file_utils_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_file_utils_tests

-spec download_destination_refuses_symlink_test() -> ok.
download_destination_refuses_symlink_test() ->
    Dir = make_temp_dir(),
    Target = filename:join(Dir, "target"),
    Link = filename:join(Dir, "out.log"),
    ok = file:write_file(Target, <<"keep\n">>),
    ok = file:make_symlink(Target, Link),
    try
        ?assertMatch({error, _, eloop}, wm_file_utils:open_download_destination(Link)),
        ?assertEqual({ok, <<"keep\n">>}, file:read_file(Target))
    after
        _ = file:delete(Link),
        _ = file:delete(Target),
        _ = file:del_dir(Dir)
    end,
    ok.

-spec download_destination_creates_regular_file_test() -> ok.
download_destination_creates_regular_file_test() ->
    Dir = make_temp_dir(),
    Path = filename:join(Dir, "stdout.log"),
    try
        {ok, Fd} = wm_file_utils:open_download_destination(Path),
        ok = file:write(Fd, <<"hello\n">>),
        ok = wm_file_utils:close_file(Fd),
        ?assertEqual({ok, <<"hello\n">>}, file:read_file(Path)),
        {ok, Fd2} = wm_file_utils:open_download_destination(Path),
        ok = wm_file_utils:close_file(Fd2)
    after
        _ = file:delete(Path),
        _ = file:del_dir(Dir)
    end,
    ok.

-spec download_size_caps_test() -> ok.
download_size_caps_test() ->
    erase(swm_download_bytes),
    ?assertEqual(ok, wm_file_transfer:note_download_bytes(16)),
    ?assertEqual({error, "download file exceeds size limit"},
                 wm_file_transfer:note_download_bytes(2147483649)),
    ?assertEqual({error, "invalid download size"}, wm_file_transfer:note_download_bytes(-1)),
    erase(swm_download_bytes),
    put(swm_download_bytes, 17179869184),
    ?assertEqual({error, "download exceeds total size limit"}, wm_file_transfer:note_download_bytes(1)),
    erase(swm_download_bytes),
    ok.

-spec make_temp_dir() -> string().
make_temp_dir() ->
    Dir =
        filename:join(
            os:getenv("TMPDIR", "/tmp"),
            "wm_file_utils_tests." ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    Dir.
