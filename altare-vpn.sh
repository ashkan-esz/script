#!/usr/bin/env bash
# altare-vpn.sh - one-command Shadowsocks VPN installer for Altare/proot containers.
#
# Installs Xray with a loopback-only Shadowsocks inbound, a local paramiko SSH
# backend, and a TCP mux on the container's single public SSH port:
#   SSH traffic  -> local SSH backend
#   everything else -> Shadowsocks
#
# One-command usage:
#   bash altare-vpn.sh
#   bash altare-vpn.sh --host cz-prg01.altare.global
#
# Options:
#   --host HOST          Public hostname/IP used in the ss:// link
#   --port PORT          Public mux port (default: SERVER_PORT, else existing, else 26024)
#   --ss-password PASS   Shadowsocks password (default: existing, else random hex)
#   --ssh-password PASS  SSH backend password (default: existing, env, else ashkanaz2828)
#   --reconfigure        Update config/scripts, preserving credentials and link
#   --status             Show status and current link
#   -h, --help           Show help

set -Eeuo pipefail
umask 077

VERSION="v26.3.27"
BASE="/etc/altare-vpn"
STATE_FILE="$BASE/state.json"
XRAY_CONFIG="$BASE/xray.json"
XRAY_DIR="/usr/local/lib/altare-vpn"
XRAY_BIN="$XRAY_DIR/xray"
SSH_SERVER="$BASE/ssh_server.py"
MUX_SCRIPT="$BASE/mux.py"
START_SCRIPT="$BASE/start.sh"
SSH_PASSWORD_FILE="$BASE/ssh_password"
HOST_KEY="$BASE/ssh_host_rsa_key"
CTL="/usr/local/bin/altare-vpn-ctl"
AUTOSTART="/etc/profile.d/altare-vpn.sh"
LINK_FILE="/root/shadowsocks-link.txt"
PID_XRAY="/run/altare-vpn-xray.pid"
PID_SSH="/run/altare-vpn-ssh.pid"
PID_MUX="/run/altare-vpn-mux.pid"
LOG_XRAY="/var/log/altare-vpn-xray.log"
LOG_SSH="/var/log/altare-vpn-ssh.log"
LOG_MUX="/var/log/altare-vpn-mux.log"
DEFAULT_SSH_PASSWORD="ashkanaz2828"
SS_METHOD="chacha20-ietf-poly1305"

HOST=""
PUBLIC_PORT=""
SS_PASSWORD=""
SSH_PASSWORD=""
SS_PORT=""
SSH_PORT=""
HOST_ARG=""
PORT_ARG=""
SS_PASSWORD_ARG=""
SSH_PASSWORD_ARG=""
RECONFIGURE=false
STATUS_ONLY=false
STATE_EXISTS=false
TMP_DIR=""

die() {
    printf 'altare-vpn: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n ${TMP_DIR:-} && -d $TMP_DIR ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

parse_args() {
    while (($#)); do
        case $1 in
            --host|--domain)
                (($# >= 2)) || die "$1 requires a value"
                HOST_ARG=$2
                shift 2
                ;;
            --host=*|--domain=*) HOST_ARG=${1#*=}; shift ;;
            --port)
                (($# >= 2)) || die "--port requires a value"
                PORT_ARG=$2
                shift 2
                ;;
            --port=*) PORT_ARG=${1#*=}; shift ;;
            --ss-password)
                (($# >= 2)) || die "--ss-password requires a value"
                SS_PASSWORD_ARG=$2
                shift 2
                ;;
            --ss-password=*) SS_PASSWORD_ARG=${1#*=}; shift ;;
            --ssh-password)
                (($# >= 2)) || die "--ssh-password requires a value"
                SSH_PASSWORD_ARG=$2
                shift 2
                ;;
            --ssh-password=*) SSH_PASSWORD_ARG=${1#*=}; shift ;;
            --reconfigure) RECONFIGURE=true; shift ;;
            --status) STATUS_ONLY=true; shift ;;
            -h|--help)
                sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
                exit 0
                ;;
            *) die "unknown option: $1 (try --help)" ;;
        esac
    done
}

ensure_dependencies() {
    local -a missing=()
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v unzip >/dev/null 2>&1 || missing+=(unzip)
    command -v openssl >/dev/null 2>&1 || missing+=(openssl)
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
    if ! command -v python3 >/dev/null 2>&1; then
        missing+=(python3 python3-paramiko)
    elif ! python3 -c 'import paramiko' >/dev/null 2>&1; then
        missing+=(python3-paramiko)
    fi
    ((${#missing[@]} == 0)) && return 0
    command -v apt-get >/dev/null 2>&1 || die "missing dependencies (${missing[*]}) and apt-get is unavailable"
    printf 'Installing required packages: %s\n' "${missing[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
}

validate_host() {
    [[ -n $HOST && ${#HOST} -le 253 && $HOST =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "invalid public host: $HOST"
}

validate_port_value() {
    local label=$1 value=$2
    [[ $value =~ ^[0-9]{1,5}$ ]] || die "invalid $label: $value"
    value=$((10#$value))
    (( value >= 1 && value <= 65535 )) || die "$label out of range: $value"
    printf '%s' "$value"
}

validate_password() {
    local label=$1 value=$2
    [[ -n $value && $value != *$'\n'* && $value != *$'\r'* ]] || die "$label cannot be empty or contain newlines"
}

load_state() {
    local values
    if ! values=$(python3 - "$STATE_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    state = json.load(fh)
if state.get("schema") != 1:
    raise SystemExit(1)
for key in ("host", "ss_password"):
    value = state.get(key)
    if not isinstance(value, str) or not value or "\n" in value or "\r" in value:
        raise SystemExit(1)
for key in ("port", "ss_port", "ssh_port"):
    value = state.get(key)
    if not isinstance(value, int) or isinstance(value, bool) or not 1 <= value <= 65535:
        raise SystemExit(1)
print(state["host"])
print(state["port"])
print(state["ss_password"])
print(state["ss_port"])
print(state["ssh_port"])
PY
    ); then
        die "state file is invalid: $STATE_FILE"
    fi
    local -a fields=()
    mapfile -t fields <<< "$values"
    [[ ${#fields[@]} -eq 5 ]] || die "state file is invalid: $STATE_FILE"
    HOST=${fields[0]}
    PUBLIC_PORT=${fields[1]}
    SS_PASSWORD=${fields[2]}
    SS_PORT=${fields[3]}
    SSH_PORT=${fields[4]}
}

save_state() {
    python3 - "$STATE_FILE" "$HOST" "$PUBLIC_PORT" "$SS_PASSWORD" "$SS_PORT" "$SSH_PORT" <<'PY'
import json
import os
import sys

path = sys.argv[1]
state = {
    "schema": 1,
    "host": sys.argv[2],
    "port": int(sys.argv[3]),
    "ss_password": sys.argv[4],
    "ss_port": int(sys.argv[5]),
    "ssh_port": int(sys.argv[6]),
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
    fh.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
}

resolve_settings() {
    if [[ -f $STATE_FILE ]]; then
        STATE_EXISTS=true
        load_state
    fi
    if [[ $STATE_EXISTS == false && $RECONFIGURE == true ]]; then
        die "--reconfigure requires an existing installation"
    fi

    if [[ $STATE_EXISTS == false ]]; then
        HOST=${HOST_ARG:-${PUBLIC_HOST:-${PUBLIC_DOMAIN:-${SERVER_IP:-}}}}
        PUBLIC_PORT=${PORT_ARG:-${SERVER_PORT:-26024}}
        SS_PASSWORD=${SS_PASSWORD_ARG:-$(openssl rand -hex 24)}
    else
        HOST=${HOST_ARG:-$HOST}
        PUBLIC_PORT=${PORT_ARG:-$PUBLIC_PORT}
        if [[ -n $SS_PASSWORD_ARG ]]; then
            SS_PASSWORD=$SS_PASSWORD_ARG
        fi
    fi

    validate_host
    PUBLIC_PORT=$(validate_port_value "public port" "$PUBLIC_PORT")
    validate_password "Shadowsocks password" "$SS_PASSWORD"

    local existing_ssh_password=""
    if [[ -f $SSH_PASSWORD_FILE ]]; then
        existing_ssh_password=$(<"$SSH_PASSWORD_FILE")
    fi
    if [[ -n $SSH_PASSWORD_ARG ]]; then
        SSH_PASSWORD=$SSH_PASSWORD_ARG
    elif [[ $STATE_EXISTS == true && -n $existing_ssh_password ]]; then
        SSH_PASSWORD=$existing_ssh_password
    elif [[ -n ${ALTARE_VPN_SSH_PASSWORD:-} ]]; then
        SSH_PASSWORD=$ALTARE_VPN_SSH_PASSWORD
    elif [[ -n ${EZXRAY_SSH_PASSWORD:-} ]]; then
        SSH_PASSWORD=$EZXRAY_SSH_PASSWORD
    elif [[ -n $existing_ssh_password ]]; then
        SSH_PASSWORD=$existing_ssh_password
    else
        SSH_PASSWORD=$DEFAULT_SSH_PASSWORD
    fi
    validate_password "SSH password" "$SSH_PASSWORD"
}

port_is_bound() {
    python3 - "$1" <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    sock.bind(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(0)
finally:
    sock.close()
sys.exit(1)
PY
}

pick_free_port() {
    local start=$1 candidate i
    for ((i = 0; i < 200; i++)); do
        candidate=$((start + i))
        if ((candidate > 65535)); then
            candidate=$((1024 + (candidate % 60000)))
        fi
        [[ $candidate == "$PUBLIC_PORT" ]] && continue
        if ! port_is_bound "$candidate"; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    die "could not find a free local port starting at $start"
}

download_xray() {
    mkdir -p "$XRAY_DIR"
    if [[ -x $XRAY_BIN ]]; then
        return 0
    fi
    local asset sha256 archive extract_dir
    case $(uname -m) in
        x86_64|amd64)
            asset="Xray-linux-64.zip"
            sha256="23cd9af937744d97776ee35ecad4972cf4b2109d1e0fe6be9930467608f7c8ae"
            ;;
        aarch64|arm64)
            asset="Xray-linux-arm64-v8a.zip"
            sha256="4d30283ae614e3057f730f67cd088a42be6fdf91f8639d82cb69e48cde80413c"
            ;;
        *)
            die "unsupported CPU architecture: $(uname -m)"
            ;;
    esac
    archive="$TMP_DIR/$asset"
    extract_dir="$TMP_DIR/xray-release"
    mkdir -p "$extract_dir"
    printf 'Downloading Xray %s...\n' "$VERSION"
    curl --fail --silent --show-error --location --retry 3 \
        "https://github.com/XTLS/Xray-core/releases/download/${VERSION}/${asset}" \
        --output "$archive"
    printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check --status || die "Xray checksum verification failed"
    unzip -q "$archive" xray -d "$extract_dir"
    [[ -f $extract_dir/xray ]] || die "Xray archive did not contain the xray binary"
    install -m 0755 "$extract_dir/xray" "$XRAY_BIN"
}

write_ssh_host_key() {
    if [[ -s $HOST_KEY ]]; then
        chmod 600 "$HOST_KEY" 2>/dev/null || true
        return 0
    fi
    python3 - "$HOST_KEY" <<'PY' || die "could not generate SSH host key"
import sys
from paramiko import RSAKey

key = RSAKey.generate(3072)
key.write_private_key_file(sys.argv[1], password=None)
PY
    chmod 600 "$HOST_KEY"
}

write_ssh_password_file() {
    local current=""
    if [[ -f $SSH_PASSWORD_FILE ]]; then
        current=$(<"$SSH_PASSWORD_FILE")
    fi
    if [[ $current == "$SSH_PASSWORD" ]]; then
        chmod 600 "$SSH_PASSWORD_FILE" 2>/dev/null || true
        return 0
    fi
    printf '%s\n' "$SSH_PASSWORD" > "$SSH_PASSWORD_FILE.tmp"
    chmod 600 "$SSH_PASSWORD_FILE.tmp"
    mv -f -- "$SSH_PASSWORD_FILE.tmp" "$SSH_PASSWORD_FILE"
}

write_xray_config() {
    local tmp="${XRAY_CONFIG%.json}.new.$$.json"
    python3 - "$tmp" "$SS_PORT" "$SS_PASSWORD" "$SS_METHOD" <<'PY'
import json
import sys

path, port, password, method = sys.argv[1:]
config = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "tag": "shadowsocks",
        "listen": "127.0.0.1",
        "port": int(port),
        "protocol": "shadowsocks",
        "settings": {
            "method": method,
            "password": password,
            "network": "tcp,udp",
        },
    }],
    "outbounds": [{"protocol": "freedom", "tag": "direct"}],
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(config, fh, indent=2)
    fh.write("\n")
PY
    "$XRAY_BIN" run -test -config "$tmp" >/dev/null 2>&1 || die "Xray rejected generated config"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$XRAY_CONFIG"
}

write_ctl_script() {
    cat > "$CTL" <<EOF
#!/usr/bin/env bash
set -u
PIDFILE="$PID_XRAY"
LOGFILE="$LOG_XRAY"
BIN="$XRAY_BIN"
CONFIG="$XRAY_CONFIG"

is_running() {
    [[ -f \$PIDFILE ]] || return 1
    local pid
    pid=\$(cat "\$PIDFILE" 2>/dev/null || true)
    [[ \$pid =~ ^[0-9]+\$ ]] || return 1
    kill -0 "\$pid" 2>/dev/null || return 1
}

start_service() {
    if is_running; then return 0; fi
    setsid "\$BIN" run -config "\$CONFIG" >>"\$LOGFILE" 2>&1 </dev/null &
    echo \$! > "\$PIDFILE"
    sleep 0.7
    is_running || { echo "altare-vpn: Xray failed to start; see \$LOGFILE" >&2; return 1; }
}

stop_service() {
    local pid
    if [[ -f \$PIDFILE ]]; then
        pid=\$(cat "\$PIDFILE" 2>/dev/null || true)
        if [[ \$pid =~ ^[0-9]+\$ ]]; then
            kill "\$pid" 2>/dev/null || true
            for _ in 1 2 3 4 5; do kill -0 "\$pid" 2>/dev/null || break; sleep 0.2; done
            kill -9 "\$pid" 2>/dev/null || true
        fi
        rm -f "\$PIDFILE"
    fi
    return 0
}

case "\${1:-status}" in
    start) start_service ;;
    stop) stop_service ;;
    restart) stop_service; start_service ;;
    is-active) if is_running; then exit 0; else exit 3; fi ;;
    status) if is_running; then echo "active (\$(cat "\$PIDFILE"))"; else echo "inactive"; exit 3; fi ;;
    *) echo "Usage: \$0 {start|stop|restart|status|is-active}" >&2; exit 2 ;;
esac
EOF
    chmod 755 "$CTL"
}

write_ssh_server_py() {
    cat > "$SSH_SERVER" <<'ALTARE_SSH_SERVER_EOF'
#!/usr/bin/env python3
import os
import pty
import select
import socket
import subprocess
import threading
import fcntl
import struct
import termios
import time

import paramiko

HOST_KEY_PATH = "/etc/altare-vpn/ssh_host_rsa_key"
PASSWORD_FILE = "/etc/altare-vpn/ssh_password"


def load_password():
    env_password = os.environ.get("ALTARE_VPN_SSH_PASSWORD")
    if env_password:
        return env_password
    try:
        with open(PASSWORD_FILE, encoding="utf-8") as handle:
            return handle.read().strip()
    except Exception:
        return "ashkanaz2828"


PASSWORD = load_password()
LISTEN_HOST = os.environ.get("ALTARE_VPN_SSH_LISTEN", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("ALTARE_VPN_SSH_PORT", "2222"))
HOST_KEY = paramiko.RSAKey(filename=HOST_KEY_PATH)


class ChannelState:
    def __init__(self):
        self.event = threading.Event()
        self.command = None
        self.pty_info = None
        self.env = {}


class Server(paramiko.ServerInterface):
    def __init__(self):
        self.lock = threading.Lock()
        self.states = {}
        self.forwards = {}

    def check_channel_direct_tcpip_request(self, chanid, origin, destination):
        with self.lock:
            self.forwards[chanid] = destination
        return paramiko.OPEN_SUCCEEDED

    def pop_forward(self, chanid):
        with self.lock:
            return self.forwards.pop(chanid, None)

    def state(self, channel):
        with self.lock:
            st = self.states.get(channel)
            if st is None:
                st = ChannelState()
                self.states[channel] = st
            return st

    def check_auth_password(self, username, password):
        if username == "root" and password == load_password():
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def get_allowed_auths(self, username):
        return "password"

    def check_channel_request(self, kind, chanid):
        if kind == "session":
            return paramiko.OPEN_SUCCEEDED
        return paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_pty_request(self, channel, term, width, height, pixelwidth, pixelheight, modes):
        term = term.decode() if isinstance(term, bytes) else term
        self.state(channel).pty_info = (term or "xterm", width, height)
        return True

    def check_channel_env_request(self, channel, name, value):
        name = name.decode() if isinstance(name, bytes) else name
        value = value.decode() if isinstance(value, bytes) else value
        self.state(channel).env[name] = value
        return True

    def check_channel_window_change_request(self, channel, width, height, pixelwidth, pixelheight):
        st = self.state(channel)
        if st.pty_info:
            st.pty_info = (st.pty_info[0], width, height)
        return True

    def check_channel_exec_request(self, channel, command):
        st = self.state(channel)
        st.command = command.decode() if isinstance(command, bytes) else command
        st.event.set()
        return True

    def check_channel_shell_request(self, channel):
        self.state(channel).event.set()
        return True


def base_env(term=None):
    return {
        "HOME": "/root",
        "USER": "root",
        "LOGNAME": "root",
        "SHELL": "/bin/bash",
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "LANG": "C.UTF-8",
        "TERM": term or "xterm",
    }


def run_exec(chan, st):
    env = base_env()
    env.update({k: v for k, v in st.env.items() if not k.startswith("LD_")})
    try:
        proc = subprocess.Popen(
            ["/bin/bash", "-lc", st.command],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            cwd="/root",
            env=env,
            close_fds=True,
        )
    except Exception as exc:
        chan.sendall(f"exec failed: {exc}\n".encode())
        chan.send_exit_status(127)
        chan.close()
        return
    in_fd = proc.stdin.fileno()
    out_fd = proc.stdout.fileno()
    os.set_blocking(in_fd, False)
    os.set_blocking(out_fd, False)
    stdin_open = True
    code = 1
    try:
        while True:
            rlist = [out_fd]
            if stdin_open:
                rlist.append(chan)
            try:
                ready, _, _ = select.select(rlist, [], [], 0.2)
            except Exception:
                break
            if out_fd in ready:
                try:
                    data = os.read(out_fd, 65536)
                except BlockingIOError:
                    data = None
                if data:
                    chan.sendall(data)
                else:
                    break
            if stdin_open and chan in ready:
                try:
                    data = chan.recv(65536)
                except Exception:
                    data = b""
                if not data:
                    stdin_open = False
                    try:
                        proc.stdin.close()
                    except Exception:
                        pass
                else:
                    try:
                        proc.stdin.write(data)
                        proc.stdin.flush()
                    except Exception:
                        stdin_open = False
            if proc.poll() is not None:
                while True:
                    try:
                        data = os.read(out_fd, 65536)
                    except Exception:
                        data = b""
                    if not data:
                        break
                    chan.sendall(data)
                code = proc.returncode if proc.returncode is not None else 1
                break
        if proc.poll() is None:
            try:
                code = proc.wait(timeout=2)
            except Exception:
                proc.kill()
                code = 1
    finally:
        try:
            chan.send_exit_status(code if isinstance(code, int) and code >= 0 else 1)
        except Exception:
            pass
        try:
            chan.close()
        except Exception:
            pass


def run_shell(chan, st):
    term, width, height = st.pty_info or ("xterm", 80, 24)
    env = base_env(term)
    env.update({k: v for k, v in st.env.items() if not k.startswith("LD_")})
    master_fd, slave_fd = pty.openpty()
    try:
        fcntl.ioctl(master_fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))
    except Exception:
        pass

    def preexec():
        os.setsid()
        try:
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        except Exception:
            pass

    try:
        proc = subprocess.Popen(
            ["/bin/bash", "-l"],
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd="/root",
            env=env,
            preexec_fn=preexec,
            close_fds=True,
        )
    except Exception as exc:
        os.close(master_fd)
        os.close(slave_fd)
        chan.sendall(f"shell failed: {exc}\n".encode())
        chan.send_exit_status(127)
        chan.close()
        return
    os.close(slave_fd)
    os.set_blocking(master_fd, False)
    code = 1
    try:
        while True:
            try:
                ready, _, _ = select.select([master_fd, chan], [], [], 0.2)
            except Exception:
                break
            if master_fd in ready:
                try:
                    data = os.read(master_fd, 65536)
                except BlockingIOError:
                    data = None
                except OSError:
                    data = b""
                if data:
                    chan.sendall(data)
                else:
                    break
            if chan in ready:
                try:
                    data = chan.recv(65536)
                except Exception:
                    data = b""
                if not data:
                    break
                try:
                    os.write(master_fd, data)
                except Exception:
                    break
            if proc.poll() is not None:
                try:
                    while True:
                        data = os.read(master_fd, 65536)
                        if not data:
                            break
                        chan.sendall(data)
                except Exception:
                    pass
                code = proc.returncode if proc.returncode is not None else 1
                break
        if proc.poll() is None:
            try:
                code = proc.wait(timeout=1)
            except Exception:
                proc.terminate()
                code = 1
    finally:
        try:
            os.close(master_fd)
        except Exception:
            pass
        try:
            chan.send_exit_status(code if isinstance(code, int) and code >= 0 else 1)
        except Exception:
            pass
        try:
            chan.close()
        except Exception:
            pass


def run_channel(chan, srv):
    try:
        st = srv.state(chan)
        if not st.event.wait(15):
            chan.close()
            return
        if st.command is not None:
            run_exec(chan, st)
        else:
            run_shell(chan, st)
    except Exception:
        try:
            chan.close()
        except Exception:
            pass
    finally:
        with srv.lock:
            srv.states.pop(chan, None)


def run_forward(chan, destination):
    host, port = destination
    try:
        sock = socket.create_connection((host, int(port)), timeout=10)
    except Exception:
        try:
            chan.close()
        except Exception:
            pass
        return

    def c2s():
        try:
            while True:
                data = chan.recv(65536)
                if not data:
                    break
                sock.sendall(data)
        except Exception:
            pass
        try:
            sock.shutdown(socket.SHUT_WR)
        except Exception:
            pass

    def s2c():
        try:
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chan.sendall(data)
        except Exception:
            pass
        try:
            chan.close()
        except Exception:
            pass

    t1 = threading.Thread(target=c2s, daemon=True)
    t2 = threading.Thread(target=s2c, daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    try:
        sock.close()
    except Exception:
        pass
    try:
        chan.close()
    except Exception:
        pass


def handle_client(conn, addr):
    transport = paramiko.Transport(conn)
    transport.add_server_key(HOST_KEY)
    transport.local_version = "SSH-2.0-AltareVPN"
    srv = Server()
    try:
        transport.start_server(server=srv)
    except Exception:
        try:
            conn.close()
        except Exception:
            pass
        return
    while transport.is_active():
        try:
            chan = transport.accept(1)
        except Exception:
            break
        if chan is None:
            continue
        dest = srv.pop_forward(chan.get_id())
        if dest is not None:
            threading.Thread(target=run_forward, args=(chan, dest), daemon=True).start()
        else:
            threading.Thread(target=run_channel, args=(chan, srv), daemon=True).start()
    try:
        transport.close()
    except Exception:
        pass


def main():
    srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_sock.bind((LISTEN_HOST, LISTEN_PORT))
    srv_sock.listen(64)
    while True:
        try:
            conn, addr = srv_sock.accept()
        except Exception:
            continue
        conn.settimeout(None)
        threading.Thread(target=handle_client, args=(conn, addr), daemon=True).start()


if __name__ == "__main__":
    main()
ALTARE_SSH_SERVER_EOF
    chmod 700 "$SSH_SERVER"
}

write_mux_py() {
    cat > "$MUX_SCRIPT" <<'ALTARE_MUX_PY_EOF'
#!/usr/bin/env python3
import os
import socket
import threading

LISTEN_HOST = os.environ.get("VPN_MUX_HOST", "0.0.0.0")
PUBLIC_PORT = int(os.environ["VPN_PUBLIC_PORT"])
SSH_TARGET = ("127.0.0.1", int(os.environ["VPN_SSH_PORT"]))
SS_TARGET = ("127.0.0.1", int(os.environ["VPN_SS_PORT"]))


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    try:
        dst.shutdown(socket.SHUT_WR)
    except Exception:
        pass


def relay(client, target):
    try:
        upstream = socket.create_connection(target, timeout=5)
    except Exception:
        client.close()
        return
    t1 = threading.Thread(target=pump, args=(client, upstream), daemon=True)
    t2 = threading.Thread(target=pump, args=(upstream, client), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    for sock in (client, upstream):
        try:
            sock.close()
        except Exception:
            pass


def handle(client):
    try:
        head = client.recv(64, socket.MSG_PEEK)
    except Exception:
        client.close()
        return
    if not head:
        client.close()
        return
    target = SSH_TARGET if head.startswith(b"SSH-2.0") else SS_TARGET
    relay(client, target)


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((LISTEN_HOST, PUBLIC_PORT))
    server.listen(128)
    while True:
        try:
            client, _ = server.accept()
        except Exception:
            continue
        client.settimeout(None)
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
ALTARE_MUX_PY_EOF
    chmod 700 "$MUX_SCRIPT"
}

write_start_script() {
    cat > "$START_SCRIPT" <<'ALTARE_START_SCRIPT_EOF'
#!/usr/bin/env bash
set -u

BASE=/etc/altare-vpn
STATE=$BASE/state.json
CTL=/usr/local/bin/altare-vpn-ctl
SSH_PID=/run/altare-vpn-ssh.pid
MUX_PID=/run/altare-vpn-mux.pid
SSH_LOG=/var/log/altare-vpn-ssh.log
MUX_LOG=/var/log/altare-vpn-mux.log

alive() {
    local pf=$1 expected=$2 pid
    [[ -f $pf ]] || return 1
    pid=$(cat "$pf" 2>/dev/null || true)
    [[ $pid =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$expected"
}

read_state() {
    python3 - "$STATE" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as fh:
    state = json.load(fh)
print(state["port"])
print(state["ssh_port"])
print(state["ss_port"])
PY
}

mkdir -p /run

if [ -x "$CTL" ]; then
    "$CTL" is-active >/dev/null 2>&1 || "$CTL" start >/dev/null 2>&1 || true
fi

STATE_VALUES=$(read_state 2>/dev/null || true)
[ -n "$STATE_VALUES" ] || exit 0
mapfile -t VALUES <<< "$STATE_VALUES"
PUBLIC_PORT=${VALUES[0]:-}
SSH_PORT=${VALUES[1]:-}
SS_PORT=${VALUES[2]:-}
[[ $PUBLIC_PORT =~ ^[0-9]+$ && $SSH_PORT =~ ^[0-9]+$ && $SS_PORT =~ ^[0-9]+$ ]] || exit 0

if ! alive "$SSH_PID" ssh_server.py; then
    setsid env ALTARE_VPN_SSH_PORT="$SSH_PORT" python3 "$BASE/ssh_server.py" >>"$SSH_LOG" 2>&1 </dev/null &
    echo $! > "$SSH_PID"
    sleep 0.5
fi

if ! alive "$MUX_PID" mux.py; then
    if pgrep -x altare-sshd >/dev/null 2>&1; then
        pkill -x altare-sshd 2>/dev/null || true
        for _ in $(seq 1 40); do
            pgrep -x altare-sshd >/dev/null 2>&1 || break
            sleep 0.1
        done
    fi
    for _ in $(seq 1 50); do
        if PORT="$PUBLIC_PORT" python3 -c 'import os,socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(1 if s.connect_ex(("127.0.0.1",int(os.environ["PORT"])))==0 else 0)' >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    setsid env VPN_PUBLIC_PORT="$PUBLIC_PORT" VPN_SSH_PORT="$SSH_PORT" VPN_SS_PORT="$SS_PORT" python3 "$BASE/mux.py" >>"$MUX_LOG" 2>&1 </dev/null &
    echo $! > "$MUX_PID"
    sleep 0.5
fi
ALTARE_START_SCRIPT_EOF
    chmod 700 "$START_SCRIPT"
}

write_autostart_hook() {
    cat > "$AUTOSTART" <<'EOF'
if [ -x /etc/altare-vpn/start.sh ]; then
    setsid /etc/altare-vpn/start.sh >/var/log/altare-vpn-autostart.log 2>&1 </dev/null &
fi
EOF
    chmod 644 "$AUTOSTART"
}

pid_alive_cmd() {
    local pf=$1 expected=$2 pid
    [[ -f $pf ]] || return 1
    pid=$(cat "$pf" 2>/dev/null || true)
    [[ $pid =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$expected"
}

ensure_local_ssh_backend() {
    if pid_alive_cmd "$PID_SSH" ssh_server.py; then
        return 0
    fi
    setsid env ALTARE_VPN_SSH_PORT="$SSH_PORT" python3 "$SSH_SERVER" >>"$LOG_SSH" 2>&1 </dev/null &
    echo $! > "$PID_SSH"
    sleep 0.7
    pid_alive_cmd "$PID_SSH" ssh_server.py
}

make_link() {
    local userinfo
    userinfo=$(printf '%s:%s' "$SS_METHOD" "$SS_PASSWORD" | base64 | tr -d '\n')
    printf 'ss://%s@%s:%s#AltareVPN-%s' "$userinfo" "$HOST" "$PUBLIC_PORT" "$PUBLIC_PORT"
}

show_status() {
    local xray_state="inactive" ssh_state="inactive" mux_state="inactive"
    if [[ -x $CTL ]] && "$CTL" is-active >/dev/null 2>&1; then
        xray_state="active"
    fi
    if pid_alive_cmd "$PID_SSH" ssh_server.py; then
        ssh_state="active"
    fi
    if pid_alive_cmd "$PID_MUX" mux.py; then
        mux_state="active"
    fi
    printf 'Installation: installed\n'
    printf 'Host: %s\n' "$HOST"
    printf 'Public port: %s\n' "$PUBLIC_PORT"
    printf 'Xray active: %s (local Shadowsocks port %s)\n' "$xray_state" "$SS_PORT"
    printf 'SSH backend active: %s (local port %s)\n' "$ssh_state" "$SSH_PORT"
    printf 'Mux active: %s\n' "$mux_state"
    printf 'Link: %s\n' "$(make_link)"
}

activate_mux() {
    if pid_alive_cmd "$PID_MUX" mux.py; then
        return 0
    fi
    if pgrep -x altare-sshd >/dev/null 2>&1; then
        printf 'Scheduling mux takeover of public port %s in 3 seconds...\n' "$PUBLIC_PORT"
        setsid bash -c "sleep 3; exec $START_SCRIPT" >>/var/log/altare-vpn-autostart.log 2>&1 </dev/null &
    else
        "$START_SCRIPT" >>/var/log/altare-vpn-autostart.log 2>&1 || true
    fi
}

run_install() {
    TMP_DIR=$(mktemp -d)
    ensure_dependencies
    resolve_settings

    mkdir -p "$BASE" "$XRAY_DIR"
    if [[ $STATE_EXISTS == false ]]; then
        SS_PORT=$(pick_free_port 18446)
        SSH_PORT=$(pick_free_port 2222)
    fi

    download_xray
    write_ssh_host_key
    write_ssh_password_file
    write_xray_config
    write_ctl_script
    write_ssh_server_py
    write_mux_py
    write_start_script
    write_autostart_hook
    save_state

    "$CTL" restart || die "could not start Xray"
    ensure_local_ssh_backend || die "could not start local SSH backend on 127.0.0.1:$SSH_PORT"

    local link
    link=$(make_link)
    printf '%s\n' "$link" > "$LINK_FILE"
    chmod 600 "$LINK_FILE"

    printf '\nAltare VPN installed.\n'
    printf 'Final Shadowsocks link:\n%s\n' "$link"
    printf 'Link saved to %s\n' "$LINK_FILE"
    activate_mux
}

main() {
    parse_args "$@"
    if [[ $STATUS_ONLY == true ]]; then
        [[ -f $STATE_FILE ]] || die "not installed"
        command -v python3 >/dev/null 2>&1 || die "python3 is required to read state"
        load_state
        show_status
        return 0
    fi
    if [[ -f $STATE_FILE && $RECONFIGURE == false ]]; then
        ensure_dependencies
        load_state
        show_status
        return 0
    fi
    run_install
}

main "$@"
