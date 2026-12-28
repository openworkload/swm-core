-module(wm_jobscript_tests).

-include_lib("eunit/include/eunit.hrl").

-include("../src/lib/wm_entity.hrl").

%% ./rebar3 eunit --module=wm_jobscript_tests

-spec parse_nodes_directive_test() -> ok.
parse_nodes_directive_test() ->
    JobScript = "#!/bin/bash\n#SWM nodes 3\necho hello",
    {ok, Job} = wm_jobscript:parse(JobScript),
    Resources = wm_entity:get(request, Job),
    NodeResource = lists:keyfind("node", 2, Resources),
    ?assertMatch(#resource{name = "node", count = 3}, NodeResource).

-spec parse_keep_resources_directive_test() -> ok.
parse_keep_resources_directive_test() ->
    {ok, Job1} = wm_jobscript:parse("#!/bin/bash\n#SWM keep-resources\necho hello"),
    ?assertEqual(true, wm_entity:get(keep_resources, Job1)),
    {ok, Job2} = wm_jobscript:parse("#!/bin/bash\n#SWM --keep-resources\necho hello"),
    ?assertEqual(true, wm_entity:get(keep_resources, Job2)),
    {ok, Job3} = wm_jobscript:parse("#!/bin/bash\necho hello"),
    ?assertEqual(false, wm_entity:get(keep_resources, Job3)).

-spec parse_checkpoint_directives_test() -> ok.
parse_checkpoint_directives_test() ->
    {ok, Job1} =
        wm_jobscript:parse("#!/bin/bash\n#SWM checkpoint dmtcp\n"
                           "#SWM checkpoint-dir /mnt/blob/ckpt\n"
                           "#SWM checkpoint-interval 300\necho hello"),
    ?assertEqual("dmtcp", wm_entity:get(checkpoint, Job1)),
    ?assertEqual("/mnt/blob/ckpt", wm_entity:get(checkpoint_dir, Job1)),
    ?assertEqual(300, wm_entity:get(checkpoint_interval, Job1)),
    {ok, Job2} = wm_jobscript:parse("#!/bin/bash\n#SWM checkpoint mana\necho hello"),
    ?assertEqual("dmtcp", wm_entity:get(checkpoint, Job2)),
    {ok, Job3} = wm_jobscript:parse("#!/bin/bash\necho hello"),
    ?assertEqual("", wm_entity:get(checkpoint, Job3)),
    ?assertEqual("disabled", wm_checkpoint:display_last(Job3)).

-spec parse_single_node_default_test() -> ok.
parse_single_node_default_test() ->
    JobScript = "#!/bin/bash\necho hello",
    {ok, Job} = wm_jobscript:parse(JobScript),
    Resources = wm_entity:get(request, Job),
    % When no nodes directive is present, default should be added elsewhere
    % This test just ensures parsing doesn't crash
    ?assertEqual([], Resources).

-spec parse_stdio_directives_test() -> ok.
parse_stdio_directives_test() ->
    Script = "#!/bin/sh\n#SWM stdin in.txt\n#SWM stdout out.txt\n#SWM stderr err.txt\necho hi\n",
    {ok, Job} = wm_jobscript:parse(Script),
    ?assertEqual("in.txt", wm_entity:get(job_stdin, Job)),
    ?assertEqual("out.txt", wm_entity:get(job_stdout, Job)),
    ?assertEqual("err.txt", wm_entity:get(job_stderr, Job)),
    ok.

-spec parse_invalid_nodes_returns_error_test() -> ok.
parse_invalid_nodes_returns_error_test() ->
    ?assertMatch({error, {error, {invalid_resource_count, "node", "nope"}}},
                 wm_jobscript:parse("#!/bin/sh\n#SWM nodes nope\necho hi\n")),
    ?assertMatch({error, {error, {invalid_resource_count, "node", 0}}},
                 wm_jobscript:parse("#!/bin/sh\n#SWM nodes 0\necho hi\n")),
    ?assertMatch({error, {error, {invalid_resource_count, "node", -3}}},
                 wm_jobscript:parse("#!/bin/sh\n#SWM nodes -3\necho hi\n")),
    ?assertMatch({error, {error, {invalid_resource_count, "gpus", 100001}}},
                 wm_jobscript:parse("#!/bin/sh\n#SWM gpus 100001\necho hi\n")),
    {ok, Job} = wm_jobscript:parse("#!/bin/sh\n#SWM gpus 2\necho hi\n"),
    Resources = wm_entity:get(request, Job),
    ?assertMatch(#resource{name = "gpus", count = 2}, lists:keyfind("gpus", 2, Resources)),
    ok.

-spec parse_container_image_rejects_url_chars_test() -> ok.
parse_container_image_rejects_url_chars_test() ->
    ?assert(wm_podman:image_ref_ok("localhost/swm/job:latest")),
    ?assert(wm_podman:image_ref_ok("localhost:5000/alpine:3.19")),
    ?assert(wm_podman:image_ref_ok("alpine")),
    ?assertNot(wm_podman:image_ref_ok("alpine?x=1")),
    ?assertNot(wm_podman:image_ref_ok("alpine#frag")),
    ?assertNot(wm_podman:image_ref_ok("../etc/passwd")),
    ?assertEqual("localhost/swm/job:latest", wm_podman:image_api_segment("localhost/swm/job:latest")),
    ?assertMatch({error, {error, {invalid_container_image, "alpine?x=1"}}},
                 wm_jobscript:parse("#!/bin/sh\n#SWM container-image alpine?x=1\necho hi\n")),
    {ok, Job} = wm_jobscript:parse("#!/bin/sh\n#SWM container-image alpine:3.19\necho hi\n"),
    Resources = wm_entity:get(request, Job),
    ?assertMatch(#resource{name = "container-image"}, lists:keyfind("container-image", 2, Resources)),
    ok.
