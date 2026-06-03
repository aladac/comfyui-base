FROM nvidia/cuda:13.1.2-cudnn-devel-ubuntu24.04

# Avoid prompts from apt
ENV DEBIAN_FRONTEND=noninteractive

# ── System deps ──────────────────────────────────────────────────────────────
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends \
        python3.12 \
        python3.12-venv \
        python3.12-dev \
        sudo \
        git \
        curl \
        wget \
        openssh-server \
        build-essential \
        ca-certificates \
        gnupg \
        libgl1 \
        libglib2.0-0 \
        rsync && \
    rm -rf /var/lib/apt/lists/*

# Infisical CLI from official apt repo
RUN curl -1sLf 'https://artifacts-cli.infisical.com/setup.deb.sh' | bash && \
    apt-get install -y infisical && \
    rm -rf /var/lib/apt/lists/*

# Install uv + supervisor system-wide
RUN curl -sS https://bootstrap.pypa.io/get-pip.py | python3.12 - --break-system-packages && \
    pip install --break-system-packages --no-cache-dir --quiet uv supervisor
ENV UV_LINK_MODE=copy

# ── madcat user ──────────────────────────────────────────────────────────────
RUN useradd -M -s /bin/bash -d /workspace/madcat -u 1000 madcat 2>/dev/null || true && \
    echo "madcat ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/madcat && \
    chmod 440 /etc/sudoers.d/madcat

# ── ComfyUI source + custom nodes ───────────────────────────────────────────
RUN git clone --depth=1 https://github.com/comfyanonymous/ComfyUI.git /opt/comfyui-src && \
    git clone --depth=1 https://github.com/ltdrdata/ComfyUI-Manager.git \
        /opt/comfyui-src/custom_nodes/ComfyUI-Manager && \
    git clone --depth=1 https://github.com/crystian/ComfyUI-Crystools.git \
        /opt/comfyui-src/custom_nodes/ComfyUI-Crystools && \
    git clone --depth=1 https://github.com/kijai/ComfyUI-KJNodes.git \
        /opt/comfyui-src/custom_nodes/ComfyUI-KJNodes && \
    git clone --depth=1 https://github.com/cubiq/ComfyUI_IPAdapter_plus.git \
        /opt/comfyui-src/custom_nodes/ComfyUI_IPAdapter_plus && \
    git clone --depth=1 https://github.com/Fannovel16/comfyui_controlnet_aux.git \
        /opt/comfyui-src/custom_nodes/comfyui_controlnet_aux

# Set up Python venv for ComfyUI
WORKDIR /opt/comfyui-src
RUN python3.12 -m venv .venv

# Comment out torch* in upstream requirements.txt — we install nightly directly
RUN sed -i -E 's/^(torch$|torchvision$|torchaudio$)/#\1/' requirements.txt

# Install PyTorch nightly cu130 and requirements
RUN uv pip install --python .venv --no-cache --pre torch torchvision torchaudio --index-url https://download.pytorch.org/whl/nightly/cu130 && \
    uv pip install --python .venv --no-cache nvidia-ml-py && \
    uv pip install --python .venv --no-cache -r requirements.txt && \
    uv pip install --python .venv --no-cache -r custom_nodes/ComfyUI-Manager/requirements.txt || true && \
    uv pip install --python .venv --no-cache -r custom_nodes/ComfyUI-Crystools/requirements.txt || true && \
    uv pip install --python .venv --no-cache -r custom_nodes/ComfyUI-KJNodes/requirements.txt || true && \
    uv pip install --python .venv --no-cache -r custom_nodes/comfyui_controlnet_aux/requirements.txt || true && \
    uv pip install --python .venv --no-cache insightface && \
    if [ "$(uname -m)" = "aarch64" ]; then \
        uv pip install --python .venv --no-cache onnxruntime; \
    else \
        uv pip install --python .venv --no-cache onnxruntime-gpu; \
    fi

# ── tensors: clone + install system-wide so `tsr` is on global PATH ─────────
RUN git clone --depth=1 https://github.com/saiden-dev/tensors.git /opt/tensors-src && \
    pip install --break-system-packages --no-cache-dir "/opt/tensors-src[server]"

# ── Workspace + config templates (seeded into /workspace + /root on boot) ──
RUN mkdir -p /opt/madcat/templates
COPY workspace/start-madcat.sh    /opt/madcat/templates/start-madcat.sh
COPY config/supervisord.conf      /opt/madcat/templates/supervisord.conf
COPY config/madcat-bashrc         /opt/madcat/templates/madcat-bashrc
COPY config/tensors-config.toml   /opt/madcat/templates/tensors-config.toml

# ── Our entrypoint replaces upstream /start.sh entirely ──────────────────────
COPY scripts/start.sh /start.sh
RUN chmod +x /start.sh

CMD ["/start.sh"]
