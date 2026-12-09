#!/usr/bin/env bash
set -euo pipefail

PKG_NAME="yvonta-cortex-cpu"
PKG_VERSION="${1:-0.0.1}"
PKG_ARCH="amd64"
MAINTAINER="Dirk Jan Buter <hello@yvonta.com>"
DESCRIPTION="Yvonta Cortex API service - CPU build (FastAPI, Whisper, Chatterbox TTS, Ollama proxy)"

# Chatterbox is developed and tested on Python 3.11. The package installs its
# own interpreter via uv so it no longer depends on the distro's python3.
PYTHON_VERSION="3.11"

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
export HF_HOME="\${HF_HOME:-/opt/${PKG_NAME}/hf-cache}"
# Run fully offline: models are pre-downloaded in postinst. Set to 0 in
# /etc/default/${PKG_NAME} to allow downloads again.
export HF_HUB_OFFLINE="\${HF_HUB_OFFLINE:-1}"
export TRANSFORMERS_OFFLINE="\${TRANSFORMERS_OFFLINE:-1}"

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
Environment=HF_HOME=/opt/${PKG_NAME}/hf-cache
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
Depends: ffmpeg, git, curl, zstd, build-essential, ca-certificates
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
PY_DIR="/opt/${PKG_NAME}/python"
PYTHON_VERSION="${PYTHON_VERSION}"
CPU_INDEX_URL="https://download.pytorch.org/whl/cpu"
PIP_OPTS="--retries 5 --timeout 60"

chown -R cortex:cortex /opt/${PKG_NAME} /var/log/${PKG_NAME}
chown root:cortex /etc/default/${PKG_NAME}
chmod 0640 /etc/default/${PKG_NAME}

if ! command -v ollama >/dev/null 2>&1; then
    echo "Installing Ollama..."
    curl -fsSL https://ollama.com/install.sh | sh || true
fi

# uv provides a pinned Python independent of the distro's python3.
# dpkg runs maintainer scripts with a restricted PATH, so use absolute paths.
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\${PATH:-}"
UV_BIN="/usr/local/bin/uv"
if [[ ! -x "\${UV_BIN}" ]]; then
    echo "Installing uv..."
    curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
fi
if [[ ! -x "\${UV_BIN}" ]]; then
    echo "Error: uv was not installed to \${UV_BIN}" >&2
    exit 1
fi

# Keep the managed interpreter inside /opt so the cortex user can read it.
export UV_PYTHON_INSTALL_DIR="\${PY_DIR}"

rm -rf "\${VENV_DIR}"
echo "Creating venv with Python \${PYTHON_VERSION}..."
"\${UV_BIN}" venv --seed --python "\${PYTHON_VERSION}" "\${VENV_DIR}"
echo "Using Python: \$("\${VENV_DIR}/bin/python" --version)"

# Make the interpreter and venv readable/executable by the service user.
chown -R cortex:cortex /opt/${PKG_NAME}
chmod -R a+rX "\${PY_DIR}"

"\${VENV_DIR}/bin/pip" install \${PIP_OPTS} --upgrade pip wheel setuptools

# CPU-only torch first, then everything else. The CPU index is also passed as
# an extra index so a "+cpu" build wins over the CUDA build from PyPI.
"\${VENV_DIR}/bin/pip" install \${PIP_OPTS} "numpy==1.26.0"
"\${VENV_DIR}/bin/pip" install \${PIP_OPTS} --index-url "\${CPU_INDEX_URL}" --extra-index-url https://pypi.org/simple torch torchaudio
"\${VENV_DIR}/bin/pip" install \${PIP_OPTS} --extra-index-url "\${CPU_INDEX_URL}" -r "\${APP_DIR}/requirements.txt"
"\${VENV_DIR}/bin/pip" install \${PIP_OPTS} --upgrade --extra-index-url "\${CPU_INDEX_URL}" "git+https://github.com/resemble-ai/chatterbox.git"

# Fail the install loudly if the TTS stack is broken, instead of at first request.
if ! "\${VENV_DIR}/bin/python" -c "import torch, chatterbox.tts; print('torch', torch.__version__, 'cuda', torch.cuda.is_available())"; then
    echo "Error: Chatterbox failed to import; aborting install." >&2
    exit 1
fi

# Download the Chatterbox weights now so the service doesn't have to on first start.
export HF_HOME="/opt/${PKG_NAME}/hf-cache"
mkdir -p "\${HF_HOME}"
echo "Downloading Chatterbox model weights (this can take a while)..."
DOWNLOAD_OK=0
for attempt in 1 2 3; do
    if "\${VENV_DIR}/bin/python" -c "from huggingface_hub import snapshot_download; print(snapshot_download(repo_id='ResembleAI/chatterbox'))"; then
        DOWNLOAD_OK=1
        break
    fi
    echo "Model download failed (attempt \${attempt}/3), retrying..." >&2
    sleep 5
done
if [[ "\${DOWNLOAD_OK}" -ne 1 ]]; then
    echo "Error: could not download Chatterbox weights." >&2
    exit 1
fi

OLLAMA_BASE_URL="http://127.0.0.1:11434"
STARTED_TEMP_OLLAMA=0
PULL_OK=0

if command -v ollama >/dev/null 2>&1; then
    if ! curl -sf "\${OLLAMA_BASE_URL}/" >/dev/null 2>&1; then
        HOME="/opt/${PKG_NAME}" ollama serve >/var/log/${PKG_NAME}/ollama-install.log 2>&1 &
        TEMP_OLLAMA_PID=\$!
        STARTED_TEMP_OLLAMA=1
        for _ in \$(seq 1 30); do
            if curl -sf "\${OLLAMA_BASE_URL}/" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
    fi

    if curl -sf "\${OLLAMA_BASE_URL}/" >/dev/null 2>&1; then
        if HOME="/opt/${PKG_NAME}" ollama list 2>/dev/null | grep -q "^gemma4:e2b[[:space:]]"; then
            PULL_OK=1
        else
            for attempt in 1 2 3; do
                echo "Pulling gemma4:e2b during install (attempt \${attempt}/3)..."
                if HOME="/opt/${PKG_NAME}" ollama pull "gemma4:e2b"; then
                    PULL_OK=1
                    break
                fi
                sleep 5
            done
        fi
    fi

    if [[ "\${STARTED_TEMP_OLLAMA}" -eq 1 ]]; then
        kill "\${TEMP_OLLAMA_PID}" 2>/dev/null || true
        wait "\${TEMP_OLLAMA_PID}" 2>/dev/null || true
    fi
fi

if [[ "\${PULL_OK}" -ne 1 ]]; then
    echo "Error: could not download the gemma4:e2b model (is Ollama installed and running?)." >&2
    exit 1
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
