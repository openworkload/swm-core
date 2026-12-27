-module(wm_podman_mount_tests).

-include_lib("eunit/include/eunit.hrl").

-include("../src/lib/wm_entity.hrl").

-define(ENV_KEYS, ["SWM_ROOT", "SWM_SPOOL"]).

clear_env() ->
    lists:foreach(fun(K) -> os:unsetenv(K) end, ?ENV_KEYS),
    ok.

wm_podman_mount_test_() ->
    {foreach, fun clear_env/0, fun(_) -> clear_env() end,
     [fun create_json_hides_all_home_and_secure/0,
      fun create_json_single_node_uses_private_netns/0,
      fun create_json_multi_node_uses_host_netns/0]}.

fake_job(Id, NodeCount) ->
    ContImg =
        wm_entity:set([{name, "container-image"}, {count, 1}, {properties, [{value, "ubuntu:24.04"}]}],
                      wm_entity:new(resource)),
    Nodes =
        case NodeCount of
            N when N > 1 ->
                [wm_entity:set([{name, "node"}, {count, N}, {properties, []}], wm_entity:new(resource))];
            _ ->
                []
        end,
    wm_entity:set([{id, Id},
                   {container, "swm-test-mount"},
                   {request, [ContImg | Nodes]},
                   {env, []},
                   {workdir, ""}],
                  wm_entity:new(job)).

create_json_hides_all_home_and_secure() ->
    Root = "/tmp/swm-mount-test-" ++ integer_to_list(erlang:unique_integer([positive])),
    Spool = filename:join(Root, "spool"),
    Secure = filename:join(Spool, "secure"),
    JobId = "job-mount-1",
    JobDir = filename:join([Spool, "job", JobId]),
    ok = filelib:ensure_dir(filename:join(Secure, "x")),
    true = os:putenv("SWM_ROOT", Root),
    true = os:putenv("SWM_SPOOL", Spool),
    try
        Job = fake_job(JobId, 1),
        Bin = wm_podman:generate_create_json(Job, "/opt/swm/current/bin/swm-porter", "swm-test-mount"),
        Map = wm_json:decode(Bin),
        Mounts = maps:get(<<"mounts">>, Map),
        Sources = [maps:get(<<"source">>, M) || M <- Mounts],
        Dests = [maps:get(<<"destination">>, M) || M <- Mounts],
        ?assertNot(lists:member(<<"/home">>, Sources)),
        ?assert(lists:member(list_to_binary(JobDir), Sources)),
        ?assert(lists:member(list_to_binary(Secure), Dests)),
        Opt = [M || M <- Mounts, maps:get(<<"destination">>, M) =:= <<"/opt">>],
        case filelib:is_dir("/opt") of
            true ->
                ?assertMatch([#{<<"options">> := [<<"rbind">>, <<"ro">>]}], Opt);
            false ->
                ?assertEqual([], Opt)
        end
    after
        _ = file:del_dir(filename:join(Spool, "container-secure-mask")),
        _ = file:del_dir(JobDir),
        _ = file:del_dir(filename:join(Spool, "job")),
        _ = file:del_dir(Secure),
        _ = file:del_dir(Spool),
        _ = file:del_dir(Root)
    end.

create_json_single_node_uses_private_netns() ->
    true = os:putenv("SWM_ROOT", "/tmp"),
    Job = fake_job("job-net-1", 1),
    Bin = wm_podman:generate_create_json(Job, "/opt/swm/current/bin/swm-porter", "swm-test-net1"),
    Map = wm_json:decode(Bin),
    ?assertEqual(#{<<"nsmode">> => <<"private">>}, maps:get(<<"netns">>, Map)).

create_json_multi_node_uses_host_netns() ->
    true = os:putenv("SWM_ROOT", "/tmp"),
    Job = fake_job("job-net-2", 2),
    Bin = wm_podman:generate_create_json(Job, "/opt/swm/current/bin/swm-porter", "swm-test-net2"),
    Map = wm_json:decode(Bin),
    ?assertEqual(#{<<"nsmode">> => <<"host">>}, maps:get(<<"netns">>, Map)).
