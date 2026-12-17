#!/usr/bin/env bash
# phone-mic: use an Android phone (Android 11+, USB debugging or wireless
# debugging) as this PC's microphone, fully local and open source:
#   phone mic --scrcpy (adb, no app install)--> PipeWire null sink "phone_mic_sink"
#   --> remap source "phone_mic" (shows up as a normal microphone)
# `start` makes phone_mic the default source so Opensky (Electron's default
# getUserMedia device) and anything else picks it up; `stop` restores the old default.
#
# usage: phone-mic start [--serial SERIAL | --tcpip IP:PORT] [--source mic-voice-recognition]
#        phone-mic stop | status | devices
#        phone-mic pair IP:PAIRPORT CODE      (wireless debugging pairing, once)
#        phone-mic selftest [WAV]             (no phone needed: pushes speech through the
#                                              virtual mic and transcribes it with local whisper)
set -euo pipefail
TOOLS="${OPENSKY_TOOLS:-$HOME/.hermes/tools/opensky/bin}"
SCRCPY="${SCRCPY:-$TOOLS/scrcpy}"
ADB="${ADB:-$TOOLS/adb}"
export ADB   # scrcpy uses $ADB
STATE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/phone-mic"
SINK=phone_mic_sink
SRC=phone_mic
WHISPER_URL="${WHISPER_URL:-http://127.0.0.1:${OPENSKY_WHISPER_PORT:-8178}}"
mkdir -p "$STATE"

have_module() { pactl list short modules | awk -v a="$1" '$0 ~ a {print $1}'; }

ensure_devices() {
  if ! pactl list short sinks | awk '{print $2}' | grep -qx "$SINK"; then
    pactl load-module module-null-sink sink_name=$SINK rate=48000 channels=1 \
      sink_properties='device.description="Phone-mic-sink(internal)"' > "$STATE/sink.mod"
  fi
  if ! pactl list short sources | awk '{print $2}' | grep -qx "$SRC"; then
    pactl load-module module-remap-source master=$SINK.monitor source_name=$SRC channels=1 \
      source_properties='device.description="Android-phone-mic"' > "$STATE/src.mod"
  fi
}

remove_devices() {
  for m in src sink; do
    [ -s "$STATE/$m.mod" ] && pactl unload-module "$(cat "$STATE/$m.mod")" 2>/dev/null || true
    rm -f "$STATE/$m.mod"
  done
  # Also catch modules left over from a previous run without state files.
  for id in $(pactl list short modules | awk '/source_name=phone_mic |sink_name=phone_mic_sink /{print $1}'); do
    pactl unload-module "$id" 2>/dev/null || true
  done
}

# Save/restore WirePlumber's *configured* default source verbatim (pw-metadata), since
# `pactl get-default-source` only prints @DEFAULT_SOURCE@ when it points nowhere.
configured_source() {
  pw-metadata 0 default.configured.audio.source 2>/dev/null \
    | sed -n "s/.*key:'default.configured.audio.source' value:'\(.*\)' type:.*/\1/p" | head -1
}

set_default() {
  if [ ! -e "$STATE/prev-default" ]; then
    local cur; cur=$(configured_source)
    case "$cur" in *"\"$SRC\""*) cur="";; esac
    printf '%s' "$cur" > "$STATE/prev-default"
  fi
  pactl set-default-source $SRC
}

restore_default() {
  [ -e "$STATE/prev-default" ] || return 0
  local prev; prev=$(cat "$STATE/prev-default")
  if [ -n "$prev" ]; then
    pw-metadata 0 default.configured.audio.source "$prev" Spa:String:JSON >/dev/null 2>&1 || true
  else
    pw-metadata -d 0 default.configured.audio.source >/dev/null 2>&1 || true
  fi
  rm -f "$STATE/prev-default"
}

scrcpy_pid() { [ -s "$STATE/scrcpy.pid" ] && kill -0 "$(cat "$STATE/scrcpy.pid")" 2>/dev/null && cat "$STATE/scrcpy.pid"; }

move_inputs() { # route scrcpy's playback stream into our sink, whichever audio driver SDL picked
  local i
  for i in $(seq 1 20); do
    scrcpy_pid >/dev/null || return 1
    local ids
    ids=$(pactl -f json list sink-inputs 2>/dev/null | python3 -c '
import json,sys
for s in json.load(sys.stdin):
    p=s.get("properties",{})
    if "scrcpy" in (p.get("application.name","")+p.get("application.process.binary","")).lower(): print(s["index"])' 2>/dev/null || true)
    if [ -n "$ids" ]; then for id in $ids; do pactl move-sink-input "$id" $SINK || true; done; return 0; fi
    sleep 0.25
  done
  echo "warning: scrcpy audio stream not seen yet (is the phone unlocked/authorised?)" >&2
}

cmd_start() {
  local sel=() source=mic-voice-recognition
  while [ $# -gt 0 ]; do
    case "$1" in
      --serial|-s) sel=(--serial "$2"); shift 2;;
      --tcpip) sel=(--tcpip="$2"); shift 2;;
      --source) source="$2"; shift 2;;
      *) echo "unknown option $1" >&2; exit 2;;
    esac
  done
  if scrcpy_pid >/dev/null; then echo "already running (pid $(scrcpy_pid))"; exit 0; fi
  ensure_devices
  "$ADB" start-server >/dev/null 2>&1 || true
  # --no-video/--no-control/--no-window: audio only. Low buffer for snappy voice commands.
  PULSE_SINK=$SINK PIPEWIRE_NODE=$SINK SDL_AUDIODRIVER="${SDL_AUDIODRIVER:-pulseaudio}" \
  setsid "$SCRCPY" "${sel[@]}" --no-video --no-control --no-window --require-audio \
      --audio-source="$source" --audio-codec=opus --audio-buffer=40 \
      > "$STATE/scrcpy.log" 2>&1 < /dev/null &
  echo $! > "$STATE/scrcpy.pid"
  move_inputs || true
  sleep 0.5
  if ! scrcpy_pid >/dev/null; then
    echo "scrcpy exited; log:" >&2; tail -20 "$STATE/scrcpy.log" >&2
    [ "$source" = mic-voice-recognition ] && echo "hint: older phones may need --source mic" >&2
    rm -f "$STATE/scrcpy.pid"; remove_devices
    exit 1
  fi
  set_default
  echo "phone-mic running (pid $(scrcpy_pid)); default source -> $SRC"
}

cmd_stop() {
  local pid; pid=$(scrcpy_pid || true)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null && echo "stopped scrcpy ($pid)"
  rm -f "$STATE/scrcpy.pid"
  restore_default
  remove_devices
  echo "phone-mic stopped; virtual devices removed"
}

cmd_status() {
  local pid; pid=$(scrcpy_pid || true)
  if [ -n "$pid" ]; then echo "scrcpy:          running (pid $pid)"; else echo "scrcpy:          not running"; fi
  echo "virtual sink:    $(pactl list short sinks | awk '{print $2}' | grep -x $SINK || echo absent)"
  echo "virtual source:  $(pactl list short sources | awk '{print $2}' | grep -x $SRC || echo absent)"
  echo "default source:  $(pactl get-default-source)"
  echo "adb devices:"; "$ADB" devices -l 2>/dev/null | sed 1d | sed 's/^/  /'
  [ -n "$pid" ] && { echo "last scrcpy log:"; tail -5 "$STATE/scrcpy.log" | sed 's/^/  /'; }
  return 0
}

cmd_selftest() {
  # No phone required: speak into the virtual sink, record the virtual source, transcribe locally.
  local wav="${1:-}" tmp; tmp=$(mktemp -d "${TMPDIR:-/tmp}/phone-mic-test.XXXX")
  if [ -z "$wav" ]; then
    # NB: /usr/bin/piper on this Arch box is the gaming-mouse tool, not Piper TTS.
    local voice; voice=$(ls "$HOME"/.hermes/models/piper/*.onnx 2>/dev/null | head -1 || true)
    [ -z "$voice" ] || [ ! -x "$TOOLS/piper-tts" ] && { echo "no piper-tts/voice found; pass a WAV file" >&2; exit 2; }
    echo "${PHONE_MIC_PHRASE:-scroll down}" | "$TOOLS/piper-tts" -m "$voice" -f "$tmp/say.wav" >/dev/null 2>&1
    wav="$tmp/say.wav"
  fi
  local created=0
  pactl list short sources | awk '{print $2}' | grep -qx "$SRC" || { ensure_devices; created=1; }
  pw-record --target "$SRC" --rate 16000 --channels 1 "$tmp/heard.wav" & local rec=$!
  sleep 0.4
  pw-play --target "$SINK" "$wav"
  sleep 0.6; kill -INT $rec; wait $rec 2>/dev/null || true
  [ $created = 1 ] && remove_devices
  echo "recorded $(stat -c %s "$tmp/heard.wav") bytes from source '$SRC'"
  curl -s -m 60 -F file=@"$tmp/heard.wav" -F response_format=json -F temperature=0 -F language=en \
    "$WHISPER_URL/inference" || echo "(whisper-server not reachable at $WHISPER_URL)"
  echo
  rm -rf "$tmp"
}

case "${1:-status}" in
  start) shift; cmd_start "$@";;
  stop) cmd_stop;;
  status) cmd_status;;
  devices) "$ADB" devices -l;;
  pair) shift; "$ADB" pair "$@";;
  connect) shift; "$ADB" connect "$@";;
  selftest) shift; cmd_selftest "$@";;
  *) sed -n '2,16p' "$0"; exit 2;;
esac
