#!/usr/bin/env bash
set -euo pipefail

PKG_NAME="yvonta-cortex-cpu"
PKG_VERSION="${1:-0.0.1}"
PKG_ARCH="amd64"
MAINTAINER="Dirk Jan Buter <hello@yvonta.com>"
DESCRIPTION="Yvonta Cortex API service - CPU build (FastAPI, Whisper, Chatterbox TTS, Ollama proxy)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="$(mktemp -d)"
PKG_ROOT="${WORK_DIR}/${PKG_NAME}_${PKG_VERSION}_${PKG_ARCH}"

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

for required_file in "cortex.py" "requirements.txt" "entrypoint.sh"; do
    if [[ ! -f "${SCRIPT_DIR}/${required_file}" ]]; then
        echo "Error: Missing ${required_file} in ${SCRIPT_DIR}" >&2
        exit 1
    fi
done

echo "Staging CPU package files in ${PKG_ROOT}..."

mkdir -p \
    "${PKG_ROOT}/DEBIAN" \
    "${PKG_ROOT}/opt/${PKG_NAME}/app" \
    "${PKG_ROOT}/etc/default" \
    "${PKG_ROOT}/lib/systemd/system" \
    "${PKG_ROOT}/usr/local/bin"

cp "${SCRIPT_DIR}/cortex.py" "${PKG_ROOT}/opt/${PKG_NAME}/app/cortex.py"
cp "${SCRIPT_DIR}/requirements.txt" "${PKG_ROOT}/opt/${PKG_NAME}/app/requirements.txt"

cat <<EOF > "${PKG_ROOT}/opt/${PKG_NAME}/app/run.sh"
#!/usr/bin/env bash
set -euo pipefail

if [[ -f /etc/default/${PKG_NAME} ]]; then
    set -a
    # shellcheck disable=SC1091
    source /etc/default/${PKG_NAME}
    set +a
fi

export OLLAMA_BASE_URL="\${OLLAMA_BASE_URL:-http://127.0.0.1:11434}"
export CUDA_VISIBLE_DEVICES="\${CUDA_VISIBLE_DEVICES:-}"
export TORCH_DEVICE="\${TORCH_DEVICE:-cpu}"
export HOME="\${HOME:-/opt/${PKG_NAME}}"

VENV_BIN="/opt/${PKG_NAME}/venv/bin"
cd "/opt/${PKG_NAME}/app"

if [[ "\${OLLAMA_BASE_URL}" == "http://127.0.0.1:11434" || "\${OLLAMA_BASE_URL}" == "http://localhost:11434" ]]; then
    if ! curl -sf "\${OLLAMA_BASE_URL}/" >/dev/null 2>&1; then
        if command -v ollama >/dev/null 2>&1; then
            ollama serve >/var/log/${PKG_NAME}/ollama.log 2>&1 &
            until curl -sf "\${OLLAMA_BASE_URL}/" >/dev/null 2>&1; do
                sleep 1
            done
        fi
    fi

    if command -v ollama >/dev/null 2>&1; then
        for model in "gemma2:2b" "gemma4:e2b"; do
            if ! ollama list 2>/dev/null | grep -q "^\${model}[[:space:]]"; then
                echo "Pulling \${model} model..."
                ollama pull "\${model}" || true
            fi
        done
    fi
fi

exec "\${VENV_BIN}/uvicorn" cortex:app --host 0.0.0.0 --port 80
EOF
chmod 0755 "${PKG_ROOT}/opt/${PKG_NAME}/app/run.sh"

cat <<'EOF' > "${PKG_ROOT}/etc/default/yvonta-cortex-cpu"
# Set your API key required by the X-API-Key header
API_KEY="change-me-please"

# Optional override if Ollama runs on another host/port
OLLAMA_BASE_URL="http://127.0.0.1:11434"

# Force CPU execution
CUDA_VISIBLE_DEVICES=""
TORCH_DEVICE="cpu"
EOF
chmod 0640 "${PKG_ROOT}/etc/default/${PKG_NAME}"

cat <<EOF > "${PKG_ROOT}/lib/systemd/system/${PKG_NAME}.service"
[Unit]
Description=Yvonta Cortex FastAPI Service (CPU)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=cortex
Group=cortex
WorkingDirectory=/opt/${PKG_NAME}/app
EnvironmentFile=-/etc/default/${PKG_NAME}
Environment=CUDA_VISIBLE_DEVICES=
Environment=TORCH_DEVICE=cpu
ExecStart=/opt/${PKG_NAME}/app/run.sh
Restart=always
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "${PKG_ROOT}/lib/systemd/system/${PKG_NAME}.service"

cat <<EOF > "${PKG_ROOT}/usr/local/bin/${PKG_NAME}-logs"
#!/usr/bin/env bash
journalctl -u ${PKG_NAME} -f
EOF
chmod 0755 "${PKG_ROOT}/usr/local/bin/${PKG_NAME}-logs"

cat <<EOF > "${PKG_ROOT}/DEBIAN/control"
Package: ${PKG_NAME}
Version: ${PKG_VERSION}
Section: net
Priority: optional
Architecture: ${PKG_ARCH}
Maintainer: ${MAINTAINER}
Depends: python3, python3-venv, python3-pip, ffmpeg, git, curl, build-essential, ca-certificates
Description: ${DESCRIPTION}
 Native CPU-only Debian package for Yvonta Cortex without Docker or CUDA.
EOF

cat <<EOF > "${PKG_ROOT}/DEBIAN/conffiles"
/etc/default/${PKG_NAME}
EOF

cat <<EOF > "${PKG_ROOT}/DEBIAN/preinst"
#!/usr/bin/env bash
set -e

if ! getent group cortex >/dev/null 2>&1; then
    groupadd --system cortex
fi

if ! id -u cortex >/dev/null 2>&1; then
    useradd --system --gid cortex --home-dir /opt/${PKG_NAME} --shell /usr/sbin/nologin cortex
fi

mkdir -p /opt/${PKG_NAME} /var/log/${PKG_NAME}
chown -R cortex:cortex /opt/${PKG_NAME} /var/log/${PKG_NAME}
EOF
chmod 0755 "${PKG_ROOT}/DEBIAN/preinst"

cat <<EOF > "${PKG_ROOT}/DEBIAN/postinst"
#!/usr/bin/env bash
set -e

APP_DIR="/opt/${PKG_NAME}/app"
VENV_DIR="/opt/${PKG_NAME}/venv"
CPU_INDEX_URL="https://download.pytorch.org/whl/cpu"

chown -R cortex:cortex /opt/${PKG_NAME} /var/log/${PKG_NAME}
chown root:cortex /etc/default/${PKG_NAME}
chmod 0640 /etc/default/${PKG_NAME}

if ! command -v ollama >/dev/null 2>&1; then
    echo "Installing Ollama..."
    curl -fsSL https://ollama.com/install.sh | sh || true
fi

PYTHON_BIN=""
for candidate in python3.12 python3.11 python3; do
    if command -v "\${candidate}" >/dev/null 2>&1; then
        PYTHON_BIN="\$(command -v "\${candidate}")"
        break
    fi
done

if [[ -z "\${PYTHON_BIN}" ]]; then
    echo "Error: No Python 3 interpreter found." >&2
    exit 1
fi

echo "Using Python interpreter: \${PYTHON_BIN} (\$("\${PYTHON_BIN}" --version))"

rm -rf "\${VENV_DIR}"
"\${PYTHON_BIN}" -m venv "\${VENV_DIR}"

"\${VENV_DIR}/bin/pip" install --upgrade pip wheel setuptools

PY_MINOR="\$("\${VENV_DIR}/bin/python" -c 'import sys; print(sys.version_info.minor)')"
PY_MAJOR="\$("\${VENV_DIR}/bin/python" -c 'import sys; print(sys.version_info.major)')"

if [[ "\${PY_MAJOR}" -eq 3 && "\${PY_MINOR}" -lt 13 ]]; then
    "\${VENV_DIR}/bin/pip" install "numpy==1.26.0"
    "\${VENV_DIR}/bin/pip" install --index-url "\${CPU_INDEX_URL}" torch torchaudio
    "\${VENV_DIR}/bin/pip" install -r "\${APP_DIR}/requirements.txt"
    "\${VENV_DIR}/bin/pip" install --upgrade "git+https://github.com/resemble-ai/chatterbox.git"
else
    echo "Python \${PY_MAJOR}.\${PY_MINOR} detected; installing CPU torch/torchaudio and numpy>=2.1..."
    "\${VENV_DIR}/bin/pip" install "numpy>=2.1"
    "\${VENV_DIR}/bin/pip" install --index-url "\${CPU_INDEX_URL}" torch torchaudio || "\${VENV_DIR}/bin/pip" install torch torchaudio
    grep -v -iE '^(chatterbox(-tts)?|torch|torchaudio)([=<>!~].*)?\$' "\${APP_DIR}/requirements.txt" > /tmp/cortex-cpu-reqs-filtered.txt
    "\${VENV_DIR}/bin/pip" install -r /tmp/cortex-cpu-reqs-filtered.txt
    rm -f /tmp/cortex-cpu-reqs-filtered.txt
    "\${VENV_DIR}/bin/pip" install --no-deps --upgrade "git+https://github.com/resemble-ai/chatterbox.git" || true
fi

chown -R cortex:cortex /opt/${PKG_NAME} /var/log/${PKG_NAME}

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
    systemctl enable ${PKG_NAME}.service
    systemctl restart ${PKG_NAME}.service || true
fi
EOF
chmod 0755 "${PKG_ROOT}/DEBIAN/postinst"

cat <<EOF > "${PKG_ROOT}/DEBIAN/prerm"
#!/usr/bin/env bash
set -e

if command -v systemctl >/dev/null 2>&1; then
    systemctl stop ${PKG_NAME}.service || true
    systemctl disable ${PKG_NAME}.service || true
fi
EOF
chmod 0755 "${PKG_ROOT}/DEBIAN/prerm"

cat <<EOF > "${PKG_ROOT}/DEBIAN/postrm"
#!/usr/bin/env bash
set -e

if [[ "\${1:-}" == "purge" ]]; then
    rm -rf /opt/${PKG_NAME} /var/log/${PKG_NAME} /etc/default/${PKG_NAME}
    if id -u cortex >/dev/null 2>&1; then
        userdel cortex || true
    fi
    if getent group cortex >/dev/null 2>&1; then
        groupdel cortex || true
    fi
fi

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || true
fi
EOF
chmod 0755 "${PKG_ROOT}/DEBIAN/postrm"

OUTPUT_DEB="${SCRIPT_DIR}/${PKG_NAME}_${PKG_VERSION}_${PKG_ARCH}.deb"
dpkg-deb --build --root-owner-group "${PKG_ROOT}" "${OUTPUT_DEB}"
echo "Built CPU package: ${OUTPUT_DEB}"
