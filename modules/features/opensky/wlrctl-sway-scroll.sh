#!/usr/bin/env bash
# wlrctl wrapper for Opensky on sway: Opensky's Hyprland driver sends
# `wlrctl pointer scroll <steps> 0` with steps = dy/100 (so "scroll down" = 6),
# but wlrctl's virtual-pointer axis value is in surface pixels on sway, so 6
# barely moves a page. Scale scroll amounts; pass everything else through.
REAL="${OPENSKY_REAL_WLRCTL:-$HOME/.hermes/tools/opensky/bin/wlrctl}"
MULT="${OPENSKY_SWAY_SCROLL_MULT:-40}"
[ -n "${OPENSKY_SHIM_DEBUG:-}" ] && echo "$(date +%s.%N) wlrctl $*" >> "${XDG_RUNTIME_DIR:-/tmp}/opensky-sway/calls.log"
if [ "$1" = pointer ] && [ "$2" = scroll ] && [[ "$3" =~ ^-?[0-9]+$ ]] && [[ "${4:-0}" =~ ^-?[0-9]+$ ]]; then
  exec "$REAL" pointer scroll $(( $3 * MULT )) $(( ${4:-0} * MULT ))
fi
exec "$REAL" "$@"
