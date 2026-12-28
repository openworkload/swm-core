-module(wm_utils).

-export([module_exists/1, messages_in_queue/1, format/2, trail_newline/1, get_unique_id/1, get_env/1, join_atoms/2,
         uuid/1, wake_up_after/2, nodes_to_names/1, node_to_fullname/1, protected_call/2, protected_call/3,
         get_my_vnode_name/4, get_parent_from_conf/1, get_hostname/1, get_module_dir/1, ensure_loaded/1,
         unroll_symlink/1, get_my_hostname/0, get_my_fqdn/0, get_short_name/1, get_address/1, get_job_user/1,
         is_module_loaded/1, encode_to_binary/1, decode_from_binary/1, decode_from_binary/2, get_calling_module_name/0,
         map_to_list/1, terminate_msg/2, match_floats/3, read_file/2, read_stdin/0, is_manager/1, has_role/2,
         get_behaviour/1, cast/2, await/3, await/2]).
-export([do/2, itr/2]).
-export([named_substitution/2]).
-export([priv/0, priv/1]).
-export([to_float/1, to_string/1, to_binary/1, to_integer/1]).
-export([localtime/0, now_iso8601/1, timestamp/0, timestamp/1]).
-export([get_partition_manager_name/1, get_cloud_node_name/2, get_requested_nodes_number/1, order_node_ids_main_first/1,
         select_main_node/1]).
-export([get_cert_partial_chain_fun/1, get_node_cert_paths/1]).
-export([update_map/3]).
-export([find_property_in_resource/3]).
-export([get_division_manager/3]).
-export([is_cloud_node/1]).
-export([is_local_submission_address/1, is_allowed_submission_address/2]).
-export([vnet_listen_ip/0]).

-include("wm_entity.hrl").
-include("wm_log.hrl").

-define(CALL_TIMEOUT, 10000).
-define(IO_READ_BLOCK_SIZE, 16384).
%% Default ETF decode cap (16 MiB). Override per call with {max_bytes, N}.
-define(DEFAULT_ETF_MAX_BYTES, 16777216).

-spec messages_in_queue(atom()) -> [term()].
messages_in_queue(Module) ->
    {messages, Messages} = erlang:process_info(whereis(Module), messages),
    Messages.

-spec get_env(string()) -> string() | undefined.
get_env(Name) ->
    os:getenv(Name, undefined).

-spec module_exists(string()) -> true | false.
module_exists(Module) ->
    case is_atom(Module) of
        true ->
            try Module:module_info() of
                _InfoList ->
                    true
            catch
                _:_ ->
                    false
            end;
        false ->
            false
    end.

-spec format(string(), [term()]) -> string().
format(Format, MsgParts) when is_list(MsgParts) ->
    io_lib:format(Format, MsgParts);
%io_lib_pretty:print(X, [{depth, -1},{line_length, 1000000}]); % print erlang term in ope line
format(Format, MsgPart) ->
    format(Format, [MsgPart]).

-spec trail_newline(string()) -> string().
trail_newline(S) ->
    case lists:reverse(S) of
        [$\n | Rest] ->
            lists:reverse(Rest);
        _ ->
            S
    end.

-spec get_unique_id(integer()) -> string().
get_unique_id(Len) ->
    ABC = "abcdifghijklmnopqrstuvwxwzABCDIFGHIJKLMNOPQRS"
          "TUVWXYZ1234567890",
    get_random_string(Len, ABC).

-spec get_random_string(integer(), string()) -> string().
get_random_string(Length, AllowedChars) ->
    lists:foldl(fun(_, Acc) ->
                   [lists:nth(
                        rand:uniform(length(AllowedChars)), AllowedChars)]
                   ++ Acc
                end,
                [],
                lists:seq(1, Length)).

-spec join_atoms([atom()], string()) -> string().
join_atoms(Xs, Sep) when is_list(Xs) ->
    List1 = [io_lib:format("~p", [X]) || X <- Xs],
    List2 = io_lib:format("~s", [string:join(List1, Sep)]),
    lists:flatten(List2).

-spec uuid(atom()) -> nonempty_string().
uuid(v4) ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    X = io_lib:format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
                      [A, B, C band 16#0fff, D band 16#3fff bor 16#8000, E]),
    lists:flatten(X).

-spec wake_up_after(pos_integer(), any()) -> reference().
wake_up_after(MilliSeconds, WakeUpMessage) ->
    case wm_utils:get_calling_module_name() of
        noproc ->
            ?LOG_DEBUG("Wake me after ~p with message: ~p", [MilliSeconds, WakeUpMessage]);
        Mod ->
            ?LOG_DEBUG("Wake ~p after ~p with message: ~p", [Mod, MilliSeconds, WakeUpMessage])
    end,
    S = case MilliSeconds of
            X when X < 0 ->
                0;
            _ ->
                MilliSeconds
        end,
    erlang:send_after(S, self(), WakeUpMessage).

-spec nodes_to_names([#node{}]) -> [string()].
nodes_to_names(NodeRecords) ->
    do_nodes_to_names(NodeRecords, []).

-spec do_nodes_to_names([#node{}], [string()]) -> [string()].
do_nodes_to_names([], Names) ->
    Names;
do_nodes_to_names([Node | T], Names) ->
    Name = node_to_fullname(Node),
    do_nodes_to_names(T, [Name | Names]).

-spec node_to_fullname(#node{} | tuple()) -> atom().
node_to_fullname({_}) ->
    none;
node_to_fullname({_, _}) ->
    none;
node_to_fullname(Node) ->
    NameStr = wm_entity:get(name, Node),
    case wm_entity:get(host, Node) of
        null ->
            null;
        HostStr ->
            FullNameStr = NameStr ++ "@" ++ HostStr,
            list_to_atom(FullNameStr)
    end.

-spec protected_call(atom() | pid(), term(), term()) -> term().
protected_call(Mod, Msg, Default) ->
    case protected_call(Mod, Msg) of
        {error, _} ->
            Default;
        X ->
            X
    end.

-spec protected_call(atom() | pid(), term()) -> term() | {error, any()}.
protected_call(Mod, Msg) ->
    Ms = wm_conf:g(srv_local_call_timeout, {?CALL_TIMEOUT, integer}),
    try
        gen_server:call(Mod, Msg, Ms)
    catch
        exit:E ->
            ?LOG_ERROR("Protected call to ~p failed: ~p", [Mod, E]),
            {error, E}
    end.

-spec get_short_name(atom() | string() | {atom(), integer()}) -> {string(), integer()}.
get_short_name({Node, Port}) when is_atom(Node) ->
    {get_short_name(Node), Port};
get_short_name(Node) when is_atom(Node) ->
    get_short_name(atom_to_list(Node));
get_short_name(Node) when is_list(Node) ->
    case lists:any(fun ($@) ->
                           true;
                       (_) ->
                           false
                   end,
                   Node)
    of
        true ->
            [ShortName, _] = string:tokens(Node, "@"),
            ShortName;
        false ->
            Node
    end;
get_short_name(Node) ->
    Node.

-spec get_my_vnode_name(long | short, string | atom, undefined | string(), string()) ->
                           {error, unknown} | {ok, string()}.
get_my_vnode_name(Type1, Type2, NodeName, Host) ->
    case NodeName of
        undefined ->
            {error, unknown};
        VNode ->
            Name =
                case Type1 of
                    long ->
                        Long = VNode ++ "@" ++ Host,
                        case Type2 of
                            string ->
                                Long;
                            atom ->
                                list_to_atom(Long)
                        end;
                    short ->
                        Short = VNode,
                        case Type2 of
                            string ->
                                Short;
                            atom ->
                                list_to_atom(Short)
                        end
                end,
            {ok, Name}
    end.

-spec get_parent_from_conf({string(), string()}) -> not_found | {string(), integer()}.
get_parent_from_conf({NodeName, Host}) ->
    case get_my_vnode_name(short, string, NodeName, Host) of
        {ok, VNode} ->
            case wm_conf:select_node(VNode) of
                {error, need_maint} ->
                    ?LOG_DEBUG("Could not select node from db: ~p", [VNode]),
                    not_found;
                {ok, Node} ->
                    get_parent_from_conf(Node)
            end;
        {error, E2} ->
            ?LOG_ERROR("Could not get my short node name: ~p", [E2]),
            not_found
    end;
get_parent_from_conf(Node) ->
    ParentShortName = wm_entity:get(parent, Node),
    case wm_conf:select_node(ParentShortName) of
        {error, _} ->
            not_found;
        {ok, ParentRec} ->
            wm_conf:get_relative_address(ParentRec, Node)
    end.

-spec get_module_dir(atom()) -> string().
get_module_dir(Mod) ->
    filename:dirname(
        code:which(Mod)).

-spec ensure_loaded(atom()) -> ok.
ensure_loaded(Module) ->
    case code:get_mode() of
        embedded ->
            case code:is_loaded(Module) of
                false ->
                    case code:load_file(Module) of
                        {module, Module} ->
                            ?LOG_DEBUG("Module file ~p has been loaded", [Module]);
                        {error, Error} ->
                            ?LOG_ERROR("Could not load ~p: ~p", [Module, Error])
                    end;
                {file, _} ->
                    ok
            end;
        interactive ->
            ok
    end.

-spec unroll_symlink(string()) -> string().
unroll_symlink(Path) ->
    case file:read_link(Path) of
        {ok, Filename} ->
            Filename;
        _ ->
            Path
    end.

-spec get_my_hostname() -> string().
get_my_hostname() ->
    {ok, Host} = inet:gethostname(),
    Host.

-spec get_my_fqdn() -> string().
get_my_fqdn() ->
    net_adm:localhost().

-spec get_hostname(atom() | string()) -> string().
get_hostname(NameAtom) when is_atom(NameAtom) ->
    get_hostname(atom_to_list(NameAtom));
get_hostname(Name) when is_list(Name) ->
    case lists:any(fun ($@) ->
                           true;
                       (_) ->
                           false
                   end,
                   Name)
    of
        true ->
            [_, Hostname] = string:tokens(Name, "@"),
            Hostname;
        false ->
            Name
    end.

-spec get_address({atom, term()} | not_found | {string(), integer()} | string() | #node{}) -> {string(), integer()}.
get_address({error, _}) ->
    not_found;
get_address(not_found) ->
    not_found;
get_address({node, ID}) ->
    [Node] = wm_db:get_one(node, id, ID),
    get_address(Node);
get_address({Type, ID}) when Type =:= grid; Type =:= cluster; Type =:= partition ->
    [Entity] = wm_db:get_one(Type, id, ID),
    Node = wm_entity:get(manager, Entity),
    wm_utils:get_address(Node);
get_address({Host, Port}) when is_integer(Port) ->
    {Host, Port};
get_address(Node) when is_list(Node) ->
    wm_db:get_address(Node);
get_address(Node) when is_atom(Node) ->
    get_address(atom_to_list(Node));
get_address(Node) when is_tuple(Node) ->
    Host = wm_entity:get(host, Node),
    Port = wm_entity:get(api_port, Node),
    {Host, Port}.

-spec is_module_loaded(atom()) -> true | false.
is_module_loaded(Module) ->
    lists:any(fun(X) -> X == Module end, erlang:loaded()).

-spec encode_to_binary(term()) -> binary().
encode_to_binary(Term) when is_binary(Term) ->
    Term;
encode_to_binary(Term) ->
    erlang:term_to_binary(Term).

%% @doc Decode ETF with [safe] and a size cap (default 16 MiB).
%% Raises error:badarg on unsafe/invalid ETF, or error:{etf_too_large, Size, Max}.
-spec decode_from_binary(binary()) -> term().
decode_from_binary(Binary) when is_binary(Binary) ->
    decode_from_binary(Binary, []).

%% @doc Decode ETF options: `used` (return {Term, Used}), `{max_bytes, N}`.
-spec decode_from_binary(binary(), [used | {max_bytes, pos_integer()}]) -> term() | {term(), non_neg_integer()}.
decode_from_binary(Binary, Opts) when is_binary(Binary), is_list(Opts) ->
    Max = proplists:get_value(max_bytes, Opts, ?DEFAULT_ETF_MAX_BYTES),
    Size = byte_size(Binary),
    case Size > Max of
        true ->
            error({etf_too_large, Size, Max});
        false ->
            SafeOpts =
                case proplists:get_bool(used, Opts) of
                    true ->
                        [safe, used];
                    false ->
                        [safe]
                end,
            erlang:binary_to_term(Binary, SafeOpts)
    end.

-spec get_calling_module_name() -> atom().
get_calling_module_name() ->
    Info = erlang:process_info(self()),
    try
        {registered_name, Mod} = lists:keyfind(registered_name, 1, Info),
        Mod
    catch
        _:_ ->
            ?LOG_ERROR("Could not get registered name for process ~p", [self()]),
            noproc
    end.

-spec map_to_list(map() | list()) -> list().
map_to_list(Map) when is_map(Map) ->
    [{X, map_to_list(Y)} || {X, Y} <- maps:to_list(Map)];
map_to_list(List) when is_list(List) ->
    [map_to_list(X) || X <- List];
map_to_list(NotMapOrList) ->
    NotMapOrList.

-spec terminate_msg(atom(), term()) -> ok.
terminate_msg(Mod, Reason) ->
    case whereis(wm_log) of
        Pid when is_pid(Pid) ->
            S = case is_list(Reason) of
                    true ->
                        S1 = lists:flatten(
                                 string:replace(Reason, "\n", "", all)),
                        S2 = lists:flatten(
                                 string:replace(S1, "\"", "'", all)),
                        multiple_to_single_space(S2);
                    false ->
                        Reason
                end,
            case S of
                {function_clause, _} ->
                    ?LOG_ERROR("Terminating ~p with reason:~n~p", [Mod, S]);
                _ ->
                    ?LOG_INFO("Terminating ~p with reason: ~P", [Mod, S, 5])
            end;
        _ ->
            ok
    end.

multiple_to_single_space(Text) ->
    multiple_to_single_space(0, Text).

multiple_to_single_space(_, []) ->
    [];
multiple_to_single_space(32, [32 | Rest]) ->
    multiple_to_single_space(32, Rest);
multiple_to_single_space(32, [Ch | Rest]) ->
    [Ch] ++ multiple_to_single_space(Ch, Rest);
multiple_to_single_space(_, [Ch | Rest]) ->
    [Ch] ++ multiple_to_single_space(Ch, Rest).

-spec get_job_user(#job{}) -> {ok, #user{}} | {error, not_found}.
get_job_user(Job) ->
    JobID = wm_entity:get(id, Job),
    UserID = wm_entity:get(user_id, Job),
    ?LOG_DEBUG("User ID: ~p", [UserID]),
    case wm_conf:select(user, {id, UserID}) of
        {error, not_found} ->
            ?LOG_ERROR("User (id=~p) not found, job ~p will "
                       "not be started",
                       [UserID, JobID]),
            {error, not_found};
        {ok, User} ->
            {ok, User}
    end.

-spec match_floats(float(), float(), pos_integer()) -> boolean().
match_floats(X, Y, Depth) ->
    <<AT:Depth/binary, _/binary>> = <<X/float>>,
    <<BT:Depth/binary, _/binary>> = <<Y/float>>,
    AT == BT.

-spec do(any(), [fun((...) -> any() | {break, any()})]) -> any().
do(Arg, []) ->
    Arg;
do(Arg, [Fun | Funs]) ->
    case Fun(Arg) of
        {break, Data} ->
            Data;
        Data ->
            do(Data, Funs)
    end.

-spec itr(pos_integer(), fun((...) -> any() | {break, any()})) -> any().
itr(0, Fun) ->
    Fun();
itr(N, Fun) ->
    case Fun() of
        {break, Data} ->
            Data;
        _Otherwise ->
            itr(N - 1, Fun)
    end.

-spec named_substitution(string(), #{}) -> binary().
named_substitution(Str, Parameters) ->
    Parts = re:split(Str, "{{ (\\w+) }}", [{return, binary}, group, trim]),
    F = fun ([Word], Acc) ->
                [Word | Acc];
            ([Word, Name], Acc) ->
                [maps:get(Name, Parameters, Name), Word | Acc]
        end,
    list_to_binary(lists:reverse(
                       lists:foldl(F, [], Parts))).

-spec priv() -> string().
priv() ->
    priv("priv").

-spec priv(string()) -> string().
priv(Default) ->
    case code:priv_dir(swm) of
        {error, bad_name} ->
            % This occurs when not running as a release; e.g., erl -pa ebin
            % Of course, this will not work for all cases, but should account
            % for most
            Default;
        PrivDir ->
            % In this case, we are running in a release and the VM knows
            % where the application (and thus the priv directory) resides
            % on the file system
            PrivDir
    end.

-spec to_float(binary() | list()) -> float().
to_float(X) when is_binary(X) ->
    try
        binary_to_float(X)
    catch
        error:badarg ->
            binary_to_integer(X) * 1.0
    end;
to_float(X) when is_list(X) ->
    try
        list_to_float(X)
    catch
        error:badarg ->
            list_to_integer(X) * 1.0
    end;
to_float(X) when is_integer(X) ->
    X * 1.0;
to_float(X) when is_float(X) ->
    X.

-spec to_string(binary() | list()) -> list().
to_string(X) when is_binary(X) ->
    binary_to_list(X);
to_string(X) when is_list(X) ->
    X.

-spec to_binary(binary() | list()) -> binary().
to_binary(X) when is_list(X) ->
    list_to_binary(X);
to_binary(X) when is_binary(X) ->
    X.

-spec to_integer(binary() | list() | integer()) -> integer().
to_integer(X) when is_list(X) ->
    list_to_integer(X);
to_integer(X) when is_binary(X) ->
    binary_to_integer(X);
to_integer(X) when is_integer(X) ->
    X.

-spec localtime() -> tuple().
localtime() ->
    {_, _, Micro} = Now = os:timestamp(),
    {Date, {Hours, Minutes, Seconds}} = calendar:now_to_local_time(Now),
    {Date, {Hours, Minutes, Seconds, Micro div 1000 rem 1000}}.

-spec now_iso8601(atom()) -> list().
now_iso8601(with_ms) ->
    Now = {_, _, MicroSecs} = os:timestamp(),
    {{Y, Mo, D}, {H, M, S}} = calendar:now_to_local_time(Now),
    MilliSeconds = MicroSecs / 1000,
    lists:flatten(
        io_lib:format("~p-~p-~pT~p:~p:~p.~p", [Y, Mo, D, H, M, S, MilliSeconds]));
now_iso8601(without_ms) ->
    {{Y, Mo, D}, {H, M, S}} =
        calendar:now_to_local_time(
            os:timestamp()),
    lists:flatten(
        io_lib:format("~p-~p-~pT~p:~p:~p", [Y, Mo, D, H, M, S])).

-spec timestamp() -> pos_integer().
timestamp() ->
    erlang:system_time().

-spec timestamp(erlang:time_unit()) -> pos_integer().
timestamp(X) ->
    erlang:system_time(X).

-spec read_file(io:device(), list()) -> {atom(), binary() | list()}.
read_file(File, Opts) ->
    case file:open(File, [read]) of
        {ok, Device} ->
            ok = io:setopts(Device, Opts),
            read_bin_blocks_from_file(File, Device, <<>>);
        Error ->
            Error
    end.

-spec read_stdin() -> {ok, binary()} | {error, string()}.
read_stdin() ->
    ok = io:setopts(standard_io, [binary]),
    read_bin_blocks_from_file("stdio", standard_io, <<>>).

-spec read_bin_blocks_from_file(string(), term(), binary()) -> {atom(), binary() | string()}.
read_bin_blocks_from_file(File, Device, Acc) ->
    case file:read(Device, ?IO_READ_BLOCK_SIZE) of
        {ok, Data} ->
            read_bin_blocks_from_file(File, Device, <<Acc/bytes, Data/bytes>>);
        {error, enoent} ->
            {error, "File does not exist: " ++ File};
        {error, eacces} ->
            {error, "Missing permission for reading the file: " ++ File};
        {error, eisdir} ->
            {error, "The named file is a directory: " ++ File};
        {error, enotdir} ->
            {error, "A part of the path is not a directory: " ++ File};
        {error, enomem} ->
            {error,
             "Not enough memory to read the whole "
             "file: "
             ++ File};
        {error, Error} when is_atom(Error) ->
            {error, "Could not read " ++ File ++ " (" ++ atom_to_list(Error) ++ ")"};
        eof ->
            {ok, Acc}
    end.

%% @doc Returns true if self node is a manager one
-spec is_manager(#node{}) -> true | false.
is_manager(Node) ->
    MgrRoles = ["grid", "cluster", "partition"],
    lists:any(fun(Role) -> has_role(Role, Node) end, MgrRoles).

%% @doc Returns true if node record has role assigned
-spec has_role(string(), #node{}) -> true | false.
has_role(RoleName, Node) ->
    RoleIDs = wm_entity:get(roles, Node),
    Roles = wm_conf:select(role, RoleIDs),
    RoleNames = [wm_entity:get(name, Role) || Role <- Roles],
    lists:any(fun(X) -> X == RoleName end, RoleNames).

%% @doc Try to get module behaviour name
-spec get_behaviour(atom() | pid()) -> atom() | not_found.
get_behaviour(Pid) when is_pid(Pid) ->
    case erlang:process_info(Pid, dictionary) of
        undefined ->
            not_found;
        {dictionary, []} ->
            not_found;
        {dictionary, D} ->
            case lists:keyfind('$initial_call', 1, D) of
                {'$initial_call', {Module, _, _}} ->
                    get_behaviour(Module);
                _Otherwise ->
                    not_found
            end
    end;
get_behaviour(wm_factory_commit) -> % module name is created dynamically
    gen_server;
get_behaviour(wm_factory_virtres) -> % module name is created dynamically
    gen_server;
get_behaviour(wm_factory_mst) -> % module name is created dynamically
    gen_server;
get_behaviour(wm_factory_proc) -> % module name is created dynamically
    gen_server;
get_behaviour(Module) when is_atom(Module) ->
    List = Module:module_info(),
    case lists:keyfind(attributes, 1, List) of
        {attributes, AttrList} ->
            case lists:keyfind(behaviour, 1, AttrList) of
                {behaviour, [Behaviour]} ->
                    Behaviour;
                _ ->
                    case lists:keyfind(behavior, 1, AttrList) of
                        {behavior, [Behaviour]} ->
                            Behaviour;
                        _ ->
                            not_found
                    end
            end;
        _ ->
            not_found
    end.

%% @doc Send message to a specified process with method that depends on the module's behaviour
-spec cast(pid() | atom(), term()) -> ok.
cast(Process, Msg) ->
    case get_behaviour(Process) of
        gen_server ->
            gen_server:cast(Process, Msg);
        gen_statem ->
            gen_statem:cast(Process, Msg);
        Other -> % process probably has already exited
            ?LOG_DEBUG("No behaviour for ~p found: ~p", [Process, Other]),
            Process ! Msg,
            ok
    end.

%% @doc Waits for a labeled message from reference for Ms number of milliseconds
-spec await(pid() | atom(), atom(), integer()) -> atom().
await(Ref, Label, Ms) ->
    receive
        {Label, Ref, Data} ->
            {Label, Data};
        Otherwise ->
            Otherwise
    after Ms ->
        timeout
    end.

%% @doc Waits for a message from reference for Ms number of milliseconds
-spec await(pid() | atom(), integer()) -> term().
await(Ref, Ms) ->
    receive
        {Ref, ok} ->
            ok;
        Otherwise ->
            Otherwise
    after Ms ->
        timeout
    end.

-spec get_cloud_node_name(job_id(), integer()) -> string().
get_cloud_node_name(JobId, Index) ->
    %% Match Azure VM names: {partition}-compute{N} with N starting at 1.
    "swm-" ++ string:slice(JobId, 0, 8) ++ "-compute" ++ integer_to_list(Index).

-spec get_partition_manager_name(job_id()) -> string().
get_partition_manager_name(JobId) ->
    "swm-" ++ string:slice(JobId, 0, 8) ++ "-main".

%% @doc Cloud partition manager has gateway set; name ends with "-main".
-spec is_main_node(#node{}) -> boolean().
is_main_node(#node{gateway = Gw}) when Gw =/= [] ->
    true;
is_main_node(#node{name = Name}) when is_list(Name) ->
    lists:suffix("-main", Name);
is_main_node(_) ->
    false.

%% @doc Prefer gateway / "-main" name; otherwise keep the first node.
-spec select_main_node([#node{}]) -> #node{} | not_found.
select_main_node([]) ->
    not_found;
select_main_node(Nodes) ->
    case lists:filter(fun is_main_node/1, Nodes) of
        [Main | _] ->
            Main;
        [] ->
            hd(Nodes)
    end.

%% @doc Put partition manager (main) first; preserve relative order of the rest.
%% Scheduler timetable can reorder job_nodes; callers that care about main-first
%% (porter SWM_JOB_NODES, job.nodes updates) should use this.
-spec order_node_ids_main_first([node_id()]) -> [node_id()].
order_node_ids_main_first([]) ->
    [];
order_node_ids_main_first(NodeIds) ->
    Nodes =
        lists:filtermap(fun(Id) ->
                           case wm_conf:select(node, {id, Id}) of
                               {ok, Node} ->
                                   {true, Node};
                               _ ->
                                   false
                           end
                        end,
                        NodeIds),
    case select_main_node(Nodes) of
        not_found ->
            NodeIds;
        #node{id = MainId} ->
            [MainId | [Id || Id <- NodeIds, Id =/= MainId]]
    end.

-spec get_requested_nodes_number(#job{}) -> integer().
get_requested_nodes_number(Job) ->
    F = fun(Resource, Accum) ->
           case wm_entity:get(name, Resource) of
               "node" ->
                   Accum + wm_entity:get(count, Resource);
               _ ->
                   Accum
           end
        end,
    lists:foldl(F, 0, wm_entity:get(request, Job)).

-spec enum_cacerts([string()], [string()]) -> term().
enum_cacerts([], _Certs) ->
    unknown_ca;
enum_cacerts([CertFile | Rest], Certs) ->
    case lists:member(CertFile, Certs) of
        true ->
            {trusted_ca, CertFile};
        false ->
            enum_cacerts(Rest, Certs)
    end.

-spec get_cert_partial_chain_fun(string()) -> fun().
get_cert_partial_chain_fun(CaFile) ->
    {ok, ServerCAs} = file:read_file(CaFile),
    Pems = public_key:pem_decode(ServerCAs),
    CaCerts = lists:map(fun({_, Der, _}) -> Der end, Pems),
    fun(ChainCerts) -> enum_cacerts(CaCerts, ChainCerts) end.

-spec get_node_cert_paths(string()) -> {string(), string(), string()}.
get_node_cert_paths(Spool) ->
    %% Prefer ca-chain (grid + cluster). Intermediate-only cert.pem can fail
    %% OpenSSL peer verify (unable to get issuer certificate) on some hosts.
    ChainCA = filename:join([Spool, "secure/cluster/ca-chain-cert.pem"]),
    DefaultCA =
        case filelib:is_regular(ChainCA) of
            true ->
                ChainCA;
            false ->
                filename:join([Spool, "secure/cluster/cert.pem"])
        end,
    DefaultKey = filename:join([Spool, "secure/node/key.pem"]),
    DefaultCert = filename:join([Spool, "secure/node/cert.pem"]),
    CaFile = wm_conf:g(cluster_cert, {DefaultCA, string}),
    KeyFile = wm_conf:g(node_key, {DefaultKey, string}),
    CertFile = wm_conf:g(node_cert, {DefaultCert, string}),
    {CaFile, KeyFile, CertFile}.

-spec update_map(map(), fun(), map()) -> map().
update_map(Map, F, NewMap) ->
    maps:fold(fun(K, V, Acc) -> maps:put(F(K), update_map(V, F, #{}), Acc) end, NewMap, Map).

-spec find_property_in_resource(string(), atom(), [#resource{}]) -> {ok, term()} | {error, not_found}.
find_property_in_resource(_, _, []) ->
    {error, not_found};
find_property_in_resource(ResourceName, PropertyName, [#resource{name = ResourceName, properties = Properties} | _]) ->
    case proplists:get_value(PropertyName, Properties, not_found) of
        not_found ->
            {error, not_found};
        Value ->
            {ok, Value}
    end;
find_property_in_resource(ResourceName, PropertyName, [_ | T]) ->
    find_property_in_resource(ResourceName, PropertyName, T).

-spec get_division_manager(atom(), tuple(), boolean()) -> {ok, tuple()} | {ok, self} | {error, not_found}.
get_division_manager(node, Node, _) ->
    {ok, Node};
get_division_manager(Type, Entity, IndicateSelf) ->
    NodeName = wm_entity:get(manager, Entity),
    SelfNodeId = wm_self:get_node_id(),
    case wm_conf:select_node(NodeName) of
        {ok, Node} ->
            ?LOG_DEBUG("Manager of ~p found: ~p", [Type, wm_entity:get(name, Node)]),
            case wm_entity:get(id, Node) of
                SelfNodeId ->
                    case IndicateSelf of
                        true ->
                            {ok, self};
                        false ->
                            {ok, Node}
                    end;
                _ ->
                    {ok, Node}
            end;
        _ ->
            {error, not_found}
    end.

-spec is_cloud_node(#node{}) -> boolean().
is_cloud_node(#node{remote_id = RemoteId}) ->
    case wm_conf:select(remote, {id, RemoteId}) of
        {ok, #remote{kind = Kind}} ->
            lists:any(fun (X) when X == Kind ->
                              true;
                          (_) ->
                              false
                      end,
                      [openstack, azure, aws, oci, gcp]);
        {error, not_found} ->
            false
    end.

%% Local address of the default route. Cloud job nodes use this so SSH
%% listens on the VNet NIC instead of every interface.
-spec vnet_listen_ip() -> inet:ip_address().
vnet_listen_ip() ->
    case gen_udp:open(0, [binary, {active, false}]) of
        {ok, Sock} ->
            IP =
                try
                    case gen_udp:connect(Sock, {192, 0, 2, 1}, 9) of
                        ok ->
                            case inet:sockname(Sock) of
                                {ok, {Addr, _Port}} when is_tuple(Addr), Addr =/= {0, 0, 0, 0} ->
                                    Addr;
                                _ ->
                                    {127, 0, 0, 1}
                            end;
                        {error, _} ->
                            {127, 0, 0, 1}
                    end
                after
                    gen_udp:close(Sock)
                end,
            IP;
        {error, _} ->
            {127, 0, 0, 1}
    end.

-spec is_local_submission_address(string() | not_found) -> boolean().
is_local_submission_address(not_found) ->
    false;
is_local_submission_address("localhost") ->
    true;
is_local_submission_address("127.0.0.1") ->
    true;
is_local_submission_address("::1") ->
    true;
is_local_submission_address(Addr) when is_list(Addr) ->
    case inet:parse_address(Addr) of
        {ok, IP} ->
            {ok, IfAddrs} = inet:getifaddrs(),
            LocalIPs = [A || {_If, Opts} <- IfAddrs, {addr, A} <- Opts],
            lists:member(IP, LocalIPs);
        {error, _} ->
            false
    end.

%% @doc True when Addr may be used as a TCP proxy upstream for job port forwarding.
%% Allowed: local host addresses, the submit peer IP, or entries in
%% `submission_address_allowlist` (comma-separated; empty default). No DNS lookup.
-spec is_allowed_submission_address(string() | not_found, string()) -> boolean().
is_allowed_submission_address(not_found, _PeerIpStr) ->
    false;
is_allowed_submission_address(Addr0, PeerIpStr) when is_list(Addr0) ->
    Addr = string:trim(Addr0),
    case Addr of
        "" ->
            false;
        _ ->
            is_local_submission_address(Addr)
            orelse submission_addr_equal(Addr, PeerIpStr)
            orelse submission_addr_on_allowlist(Addr)
    end.

-spec submission_addr_equal(string(), string()) -> boolean().
submission_addr_equal(_Addr, Peer) when Peer =:= "" orelse Peer =:= not_found ->
    false;
submission_addr_equal(Addr, Peer) when is_list(Peer) ->
    string:lowercase(string:trim(Addr)) =:= string:lowercase(string:trim(Peer)).

-spec submission_addr_on_allowlist(string()) -> boolean().
submission_addr_on_allowlist(Addr) ->
    Raw = wm_conf:g(submission_address_allowlist, {"", string}),
    Allowed =
        [string:lowercase(string:trim(P))
         || P <- string:tokens(Raw, ","), string:trim(P) =/= ""],
    lists:member(string:lowercase(Addr), Allowed).
