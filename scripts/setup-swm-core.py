#!/usr/bin/env python3
#
# SPDX-FileCopyrightText: © 2021 Taras Shapovalov
# SPDX-License-Identifier: BSD-3-Clause
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
#
# * Redistributions of source code must retain the above copyright notice, this
# list of conditions and the following disclaimer.
#
# * Redistributions in binary form must reproduce the above copyright notice,
# this list of conditions and the following disclaimer in the documentation
# and/or other materials provided with the distribution.
#
# * Neither the name of the copyright holder nor the names of its
# contributors may be used to endorse or promote products derived from
# this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
# AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
# IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
# DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
# FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
# DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
# SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
# CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
# OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
# OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#
# NOTE: When we run this script, then there is no generated sys.config, but only a template of it.
# Thus the service stoppage (in case it was started before) ends with the error "Invalid node name".

import argparse
import datetime
import getpass
import logging
import os
import pwd
import shutil
import socket
import sys
import tarfile
import tempfile
import time
import uuid
from subprocess import PIPE, Popen, check_call

PRODUCT = "swm"
SERVICES_DIR = "/lib/systemd/system"
LOG = logging.getLogger("cm-scale")
# Public trust only under secure/cluster in the worker archive (no CA private key).
WORKER_CLUSTER_PUBLIC_FILES = ("cert.pem", "ca-chain-cert.pem", "crl.pem")
WORKER_ARCHIVE_DENY_SUBSTRINGS = (
    "secure/cluster/private/",
    "secure/grid/private/",
    "secure/node/key.pem",
)
WORKER_HOST_KEY_PREFIX = "secure/host/ssh_host_"
SWM_VERSION_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def setup_log_path(opts) -> str:
    spool = ""
    if isinstance(opts, dict):
        spool = opts.get("SWM_SPOOL") or ""
    if not spool:
        spool = os.environ.get("SWM_SPOOL", "")
    if spool:
        log_dir = os.path.join(spool, "log")
        try:
            os.makedirs(log_dir, mode=0o700, exist_ok=True)
            path = os.path.join(log_dir, "setup.log")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
            os.close(fd)
            os.chmod(path, 0o600)
            return path
        except OSError:
            pass
    fd, path = tempfile.mkstemp(prefix="swm-setup-", suffix=".log")
    os.close(fd)
    os.chmod(path, 0o600)
    return path


def setup_logger(opts):
    global LOG
    for hdlr in LOG.handlers[:]:
        LOG.removeHandler(hdlr)
    fh = logging.FileHandler(setup_log_path(opts))
    fmr = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
    fh.setFormatter(fmr)
    LOG.addHandler(fh)

    if opts.get("DEBUG", False):
        LOG.setLevel(logging.DEBUG)
    else:
        LOG.setLevel(logging.INFO)

    ch = logging.StreamHandler(sys.stdout)
    ch.setFormatter(fmr)
    LOG.addHandler(ch)


def run_in_background(exe: str, args: list[str], env: dict[str, str]) -> Popen | None:
    command: list = [exe] + args
    print(f"Start command in background: {' '.join(command)}")
    try:
        process = Popen(command, env=env)
        if process.poll() is None:
            print(f"Process started with pid={process.pid}")
            return process
        else:
            print("Process failed to start")
    except Exception as e:
        print(f"Failed to start '{command}': {e}")
        return None
    return None


def run(
    exe: str,
    args: list[str],
    env: dict[str, str],
    exit_on_fail: bool = True,
    verbose: bool = True,
    user: str | None = None,
) -> tuple[list[str], list[str], int]:
    def normalize(x):
        return list(filter(None, x.decode("utf-8", "strict").split("\n")))

    argv = [exe, *args]
    #is_root = os.geteuid() == 0
    # if is_root and user and user != "root":
        # argv = ["runuser", "-u", user, *argv]
    LOG.info("Run " + "'" + " ".join(argv) + "'")
    filename = os.path.basename(exe)

    try:
        pipe = Popen(argv, shell=False, stdout=PIPE, stderr=PIPE, env=env)
        (stdout, stderr) = pipe.communicate()

        stdout = normalize(stdout)
        stderr = normalize(stderr)

        if verbose:
            for line in stdout:
                LOG.info("     " + filename + " stdout: " + str(line))
            for line in stderr:
                LOG.info("     " + filename + " stderr: " + str(line))

        if pipe.wait() != 0:
            if exit_on_fail:
                LOG.error("     " + filename + " exit code: " + str(pipe.returncode))
                sys.exit(1)
        else:
            LOG.info("     " + filename + " exit code: " + str(pipe.returncode))
    except Exception as e:
        LOG.error("     " + filename + " execution: " + e)
        sys.exit(1)
    return (stdout, stderr, pipe.returncode)


def write_file(filepath: str, content: str) -> None:
    try:
        LOG.info("Write %s" % filepath)
        with open(filepath, "w", encoding="utf-8") as fh:
            fh.write(content)
    except Exception as e:
        LOG.error("Could not write %s: %s" % (filepath, e))
        sys.exit(1)


def question(msg: str, default: str, ispath: bool = True) -> str:
    msgfull = (msg + " [%s]: ") % default
    print(msgfull, end="", flush=True)
    answer = sys.stdin.readline()
    answer = answer.strip()
    if len(answer) == 0:
        return default
    if ispath:
        answer = os.path.expanduser(answer)
        answer = os.path.abspath(answer)
        base = os.path.dirname(answer)
        if os.path.isdir(base):
            return answer
        else:
            return default
    return answer


def make_dirs(dir: str) -> None:
    if not os.path.exists(dir):
        try:
            LOG.info("Making dir: " + dir)
            os.makedirs(dir, 0o700)
        except OSError as e:
            LOG.error("could not create %s: %s" % (dir, e))
            sys.exit(1)


def ensure_dirs(opts: dict[str, str]) -> None:
    make_dirs(opts["SWM_SPOOL"])
    if opts.get("SWM_MNESIA_DIR"):
        make_dirs(opts["SWM_MNESIA_DIR"])


def generate_configs(opts: dict[str, str]) -> None:
    write_swm_conf(opts)
    generate_service_file(opts)


def write_swm_conf(opts: dict[str, str]) -> None:
    """Persist runtime env for systemd EnvironmentFile=/etc/swm.conf."""
    if opts.get("TESTING", False):
        LOG.info("Skip writing /etc/swm.conf (testing mode)")
        return
    lines = [f"SWM_SNAME={opts.get('SWM_SNAME', 'node')}\n"]
    parent_host = opts.get("SWM_PARENT_HOST")
    parent_port = opts.get("SWM_PARENT_PORT")
    if parent_host:
        lines.append(f"SWM_PARENT_HOST={parent_host}\n")
    if parent_port:
        lines.append(f"SWM_PARENT_PORT={parent_port}\n")
    mnesia_dir = opts.get("SWM_MNESIA_DIR")
    if mnesia_dir:
        lines.append(f"SWM_MNESIA_DIR={mnesia_dir}\n")
    admin_user = opts.get("SWM_ADMIN_USER")
    if admin_user:
        lines.append(f"SWM_ADMIN_USER={admin_user}\n")
    write_file("/etc/swm.conf", "".join(lines))


def generate_service_file(opts: dict[str, str]) -> None:
    if opts["NO_SERVICE"]:
        return
    if opts.get("TESTING", False):
        LOG.info("Service file will not be installed")
        return
    tmplfp = os.path.join(opts["SWM_PRIV_DIR"], "setup", "systemd-service.linux")
    LOG.info("service template file: %s" % tmplfp)
    try:
        with open(tmplfp, "r") as f:
            lines = f.readlines()
            template = "".join(lines)
    except OSError as e:
        LOG.error("Could not read %s: %s" % (tmplfp, e))
        sys.exit(1)
    script = os.path.join(SWM_VERSION_DIR, "bin", PRODUCT)
    env = os.path.join(SWM_VERSION_DIR, "scripts", "swm.env")
    LOG.info("init script path: %s" % script)
    template = template.replace("{SCRIPT}", script)
    template = template.replace("{ENV}", env)
    template = template.replace("{SWM_ROOT}", opts.get("SWM_ROOT", "/opt/swm"))
    template = template.replace("{SWM_SPOOL}", opts.get("SWM_SPOOL", "/opt/swm/spool"))
    # Bake parent (and local confdb for compute) into the unit so swm.env
    # defaults cannot win if /etc/swm.conf is later rewritten.
    parent_host = opts.get("SWM_PARENT_HOST")
    parent_port = opts.get("SWM_PARENT_PORT")
    env_lines = []
    if parent_host and parent_port:
        env_lines.append(f"Environment=SWM_PARENT_HOST={parent_host}")
        env_lines.append(f"Environment=SWM_PARENT_PORT={parent_port}")
    job_role = opts.get("JOB_NODE_ROLE")
    if job_role:
        # wm_ssh_server defaults listen to 0.0.0.0 when this is set (no global DB yet).
        env_lines.append(f"Environment=SWM_JOB_NODE_ROLE={job_role}")
    mnesia_dir = opts.get("SWM_MNESIA_DIR")
    if mnesia_dir:
        env_lines.append(f"Environment=SWM_MNESIA_DIR={mnesia_dir}")
    # Rootless Podman API for job containers (optional on worker images).
    if job_role:
        env_lines.append(
            "Environment=SWM_CONTAINER_PODMAN_SOCK=/run/podman/podman.sock"
        )
    parent_env = ("\n".join(env_lines) + "\n") if env_lines else ""
    template = template.replace("{PARENT_ENV}", parent_env)
    service_fp = os.path.join(SERVICES_DIR, PRODUCT + ".service")
    write_file(service_fp, template)


def env(opts: dict[str, str]) -> None:
    command = [
        "bash",
        "-c",
        "source {env}".format(env=os.path.join(SWM_VERSION_DIR, "scripts", "swm.env")),
    ]
    LOG.info("Run '%s'" % " ".join(command))

    envs = os.environ.copy()
    for key, val in opts.items():
        if isinstance(val, str) and key.startswith("SWM"):
            envs[key] = val
    # setup only needs paths / ports from swm.env; cookie is per daemon start
    envs["SWM_COOKIE_OPTIONAL"] = "1"

    process = Popen(command, stdout=PIPE, env=envs)
    for line in process.stdout:
        line = line.decode()
        (key, _, value) = line.partition("=")
        os.environ[key] = value.strip()
    process.communicate()


def get_div_arg(opts: dict[str, str]) -> str:
    div_arg = "-x"
    if opts["DIVISION"] == "grid":
        div_arg = "-g"
    elif opts["DIVISION"] == "cluster" and not opts.get("SWM_SKY_PORT", None):
        div_arg = "-c"
    return div_arg


def spawn_vnode(opts: dict[str, str]) -> Popen:
    if opts["DIVISION"] not in ("grid", "cluster"):
        return None

    if opts.get("TESTING", False):
        args = [get_div_arg(opts), "-b"]
        script = os.path.join(SWM_VERSION_DIR, "scripts", "run-in-shell.sh")
        LOG.info(f"Testing mode vnode: {script}")
    else:
        swm_env = os.path.join(SWM_VERSION_DIR, "scripts", "swm.env")
        product_bin = os.path.join(SWM_VERSION_DIR, "bin", PRODUCT)
        # Match systemd: regenerate local cookie, then foreground via release script.
        script = "bash"
        args = [
            "-c",
            "export SWM_REGENERATE_COOKIE=1; source '{env}' && exec '{bin}' foreground".format(
                env=swm_env, bin=product_bin
            ),
        ]
        LOG.info(f"Daemon mode vnode: {product_bin}")
        opts["SWM_LOG_DIR"] = os.path.join(
            opts["SWM_SPOOL"], opts["SWM_SNAME"] + "@" + opts["SWM_HOST"], "log"
        )
        # Keep compute's local confdb if apply_job_node_defaults already set it.
        if not opts.get("SWM_MNESIA_DIR"):
            opts["SWM_MNESIA_DIR"] = os.path.join(
                opts["SWM_SPOOL"], opts["SWM_SNAME"] + "@" + opts["SWM_HOST"], "confdb"
            )

    os.environ["SWM_MODE"] = "MAINT"
    env = os.environ.copy()
    for key, val in opts.items():
        if isinstance(val, str):
            env[key] = val
    for key, val in env.items():
        if key.startswith("SWM") and key != "SWM_COOKIE":
            LOG.info("export %s=%s" % (key, val))

    process = run_in_background(script, args, env)
    if not process:
        LOG.error(f"Could not start {script} with arguments: {args}")
        sys.exit(1)
    return process


def wait_vnode(opts: dict[str, str]) -> None:
    env = os.environ
    for key, val in opts.items():
        if isinstance(val, str):
            env[key] = val

    def poll(ping_vnode, n):
        while n > 0:
            time.sleep(1)
            (_, _, exit_code) = ping_vnode()
            if exit_code == 0:
                return
            LOG.error("No ping")
            n -= 1
        ping_vnode(exit_on_fail=True, verbose=True)

    if opts["DIVISION"] not in ("grid", "cluster"):
        return

    script = os.path.join(SWM_VERSION_DIR, "scripts", "swm-ping")
    args = ["localhost", opts["SWM_API_PORT"]]

    poll(
        lambda exit_on_fail=False, verbose=True: run(
            script, args, env, exit_on_fail, verbose
        ),
        60,
    )


def stop_vnode(process: Popen | None, opts, exit_on_fail=True) -> None:
    if opts["DIVISION"] not in ("grid", "cluster"):
        return
    if opts.get("TESTING", False):
        script = os.path.join(SWM_VERSION_DIR, "scripts", "run-in-shell.sh")
        args = [get_div_arg(opts), "-s"]
        run(script, args, os.environ)
    if process:
        process.terminate()
        process.wait()


def run_ctl(args: list[str], opts: dict[str, str]) -> None:
    if opts.get("TESTING", False):
        ctl = os.path.join(SWM_VERSION_DIR, "scripts", "swmctl")
    else:
        ctl = os.path.join(SWM_VERSION_DIR, "bin", "swmctl")

    envs = os.environ
    for key, val in opts.items():
        if isinstance(val, str):
            envs[key] = val

    capath = os.path.join(opts["SWM_SPOOL"], "secure/cluster/cert.pem")
    envs["SWM_CLUSTER_CA"] = capath
    run(ctl, args, envs)


def job_node_base_config(opts: dict[str, str]) -> str:
    """Return base.config path; for cloud job nodes, bind SSH for Sky Port tunnels."""
    base_config = os.path.join(opts["SWM_PRIV_DIR"], "base.config")
    role = opts.get("JOB_NODE_ROLE")
    if role not in ("main", "compute"):
        return base_config
    # Sky Port reaches the job main via the public IP on 10022; loopback bind
    # blocks that and the reverse parent tunnel (localhost:10002) never opens.
    patched = os.path.join(opts.get("SWM_SPOOL", "/tmp"), "base.config.job-node")
    with open(base_config, "r", encoding="utf-8") as src:
        text = src.read()
    text = text.replace(
        '{value,"127.0.0.1"},{comment,"SSH daemon bind address',
        '{value,"0.0.0.0"},{comment,"SSH daemon bind address',
        1,
    )
    with open(patched, "w", encoding="utf-8") as dst:
        dst.write(text)
    LOG.info(
        "Job %s node: ssh_daemon_listen_ip=0.0.0.0 (Sky Port tunnel / file transfer)",
        role,
    )
    return patched


def load_db_configs(opts: dict[str, str]) -> None:
    if opts["DIVISION"] not in ["grid", "cluster"]:
        LOG.info(f'Skip loading db configs (division: {opts["DIVISION"]})')
        return

    schema = os.path.join(opts["SWM_PRIV_DIR"], "schema.json")
    run_ctl(["global", "update", "schema", schema], opts)
    base_config = job_node_base_config(opts)
    run_ctl(["global", "import", base_config], opts)
    if "EXTRA_CONFIG" in opts:
        run_ctl(["global", "import", opts["EXTRA_CONFIG"]], opts)
    add_default_users(opts)


def run_create_cert(args: list[str], opts: dict[str, str]) -> None:
    if opts.get("TESTING", False):
        script = os.path.join(SWM_VERSION_DIR, "scripts", "swm-create-cert")
    else:
        script = os.path.join(SWM_VERSION_DIR, "bin", "swm-create-cert")
    envs = os.environ
    for key, val in opts.items():
        if isinstance(val, str):
            envs[key] = val

    if "SWM_ADMIN_USER" in opts:
        run(script, args, envs, user=opts["SWM_ADMIN_USER"])
    else:
        run(script, args, envs)


def ensure_host_keys(opts: dict[str, str]) -> None:
    """Create per-node SSH host keys when they are missing.

    Job VMs no longer receive a shared host-key set in the worker archive.
    """
    spool = opts.get("SWM_SPOOL", "/opt/swm/spool")
    secure_dir = os.path.join(spool, "secure")
    host_dir = os.path.join(secure_dir, "host")
    os.makedirs(host_dir, mode=0o700, exist_ok=True)
    if os.path.isdir(secure_dir):
        os.chmod(secure_dir, 0o700)
    os.chmod(host_dir, 0o700)
    for alg in ("rsa", "ecdsa", "ed25519"):
        key_path = os.path.join(host_dir, f"ssh_host_{alg}_key")
        if not os.path.isfile(key_path):
            LOG.info("Generate SSH host key %s", key_path)
            cmd = ["ssh-keygen", "-t", alg, "-N", "", "-f", key_path, "-q"]
            if alg == "rsa":
                cmd.extend(["-b", "3072"])
            check_call(cmd)
        os.chmod(key_path, 0o600)
        pub_path = key_path + ".pub"
        if os.path.isfile(pub_path):
            os.chmod(pub_path, 0o644)


def generate_certificates(opts: dict[str, str]) -> None:
    if opts.get("SKIP_CERTIFICATES", False):
        LOG.info("Skip certificates generation (node identity is provided separately)")
        return
    if opts["DIVISION"] != "grid" and not opts["SWM_SKY_PORT"]:
        LOG.info("Skip certificates generation")
        return
    LOG.info("Generate certificates")
    run_create_cert(["grid"], opts)
    run_create_cert(["cluster"], opts)
    run_create_cert(["user", opts["SWM_ADMIN_USER"], opts["SWM_ADMIN_ID"]], opts)
    run_create_cert(["host"], opts)
    if opts["SWM_SKY_PORT"]:
        run_create_cert(["skyport"], opts)
    else:
        run_create_cert(["node"], opts)
    install_admin_cert(opts)
    create_chain_cert(opts)
    create_cluster_crl(opts)


def create_cluster_crl(opts: dict[str, str]) -> None:
    spool = opts.get("SWM_SPOOL") or "/opt/swm/spool"
    cluster = os.path.join(spool, "secure/cluster")
    cnf = os.path.join(cluster, "ca.cnf")
    crl = os.path.join(cluster, "crl.pem")
    if not os.path.isfile(cnf):
        LOG.info("Skip cluster CRL generation; missing %s", cnf)
        return
    env = os.environ.copy()
    env["ROOTDIR"] = os.path.join(spool, "secure")
    check_call(
        ["openssl", "ca", "-batch", "-config", cnf, "-gencrl", "-crldays", "365", "-out", crl],
        env=env,
    )
    LOG.info("Wrote cluster CRL %s", crl)


def create_chain_cert(opts: dict[str, str]) -> None:
    spool = opts.get("SWM_SPOOL") or "/opt/swm/spool"
    filenames = [
        os.path.join(spool, "secure/cluster/cert.pem"),
        os.path.join(spool, "secure/grid/cert.pem"),
    ]
    out_path = os.path.join(spool, "secure/cluster/ca-chain-cert.pem")
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w") as outfile:
        for fname in filenames:
            with open(fname) as infile:
                outfile.write(infile.read())


def get_user_home(username: str) -> str:
    try:
        return pwd.getpwnam(username).pw_dir
    except KeyError:
        LOG.error(f"User '{username}' not found")
        sys.exit(1)


def install_admin_cert(opts: dict[str, str]) -> None:
    home = get_user_home(opts["SWM_USER"])
    if not home:
        LOG.error("User home is unknown is not defined")
        sys.exit(1)
    src_dir = os.path.join(opts["SWM_SPOOL"], "secure", "users", opts["SWM_ADMIN_USER"])
    dst_dir = os.path.join(home, ".swm")
    make_dirs(dst_dir)
    os.chmod(dst_dir, 0o700)

    for file in ["cert.pem", "key.pem"]:
        src = os.path.join(src_dir, file)
        dst = os.path.join(dst_dir, file)

        if os.path.exists(dst):
            LOG.info("file exists, will be replaced: %s" % dst)
            try:
                os.remove(dst)
            except IOError as e:
                LOG.error("Cannot remove: %s" % (dst, e))
                sys.exit(1)

        try:
            shutil.copyfile(src, dst, follow_symlinks=True)
            mode = 0o600 if file == "key.pem" else 0o644
            os.chmod(dst, mode)
        except IOError as e:
            LOG.error("Cannot copy %s -> %s: %s" % (src, dst, e))
            sys.exit(1)


def add_default_users(opts: dict[str, str]) -> None:
    LOG.info("Add default users")
    if opts["DIVISION"] not in ["grid", "cluster"]:
        LOG.info("User will not be added")
        return
    admin = opts["SWM_ADMIN_USER"]
    # Trailing "admin" sets user.acl for RPC allowlist (daemon may lack SWM_ADMIN_USER).
    run_ctl(["user", "create", admin, opts["SWM_ADMIN_ID"], "admin"], opts)
    # CLI: swmctl user <name> set acl admin (idempotent upgrade path)
    run_ctl(["user", admin, "set", "acl", "admin"], opts)


def get_setup_options() -> None:
    args = get_args()
    opts = {}
    opts["SWM_VERSION"] = args.version
    opts["SWM_USER"] = args.user_name or "root"
    opts["NO_SERVICE"] = args.no_service
    opts["SWM_SKY_PORT"] = args.skyport
    if args.spool:
        opts["SWM_SPOOL"] = args.spool
    if args.division:
        opts["DIVISION"] = args.division
    if args.testing:
        opts["TESTING"] = True  # see scripts/setup-dev.linux
        opts["DEBUG"] = True
    if args.archive:
        opts["ARCHIVE"] = True
    if args.job_node:
        opts["JOB_NODE_ROLE"] = args.job_node
    if args.parent_host:
        opts["SWM_PARENT_HOST"] = args.parent_host
    if args.extra:
        opts["EXTRA_CONFIG"] = args.extra
    if args.location:
        opts["SWM_REMOTE_LOCATION"] = args.location
    if args.extra and not os.path.exists(args.extra):
        LOG.error("No such file: " + str(args.extra))
        sys.exit(1)
    if args.prefix:
        if not os.path.exists(args.prefix):
            LOG.error("No such file: " + str(args.prefix))
            sys.exit(1)
        opts["SWM_ROOT"] = args.prefix
    if args.config:
        if not os.path.isfile(args.config):
            LOG.error("No such file: " + str(args.config))
            sys.exit(1)
        try:
            fp = open(args.config, "rt")
            while True:
                line = fp.readline()
                if not line:
                    break
                line = line.strip()
                if len(line) == 0:
                    continue
                if line[0] == "#":
                    continue
                pp = line.split("=")
                if len(pp) < 2:
                    continue
                key = pp[0].strip().replace('"', "").replace("'", "")
                val = pp[1].strip().replace('"', "").replace("'", "")
                if len(key) and len(val):
                    # CLI/job-node parent settings take precedence over setup.config.
                    if key in opts and key in ("SWM_PARENT_HOST", "SWM_PARENT_PORT"):
                        continue
                    opts[key] = val
        except IOError as e:
            LOG.error("Cannot read %s: %s" % (args.config, e))
            sys.exit(1)
    return opts


def get_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()

    parser.add_argument(
        "-d",
        "--division",
        default="node",
        choices=["grid", "cluster"],
        help="Configuring division name",
    )

    parser.add_argument(
        "-u", "--user-name", help="User name that will be admin (default: current user)"
    )

    parser.add_argument(
        "-p",
        "--prefix",
        help="Path to root directory (can also be defined with $SWM_ROOT)",
    )

    parser.add_argument(
        "-s",
        "--spool",
        help="Path to spool directory (can also be defined with $SWM_SPOOL, "
        "if not set, then $SWM_ROOT/spool is used)",
    )

    parser.add_argument(
        "-c", "--config", help="Path to file with default setup options"
    )

    parser.add_argument("-l", "--location", help="Remote site location name")

    parser.add_argument(
        "-e", "--extra", help="Path to file with additional DB configuration"
    )

    parser.add_argument(
        "-n",
        "--no-service",
        action="store_true",
        help="Do not install swm service file",
    )

    parser.add_argument(
        "-t",
        "--testing",
        action="store_true",
        help="Setup for testing purposes (no service file, just a spool)",
    )

    parser.add_argument("-x", "--skyport", action="store_true", help="Setup Sky Port")

    parser.add_argument("-v", "--version", help="Specify version")

    parser.add_argument(
        "-a", "--archive", action="store_true", help="Generate final worker SWM archive"
    )

    parser.add_argument(
        "--job-node",
        choices=["main", "compute"],
        help=(
            "Setup a cloud job node: 'main' parents via localhost and the local "
            "parent port; 'compute' parents via --parent-host on API port 10001. "
            "Skips certificate generation (the control plane uploads the node identity)."
        ),
    )

    parser.add_argument(
        "--parent-host",
        help=(
            "Parent hostname for --job-node compute (the job main node). "
            "Ignored for --job-node main (always localhost)."
        ),
    )

    return parser.parse_args()


def userInput(
    env: dict[str, str],
    default: str,
    descr: str,
    opts: dict[str, str],
    replacements: dict[str, str] = {},
    ispath: bool = True,
) -> None:
    if env not in opts:
        answer = question("Enter " + descr, default, ispath)
        opts[env] = answer
    for x, y in replacements:
        opts[env] = opts[env].replace(x, y)
    LOG.info("Entered " + descr + ": " + opts[env])


def set_default(
    env: dict[str, str], default: str, descr: str, opts: dict[str, str]
) -> None:
    if env not in opts:
        opts[env] = default
    LOG.info(f"Using {descr}: {opts[env]}, opts={opts}")
    os.environ[env] = opts[env]


def get_defaults(opts: dict[str, str]) -> None:
    set_default("SWM_VERSION", os.getenv("SWM_VERSION", "UNDEFINED"), "Sky Port version", opts)
    set_default("SWM_ROOT", os.getenv("SWM_ROOT", "/opt/swm"), "root directory", opts)
    set_default("SWM_SPOOL", os.getenv("SWM_SPOOL", "/opt/swm/spool"), "spool directory", opts)
    set_default("SWM_PRIV_DIR", os.path.join(SWM_VERSION_DIR, "priv"), "priv dir", opts)

    if "EXTRA_CONFIG" not in opts:
        if opts["DIVISION"] == "grid":
            opts["EXTRA_CONFIG"] = os.path.join(
                opts["SWM_PRIV_DIR"], "setup", "grid.config"
            )
        elif opts["DIVISION"] == "cluster":
            conf = "skyport.config" if opts["SWM_SKY_PORT"] else "cluster.config"
            opts["EXTRA_CONFIG"] = os.path.join(opts["SWM_PRIV_DIR"], "setup", conf)

    if "SWM_SNAME" not in opts:
        division = opts.get("DIVISION", "")
        if division == "grid":
            opts["SWM_SNAME"] = "ghead"
        elif division == "cluster":
            opts["SWM_SNAME"] = "node" if opts["SWM_SKY_PORT"] else "chead1"
        else:
            opts["SWM_SNAME"] = division


def apply_job_node_defaults(opts: dict[str, str]) -> None:
    """Parent reachability and skip flags for cloud job main/compute nodes."""
    role = opts.get("JOB_NODE_ROLE")
    if not role:
        return

    # Job VMs receive a per-node certificate from the control plane.
    opts["SKIP_CERTIFICATES"] = True
    spool = opts.get("SWM_SPOOL", "/opt/swm/spool")
    node_key = os.path.join(spool, "secure", "node", "key.pem")
    node_cert = os.path.join(spool, "secure", "node", "cert.pem")
    if not (os.path.isfile(node_key) and os.path.isfile(node_cert)):
        LOG.error("Job node identity is missing: %s and %s", node_cert, node_key)
        sys.exit(1)
    os.chmod(node_key, 0o600)
    os.chmod(node_cert, 0o644)
    # Do not rebuild the worker archive on a live job node.
    opts["SKIP_ARCHIVE"] = True

    if role == "main":
        # Sky Port is reached through the local tunnel parent port.
        opts["SWM_PARENT_HOST"] = "localhost"
        opts["SWM_PARENT_PORT"] = "10002"
        LOG.info(
            "Job main node: parent %s:%s (skip certificates)",
            opts["SWM_PARENT_HOST"],
            opts["SWM_PARENT_PORT"],
        )
    elif role == "compute":
        # Parent is the job main node API.
        parent_host = opts.get("SWM_PARENT_HOST") or os.getenv("SWM_PARENT_HOST")
        if not parent_host:
            LOG.error(
                "--job-node compute requires --parent-host (or SWM_PARENT_HOST)"
            )
            sys.exit(1)
        opts["SWM_PARENT_HOST"] = parent_host
        opts["SWM_PARENT_PORT"] = "10001"
        opts["SKIP_SYMLINK_CURRENT"] = True
        # Mnesia must not live under NFS-shared /opt/swm/spool (force_load hangs).
        local_mnesia = os.path.join("/var/lib/swm", opts.get("SWM_SNAME", "node"), "confdb")
        opts["SWM_MNESIA_DIR"] = local_mnesia
        make_dirs(local_mnesia)
        LOG.info(
            "Job compute node: parent %s:%s, local confdb %s "
            "(skip certificates and current symlink)",
            opts["SWM_PARENT_HOST"],
            opts["SWM_PARENT_PORT"],
            local_mnesia,
        )


def apply_input_from_user(opts: dict[str, str]) -> None:
    default_remote_location = "eastus2"
    if "SWM_REMOTE_LOCATION" not in opts:
        opts["SWM_REMOTE_LOCATION"] = default_remote_location
    userInput(
        "SWM_REMOTE_LOCATION", default_remote_location, "Remote site location", opts
    )

    default_api_port = "10001"
    if "SWM_API_PORT" not in opts:
        opts["SWM_API_PORT"] = default_api_port
    userInput("SWM_API_PORT", default_api_port, "API port", opts)

    default_parent_port = "10002"
    if "SWM_PARENT_PORT" not in opts:
        opts["SWM_PARENT_PORT"] = default_parent_port
    userInput("SWM_PARENT_PORT", default_parent_port, "Parent port", opts)

    default_parent_host = "localhost"
    if "SWM_PARENT_HOST" not in opts:
        opts["SWM_PARENT_HOST"] = default_parent_host
    userInput("SWM_PARENT_HOST", default_parent_host, "Parent host", opts)

    hostname = socket.getfqdn()
    userInput(
        "SWM_SNAME",
        "ghead" + "@" + hostname,
        "Division management vnode name",
        opts,
        [("{HOSTNAME}", hostname)],
        False,
    )
    userInput(
        "SWM_HOST",
        hostname,
        "Division management host name",
        opts,
        [("{HOSTNAME}", hostname)],
        False,
    )

    admin = opts.get("SWM_USER", "root")
    opts["SWM_ADMIN_ID"] = str(uuid.uuid4())
    userInput(
        "SWM_ADMIN_USER", admin, "administrator user", opts, [("{USER}", admin)], False
    )
    userInput(
        "SWM_ADMIN_EMAIL",
        admin + "@" + opts["SWM_HOST"],
        "administrator email",
        opts,
        [("{USER}", admin)],
        False,
    )

    userInput("SWM_UNIT_NAME", "Dev", "organizational unit name", opts, ispath=False)
    userInput("SWM_ORG_NAME", "Open Workload", "organization name", opts, ispath=False)
    userInput("SWM_LOCALITY", "EN", "locality name", opts, ispath=False)
    userInput("SWM_COUNTRY", "US", "country name", opts, ispath=False)


def stage_worker_cluster_public(cluster_src: str, cluster_dst: str) -> None:
    """Copy only public cluster CA trust files (never private/ or CA ops state)."""
    if os.path.exists(cluster_dst):
        shutil.rmtree(cluster_dst)
    os.makedirs(cluster_dst, exist_ok=True)
    copied = []
    for name in WORKER_CLUSTER_PUBLIC_FILES:
        src = os.path.join(cluster_src, name)
        if os.path.isfile(src):
            shutil.copy2(src, os.path.join(cluster_dst, name))
            copied.append(name)
            LOG.info(f"Worker archive includes cluster public file: {name}")
    cert_dst = os.path.join(cluster_dst, "cert.pem")
    if not os.path.isfile(cert_dst):
        LOG.error(
            "Missing required cluster cert for worker archive: %s (from %s)",
            cert_dst,
            cluster_src,
        )
        sys.exit(1)
    LOG.info("Worker archive cluster public files: %s", ", ".join(copied))


def stage_worker_secure(spool_dir: str, stage_secure: str) -> None:
    """Stage secure material for the worker archive (public CA only).

    The control-plane node private key is not copied. Each job VM receives its
    own node certificate from the control plane after the archive is unpacked.
    SSH host keys are generated on each VM at first boot.
    """
    cluster_src = os.path.join(spool_dir, "secure", "cluster")
    if not os.path.isdir(cluster_src):
        LOG.error(f"No such key directory: {cluster_src}")
        sys.exit(1)
    make_dirs(stage_secure)
    stage_worker_cluster_public(cluster_src, os.path.join(stage_secure, "cluster"))
    make_dirs(os.path.join(stage_secure, "node"))
    make_dirs(os.path.join(stage_secure, "peers"))
    make_dirs(os.path.join(stage_secure, "host"))


def _is_host_private_member(normalized: str) -> bool:
    if WORKER_HOST_KEY_PREFIX not in normalized:
        return False
    base = os.path.basename(normalized)
    return base.startswith("ssh_host_") and not base.endswith(".pub")


def worker_archive_denied_members(member_names: list[str]) -> list[str]:
    """Return archive member names that must never appear in swm-worker.tar.gz."""
    denied: list[str] = []
    for name in member_names:
        normalized = name.replace("\\", "/")
        if _is_host_private_member(normalized):
            denied.append(name)
            continue
        for bad in WORKER_ARCHIVE_DENY_SUBSTRINGS:
            if bad in normalized:
                denied.append(name)
                break
    return denied


def _secure_path(name: str) -> bool:
    parts = name.replace("\\", "/").split("/")
    return "secure" in parts


def _worker_tar_mode(tarinfo: tarfile.TarInfo) -> int:
    if tarinfo.isdir():
        return 0o700 if _secure_path(tarinfo.name) else 0o755
    if tarinfo.issym() or tarinfo.islnk():
        return 0o777
    base = os.path.basename(tarinfo.name)
    if base == "key.pem" or (base.startswith("ssh_host_") and not base.endswith(".pub")):
        return 0o600
    if tarinfo.mode & 0o111:
        return 0o755
    return 0o644


def _normalize_worker_tarinfo(tarinfo: tarfile.TarInfo) -> tarfile.TarInfo:
    tarinfo.uid = 0
    tarinfo.gid = 0
    tarinfo.uname = "root"
    tarinfo.gname = "root"
    tarinfo.mode = _worker_tar_mode(tarinfo)
    return tarinfo


def write_worker_archive(tmp_dir: str, archive_path: str, names: list[str]) -> None:
    """Write swm-worker.tar.gz with root ownership and restrictive modes."""
    with tarfile.open(archive_path, "w:gz") as tf:
        for name in names:
            abs_path = os.path.join(tmp_dir, name)
            tf.add(abs_path, arcname=name, recursive=True, filter=_normalize_worker_tarinfo)


def assert_worker_archive_safe(archive_path: str) -> None:
    """Fail if the worker tarball contains cluster/grid CA or host private material."""
    with tarfile.open(archive_path, "r:gz") as tf:
        names = tf.getnames()
    denied = worker_archive_denied_members(names)
    if denied:
        LOG.error(
            "Worker archive contains forbidden private material: %s",
            ", ".join(denied),
        )
        sys.exit(1)
    LOG.info("Worker archive CA private-key check passed: %s", archive_path)


def create_archive(opts: dict[str, str]) -> None:
    """Build swm-worker.tar.gz from a staged, pruned copy of the release.

    Always stages into a temp tree so pruning never deletes scheduler (or other)
    bits from a live skyport install under SWM_ROOT.
    """
    LOG.info("Create SkyPort worker archive")
    spool_dir = opts["SWM_SPOOL"]
    swm_version = opts["SWM_VERSION"]

    if opts.get("TESTING", False):
        build_dir = os.path.join(SWM_VERSION_DIR, "_build")
        release_dir = os.path.join(build_dir, "default", "rel", "swm")
        root_dir = os.path.join(build_dir, "packages")
        tmp_dir = os.path.join(root_dir, "swm")
    else:
        release_dir = os.path.join(opts["SWM_ROOT"], swm_version)
        root_dir = opts["SWM_ROOT"]
        tmp_dir = os.path.join(root_dir, ".worker-stage")

    if not os.path.isdir(release_dir):
        LOG.error(f"No such release directory: {release_dir}")
        sys.exit(1)

    make_dirs(root_dir)
    version_dir = os.path.join(tmp_dir, swm_version)
    copy_and_overwrite(release_dir, version_dir)
    prune_worker_release(version_dir)

    secure_dir = os.path.join(tmp_dir, "spool", "secure")
    stage_worker_secure(spool_dir, secure_dir)

    archive = f"{root_dir}/{PRODUCT}-worker.tar.gz"
    # Tar relative names from the stage dir: <version>/... and spool/secure/...
    write_worker_archive(tmp_dir, archive, [swm_version, "spool"])
    assert_worker_archive_safe(archive)
    LOG.info(f"Final worker SWM archive: {archive}")

    LOG.info(f"Remove temporary directory: {tmp_dir}")
    shutil.rmtree(tmp_dir)


def prune_worker_release(version_dir: str) -> None:
    """Remove skyport-only / non-runtime files from a staged worker release tree."""
    LOG.info(f"Prune worker release tree: {version_dir}")

    def rm_path(path: str) -> None:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
            LOG.info(f"  removed dir {path}")
        elif os.path.lexists(path):
            os.unlink(path)
            LOG.info(f"  removed file {path}")

    # Scheduler (partition/compute roles do not run wm_scheduler).
    rm_path(os.path.join(version_dir, "bin", "swm-sched"))
    rm_path(os.path.join(version_dir, "lib64"))

    # Cert tooling: worker VMs receive certs inside the archive.
    for name in ("create-cert.escript", "swm-create-cert"):
        rm_path(os.path.join(version_dir, "bin", name))

    # Dev / skyport-only scripts (job nodes need setup-swm-core, finalize, run, env).
    scripts_dir = os.path.join(version_dir, "scripts")
    for name in (
        "setup-skyport.sh",
        "update-worker.sh",
        "skyport-container-prompt.py",
    ):
        rm_path(os.path.join(scripts_dir, name))

    # Non-runtime priv (keep base.config, setup/, schema.json for job-node setup).
    # Strip both the release overlay copy and the swm application priv tree.
    non_runtime_priv = (
        "examples",
        "webui",
        "container",
        "openstack",
        "openapi.yaml",
    )
    for priv_dir in [os.path.join(version_dir, "priv")]:
        for name in non_runtime_priv:
            rm_path(os.path.join(priv_dir, name))

    lib_dir = os.path.join(version_dir, "lib")
    if os.path.isdir(lib_dir):
        for entry in os.listdir(lib_dir):
            # Safety net if an older release still bundled these apps.
            if entry.startswith(("compiler-", "tools-", "meck-")):
                rm_path(os.path.join(lib_dir, entry))
                continue
            if entry.startswith("swm-"):
                app_priv = os.path.join(lib_dir, entry, "priv")
                for name in non_runtime_priv:
                    rm_path(os.path.join(app_priv, name))

    # ERTS build/analysis tools (keep beam.smp, erl, escript, epmd, ...).
    for entry in os.listdir(version_dir):
        if not entry.startswith("erts-"):
            continue
        erts_bin = os.path.join(version_dir, entry, "bin")
        if not os.path.isdir(erts_bin):
            continue
        for name in (
            "erlc",
            "dialyzer",
            "typer",
            "ct_run",
            "erl.src",
            "start.src",
            "start_erl.src",
        ):
            rm_path(os.path.join(erts_bin, name))


def copy_and_overwrite(from_path: str, to_path: str) -> None:
    LOG.info(f"Copy/overwrite {from_path} -> {to_path}")
    if os.path.exists(to_path):
        shutil.rmtree(to_path)
    shutil.copytree(from_path, to_path)


def symlink_to_current(opts: dict[str, str]) -> None:
    if opts.get("TESTING", False):
        LOG.info("Do not create a symlink 'current'")
        return
    if opts.get("SKIP_SYMLINK_CURRENT", False):
        LOG.info("Do not create a symlink 'current' (shared /opt/swm from main)")
        return

    root_dir = opts["SWM_ROOT"]

    src = os.path.join(root_dir, opts["SWM_VERSION"])
    dst = os.path.join(root_dir, "current")

    if os.path.exists(dst):
        os.unlink(dst)
    os.symlink(src, dst)

    LOG.info("Create symlink %s -> %s" % (dst, src))


def main() -> None:
    opts = get_setup_options()
    setup_logger(opts)

    env(opts)
    get_defaults(opts)
    apply_job_node_defaults(opts)

    if opts.get("ARCHIVE", False):
        create_archive(opts)
    else:
        apply_input_from_user(opts)
        stop_vnode(None, opts, exit_on_fail=False)
        ensure_dirs(opts)
        generate_configs(opts)
        generate_certificates(opts)
        ensure_host_keys(opts)
        process = spawn_vnode(opts)
        wait_vnode(opts)
        load_db_configs(opts)
        stop_vnode(process, opts)
        if not opts.get("SKIP_ARCHIVE", False):
            create_archive(opts)
        else:
            LOG.info("Skip worker archive creation (job node)")
        symlink_to_current(opts)

    print("Sky Port configuration initialized")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print()
        sys.exit(0)
