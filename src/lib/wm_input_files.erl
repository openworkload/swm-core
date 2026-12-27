-module(wm_input_files).

%% Confine #SWM input-files (and stdin paths) to the job owner home.
%% The daemon runs as root, so the source path must stay inside that home
%% and the owner must be able to read the resolved file.

-export([confine_for_user/2, confine_job/1]).

-include("wm_entity.hrl").
-include_lib("kernel/include/file.hrl").

-define(MAX_SYMLINK_DEPTH, 40).

%% @doc Resolve Paths for Username and require each one under that user home.
-spec confine_for_user([string()], string()) -> {ok, [string()]} | {error, term()}.
confine_for_user([], Username) when is_list(Username) ->
    {ok, []};
confine_for_user(Paths, Username) when is_list(Paths), is_list(Username) ->
    case wm_posix_utils:get_user_home(Username) of
        {ok, Home} ->
            confine_paths(Paths, Username, Home, []);
        {error, Reason} ->
            {error, {no_home, Reason}}
    end;
confine_for_user(_, _) ->
    {error, badarg}.

%% @doc Confine the job input-files and stdin path for the job owner.
-spec confine_job(#job{}) -> {ok, #job{}} | {error, term()}.
confine_job(Job) ->
    case wm_utils:get_job_user(Job) of
        {ok, User} ->
            Username = wm_entity:get(name, User),
            InputFiles = wm_entity:get(input_files, Job),
            StdIn = wm_entity:get(job_stdin, Job),
            case confine_for_user(InputFiles, Username) of
                {ok, ConfinedInputs} ->
                    case confine_stdin(StdIn, Username) of
                        {ok, ConfinedStdIn} ->
                            Job1 = wm_entity:set({input_files, ConfinedInputs}, Job),
                            {ok, wm_entity:set({job_stdin, ConfinedStdIn}, Job1)};
                        {error, Reason} ->
                            {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, not_found} ->
            {error, user_not_found}
    end.

%% ============================================================================
%% Internal
%% ============================================================================

-spec confine_stdin(string(), string()) -> {ok, string()} | {error, term()}.
confine_stdin([], _Username) ->
    {ok, []};
confine_stdin(Path, Username) ->
    case confine_for_user([Path], Username) of
        {ok, [Confined]} ->
            {ok, Confined};
        {error, Reason} ->
            {error, Reason}
    end.

-spec confine_paths([string()], string(), string(), [string()]) -> {ok, [string()]} | {error, term()}.
confine_paths([], _Username, _Home, Acc) ->
    {ok, lists:reverse(Acc)};
confine_paths([Path | Rest], Username, Home, Acc) ->
    case confine_one(Path, Username, Home) of
        {ok, Confined} ->
            confine_paths(Rest, Username, Home, [Confined | Acc]);
        {error, Reason} ->
            {error, {Path, Reason}}
    end.

-spec confine_one(string(), string(), string()) -> {ok, string()} | {error, term()}.
confine_one(Path, Username, Home) when is_list(Path), Path =/= "" ->
    case lists:member("..", filename:split(Path)) of
        true ->
            {error, parent_segment};
        false ->
            case expand_against_home(Path, Home) of
                {ok, Expanded} ->
                    case canonicalize(Expanded) of
                        {ok, Canonical} ->
                            case under_home(Canonical, Home) of
                                true ->
                                    check_readable_regular(Canonical, Username);
                                false ->
                                    {error, outside_home}
                            end;
                        {error, Reason} ->
                            {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end
    end;
confine_one(_, _, _) ->
    {error, bad_path}.

-spec expand_against_home(string(), string()) -> {ok, string()} | {error, bad_path}.
expand_against_home([$/ | _] = Path, _Home) ->
    {ok, Path};
expand_against_home([$~, $/ | Rest], Home) ->
    {ok, filename:join(Home, Rest)};
expand_against_home("~", Home) ->
    {ok, Home};
expand_against_home([$~ | _], _Home) ->
    {error, bad_path};
expand_against_home(Path, Home) ->
    {ok, filename:join(Home, Path)}.

-spec under_home(string(), string()) -> boolean().
under_home(Path, Home) ->
    AbsHome =
        case canonicalize_existing_prefix(Home) of
            {ok, CanonicalHome} ->
                CanonicalHome;
            _ ->
                filename:absname(Home)
        end,
    Path =:= AbsHome orelse lists:prefix(AbsHome ++ "/", Path).

-spec check_readable_regular(string(), string()) -> {ok, string()} | {error, term()}.
check_readable_regular(Path, Username) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular}} ->
            case user_can_read(Username, Path) of
                true ->
                    {ok, Path};
                false ->
                    {error, not_readable}
            end;
        {ok, _} ->
            {error, not_regular};
        {error, Reason} ->
            {error, Reason}
    end.

%% @doc True when Username can read Path under POSIX mode bits.
-spec user_can_read(string(), string()) -> boolean().
user_can_read(Username, Path) ->
    case {wm_posix_utils:get_system_uid_gid(Username), wm_posix_utils:supplementary_gids(Username),
          file:read_file_info(Path)}
    of
        {{ok, UidStr, _GidStr}, {ok, Gids}, {ok, #file_info{mode = Mode, uid = FileUid, gid = FileGid}}} ->
            Uid = list_to_integer(UidStr),
            if
                Uid =:= 0 ->
                    true;
                FileUid =:= Uid ->
                    Mode band 8#400 =/= 0;
                true ->
                    case lists:member(FileGid, Gids) of
                        true ->
                            Mode band 8#040 =/= 0;
                        false ->
                            Mode band 8#004 =/= 0
                    end
            end;
        _ ->
            false
    end.

-spec canonicalize(string()) -> {ok, string()} | {error, term()}.
canonicalize(Path) ->
    canonicalize_parts(filename:split(filename:absname(Path)), [], 0).

-spec canonicalize_existing_prefix(string()) -> {ok, string()} | {error, term()}.
canonicalize_existing_prefix(Path) ->
    canonicalize(Path).

-spec canonicalize_parts([string()], [string()], non_neg_integer()) -> {ok, string()} | {error, term()}.
canonicalize_parts(_Parts, _Acc, Depth) when Depth > ?MAX_SYMLINK_DEPTH ->
    {error, symlink_loop};
canonicalize_parts([], Acc, _Depth) ->
    {ok, join_parts(lists:reverse(Acc))};
canonicalize_parts([Part | Rest], Acc, Depth) ->
    Next = join_parts(lists:reverse([Part | Acc])),
    case file:read_link_info(Next) of
        {ok, #file_info{type = symlink}} ->
            case file:read_link(Next) of
                {ok, Target} ->
                    AbsTarget = absolute_target(Next, Target),
                    canonicalize_parts(filename:split(AbsTarget) ++ Rest, [], Depth + 1);
                {error, Reason} ->
                    {error, Reason}
            end;
        {ok, _} ->
            canonicalize_parts(Rest, [Part | Acc], Depth);
        {error, enoent} ->
            {error, enoent};
        {error, Reason} ->
            {error, Reason}
    end.

-spec absolute_target(string(), string()) -> string().
absolute_target(LinkPath, Target) ->
    case filename:pathtype(Target) of
        absolute ->
            Target;
        _ ->
            filename:join(filename:dirname(LinkPath), Target)
    end.

-spec join_parts([string()]) -> string().
join_parts([]) ->
    "/";
join_parts(Parts) ->
    filename:join(Parts).
