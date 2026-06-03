#!/bin/bash
# /start.sh — custom entrypoint for aladac/comfyui-base.
#
# Design:
#   - ComfyUI source, venv, custom nodes, tensors source are ALL baked into
#     the image at /opt/comfyui-src/ and /opt/tensors-src/.
#   - /workspace is a fresh volume per pod — holds only user data:
#     models, output, input, user (ComfyUI settings), workflows,
#     linuxbrew install, madcat home, logs.
#   - Symlinks /opt/comfyui-src/{models,output,input,user} -> /workspace/...
#     so ComfyUI's default paths transparently land on the volume.
#   - Nothing is cloned at runtime.

set -e

COMFYUI_DIR="/opt/comfyui-src"
VENV_DIR="$COMFYUI_DIR/.venv"
TENSORS_DIR="/opt/tensors-src"
ARGS_FILE="/workspace/madapps/comfyui_args.txt"

# ─── SSH ─────────────────────────────────────────────────────────────────────
setup_ssh() {
    mkdir -p ~/.ssh
    for type in rsa dsa ecdsa ed25519; do
        if [ ! -f "/etc/ssh/ssh_host_${type}_key" ]; then
            ssh-keygen -t "${type}" -f "/etc/ssh/ssh_host_${type}_key" -q -N ''
            echo "${type^^} key fingerprint:"
            ssh-keygen -lf "/etc/ssh/ssh_host_${type}_key.pub"
        fi
    done

    if [[ -n "$PUBLIC_KEY" ]]; then
        echo "$PUBLIC_KEY" >> ~/.ssh/authorized_keys
        chmod 700 -R ~/.ssh
    else
        RANDOM_PASS=$(openssl rand -base64 12)
        echo "root:${RANDOM_PASS}" | chpasswd
        echo "Generated random SSH password for root: ${RANDOM_PASS}"
    fi

    grep -q '^PermitUserEnvironment yes' /etc/ssh/sshd_config || \
        echo "PermitUserEnvironment yes" >> /etc/ssh/sshd_config

    mkdir -p /run/sshd
    /usr/sbin/sshd
}

# ─── Pull secrets from Infisical into env (BEFORE export_env_vars) ───────────
load_infisical_env() {
    if ! command -v infisical >/dev/null 2>&1; then
        echo "[start] infisical CLI not found, skipping secret load"
        return 0
    fi
    if [ -z "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ]; then
        echo "[start] no INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET in env, skipping secret load"
        return 0
    fi
    set -a
    eval "$(infisical export \
        --token="$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" \
        --projectId=db3d3ea8-ef4d-4241-8a22-1f858750040a \
        --env=dev \
        --format=dotenv 2>/dev/null)" || true
    set +a
    echo "[start] infisical: CIVITAI_API_KEY=${CIVITAI_API_KEY:+set} HF_TOKEN=${HF_TOKEN:+set} DOCKER_HUB_TOKEN=${DOCKER_HUB_TOKEN:+set}"
}

# ─── Env var propagation (to non-interactive SSH sessions) ───────────────────
export_env_vars() {
    local env_file=/etc/environment
    local pam_env=/etc/security/pam_env.conf
    local ssh_env=/root/.ssh/environment

    cp "$env_file" "${env_file}.bak" 2>/dev/null || true
    cp "$pam_env"  "${pam_env}.bak"  2>/dev/null || true

    : > "$env_file"
    : > "$pam_env"
    mkdir -p /root/.ssh
    : > "$ssh_env"
    : > /etc/rp_environment

    printenv | grep -E '^(RUNPOD_|PATH=|_=|CUDA|LD_LIBRARY_PATH|PYTHONPATH|INFISICAL_|HF_|CIVITAI_|DOCKER_HUB_|TENSORS_|COMFYUI_|PUBLIC_KEY|JUPYTER_)' | while read -r line; do
        local name value
        name="${line%%=*}"
        value="${line#*=}"
        echo "$name=\"$value\"" >> "$env_file"
        echo "$name DEFAULT=\"$value\"" >> "$pam_env"
        echo "$name=\"$value\"" >> "$ssh_env"
        echo "export $name=\"$value\"" >> /etc/rp_environment
    done

    grep -q 'source /etc/rp_environment' ~/.bashrc       2>/dev/null || echo 'source /etc/rp_environment' >> ~/.bashrc
    grep -q 'source /etc/rp_environment' /etc/bash.bashrc 2>/dev/null || echo 'source /etc/rp_environment' >> /etc/bash.bashrc

    chmod 644 "$env_file" "$pam_env"
    chmod 600 "$ssh_env"
}

# ─── tensors config seed/migrate ─────────────────────────────────────────────
_append_section_if_missing() {
    local target="$1" template="$2" section="$3"
    [ -f "$target" ] || return 0
    [ -f "$template" ] || return 0
    grep -qxF "$section" "$target" && return 0

    local block
    block=$(awk -v sec="$section" '
        $0 == sec { found=1; print; next }
        found && /^\[/ { found=0 }
        found { print }
    ' "$template")

    if [ -n "$block" ]; then
        printf '\n%s\n' "$block" >> "$target"
        echo "[start] appended $section to $target"
    fi
}

seed_tensors_config() {
    local target="$1" owner="$2"
    local template=/opt/madcat/templates/tensors-config.toml
    [ -f "$template" ] || return 0

    mkdir -p "$(dirname "$target")"

    if [ ! -f "$target" ]; then
        cp "$template" "$target"
        echo "[start] seeded $target from template"
    else
        _append_section_if_missing "$target" "$template" '[comfyui]'
        _append_section_if_missing "$target" "$template" '[paths]'
    fi

    if [ "$owner" = "madcat" ]; then
        chown -R madcat:madcat "$(dirname "$(dirname "$target")")" 2>/dev/null || true
    fi
}

# ─── /workspace layout + symlinks ────────────────────────────────────────────
setup_workspace() {
    mkdir -p /workspace/madapps /workspace/madcat/logs /workspace/madcat/run

    for d in models output input user; do
        mkdir -p "/workspace/$d"
        if [ -e "$COMFYUI_DIR/$d" ] && [ ! -L "$COMFYUI_DIR/$d" ]; then
            rm -rf "$COMFYUI_DIR/$d"
        fi
        ln -snf "/workspace/$d" "$COMFYUI_DIR/$d"
    done

    if [ ! -f /workspace/start-madcat.sh ] && [ -f /opt/madcat/templates/start-madcat.sh ]; then
        cp /opt/madcat/templates/start-madcat.sh /workspace/start-madcat.sh
        chmod +x /workspace/start-madcat.sh
    fi

    if [ ! -f /workspace/madcat/supervisord.conf ] && [ -f /opt/madcat/templates/supervisord.conf ]; then
        cp /opt/madcat/templates/supervisord.conf /workspace/madcat/supervisord.conf
    fi

    if [ -d /workspace/madcat ]; then
        chown -R madcat:madcat /workspace/madcat 2>/dev/null || true
    fi

    seed_tensors_config /root/.config/tensors/config.toml root
    seed_tensors_config /workspace/madcat/.config/tensors/config.toml madcat

    if [ ! -f "$ARGS_FILE" ]; then
        echo "# Add custom ComfyUI args here (one per line)" > "$ARGS_FILE"
    fi
}

# ─── Download required support models (VAEs, CLIPs) ─────────────────────────
# These are needed by tensors-api workflow templates. Files persist on the
# /workspace volume so they only download once.
download_support_models() {
    local hf="https://huggingface.co"

    # Helper: download if not already present (uses HF_TOKEN for auth)
    dl() {
        local dest="$1" url="$2"
        if [ -f "$dest" ] && [ -s "$dest" ]; then
            echo "[models] already exists: $(basename "$dest")"
            return 0
        fi
        mkdir -p "$(dirname "$dest")"
        echo "[models] downloading $(basename "$dest")..."
        local auth_header=""
        [ -n "$HF_TOKEN" ] && auth_header="-H Authorization: Bearer $HF_TOKEN"
        curl -sL $auth_header -o "$dest.tmp" "$url" && [ -s "$dest.tmp" ] && mv "$dest.tmp" "$dest" \
            || { echo "[models] FAILED: $(basename "$dest")"; rm -f "$dest.tmp"; return 1; }
        echo "[models] done: $(basename "$dest") ($(du -h "$dest" | cut -f1))"
    }

    # VAEs (required for all generation workflows)
    dl /workspace/models/vae/sdxl_vae.safetensors \
        "$hf/stabilityai/sdxl-vae/resolve/main/sdxl_vae.safetensors"

    dl /workspace/models/vae/vae-ft-mse-840000-ema-pruned.safetensors \
        "$hf/stabilityai/sd-vae-ft-mse-original/resolve/main/vae-ft-mse-840000-ema-pruned.safetensors"

    dl /workspace/models/vae/ae.safetensors \
        "$hf/black-forest-labs/FLUX.1-schnell/resolve/main/ae.safetensors"

    # CLIPs (needed for UNet-only Flux checkpoints)
    dl /workspace/models/clip/clip_l.safetensors \
        "$hf/comfyanonymous/flux_text_encoders/resolve/main/clip_l.safetensors"

    dl /workspace/models/clip/t5xxl_fp16.safetensors \
        "$hf/comfyanonymous/flux_text_encoders/resolve/main/t5xxl_fp16.safetensors"

    # Note: flux2-vae and qwen_3_8b_fp8mixed omitted — Flux 2 Klein is very new
    # and rarely used. Download on demand via tsr dl when needed.
}

# ─── ComfyUI ─────────────────────────────────────────────────────────────────
start_comfyui() {
    # shellcheck disable=SC1091
    source "$VENV_DIR/bin/activate"

    cd "$COMFYUI_DIR"
    local fixed_args="--listen 0.0.0.0 --port 8188"
    local custom_args
    custom_args=$(grep -v '^#' "$ARGS_FILE" 2>/dev/null | tr '\n' ' ')

    mkdir -p /workspace/madapps
    echo "[start] launching ComfyUI: python main.py $fixed_args $custom_args"
    nohup python main.py $fixed_args $custom_args &> /workspace/madapps/comfyui.log &
}

# ─── Main ────────────────────────────────────────────────────────────────────
setup_ssh
load_infisical_env
export_env_vars
setup_workspace
download_support_models

if [ -f /workspace/start-madcat.sh ]; then
    echo "[start] running workspace hook..."
    bash /workspace/start-madcat.sh || echo "[start] workspace hook returned $?"
fi

start_comfyui

tail -F /workspace/madapps/comfyui.log