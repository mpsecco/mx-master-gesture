# mx-master-gesture

Map the thumb (gesture) button on a Logitech MX Master 3S to the GNOME window
overview, on Wayland.

Out of the box the thumb button performs Logitech's own "Gesture Button
Navigation" and never reaches the desktop. `setup.sh` reconfigures the mouse and
GNOME so that pressing it toggles the overview instead — and can put everything
back.

## How it works

Three pieces have to line up:

1. **A key binding.** GNOME ships `org.gnome.shell.keybindings toggle-overview`
   unbound, so the script binds it (default `<Control><Super>o`).
2. **Diverting the button.** The thumb button is set to *diverted* in Solaar's
   config, which makes the mouse send an HID++ notification to Solaar rather
   than handling the gesture itself.
3. **A Solaar rule.** A rule in `rules.yaml` turns that notification into a
   synthetic key press of the combo from step 1, injected through
   `/dev/uinput`.

The fiddly part is step 2. `solaar config … Diverted` writes the setting to the
device, but the running Solaar daemon holds its own in-memory copy of
`config.yaml` and rewrites the file on shutdown — silently reverting the change
at the next restart. So the script stops Solaar, edits `config.yaml` directly,
and starts it again.

## Requirements

- GNOME (the script uses `gsettings`); Wayland expected, X11 will likely work
- [Solaar](https://pwr-solaar.github.io/Solaar/) — `dnf install solaar`
- `solaar-udev`, which installs the udev rule giving the seat user write access
  to `/dev/uinput`. Without it Solaar cannot synthesise key presses and the rule
  silently does nothing.
- `python3-pyyaml`
- An MX Master 3S that has been connected while Solaar was running at least
  once, so it has an entry in `config.yaml`

The script preflight-checks all of these and exits with a specific message if
one is missing.

## Usage

```sh
./setup.sh                        # install
./setup.sh --uninstall            # revert everything
KEYCOMBO='<Super>w' ./setup.sh    # use a different combo
```

The mouse must be awake — click it once before running, since an offline device
can't be discovered or reconfigured.

After a successful install the script prints the resulting binding and divert
state:

```
  toggle-overview : ['<Control><Super>o']
  ... Mouse Gesture Button:Diverted ...

  Press the thumb button — the window overview should toggle.
```

### `KEYCOMBO`

Any GNOME-style accelerator with at least one non-modifier key, e.g. `<Super>w`,
`<Control><Alt>space`, `<Super>F5`. Recognised modifiers are `<Control>` /
`<Ctrl>` / `<Primary>`, `<Shift>`, `<Alt>`, and `<Super>` / `<Meta>`; the
remainder is passed through as an X keysym name.

The combo is an intermediary — you press the thumb button, not the keys — so
pick something unlikely to be typed by hand. If another GNOME action already
owns the combo, the script warns and lists the conflicts, but proceeds.

`--uninstall` does not need `KEYCOMBO` — it resets the `toggle-overview`
binding to its default and finds the rule by marker comment, whichever combo
was used to install.

## What it touches

| Path | Change |
| --- | --- |
| `~/.config/solaar/rules.yaml` | Adds one YAML document, tagged with the comment `mx-master-gesture-button-overview` |
| `~/.config/solaar/config.yaml` | Sets `divert-keys[195]` for the mouse's unit ID |
| GSettings | `org.gnome.shell.keybindings toggle-overview` |

Both installs and uninstalls are idempotent. If `rules.yaml` already exists it
is backed up to `rules.yaml.bak` and the rule is appended as an extra document,
so hand-written rules survive; uninstall strips out only the marked document and
deletes the file if nothing else remains. The freshly written rule file is
parsed with Solaar's own loader before the script continues, so a bad edit fails
loudly instead of leaving Solaar with a file it will reject.

Solaar is stopped and restarted (via `pkill` / `setsid solaar --window=hide`) in
the middle of both paths.

## Notes

- Control ID `195` (`0xC3`, "Mouse Gesture Button") is read from Solaar's own
  `logitech_receiver.special_keys` tables, falling back to the literal if that
  import fails.
- If the receiver holds several paired slots all named "MX Master 3S", the unit
  ID is what disambiguates them in `config.yaml`.
- Solaar prints `rules cannot access modifier keys` and `XKB display not
  available` on every Wayland invocation. Both concern *reading* modifier state
  in rule conditions; this setup only ever *injects* keys, so the script filters
  them out.

## Troubleshooting

**"thumb button is not showing as Diverted"** — the mouse was likely asleep
during the run. Wake it and run the script again.

**Nothing happens on press** — check that `/dev/uinput` is writable by you
(`ls -l /dev/uinput`); installing `solaar-udev` requires a logout/login to take
effect. Then confirm Solaar is actually running: `pgrep -f bin/solaar`.

**The overview toggles from the keyboard but not the button** — the binding and
rule are fine, the diversion isn't. Check `divert-keys` for the device with
`solaar config <n> divert-keys`.
