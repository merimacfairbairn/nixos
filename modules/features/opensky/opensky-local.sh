#!/usr/bin/env bash
# opensky-local: run Opensky on sway with local models only, in one command.
#
#   opensky-local start [--no-phone] [--listen|--no-listen] [--no-app]
#       1. starts opensky-vision (llama-server Qwen3-VL-2B :8093, plus the studio-compat proxy :8094)
#          and opensky-whisper (whisper.cpp :8178)
#       2. if an Android phone is reachable over adb, starts `phone-mic` (phone = default mic)
#       3. points Opensky's settings at the local vision server through Opensky's local
#          "MonstarX Studio" route (label-only pointing, 120 s timeout); backs the file up first
#       4. launches Opensky (Hyprland driver via the sway shim) as the user unit opensky-app
#   opensky-local stop [--keep-servers]   stop the app, phone-mic and (unless told) both servers
#   opensky-local status                  units, server health, phone, settings
#   opensky-local configure [--listen|--no-listen]   only write Opensky's settings
#   opensky-local logs                    follow the app's log
#
# Session: uses WAYLAND_DISPLAY / SWAYSOCK / DISPLAY from the environment, falling back to the
# values sway exported to systemd (dbus-update-activation-environment in ~/.config/sway/config),
# so it also works from an ssh shell.  --nested targets the agent's nested test sway instead.
# OPENSKY_LOCAL_REFUSE_SOCK=<path> makes it refuse to launch into that sway socket (test guard).
# Settings for the servers: ~/.config/opensky-local/env (one-line GPU switch: OPENSKY_GPU=1).
set -euo pipefail
T="${OPENSKY_HOME:-$HOME/.hermes/tools/opensky}"
ENVF="${OPENSKY_ENV:-$HOME/.config/opensky-local/env}"
[ -r "$ENVF" ] && { set -a; . "$ENVF"; set +a; }
APP="${OPENSKY_APP:-$T/Opensky-0.8.0-linux-x64/opensky}"
PREFS="${OPENSKY_PREFS:-$HOME/.config/Opensky/preferences.json}"
PREFS_BACKUPS="$HOME/.hermes/backups/opensky-prefs"
UNIT="${OPENSKY_APP_UNIT:-opensky-app}"
VISION_PORT="${VISION_PORT:-8093}" WHISPER_PORT="${WHISPER_PORT:-8178}"
VISION_ALIAS="${VISION_ALIAS:-qwen3-vl-2b}" STUDIO_SHIM_PORT="${STUDIO_SHIM_PORT:-8094}"
PHONE_MIC="${PHONE_MIC:-$T/bin-scripts/phone-mic}"
ADB="${ADB:-$T/bin/adb}"
STATE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/opensky-local"
mkdir -p "$STATE"

NESTED=0
if [ "${1:-}" = --nested ]; then NESTED=1; shift; fi

say() { printf '%s\n' "$*"; }
healthy() { curl -s -m 2 "http://127.0.0.1:$1/health" 2>/dev/null | grep -q '"ok"'; }

wait_health() { # port name seconds
  local i
  for i in $(seq 1 "$3"); do healthy "$1" && { say "  $2 ready on :$1 (${i}s)"; return 0; }; sleep 1; done
  say "  $2 NOT ready on :$1 after $3 s -- see: journalctl --user -u opensky-$2 -n 30" >&2; return 1
}

session_env() { # fills WAYLAND_DISPLAY SWAYSOCK DISPLAY for the target sway
  if [ $NESTED = 1 ]; then
    local f="${XDG_RUNTIME_DIR}/opensky-nested-env"
    [ -r "$f" ] || { say "no nested test sway (missing $f)" >&2; exit 1; }
    eval "$(grep -E '^(SWAYSOCK|WAYLAND_DISPLAY|DISPLAY)=' "$f" | sed 's/^/export /')"
  else
    local sysenv; sysenv=$(systemctl --user show-environment 2>/dev/null || true)
    for v in WAYLAND_DISPLAY SWAYSOCK DISPLAY; do
      if [ -z "${!v:-}" ]; then
        local val; val=$(printf '%s\n' "$sysenv" | sed -n "s/^$v=//p" | head -1)
        [ -n "$val" ] && export "$v=$val"
      fi
    done
  fi
  [ -n "${SWAYSOCK:-}" ] && [ -S "$SWAYSOCK" ] || { say "cannot find the sway IPC socket (SWAYSOCK)" >&2; exit 1; }
  [ -n "${WAYLAND_DISPLAY:-}" ] || { say "WAYLAND_DISPLAY unknown" >&2; exit 1; }
  [ -n "${DISPLAY:-}" ] || { say "DISPLAY (XWayland) unknown; Opensky's bar runs under XWayland" >&2; exit 1; }
  if [ -n "${OPENSKY_LOCAL_REFUSE_SOCK:-}" ] && [ "$SWAYSOCK" = "$OPENSKY_LOCAL_REFUSE_SOCK" ]; then
    say "REFUSING: $SWAYSOCK is on the refuse list" >&2; exit 3
  fi
}

sway_rules() { # once per sway instance: float the bar/overlay and don't let them grab focus on map
  local mark="$STATE/rules2.$(basename "$SWAYSOCK")"
  [ -e "$mark" ] && return 0
  # Opensky pauses ("You took control") whenever its bar has keyboard focus while it acts, and sway
  # focuses new windows, so no_focus is essential. Runtime rules: nothing is written to sway's config.
  SWAYSOCK="$SWAYSOCK" swaymsg -q 'for_window [title="^Opensky$"] floating enable, sticky enable' &&
  SWAYSOCK="$SWAYSOCK" swaymsg -q 'for_window [title="^Opensky Overlay$"] floating enable, sticky enable, border none' &&
  # match the X11 class, which exists when the window maps (the title can arrive a moment later)
  SWAYSOCK="$SWAYSOCK" swaymsg -q 'no_focus [class="^opensky$"]' && touch "$mark"
}

phone_present() {
  [ -n "${PHONE_MIC_TCPIP:-}" ] && return 0
  "$ADB" start-server >/dev/null 2>&1 || true
  "$ADB" devices 2>/dev/null | sed 1d | grep -q $'\tdevice$'
}

configure() { # $1 = autoListen true|false|keep
  local listen="${1:-keep}"
  mkdir -p "$(dirname "$PREFS")" "$PREFS_BACKUPS"
  [ -s "$PREFS" ] && cp -a "$PREFS" "$PREFS_BACKUPS/preferences.json.$(date +%Y%m%d-%H%M%S)"
  python3 - "$PREFS" "$listen" "http://127.0.0.1:$VISION_PORT/v1" "$VISION_ALIAS" "${OPENSKY_ROUTE:-studio}" <<'PY'
import json, os, sys
path, listen, base, model, route = sys.argv[1:6]
try:
    cfg = json.load(open(path))
    if not isinstance(cfg, dict): cfg = {}
except (OSError, ValueError):
    cfg = {}
if cfg.get("customBaseUrl") not in (None, base):
    cfg.pop("customSecret", None)          # a saved key belongs to the old URL only
# Route "studio" (default): Opensky's local route, reached through studio-compat on :8094.
# Route "custom" (OPENSKY_ROUTE=custom): OpenAI-compatible API straight to llama-server; kept
# configured as a fallback you can pick in Settings -> Connection (90 s timeout, no label-only pointing).
cfg.update(provider=route, customBaseUrl=base, onboarded=True)
cfg["models"] = {**cfg.get("models", {}), "custom": model, "studio": model}
cfg.setdefault("language", "en")
cfg.setdefault("reviewMode", "all")       # ask before every model-proposed click/typing
if listen != "keep":
    cfg["autoListen"] = listen == "true"
tmp = path + ".tmp"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
    json.dump(cfg, f)
os.replace(tmp, path)
print("  settings:", path, json.dumps({k: cfg.get(k) for k in
      ("provider", "models", "language", "reviewMode", "autoListen")}))
PY
}

cmd_start() {
  local phone=auto listen=auto app=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-phone) phone=no;; --listen) listen=true;; --no-listen) listen=false;;
      --no-app) app=0;; *) say "unknown option $1" >&2; exit 2;;
    esac; shift
  done
  [ $app = 1 ] && session_env
  say "1/4 local model servers"
  systemctl --user start opensky-vision.service opensky-whisper.service
  wait_health "$WHISPER_PORT" whisper 60
  wait_health "$VISION_PORT" vision 180
  systemctl --user start opensky-studio-shim.service
  wait_health "$STUDIO_SHIM_PORT" studio-shim 20
  say "2/4 phone microphone"
  local have_mic=0
  if [ $phone = no ]; then say "  skipped (--no-phone)"
  elif phone_present; then
    if "$PHONE_MIC" start ${PHONE_MIC_TCPIP:+--tcpip "$PHONE_MIC_TCPIP"}; then have_mic=1
    else say "  phone-mic failed (unlock the phone / accept the USB-debugging prompt), continuing text-only" >&2; fi
  else say "  no adb device: text only (plug in the phone or run: phone-mic pair IP:PORT CODE; phone-mic connect IP:PORT)"
  fi
  if pactl list short sources 2>/dev/null | awk '{print $2}' | grep -qx phone_mic; then have_mic=1; fi
  say "3/4 Opensky settings"
  if [ $listen = auto ]; then listen=$([ $have_mic = 1 ] && echo true || echo false); fi
  configure "$listen"
  [ $app = 1 ] || { say "4/4 app: skipped (--no-app)"; return 0; }
  say "4/4 Opensky app ($( [ $NESTED = 1 ] && echo nested test sway || echo your sway session): $SWAYSOCK)"
  if systemctl --user is-active -q "$UNIT"; then say "  already running ($UNIT)"; return 0; fi
  sway_rules || say "  warning: could not add the sway window rules" >&2
  systemctl --user reset-failed "$UNIT" 2>/dev/null || true
  systemd-run --user --unit="$UNIT" --collect --quiet \
    -p Description="Opensky desktop control (local models) on sway" \
    --setenv=PATH="$T/shim:$T/bin:$PATH" \
    --setenv=HYPRLAND_INSTANCE_SIGNATURE=sway-shim \
    --setenv=WAYLAND_DISPLAY="$WAYLAND_DISPLAY" --setenv=SWAYSOCK="$SWAYSOCK" --setenv=DISPLAY="$DISPLAY" \
    --setenv=XDG_CURRENT_DESKTOP=sway --setenv=XDG_SESSION_TYPE=wayland \
    --setenv=OPENSKY_WHISPER_PORT="$WHISPER_PORT" --setenv=OPENSKY_STUDIO_PORT="$STUDIO_SHIM_PORT" \
    ${OPENSKY_SWAY_OUTPUT:+--setenv=OPENSKY_SWAY_OUTPUT="$OPENSKY_SWAY_OUTPUT"} \
    ${OPENSKY_SWAY_SCROLL_MULT:+--setenv=OPENSKY_SWAY_SCROLL_MULT="$OPENSKY_SWAY_SCROLL_MULT"} \
    --setenv=ELECTRON_ENABLE_LOGGING=1 ${OPENSKY_SHIM_DEBUG:+--setenv=OPENSKY_SHIM_DEBUG=1} \
    "$APP" --ozone-platform=x11
  # --ozone-platform=x11: Opensky's Hyprland driver wants its bar/overlay under XWayland, but it
  # only appends that switch after Electron has already picked Wayland, so the windows never map.
  sleep 3
  if systemctl --user is-active -q "$UNIT"; then
    say "  running. Logs: opensky-local logs.  Stop: opensky-local stop"
  else
    say "  Opensky exited; last log lines:" >&2; journalctl --user -u "$UNIT" -n 20 --no-pager >&2 || true; exit 1
  fi
}

cmd_stop() {
  local keep=0; [ "${1:-}" = --keep-servers ] && keep=1
  systemctl --user stop "$UNIT" 2>/dev/null && say "app stopped" || true
  if [ -s "${XDG_RUNTIME_DIR}/phone-mic/scrcpy.pid" ] || pactl list short sources 2>/dev/null | awk '{print $2}' | grep -qx phone_mic; then
    "$PHONE_MIC" stop
  fi
  if [ $keep = 0 ]; then systemctl --user stop opensky-studio-shim.service opensky-vision.service opensky-whisper.service && say "servers stopped"; fi
}

cmd_status() {
  for u in "$UNIT" opensky-vision opensky-studio-shim opensky-whisper; do printf '%-18s %s\n' "$u" "$(systemctl --user is-active "$u" 2>/dev/null || true)"; done
  printf '%-18s %s\n' "vision :$VISION_PORT" "$(healthy "$VISION_PORT" && echo healthy || echo down)"
  printf '%-18s %s\n' "studio-shim :$STUDIO_SHIM_PORT" "$(healthy "$STUDIO_SHIM_PORT" && echo healthy || echo down)"
  printf '%-18s %s\n' "whisper :$WHISPER_PORT" "$(healthy "$WHISPER_PORT" && echo healthy || echo down)"
  "$PHONE_MIC" status | sed 's/^/phone-mic: /'
  [ -r "$PREFS" ] && python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print("settings:", {k: c.get(k) for k in ("provider","models","autoListen","reviewMode")})' "$PREFS"
  return 0
}

case "${1:-status}" in
  start) shift; cmd_start "$@";;
  stop) shift; cmd_stop "$@";;
  status) cmd_status;;
  configure) shift; case "${1:-}" in --listen) configure true;; --no-listen) configure false;; *) configure keep;; esac;;
  logs) journalctl --user -u "$UNIT" -f;;
  *) sed -n '2,20p' "$0"; exit 2;;
esac
