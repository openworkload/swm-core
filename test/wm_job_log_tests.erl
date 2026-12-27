-module(wm_job_log_tests).

-include_lib("eunit/include/eunit.hrl").

%% ./rebar3 eunit --module=wm_job_log_tests

-spec confine_default_and_relative_under_log_dir_test() -> ok.
confine_default_and_relative_under_log_dir_test() ->
    LogDir = "/opt/swm/spool/job/job-1",
    Home = "/home/alice",
    ?assertEqual({ok, LogDir ++ "/stdout.log"},
                 wm_job_log:confine_path([], LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({ok, LogDir ++ "/out.log"},
                 wm_job_log:confine_path("out.log", LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({ok, LogDir ++ "/job-1.log"},
                 wm_job_log:confine_path("%j.log", LogDir, Home, "job-1", "stdout.log")),
    ok.

-spec confine_allows_home_and_rejects_outside_test() -> ok.
confine_allows_home_and_rejects_outside_test() ->
    LogDir = "/opt/swm/spool/job/job-1",
    Home = "/home/alice",
    ?assertEqual({ok, "/home/alice/job.out"},
                 wm_job_log:confine_path("/home/alice/job.out", LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({error, outside_log_roots},
                 wm_job_log:confine_path("/etc/passwd", LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({error, parent_segment},
                 wm_job_log:confine_path("../etc/passwd", LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({error, parent_segment},
                 wm_job_log:confine_path("/home/alice/./job.out", LogDir, Home, "job-1", "stdout.log")),
    ?assertEqual({error, outside_log_roots},
                 wm_job_log:confine_path("/tmp/out.log", LogDir, undefined, "job-1", "stdout.log")),
    ok.
