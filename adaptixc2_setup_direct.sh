#!/usr/bin/env bash
set -euo pipefail

# --- Uniform Lab Defaults (adjust as needed) ---
WORK_DIR="${HOME}/hack"
REPO_DIR="${WORK_DIR}/AdaptixC2"
EXT_KIT_SRC="${WORK_DIR}/Extension-Kit"
MOVE_EXT_KIT=1                      # Set to 0 to exempt Extension-Kit from moving
REPO_URL="https://github.com/Adaptix-Framework/AdaptixC2.git"

BIND_IP="127.0.0.1"                 # Local lab bind/connect IP (use 0.0.0.0 in profile if needed)
SERVER_PORT="4321"                  # Default teamserver port in upstream profiles
ENDPOINT="/endpoint"                # Default endpoint URN
SERVER_PASS="ChangeMe_LabPass!"     # Override via ADAPTIX_PASS env var
CERT_DAYS="3650"

# Optional: clean up conflicting apt package first if you want a pure source install
PURGE_APT=0
INSTALL_COMMAND=1
COMMAND_PATH="/usr/local/bin/adaptixserver"

usage() {
  cat <<EOF
Usage: $0 [--ip <ip>] [--port <port>] [--password <pass>] [--keep-ext-kit] [--purge-apt] [--no-install-command]
  --ip         IP for certificate SAN and printed client URL (default: ${BIND_IP})
  --port       Teamserver port (default: ${SERVER_PORT})
  --password   Teamserver password (default: env ADAPTIX_PASS or built-in lab default)
  --keep-ext-kit Do not move ~/hack/Extension-Kit into ~/hack/AdaptixC2
  --purge-apt  Remove Kali's apt adaptixc2 package before building
  --no-install-command  Do not install /usr/local/bin/adaptixserver
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ip) BIND_IP="$2"; shift 2 ;;
    --port) SERVER_PORT="$2"; shift 2 ;;
    --password) SERVER_PASS="${2}"; shift 2 ;;
    --keep-ext-kit) MOVE_EXT_KIT=0; shift ;;
    --purge-apt) PURGE_APT=1; shift ;;
    --no-install-command) INSTALL_COMMAND=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

SERVER_PASS="${ADAPTIX_PASS:-$SERVER_PASS}"

if [[ "$PURGE_APT" -eq 1 ]]; then
  echo "[*] Removing apt adaptixc2 package..."
  sudo apt-get remove -y adaptixc2 || true
fi

mkdir -p "$WORK_DIR"

# 1. Clone or update AdaptixC2
if [[ -d "${REPO_DIR}/.git" ]]; then
  echo "[*] Updating existing repo at ${REPO_DIR}..."
  git -C "$REPO_DIR" pull --ff-only
else
  echo "[*] Cloning AdaptixC2 into ${REPO_DIR}..."
  git clone "$REPO_URL" "$REPO_DIR"
fi

cd "$REPO_DIR"

# 2. Pre-install dependencies (server + client) if upstream script exists
if [[ -f "./pre_install_linux_all.sh" ]]; then
  echo "[*] Running upstream pre-install dependencies..."
  sudo bash ./pre_install_linux_all.sh server || true
  sudo bash ./pre_install_linux_all.sh client || true
else
  echo "[!] pre_install_linux_all.sh not found; ensuring base build tools..."
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends \
    build-essential make git openssl mingw-w64 golang
fi

# 3. Build server, extenders, and client (tolerating target naming differences across versions)
echo "[*] Building server & extenders..."
if make -n server-ext >/dev/null 2>&1; then
  make server-ext
else
  make extenders || true
fi

echo "[*] Building client..."
if make -n client >/dev/null 2>&1; then
  make client
fi

DIST_DIR="${REPO_DIR}/dist"
mkdir -p "$DIST_DIR"

# 4. Generate self-signed TLS cert & key once (with SAN for local IP/localhost)
CRT_PATH="${DIST_DIR}/server.rsa.crt"
KEY_PATH="${DIST_DIR}/server.rsa.key"

if [[ ! -f "$CRT_PATH" || ! -f "$KEY_PATH" ]]; then
  echo "[*] Generating self-signed TLS certificate for ${BIND_IP}..."
  OPENSSL_CNF="$(mktemp)"
  trap 'rm -f "$OPENSSL_CNF"' EXIT
  cat >"$OPENSSL_CNF" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${BIND_IP}

[v3_req]
subjectAltName = @alt_names
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth

[alt_names]
IP.1 = ${BIND_IP}
IP.2 = 127.0.0.1
DNS.1 = localhost
EOF
  openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "$KEY_PATH" \
    -out "$CRT_PATH" \
    -days "$CERT_DAYS" \
    -config "$OPENSSL_CNF"
  chmod 600 "$KEY_PATH"
  chmod 644 "$CRT_PATH"
else
  echo "[*] Reusing existing TLS cert/key in ${DIST_DIR}."
fi

# 5. Move Extension-Kit into repo folder if requested
DEST_EXT_KIT="${REPO_DIR}/Extension-Kit"
if [[ "$MOVE_EXT_KIT" -eq 1 ]]; then
  if [[ -d "$EXT_KIT_SRC" && ! -e "$DEST_EXT_KIT" ]]; then
    echo "[*] Moving ${EXT_KIT_SRC} -> ${DEST_EXT_KIT}..."
    mv "$EXT_KIT_SRC" "$DEST_EXT_KIT"
  elif [[ -d "$DEST_EXT_KIT" ]]; then
    echo "[*] Extension-Kit already present at ${DEST_EXT_KIT}."
  else
    echo "[!] ${EXT_KIT_SRC} not found; skipping move."
  fi
fi

# 6. Write/update the local profile. Preserve the existing profile's optional sections.
PROFILE_PATH="${DIST_DIR}/profile.yaml"
if [[ -f "$PROFILE_PATH" ]]; then
  cp "$PROFILE_PATH" "${PROFILE_PATH}.bak.$(date +%Y%m%d%H%M%S)"
fi

python3 - "$PROFILE_PATH" "$SERVER_PORT" "$ENDPOINT" "$SERVER_PASS" "$CRT_PATH" "$KEY_PATH" <<'PY'
import json
import os
import re
import sys

path, port, endpoint, password, cert, key = sys.argv[1:]
values = {
    "port": str(port),
    "endpoint": endpoint,
    "password": password,
    "cert": os.path.abspath(cert),
    "key": os.path.abspath(key),
}

if os.path.isfile(path):
    with open(path, "r", encoding="utf-8") as f:
        content = f.read()

    def replace_key(src, name, value):
        # Patch the first matching top-level/simple key only; retain all other
        # profile sections and values. Review the profile if upstream changes
        # its schema or nests these keys differently.
        pattern = rf"(?m)^([ \t]*{re.escape(name)}[ \t]*:[ \t]*).*$"
        replacement = lambda match: match.group(1) + (
            json.dumps(value) if name in {"endpoint", "password", "cert", "key"}
            else value
        )
        if re.search(pattern, src):
            return re.sub(pattern, replacement, src, count=1)
        return src

    for name, value in values.items():
        content = replace_key(content, name, value)

    with open(path, "w", encoding="utf-8") as f:
        f.write(content)
else:
    with open(path, "w", encoding="utf-8") as f:
        f.write(
            "AdaptixServer:\n"
            f"  port: {values['port']}\n"
            f"  endpoint: {json.dumps(values['endpoint'])}\n"
            f"  password: {json.dumps(values['password'])}\n"
            "  only_password: true\n"
            f"  cert: {json.dumps(values['cert'])}\n"
            f"  key: {json.dumps(values['key'])}\n"
        )
PY

# 7. Install a stable command name. No per-run wrapper/launcher is created.
SERVER_BIN=""
if [[ -x "${DIST_DIR}/adaptixserver" ]]; then
  SERVER_BIN="${DIST_DIR}/adaptixserver"
elif [[ -x "${DIST_DIR}/AdaptixServer" ]]; then
  SERVER_BIN="${DIST_DIR}/AdaptixServer"
else
  echo "[!] Server binary not found in ${DIST_DIR}." >&2
  echo "[!] Inspect the build output and upstream Makefile; no command was installed." >&2
  exit 1
fi

if [[ "$INSTALL_COMMAND" -eq 1 ]]; then
  echo "[*] Installing ${COMMAND_PATH} -> ${SERVER_BIN}"
  sudo install -d -m 755 "$(dirname "$COMMAND_PATH")"
  sudo ln -sfn "$SERVER_BIN" "$COMMAND_PATH"
  echo "[+] Command installed: ${COMMAND_PATH}"
else
  echo "[*] Skipping command installation (--no-install-command)."
fi

cat <<EOF

[+] Done.
    Repo:          ${REPO_DIR}
    Extension-Kit: $( [[ -d "$DEST_EXT_KIT" ]] && echo "$DEST_EXT_KIT" || echo "$EXT_KIT_SRC (exempt/not moved)" )
    Cert/Key:      ${CRT_PATH} , ${KEY_PATH}
    Profile:       ${PROFILE_PATH}
    Server binary: ${SERVER_BIN}
    Command:       $( [[ "$INSTALL_COMMAND" -eq 1 ]] && echo "$COMMAND_PATH" || echo "not installed" )

Start the teamserver directly with:
    adaptixserver -profile "${PROFILE_PATH}"

Check supported command-line options with:
    adaptixserver -h

Stop the foreground server with Ctrl+C.
EOF