-module(wm_jobscript).

-export([parse/1, ensure_submission_address/2]).

-include("../../lib/wm_entity.hrl").
-include("../../lib/wm_log.hrl").

%% Counts above this never schedule and can desync the C++ entity decoder.
-define(MAX_RESOURCE_COUNT, 100000).

%% ============================================================================
%% API
%% ============================================================================

-spec parse(string() | binary()) -> {ok, #job{}} | {error, term()}.
parse(JobScriptContent) when is_binary(JobScriptContent) ->
    parse(binary_to_list(JobScriptContent));
parse(JobScriptContent) when is_list(JobScriptContent) ->
    try
        Lines = string:tokens(JobScriptContent, "\n"),
        Job1 = wm_entity:new(job),
        Job2 = do_parse(Lines, Job1),
        ?LOG_DEBUG("Parsed job id=~p lines=~p", [wm_entity:get(id, Job2), length(Lines)]),
        {ok, Job2}
    catch
        Class:Reason ->
            ?LOG_ERROR("Job script parse failed: ~p:~p", [Class, Reason]),
            {error, {Class, Reason}}
    end.

-spec ensure_submission_address(string(), #job{}) -> #job{}.
ensure_submission_address(DefaultSubmissionAddress, Job) ->
    case wm_resource_utils:get_submission_address(
             wm_entity:get(request, Job))
    of
        not_found ->
            add_requested_resource("submission-address", DefaultSubmissionAddress, Job);
        _ ->
            Job
    end.

%% ============================================================================
%% Implementation functions
%% ============================================================================

-spec do_parse([string()], #job{}) -> #job{}.
do_parse([], Job) ->
    Job;
do_parse([Line | T], Job) ->
    Words =
        re:split(
            string:strip(Line), "\\s+", [{return, list}, {parts, 3}]),
    case length(Words) > 1 of
        true ->
            case hd(Words) of
                "#SWM" ->
                    do_parse(T, parse_line(tl(Words), Job));
                _ ->
                    do_parse(T, Job)
            end;
        false ->
            do_parse(T, Job)
    end.

-spec resource_count(string(), string()) -> pos_integer().
resource_count(Name, Raw) ->
    try list_to_integer(string:trim(Raw)) of
        N when is_integer(N), N >= 1, N =< ?MAX_RESOURCE_COUNT ->
            N;
        N ->
            erlang:error({invalid_resource_count, Name, N})
    catch
        error:badarg ->
            erlang:error({invalid_resource_count, Name, Raw})
    end.

-spec add_requested_resource(string(), integer(), string() | integer(), #job{}) -> #job{}.
add_requested_resource(Name, Count, PropValue, Job) ->
    ResourcesOld = wm_entity:get(request, Job),
    ResourcesNew = add_resource_with_property(Name, Count, PropValue, ResourcesOld, []),
    wm_entity:set({request, ResourcesNew}, Job).

-spec add_requested_resource(string(), string() | integer(), #job{}) -> #job{}.
add_requested_resource(Name, PropValue, Job) ->
    add_requested_resource(Name, 1, PropValue, Job).

-spec add_resource_with_property(atom(), integer(), string() | integer(), [#resource{}], [#resource{}]) ->
                                    [#resource{}].
add_resource_with_property(Name, Count, [], [], ResourcesNew) ->
    NewResource = wm_entity:set([{name, Name}, {count, Count}], wm_entity:new(resource)),
    [NewResource | ResourcesNew];
add_resource_with_property(Name, Count, PropValue, [], ResourcesNew) ->
    NewResource =
        wm_entity:set([{name, Name}, {count, Count}, {properties, [{value, PropValue}]}], wm_entity:new(resource)),
    [NewResource | ResourcesNew];
add_resource_with_property(Name, Count, [], [#resource{name = Name} = OldResource | ResourcesOld], ResourcesNew) ->
    NewResource = wm_entity:set({count, Count}, OldResource),
    add_resource_with_property(Name, Count, [], ResourcesOld, [NewResource | ResourcesNew]);
add_resource_with_property(Name,
                           Count,
                           PropValue,
                           [#resource{name = Name} = OldResource | ResourcesOld],
                           ResourcesNew) ->
    Props1 = wm_entity:get(properties, OldResource),
    Props2 = proplists:delete(value, Props1),
    Props3 = [{value, PropValue} | Props2],
    NewResource = wm_entity:set({count, Count}, {properties, Props3}, OldResource),
    add_resource_with_property(Name, Count, PropValue, ResourcesOld, [NewResource | ResourcesNew]);
add_resource_with_property(Name, Count, PropValue, [#resource{} = OldResource | ResourcesOld], ResourcesNew) ->
    add_resource_with_property(Name, Count, PropValue, ResourcesOld, [OldResource | ResourcesNew]).

-spec parse_line([string()], #job{}) -> #job{}.
parse_line(Ws, Job) when hd(Ws) == "ports", length(Ws) > 1 ->
    add_requested_resource("ports", lists:flatten(tl(Ws)), Job);
parse_line(Ws, Job) when hd(Ws) == "cloud-image", length(Ws) > 1 ->
    add_requested_resource("cloud-image", lists:flatten(tl(Ws)), Job);
parse_line(Ws, Job) when hd(Ws) == "submission-address", length(Ws) > 1 ->
    add_requested_resource("submission-address", lists:flatten(tl(Ws)), Job);
parse_line(Ws, Job) when hd(Ws) == "container-image", length(Ws) > 1 ->
    Image = string:trim(lists:flatten(tl(Ws))),
    case wm_podman:image_ref_ok(Image) of
        true ->
            add_requested_resource("container-image", Image, Job);
        false ->
            erlang:error({invalid_container_image, Image})
    end;
parse_line(Ws, Job) when hd(Ws) == "flavor", length(Ws) > 1 ->
    add_requested_resource("flavor", lists:flatten(tl(Ws)), Job);
parse_line(Ws, Job) when hd(Ws) == "gpus", length(Ws) > 1 ->
    add_requested_resource("gpus", resource_count("gpus", lists:flatten(tl(Ws))), [], Job);
parse_line(Ws, Job) when hd(Ws) == "nodes", length(Ws) > 1 ->
    add_requested_resource("node", resource_count("node", lists:flatten(tl(Ws))), [], Job);
parse_line(Ws, Job) when hd(Ws) == "account", length(Ws) > 1 ->
    wm_entity:set({account_id, get_account_id(lists:flatten(tl(Ws)))}, Job);
parse_line(Ws, Job) when hd(Ws) == "name", length(Ws) > 1 ->
    wm_entity:set({name, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "comment", length(Ws) > 1 ->
    wm_entity:set({comment, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "stdin", length(Ws) > 1 ->
    wm_entity:set({job_stdin, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "stdout", length(Ws) > 1 ->
    wm_entity:set({job_stdout, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "stderr", length(Ws) > 1 ->
    wm_entity:set({job_stderr, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "workdir", length(Ws) > 1 ->
    Raw = lists:flatten(
              filename:absname(tl(Ws))),
    case wm_workdir:validate_workdir(Raw) of
        ok ->
            wm_entity:set({workdir, Raw}, Job);
        {error, Reason} ->
            ?LOG_WARN("Reject #SWM workdir ~p: ~p", [Raw, Reason]),
            Job
    end;
parse_line(Ws, Job) when hd(Ws) == "relocatable" ->
    wm_entity:set({relocatable, true}, Job);
parse_line(Ws, Job) when hd(Ws) == "keep-resources"; hd(Ws) == "--keep-resources" ->
    wm_entity:set({keep_resources, true}, Job);
parse_line(Ws, Job) when hd(Ws) == "checkpoint", length(Ws) > 1 ->
    Engine =
        string:lowercase(
            lists:flatten(tl(Ws))),
    case Engine of
        "dmtcp" ->
            wm_entity:set({checkpoint, "dmtcp"}, Job);
        "mana" ->
            %% MANA is the DMTCP MPI plugin; normalize to dmtcp.
            wm_entity:set({checkpoint, "dmtcp"}, Job);
        _ ->
            ?LOG_WARN("Unsupported checkpoint engine ~p (use dmtcp)", [Engine]),
            Job
    end;
parse_line(Ws, Job) when hd(Ws) == "checkpoint-dir", length(Ws) > 1 ->
    wm_entity:set({checkpoint_dir, lists:flatten(tl(Ws))}, Job);
parse_line(Ws, Job) when hd(Ws) == "checkpoint-interval", length(Ws) > 1 ->
    try list_to_integer(lists:flatten(tl(Ws))) of
        Sec when Sec >= 0 ->
            wm_entity:set({checkpoint_interval, Sec}, Job);
        _ ->
            ?LOG_WARN("Invalid checkpoint-interval: ~p", [tl(Ws)]),
            Job
    catch
        error:badarg ->
            ?LOG_WARN("Invalid checkpoint-interval: ~p", [tl(Ws)]),
            Job
    end;
parse_line(Ws, Job) when hd(Ws) == "input-files" ->
    Old = wm_entity:get(input_files, Job),
    %% Keep the submitted path. Submit confines it to the owner home.
    wm_entity:set({input_files, Old ++ tl(Ws)}, Job);
parse_line(Ws, Job) when hd(Ws) == "output-files" ->
    Old = wm_entity:get(output_files, Job),
    wm_entity:set({output_files, Old ++ tl(Ws)}, Job);
parse_line(Ws, Job) ->
    Stmt =
        case Ws of
            [Name | _] ->
                Name;
            _ ->
                undefined
        end,
    ?LOG_DEBUG("Unknown jobscript statement: ~p (~p)", [Stmt, wm_entity:get(id, Job)]),
    Job.

%% Resolve account name to UUID. On unknown name, return the name string so
%% submit-time membership check can reject without charging a default account.
-spec get_account_id(string()) -> account_id().
get_account_id(AccountName) ->
    case wm_conf:select(account, {name, AccountName}) of
        {ok, Account} ->
            wm_entity:get(id, Account);
        {error, not_found} ->
            ?LOG_WARN("Unknown #SWM account ~p", [AccountName]),
            AccountName
    end.
