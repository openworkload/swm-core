-module(wm_job_log).

%% Confine job stdout/stderr paths to the job log directory or the owner home.

-export([confine_path/5, confine_job_logs/3]).

-include("wm_entity.hrl").
-include("../../include/wm_general.hrl").

%% @doc Resolve Path for JobId and require it under LogDir or Home.
%% Home may be undefined when the OS home is unknown; then only LogDir is allowed.
-spec confine_path(string(), string(), string() | undefined, string(), string()) ->
                      {ok, string()} | {error, term()}.
confine_path(Path, LogDir, Home, JobId, DefaultName) ->
    Expanded0 =
        case Path of
            [] ->
                filename:join(LogDir, DefaultName);
            _ ->
                replace_job_token(Path, JobId)
        end,
    Parts = filename:split(Expanded0),
    case lists:member("..", Parts) orelse lists:member(".", Parts) of
        true ->
            {error, parent_segment};
        false ->
            Abs0 =
                case filename:pathtype(Expanded0) of
                    absolute ->
                        Expanded0;
                    _ ->
                        filename:join(LogDir, Expanded0)
                end,
            Abs = filename:absname(Abs0),
            case under_root(Abs, LogDir) orelse under_optional_home(Abs, Home) of
                true ->
                    {ok, Abs};
                false ->
                    {error, outside_log_roots}
            end
    end.

%% @doc Confine job_stdout and job_stderr. Home is the owner home or undefined.
-spec confine_job_logs(#job{}, string(), string() | undefined) -> {ok, #job{}} | {error, term()}.
confine_job_logs(Job, Spool, Home) ->
    JobId = wm_entity:get(id, Job),
    LogDir = filename:join([string:trim(Spool, trailing, "/"), ?REMOTE_USER_DIR_NAME, JobId]),
    case confine_path(wm_entity:get(job_stdout, Job), LogDir, Home, JobId, "stdout.log") of
        {ok, Out} ->
            case confine_path(wm_entity:get(job_stderr, Job), LogDir, Home, JobId, "stderr.log") of
                {ok, Err} ->
                    {ok, wm_entity:set([{job_stdout, Out}, {job_stderr, Err}], Job)};
                {error, Reason} ->
                    {error, {stderr, Reason}}
            end;
        {error, Reason} ->
            {error, {stdout, Reason}}
    end.

%% ============================================================================
%% Internal
%% ============================================================================

-spec replace_job_token(string(), string()) -> string().
replace_job_token(Path, JobId) ->
    replace_job_token(Path, JobId, []).

-spec replace_job_token(string(), string(), string()) -> string().
replace_job_token([], _JobId, Acc) ->
    lists:reverse(Acc);
replace_job_token([$%, $j | Rest], JobId, Acc) ->
    replace_job_token(Rest, JobId, lists:reverse(JobId) ++ Acc);
replace_job_token([C | Rest], JobId, Acc) ->
    replace_job_token(Rest, JobId, [C | Acc]).

-spec under_optional_home(string(), string() | undefined) -> boolean().
under_optional_home(_Path, undefined) ->
    false;
under_optional_home(Path, Home) ->
    under_root(Path, Home).

-spec under_root(string(), string()) -> boolean().
under_root(Path, Root) ->
    AbsRoot = filename:absname(Root),
    Path =:= AbsRoot orelse lists:prefix(AbsRoot ++ "/", Path).
