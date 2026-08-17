#!/usr/bin/env bash
#
# Map the MX Master 3S thumb (gesture) button to the GNOME window overview.
#
# Three pieces have to line up:
#   1. GNOME's `toggle-overview` action needs a key binding (it ships unbound).
#   2. The thumb button must be *diverted*, so the mouse sends Solaar an HID++
#      notification instead of performing "Gesture Button Navigation" itself.
#   3. A Solaar rule turns that notification into a synthetic key press.
#
# Usage:
#   ./setup.sh              install
#   ./setup.sh --uninstall  revert everything
#   KEYCOMBO='<Super>w' ./setup.sh
#
set -euo pipefail

KEYCOMBO="${KEYCOMBO:-<Control><Super>o}"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/solaar"
RULES_FILE="$CONFIG_DIR/rules.yaml"
CONFIG_FILE="$CONFIG_DIR/config.yaml"
SOLAAR_CMD=(solaar --window=hide)

# Marker so the rule can be found again for idempotent install / uninstall.
RULE_MARKER="mx-master-gesture-button-overview"

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Solaar prints these on every invocation under Wayland. Neither affects us:
# both concern *reading* modifier/keyboard-group state in rule conditions,
# while we only ever *inject* keys via /dev/uinput.
solaar_quiet() {
    solaar "$@" 2>&1 | grep -vE '^(rules cannot access modifier keys|XKB display not available)' || true
}

# ---------------------------------------------------------------- preflight --

preflight() {
    command -v solaar   >/dev/null || die "solaar not installed (dnf install solaar)"
    command -v gsettings>/dev/null || die "gsettings not found; this script targets GNOME"
    python3 -c 'import yaml' 2>/dev/null || die "python3 PyYAML missing (dnf install python3-pyyaml)"

    # solaar-udev ships the rule that ACLs /dev/uinput to the seat user. Without
    # it Solaar cannot synthesise key presses and the rule silently does nothing.
    [ -w /dev/uinput ] || die "/dev/uinput not writable. Install solaar-udev and log out/in."

    [ "${XDG_SESSION_TYPE:-}" = wayland ] || warn "session is '${XDG_SESSION_TYPE:-unknown}', not wayland; should still work"
}

# ------------------------------------------------------------------ discover --

# Echoes "<device-number> <unit-id>" for the first *online* MX Master 3S.
# The receiver can hold several paired slots all named "MX Master 3S", so the
# unit ID is what disambiguates them in config.yaml.
discover_device() {
    local devnum unitid
    # Paired devices are listed at exactly two spaces of indent; feature lines
    # inside a device block are indented far deeper, so this won't match them.
    devnum="$(solaar_quiet show \
        | awk '/^  [0-9]+: /{n=$1} /Device is offline/{if(n!="") n=""} /^  [0-9]+: MX Master 3S/{cand=$1} END{}
               {if (n!="" && /Serial number/) {print n; exit}}' \
        | tr -d ':' | head -1)"

    if [ -z "${devnum:-}" ]; then
        # Fall back to probing each slot directly.
        for n in 1 2 3 4 5 6; do
            if solaar_quiet show "$n" | grep -q "Unit ID:"; then devnum="$n"; break; fi
        done
    fi
    [ -n "${devnum:-}" ] || die "no online MX Master 3S found. Wake the mouse and re-run."

    unitid="$(solaar_quiet show "$devnum" | sed -n 's/.*Unit ID:[[:space:]]*\([0-9A-Fa-f]\+\).*/\1/p' | head -1)"
    [ -n "$unitid" ] || die "could not read Unit ID for device $devnum"

    printf '%s %s\n' "$devnum" "$unitid"
}

# The control ID for the thumb button (0xC3 = 195). Read it from Solaar's own
# tables rather than hardcoding, in case they ever change.
control_id() {
    python3 - <<'PY' 2>/dev/null || echo 195
try:
    from logitech_receiver.special_keys import CONTROL
    print(int(CONTROL["Mouse Gesture Button"]))
except Exception:
    print(195)
PY
}

# ------------------------------------------------------------------- solaar --

solaar_running() { pgrep -f 'bin/solaar' >/dev/null 2>&1; }

stop_solaar() {
    solaar_running || return 0
    say "stopping Solaar"
    pkill -f 'bin/solaar' || true
    for _ in $(seq 20); do
        solaar_running || return 0
        sleep 0.5
    done
    warn "Solaar still running after 10s; continuing anyway"
}

start_solaar() {
    say "starting Solaar"
    setsid "${SOLAAR_CMD[@]}" >/dev/null 2>&1 < /dev/null &
    disown || true
    for _ in $(seq 20); do
        sleep 0.5
        solaar_running && return 0
    done
    warn "Solaar did not come back up; start it manually"
}

# ---------------------------------------------------------------- keybinding --

set_keybinding() {
    local current
    current="$(gsettings get org.gnome.shell.keybindings toggle-overview)"
    if [ "$current" = "['$KEYCOMBO']" ]; then
        say "keybinding already set to $KEYCOMBO"
        return
    fi

    # Report (but don't block on) another action already owning this combo.
    local conflicts
    conflicts="$(for s in org.gnome.desktop.wm.keybindings org.gnome.shell.keybindings \
                          org.gnome.settings-daemon.plugins.media-keys \
                          org.gnome.mutter.keybindings org.gnome.mutter.wayland.keybindings; do
                     gsettings list-recursively "$s" 2>/dev/null
                 done | grep -F "'$KEYCOMBO'" | grep -v 'toggle-overview' || true)"
    [ -n "$conflicts" ] && warn "$KEYCOMBO is also bound to:"$'\n'"$conflicts"

    say "binding toggle-overview to $KEYCOMBO"
    gsettings set org.gnome.shell.keybindings toggle-overview "['$KEYCOMBO']"
}

reset_keybinding() {
    say "resetting toggle-overview binding"
    gsettings reset org.gnome.shell.keybindings toggle-overview
}

# --------------------------------------------------------------- solaar rule --

# Translate '<Control><Super>o' into the key names Solaar's KeyPress expects.
keycombo_to_keynames() {
    python3 - "$KEYCOMBO" <<'PY'
import re, sys
combo = sys.argv[1]
mods = {"control": "Control_L", "ctrl": "Control_L", "primary": "Control_L",
        "shift": "Shift_L", "alt": "Alt_L", "super": "Super_L", "meta": "Super_L"}
names = [mods[m.lower()] for m in re.findall(r"<([^>]+)>", combo) if m.lower() in mods]
key = re.sub(r"<[^>]+>", "", combo).strip()
if not key:
    sys.exit("no non-modifier key in combo")
# Single letters are keysym names as-is; longer names (F5, space) pass through too.
names.append(key)
print(", ".join(names))
PY
}

install_rules() {
    mkdir -p "$CONFIG_DIR"
    local keynames
    keynames="$(keycombo_to_keynames)"

    if [ -f "$RULES_FILE" ] && grep -q "$RULE_MARKER" "$RULES_FILE"; then
        say "removing previous version of our rule"
        remove_rule_document
    fi

    if [ -s "$RULES_FILE" ]; then
        say "appending rule to existing $RULES_FILE (backup: rules.yaml.bak)"
        cp "$RULES_FILE" "$RULES_FILE.bak"
        # An existing file already carries the %YAML directive; just add a doc.
        cat >> "$RULES_FILE" <<EOF
---
# $RULE_MARKER
- Key: [Mouse Gesture Button, pressed]
- KeyPress: [[$keynames], click]
...
EOF
    else
        say "writing $RULES_FILE"
        cat > "$RULES_FILE" <<EOF
%YAML 1.3
---
# $RULE_MARKER
- Key: [Mouse Gesture Button, pressed]
- KeyPress: [[$keynames], click]
...
EOF
    fi

    # Fail loudly here rather than leaving a rule file Solaar will reject.
    python3 -c '
import logitech_receiver.diversion as d
d.load_config_rule_file()
' >/dev/null 2>&1 || die "Solaar rejected $RULES_FILE — check its syntax"
    say "rule file parses cleanly"
}

# Strip our marked document out of a multi-document rules.yaml.
remove_rule_document() {
    [ -f "$RULES_FILE" ] || return 0
    python3 - "$RULES_FILE" "$RULE_MARKER" <<'PY'
import sys
path, marker = sys.argv[1], sys.argv[2]
with open(path) as f:
    lines = f.readlines()

out, doc, dropping = [], [], False
def flush():
    global doc
    if doc and not any(marker in l for l in doc):
        out.extend(doc)
    doc = []

header = []
for line in lines:
    if line.startswith("%YAML"):
        header.append(line)
        continue
    if line.startswith("---"):
        flush()
    doc.append(line)
flush()

remaining = "".join(out).strip()
if remaining:
    with open(path, "w") as f:
        f.writelines(header)
        f.write("".join(out))
else:
    import os
    os.remove(path)
PY
}

# ----------------------------------------------------------- divert the key --

# Why this is fiddly: `solaar config ... Diverted` writes the *device*, but the
# running daemon keeps its own in-memory copy of config.yaml and rewrites the
# file on shutdown — silently reverting the change on the next restart. So the
# durable fix is to edit config.yaml while Solaar is stopped.
persist_diversion() {
    local unitid="$1" cid="$2" value="$3"   # value: 1 = Diverted, 0 = Regular

    [ -f "$CONFIG_FILE" ] || die "$CONFIG_FILE missing. Start Solaar with the mouse connected once, then re-run."

    python3 - "$CONFIG_FILE" "$unitid" "$cid" "$value" <<'PY'
import sys, yaml
path, unitid, cid, value = sys.argv[1], sys.argv[2].upper(), int(sys.argv[3]), int(sys.argv[4])

with open(path) as f:
    data = yaml.safe_load(f)

entries = [e for e in data if isinstance(e, dict)]
match = [e for e in entries if str(e.get("_unitId", "")).upper() == unitid]
if not match:
    sys.exit(f"no config.yaml entry with _unitId {unitid}; "
             "start Solaar with the mouse connected once, then re-run")

for e in match:
    dk = e.setdefault("divert-keys", {})
    dk[cid] = value

with open(path, "w") as f:
    yaml.safe_dump(data, f, default_flow_style=False, sort_keys=False)
print(f"set divert-keys[{cid}] = {value} for unit {unitid}")
PY
}

# -------------------------------------------------------------------- verify --

verify() {
    local devnum="$1"
    say "verifying"

    local binding
    binding="$(gsettings get org.gnome.shell.keybindings toggle-overview)"
    printf '  toggle-overview : %s\n' "$binding"

    local divert
    divert="$(solaar_quiet config "$devnum" divert-keys | tail -1)"
    printf '  %s\n' "$divert"

    if printf '%s' "$divert" | grep -q 'Mouse Gesture Button:Diverted'; then
        printf '\n  Press the thumb button — the window overview should toggle.\n'
    else
        warn "thumb button is not showing as Diverted; the mouse may have been asleep."
        warn "Wake it and re-run this script."
    fi
}

# ---------------------------------------------------------------------- main --

read -r DEVNUM UNITID <<<"$(preflight; discover_device)"
CID="$(control_id)"
say "MX Master 3S: device $DEVNUM, unit $UNITID, thumb button control id $CID"

if [ "${1:-}" = "--uninstall" ]; then
    reset_keybinding
    remove_rule_document
    stop_solaar
    persist_diversion "$UNITID" "$CID" 0
    start_solaar
    say "uninstalled"
    exit 0
fi

set_keybinding
install_rules
stop_solaar
persist_diversion "$UNITID" "$CID" 1
start_solaar
sleep 2
verify "$DEVNUM"
