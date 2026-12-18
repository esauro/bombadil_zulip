#!/usr/bin/env bash
# Entrypoint for one Bombadil instance.
#
# Bombadil's managed browser launcher hard-codes its Chromium flag list and
# offers no passthrough (lib/bombadil-browser/src/browser.rs), so there is no
# way to tell it to accept our self-signed certificate. We therefore launch
# the client ourselves with --ignore-certificate-errors and attach with
# `bombadil browser test-external`.
#
# The client is one of two things, chosen by CLIENT (each image sets its own):
#
#   chromium  a plain Chromium tab on the Zulip web app. docker/bombadil.
#   desktop   the Zulip desktop app, an Electron shell around the same web
#             app, on a virtual display. docker/zulip-desktop.
#
# This is also the seam where Antithesis-specific browser flags would go later.
set -euo pipefail

: "${CLIENT:=chromium}"

: "${INSTANCE:?INSTANCE must be set (e.g. user1)}"
: "${ZULIP_ORIGIN:?ZULIP_ORIGIN must be set (e.g. https://zulip.test/)}"
: "${ZULIP_EMAIL:?ZULIP_EMAIL must be set}"
: "${ZULIP_PASSWORD:?ZULIP_PASSWORD must be set}"
: "${ZULIP_CHANNEL:=bombadil}"
: "${ZULIP_TOPIC:=general}"
: "${BOMBADIL_TIME_LIMIT:=5m}"
: "${BOMBADIL_OUTPUT_DIR:=/out}"
: "${BOMBADIL_WIDTH:=1440}"
: "${BOMBADIL_HEIGHT:=900}"
: "${CDP_PORT:=9222}"
: "${CDP_HOST:=127.0.0.1}"
: "${BOMBADIL_REMOTE_DEBUGGER:=http://${CDP_HOST}:${CDP_PORT}}"
: "${WAIT_FOR_ZULIP_SECONDS:=900}"
: "${WAIT_FOR_CDP_SECONDS:=60}"

log() { echo "[$INSTANCE] $*"; }

# Every request this container makes stays inside the compose network, so an
# inherited proxy -- from the daemon's config, ~/.docker/config.json, or the
# build environment -- can only break things, for curl here and for Chromium's
# own fetches. Clear them unless explicitly told not to.
if [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}${ALL_PROXY:-}${all_proxy:-}" ]; then
    if [ "${KEEP_PROXY:-0}" = "1" ]; then
        log "keeping inherited proxy settings (KEEP_PROXY=1)"
    else
        log "clearing inherited proxy settings: HTTP_PROXY=${HTTP_PROXY:-unset} HTTPS_PROXY=${HTTPS_PROXY:-unset} http_proxy=${http_proxy:-unset} https_proxy=${https_proxy:-unset}"
        log "  (set KEEP_PROXY=1 in the environment to keep them)"
        unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy
    fi
fi

# Chromium and fontconfig both need a writable HOME. The image's default user
# owns /home/browser, but compose may run us under the host's uid so that trace
# output lands with sane ownership on a bind mount.
if [ ! -w "${HOME:-/nonexistent}" ]; then
    HOME="$(mktemp -d)"
    export HOME
    log "HOME was not writable; using $HOME"
fi

output_path="$BOMBADIL_OUTPUT_DIR/$INSTANCE"
mkdir -p "$output_path" 2>/dev/null || true
if [ ! -w "$output_path" ]; then
    log "ERROR: $output_path is not writable by uid $(id -u)."
    log "       Set BOMBADIL_USER in .env to your host uid:gid, or chown ./out."
    exit 1
fi

# ---------------------------------------------------------------------------
# The specification needs to know which user this instance is: which
# credentials to type on the login page, which marker text to send so that the
# other instance's messages are distinguishable from its own, and which channel
# and topic the two instances exchange messages in. The spec
# runtime has no access to the environment, so we materialise the values into
# a JSON module the spec imports, in a writable copy of the spec tree.
# ---------------------------------------------------------------------------
# Minimal JSON string escaping, since this image has no python or jq.
json_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '%s' "$value"
}

work="$(mktemp -d)"
cp -r /spec "$work/spec"
cat >"$work/spec/credentials.json" <<EOF
{
  "instance": "$(json_escape "$INSTANCE")",
  "email": "$(json_escape "$ZULIP_EMAIL")",
  "password": "$(json_escape "$ZULIP_PASSWORD")",
  "marker": "bombadil-$(json_escape "$INSTANCE")",
  "channel": "$(json_escape "$ZULIP_CHANNEL")",
  "topic": "$(json_escape "$ZULIP_TOPIC")"
}
EOF
log "specification at $work/spec/zulip.ts"

# ---------------------------------------------------------------------------
# Wait for Zulip before starting the clock. First boot runs migrations and
# seeding, which takes a couple of minutes; --time-limit must not be spent on
# that. compose's `depends_on: service_healthy` already covers this, but this
# keeps the container correct when started on its own.
# ---------------------------------------------------------------------------
# Deliberately NOT /health. Zulip's nginx restricts that endpoint to
# "allow 127.0.0.1; allow ::1; <loadbalancers>; deny all"
# (zulip/puppet/zulip/templates/nginx/healthcheck.conf.template.erb), so from
# another container on the compose network it answers 403 -- which is exactly
# how this looked: nginx's own 403 page from 172.20.0.6 while the container's
# own healthcheck, running on localhost, got a clean 200.
#
# /api/v1/server_settings is public (@require_safe @csrf_exempt, no auth
# decorator) and is served by Django through uwsgi, so a 200 means nginx,
# uwsgi and Django are all up. It still honours ALLOWED_HOSTS, so a hostname
# mismatch shows up as 400 rather than being silently accepted.
#
# The alternative -- adding the compose subnet to LOADBALANCER_IPS -- would
# also make Zulip trust X-Forwarded-For from those addresses, which is a real
# behavioural change to buy nothing but a probe.
ready_url="${ZULIP_ORIGIN%/}/api/v1/server_settings"

# Why the probe is failing is the only interesting thing while waiting, and
# `curl -sf` suppresses exactly that.
#
# This reports it using curl's own --write-out fields rather than grepping
# verbose output: the Bombadil image is a Nix layered image containing only
# bombadil, coreutils, bash, fontconfig, fonts, chromium and curl -- and
# neither `grep` nor `sed` is part of coreutils, so neither exists here.
# %{errormsg} and %{exitcode} need curl >= 7.75; this image's is far newer.
probe_status() {
    curl -k -sS --max-time 5 -o /dev/null \
        -w 'http_code=%{http_code} exitcode=%{exitcode} remote=%{remote_ip}:%{remote_port} errormsg=%{errormsg}' \
        "$ready_url" 2>&1 | tr '\n' ' '
}

probe_code() {
    curl -k -s --max-time 5 -o /dev/null -w '%{http_code}' "$ready_url" 2>/dev/null || echo 000
}

log "waiting for $ready_url (up to ${WAIT_FOR_ZULIP_SECONDS}s)"
deadline=$((SECONDS + WAIT_FOR_ZULIP_SECONDS))
attempt=0
while [ "$(probe_code)" != "200" ]; do
    attempt=$((attempt + 1))
    # Report immediately, then every ~30s, rather than sitting silent.
    if [ "$attempt" -eq 1 ] || [ $((attempt % 15)) -eq 0 ]; then
        log "still waiting (attempt $attempt): $(probe_status)"
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        log "ERROR: $ready_url did not return 200 in ${WAIT_FOR_ZULIP_SECONDS}s"
        log "last probe: $(probe_status)"
        log "proxy vars: HTTP_PROXY=${HTTP_PROXY:-unset} HTTPS_PROXY=${HTTPS_PROXY:-unset} NO_PROXY=${NO_PROXY:-unset}"
        log "lowercase:  http_proxy=${http_proxy:-unset} https_proxy=${https_proxy:-unset} no_proxy=${no_proxy:-unset}"
        exit 1
    fi
    sleep 2
done
log "Zulip is answering ($ready_url -> 200)"

# ---------------------------------------------------------------------------
# The client. Each branch leaves a DevTools endpoint answering at
# $BOMBADIL_REMOTE_DEBUGGER and sets target_args for `test-external`.
# ---------------------------------------------------------------------------
wait_for_cdp() {
    # wait_for_cdp <port> <pid of the process that should be serving it>
    local port="$1" pid="$2"
    log "waiting for CDP on http://${CDP_HOST}:${port} (up to ${WAIT_FOR_CDP_SECONDS}s)"
    local deadline=$((SECONDS + WAIT_FOR_CDP_SECONDS))
    until curl -sf --max-time 2 "http://${CDP_HOST}:${port}/json/version" >/dev/null; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log "ERROR: the process serving port $port exited before opening it"
            exit 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            log "ERROR: CDP did not come up on port $port in ${WAIT_FOR_CDP_SECONDS}s"
            exit 1
        fi
        sleep 1
    done
}

launch_chromium() {
    # --ignore-certificate-errors is the whole reason this container does not
    # use `bombadil browser test`.
    local user_data_dir
    user_data_dir="$(mktemp -d)"
    log "launching chromium (user-data-dir=$user_data_dir)"
    chromium \
        --headless=new \
        --no-sandbox \
        --disable-setuid-sandbox \
        --disable-dev-shm-usage \
        --disable-gpu \
        --ignore-certificate-errors \
        --no-proxy-server \
        --remote-debugging-address="$CDP_HOST" \
        --remote-debugging-port="$CDP_PORT" \
        --remote-allow-origins='*' \
        --user-data-dir="$user_data_dir" \
        --window-size="${BOMBADIL_WIDTH},${BOMBADIL_HEIGHT}" \
        --no-first-run \
        --no-default-browser-check \
        --disable-background-networking \
        --disable-background-timer-throttling \
        --disable-renderer-backgrounding \
        --disable-component-update \
        --disable-domain-reliability \
        --disable-crash-reporter \
        --no-crashpad \
        --no-pings \
        about:blank &
    client_pid=$!
    wait_for_cdp "$CDP_PORT" "$client_pid"
    # Bombadil opens its own tab and navigates it to the origin.
    target_args=(--create-target)
}

# Prefixes the last lines of a log file, for an error report.
tail_log() {
    tail -n 20 "$1" 2>/dev/null | while IFS= read -r line; do log "  $line"; done
}

launch_desktop() {
    : "${ZULIP_DESKTOP_BIN:=/opt/Zulip/zulip}"
    : "${XVFB_DISPLAY:=:99}"
    : "${CDP_PROXY_PORT:=9223}"
    : "${WAIT_FOR_WEBVIEW_SECONDS:=120}"

    # Electron has no headless mode. The screen and the window are made larger
    # than the viewport Bombadil emulates, so that after the sidebar and menu
    # bar are taken off, the organisation's view is still at least that big.
    local screen_width=$((BOMBADIL_WIDTH + 200)) screen_height=$((BOMBADIL_HEIGHT + 200))
    log "starting Xvfb on $XVFB_DISPLAY (${screen_width}x${screen_height})"
    Xvfb "$XVFB_DISPLAY" -screen 0 "${screen_width}x${screen_height}x24" -nolisten tcp \
        >"$HOME/xvfb.log" 2>&1 &
    local xvfb_pid=$!
    export DISPLAY="$XVFB_DISPLAY"
    local deadline=$((SECONDS + 30))
    until [ -S "/tmp/.X11-unix/X${XVFB_DISPLAY#:}" ]; do
        if ! kill -0 "$xvfb_pid" 2>/dev/null || [ "$SECONDS" -ge "$deadline" ]; then
            log "ERROR: Xvfb did not start:"
            tail_log "$HOME/xvfb.log"
            exit 1
        fi
        sleep 0.2
    done

    # Optional: let a person watch. DESKTOP_VIEW_PORT serves the display as a
    # noVNC web page (compose.watch.yaml sets it and publishes the port). The
    # view is read-only, so looking does not put input into the test.
    if [ -n "${DESKTOP_VIEW_PORT:-}" ]; then
        x11vnc -display "$XVFB_DISPLAY" -localhost -rfbport 5900 -forever -shared \
            -viewonly -nopw -quiet >"$HOME/x11vnc.log" 2>&1 &
        websockify --web /usr/share/novnc "0.0.0.0:${DESKTOP_VIEW_PORT}" 127.0.0.1:5900 \
            >"$HOME/websockify.log" 2>&1 &
        log "display viewable on port $DESKTOP_VIEW_PORT: /vnc.html?autoconnect=1&view_only=1&resize=scale"
    fi

    # Zulip desktop starts on an "add your organisation" screen. Its supported
    # way of provisioning one in advance is the enterprise configuration file
    # (zulip-desktop, docs/Enterprise.md): on first start the app fetches
    # /api/v1/server_settings from each preset organisation and adds it, which
    # lands the organisation's view on the ordinary /login/ page -- where the
    # specification's login stage takes over exactly as it does in Chromium.
    #
    # autoUpdate and errorReporting are off so the app makes no requests to
    # GitHub or Sentry during a test. trayIcon is off because there is no tray.
    local preset="${ZULIP_ORIGIN%/}"
    cat >/etc/zulip-desktop-config/global_config.json <<EOF
{
  "presetOrganizations": ["$(json_escape "$preset")"],
  "autoUpdate": false,
  "errorReporting": false,
  "trayIcon": false
}
EOF

    # Where the main window opens (electron-window-state reads this).
    local config_dir="$HOME/.config/Zulip/config"
    mkdir -p "$config_dir"
    cat >"$config_dir/window-state.json" <<EOF
{
  "x": 0,
  "y": 0,
  "width": $screen_width,
  "height": $screen_height,
  "isMaximized": false,
  "isFullScreen": false,
  "displayBounds": {"x": 0, "y": 0, "width": $screen_width, "height": $screen_height}
}
EOF

    log "launching Zulip desktop ($ZULIP_DESKTOP_BIN), preset organisation $preset"
    # Chromium switches are honoured by Electron. --password-store=basic keeps
    # it from looking for a desktop keyring that is not there.
    "$ZULIP_DESKTOP_BIN" \
        --no-sandbox \
        --disable-dev-shm-usage \
        --disable-gpu \
        --ignore-certificate-errors \
        --no-proxy-server \
        --password-store=basic \
        --remote-debugging-port="$CDP_PORT" \
        --remote-allow-origins='*' \
        --disable-background-timer-throttling \
        --disable-renderer-backgrounding \
        >"$HOME/zulip-desktop.log" 2>&1 &
    client_pid=$!
    wait_for_cdp "$CDP_PORT" "$client_pid"

    # The organisation is loaded in a <webview> inside the shell window, which
    # the DevTools protocol lists as a target of type "webview". Wait for it:
    # attaching before it exists would leave Bombadil with nothing to test.
    log "waiting for the organisation's webview (up to ${WAIT_FOR_WEBVIEW_SECONDS}s)"
    deadline=$((SECONDS + WAIT_FOR_WEBVIEW_SECONDS))
    until curl -sf --max-time 2 "http://${CDP_HOST}:${CDP_PORT}/json/list" \
        | tr -d ' \n' | grep -q '"type":"webview"'; do
        if ! kill -0 "$client_pid" 2>/dev/null; then
            log "ERROR: Zulip desktop exited. Last lines of its log:"
            tail_log "$HOME/zulip-desktop.log"
            exit 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            log "ERROR: no webview target after ${WAIT_FOR_WEBVIEW_SECONDS}s. Targets:"
            log "  $(curl -sf "http://${CDP_HOST}:${CDP_PORT}/json/list" | tr -d '\n' || true)"
            log "Last lines of the Zulip desktop log:"
            tail_log "$HOME/zulip-desktop.log"
            exit 1
        fi
        sleep 1
    done

    # Bombadil attaches to the first target of type "page", which here is the
    # shell and not Zulip. cdp-proxy.py relabels the targets so that the
    # webview is the page Bombadil finds; see the comment at the top of it.
    CDP_PROXY_HOST="$CDP_HOST" CDP_PROXY_PORT="$CDP_PROXY_PORT" \
        CDP_UPSTREAM_HOST="$CDP_HOST" CDP_UPSTREAM_PORT="$CDP_PORT" \
        python3 /cdp-proxy.py &
    local proxy_pid=$!
    wait_for_cdp "$CDP_PROXY_PORT" "$proxy_pid"
    BOMBADIL_REMOTE_DEBUGGER="http://${CDP_HOST}:${CDP_PROXY_PORT}"
    # No --create-target: Electron cannot open tabs, and the page to test
    # already exists.
    target_args=()
}

client_pid=""
target_args=()
case "$CLIENT" in
    chromium) launch_chromium ;;
    desktop) launch_desktop ;;
    *)
        log "ERROR: unknown CLIENT '$CLIENT' (expected chromium or desktop)"
        exit 1
        ;;
esac
# Logged so that, if chromiumoxide ever refuses the http form, the websocket
# URL to put in BOMBADIL_REMOTE_DEBUGGER is right here in the output.
log "CDP up ($CLIENT): $(curl -sf "${BOMBADIL_REMOTE_DEBUGGER%/}/json/version" | tr -d '\n' || true)"

# ---------------------------------------------------------------------------
# No cookie is handed over: the browser starts logged out at $ZULIP_ORIGIN,
# which redirects to /login/, and the specification's login stage types
# $ZULIP_EMAIL / $ZULIP_PASSWORD into the real form and submits it before any
# random exploration begins. The same stage runs again whenever exploration
# clicks "log out".
# ---------------------------------------------------------------------------
# Since Bombadil 0.8 --output-path names the trace *file* (a compressed binary
# format with the screenshots embedded), not a directory, and its parent has to
# exist. `bombadil trace --json` turns it back into JSON lines for jq.
trace_file="$output_path/trace.bin"
log "starting bombadil (time limit $BOMBADIL_TIME_LIMIT, trace $trace_file)"
log "logging in through the web form as $ZULIP_EMAIL"
# Bombadil's bundler resolves the specification relative to the working
# directory, so run from the copy rather than passing an absolute path.
cd "$work"
exec bombadil browser test-external \
    --remote-debugger "$BOMBADIL_REMOTE_DEBUGGER" \
    ${target_args[@]+"${target_args[@]}"} \
    --time-limit "$BOMBADIL_TIME_LIMIT" \
    --width "$BOMBADIL_WIDTH" \
    --height "$BOMBADIL_HEIGHT" \
    --output-path "$trace_file" \
    --output-path-overwrite \
    "$ZULIP_ORIGIN" \
    spec/zulip.ts
