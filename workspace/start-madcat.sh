#!/bin/bash
# /workspace/start-madcat.sh
# Seeded from /opt/madcat/templates/start-madcat.sh on first boot.
# Called by /start.sh on every container boot AFTER infisical secrets are
# loaded into env (CIVITAI_API_KEY / HF_TOKEN / etc. are already set).
#
# Responsibility: start supervisord, which manages tensors-api.

set +e

echo "[madcat] workspace hook starting..."

# ── Brew PATH (optional convenience, not required) ───────────────────────────
if [ -f /workspace/linuxbrew/bin/brew ]; then
    eval "$(/workspace/linuxbrew/bin/brew shellenv)"
fi

# ── supervisord ──────────────────────────────────────────────────────────────
CONF=/workspace/madcat/supervisord.conf
PID=/workspace/madcat/run/supervisord.pid
mkdir -p /workspace/madcat/run /workspace/madcat/logs

if [ -f "$CONF" ]; then
    if [ -f "$PID" ] && kill -0 "$(cat "$PID")" 2>/dev/null; then
        echo "[madcat] supervisord already running (pid $(cat "$PID"))"
    else
        rm -f "$PID"
        supervisord -c "$CONF"
        echo "[madcat] supervisord started"
    fi
else
    echo "[madcat] no supervisord.conf found, skipping (template should have seeded it)"
fi

echo "[madcat] workspace hook done"
