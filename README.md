# Octopus — VCV Rack plugin

Hosts the Octopus firmware engine in-process inside VCV Rack (v2) and
exposes the full control surface (matrix, circle, mix strip, rotaries)
plus CV/Gate outputs derived from the engine's MIDI stream.

The plugin hosts the C engine in-process: each Octopus module owns an
engine instance, a `dlopen`'d copy of the engine DSO
(`engines/engineN.so`, linked from `build/liboctopus.a`). Each acquisition
loads a newly copied DSO inode with ordinary `dlopen`; no alternate loader
namespace or DSO unloading is used. This gives every instance its own copy
of the firmware's globals — up to 4 fully independent sequencers per Rack
process. The hosted engine API is called through a dlsym'd table:
OSC input via `oct_send_osc()`, MIR frames via the frame callback, note
events via the MIDI tap (`oct_set_midi_callback`).

## Build

macOS is not supported yet: the engine has no darwin backend (its HAL
alarms are timerfd/WaitableTimer and MIDI is ALSA/winmm only), so a
CoreMIDI port of the engine would have to come first. Linux and Windows
x64 are.

Clone with submodules — the engine lives in the `octopus/` submodule:

```sh
git clone --recursive https://github.com/maxolgi/Octopus-rack
cd Octopus-rack
```

### Linux

The vendored Rack SDK (`vendor/Rack-SDK`, gitignored) is downloaded
separately — CI pins the same version, bump both together:

```sh
mkdir -p vendor && cd vendor
curl -sL -o sdk.zip https://vcvrack.com/downloads/Rack-SDK-2.6.6-lin-x64.zip
unzip -qo sdk.zip && rm sdk.zip
cd ..
```

Then:

```sh
make          # octopus/build/liboctopus.a (if needed) + plugin.so + engines/*.so
make multi-test   # two instances must be independent (notes on A, none on B)
make dltest   # smoke test: resolve plugin.so against libRack
make install  # install into ~/.local/share/Rack2/plugins-...
```

To build against another SDK copy: `make RACK_DIR=/path/to/Rack-SDK`.

### Windows

Requires MSYS2 ucrt64 gcc (auto-detected at `C:\msys64\ucrt64\bin`, same
as the engine's own `build_win.ps1`) and the Windows Rack SDK
(`Rack-SDK-<version>-win-x64.zip` from vcvrack.com/downloads) extracted
to `vendor\Rack-SDK`:

```powershell
powershell -ExecutionPolicy Bypass -File build_win.ps1
```

Builds `plugin.dll` plus the four `engines\engineN.dll` copies, stages an
installable folder in `dist\Octopus\` (copy it to
`%LOCALAPPDATA%\Rack2\plugins-win-x64\`) and packages
`dist\Octopus-<version>-win-x64.vcvplugin` — the same package format the
Linux build produces. Packaging uses MSYS2's GNU tar + zstd (zstd is
installed via pacman on demand; the Windows built-in bsdtar lacks the
options the SDK's dist target relies on). Differences from Linux: the
`multi-test`/`dltest` checks are not ported yet, and the per-instance
engine copies stay in `userDir\octopus_engines` after loading, because
Windows cannot delete a mapped DLL (failed loads clean up; loaded ones
persist for the process lifetime).

## Source layout

- `src/` — the plugin (C++, Rack SDK)
- `octopus/` — git submodule of [maxolgi/Octopus](https://github.com/maxolgi/Octopus):
  the C engine host (`src/`, `include/`) plus the pinned `firmware/`
  submodule (Genoqs Octopus firmware; see `octopus/NOTICE` for the
  port/firmware license split). The Makefile builds `liboctopus.a` from
  the submodule and links per-instance engine DSOs from it. To bump the
  pin, the engine commit must exist on GitHub first: push it in the
  Octopus repo, then `git -C octopus fetch origin && git -C octopus
  checkout <sha>` and commit the updated gitlink here.

## Module

One **Octopus** module = the whole instrument (56 HP panel). **Up to 4
active independent instances per patch** — each module gets its own engine
with independent globals, threads and state, so several Octopuses play
separate patterns side by side. Deleting a module stops its engine and
releases the slot; adding another module loads a fresh DSO copy. A 5th
active module shows *no free engine slot* until one is deleted.

- **Panel** — the control surface as on the web GUI: per-track rows
  (MIX rotary, attribute button, 16 step pads, mutator button, attribute
  rotary), mix strip, the circle (zoom/transport/scale/chords/BigKnob),
  TPO rotary. LEDs render the MIR 1:1 with the web GUI.
  Click pads to toggle steps; drag across pads to paint; drag knobs
  vertically or scroll the mouse wheel like the web GUI rotaries.
- **Per-track outputs** — GATE / PITCH / VEL port triplets for each of
  the 10 tracks (columns right of the matrix, aligned with the track
  rows). Notes are routed to tracks by the track's MCH channel; on a
  fresh engine the plugin assigns channels 1-10 automatically. Tracks
  sharing a channel produce identical CV (mirroring what a MIDI receiver
  on that channel would hear) — assign unique MCH for one voice per
  track.
- **Clock** — `CLK OUT` emits a 1 ms trigger per outgoing MIDI clock
  byte (24 PPQN). `CLK IN` accepts a clock/gate signal; set *Clock
  source: External* in the module's context menu first — then the
  sequencer follows the input pulses (tempo re-measured), like MIDI
  sync on the hardware. Pulses are sampled per audio block, so keep
  trigger widths above one block.
- **Right-click menu** — clock source, save engine state.
- **Patch save persists the engine state**: saving the Rack patch (and
  Rack's autosave on clean exit) writes each instance's state file, so
  sequences survive without the context menu. The firmware's own
  GRID+PGM gesture also saves.

## Semantics and limitations

- **Engine state is per instance**: slot 1 keeps the historical
  `<Rack user dir>/octopus_state.bin`; slots 2-4 write
  `octopus_state_2.bin` … `octopus_state_4.bin`. Each loads its own file
  at engine start.
- The sequencer **free-runs on its own clock** (tempo via TPO rotary /
  OSC) or follows `CLK IN` in External clock-source mode; it is never
  slaved to the Rack audio engine's transport.
- CV events are delivered at block granularity — jitter up to one audio
  buffer (a few ms). The `CLK OUT` train inherits this plus the engine
  sequencer thread's own jitter: without `SCHED_FIFO` (usually denied
  to desktop apps) the engine's clock bytes are best-effort, and two
  clocks landing in the same audio block merge into one output pulse.
- **Patch save/load does not capture engine state per patch**: every
  running instance saves its state file when you save the Rack patch,
  so two Rack patches using the same slots share sequencer state
  (whichever patch was saved last wins on reload).
- OSC UDP port **8000** listens only for the first instance (slot 1):
  external control surfaces and `octopus/tests/test_osc.py` drive instance 1.
  Later slots have no UDP listener.
- **Module deletion stops the engine and releases its slot**. Each new
  engine uses a fresh DSO inode; retired DSOs remain mapped for the
  process lifetime. Temporary DSO copies are unlinked after `dlopen`.

## Publishing to the VCV Library

Submission goes through an issue at
[VCVRack/library](https://github.com/VCVRack/library/issues): title = the
plugin slug (`Octopus`), body = the repo URL and the commit hash to
publish. For updates, bump `"version"` in `plugin.json`, tag with
`vX.Y.Z`, and comment the new hash on the same issue. VCV builds the
plugin from the submitted commit.
