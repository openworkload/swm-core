-module(wm_file_transfer).

-behaviour(gen_server).

-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([upload/6, download/6]).
-export([discontinue/3]).
-export([get_transfers/0, get_transfer_status/1]).
%% Internal API
-export([create_symlink/3]).
-export([open_file/2, close_file/2, delete_file/2]).
-export([create_directory/2, list_directory/2, delete_directory/2]).
-export([get_file_info/2, set_file_info/3]).
-export([file_size/2]).
-export([md5sum/2]).
-export([get_port/0]).
-export([upload_file_sftp_sync/5]).
-export([note_download_bytes/1]).

-include("../lib/wm_log.hrl").
-include("../../include/wm_general.hrl").

%% Caps for downloads from an untrusted job VM onto the control plane.
-define(MAX_DOWNLOAD_FILE_BYTES, 2147483648).
-define(MAX_DOWNLOAD_TOTAL_BYTES, 17179869184).

-include_lib("common_test/include/ct.hrl").
-include_lib("kernel/include/file.hrl").

-record(mstate,
        {spool = "" :: string(),
         ssh_daemon_pid = undefined :: pid(),
         ssh_listen_port = undefined :: inet:port_number() | undefined,
         priority_queue = new() :: {pos_integer(), [term()]},
         children = #{} :: #{},
         rev_children = #{} :: #{},
         simulation = false :: atom()}).
-record(file,
        {src_md5_sum = <<>> :: binary(),
         dst_md5_sum = <<>> :: binary(),
         src_fd :: file:io_device(),
         dst_fd :: file:io_device()}).
-record(directory, {src_dir_list = [] :: [file:filename()], dst_dir_list = [] :: [file:filename()]}).

-define(DATA_TRANSFER_PARALLEL, 2).
-define(BUF_SIZE, 65536).
-define(DEFAULT_WORKER_UPLOAD_TIMEOUT, 20 * 60000).
-define(SSH_DAEMON_RETRIES, 5).
-define(SSH_DAEMON_RETRY_MS, 500).

%% ============================================================================
%% Module API
%% ============================================================================

-spec upload_file_sftp_sync(string(), integer(), string(), string(), string()) -> ok | {error, term()}.
upload_file_sftp_sync(RemoteHost, Port, LocalFilePath, RemoteFilePath, SshUserDir) ->
    UploadTimeout = wm_conf:g(worker_upload_timeout, {?DEFAULT_WORKER_UPLOAD_TIMEOUT, integer}),
    gen_server:call(?MODULE,
                    {upload_file_sftp, RemoteHost, Port, LocalFilePath, RemoteFilePath, SshUserDir},
                    UploadTimeout).

-spec get_port() -> integer().
get_port() ->
    case whereis(?MODULE) of
        undefined ->
            wm_conf:g(data_transfer_ssh_port, {?DEFAULT_DATA_TRANSFER_PORT, integer});
        _Pid ->
            try gen_server:call(?MODULE, get_listen_port) of
                Port when is_integer(Port), Port > 0 ->
                    Port;
                _ ->
                    wm_conf:g(data_transfer_ssh_port, {?DEFAULT_DATA_TRANSFER_PORT, integer})
            catch
                _:_ ->
                    wm_conf:g(data_transfer_ssh_port, {?DEFAULT_DATA_TRANSFER_PORT, integer})
            end
    end.

-spec start_link([term()]) -> {ok, pid()} | ignore | {error, term()}.
start_link(Args) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Args, []).

%% @doc Copy files to remote node.
%%
%% In most cases behave like Linux `cp' utility.
%%
%% The `Source' can be:
%% * "/tmp/file"
%% * "/tmp/directory"
%% * "/tmp/regexp*.{txt,log}"
%% * ["/tmp/file", "/tmp/directory", "/tmp/regexp*.{txt,log}"]
%% * "/tmp/directory" -- copy all files with directory itself
%% * "/tmp/directory/" -- copy all file without directory itself
%%
%% The `Opts' can be:
%% * #{delete => true} -- delete extraneous file when copy directory
%%
%% * #{via => ssh} -- copy files through SSH SFTP (only supported transport)
%%
%% * #{operation => upload}   -- copy files from local node to remote
%% * #{operation => download} -- copy files from remote node to local
%%
%% @end
-spec copy(atom(), string(), pos_integer(), file:filename() | [file:filename()], file:filename(), #{}) -> {ok, list()}.
copy(CallbackModule, Node, Priority, Source, Destination, Opts) ->
    {ok, _Ref} = gen_server:call(?MODULE, {enqueue, CallbackModule, Node, Priority, Source, Destination, Opts}).

-spec upload(atom(), string(), pos_integer(), file:filename() | [file:filename()], file:filename(), #{}) ->
                {ok, list()}.
upload(CallbackModule, Node, Priority, Source, Destination, Opts) ->
    copy(CallbackModule, Node, Priority, Source, Destination, Opts#{operation => upload}).

-spec download(atom(), string(), pos_integer(), file:filename() | [file:filename()], file:filename(), #{}) ->
                  {ok, list()}.
download(CallbackModule, Node, Priority, Source, Destination, Opts) ->
    copy(CallbackModule, Node, Priority, Source, Destination, Opts#{operation => download}).

-spec discontinue(atom(), list(), boolean()) -> {ok, list()}.
discontinue(CallbackModule, Ref, CleanDest) ->
    {ok, _Ref} = gen_server:call(?MODULE, {discontinue, CallbackModule, Ref, CleanDest}, 20000).

-spec get_transfers() -> {ok, [list()]}.
get_transfers() ->
    {ok, _Refs} = gen_server:call(?MODULE, get_transfers).

-spec get_transfer_status(list()) -> {ok, pos_integer(), pos_integer(), [#{}]} | error.
get_transfer_status(Ref) ->
    gen_server:call(?MODULE, {get_transfer_status, Ref}).

%% ============================================================================
%% Module internal API
%% ============================================================================

%% TODO: Fix spec
-spec create_symlink(pid() | atom() | {atom(), node()}, file:filename(), file:filename()) ->
                        ok | {error, {file:filename(), file:filename()}, nonempty_string()}.
create_symlink(_ServerRef = {ConnectionRef, Pid, Spool}, Src, Dst) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case {sftp_jail_path(Src, Spool), sftp_jail_path(Dst, Spool)} of
        {{ok, JailSrc}, {ok, JailDst}} ->
            case ssh_sftp:make_symlink(Pid, JailSrc, JailDst) of
                ok ->
                    ok;
                {error, Reason} ->
                    {error, {Src, Dst}, wm_posix_utils:errno(Reason)}
            end;
        {{error, _, Reason}, _} ->
            {error, {Src, Dst}, Reason};
        {_, {error, _, Reason}} ->
            {error, {Src, Dst}, Reason}
    end;
create_symlink(ServerRef, Src, Dst) ->
    case wm_utils:protected_call(ServerRef, {create_symlink, Src, Dst}) of
        ok ->
            ok;
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, {Src, Dst}, wm_posix_utils:errno(Reason)};
        {error, {Src, Dst}, _PosixReason} = Error ->
            Error
    end.

-spec open_file(pid() | atom() | {atom(), node()}, file:filename()) ->
                   {ok, file:io_device()} | {error, file:filename(), nonempty_string()}.
open_file(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case ssh_sftp:open(Pid, JailPath, [read, write, binary]) of
                {ok, Fd} ->
                    {ok, Fd};
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
open_file(ServerRef, File) ->
    ?LOG_DEBUG("Open local file: ~p", [File]),
    filelib:ensure_dir(File),
    case wm_utils:protected_call(ServerRef, {open_file, File}) of
        {ok, Fd} ->
            {ok, Fd};
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, PosixReason} ->
            {error, File, wm_posix_utils:errno(PosixReason)}
    end.

-spec close_file(pid() | atom() | {atom(), node()}, file:io_device()) -> ok.
close_file(_ServerRef = {ConnectionRef, Pid, _Spool}, Fd) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    _ = ssh_sftp:close(Pid, Fd),
    ok;
close_file(ServerRef, Fd) ->
    _ = wm_utils:protected_call(ServerRef, {close_file, Fd}),
    ok.

-spec delete_file(pid() | atom() | {atom(), node()}, file:filename()) ->
                     ok | {error, file:filename(), nonempty_string()}.
delete_file(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case ssh_sftp:delete(Pid, JailPath) of
                ok ->
                    ok;
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
delete_file(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {delete_file, File}) of
        ok ->
            ok;
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

-spec create_directory(pid() | atom() | {atom(), node()}, file:filename()) ->
                          ok | exist | {error, file:filename(), nonempty_string()}.
create_directory(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case ssh_sftp:make_dir(Pid, JailPath) of
                ok ->
                    ok;
                {error, file_already_exists} ->
                    exist;
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
create_directory(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {create_directory, File}) of
        ok ->
            ok;
        exist ->
            exist;
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

-spec list_directory(pid() | atom() | {atom(), node()}, file:filename()) ->
                        {ok, [file:filename()]} | {error, file:filename(), nonempty_string()}.
list_directory(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case ssh_sftp:list_dir(Pid, JailPath) of
                {ok, Xs} ->
                    {ok, Xs};
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
list_directory(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {list_directory, File}) of
        {ok, Xs} ->
            {ok, Xs};
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

-spec delete_directory(pid() | atom() | {atom(), node()}, file:filename()) ->
                          ok | {error, file:filename(), nonempty_string()}.
delete_directory(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case wm_ssh_sftp_ext:command(ConnectionRef, {delete_directory, JailPath}) of
                ok ->
                    ok;
                {error, Reason} -> %% ssh_connection subsystem error -> {error, Reason}
                    {error, File, wm_posix_utils:errno(Reason)};
                {error, File, _PosixReason} = Error ->
                    Error
            end;
        Error ->
            Error
    end;
delete_directory(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {delete_directory, File}) of
        ok ->
            ok;
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

%% TODO: Due bug in erlang ssh_sftp we have to preventively cast gid/uid into integer
-spec get_file_info(pid() | atom() | {atom(), node()}, file:filename()) ->
                       {ok, #file_info{}} | {error, file:filename(), nonempty_string()}.
get_file_info(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case ssh_sftp:read_file_info(Pid, JailPath) of
                {ok, Info} ->
                    {ok,
                     %TODO https://github.com/erlang/otp/issues/7897
                     Info#file_info{gid = wm_utils:to_integer(Info#file_info.gid),
                                    uid = wm_utils:to_integer(Info#file_info.uid)}};
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
get_file_info(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {get_file_info, File}) of
        {ok, Info} ->
            {ok,
             %TODO https://github.com/erlang/otp/issues/7897
             Info#file_info{gid = wm_utils:to_integer(Info#file_info.gid),
                            uid = wm_utils:to_integer(Info#file_info.uid)}};
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

-spec set_file_info(pid() | atom() | {atom(), node()}, file:filename(), #file_info{}) ->
                       ok | {error, file:filename(), nonempty_string()}.
set_file_info(_ServerRef = {ConnectionRef, Pid, Spool}, File, Info) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            %TODO https://github.com/erlang/otp/issues/7897
            Info2 =
                Info#file_info{gid = wm_utils:to_integer(Info#file_info.gid),
                               uid = wm_utils:to_integer(Info#file_info.uid)},
            case ssh_sftp:write_file_info(Pid, JailPath, Info2) of
                ok ->
                    ok;
                {error, failure} ->
                    ok; %TODO https://github.com/erlang/otp/issues/7895
                {error, Reason} ->
                    {error, File, wm_posix_utils:errno(Reason)}
            end;
        Error ->
            Error
    end;
set_file_info(ServerRef, File, Info) ->
    case wm_utils:protected_call(ServerRef, {set_file_info, File, Info}) of
        ok ->
            ok;
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            ?LOG_INFO("Can't change permissions of ~p to ~1000p: ~10000p", [File, Info, wm_posix_utils:errno(Reason)]);
        {error, File, Reason} ->
            ?LOG_INFO("Can't change permissions of ~p to ~1000p: ~10000p", [File, Info, wm_posix_utils:errno(Reason)])
    end,
    % We tolerate errors if local file permissions can't be set to the same as the remote one has,
    % because of https://github.com/erlang/otp/issues/7895 which prevents us from assigning
    % correct permissions to the remote file in the first place, thus it remains owned by root.
    ok.

-spec file_size(pid() | atom() | {atom(), node()}, file:filename() | file:io_device()) ->
                   {ok, binary()} | {error, file:filename(), nonempty_string()}.
file_size(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    ?LOG_INFO("Get remote file size by path: ~p", [File]),
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case wm_ssh_sftp_ext:command(ConnectionRef, {file_size, JailPath}) of
                {ok, Bytes} ->
                    {ok, Bytes};
                {error, Reason} -> %% ssh_connection subsystem error -> {error, Reason}
                    {error, File, wm_posix_utils:errno(Reason)};
                {error, Code, _Msg} = Error when is_integer(Code) ->
                    %% TODO: investigate why file size can produce {error, 47, "Operation not permitted (POSIX.1-2001)."}
                    Error;
                {error, _File, _PosixReason} = Error ->
                    Error
            end;
        Error ->
            Error
    end;
file_size(ServerRef, File) ->
    case wm_utils:protected_call(ServerRef, {file_size, File}) of
        {ok, Bytes} ->
            {ok, Bytes};
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

-spec md5sum(pid() | atom() | {atom(), node()}, file:filename() | file:io_device()) ->
                {ok, binary()} | {error, file:filename(), nonempty_string()}.
md5sum(_ServerRef = {ConnectionRef, Pid, Spool}, File) when is_pid(ConnectionRef) andalso is_pid(Pid) ->
    case sftp_jail_path(File, Spool) of
        {ok, JailPath} ->
            case wm_ssh_sftp_ext:command(ConnectionRef, {md5sum, JailPath}) of
                {ok, Hash} ->
                    {ok, Hash};
                {error, Reason} -> %% ssh_connection subsystem error -> {error, Reason}
                    {error, File, wm_posix_utils:errno(Reason)};
                {error, File, _PosixReason} = Error ->
                    Error
            end;
        Error ->
            Error
    end;
md5sum(ServerRef, File) ->
    F = fun Receive() ->
                receive
                    yield ->
                        Receive();
                    {ok, Hash} ->
                        {ok, Hash};
                    {error, Reason} -> %% some error occur
                        {error, File, wm_posix_utils:errno(Reason)};
                    {error, File, _PosixReason} = Error ->
                        Error
                after 30000 ->
                    {error, timeout}
                end
        end,
    case wm_utils:protected_call(ServerRef, {md5sum, File}) of
        yield ->
            F();
        {error, Reason} -> %% gen_server exception -> {error, Reason}
            {error, File, wm_posix_utils:errno(Reason)};
        {error, File, _PosixReason} = Error ->
            Error
    end.

%% ============================================================================
%% Server callbacks
%% ============================================================================

-spec init(term()) -> {ok, term()} | {ok, term(), hibernate | infinity | non_neg_integer()} | {stop, term()} | ignore.
-spec handle_call(term(), term(), term()) ->
                     {reply, term(), term()} |
                     {reply, term(), term(), hibernate | infinity | non_neg_integer()} |
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()} |
                     {stop, term(), term(), term()}.
-spec handle_cast(term(), term()) ->
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()}.
-spec handle_info(term(), term()) ->
                     {noreply, term()} |
                     {noreply, term(), hibernate | infinity | non_neg_integer()} |
                     {stop, term(), term()}.
-spec terminate(term(), term()) -> ok.
-spec code_change(term(), term(), term()) -> {ok, term()}.
init(Args) ->
    process_flag(trap_exit, true),
    MState0 = parse_args(Args, #mstate{}),
    Spool =
        case MState0#mstate.spool of
            "" ->
                wm_utils:get_env("SWM_SPOOL");
            S ->
                S
        end,
    MState = MState0#mstate{spool = normalize_spool(Spool)},
    case MState#mstate.simulation of
        true ->
            {ok, MState, hibernate}; %% not used on simulation nodes
        false ->
            case ssh_daemon(MState#mstate.spool) of
                {ok, Pid, ListenPort} ->
                    {ok, MState#mstate{ssh_daemon_pid = Pid, ssh_listen_port = ListenPort}};
                {error, Reason} ->
                    ?LOG_ERROR("Cannot start file-transfer SSH daemon: ~p", [Reason]),
                    {stop, Reason}
            end
    end.

handle_call(get_listen_port, _From, #mstate{ssh_listen_port = Port} = MState) when is_integer(Port) ->
    {reply, Port, MState};
handle_call(get_listen_port, _From, MState) ->
    {reply, wm_conf:g(data_transfer_ssh_port, {?DEFAULT_DATA_TRANSFER_PORT, integer}), MState};
handle_call({upload_file_sftp, RemoteHost, Port, LocalFilePath, RemoteFilePath, SshUserDir}, _, MState) ->
    Result = do_upload_file_sftp(RemoteHost, Port, LocalFilePath, RemoteFilePath, SshUserDir),
    {reply, Result, MState};
handle_call({create_symlink, Src, Dst}, _, MState) ->
    Result = wm_file_utils:create_symlink(Src, Dst),
    {reply, Result, MState};
handle_call({open_file, File}, _, MState) ->
    Result = wm_file_utils:open_file(File),
    {reply, Result, MState};
handle_call({close_file, Fd}, _, MState) ->
    Result = wm_file_utils:close_file(Fd),
    {reply, Result, MState};
handle_call({delete_file, File}, _, MState) ->
    Result = wm_file_utils:delete_file(File),
    {reply, Result, MState};
handle_call({create_directory, File}, _, MState) ->
    Result = wm_file_utils:create_directory(File),
    {reply, Result, MState};
handle_call({list_directory, File}, _, MState) ->
    Result = wm_file_utils:list_directory(File),
    {reply, Result, MState};
handle_call({delete_directory, File}, _, MState) ->
    Result = wm_file_utils:delete_directory(File),
    {reply, Result, MState};
handle_call({file_size, File}, _, MState) ->
    Result = wm_file_utils:get_size(File),
    {reply, Result, MState};
handle_call({md5sum, File}, From, MState) ->
    gen_server:reply(From, yield),
    {FromPid, _Ref} = From,
    case wm_file_utils:async_md5sum(File) of
        Pid when is_pid(Pid) ->
            F = fun Receive() ->
                        receive
                            yield ->
                                FromPid ! yield,
                                Receive();
                            {ok, Result} ->
                                FromPid ! {ok, Result}
                        after 30000 ->
                            %% silently timeout
                            %% let final receiver decide to do
                            terminate_without_reply
                        end
                end,
            F();
        Otherwise ->
            FromPid ! Otherwise
    end,
    {noreply, MState};
handle_call({get_file_info, File}, _, MState) ->
    Result = wm_file_utils:get_file_info(File),
    {reply, Result, MState};
handle_call({set_file_info, File, Info}, _, MState) ->
    %TODO https://github.com/erlang/otp/issues/7897
    Info = Info#file_info{gid = wm_utils:to_integer(Info#file_info.gid), uid = wm_utils:to_integer(Info#file_info.uid)},
    Result = wm_file_utils:set_file_info(File, Info),
    {reply, Result, MState};
handle_call({enqueue, CallbackModule, Node, Priority, Source, Destination, Opts},
            From,
            MState = #mstate{priority_queue = Q}) ->
    ?LOG_INFO("Requested by ~p transfer: ~p:~p of ~p", [CallbackModule, Node, Destination, Source]),
    Ref = wm_utils:uuid(v4),
    gen_server:reply(From, {ok, Ref}),
    %% For upload, Source lives on SkyPort; for download, on the remote node.
    %% Measuring upload size via remote SFTP yields false EPERM/ENOENT.
    %% Local size must call wm_file_utils directly -- ?MODULE:file_size(?MODULE, ...)
    %% would gen_server:call into this same process and deadlock.
    TotalBytes =
        case maps:get(operation, Opts) of
            upload ->
                case wm_file_utils:get_size(Source) of
                    {ok, Bytes} ->
                        Bytes;
                    {error, File, Reason} ->
                        ?LOG_INFO("Can't obtain local file size for ~p: ~p", [File, Reason]),
                        1
                end;
            download ->
                with_connection(Node,
                                Opts,
                                fun(DstServerRef) ->
                                   case ?MODULE:file_size(DstServerRef, Source) of
                                       {ok, Bytes} ->
                                           Bytes;
                                       {error, File, Reason} ->
                                           ?LOG_INFO("Can't obtain file size for ~p: ~p", [File, Reason]),
                                           1
                                   end
                                end)
        end,
    %% Prepare function for the deferred execution and put into the priority queue
    Fun = fun() ->
             SrcServerRef = ?MODULE,
             with_connection(Node,
                             Opts,
                             case maps:get(operation, Opts) of
                                 upload ->
                                     %% Copy from local node to remote
                                     fun(DstServerRef) ->
                                        do_copy_files(SrcServerRef,
                                                      DstServerRef,
                                                      parse_files(SrcServerRef, Source),
                                                      Destination,
                                                      Opts#{ref => Ref})
                                     end;
                                 download ->
                                     %% Copy from remote node to local
                                     fun(DstServerRef) ->
                                        do_copy_files(DstServerRef,
                                                      SrcServerRef,
                                                      parse_files(DstServerRef, Source),
                                                      Destination,
                                                      Opts#{ref => Ref})
                                     end
                             end)
          end,
    erlang:send(?MODULE, drain),
    {noreply,
     MState#mstate{priority_queue =
                       in(Priority,
                          {Ref, CallbackModule, _Settings = {Node, Opts, Source, Destination}, Fun, TotalBytes},
                          Q)}};
handle_call({discontinue, CallbackModule, Ref, CleanDest},
            _,
            MState =
                #mstate{priority_queue = Q,
                        children = Children,
                        rev_children = RevChildren}) ->
    DiscontinueRef = wm_utils:uuid(v4),
    Fun = case maps:get(Ref, RevChildren, undefined) of
              undefined ->
                  %% there is no work in progress
                  fun() -> ok end;
              Pid ->
                  {Ref,
                   _CallbackModule,
                   _Settings = {Node, Opts, _Source, _Destination},
                   _TotalBytes,
                   _TransferedBytes,
                   History} =
                      maps:get(Pid, Children),
                  %% there is work in progress, just brutally kill job and maybe cleanup
                  exit(Pid, discontinue),
                  case CleanDest of
                      false ->
                          fun() -> ok end;
                      true ->
                          Files =
                              [File
                               || #{state := State, file := File} <- History,
                                  State == just_copied orelse State == just_created],
                          fun() ->
                             SrcServerRef = ?MODULE,
                             with_connection(Node,
                                             Opts,
                                             case maps:get(operation, Opts) of
                                                 upload ->
                                                     %% Copy from local node to remote; delete from remote
                                                     fun(DstServerRef) -> do_delete_files(DstServerRef, Files) end;
                                                 download ->
                                                     %% Copy from remote node to local; delete from local
                                                     fun(_DstServerRef) -> do_delete_files(SrcServerRef, Files) end
                                             end)
                          end
                  end
          end,
    erlang:send(?MODULE, drain),
    %% mandatory delete job from queue
    NewQ = delete(fun({TargetRef, _CallbackModule1, _Settings1, _Fun, _TotalBytes1}) -> TargetRef =/= Ref end, Q),
    {reply,
     {ok, DiscontinueRef},
     MState#mstate{priority_queue =
                       in(_Priority = 10,
                          {DiscontinueRef, CallbackModule, _Settings2 = undefined, Fun, _TotalBytes2 = 0},
                          NewQ)}};
handle_call({get_transfer_status, Ref}, _, MState = #mstate{children = Children, rev_children = RevChildren}) ->
    case maps:get(Ref, RevChildren, undefined) of
        undefined ->
            {reply, error, MState};
        Pid ->
            {Ref, _CallbackModule, _Settings, TotalBytes, TransferedBytes, History} = maps:get(Pid, Children),
            {reply, {ok, TransferedBytes, TotalBytes - TransferedBytes, lists:reverse(History)}, MState}
    end;
handle_call(get_transfers, _, MState = #mstate{children = Children}) ->
    Refs =
        lists:map(fun({Ref, _CallbackModule, _Settings, _TotalBytes, _TransferedBytes, _History}) -> Ref end,
                  maps:values(Children)),
    {reply, {ok, Refs}, MState};
handle_call(Msg, From, MState) ->
    ?LOG_INFO("Got not handled call message ~p from ~p", [Msg, From]),
    {reply, {error, not_handled}, MState}.

handle_cast({just_processed, Ref, Item}, MState = #mstate{children = Children, rev_children = RevChildren}) ->
    case maps:get(Ref, RevChildren, undefined) of
        undefined ->
            {noreply, MState};
        Pid ->
            {Ref, CallbackModule, Settings, TotalBytes, TransferedBytes, History} = maps:get(Pid, Children),
            {noreply,
             MState#mstate{children =
                               Children#{Pid =>
                                             {Ref,
                                              CallbackModule,
                                              Settings,
                                              TotalBytes,
                                              TransferedBytes,
                                              [Item | History]}}}}
    end;
handle_cast({just_transfered, Ref, JustTransferedBytes},
            MState = #mstate{children = Children, rev_children = RevChildren}) ->
    case maps:get(Ref, RevChildren, undefined) of
        undefined ->
            {noreply, MState};
        Pid ->
            {Ref, CallbackModule, Settings, TotalBytes, TransferedBytes, History} = maps:get(Pid, Children),
            {noreply,
             MState#mstate{children =
                               Children#{Pid =>
                                             {Ref,
                                              CallbackModule,
                                              Settings,
                                              TotalBytes,
                                              TransferedBytes + JustTransferedBytes,
                                              History}}}}
    end;
handle_cast(Msg, MState) ->
    ?LOG_INFO("Got not handled cast message ~p", [Msg]),
    {noreply, MState}.

handle_info(drain,
            MState =
                #mstate{priority_queue = Q,
                        children = Children,
                        rev_children = RevChildren}) ->
    case length(maps:keys(Children)) < wm_conf:g(data_transfer_parallel_works, {?DATA_TRANSFER_PARALLEL, integer}) of
        true ->
            case out(Q) of
                {{Ref, CallbackModule, Settings, Fun, TotalBytes}, {_, _} = NewQ} ->
                    Pid = proc_lib:spawn_link(fun() -> ok = wm_utils:cast(CallbackModule, {Ref, Fun()}) end),
                    {noreply,
                     MState#mstate{priority_queue = NewQ,
                                   children =
                                       Children#{Pid =>
                                                     {Ref,
                                                      CallbackModule,
                                                      Settings,
                                                      TotalBytes,
                                                      _TransferedBytes = 0,
                                                      _History = []}},
                                   rev_children = RevChildren#{Ref => Pid}}};
                NewQ ->
                    {noreply, MState#mstate{priority_queue = NewQ}}
            end;
        false ->
            {noreply, MState}
    end;
handle_info({'EXIT', From, Reason}, MState = #mstate{children = Children, rev_children = RevChildren})
    when Reason == normal orelse Reason == discontinue ->
    erlang:send(?MODULE, drain),
    case maps:get(From, Children, undefined) of
        undefined ->
            {noreply, MState};
        {Ref, _CallbackModule, _Settings, _TotalBytes, _TransferedBytes, _History} ->
            {noreply,
             MState#mstate{children = maps:remove(From, Children), rev_children = maps:remove(Ref, RevChildren)}}
    end;
handle_info({'EXIT', From, Reason}, MState = #mstate{children = Children, rev_children = RevChildren}) ->
    erlang:send(?MODULE, drain),
    case maps:get(From, Children, undefined) of
        undefined ->
            ?LOG_INFO("Got orphaned EXIT message from ~p with "
                      "reason ~p",
                      [From, Reason]),
            {noreply, MState};
        {Ref, CallbackModule, _Settings, _TotalBytes, _TransferedBytes, _History} ->
            ?LOG_INFO("Got EXIT message from ~p with reason "
                      "~p, propagate notification to ~p with "
                      "ref ~p",
                      [From, Reason, CallbackModule, Ref]),
            ok = wm_utils:cast(CallbackModule, {Ref, 'EXIT', Reason}),
            {noreply,
             MState#mstate{children = maps:remove(From, Children), rev_children = maps:remove(Ref, RevChildren)}}
    end;
handle_info(Info, MState) ->
    ?LOG_INFO("Got not handled message ~p", [Info]),
    {noreply, MState}.

terminate(Reason, #mstate{ssh_daemon_pid = Pid}) ->
    %% Must release the data-transfer SSH port before supervisor restart
    %% (reload_services), otherwise the next init hits eaddrinuse.
    stop_ssh_daemon(Pid),
    wm_utils:terminate_msg(?MODULE, Reason);
terminate(Reason, _) ->
    wm_utils:terminate_msg(?MODULE, Reason).

code_change(_OldVsn, MState, _Extra) ->
    {ok, MState}.

%% ============================================================================
%% Implementation functions
%% ============================================================================

-spec parse_args(list(), #mstate{}) -> #mstate{}.
parse_args([], MState) ->
    MState;
parse_args([{simulation, true} | T], MState) ->
    parse_args(T, MState#mstate{simulation = true});
parse_args([{spool, Spool} | T], MState) ->
    parse_args(T, MState#mstate{spool = normalize_spool(Spool)});
parse_args([{_, _} | T], MState) ->
    parse_args(T, MState).

-spec ssh_daemon(string()) -> {ok, pid(), inet:port_number()} | {error, term()}.
ssh_daemon(Spool) ->
    ssh_daemon(Spool, ?SSH_DAEMON_RETRIES).

-spec ssh_daemon(string(), non_neg_integer()) -> {ok, pid(), inet:port_number()} | {error, term()}.
ssh_daemon(Spool, RetriesLeft) ->
    % TODO: use ssh daemon started by wm_ssh_server
    Port = wm_conf:g(data_transfer_ssh_port, {?DEFAULT_DATA_TRANSFER_PORT, integer}),
    ListenIP = resolve_listen_ip(),
    Options =
        [{id_string, "SWM/" ++ wm_utils:get_env("SWM_VERSION")},
         {subsystems, [wm_ssh_sftp_ext:subsystem_spec(Spool), wm_ssh_sftpd:subsystem_spec(Spool)]},
         {preferred_algorithms, ssh:default_algorithms()}
         | wm_ssh_key_cb:daemon_options(Spool)],
    case ssh:daemon(ListenIP, Port, Options) of
        {ok, Pid} ->
            BoundPort =
                case ssh:daemon_info(Pid) of
                    {ok, Info} ->
                        proplists:get_value(port, Info, Port);
                    _ ->
                        Port
                end,
            ?LOG_DEBUG("File-transfer SSH daemon started on ~p:~p (pid=~p, home+spool/job allowlist)",
                       [ListenIP, BoundPort, Pid]),
            {ok, Pid, BoundPort};
        {error, eaddrinuse} when RetriesLeft > 1 ->
            ?LOG_WARN("File-transfer SSH port ~p still in use; retrying (~p left)", [Port, RetriesLeft - 1]),
            timer:sleep(?SSH_DAEMON_RETRY_MS),
            ssh_daemon(Spool, RetriesLeft - 1);
        {error, Reason} = Error ->
            _ = Reason,
            ?LOG_ERROR("ssh:daemon(~p, ~p) failed: ~p", [ListenIP, Port, Reason]),
            Error
    end.

-spec resolve_listen_ip() -> inet:ip_address() | loopback | any.
resolve_listen_ip() ->
    case wm_conf:g(ssh_daemon_listen_ip, {default_ssh_listen_ip(), string}) of
        "loopback" ->
            loopback;
        "localhost" ->
            loopback;
        "127.0.0.1" ->
            {127, 0, 0, 1};
        "::1" ->
            {0, 0, 0, 0, 0, 0, 0, 1};
        "any" ->
            any;
        "0.0.0.0" ->
            any;
        IP when is_list(IP) ->
            case inet:parse_address(IP) of
                {ok, Addr} ->
                    Addr;
                {error, _} ->
                    ?LOG_ERROR("Invalid ssh_daemon_listen_ip ~p; using 127.0.0.1", [IP]),
                    {127, 0, 0, 1}
            end;
        Other ->
            _ = Other,
            ?LOG_ERROR("Invalid ssh_daemon_listen_ip ~p; using 127.0.0.1", [Other]),
            {127, 0, 0, 1}
    end.

%% Cloud job nodes often have no local global table yet (parent tunnel not up).
%% SWM_JOB_NODE_ROLE=main|compute => listen on the VNet NIC, not every interface.
-spec default_ssh_listen_ip() -> string().
default_ssh_listen_ip() ->
    case os:getenv("SWM_JOB_NODE_ROLE") of
        false ->
            "127.0.0.1";
        "" ->
            "127.0.0.1";
        _ ->
            inet:ntoa(wm_utils:vnet_listen_ip())
    end.

-spec normalize_spool(string()) -> string().
normalize_spool(Spool) when is_list(Spool) ->
    string:trim(Spool, trailing, "/");
normalize_spool(_) ->
    "".

%% Server SFTP has no chroot; paths must be absolute and under an allowlisted root.
-spec sftp_jail_path(file:filename(), string() | [string()]) ->
                        {ok, file:filename()} | {error, file:filename(), nonempty_string()}.
sftp_jail_path(Path, Roots) when is_list(Roots), Roots =/= [], is_list(hd(Roots)) ->
    case wm_path_jail:resolve([normalize_spool(R) || R <- Roots], "/", Path) of
        {ok, PathAbs} ->
            {ok, PathAbs};
        {error, outside} ->
            {error, Path, "path outside SFTP root"}
    end;
sftp_jail_path(Path, JailRoot) when is_list(JailRoot) ->
    sftp_jail_path(Path, [JailRoot]).

-spec stop_ssh_daemon(pid() | undefined) -> ok.
stop_ssh_daemon(undefined) ->
    ok;
stop_ssh_daemon(Pid) when is_pid(Pid) ->
    ?LOG_DEBUG("Stopping file-transfer SSH daemon ~p", [Pid]),
    %% OTP 29: ssh:stop_daemon/1 exits the caller if Pid is not alive.
    case is_process_alive(Pid) of
        false ->
            ok;
        true ->
            case ssh:stop_daemon(Pid) of
                ok ->
                    ok;
                {error, Reason} ->
                    _ = Reason,
                    ?LOG_WARN("Could not stop file-transfer SSH daemon ~p: ~p", [Pid, Reason]),
                    ok
            end
    end.

%% TODO: Fix spec
-spec parse_files(any(), file:filename() | [file:filename()]) -> [file:filename()].
parse_files(ServerRef, []) ->
    parse_files(ServerRef, [], []);
parse_files(ServerRef, <<>>) ->
    parse_files(ServerRef, [], []);
parse_files(ServerRef, [X | _] = File) when is_integer(X) ->
    parse_files(ServerRef, [File], []);
parse_files(ServerRef, [X | _] = Files) when is_list(X) ->
    parse_files(ServerRef, Files, []).

-spec parse_files(any(), file:filename() | [file:filename()], [file:filename()]) -> [file:filename()].
parse_files(_, [], Acc) ->
    Acc;
parse_files(ServerRef, [File | Files], Acc) ->
    case lists:suffix("/", File) of
        true ->
            %% Behave like Linux "cp -R": copy all files in directory w/o directory
            case ?MODULE:list_directory(ServerRef, File) of
                {ok, Xs} ->
                    Ys = lists:map(fun(X) -> filename:join(File, X) end, Xs),
                    parse_files(ServerRef, Files, Ys ++ Acc);
                _Otherwise ->
                    %% Preserve as is, process error later
                    parse_files(ServerRef, Files, [File | Acc])
            end;
        false ->
            case lists:member($*, File) of
                true ->
                    Ys = filelib:wildcard(File),
                    parse_files(ServerRef, Files, Ys ++ Acc);
                false ->
                    %% It must be just a regular file
                    parse_files(ServerRef, Files, [File | Acc])
            end
    end.

%% TODO: fix spec
-spec do_copy_files(any(), any(), [file:filename()], file:filename(), #{}) ->
                       ok | {error, file:filename(), nonempty_string()}.
do_copy_files(_, _, [], _, _) ->
    ok;
do_copy_files(SrcServerRef, DstServerRef, [File | Files], Destination, Opts) ->
    ?LOG_DEBUG("Transfer ~p to ~p [~1000p -> ~p]", [File, Destination, SrcServerRef, DstServerRef]),
    case ?MODULE:get_file_info(SrcServerRef, File) of
        {ok, Info = #file_info{type = symlink}} ->
            case filelib:is_regular(File) of
                true ->
                    case process_file(SrcServerRef, DstServerRef, File, Destination, Info, Opts) of
                        ok ->
                            do_copy_files(SrcServerRef, DstServerRef, Files, Destination, Opts);
                        Otherwise ->
                            Otherwise
                    end;
                false ->
                    case process_directory(SrcServerRef, DstServerRef, File, Destination, Info, Opts) of
                        {ok, Xs} ->
                            SubDestination = filename:join(Destination, filename:basename(File)),
                            SubFiles = lists:map(fun(X) -> filename:join(File, X) end, Xs),
                            case do_copy_files(SrcServerRef, DstServerRef, SubFiles, SubDestination, Opts) of
                                ok ->
                                    do_copy_files(SrcServerRef, DstServerRef, Files, Destination, Opts);
                                Otherwise ->
                                    Otherwise
                            end;
                        Otherwise ->
                            Otherwise
                    end
            end;
        {ok, Info = #file_info{type = regular}} ->
            case process_file(SrcServerRef, DstServerRef, File, Destination, Info, Opts) of
                ok ->
                    do_copy_files(SrcServerRef, DstServerRef, Files, Destination, Opts);
                Otherwise ->
                    Otherwise
            end;
        {ok, Info = #file_info{type = directory}} ->
            case process_directory(SrcServerRef, DstServerRef, File, Destination, Info, Opts) of
                {ok, Xs} ->
                    SubDestination = filename:join(Destination, filename:basename(File)),
                    SubFiles = lists:map(fun(X) -> filename:join(File, X) end, Xs),
                    case do_copy_files(SrcServerRef, DstServerRef, SubFiles, SubDestination, Opts) of
                        ok ->
                            do_copy_files(SrcServerRef, DstServerRef, Files, Destination, Opts);
                        Otherwise ->
                            Otherwise
                    end;
                Otherwise ->
                    Otherwise
            end;
        {error, File, Reason} = Error ->
            %% Optional per-task logs (stdout-taskN.log) may be absent if a rank
            %% never opened I/O; do not fail the whole job download for that.
            case is_optional_task_log(File) andalso is_enoent_reason(Reason) of
                true ->
                    ?LOG_DEBUG("Skip missing optional task log ~p: ~p", [File, Reason]),
                    do_copy_files(SrcServerRef, DstServerRef, Files, Destination, Opts);
                false ->
                    Error
            end
    end.

-spec open_destination(any(), file:filename(), #file_info{}, #{}) ->
                          {ok, file:io_device()} | {error, file:filename(), nonempty_string() | atom()}.
open_destination(_DstServerRef, DstFile, Info, Opts) ->
    case maps:get(operation, Opts) of
        download ->
            case note_download_bytes(Info#file_info.size) of
                ok ->
                    filelib:ensure_dir(DstFile),
                    wm_file_utils:open_download_destination(DstFile);
                {error, Reason} ->
                    {error, DstFile, Reason}
            end;
        upload ->
            ?MODULE:open_file(_DstServerRef, DstFile)
    end.

%% @doc Count one download against the per-file and total caps.
%% The counter lives in the transfer worker process.
-spec note_download_bytes(term()) -> ok | {error, string()}.
note_download_bytes(Size) when is_integer(Size), Size >= 0, Size =< ?MAX_DOWNLOAD_FILE_BYTES ->
    Used =
        case get(swm_download_bytes) of
            N when is_integer(N), N >= 0 ->
                N;
            _ ->
                0
        end,
    Total = Used + Size,
    case Total =< ?MAX_DOWNLOAD_TOTAL_BYTES of
        true ->
            put(swm_download_bytes, Total),
            ok;
        false ->
            {error, "download exceeds total size limit"}
    end;
note_download_bytes(Size) when is_integer(Size), Size > ?MAX_DOWNLOAD_FILE_BYTES ->
    {error, "download file exceeds size limit"};
note_download_bytes(_) ->
    {error, "invalid download size"}.

-spec is_optional_task_log(file:filename()) -> boolean().
is_optional_task_log(File) ->
    string:find(
        filename:basename(File), "-task")
    =/= nomatch.

-spec is_enoent_reason(term()) -> boolean().
is_enoent_reason(enoent) ->
    true;
is_enoent_reason(Reason) when is_list(Reason) ->
    string:find(Reason, "No such file or directory") =/= nomatch;
is_enoent_reason(_) ->
    false.

-spec do_delete_files(any(), [file:filename()]) -> ok.
do_delete_files(_, []) ->
    ok;
do_delete_files(ServerRef, [File | Files]) ->
    case ?MODULE:get_file_info(ServerRef, File) of
        {ok, #file_info{type = symlink}} ->
            case filelib:is_regular(File) of
                true ->
                    _ = ?MODULE:delete_file(ServerRef, File),
                    do_delete_files(ServerRef, Files);
                false ->
                    _ = ?MODULE:delete_directory(ServerRef, File),
                    do_delete_files(ServerRef, Files)
            end;
        {ok, #file_info{type = regular}} ->
            _ = ?MODULE:delete_file(ServerRef, File),
            do_delete_files(ServerRef, Files);
        {ok, #file_info{type = directory}} ->
            _ = ?MODULE:delete_directory(ServerRef, File),
            do_delete_files(ServerRef, Files)
    end.

%% ============================================================================
%% Files and directories operations
%% ============================================================================

%% TODO: fix spec
-spec process_file(any(), any(), file:filename(), file:filename(), #file_info{}, #{}) ->
                      ok | {error, file:filename(), nonempty_string()}.
process_file(SrcServerRef, DstServerRef, File, Destination, Info, Opts) ->
    SrcFile = File,
    DstFile = filename:join(Destination, filename:basename(File)),
    ?LOG_DEBUG("Process transferring of ~p --> ~p | file info: ~1000p", [File, DstFile, Info]),
    {St, Result} =
        wm_utils:do(#file{},
                    [fun(St) ->
                        ?LOG_DEBUG("Process file: md5sum source ~p", [SrcFile]),
                        case ?MODULE:md5sum(SrcServerRef, SrcFile) of
                            {ok, Hash} ->
                                St#file{src_md5_sum = Hash};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        ?LOG_DEBUG("Process file: md5sum destination ~p", [DstFile]),
                        case ?MODULE:md5sum(DstServerRef, DstFile) of
                            {ok, Hash} ->
                                St#file{dst_md5_sum = Hash};
                            _ ->
                                St
                        end
                     end,
                     fun (St = #file{src_md5_sum = Hash, dst_md5_sum = Hash}) ->
                             Bytes = Info#file_info.size,
                             gen_server:cast(?MODULE, {just_transfered, maps:get(ref, Opts), Bytes}),
                             {break, {St, ok}};
                         (St) ->
                             St
                     end,
                     fun(St) ->
                        ?LOG_DEBUG("Process file: open source ~p", [SrcFile]),
                        case ?MODULE:open_file(SrcServerRef, SrcFile) of
                            {ok, Fd} ->
                                St#file{src_fd = Fd};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        ?LOG_DEBUG("Process file: open destination ~p", [DstFile]),
                        case open_destination(DstServerRef, DstFile, Info, Opts) of
                            {ok, Fd} ->
                                St#file{dst_fd = Fd};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        %% Download destinations keep the control-plane owner and mode.
                        %% Remote uid, gid, and mode are not applied locally.
                        case maps:get(operation, Opts) of
                            download ->
                                St;
                            upload ->
                                ?LOG_DEBUG("Process file: set info ~p", [DstFile]),
                                case ?MODULE:set_file_info(DstServerRef, DstFile, Info) of
                                    ok ->
                                        St;
                                    Otherwise ->
                                        {break, {St, Otherwise}}
                                end
                        end
                     end,
                     fun(St = #file{src_fd = SrcFd, dst_fd = DstFd}) ->
                        Size = Info#file_info.size,
                        ?LOG_DEBUG("Process file: copy ~p -> ~p", [SrcFile, DstFile]),
                        case copy_file(SrcServerRef, DstServerRef, SrcFd, DstFd, Size, Opts) of
                            ok ->
                                St;
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        ?LOG_DEBUG("Process file: final md5sum ~p", [DstFile]),
                        case ?MODULE:md5sum(DstServerRef, DstFile) of
                            {ok, Hash} ->
                                St#file{dst_md5_sum = Hash};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun (St = #file{src_md5_sum = Hash, dst_md5_sum = Hash}) ->
                             {St, ok};
                         (St = #file{src_md5_sum = SrcHash, dst_md5_sum = DstHash}) ->
                             {St,
                              {error,
                               File,
                               io_lib:format("Checksum mismatch, source file ~p (~p) and destination file ~p (~p)",
                                             [SrcFile, SrcHash, DstFile, DstHash])}}
                     end]),
    %% Add opration to history
    gen_server:cast(?MODULE,
                    {just_processed,
                     maps:get(ref, Opts),
                     #{entity => file,
                       state => just_copied,
                       file => DstFile}}),
    wm_utils:do(St,
                [fun (X = #file{src_fd = undefined}) ->
                         X;
                     (X = #file{src_fd = Fd}) ->
                         ok = ?MODULE:close_file(SrcServerRef, Fd),
                         X
                 end,
                 fun (X = #file{dst_fd = undefined}) ->
                         X;
                     (X = #file{dst_fd = Fd}) ->
                         ok = ?MODULE:close_file(DstServerRef, Fd),
                         X
                 end]),
    Result.

%% TODO: fix spec
-spec process_directory(any(), any(), file:filename(), file:filename(), #file_info{}, #{}) ->
                           {ok, [file:filename()]} | {error, file:filename(), nonempty_string()}.
process_directory(SrcServerRef, DstServerRef, File, Destination, Info, Opts) ->
    SrcFile = File,
    DstFile = filename:join(Destination, filename:basename(File)),
    {St, Result} =
        wm_utils:do(#directory{},
                    [fun(St) ->
                        case ?MODULE:create_directory(DstServerRef, DstFile) of
                            ok ->
                                %% Add opration to history
                                gen_server:cast(?MODULE,
                                                {just_processed,
                                                 maps:get(ref, Opts),
                                                 #{entity => dir,
                                                   state => just_created,
                                                   file => DstFile}}),
                                St;
                            exist ->
                                %% Add opration to history
                                gen_server:cast(?MODULE,
                                                {just_processed,
                                                 maps:get(ref, Opts),
                                                 #{entity => dir,
                                                   state => alredy_exist,
                                                   file => DstFile}}),
                                St;
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        case ?MODULE:set_file_info(SrcServerRef, DstFile, Info) of
                            ok ->
                                St;
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        case ?MODULE:list_directory(SrcServerRef, SrcFile) of
                            {ok, Files} ->
                                St#directory{src_dir_list = Files};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        case ?MODULE:list_directory(DstServerRef, DstFile) of
                            {ok, Files} ->
                                St#directory{dst_dir_list = Files};
                            Otherwise ->
                                {break, {St, Otherwise}}
                        end
                     end,
                     fun(St) ->
                        case maps:get(delete, Opts, false) of
                            true ->
                                St;
                            false ->
                                {break, {St, ok}}
                        end
                     end,
                     fun(St = #directory{src_dir_list = SrcFiles, dst_dir_list = DstFiles}) ->
                        Diff =
                            sets:to_list(
                                sets:subtract(
                                    sets:from_list(DstFiles), sets:from_list(SrcFiles))),
                        lists:map(fun(Filename) ->
                                     File4Delete = filename:join(DstFile, filename:basename(Filename)),
                                     case ?MODULE:get_file_info(DstServerRef, File4Delete) of
                                         {ok, #file_info{type = symlink}} ->
                                             case ?MODULE:delete_file(DstServerRef, File4Delete) of
                                                 ok ->
                                                     ok;
                                                 Otherwise ->
                                                     Otherwise
                                             end;
                                         {ok, #file_info{type = regular}} ->
                                             case ?MODULE:delete_file(DstServerRef, File4Delete) of
                                                 ok ->
                                                     ok;
                                                 Otherwise ->
                                                     Otherwise
                                             end;
                                         {ok, #file_info{type = directory}} ->
                                             case ?MODULE:delete_directory(DstServerRef, File4Delete) of
                                                 ok ->
                                                     ok;
                                                 Otherwise ->
                                                     Otherwise
                                             end;
                                         {ok, #file_info{type = Type}} ->
                                             {error, File4Delete, io_lib:format("File type ~p not supported", [Type])};
                                         Otherwise ->
                                             Otherwise
                                     end
                                  end,
                                  Diff),
                        {St, ok}
                     end]),
    case Result of
        ok ->
            {ok, St#directory.src_dir_list};
        Otherwise ->
            Otherwise
    end.

-spec copy_file(pid() | atom() | {atom(), node()},
                pid() | atom() | {atom(), node()},
                binary() | file:io_device(),
                binary() | file:io_device(),
                pos_integer(),
                #{}) ->
                   ok | {error, term()}.
copy_file(SrcServerRef, DstServerRef, SrcFd, DstFd, Size, Opts) ->
    case maps:get(operation, Opts) of
        upload ->
            %% Copy from local node to remote
            {_ConnectionRef, Pid, _Spool} = DstServerRef,
            upload_file(Pid, SrcFd, DstFd, Size, Opts);
        download ->
            %% Copy from remote node to local
            {_ConnectionRef, Pid, _Spool} = SrcServerRef,
            download_file(Pid, SrcFd, DstFd, Size, Opts)
    end.

-spec upload_file(pid() | atom() | {atom(), node()},
                  binary() | file:io_device(),
                  binary() | file:io_device(),
                  pos_integer(),
                  #{}) ->
                     ok | {error, term()}.
upload_file(ServerRef, SrcFd, DstFd, _Size, Opts) ->
    send_async_write(ServerRef, SrcFd, DstFd, Opts, 0).

-spec send_async_write(pid() | atom() | {atom(), node()},
                       binary() | file:io_device(),
                       binary() | file:io_device(),
                       #{},
                       pos_integer()) ->
                          ok | {error, term()}.
send_async_write(ServerRef, SrcFd, DstFd, Opts, Pos) ->
    case file:read(SrcFd, ?BUF_SIZE) of
        eof ->
            ok;
        {ok, Data} ->
            case ssh_sftp:apwrite(ServerRef, DstFd, Pos, Data) of
                {async, Ref} ->
                    Bytes = byte_size(Data),
                    case receive_async_write(Ref, Opts, Bytes) of
                        ok ->
                            NextPos = Pos + Bytes,
                            send_async_write(ServerRef, SrcFd, DstFd, Opts, NextPos);
                        Error ->
                            Error
                    end;
                Error ->
                    Error
            end;
        Error ->
            Error
    end.

-spec receive_async_write(term(), #{}, pos_integer()) -> ok | {error, term()}.
receive_async_write(Ref, Opts, Bytes) ->
    receive
        {async_reply, Ref, ok} ->
            gen_server:cast(?MODULE, {just_transfered, maps:get(ref, Opts), Bytes}),
            ok;
        {async_reply, Ref, {error, _} = Error} ->
            Error
    after 5000 ->
        {error, receive_write_timeout}
    end.

-spec download_file(pid() | atom() | {atom(), node()},
                    binary() | file:io_device(),
                    binary() | file:io_device(),
                    pos_integer(),
                    #{}) ->
                       ok | {error, term()}.
download_file(ServerRef, SrcFd, DstFd, Size, Opts) ->
    send_async_read(ServerRef, SrcFd, DstFd, Size, Opts, 0).

-spec send_async_read(pid() | atom() | {atom(), node()},
                      binary() | file:io_device(),
                      binary() | file:io_device(),
                      pos_integer(),
                      #{},
                      pos_integer()) ->
                         ok | {error, term()}.
send_async_read(_, _, _, Size, _, Pos) when Size =< 0 orelse Size < Pos - ?BUF_SIZE ->
    ok;
send_async_read(ServerRef, SrcFd, DstFd, Size, Opts, Pos) ->
    case ssh_sftp:apread(ServerRef, SrcFd, Pos, ?BUF_SIZE) of
        {async, Ref} ->
            case receive_async_read(DstFd, Opts, Ref) of
                eof ->
                    ok;
                ok ->
                    send_async_read(ServerRef, SrcFd, DstFd, Size, Opts, Pos + ?BUF_SIZE);
                Error ->
                    Error
            end;
        Error ->
            Error
    end.

-spec receive_async_read(pid() | atom() | {atom(), node()}, #{}, term()) -> ok | eof | {error, term()}.
receive_async_read(DstFd, Opts, Ref) ->
    receive
        {async_reply, Ref, eof} ->
            eof;
        {async_reply, Ref, {ok, Data}} ->
            case file:write(DstFd, Data) of
                ok ->
                    Bytes = byte_size(Data),
                    ok = gen_server:cast(?MODULE, {just_transfered, maps:get(ref, Opts), Bytes}),
                    ok;
                Error ->
                    Error
            end;
        {async_reply, Ref, {error, _} = Error} ->
            Error
    after 5000 ->
        {error, receive_read_timeout}
    end.

%% ============================================================================
%% Auxiliary
%% ============================================================================

-spec with_connection(string(), #{}, fun((...) -> term())) -> {error, any(), nonempty_string()} | term().
with_connection(Node, Opts, Fun) ->
    Username = maps:get(username, Opts, wm_posix_utils:get_current_user()),
    Spool = normalize_spool(maps:get(spool, Opts, maps:get(user_dir, Opts, wm_utils:get_env("SWM_SPOOL")))),
    %% Legacy callers passed secure/host as user_dir; use parent spool.
    Spool2 =
        case filename:basename(Spool) of
            "host" ->
                filename:dirname(
                    filename:dirname(Spool));
            _ ->
                Spool
        end,
    case resolve_sftp_roots(Username, Spool2, Opts) of
        {ok, Roots} ->
            Port = maps:get(port, Opts, get_port()),
            with_ssh_connection(Port, Node, Username, Spool2, Roots, Fun);
        {error, Reason} ->
            {error, Node, io_lib:format("Cannot resolve SFTP allowlist for user ~p: ~p", [Username, Reason])}
    end.

-spec resolve_sftp_roots(string(), string(), #{}) -> {ok, [string()]} | {error, term()}.
resolve_sftp_roots(Username, Spool, Opts) ->
    Home =
        case maps:get(jail_root, Opts, undefined) of
            Root when is_list(Root), Root =/= "" ->
                {ok, normalize_spool(Root)};
            _ ->
                wm_posix_utils:get_user_home(Username)
        end,
    case Home of
        {ok, HomeDir} ->
            JobRoot = filename:join([Spool, ?REMOTE_USER_DIR_NAME]),
            {ok, [HomeDir, JobRoot]};
        Error ->
            Error
    end.

-spec with_ssh_connection(pos_integer(), string(), string(), string(), [string()], fun((...) -> term())) ->
                             {error, any(), nonempty_string()} | term().
with_ssh_connection(Port, Node, Username, Spool, Roots, Fun) ->
    ConnectOpts = [{preferred_algorithms, ssh:default_algorithms()} | wm_ssh_key_cb:client_options(Spool, Username)],
    case ssh:connect(Node, Port, ConnectOpts, _Timeout = 5000) of
        {ok, ConnectionRef} ->
            case ssh_sftp:start_channel(ConnectionRef) of
                {ok, Pid} ->
                    Result = Fun(_ServerRef = {ConnectionRef, Pid, Roots}),
                    ok = ssh_sftp:stop_channel(Pid),
                    ok = ssh:close(ConnectionRef),
                    Result;
                {error, Reason} ->
                    ok = ssh:close(ConnectionRef),
                    {error, Node, io_lib:format("Connection via SSH to ~p:~p failed: ~p", [Node, Port, Reason])}
            end;
        {error, Reason} ->
            {error, Node, io_lib:format("Connection via SSH to remote node ~p failed due ~p", [Node, Reason])}
    end.

-spec new() -> {pos_integer(), [term()]}.
new() ->
    {0, wm_priority_queue:new()}.

-spec in(pos_integer(), term(), {pos_integer(), [term()]}) -> {pos_integer(), [term()]}.
in(Priority, Value, {Len, Q}) ->
    {Len + 1, wm_priority_queue:insert({-1 * Priority, wm_utils:timestamp(), Value}, Q)}.

-spec out({pos_integer(), [term()]}) -> {term(), {pos_integer(), [term()]}} | {pos_integer(), [term()]}.
out({Len, Q}) ->
    case wm_priority_queue:find_min(Q) of
        empty ->
            new();
        {_, _, Value} ->
            {Value, {Len - 1, wm_priority_queue:delete_min(Q)}}
    end.

-spec delete(fun((term()) -> boolean()), {pos_integer(), [term()]}) -> {pos_integer(), [term()]}.
delete(Fun, {_Len, Q}) ->
    WrapperFun = fun({_, _, X}) -> Fun(X) end,
    {length(Q), wm_priority_queue:filter(WrapperFun, Q)}.

-spec do_upload_file_sftp(string(), integer(), string(), string(), string()) -> ok | {error, term()}.
do_upload_file_sftp(RemoteHost, Port, LocalFilePath, RemoteFilePath, SshUserDir) ->
    %% Same known_hosts-only policy as the provisioning readiness check.
    ProvOpts = wm_ssh_client:password_options("root", "", SshUserDir),
    {ok, ConnRef} = ssh:connect(RemoteHost, Port, ProvOpts),
    {ok, Channel} = ssh_sftp:start_channel(ConnRef),
    Result =
        case wm_utils:read_file(LocalFilePath, [binary]) of
            {ok, Data} ->
                case ssh_sftp:write_file(Channel, RemoteFilePath, Data) of
                    ok ->
                        ?LOG_DEBUG("File uploaded successfully to ~s:~s", [RemoteHost, RemoteFilePath]);
                    {error, no_such_file} ->
                        ?LOG_ERROR("Failed to upload file, remote path not found: ~p", [RemoteFilePath]),
                        {error, not_ready};
                    {error, Reason} ->
                        ?LOG_ERROR("Failed to upload file: ~p", [Reason]),
                        {error, Reason}
                end;
            {error, enoent} ->
                ?LOG_ERROR("No such local file: ~p", [LocalFilePath]),
                {error, {worker_not_found, LocalFilePath}};
            {error, Reason} ->
                ?LOG_ERROR("Cannot read local file ~p: ~p", [LocalFilePath, Reason]),
                {error, Reason}
        end,
    ssh_sftp:stop_channel(Channel),
    ssh:close(ConnRef),
    Result.
