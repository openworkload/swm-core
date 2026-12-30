-module(wm_cert).

-export([create/3, issue_node_cert/3, remove_user_identity/1, get_uid/1, profile/1, profile_from_der/1]).
-export([tls_crl_options/1, crl_verify_fun/3, ensure_cluster_crl/1, cert_name_ok/1]).

-include_lib("public_key/include/public_key.hrl").
-include_lib("public_key/include/OTP-PUB-KEY.hrl").

-export_type([cert_profile/0]).

-type cert_profile() :: node | user | legacy.

-define(OPENSSL, "openssl").
-define(SSH_KEYGEN, "ssh-keygen").
-define(SECUREDIR, "secure").
-define(USERSDIR, "users").
-define(CAGRIDDIR, "grid").
-define(CACLUSTERDIR, "cluster").
-define(ENV_SPOOL, "SWM_SPOOL").
-define(ENV_UNIT, "SWM_UNIT_NAME").
-define(ENV_ORG, "SWM_ORG_NAME").
-define(ENV_LOCALITY, "SWM_LOCALITY").
-define(ENV_COUNTRY, "SWM_COUNTRY").
-define(ENV_EMAIL, "SWM_ADMIN_EMAIL").

-record(dn,
        {commonName :: string(),
         organizationalUnitName :: string(),
         organizationName :: string(),
         localityName :: string(),
         countryName :: string(),
         emailAddress :: string(),
         id :: string()}).

%TODO Put IDs of grid, cluster and node into there CA/certificates

%% ============================================================================
%% API functions
%% ============================================================================

%% @doc Create a root (grid) CA to sign intermediate (cluster) CAs
-spec create(atom(), string(), string()) -> ok | {error, string()}.
create(Kind, ID, Name) ->
    case cert_name_ok(ID) andalso (Kind =:= host orelse cert_name_ok(Name)) of
        false ->
            {error, "invalid certificate name"};
        true ->
            create_checked(Kind, ID, Name)
    end.

-spec create_checked(atom(), string(), string()) -> ok.
create_checked(grid, GridID, _) ->
    create_grid_ca(GridID);
create_checked(cluster, ClusterID, Name) ->
    create_cluster_ca(ClusterID, Name);
create_checked(node, NodeID, Name) ->
    create_node_cert(NodeID, Name);
create_checked(user, UserID, Name) ->
    create_user_cert(UserID, Name);
create_checked(host, _, Name) ->
    create_host_key(Name).

%% Names and ids become path segments and DNS SAN values.
-spec cert_name_ok(term()) -> boolean().
cert_name_ok(Name) when is_list(Name), Name =/= "", length(Name) =< 253 ->
    case string:find(Name, "..") of
        nomatch ->
            re:run(Name, "^[A-Za-z0-9][A-Za-z0-9._-]*$", [{capture, none}]) =:= match;
        _ ->
            false
    end;
cert_name_ok(_) ->
    false.

%% @doc Delete secure/users/<Name>/ after the user row is removed.
-spec remove_user_identity(string()) -> ok | {error, term()}.
remove_user_identity(Name) when is_list(Name) ->
    case wm_posix_utils:validate_username(Name) of
        {error, bad_username} = Err ->
            Err;
        ok ->
            case os:getenv(?ENV_SPOOL) of
                Spool when is_list(Spool), Spool =/= "" ->
                    Dir = filename:join([Spool, secure_dirname(), users_dirname(), Name]),
                    case file:del_dir_r(Dir) of
                        ok ->
                            ok;
                        {error, enoent} ->
                            ok;
                        {error, Reason} ->
                            {error, Reason}
                    end;
                _ ->
                    {error, spool_unset}
            end
    end;
remove_user_identity(_) ->
    {error, bad_username}.

-spec get_uid(term()) -> string().
get_uid(Cert) ->
    do_get_altname(Cert).

%% @doc Certificate profile from extendedKeyUsage.
%% node = clientAuth+serverAuth; user = clientAuth only; legacy = no EKU (old installs).
-spec profile(#'OTPCertificate'{}) -> cert_profile().
profile(#'OTPCertificate'{} = Cert) ->
    profile_from_ekus(cert_ekus(Cert)).

%% Chain is node <- cluster <- grid. Depth 3 rejects deeper forged chains.
-define(TLS_CHAIN_DEPTH, 3).

%% @doc TLS options that bound chain depth and check the cluster CRL.
%% OTP crl_check cannot be used: ssl_crl_hash_dir crashes on the subjectAltName
%% DN attribute, and ssl_crl needs the grid root when only the cluster CA is trusted.
-spec tls_crl_options(string()) -> [tuple()].
tls_crl_options(CaFile) ->
    ClusterDir = filename:dirname(CaFile),
    _ = ensure_cluster_crl(ClusterDir),
    CrlFile = filename:join(ClusterDir, "crl.pem"),
    [{depth, ?TLS_CHAIN_DEPTH}, {verify_fun, {fun ?MODULE:crl_verify_fun/3, {CaFile, CrlFile}}}].

%% @doc ssl verify_fun that rejects peer certificates revoked by the cluster CRL.
-spec crl_verify_fun(term(),
                     {bad_cert, term()} | {extension, term()} | valid | valid_peer,
                     {string(), string()}) ->
                        {valid | unknown, term()} | {fail, term()}.
crl_verify_fun(_Cert, {bad_cert, _} = Reason, _State) ->
    {fail, Reason};
crl_verify_fun(_Cert, {extension, _}, State) ->
    {unknown, State};
crl_verify_fun(_Cert, valid, State) ->
    {valid, State};
crl_verify_fun(Cert, valid_peer, {CaFile, CrlFile} = State) ->
    case crl_status(Cert, CaFile, CrlFile) of
        valid ->
            {valid, State};
        Reason ->
            {fail, Reason}
    end.

-spec crl_status(term(), string(), string()) -> valid | {bad_cert, term()}.
crl_status(Cert, CaFile, CrlFile) ->
    try
        {ok, CrlPem} = file:read_file(CrlFile),
        [{'CertificateList', CrlDer, not_encrypted}] = public_key:pem_decode(CrlPem),
        Crl = public_key:der_decode('CertificateList', CrlDer),
        {ok, CaPem} = file:read_file(CaFile),
        Cas = [public_key:pkix_decode_cert(Der, otp) || {'Certificate', Der, _} <- public_key:pem_decode(CaPem)],
        [Ca | _] = [C || C <- Cas, public_key:pkix_is_issuer(Cert, C), public_key:pkix_crl_verify(CrlDer, C)],
        IssuerFun = fun(_DP, _Crl, _Issuer, Trusted) -> {ok, Trusted, []} end,
        public_key:pkix_crls_validate(Cert,
                                      [{public_key:pkix_dist_point(Cert), {CrlDer, Crl}}],
                                      [{issuer_fun, {IssuerFun, Ca}}, {undetermined_details, true}])
    catch
        _:_ ->
            {bad_cert, {revocation_status_undetermined, no_valid_crl}}
    end.

%% @doc Write cluster crl.pem used by TLS.
%% Regenerates when the cluster CA key is present. Job nodes reuse a shipped CRL.
-spec ensure_cluster_crl(string()) -> ok | {error, term()}.
ensure_cluster_crl(ClusterDir) ->
    Key = filename:join([ClusterDir, "private", "key.pem"]),
    Cnf = filename:join(ClusterDir, "ca.cnf"),
    Crl = filename:join(ClusterDir, "crl.pem"),
    case filelib:is_regular(Key) andalso filelib:is_regular(Cnf) of
        true ->
            SecureDir = filename:dirname(ClusterDir),
            %% Replace atomically so concurrent handshakes never read a partial CRL.
            Tmp = Crl ++ "." ++ os:getpid() ++ "." ++ integer_to_list(erlang:unique_integer([positive])),
            case run_openssl(["ca", "-batch", "-config", Cnf, "-gencrl", "-crldays", "365", "-out", Tmp],
                             [{"ROOTDIR", SecureDir}])
            of
                ok ->
                    file:rename(Tmp, Crl);
                {error, Reason} ->
                    _ = file:delete(Tmp),
                    {error, Reason}
            end;
        false ->
            case filelib:is_regular(Crl) of
                true ->
                    ok;
                false ->
                    {error, crl_missing}
            end
    end.

-spec run_openssl([string()], [{string(), string()}]) -> ok | {error, term()}.
run_openssl(Args, Env) ->
    case openssl_output(Args, Env) of
        {ok, _} ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.

-spec openssl_output([string()], [{string(), string()}]) -> {ok, string()} | {error, term()}.
openssl_output(Args, Env) ->
    case os:find_executable(?OPENSSL) of
        false ->
            {error, openssl_missing};
        Exe ->
            Port =
                open_port({spawn_executable, Exe},
                          [stream, eof, exit_status, stderr_to_stdout, {args, Args}, {env, Env}]),
            collect_port(Port, [])
    end.

-spec collect_port(port(), [string()]) -> {ok, string()} | {error, term()}.
collect_port(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect_port(Port, [Data | Acc]);
        {Port, eof} ->
            receive
                {Port, {exit_status, 0}} ->
                    {ok, lists:flatten(lists:reverse(Acc))};
                {Port, {exit_status, Status}} ->
                    {error, {openssl_exit, Status, lists:flatten(lists:reverse(Acc))}}
            after 5000 ->
                {error, openssl_timeout}
            end
    after 15000 ->
        {error, openssl_timeout}
    end.

-spec profile_from_der(binary()) -> cert_profile().
profile_from_der(CertDer) when is_binary(CertDer) ->
    profile(public_key:pkix_decode_cert(CertDer, otp)).

%% ============================================================================
%% Implementation functions
%% ============================================================================

-spec create_grid_ca(string()) -> ok.
create_grid_ca(GridID) ->
    SpoolDir = ask("Spool directory", ?ENV_SPOOL),
    SecureDir = filename:join([SpoolDir, secure_dirname()]),
    Request = req_cnf(ask_ca_dn(GridID, cagrid_dirname()), SecureDir),
    ok = filelib:ensure_dir(SecureDir),
    create_rnd(SpoolDir, secure_dirname()),
    create_ca_dir(SecureDir, cagrid_dirname(), ca_cnf(cagrid_dirname())),
    create_self_signed_cert(SecureDir, ?OPENSSL, cagrid_dirname(), Request).

-spec create_cluster_ca(string(), string()) -> atom().
create_cluster_ca(ClusterID, Name) ->
    SpoolDir = ask("Spool directory", ?ENV_SPOOL),
    SecureDir = filename:join([SpoolDir, secure_dirname()]),
    RootCADir = filename:join([SecureDir, cagrid_dirname()]),
    CADir = filename:join([SecureDir, Name]),
    CnfFile = filename:join([CADir, "req.cnf"]),
    KeyFile = filename:join([CADir, "private", "key.pem"]),
    ReqFile = filename:join([CADir, "req.pem"]),
    CertFile = filename:join([CADir, "cert.pem"]),
    Request = req_cnf(ask_ca_dn(ClusterID, Name), CADir),
    create_ca_dir(SecureDir, Name, ca_cnf(Name)),
    create_rnd(SpoolDir, secure_dirname()),
    file:write_file(CnfFile, Request),
    create_req(SecureDir, ?OPENSSL, CnfFile, KeyFile, ReqFile),
    Result = sign_req(SecureDir, ?OPENSSL, RootCADir, "ca_cert", ReqFile, CertFile),
    remove_rnd(SpoolDir, secure_dirname()),
    Result.

-spec create_node_cert(string(), string()) -> atom().
create_node_cert(NodeID, CommonName) ->
    SpoolDir = ask("Spool directory", ?ENV_SPOOL),
    SecureDir = filename:join([SpoolDir, secure_dirname()]),
    KeysDir = filename:join([SecureDir, "node"]),
    CnfFile = filename:join([KeysDir, "req.cnf"]),
    KeyFile = filename:join([KeysDir, "key.pem"]),
    ReqFile = filename:join([KeysDir, "req.pem"]),
    CertFile = filename:join([KeysDir, "cert.pem"]),
    CADir = filename:join([SecureDir, cacluster_dirname()]),
    Request = req_cnf(ask_ca_dn(NodeID, CommonName), KeysDir),
    ok = filelib:ensure_dir(KeysDir),
    create_dirs(SecureDir, ["node"]),
    create_rnd(SecureDir, "node"),
    file:write_file(CnfFile, Request),
    create_req(SecureDir, ?OPENSSL, CnfFile, KeyFile, ReqFile),
    Result = sign_req(SecureDir, ?OPENSSL, CADir, "node_cert", ReqFile, CertFile, dns_sans(CommonName)),
    remove_rnd(SecureDir, "node"),
    Result.

%% @doc Issue a node certificate into DestDir without replacing the local node identity.
%% DestDir receives cert.pem and key.pem. Uses SWM_SPOOL and DN env vars; never reads stdin.
-spec issue_node_cert(string(), string(), string()) -> ok | {error, term()}.
issue_node_cert(DestDir, NodeID, CommonName)
    when is_list(DestDir), is_list(NodeID), is_list(CommonName), NodeID =/= "", CommonName =/= "" ->
    case cert_name_ok(NodeID) andalso cert_name_ok(CommonName) of
        false ->
            {error, bad_name};
        true ->
            issue_node_cert_checked(DestDir, NodeID, CommonName)
    end;
issue_node_cert(_, _, _) ->
    {error, badarg}.

-spec issue_node_cert_checked(string(), string(), string()) -> ok | {error, term()}.
issue_node_cert_checked(DestDir, NodeID, CommonName) ->
    case os:getenv(?ENV_SPOOL) of
        SpoolDir when is_list(SpoolDir), SpoolDir =/= "" ->
            SecureDir = filename:join([SpoolDir, secure_dirname()]),
            CADir = filename:join([SecureDir, cacluster_dirname()]),
            KeyFile = filename:join([DestDir, "key.pem"]),
            ReqFile = filename:join([DestDir, "req.pem"]),
            CertFile = filename:join([DestDir, "cert.pem"]),
            CnfFile = filename:join([DestDir, "req.cnf"]),
            try
                ok = filelib:ensure_dir(filename:join(DestDir, "cert.pem")),
                create_rnd(SecureDir, "node"),
                DN = env_dn(NodeID, CommonName),
                ok = file:write_file(CnfFile, req_cnf(DN, DestDir)),
                create_req(SecureDir, ?OPENSSL, CnfFile, KeyFile, ReqFile),
                sign_req(SecureDir, ?OPENSSL, CADir, "node_cert", ReqFile, CertFile, dns_sans(CommonName)),
                _ = file:change_mode(KeyFile, 8#600),
                _ = file:change_mode(CertFile, 8#644),
                remove_rnd(SecureDir, "node"),
                ok
            catch
                _:Reason ->
                    {error, Reason}
            end;
        _ ->
            {error, spool_unset}
    end.

-spec create_user_cert(string(), string()) -> atom().
create_user_cert(UserID, Name) ->
    SpoolDir = ask("Spool directory", ?ENV_SPOOL),
    create_cert(SpoolDir, Name, UserID, users_dirname()).

-spec create_host_key(string) -> atom().
create_host_key(Name) ->
    SpoolDir = ask("Spool directory", ?ENV_SPOOL),
    SecureDir = filename:join([SpoolDir, secure_dirname()]),
    KeysDir = filename:join([SecureDir, Name]),
    RSAKey = filename:join([KeysDir, "ssh_host_rsa_key"]),
    ECDSAKey = filename:join([KeysDir, "ssh_host_ecdsa_key"]),
    ED25519Key = filename:join([KeysDir, "ssh_host_ed25519_key"]),
    case filelib:ensure_dir(KeysDir) of
        ok ->
            create_dirs(SecureDir, [Name]),
            generate_host_key(KeysDir, ?SSH_KEYGEN, "rsa", RSAKey),
            generate_host_key(KeysDir, ?SSH_KEYGEN, "ecdsa", ECDSAKey),
            generate_host_key(KeysDir, ?SSH_KEYGEN, "ed25519", ED25519Key);
        {error, eacces} ->
            io:format(standard_error, "No access to ~p~n", [KeysDir])
    end.


%% ============================================================================
%% Auxiliary functions
%% ============================================================================

-spec create_cert(string(), string(), string(), string()) -> atom().
create_cert(SpoolDir, Name, ID, DirName) ->
    SecureDir = filename:join([SpoolDir, secure_dirname()]),
    ParentDir = filename:join([SecureDir, DirName]),
    KeysDir = filename:join([ParentDir, Name]),
    CnfFile = filename:join([KeysDir, "req.cnf"]),
    KeyFile = filename:join([KeysDir, "key.pem"]),
    ReqFile = filename:join([KeysDir, "req.pem"]),
    CertFile = filename:join([KeysDir, "cert.pem"]),
    CADir = filename:join([SecureDir, cacluster_dirname()]),
    Request = req_cnf(ask_ca_dn(ID, Name), KeysDir),
    create_dirs(SecureDir, [users_dirname()]),
    filelib:ensure_dir(KeysDir),
    create_dirs(ParentDir, [Name]),
    create_rnd(ParentDir, Name),
    file:write_file(CnfFile, Request),
    create_req(SecureDir, ?OPENSSL, CnfFile, KeyFile, ReqFile),
    Result = sign_req(SecureDir, ?OPENSSL, CADir, "user_cert", ReqFile, CertFile, dns_sans(Name)),
    remove_rnd(ParentDir, Name),
    Result.

-spec ask(string(), string()) -> string().
ask(Name, DefaultEnv) ->
    case os:getenv(DefaultEnv) of
        X when X == false; X == [] ->
            wm_utils:trail_newline(
                io:get_line(Name ++ ": "));
        Value ->
            Value
    end.

-spec env_or(string(), string()) -> string().
env_or(Name, Default) ->
    case os:getenv(Name) of
        false ->
            Default;
        "" ->
            Default;
        Value ->
            Value
    end.

-spec env_dn(string(), string()) -> #dn{}.
env_dn(ID, CommonName) ->
    #dn{commonName = CommonName,
        id = ID,
        organizationalUnitName = env_or(?ENV_UNIT, "swm"),
        organizationName = env_or(?ENV_ORG, "swm"),
        localityName = env_or(?ENV_LOCALITY, "local"),
        countryName = env_or(?ENV_COUNTRY, "US"),
        emailAddress = env_or(?ENV_EMAIL, "admin@localhost")}.

-spec ask_ca_dn(string(), string()) -> #dn{}.
ask_ca_dn(ID, CommonName) ->
    #dn{commonName = CommonName,
        id = ID,
        organizationalUnitName = ask("Organizational Unit Name", ?ENV_UNIT),
        organizationName = ask("Organization Name", ?ENV_ORG),
        localityName = ask("Locality Name", ?ENV_LOCALITY),
        countryName = ask("Country Name", ?ENV_COUNTRY),
        emailAddress = ask("Email Address", ?ENV_EMAIL)}.

-spec create_self_signed_cert(string(), string(), string(), list()) -> ok.
create_self_signed_cert(SecureDir, OpenSSLCmd, CAName, Cnf) ->
    CADir = filename:join([SecureDir, CAName]),
    CnfFile = filename:join([CADir, "req.cnf"]),
    KeyFile = filename:join([CADir, "private", "key.pem"]),
    CertFile = filename:join([CADir, "cert.pem"]),
    %% req -x509 uses -extensions / x509_extensions (not req_extensions).
    %% OpenSSL 3 rejects roots that lack basicConstraints CA:TRUE (verify error 79).
    FullCnf =
        [Cnf,
         "\n"
         "[ca_cert]\n"
         "basicConstraints       = critical,CA:true\n"
         "keyUsage               = critical,keyCertSign,cRLSign\n"
         "subjectKeyIdentifier   = hash\n"],
    Env = [{"ROOTDIR", SecureDir}],
    file:write_file(CnfFile, FullCnf),
    cmd(OpenSSLCmd,
        ["req", "-new", "-x509", "-days", "365", "-extensions", "ca_cert", "-config", CnfFile, "-keyout", KeyFile,
         "-out", CertFile],
        Env).

-spec create_ca_dir(string(), string(), list()) -> ok.
create_ca_dir(KeysRoot, CAName, Cnf) ->
    CADir = filename:join([KeysRoot, CAName]),
    filelib:ensure_dir(KeysRoot),
    filelib:ensure_dir(CADir),
    create_dirs(CADir, ["certs", "crl", "newcerts", "private"]),
    create_rnd(KeysRoot, filename:join([CAName, "private"])),
    create_files(CADir, [{"serial", "01\n"}, {"index.txt", ""}, {"ca.cnf", Cnf}]).

-spec create_req(string(), string(), string(), string(), string()) -> ok.
create_req(ReqDir, OpenSSLCmd, CnfFile, KeyFile, ReqFile) ->
    io:format("~s: ~s~n", ["ReqDir", ReqDir]),
    io:format("~s: ~s~n", ["OpenSSLCmd", OpenSSLCmd]),
    io:format("~s: ~s~n", ["CnfFile", CnfFile]),
    io:format("~s: ~s~n", ["KeyFile", KeyFile]),
    io:format("~s: ~s~n", ["ReqFile", ReqFile]),
    Env = [{"ROOTDIR", ReqDir}],
    cmd(OpenSSLCmd, ["req", "-new", "-config", CnfFile, "-keyout", KeyFile, "-out", ReqFile], Env).

-spec sign_req(string(), string(), string(), string(), string(), string()) -> ok.
sign_req(RootDir, OpenSSLCmd, CADir, Ext, ReqFile, CertFile) ->
    %% CA certs: use extensions from ca.cnf (no host SAN required).
    CACnfFile = filename:join([CADir, "ca.cnf"]),
    Env = [{"ROOTDIR", RootDir}],
    cmd(OpenSSLCmd,
        ["ca", "-batch", "-utf8", "-config", CACnfFile, "-extensions", Ext, "-in", ReqFile, "-out", CertFile],
        Env).

%% OTP 29+ (RFC 9525): end-entity certs must carry a Subject Alternative Name
%% extension. API/dist TLS hostname checks use DNS SANs such as the FQDN and
%% "sname@fqdn". Pass SAN via -extfile so existing CA configs (without
%% copy_extensions) still emit a proper extension.
%% Ext is "node_cert" or "user_cert" (separate EKU profiles).
-spec sign_req(string(), string(), string(), string(), string(), string(), [string()]) -> ok.
sign_req(RootDir, OpenSSLCmd, CADir, Ext, ReqFile, CertFile, DnsNames) ->
    CACnfFile = filename:join([CADir, "ca.cnf"]),
    ExtFile = CertFile ++ ".ext.cnf",
    ok = file:write_file(ExtFile, end_entity_ext_cnf(Ext, DnsNames)),
    Env = [{"ROOTDIR", RootDir}],
    cmd(OpenSSLCmd,
        ["ca",
         "-batch",
         "-utf8",
         "-config",
         CACnfFile,
         "-extfile",
         ExtFile,
         "-extensions",
         Ext,
         "-in",
         ReqFile,
         "-out",
         CertFile],
        Env).

-spec dns_sans(string()) -> [string()].
dns_sans(CommonName) ->
    SName =
        case os:getenv("SWM_SNAME") of
            false ->
                "node";
            "" ->
                "node";
            Name ->
                Name
        end,
    NodeName = SName ++ "@" ++ CommonName,
    lists:usort([CommonName, NodeName]).

-spec end_entity_ext_cnf(string(), [string()]) -> list().
end_entity_ext_cnf("node_cert", DnsNames) ->
    San = string:join(["DNS:" ++ N || N <- DnsNames], ","),
    %% EKU must not be marked critical: OTP public_key:pkix_path_validation/3
    %% returns unknown_critical_extension and breaks SSH is_auth_key.
    ["[node_cert]\n"
     "basicConstraints       = CA:false\n"
     "keyUsage               = critical,digitalSignature,keyEncipherment\n"
     "extendedKeyUsage       = serverAuth,clientAuth\n"
     "subjectKeyIdentifier   = hash\n"
     "authorityKeyIdentifier = keyid,issuer:always\n"
     "issuerAltName          = issuer:copy\n"
     "subjectAltName         = ", San, "\n"];
end_entity_ext_cnf(_Ext, DnsNames) ->
    %% Default / user profile: clientAuth only (cannot act as TLS server / node).
    San = string:join(["DNS:" ++ N || N <- DnsNames], ","),
    ["[user_cert]\n"
     "basicConstraints       = CA:false\n"
     "keyUsage               = critical,digitalSignature,keyEncipherment\n"
     "extendedKeyUsage       = clientAuth\n"
     "subjectKeyIdentifier   = hash\n"
     "authorityKeyIdentifier = keyid,issuer:always\n"
     "issuerAltName          = issuer:copy\n"
     "subjectAltName         = ", San, "\n"].

-spec generate_host_key(string(), string(), string(), string()) -> atom().
generate_host_key(KeysDir, SSHKeygenCmd, Alg, KeyFile) ->
    io:format("~s: ~s~n", ["HostDir", KeysDir]),
    io:format("~s: ~s~n", ["SSHKeygenCmd", SSHKeygenCmd]),
    io:format("~s: ~s~n", ["Algorithm", Alg]),
    io:format("~s: ~s~n", ["PublicKey", KeyFile ++ ".pub"]),
    io:format("~s: ~s~n", ["PrivateKey", KeyFile]),
    _ = file:delete(KeyFile),
    _ = file:delete(KeyFile ++ ".pub"),
    Env = [{"ROOTDIR", KeysDir}],
    Args =
        case Alg of
            "rsa" ->
                ["-t", "rsa", "-b", "3072", "-f", KeyFile, "-N", "", "-q"];
            _ ->
                ["-t", Alg, "-f", KeyFile, "-N", "", "-q"]
        end,
    cmd(SSHKeygenCmd, Args, Env).

-spec create_dirs(string(), list()) -> ok.
create_dirs(Root, Dirs) ->
    lists:foreach(fun(Dir) ->
                     filelib:ensure_dir(
                         filename:join([Root, Dir])),
                     file:make_dir(
                         filename:join([Root, Dir]))
                  end,
                  Dirs).

-spec create_files(string(), list()) -> ok.
create_files(Root, NameContents) ->
    lists:foreach(fun({Name, Contents}) ->
                     file:write_file(
                         filename:join([Root, Name]), Contents)
                  end,
                  NameContents).

-spec create_rnd(string(), string()) -> atom().
create_rnd(Root, Dir) ->
    From = filename:join([Root, "RAND"]),
    To = filename:join([Root, Dir, "RAND"]),
    file:copy(From, To).

%% RAND is optional; OpenSSL 3 usually does not write it.
-spec remove_rnd(string(), string()) -> ok.
remove_rnd(Root, Dir) ->
    File = filename:join([Root, Dir, "RAND"]),
    _ = file:delete(File),
    ok.

-spec cmd(string(), [string()], list()) -> atom().
cmd(ExeName, Args, Env) ->
    io:format("~s ~p~n", [ExeName, Args]),
    io:format("~p~n", [Env]),
    case os:find_executable(ExeName) of
        false ->
            io:fwrite("Executable not found: ~s~n", [ExeName]),
            error;
        Exe ->
            Port = open_port({spawn_executable, Exe}, [stream, eof, exit_status, {args, Args}, {env, Env}]),
            eval_cmd(Port)
    end.

-spec eval_cmd(port()) -> atom().
eval_cmd(Port) ->
    receive
        {Port, {data, Data}} ->
            io:format("~p~n", [Data]),
            eval_cmd(Port);
        {Port, eof} ->
            ok
    end,
    receive
        {Port, {exit_status, Status}} when Status /= 0 ->
            io:fwrite("Exit status: ~w~n", [Status])
    after 0 ->
        ok
    end.

-spec secure_dirname() -> string().
secure_dirname() ->
    ?SECUREDIR.

-spec users_dirname() -> string().
users_dirname() ->
    ?USERSDIR.

%TODO get grid name from configuration
-spec cagrid_dirname() -> string().
cagrid_dirname() ->
    ?CAGRIDDIR.

%TODO get cluster name from configuration
-spec cacluster_dirname() -> string().
cacluster_dirname() ->
    ?CACLUSTERDIR.

%% ============================================================================
%% Contents of configuration files
%% ============================================================================

%openssl x509 -in /opt/swm/spool/secure/users/taras/cert.pem -noout -text
-spec req_cnf(string(), string()) -> list().
req_cnf(DN, Dir) ->
    SanNames = dns_sans(DN#dn.commonName),
    SanLines =
        lists:map(fun({I, Name}) ->
                     ["DNS.", integer_to_list(I), " = ", Name, "\n"]
                  end,
                  lists:zip(lists:seq(1, length(SanNames)), SanNames)),
    ["# Purpose: Configuration for requests (end users and CAs).\n"
     "ROOTDIR                = ", Dir, "\n"
     "\n"
     "[req]\n"
     "input_password         = secret\n"
     "output_password        = secret\n"
     "default_bits           = 2048\n"
     "RANDFILE               = $ROOTDIR/RAND\n"
     "encrypt_key            = no\n"
     "default_md             = sha256\n"
     "prompt                 = no\n"
     "distinguished_name     = name\n"
     "req_extensions         = v3_req\n"
     "\n"
     "[name]\n"
     "commonName             = ", DN#dn.commonName, "\n"
     "organizationalUnitName = ", DN#dn.organizationalUnitName, "\n"
     "organizationName       = ", DN#dn.organizationName, "\n"
     "localityName           = ", DN#dn.localityName, "\n"
     "countryName            = ", DN#dn.countryName, "\n"
     "emailAddress           = ", DN#dn.emailAddress, "\n"
     %% Legacy: entity UUID stored as a DN attribute (read by get_uid/1).
     "subjectAltName         = ", DN#dn.id, "\n"
     "\n"
     "[v3_req]\n"
     %% Real X.509 SAN extension required by OTP 29+ hostname verification.
     "subjectAltName         = @alt_names\n"
     "\n"
     "[alt_names]\n",
     SanLines].

-spec ca_cnf(string()) -> list().
ca_cnf(CA) ->
    ["# Purpose: Configuration for CAs.\n\n"
     "ROOTDIR                = $ENV::ROOTDIR\n"
     "default_ca             = ca\n"
     "\n"
     "[ca]\n"
     "dir                    = $ROOTDIR/", CA, "\n"
     "certs                  = $dir/certs\n"
     "crl_dir                = $dir/crl\n"
     "database               = $dir/index.txt\n"
     "new_certs_dir          = $dir/newcerts\n"
     "certificate            = $dir/cert.pem\n"
     "serial                 = $dir/serial\n"
     "crl                    = $dir/crl.pem\n"
     "private_key            = $dir/private/key.pem\n"
     "RANDFILE               = $dir/private/RAND\n"
     "x509_extensions        = user_cert\n"
     "copy_extensions        = copy\n"
     "unique_subject         = no\n"
     "default_days           = 365\n"
     "default_md             = sha256\n"
     "preserve               = no\n"
     "policy                 = policy_match\n"
     "\n"
     "[policy_match]\n"
     "commonName             = supplied\n"
     "organizationalUnitName = optional\n"
     "organizationName       = optional\n"
     "countryName            = optional\n"
     "localityName           = optional\n"
     "emailAddress           = supplied\n"
     "subjectAltName         = supplied\n"
     "\n"
     "[user_cert]\n"
     "basicConstraints       = CA:false\n"
     "keyUsage               = critical,digitalSignature,keyEncipherment\n"
     "extendedKeyUsage       = clientAuth\n"
     "subjectKeyIdentifier   = hash\n"
     "authorityKeyIdentifier = keyid,issuer:always\n"
     "issuerAltName          = issuer:copy\n"
     "\n"
     "[node_cert]\n"
     "basicConstraints       = CA:false\n"
     "keyUsage               = critical,digitalSignature,keyEncipherment\n"
     "extendedKeyUsage       = serverAuth,clientAuth\n"
     "subjectKeyIdentifier   = hash\n"
     "authorityKeyIdentifier = keyid,issuer:always\n"
     "issuerAltName          = issuer:copy\n"
     "\n"
     "[ca_cert]\n"
     "basicConstraints       = critical,CA:true\n"
     "keyUsage               = cRLSign, keyCertSign\n"
     "subjectKeyIdentifier   = hash\n"
     "issuerAltName          = issuer:copy\n"
    ].

-spec cert_ekus(#'OTPCertificate'{}) -> [tuple()].
cert_ekus(#'OTPCertificate'{tbsCertificate = TBS}) ->
    Exts =
        case TBS#'OTPTBSCertificate'.extensions of
            asn1_NOVALUE ->
                [];
            List when is_list(List) ->
                List
        end,
    lists:flatten(
        [case E#'Extension'.extnValue of
             L when is_list(L) ->
                 L;
             _ ->
                 []
         end
         || E <- Exts, E#'Extension'.extnID == ?'id-ce-extKeyUsage']).

-spec profile_from_ekus([tuple()]) -> cert_profile().
profile_from_ekus([]) ->
    legacy;
profile_from_ekus(Ekus) ->
    HasClient = lists:member(?'id-kp-clientAuth', Ekus),
    HasServer = lists:member(?'id-kp-serverAuth', Ekus),
    case {HasClient, HasServer} of
        {true, true} ->
            node;
        {true, false} ->
            user;
        {false, true} ->
            node;
        {false, false} ->
            legacy
    end.

-spec do_get_altname(term()) -> atom() | string().
do_get_altname(Cert) ->
    {rdnSequence, Subject} = Cert#'OTPCertificate'.tbsCertificate#'OTPTBSCertificate'.subject,
    V = [Attribute#'AttributeTypeAndValue'.value
         || [Attribute] <- Subject, Attribute#'AttributeTypeAndValue'.type == ?'id-ce-subjectAltName'],
    case V of
        [Att] ->
            decode_altname_value(Att);
        _ ->
            unknown
    end.

%% OTP 29+ leaves undecoded DirectoryString as {asn1_OPENTYPE, Der};
%% older OTP returned a bare DER binary or already-decoded string tuples.
-spec decode_altname_value(term()) -> string() | atom().
decode_altname_value({teletexString, Str}) when is_list(Str) ->
    Str;
decode_altname_value({printableString, Str}) when is_list(Str) ->
    Str;
decode_altname_value({utf8String, Bin}) when is_binary(Bin) ->
    binary_to_list(Bin);
decode_altname_value({asn1_OPENTYPE, Bin}) when is_binary(Bin) ->
    decode_altname_value(Bin);
decode_altname_value(Bin) when is_binary(Bin) ->
    %% DER DirectoryString: Tag + short-form Length + Value
    case Bin of
        <<_Tag, Len, Rest/binary>> when Len < 128, byte_size(Rest) >= Len ->
            binary_to_list(binary:part(Rest, 0, Len));
        _ ->
            List = binary_to_list(Bin),
            lists:sublist(List, 3, length(List))
    end;
decode_altname_value(List) when is_list(List) ->
    List;
decode_altname_value(_) ->
    unknown.
