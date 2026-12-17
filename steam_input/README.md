# HinterGald — Steam Input package (issue #150 / #144 Phase 5A)

## Files

- `hintergald_actions.vdf` — the action manifest (Valve "In Game Actions"
  format). Two action sets. The gameplay set: analog `move` / `look` plus
  20 digital actions named 1:1 after the game's InputMap verbs (the
  original 14, plus `deep_tree_open` / `voice_ptt` / `voice_mute` —
  carried item B: the verbs fix-all-12 Phase 5 bound natively, now with
  a Steam Input basis as well — plus `command_view`, FCP Phase 1: the
  RTS view toggle, bound natively to Tab + the right-stick click —
  plus `command_radial` / `command_groups`, FCP Phase 4: the top-down
  wheels' open verbs, bound natively to RB / LB). The menu
  set (fix-all-12 item #3): the 8 `ui_*` verbs the menus consume, so menu
  navigation under Steam Input is served by the game instead of Steam's
  default emulation — the adapter activates the menu set automatically
  while a menu surface is open (the shared `ui_menu_open` group, the main
  menu scene, the HUD's pause / inventory / deep-tree surfaces) and the
  gameplay set otherwise. `ability_1`–`ability_7` and
  `signature_ability` are deliberately NOT Steam actions. Since
  FCP Phase 2 (the Q6 reversal), pad ability access is the
  hold-Y ability wheel — tap Y fires the selected ability,
  hold Y opens the wheel, right stick aims, release casts,
  signature included — and the wheel rides the `ability`
  digital plus the `look` analog, both already in the
  gameplay set, so a Steam pad gets it identically with
  nothing new to bind. The eight slot actions stay out of
  the manifest: they have no native pad binding for a
  configuration to mirror, and as required handles they
  would fail-close activation for any published config
  omitting them.

## Packaging (read this before cutting a depot)

The manifest must ship as a **real file on disk next to the game build**
(e.g. `<install>/steam_input/hintergald_actions.vdf` in the depot). A
`res://` path inside the `.pck` is NOT a filesystem path Steam can read.
The adapter's dev-override lookup checks, in order:

1. the loose project file (editor / dev runs), and
2. `<exe dir>/steam_input/hintergald_actions.vdf` (the depot layout),

and calls `Steam.setInputActionManifestFilePath()` with the first one
that exists on disk, before `inputInit`. After Jesse publishes the
manifest path in Steamworks (5B below), Steam serves the manifest from
the depot registration and the override is a no-op safety net.

## Default bindings (authoring table for the official configuration)

The official configuration is authored in Steam's controller configurator
against this manifest (5B). Its defaults mirror the Phase 1 native pad map
exactly — same hands, whichever layer serves the pad:

| Input source        | Action         | Input source        | Action       |
|---------------------|----------------|---------------------|--------------|
| Left stick          | move           | Y button            | ability      |
| Right stick         | look           | D-pad up            | start_wave   |
| A button            | jump           | D-pad down          | potion       |
| Right trigger       | attack         | D-pad left          | toggle_rod   |
| Left trigger        | alt_attack     | D-pad right         | build_menu   |
| X button            | interact       | Back / View         | inventory    |
| Left stick click    | dash           | Start / Menu        | pause        |
| LB and RB (both)    | cycle_ability  | Right stick click   | ping / command_view |
| RB                  | command_radial | LB                  | command_groups |
| B button            | deep_tree_open | Share button        | voice_ptt    |
| Guide button        | voice_mute     |                     |              |

The right-stick click carries two actions (`ping` and `command_view`
share the source, exactly as they do natively); in game the view
toggle claims the press wherever an RTS camera is present and the
ping yields.

The Y button (`ability`) is a tap/hold split since FCP Phase 2:
a tap fires the selected ability, a hold opens the ability
wheel and the right stick (`look`) aims it; releasing Y casts.
No separate Steam action exists for the wheel — it is the
`ability` edge's duration plus the `look` deflection, both of
which this set already serves.

The shoulders carry a second pair of actions since FCP
Phase 4 (`command_radial` on RB, `command_groups` on LB):
natively LB and RB both feed `cycle_ability`, whose single
injection shape mirrors LB only, so a Steam pad could
never tell the shoulders apart — and the top-down wheels
(the F3 orders radial, the F4 control-group wheel) are
opened one-per-shoulder. The configurator binds each
shoulder to BOTH its actions (cycle_ability and the wheel
verb), exactly as the right-stick click carries two; in
the top-down view the camera claims a shoulder press
whenever its wheel can open, and everywhere else the
press cycles abilities as it always has.

The B / Share / Guide row is the Phase 5 native pad map for the three
newer verbs, mirrored like the rest. Guide and Share are
system-adjacent: on some platforms the OS or the Steam overlay may
claim them before the game sees them (the caveat recorded for the
native map in fix-all-12 Phase 5) — no existing verb is displaced by
either binding.

Menu set defaults (same mirroring rule — the native `ui_*` pad map):

| Input source        | Action         | Input source        | Action         |
|---------------------|----------------|---------------------|----------------|
| A button            | ui_accept      | D-pad left          | ui_left        |
| B button            | ui_cancel      | D-pad right         | ui_right       |
| D-pad up            | ui_up          | Left stick (dirs)   | ui_up/down/left/right |
| D-pad down          | ui_down        | LB / RB             | ui_focus_prev / ui_focus_next |

## 5B — Jesse-side publication steps (Steamworks, app 3441590)

1. Steamworks → app 3441590 → **Steam Input** settings: set the game to
   use a bundled custom configuration / Steam Input API mode, and point
   the action manifest path at `steam_input/hintergald_actions.vdf`
   (the depot-relative path above). Repeat for the demo app 5431320 if
   the demo should be covered.
2. With the manifest registered, open the game in Steam **Big Picture →
   Manage Game → Configure Controller**: the configurator loads both
   action sets from the manifest. Bind the defaults from BOTH tables
   above (gameplay set and menu set) for each controller family
   (Xbox / PlayStation / Switch Pro / Steam Deck), save as the
   **official configuration** for each, and publish. A configuration
   published without the menu set still works — the adapter activates
   gameplay-only and menus ride Steam's emulation — but the menu set
   is what gives navigation and quitting an in-game basis, so publish
   both sets together.
3. **Push-up observation (publish gate — do not skip):** with the
   game running under Steam and a physical pad, push the left stick
   UP — the character must move FORWARD; push the right stick UP —
   the camera must look UP. If either reads inverted, set
   `STEAM_ANALOG_Y_SIGN` to `-1.0` in
   `scripts/autoload/steam_input_adapter.gd` (one constant, both
   vectors) and re-observe. **Do not publish the official
   configuration until this observation is recorded** — the sign is
   reasoned from the shared HID lineage of Steam's and Godot's axis
   data, not yet observed on live hardware.
4. Live validation then needs a Steam-launched session under the true
   app ID with a physical pad (the VM's second seat cannot validate
   3441590 — it owns no license; app 480 cannot validate either, its
   configuration is Spacewar's).

Until step 1–2 are done, Steam players are unaffected: with no manifest
published, action handles do not resolve, the adapter fails closed, and
the native joypad path serves the pad exactly as it does today.
