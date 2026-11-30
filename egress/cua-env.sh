# shellcheck shell=bash
# Sourced by install.sh and bin/space_quarantine.sh: where cua and its bundled colima live.
# Override any of these in the environment if your layout differs.
CUA="${CUA:-$HOME/.local/bin/cua}"
[ -x "$CUA" ] || CUA="$(command -v cua || echo "$CUA")"
CUA_RUNTIME="${CUA_RUNTIME:-$HOME/.cua/runtimes/linux}"
# bundled colima+lima directory (tested: colima-0.10.3-lima-2.2.0); picks the newest match
CUA_COLIMA_DIR="${CUA_COLIMA_DIR:-$(ls -d "$CUA_RUNTIME"/colima-*-lima-* 2>/dev/null | sort | tail -1)}"
export COLIMA_HOME="$CUA_RUNTIME/vm" LIMA_HOME="$CUA_RUNTIME/vm/_lima"
[ -n "$CUA_COLIMA_DIR" ] && export PATH="$CUA_COLIMA_DIR/bin:$CUA_COLIMA_DIR/lima/bin:$PATH"
