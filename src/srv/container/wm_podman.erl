%%% @doc Native Podman (libpod) job-container backend.
%%% Implements wm_container_runtime using unix-socket REST + crun.
-module(wm_podman).

-behaviour(wm_container_runtime).

-export([run_steps/0, communicate_steps/1, get_unregistered_images/0, get_unregistered_image/1, ensure_create_ready/1,
         create/5, start/2, attach/3, attach_ws/3, delete/2, send/3, create_exec/2, start_exec/4, stop_client/1,
         generate_create_json/3, finalize_cmd_args/6, finalize_cmd_args/7]).
-export([image_ref_ok/1, image_api_segment/1]).

-include("../../lib/wm_entity.hrl").
-include("../../lib/wm_log.hrl").

-define(GPU_CDI_MISSING_MSG, "GPU job requires NVIDIA CDI on the compute node, but CDI was not available").
%% RLIMIT_MEMLOCK soft+hard = infinity (uint64 max) for IB RDMA registration.
-define(RLIM_INFINITY, 18446744073709551615).

%% ============================================================================
%% wm_container_runtime
%% ============================================================================

-spec run_steps() -> [atom() | {atom(), term()}].
run_steps() ->
    %% Attach is deferred to communicate_steps/1 (after start) so Podman does not
    %% close stdin. Finalize exec runs after Porter has been fed (return_sent).
    [create, start, return_started].

-spec communicate_steps(binary()) -> [atom() | {atom(), term()}].
communicate_steps(Bin) when is_binary(Bin) ->
    [attach_ws, {send, Bin}, return_sent, create_exec, start_exec].

-spec get_unregistered_images() -> list().
get_unregistered_images() ->
    Http = start_client(self(), [], "list images"),
    Path = api("/images/json"),
    BodyBin = wm_podman_client:get(Path, [], Http),
    wm_podman_client:stop(Http),
    try wm_json:decode(BodyBin) of
        ImageMaps when is_list(ImageMaps) ->
            get_images_from_json(ImageMaps, []);
        _ ->
            []
    catch
        _:_ ->
            []
    end.

-spec get_unregistered_image(string()) -> term().
get_unregistered_image(ImageId) ->
    case image_ref_ok(ImageId) of
        false ->
            not_found;
        true ->
            get_unregistered_image_checked(ImageId)
    end.

get_unregistered_image_checked(ImageId) ->
    Http = start_client(self(), ImageId, "get image"),
    Path = api("/images/" ++ image_api_segment(ImageId) ++ "/json"),
    case wm_podman_client:get_status(Path, [], Http) of
        {404, _} ->
            not_found;
        {error, _} ->
            safe_client_stop(Http),
            not_found;
        {_Status, BodyBin} ->
            wm_podman_client:stop(Http),
            try wm_json:decode(BodyBin) of
                Map when is_map(Map) ->
                    case get_images_from_json([Map], []) of
                        [Image] ->
                            Image;
                        _ ->
                            not_found
                    end;
                _ ->
                    not_found
            catch
                _:_ ->
                    not_found
            end
    end.

-spec ensure_create_ready(#job{}) -> ok | {error, string()}.
ensure_create_ready(#job{request = Request} = Job) ->
    JobId = wm_entity:get(id, Job),
    case binary_to_list(get_container_image(Request)) of
        "" ->
            {error, "Container image not specified"};
        Image ->
            case ensure_runtime_ok() of
                {error, _} = E ->
                    E;
                ok ->
                    case ensure_gpu_cdi(Request) of
                        {error, _} = E2 ->
                            E2;
                        ok ->
                            case image_exists(Image) of
                                true ->
                                    ok;
                                false ->
                                    Msg = "Podman image not found: " ++ Image,
                                    ?LOG_ERROR("~s (job ~p)", [Msg, JobId]),
                                    {error, Msg}
                            end
                    end
            end
    end.

-spec create(#job{}, string(), map(), pid(), list()) -> {string(), pid()}.
create(Job, Porter, _Envs, Owner, Steps) ->
    ContID = container_id(Job),
    ?LOG_DEBUG("Podman create container ~p", [ContID]),
    Http = start_client(Owner, ContID, "create " ++ ContID),
    Body = generate_create_json(Job, Porter, ContID),
    Path = api("/containers/create"),
    Hdrs = [{<<"content-type">>, <<"application/json">>}],
    wm_podman_client:post(Path, Body, Hdrs, Http, Steps),
    {ContID, Http}.

-spec container_id(#job{}) -> string().
container_id(Job) ->
    case wm_entity:get(container, Job) of
        Name when is_list(Name), Name =/= [] ->
            Name;
        _ ->
            "swmjob-" ++ wm_entity:get(id, Job)
    end.

-spec start(#job{}, list()) -> ok.
start(Job, Steps) ->
    ContID = wm_entity:get(container, Job),
    Http = start_client(self(), ContID, "start " ++ ContID),
    Path = api("/containers/" ++ ContID ++ "/start"),
    wm_podman_client:post(Path, <<>>, [], Http, Steps),
    ok.

-spec attach(#job{}, pid(), list()) -> {string(), pid()}.
attach(Job, Owner, Steps) ->
    ContID = wm_entity:get(container, Job),
    Http = start_client(Owner, ContID, "attach " ++ ContID),
    %% stdout/stderr only; Porter stdin is attached later via attach_ws after start.
    %% Container create sets stdin=>true so PID 1 blocks instead of seeing EOF.
    Params = "?logs=true&stream=true&stderr=true&stdout=true&stdin=false",
    Path = api("/containers/" ++ ContID ++ "/attach" ++ Params),
    Hdrs =
        [{<<"Content-Type">>, <<"application/vnd.docker.raw-stream">>},
         {<<"Upgrade">>, <<"tcp">>},
         {<<"Connection">>, <<"Upgrade">>}],
    wm_podman_client:post(Path, <<>>, Hdrs, Http, Steps),
    {ContID, Http}.

%% @doc Attach for Porter stdin (+ stdout/stderr for process status and logs).
-spec attach_ws(#job{}, pid(), list()) -> {string(), pid()}.
attach_ws(Job, Owner, Steps) ->
    ContID = wm_entity:get(container, Job),
    Http = start_client(Owner, ContID, "attach-stdin " ++ ContID),
    Params = "?logs=true&stream=true&stderr=true&stdout=true&stdin=true",
    Path = api("/containers/" ++ ContID ++ "/attach" ++ Params),
    Hdrs =
        [{<<"Content-Type">>, <<"application/vnd.docker.raw-stream">>},
         {<<"Upgrade">>, <<"tcp">>},
         {<<"Connection">>, <<"Upgrade">>}],
    wm_podman_client:attach_stdin(Path, Hdrs, Http, Steps),
    {ContID, Http}.

-spec send(pid(), binary(), list()) -> ok.
send(HttpProcPid, Data, Steps) when is_binary(Data) ->
    wm_podman_client:send(Data, HttpProcPid, Steps).

-spec create_exec(#job{}, list()) -> pid().
create_exec(Job, Steps) ->
    ContID = wm_entity:get(container, Job),
    Http = start_client(self(), ContID, "exec-create " ++ ContID),
    Path = api("/containers/" ++ ContID ++ "/exec"),
    Hdrs = [{<<"content-type">>, <<"application/json">>}],
    Body = generate_exec_create_json(Job),
    wm_podman_client:post(Path, Body, Hdrs, Http, Steps),
    Http.

-spec start_exec(#job{}, string(), pid(), list()) -> ok.
start_exec(_Job, ExecId, HttpProcPid, Steps) ->
    Path = api("/exec/" ++ ExecId ++ "/start"),
    Hdrs = [{<<"content-type">>, <<"application/json">>}],
    Body = wm_json:encode(#{<<"Detach">> => false, <<"Tty">> => false}),
    wm_podman_client:post(Path, Body, Hdrs, HttpProcPid, Steps),
    ok.

-spec delete(#job{}, pid()) -> ok.
delete(Job, Owner) ->
    ContID = wm_entity:get(container, Job),
    Http = start_client(Owner, ContID, "delete " ++ ContID),
    Path = api("/containers/" ++ ContID ++ "?force=true&v=true"),
    %% Best-effort delete; do not block cleanup on API errors.
    try
        wm_podman_client:delete(Path, [], Http, [])
    catch
        _:_ ->
            ok
    end,
    safe_client_stop(Http),
    ok.

-spec stop_client(pid() | undefined) -> ok.
stop_client(undefined) ->
    ok;
stop_client(Pid) when is_pid(Pid) ->
    safe_client_stop(Pid).

-spec safe_client_stop(pid()) -> ok.
safe_client_stop(Pid) when is_pid(Pid) ->
    try
        wm_podman_client:stop(Pid)
    catch
        _:_ ->
            ok
    end.

%% ============================================================================
%% Internals
%% ============================================================================

api(Path) ->
    wm_container_cfg:podman_api_prefix() ++ Path.

start_client(Owner, ReqID, Reason) ->
    Sock = wm_container_cfg:podman_sock(),
    {ok, Pid} = wm_podman_client:start_link(Sock, Owner, ReqID, Reason),
    Pid.

-spec ensure_runtime_ok() -> ok | {error, string()}.
ensure_runtime_ok() ->
    case wm_container_cfg:require_crun() of
        false ->
            ok;
        true ->
            case query_oci_runtime() of
                {ok, "crun"} ->
                    ok;
                {ok, Other} ->
                    {error,
                     lists:flatten(
                         io_lib:format("Podman OCI runtime is ~s; crun required (SWM_CONTAINER_REQUIRE_CRUN=1)",
                                       [Other]))};
                {error, Reason} ->
                    Sock = wm_container_cfg:podman_sock(),
                    {error,
                     lists:flatten(
                         io_lib:format("Podman API unreachable (~s): ~p (install/enable podman.socket + crun)",
                                       [Sock, Reason]))}
            end
    end.

-spec query_oci_runtime() -> {ok, string()} | {error, term()}.
query_oci_runtime() ->
    Http = start_client(self(), [], "podman info"),
    case wm_podman_client:get_status(api("/info"), [], Http) of
        {error, Reason} ->
            safe_client_stop(Http),
            {error, Reason};
        {404, _} ->
            safe_client_stop(Http),
            {error, not_found};
        {_St, Body} ->
            safe_client_stop(Http),
            case extract_runtime_name(Body) of
                "" ->
                    {error, unknown_runtime};
                Name ->
                    {ok, string:lowercase(Name)}
            end
    end.

extract_runtime_name(Body) when is_binary(Body) ->
    try wm_json:decode(Body) of
        #{<<"host">> := #{<<"ociRuntime">> := #{<<"name">> := N}}} when is_binary(N) ->
            binary_to_list(N);
        #{<<"host">> := #{<<"ociRuntime">> := #{<<"Name">> := N}}} when is_binary(N) ->
            binary_to_list(N);
        _ ->
            runtime_name_crun_fallback(Body)
    catch
        _:_ ->
            runtime_name_crun_fallback(Body)
    end.

runtime_name_crun_fallback(Body) when is_binary(Body) ->
    %% Fallback: substring search
    case binary:match(Body, <<"\"name\":\"crun\"">>) of
        nomatch ->
            case binary:match(Body, <<"crun">>) of
                nomatch ->
                    "";
                _ ->
                    "crun"
            end;
        _ ->
            "crun"
    end.

-spec ensure_gpu_cdi([#resource{}]) -> ok | {error, string()}.
ensure_gpu_cdi(Request) ->
    case get_gpus(Request) of
        <<"0">> ->
            ok;
        _ ->
            case wm_container_cfg:cdi_available() of
                true ->
                    ok;
                false ->
                    ?LOG_ERROR("~s", [?GPU_CDI_MISSING_MSG]),
                    {error, ?GPU_CDI_MISSING_MSG}
            end
    end.

image_exists(Image) ->
    case image_ref_ok(Image) of
        false ->
            false;
        true ->
            image_exists_checked(Image)
    end.

image_exists_checked(Image) ->
    Http = start_client(self(), Image, "image exists"),
    Path = api("/images/" ++ image_api_segment(Image) ++ "/exists"),
    case wm_podman_client:get_status(Path, [], Http) of
        {404, _} ->
            false;
        {error, _} ->
            safe_client_stop(Http),
            %% Fallback inspect
            image_inspect_ok(Image);
        {Status, _} when Status >= 200, Status < 300 ->
            safe_client_stop(Http),
            true;
        {204, _} ->
            true;
        _ ->
            safe_client_stop(Http),
            image_inspect_ok(Image)
    end.

image_inspect_ok(Image) ->
    Http = start_client(self(), Image, "image inspect"),
    Path = api("/images/" ++ image_api_segment(Image) ++ "/json"),
    case wm_podman_client:get_status(Path, [], Http) of
        {404, _} ->
            false;
        {error, _} ->
            safe_client_stop(Http),
            false;
        {Status, Data} when is_binary(Data), Data =/= <<>>, Status >= 200, Status < 300 ->
            safe_client_stop(Http),
            true;
        _ ->
            safe_client_stop(Http),
            false
    end.

%% @doc Build libpod Create JSON (exported for tests / CI assertions).
-spec generate_create_json(#job{}, string(), string()) -> binary().
generate_create_json(#job{request = Request} = Job, Porter, ContID) ->
    Image = get_container_image(Request),
    Cmd = [list_to_binary(wm_utils:unroll_symlink(Porter)), <<"-d">>],
    Mounts = job_mounts(Job, Porter),
    Term =
        #{<<"name">> => list_to_binary(ContID),
          <<"image">> => Image,
          <<"command">> => Cmd,
          <<"entrypoint">> => entrypoint_or_empty(),
          %% Keep stdin open until Porter input is written (attach alone is not enough).
          <<"stdin">> => true,
          %% Multi-node MPI needs host netns. Single-node jobs use a private netns.
          <<"netns">> => #{<<"nsmode">> => job_netns_mode(Job)},
          <<"mounts">> => Mounts,
          <<"work_dir">> => <<"/tmp">>,
          <<"env">> => job_create_env(Job),
          <<"remove">> => true},
    Term1 = maps:merge(Term, resource_limits(Job)),
    Term2 = apply_gpu_cdi(Term1, Request),
    Term3 = apply_ib_create_fields(Term2),
    wm_json:encode(Term3).

-spec apply_gpu_cdi(map(), [#resource{}]) -> map().
apply_gpu_cdi(Term, Request) ->
    case get_gpus(Request) of
        <<"0">> ->
            Term;
        _ ->
            add_cdi_devices(Term, [<<"nvidia.com/gpu=all">>])
    end.

%% @doc When host supports IB/RDMA: CDI and/or /dev/infiniband devices, IPC_LOCK, memlock unlimited.
-spec apply_ib_create_fields(map()) -> map().
apply_ib_create_fields(Term) ->
    case wm_container_cfg:ib_host_supported() of
        false ->
            Term;
        true ->
            Term1 = add_cdi_devices(Term, wm_container_cfg:rdma_cdi_names()),
            Term2 = add_ib_devices_fallback(Term1),
            Term3 = Term2#{<<"cap_add">> => [<<"IPC_LOCK">>]},
            merge_memlock_rlimit(Term3)
    end.

-spec add_cdi_devices(map(), [binary()]) -> map().
add_cdi_devices(Term, []) ->
    Term;
add_cdi_devices(Term, Names) ->
    Existing =
        case maps:get(<<"cdi_devices">>, Term, []) of
            List when is_list(List) ->
                List;
            _ ->
                []
        end,
    ExistingNames = [maps:get(<<"Name">>, D, <<>>) || D <- Existing, is_map(D)],
    New = [#{<<"Name">> => N} || N <- Names, not lists:member(N, ExistingNames)],
    Term#{<<"cdi_devices">> => Existing ++ New}.

%% Prefer RDMA CDI; if none, expose host /dev/infiniband nodes via devices.
-spec add_ib_devices_fallback(map()) -> map().
add_ib_devices_fallback(Term) ->
    case wm_container_cfg:rdma_cdi_names() of
        [_ | _] ->
            Term;
        [] ->
            case wm_container_cfg:ib_host_devices() of
                [] ->
                    Term;
                Paths ->
                    Devs = [#{<<"path">> => list_to_binary(P)} || P <- Paths],
                    Term#{<<"devices">> => Devs}
            end
    end.

%% Prefer host RLIMIT_MEMLOCK (rootless cannot raise above it). Libpod create
%% field is `r_limits` with type `MEMLOCK` (not `rlimits` / `RLIMIT_MEMLOCK`).
-spec merge_memlock_rlimit(map()) -> map().
merge_memlock_rlimit(Term) ->
    {Soft, Hard} = memlock_limit_bytes(),
    Memlock =
        #{<<"type">> => <<"MEMLOCK">>,
          <<"hard">> => Hard,
          <<"soft">> => Soft},
    Old = maps:get(<<"r_limits">>, Term, []),
    Term#{<<"r_limits">> => [Memlock | Old]}.

%% Soft/hard from /proc/self/limits; "unlimited" -> uint64 max for the API.
-spec memlock_limit_bytes() -> {non_neg_integer(), non_neg_integer()}.
memlock_limit_bytes() ->
    case file:read_file("/proc/self/limits") of
        {ok, Bin} ->
            case parse_proc_memlock(binary_to_list(Bin)) of
                {Soft, Hard} ->
                    {Soft, Hard};
                undefined ->
                    {?RLIM_INFINITY, ?RLIM_INFINITY}
            end;
        _ ->
            {?RLIM_INFINITY, ?RLIM_INFINITY}
    end.

-spec parse_proc_memlock(string()) -> {non_neg_integer(), non_neg_integer()} | undefined.
parse_proc_memlock(Text) ->
    case re:run(Text, "Max locked memory\\s+(\\S+)\\s+(\\S+)", [{capture, all_but_first, list}]) of
        {match, [SoftS, HardS]} ->
            {parse_limit_token(SoftS), parse_limit_token(HardS)};
        _ ->
            undefined
    end.

-spec parse_limit_token(string()) -> non_neg_integer().
parse_limit_token("unlimited") ->
    ?RLIM_INFINITY;
parse_limit_token(S) ->
    case string:to_integer(S) of
        {N, _} when is_integer(N), N >= 0 ->
            N;
        _ ->
            ?RLIM_INFINITY
    end.

%% @doc SWM-owned cgroup budget: containers inherit CPU/memory limits.
-spec resource_limits(#job{}) -> map().
resource_limits(Job) ->
    Mem = memory_limit_bytes(Job),
    Cpu = cpu_quota(Job),
    Limits =
        case {Mem, Cpu} of
            {undefined, undefined} ->
                #{};
            {MemLim, undefined} ->
                #{<<"resource_limits">> => #{<<"memory">> => #{<<"limit">> => MemLim}}};
            {undefined, CpuQuota} ->
                #{<<"resource_limits">> => #{<<"cpu">> => #{<<"quota">> => CpuQuota, <<"period">> => 100000}}};
            {MemLim, CpuQuota} ->
                #{<<"resource_limits">> =>
                      #{<<"memory">> => #{<<"limit">> => MemLim},
                        <<"cpu">> => #{<<"quota">> => CpuQuota, <<"period">> => 100000}}}
        end,
    Limits.

-spec memory_limit_bytes(#job{}) -> non_neg_integer() | undefined.
memory_limit_bytes(Job) ->
    case os:getenv("SWM_CONTAINER_MEMORY_LIMIT") of
        false ->
            case request_prop_int(wm_entity:get(request, Job), "mem", "value") of
                undefined ->
                    undefined;
                N when N > 0 ->
                    %% Job request mem historically in MB.
                    N * 1024 * 1024;
                _ ->
                    undefined
            end;
        S ->
            try list_to_integer(S) of
                N when N > 0 ->
                    N;
                _ ->
                    undefined
            catch
                _:_ ->
                    undefined
            end
    end.

-spec cpu_quota(#job{}) -> non_neg_integer() | undefined.
cpu_quota(Job) ->
    case os:getenv("SWM_CONTAINER_CPU_QUOTA") of
        false ->
            case request_prop_int(wm_entity:get(request, Job), "cpus", "value") of
                undefined ->
                    undefined;
                N when N > 0 ->
                    %% 100000 period units per CPU.
                    N * 100000;
                _ ->
                    undefined
            end;
        S ->
            try list_to_integer(S) of
                N when N > 0 ->
                    N;
                _ ->
                    undefined
            catch
                _:_ ->
                    undefined
            end
    end.

-spec request_prop_int([#resource{}], string(), string()) -> integer() | undefined.
request_prop_int([], _, _) ->
    undefined;
request_prop_int([#resource{name = Name,
                            count = Count,
                            properties = Props}
                  | T],
                 Want,
                 PropKey) ->
    case Name =:= Want of
        true ->
            case proplists:get_value(list_to_atom(PropKey), Props) of
                V when is_integer(V), V > 0 ->
                    V;
                V when is_list(V) ->
                    try list_to_integer(V) of
                        N when N > 0 ->
                            N;
                        _ ->
                            fallback_count(Count, T, Want, PropKey)
                    catch
                        _:_ ->
                            fallback_count(Count, T, Want, PropKey)
                    end;
                _ ->
                    fallback_count(Count, T, Want, PropKey)
            end;
        false ->
            request_prop_int(T, Want, PropKey)
    end.

fallback_count(Count, _T, _Want, _PropKey) when is_integer(Count), Count > 0 ->
    Count;
fallback_count(_, T, Want, PropKey) ->
    request_prop_int(T, Want, PropKey).

-spec job_create_env(#job{}) -> map().
job_create_env(Job) ->
    Base = #{<<"SWM_CONTAINER_RUNTIME">> => <<"podman">>},
    %% Bind PMIx socket path hint when present in job env (host networking).
    lists:foldl(fun({K, V}, Acc) ->
                   case is_list(K) andalso (lists:prefix("PMIX_", K) orelse lists:prefix("SWM_PMIX_", K)) of
                       true ->
                           Acc#{list_to_binary(K) => list_to_binary(V)};
                       false ->
                           Acc
                   end
                end,
                Base,
                wm_entity:get(env, Job)).

entrypoint_or_empty() ->
    case wm_container_cfg:entrypoint() of
        undefined ->
            [];
        Parts ->
            Parts
    end.

%% @doc Host netns for multi-node jobs; private netns otherwise.
-spec job_netns_mode(#job{}) -> binary().
job_netns_mode(Job) ->
    case multi_node_job(Job) of
        true ->
            <<"host">>;
        false ->
            <<"private">>
    end.

-spec multi_node_job(#job{}) -> boolean().
multi_node_job(Job) ->
    Allocated = length(wm_entity:get(nodes, Job)),
    Requested = wm_utils:get_requested_nodes_number(Job),
    Allocated > 1 orelse Requested > 1.

%% Bind the owner home, job spool, and runtime paths. Hide cluster secrets.
-spec job_mounts(#job{}, string()) -> [map()].
job_mounts(Job, Porter) ->
    HomeMounts = owner_home_mounts(Job),
    Tmp = [bind_mount("/tmp", "/tmp", rw)],
    Opt = opt_mount_ro_if_present(),
    Spool = spool_dir(),
    JobDir = job_spool_dir(Job, Spool),
    JobMounts = job_dir_mount(JobDir),
    Mask = secure_mask_mounts(Spool, HomeMounts ++ Tmp ++ Opt ++ JobMounts),
    Runtime = runtime_path_mounts([Porter, wm_container_cfg:finalize_script()],
                                  HomeMounts ++ Tmp ++ Opt ++ JobMounts),
    HomeMounts ++ Tmp ++ Opt ++ Mask ++ JobMounts ++ Runtime ++ wm_container_cfg:extra_binds().

-spec owner_home_mounts(#job{}) -> [map()].
owner_home_mounts(Job) ->
    case job_owner_home(Job) of
        {ok, Home} ->
            [bind_mount(Home, Home, rw)];
        error ->
            workdir_mounts(Job)
    end.

-spec job_owner_home(#job{}) -> {ok, string()} | error.
job_owner_home(Job) ->
    case whereis(wm_conf) of
        undefined ->
            error;
        _Pid ->
            try wm_utils:get_job_user(Job) of
                {ok, User} ->
                    case wm_posix_utils:get_user_home(wm_entity:get(name, User)) of
                        {ok, Home} ->
                            {ok, Home};
                        {error, _} ->
                            error
                    end;
                {error, _} ->
                    error
            catch
                _:_ ->
                    error
            end
    end.

-spec workdir_mounts(#job{}) -> [map()].
workdir_mounts(Job) ->
    WorkDir = wm_entity:get(workdir, Job),
    case is_list(WorkDir) andalso WorkDir =/= [] andalso filelib:is_dir(WorkDir) of
        true ->
            [bind_mount(WorkDir, WorkDir, rw)];
        false ->
            []
    end.

-spec opt_mount_ro_if_present() -> [map()].
opt_mount_ro_if_present() ->
    case filelib:is_dir("/opt") of
        true ->
            [bind_mount("/opt", "/opt", ro)];
        false ->
            []
    end.

-spec spool_dir() -> string().
spool_dir() ->
    case os:getenv("SWM_SPOOL") of
        Spool when is_list(Spool), Spool =/= "" ->
            string:trim(Spool, trailing, "/");
        _ ->
            case os:getenv("SWM_ROOT") of
                Root when is_list(Root), Root =/= "" ->
                    filename:join(string:trim(Root, trailing, "/"), "spool");
                _ ->
                    ""
            end
    end.

-spec job_spool_dir(#job{}, string()) -> string().
job_spool_dir(_Job, []) ->
    [];
job_spool_dir(Job, Spool) ->
    JobId = wm_entity:get(id, Job),
    case is_list(JobId) andalso JobId =/= [] of
        true ->
            filename:join([Spool, "job", JobId]);
        false ->
            []
    end.

-spec job_dir_mount(string()) -> [map()].
job_dir_mount([]) ->
    [];
job_dir_mount(JobDir) ->
    _ = filelib:ensure_dir(filename:join(JobDir, "x")),
    case filelib:is_dir(JobDir) of
        true ->
            [bind_mount(JobDir, JobDir, rw)];
        false ->
            []
    end.

%% Overlay an empty directory on spool/secure so keys stay hidden.
-spec secure_mask_mounts(string(), [map()]) -> [map()].
secure_mask_mounts([], _Existing) ->
    [];
secure_mask_mounts(Spool, Existing) ->
    Secure = filename:join(Spool, "secure"),
    case filelib:is_dir(Secure) andalso path_covered(Secure, Existing) of
        false ->
            [];
        true ->
            Mask = filename:join(Spool, "container-secure-mask"),
            ok = ensure_empty_dir(Mask),
            [bind_mount(Mask, Secure, ro)]
    end.

-spec ensure_empty_dir(string()) -> ok.
ensure_empty_dir(Dir) ->
    _ = filelib:ensure_dir(filename:join(Dir, "x")),
    case file:make_dir(Dir) of
        ok ->
            ok;
        {error, eexist} ->
            ok;
        {error, _} ->
            ok
    end.

-spec runtime_path_mounts([string()], [map()]) -> [map()].
runtime_path_mounts(Paths, Existing) ->
    lists:foldl(fun(Path, Acc) -> Acc ++ runtime_path_mount(Path, Existing ++ Acc) end, [], Paths).

-spec runtime_path_mount(string(), [map()]) -> [map()].
runtime_path_mount(Path, Existing) when is_list(Path), Path =/= [] ->
    Abs = filename:absname(Path),
    Dir =
        case filelib:is_dir(Abs) of
            true ->
                Abs;
            false ->
                filename:dirname(Abs)
        end,
    case filelib:is_dir(Dir) andalso not path_covered(Dir, Existing) of
        true ->
            [bind_mount(Dir, Dir, ro)];
        false ->
            []
    end;
runtime_path_mount(_, _) ->
    [].

-spec path_covered(string(), [map()]) -> boolean().
path_covered(Path, Mounts) ->
    lists:any(fun(M) ->
                 Dest = binary_to_list(maps:get(<<"destination">>, M)),
                 Path =:= Dest orelse lists:prefix(Dest ++ "/", Path)
              end,
              Mounts).

-spec bind_mount(string(), string(), rw | ro) -> map().
bind_mount(Src, Dst, Mode) ->
    Opts =
        case Mode of
            ro ->
                [<<"rbind">>, <<"ro">>];
            rw ->
                [<<"rbind">>, <<"rw">>]
        end,
    #{<<"destination">> => list_to_binary(Dst),
      <<"type">> => <<"bind">>,
      <<"source">> => list_to_binary(Src),
      <<"options">> => Opts}.

generate_exec_create_json(Job) ->
    Cmd = get_finalize_cmd(Job),
    wm_json:encode(#{<<"Cmd">> => Cmd,
                     <<"AttachStdout">> => true,
                     <<"AttachStderr">> => true,
                     <<"Privileged">> => false,
                     <<"User">> => <<"root">>}).

get_finalize_cmd(#job{workdir = WorkDir} = Job) ->
    case wm_utils:get_job_user(Job) of
        {error, not_found} ->
            [<<"/bin/sh">>, <<"-c">>, <<"echo no-user; exit 1">>];
        {ok, User} ->
            Username = wm_entity:get(name, User),
            FinScript = wm_container_cfg:finalize_script(),
            HostIP =
                case inet:gethostname() of
                    {ok, H} ->
                        H;
                    _ ->
                        "127.0.0.1"
                end,
            {UID, GID} =
                case wm_posix_utils:get_system_uid_gid(Username) of
                    {ok, FoundUID, FoundGID} ->
                        {FoundUID, FoundGID};
                    {error, not_found} ->
                        {"1000", "1000"}
                end,
            LogDir = job_log_dir(Job),
            case finalize_cmd_args(FinScript, Username, UID, GID, HostIP, WorkDir, LogDir) of
                {ok, Cmd} ->
                    Cmd;
                {error, Reason} ->
                    ?LOG_ERROR("Refuse finalize Cmd for unsafe workdir ~p: ~p", [WorkDir, Reason]),
                    [<<"/bin/sh">>, <<"-c">>, <<"echo bad-workdir; exit 1">>]
            end
    end.

%% @doc Build finalize Podman Cmd as an argv list (no /bin/sh -c).
-spec finalize_cmd_args(string(), string(), string(), string(), string(), string()) ->
                           {ok, [binary()]} | {error, term()}.
finalize_cmd_args(FinScript, Username, UID, GID, HostIP, WorkDir) ->
    finalize_cmd_args(FinScript, Username, UID, GID, HostIP, WorkDir, []).

-spec finalize_cmd_args(string(), string(), string(), string(), string(), string(), string()) ->
                           {ok, [binary()]} | {error, term()}.
finalize_cmd_args(FinScript, Username, UID, GID, HostIP, WorkDir, LogDir) ->
    case wm_workdir:validate_workdir(WorkDir) of
        {error, _} = Error ->
            Error;
        ok ->
            case LogDir =:= [] orelse wm_workdir:validate_workdir(LogDir) =:= ok of
                false ->
                    {error, unsafe_logdir};
                true ->
                    Parts0 = [FinScript, Username, UID, GID, HostIP, WorkDir],
                    Parts1 =
                        case LogDir of
                            [] ->
                                Parts0;
                            _ ->
                                Parts0 ++ [LogDir]
                        end,
                    {ok, [list_to_binary(P) || P <- Parts1]}
            end
    end.

%% Parent directory of absolute job_stdout (defaults under $SWM_SPOOL/job/<id>).
-spec job_log_dir(#job{}) -> string().
job_log_dir(Job) ->
    Out = wm_entity:get(job_stdout, Job),
    case filename:pathtype(Out) of
        absolute ->
            filename:dirname(Out);
        _ ->
            []
    end.

get_gpus([]) ->
    <<"0">>;
get_gpus([#resource{name = "gpus", count = Count} | _]) ->
    integer_to_binary(Count);
get_gpus([_ | T]) ->
    get_gpus(T).

get_container_image([]) ->
    <<"">>;
get_container_image([#resource{name = "container-image", properties = Properties} | T]) ->
    case proplists:get_value(value, Properties) of
        Value when is_list(Value) ->
            list_to_binary(Value);
        _ ->
            get_container_image(T)
    end;
get_container_image([_ | T]) ->
    get_container_image(T).

%% Image references used in libpod URL paths. Reject query, fragment, and parent segments.
-spec image_ref_ok(term()) -> boolean().
image_ref_ok(Image) when is_list(Image), Image =/= "", length(Image) =< 255 ->
    case string:find(Image, "..") of
        nomatch ->
            re:run(Image,
                   "^[A-Za-z0-9][A-Za-z0-9._/:-]*(@sha256:[A-Fa-f0-9]{64})?$",
                   [{capture, none}])
                =:= match
                andalso string:find(Image, "//") =:= nomatch;
        _ ->
            false
    end;
image_ref_ok(_) ->
    false.

%% Percent-encode one libpod path segment. Slash stays so registry/name paths still resolve.
-spec image_api_segment(string()) -> string().
image_api_segment(Image) ->
    case image_ref_ok(Image) of
        true ->
            lists:flatten([encode_image_byte(C) || C <- Image]);
        false ->
            erlang:error({invalid_container_image, Image})
    end.

-spec encode_image_byte(char()) -> string().
encode_image_byte(C)
    when C >= $A, C =< $Z;
         C >= $a, C =< $z;
         C >= $0, C =< $9;
         C =:= $-;
         C =:= $_;
         C =:= $.;
         C =:= $/;
         C =:= $:;
         C =:= $@ ->
    [C];
encode_image_byte(C) ->
    lists:flatten(io_lib:format("%~2.16.0B", [C])).

get_images_from_json([], Images) ->
    Images;
get_images_from_json([ImageParams | T], Images) when is_map(ImageParams) ->
    EmptyImage = wm_entity:set([kind, container], wm_entity:new(<<"image">>)),
    case fill_image_from_params(maps:to_list(ImageParams), EmptyImage) of
        ignore ->
            get_images_from_json(T, Images);
        NewImage ->
            get_images_from_json(T, [NewImage | Images])
    end;
get_images_from_json([_ | T], Images) ->
    get_images_from_json(T, Images).

fill_image_from_params([], Image) ->
    Image;
fill_image_from_params([{B, _} | T], Image) when not is_binary(B) ->
    fill_image_from_params(T, Image);
fill_image_from_params([{<<"Id">>, Value} | T], Image) ->
    List1 = binary_to_list(Value),
    List2 = lists:subtract(List1, "sha256:"),
    fill_image_from_params(T, wm_entity:set({id, List2}, Image));
fill_image_from_params([{<<"Size">>, Value} | T], Image) ->
    fill_image_from_params(T, wm_entity:set({size, Value}, Image));
fill_image_from_params([{<<"RepoTags">>, Value} | T], Image) when is_list(Value) ->
    fill_image_tags([binary_to_list(B) || B <- Value], Image, T);
fill_image_from_params([{<<"Names">>, Value} | T], Image) when is_list(Value) ->
    fill_image_tags([binary_to_list(B) || B <- Value], Image, T);
fill_image_from_params([_ | T], Image) ->
    fill_image_from_params(T, Image).

fill_image_tags(Tags, Image, T) ->
    Image2 = wm_entity:set({tags, Tags}, Image),
    case Tags of
        [] ->
            ignore;
        ["<none>:<none>" | _] ->
            ignore;
        [Name | _] ->
            fill_image_from_params(T, wm_entity:set({name, Name}, Image2))
    end.
