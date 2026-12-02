# Roadmap: SMATRS on TheXTech-Lua (desktop, then Android)

Status as of 2026-11-05. Goal: play *Super Mario and the Rainbow Stars* (SMATRS,
an SMBX2 episode) on this engine, first on macOS, then on Android.

## Where we are

- Engine builds and runs on macOS arm64 (see `CLAUDE.md` for the fixes).
- `smbx2compat.lua` v0.1 loads (`[smbx2compat] loaded v0.1.0`).
- SMATRS level 1-1 loads, but its scripts stop immediately:
  - episode `luna.lua:2` — `getSMBXVersionString` is nil
  - `_scripts/smatrs/graphicalQuality.lua:22` — `Darkness` is nil
- ~~Blocker: Lua errors during `onLoop` kill the process~~ — fixed 2026-11-04
  (Phase 0 below).
- **SMBX2 core mode boots** (Phase 1, 2026-11-04): with SMBX2's data folder
  installed, each level runs SMBX2's own `main.lua` and libraries unmodified
  on our emulated LunaLua host (`smbx2compat/core/`). On `smoke/bonus1` all of
  `main.lua` and `__onInit` complete (lunabase, characters, NPC AI, the level's
  own `luna.lua`), and per-frame events fire. What's left is runtime gaps,
  logged as `[smbx2core] missing: ...`.

## How big SMATRS is (measured)

| What | Count |
|---|---|
| Lua files / lines | 939 / ~270,000 |
| SMBX2 built-in libraries it requires | ~50 (`npcManager`, `blockManager`, `textplus`, `lib3d`, `handycam`, `particles`, `darkness`, `ext/easing`, `vectr`, `rng`, ...) |
| API uses | `vector` 4.8k, `Routine` 2.8k, `Graphics` 1.9k, `Misc` 1.5k, `Color` 1.5k, `mem` 1.4k, `SFX` 1.3k, `NPC` 1.1k, `Shader` 141 |
| `mem()` addresses | 16 global, 92 object offsets (SMATRS alone; the SMBX2 libraries add more) |
| Shader files | 189 |
| Custom NPC/block Lua (`npc-N.lua`) | 62 |
| Highest IDs used | NPC 780, block 1283, BGO 751+ |
| Engine limits | SMBX2's since 2026-11-04: 1000 NPC, 2000 block, 1000 BGO and effect types (`src/global_constants.h`; were 306 / 702 / 200 / 200) |

## Strategy decision (recommended)

**Run SMBX2's real built-in Lua libraries on an emulated LunaLua core**, rather than
hand-writing replacements in the shim.

- About 50 libraries and 270k lines of episode code can't be re-implemented by hand,
  and every re-implementation drifts from SMBX2's behaviour.
- Most of SMBX2's built-in libraries are themselves Lua (`npcManager`, `vectr`,
  `rng`, `textplus`, `ext/*`, ...). Once `require` finds them, they come for free.
  What they need underneath is LunaLua's **C++ API surface**: `mem()`, the object
  classes (`NPC`, `Block`, `Player`, ...), `Graphics.glDraw`, `Shader`, `Misc`,
  events and the input/text/audio functions.
- TheXTech already has SMBX 1.3 memory emulation (`src/script/luna/mememu.cpp`,
  `GetMem`/`MemAssign` for globals, `Player_t` and `NPC_t`, ~300 mapped offsets).
  That is the natural backend for `mem()`.

So `smbx2compat.lua` turns into the *LunaLua core layer*: thin Lua over new C++
bindings. The current hand-written NPC/Player wrappers get replaced as the real
classes land.

**Where the boundary is (confirmed 2026-11-04).** SMBX2's built-in scripts are in
`../TheXTech-data/smbx2/SMBX2 + SMATRS/data/scripts/` (858 files, ~175k lines;
graphics in `data/graphics/`). SMBX2 boots from `scripts/base/engine/main.lua`.
Only **17 files, `scripts/base/engine/ffi_*.lua`** (`ffi_npc`, `ffi_block`,
`ffi_player`, `ffi_graphics`, `ffi_mem`, `ffi_events`, `ffi_misc`, ...), talk to the
game: they `ffi.load("LunaDll.dll")`, call its `LunaLuaGet*` exports, and cast
raw SMBX memory. Everything above them is plain Lua. So the core layer = our
own replacements for those 17 files (same Lua-facing API, backed by TheXTech via
luabind/`mememu`), loaded in their place by a `require` redirect, plus whatever
`main.lua` expects from the host. Phases 1–2 below are mostly "port these files".

## Phases

### Phase 0 — Fix the `onLoop` error crash (blocker) — DONE 2026-11-04

Cause: our catch sites called `lua_pop` after `luabind::error`, whose constructor
had already popped the message, so every caught error popped one extra stack slot
and eventually wrecked LuaJIT's frame chain. Not an arm64 unwinding problem. The
error itself came from the shim comparing two luabind userdata with `~=` (no
`__eq`). Fixed both; engine errors now carry tracebacks and log once; checked with
`smoke/errtest.lvlx`. Original plan, kept for reference:

- Reproduce with the smoke level (`../TheXTech-data/smoke/bonus1.lvlx`, harness
  `luna.lua`). Run under `lldb`, break on `exit` / `lj_err_throw`.
- Find which `lua_State` raises the error and what its `cframe` is.
  Hypotheses: (a) luabind invokes or raises on a coroutine's `lua_State`
  (`Routine` uses coroutines); (b) arm64 external (DWARF) unwinding misses a frame
  through luabind/C++; (c) a Debug-only LuaJIT build flag mismatch.
- Rebuild LuaJIT with `LUA_USE_APICHECK`/`LUA_USE_ASSERT` to catch API misuse.
- Also: make the shim's `callSafe` use `xpcall` + `debug.traceback`, so script
  errors show where they came from.
- Done when: a deliberate `error()` in `onTick`/`onDraw` is logged and the game
  keeps running.

### Phase 1 — SMBX2 built-in libraries and the loader

Goal: run SMBX2's real `scripts/base/engine/main.lua` unmodified, with our own
versions of only the files that talk to `LunaDll.dll`.
Done when: SMATRS 1-1 runs all its scripts with rendering-heavy calls stubbed, and
the missing pieces are listed in the log.

**Survey (2026-11-04).** `S` = `../TheXTech-data/smbx2/SMBX2 + SMATRS/data/scripts`.

*Host contract.* What LunaLua's C++ side does, which our engine must now do:
1. Create host globals, then run `S/base/engine/main.lua` in `_G` (once per Lua
   state). Needed before/while it runs: `getSMBXPath()` (data root; main.lua
   appends `/scripts/...`), `isOverworld` (bool), and the C++-made tables that Lua
   files only *extend*: `Misc`, `Level`, `DBG`, `CaptureBufferFuncs`, plus
   `Graphics`, `Text`, `Audio`, `SFX`, `console` (`console:println`), `Native*`,
   `Shader`, `CaptureBuffer` (counts of use in `base/engine/`: Graphics 238,
   Misc 187, NPC 140, Block 128, Player 89, getSMBXPath 45, Text 41, Level 31).
2. At level load: `__onInit(episodePath, lvlName)`. episodePath ends with a
   separator; lvlName like `"1-1.lvlx"`. It builds the level folder as
   `episodePath .. lvlName_without_ext .. "\\"` (Windows separators!).
3. Each engine event: `__callEvent(eventObj, args...)`. `eventObj` fields:
   `eventName`, `directEventName` (`""` → `eventName.."Direct"`), `loopable`,
   `cancellable` (+ `cancelled` read back). See `main_events.lua:260`.
4. Each frame: `__doEventQueue()` (also runs classic SMBX events).

*Boot order inside main.lua.* `lockdown.lua` via `dofile` → `require.lua` via
`loadfile` (all later file reads go through `io.readFile`, which lockdown
defines) → JIT options → `main_events` → `constants`, `type`, `ffi_mem`,
`ffi_misc`, `ffi_graphics`, `ffi_player`, `ffi_camera`, `ffi_legacyrng`, then
(levels only) `ffi_npc`, `ffi_bgo`, `ffi_warp`, `ffi_block`, `ffi_liquid`,
`ffi_layer`, `ffi_section`, `ffi_level`, `ffi_events`, `ffi_customparams`.
`__onInit` then loads `defines`, `uservar`, `lunatime`, `rng`, `debugtools`,
`classExpander`, `pAnim`, `color`, `vectr`, `transform`, `sprite`, `colliders`,
`particles`, `routine`, `explosion`, `timer`, `base/game/savedata`,
`checkpoints`; core: `testmodemenu` (only if `mem(0x00B2C62A, FIELD_WORD) == 0`),
`dbg`, `classicevents`, `profiler`; `npcconfig_core`, `blockconfig_core`; then
code files: `base/game/lunabase.lua`, episode `luna.lua`, level `luna.lua`,
`lunadll.lua`, `lunaworld.lua` (maps: `map.lua`, `lunaoverworld.lua`).
So `getSMBXVersionString`, `Darkness`, etc. come for free once this runs.

*Files that call `LunaDll.dll`* (must be replaced): `lockdown`, `ffi_mem`,
`ffi_misc`, `ffi_graphics`, `ffi_player`, `ffi_npc`, `ffi_block`, `ffi_bgo`,
`ffi_layer`, `ffi_legacyrng`, `ffi_customparams` (all in `base/engine/`), plus
`testmodemenu` (skip: test mode only) and `legacy/fade`, `legacy/smb3goalcard`
(legacy, check if SMATRS uses them). `ffi_camera`, `ffi_section`, `ffi_warp`,
`ffi_liquid`, `ffi_level`, `ffi_events`, `ffi_utils` don't load LunaDll; try
them unmodified once `mem()` works. Plain `ffi` (`ffi.new`, as in `ext/lpeglj`)
works in our LuaJIT.

**Plan.**
1. Engine: an "SMBX2 core" mode in `xtech_lua_main.cpp`. When an SMBX2 scripts
   folder is configured (decide: CLI flag / env var / folder in the asset pack),
   define `getSMBXPath`/`isOverworld`, run `main.lua` instead of the v0.1 shim,
   call `__onInit` at level load, `__doEventQueue` from `onLoop`, and turn the
   fork's hooks into `__callEvent` event objects. Keep the shim as the fallback.
2. Redirect: our `lockdown.lua` replacement (main.lua `dofile`s it by path, so
   the host wraps `dofile`, or `getSMBXPath` points at an overlay) implements
   `io.readFile`/`readFileLines`/`exists`/`writeFile` with plain `io`, and maps
   `.../base/engine/<name>.lua` to `smbx2compat/core/<name>.lua` when we have one.
   Normalize paths: backslashes → `/`, and **case-insensitive lookup** (SMBX2 requires
   `classExpander`, `pAnim` but ships `classexpander.lua`, `panim.lua`; macOS
   forgives this, Android's filesystem won't).
3. Replacement files in `smbx2compat/core/`, starting as stubs that log what's
   missing, filled in over `xtech_*` bindings. Host tables (`Misc`, `Level`,
   `Graphics`, `Text`, ...) as Lua over `xtech_*` first.
4. Iterate with `smbx2compat/run-level.sh` on `smoke/bonus1.lvlx`, then
   SMATRS 1-1: run, read the first error, fix, repeat.
5. Reference: LunaLua's C++ source, cloned (read-only, nothing from it is run)
   to `../TheXTech-data/reference/LunaLua` (WohlSoft/LunaLua `eef9a51`, 2025-06):
   - `LunaDll/LuaMain/LunaLuaMain.cpp`: `CLunaLua::init` (line ~178) loads
     `main.lua` and calls `__onInit`; `bindAll()` (~627) registers every C++
     global (`mem`, `Native.getSMBXPath`, `Text`, `Graphics`, `Misc`, classes);
     `isOverworld` (~585); `__doEventQueue` per frame (~1586).
   - `LunaDll/LuaMain/LuaProxyFFI.cpp`, `LuaProxyFFIGraphics.cpp`: the 127
     `LunaLuaGet*`/FFI exports the `ffi_*` files call. Our replacements mirror
     these signatures in meaning, backed by `xtech_*` bindings.
   - `LunaDll/LuaMain/LuaProxy.h/.cpp` + `LuaProxyComponent/`: the C++ side of
     each API; `LunaLuaMain.cpp` event objects for `__callEvent`.


**Progress (2026-11-04).** Steps 1–3 done; step 4 started on `smoke/bonus1`.
- Engine: `xtech_lua_main.cpp` core mode (`findSmbx2Core`, `loadSmbx2Level`).
  It turns on when `<assets>/smbx2/scripts/base/engine/main.lua` and
  `<assets>/scripts/smbx2core/boot.lua` both exist; `SMBX2COMPAT_MODE=shim`
  forces the old shim. Like LunaLua, every level gets a **fresh Lua state**.
  New bindings: `xtech_misc_resolveFileCI`, `xtech_mem_get/set` (mememu
  globals), `xtech_misc_clock`, `xtech_misc_imageSize`, `xtech_misc_imagePixels`,
  `xtech_misc_listDir`, `xtech_misc_set/getGameData`.
- `core/boot.lua`: host globals, one file resolver (backslashes, case-insensitive
  names via `DirListCI`, `override/` files, `patches.lua` source edits), runs
  `main.lua`, maps engine frames to `onStart`/`onLoop`/`onInputUpdate`/`onTick`/
  `onTickEnd`/`onDraw`/`onDrawEnd`/`onExitLevel`/`onExit`.
- **Changed from the plan:** instead of rewriting the `ffi_*` files, `ffi.load(
  "LunaDll.dll")` returns `core/lunadll.lua`, a Lua table of the DLL's exports, so
  SMBX2's own `ffi_*` files run as-is. Only `lockdown.lua` and `ffi_mem.lua` are
  replaced (`core/override/base/engine/`). C++-side host tables are `core/host.lua`,
  C++ classes (`Animation`, ...) `core/classes.lua`, constants `core/constants.lua`.
- **Virtual `C:` drive:** SMBX2 tests "absolute path?" with a drive-letter match
  in many files, so script-visible paths are `C:/Users/...` and the resolver drops
  the `C:`. No per-file patches needed for that.
- **LuaJIT in Lua 5.2 mode:** SMBX2 code needs it (empty statements, e.g.
  `lunatime.lua:57`), so LunaLua's LuaJIT must have `LUAJIT_ENABLE_LUA52COMPAT`.
  Ours now does too (`cmake/library_luajit.cmake` + `smbx2compat/luajit.patch`).
- Extracted `data/sound`, `data/music`, `data/costumes` from the bundle too
  (scripts load sounds from there).

*Still failing on bonus1 (each logged once):* `LunaLuaGetNpcCustomParams` and the
other custom-params exports; `editorevents` (`beatTimer`); `audiomaster` (sound
objects); `Player` fields (`_ptr` nil: object memory); drawing (`FFI_TextDraw`,
`Graphics.drawImage`). Object memory reads/writes return 0 (Phase 2), and the NPC
and block property tables (`npc-n.txt` config) point at address 0 until then.

*Done in the next round (2026-11-04):*
- **Custom params.** Blocks, BGOs and NPCs keep their level-file JSON in a new
  `CustomParams` field (an index into `g_objectCustomParams`, so it survives
  TheXTech's post-load sorting); level and section params are kept too.
  `xtech_misc_customParams` hands them to `core/extrasettings.lua`, a port of
  LunaLua's config-pack defaults merge (`config_manager.cpp`), reading
  `PGE/configs/SMBX2-Integration` (its .ini/.json files were extracted from the
  bundle) and `scripts/extra-settings`.
- **SMATRS 1-1 boots in core mode** and runs its episode scripts; it first
  segfaulted on `LunaLuaAlloc` returning nothing (now LuaJIT buffers kept
  for a frame). `run-level.sh` force-kills a game stuck in its crash dialog.
- **Phase 2 started: object memory.** `xtech_mem_get/set` answer the pointer
  globals for players (`0x00B25A20`), NPCs (`0x00B259E8`), blocks (`0x00B25A04`)
  and BGOs (`0x00B259B0`) with made-up base addresses (`0x10000000`... in
  `xtech_lua_bindings.cpp`) and map `base + idx*size + offset` to the object
  through mememu. New in mememu: `BlockMemory`, `BackgroundMemory`, NPC `0x64`
  (generator) and globals `qScreen`/`selSave`. Character templates
  (`Player(1000+id)`) are our own `Player_t` copies. MemEmu log warnings went
  from ~34,000 to ~100 per 15 s run.

*Where bonus1 and SMATRS 1-1 stand:* both run without crashing; the two
remaining script errors are `PlayerSettings` (a LunaLua class: per-character
hitboxes, grab and sprite offsets) and `darkness.lua` reading NPC/BGO config.
1-1 also has 863 objects with SMBX2-only IDs, which the engine resets to ID 1
on load (Phase 3).

*Done in the third round (2026-11-04), all in `xtech_lua_bindings.cpp` unless noted:*
- **Type arrays** (`s_memTypeArrays`): SMBX's per-type arrays behind pointer
  globals: the 40 NPC config arrays (`NPCWidth` ... `NPCFrameStyle`, onto
  `NPCTraits`), the block ones (`BlockIsSizable`, slopes, sizes, frames, lava,
  ...), `BackgroundFence`, camera X/Y, section tables (bounds, music,
  background, wrap, underwater, ...), `iBlock`, the event queue delays, tile/
  scene/level frames. LunaLua's extended NPC/block properties
  (`Misc.__getNPCPropertyTableAddress`) are plain storage. IDs past the engine's
  limits (SMBX2 goes to 1000 NPCs / 2000 blocks / 1000 BGOs) are storage too, so
  `npc-N.txt` values for SMBX2's own NPCs read back.
- **`PlayerSettings`** (`core/classes.lua`) over `Physics.PlayerWidth/Height/
  DuckHeight/GrabSpotX/Y` and `PlayerFrameX/Y`. This was what stopped
  `lunabase.lua` at line 6, and with it `bgoconfig` (the `darkness.lua` error).
- **Struct arrays without a mememu emulator** (`MemField` tables): layers,
  events (SMBX2's `ffi_events.lua` layout, stride 0x588, which is 8 bytes off
  LunaLua's `Types.h`), warps, water, cameras (`vScreen`), the event queue
  (`NewEvent`) and section music paths.
- **`mem()` strings**: `xtech_mem_getString/setString`. Object fields map
  layer/event names onto TheXTech's indexes (`FindLayer`/`FindEvent` + the
  `syncLayers_*` call); globals come from mememu (`GetMemString`). A string
  field read as a DWORD gives 0 when empty, which `ffi_layer.lua` relies on.
- mememu: `LevelMacro` (win state), `ScreenShake` (writes shake the screen),
  `ClearBuffer`, `selWorld`, `GoToLevel`, `iBlocks`, checkpoint and file-name
  strings; `0xB2D710` is now `newEventNum` (it was mapped to `numEvents`, which
  SMBX doesn't store); NPC `Special`..`Special5` take doubles without warnings.
- **Block queries through the quadtree.** SMBX's block lookup
  (`FirstBlock`/`LastBlock`) has no TheXTech equivalent, so it spans all blocks;
  `Block.iterateIntersecting`/`getIntersecting` would then scan all ~14,000 of
  1-1's blocks per call (~5 calls a frame, ~20 ms/frame in Debug). `patches.lua`
  points them at `xtech_block_queryIntersecting` (the engine's block quadtree +
  SMBX2's own overlap test): ~0.03 ms per camera-sized query, identical results.
- Compromises: the sizable list is rebuilt from the engine when its length is
  read; NPC traits TheXTech derives from the ID (`isyoshi`, `isshoe`, ...) are
  read-only; water `Buoy` reads 0.

*FileFormats round (2026-11-04).* SMBX2 runs every library's `onStart` in one
loop (`main_events.lua`), so one error there skips every handler after it.
That, not missing data, is why SMATRS never made `section.darkness` or its
per-section BGO lists: `editorevents.lua`'s `onStart` failed first. Fixed, in
the order they surfaced:
- **`FileFormats`**: `script/src/xtech_lua_fileformats.cpp` reads level,
  world and `npc-N.txt` files with PGE into tables with LunaLua's field names
  (`LuaProxyFileFormats.cpp`); `core/host.lua` resolves paths, decodes custom
  params with SMBX2's JSON library and adds the enums. `getLevelData()`
  rereads the current level file (LunaLua keeps it in memory). Our PGE names
  physics-zone types 6/7 and 13/14 differently; the enums use LunaLua's names.
- **Collision groups** (`core/lunadll.lua`): LunaLua's `CollisionMatrix` plus
  the newer name layer SMBX2 expects (`...AssignGroup`, `...GetGroupFromIndex`,
  `...GetGroupsCollide`, ...). Only scripts see it; the engine's own
  collisions don't consult it yet.
- **Shaders** compile in the engine since the shader round (below). One that
  doesn't compile here still reports success, with uniforms/attributes read
  from its GLSL declarations (`darkness.lua` errors without a uniform list),
  and is drawn without.
- **`inputConfig1`/`inputConfig2`** (`core/classes.lua`): keyboard, SMBX's
  default keys. TODO: from TheXTech's control profiles.
- **`NPC.spawn`**: SMBX2 builds it on the C++ class it finds as `NPC`
  (`LegacyNPC.spawn`); `core/classes.lua` provides that, backed by
  `xtech_npc_spawnLegacy` (a blank NPC, as LunaLua's). IDs past 306 spawn as 1,
  like the level loader.
- **`triggerEvent(name)`**: LunaLua's legacy global for level events
  (`xtech_event_triggerLevelEvent`, queued with the engine's `TriggerEvent`).
  The v0.1 shim's `triggerEvent` uses autocode events instead.
- **Layers**: `LunaLuaShowLayer`/`LunaLuaHideLayer` (`xtech_layer_show/hide`).
- Writes to `<SMBX>/logs/` (debugtools' warning list) go to TheXTech's log
  folder (`__xtech_logsDir`); TheXTech prunes old logs there.

*Audio round (2026-11-04).* TheXTech plays sound through MixerX, the same
mixer library LunaLua uses, so LunaLua's `Audio` namespace
(`LuaProxyAudio.cpp`) maps onto it almost call for call:
- **`script/src/xtech_lua_audio.cpp`** registers it as `xtech_lunaAudio`
  (plain Lua C API); `core/host.lua` builds `Audio` from it and only resolves
  file paths (LunaLua's `getSfxPath` order, cached per path).
- **Sounds**: `SfxOpen` returns a `Mix_Chunk` userdata with `allocated`,
  `alen` and `volume`, which `audiomaster.lua` checks before playing
  anything. Chunks are cached by path and freed with the Lua state. With
  sound off there is no mixer to load into, so a silent chunk stands in.
- **`SFX.play` objects**: `SfxPlayObj*` return a `PlayingSfxInstance`
  (`SetPanning`, `Volume`, `IsPlaying`, `Stop`, ...). The engine counts
  finished channels (`SoundScript_ChannelFinishCount`), so a handle stops
  controlling its channel once the channel goes to another sound.
- **Music**: scripts share the engine's music stream, as in LunaLua.
  `MusicOpen`/`MusicPlay`/position/speed/tempo/tags/loop points work on
  `g_curMusic`; `SeizeStream` makes the engine leave a section's music alone
  (`StartMusic`/`StopMusic`/`FadeOutMusic` return early); `MusicVolume`
  overrides the engine's levels (the player's music volume setting still
  scales it). Level unload releases seizes and overrides (`SoundScript_Reset`).
- **`Audio.sounds[A].sfx` / `.muted`**: per-sound overrides and mutes in
  `PlaySfx_Blocking`, kept in atomics (it runs on the SFX thread).
- **`MusicChange`**: sets the section's music and restarts it if player 1 is
  there; absolute custom-music paths now work in `StartMusic`.
- **Episode `sounds.ini`**: SMBX2 episodes leave extensions off and name
  stock sounds by file name alone (`file="player-slide"`). TheXTech loaded
  none of SMATRS's 91 sounds; it now tries LunaLua's extensions and then its
  own sound folder (`resolveSfxFile` in `sound.cpp`).
- **Type writes**: a `mem()` write giving a block, NPC or BGO a type past the
  engine's limits (SMATRS turns a block into 756) now writes 1, as level
  loading does, logged once per ID. It crashed on a range check (Jake hit
  it too). The sizable-block scan behind `sBlockNum` checks the range as well.
- Testing: `XTECH_AUDIO=dummy smbx2compat/run-level.sh ...` keeps sound on but
  sends it to SDL's silent dummy device, so the mixer paths run quietly. A
  probe showed SMATRS's `music.lua` opening `Ocean.ogg`, its position
  advancing in real time and its volume changing; a sound object reported
  playing, then finished.

*Drawing round (2026-11-04).* SMBX2's draws now reach the screen, between the
engine's objects where SMBX2 puts them:
- **Draw queue** (`script/src/xtech_lua_draw.cpp`, header
  `script/include/xtech_lua_draw.h`): `FFI_GLDraw`, `FFI_ImageDraw`,
  `FFI_TextDraw` and `LunaLuaAlloc` are C functions that `core/lunadll.lua`
  calls through the FFI (`__xtech_ffi*` pointers). Each draw is queued with
  its priority and the camera being drawn (LunaLua's `Renderer`), and cleared
  after each rendered frame. `glDraw` vertex arrays are malloc'd and freed by
  the queue, as in LunaLua; strips and fans become triangle lists; SMBX2's
  premultiplied vertex colours become straight alpha (the engine's blending).
- **Priorities**: LunaLua draws everything below priority p where SMBX's
  renderer reaches p (`RuntimeHookGeneral.cpp`: -95 back BGOs, -90 sizables,
  ... -25 players, ..., 5 HUD). `gfx_update.cpp` calls `SMBX2_DRAW_BELOW` right
  after switching to the matching draw plane, so it works with any draw order.
- **Events**: `onCameraUpdate` (every camera), `onDraw`, then per camera
  `onCameraDraw` and `onHUDUpdate`/`onHUDDraw`, in LunaLua's order. These were
  never sent before, which is why backgrounds, BGOs and sizables (drawn from
  `onCameraDraw`) were missing.
- **Take-overs**: SMBX2's `paralx2`, `betterbgo` and `sizable` switch the
  engine's backgrounds, BGOs and sizable blocks off and draw them in Lua; the
  render flags now do that (`xtech_gfx_setVanilla`), as does
  `FFI_GraphicsActivateHud` (TheXTech's `gSMBXHUDSettings.skip`).
- **Images** are engine pictures (`xtech_gfx_imageLoad`), shared per file and
  freed with the level's Lua state.
- **Renderer**: `XRender::renderTriangles` (textured triangles with per-vertex
  colour); only the OpenGL renderer implements it (no-op elsewhere).
- **Screen size**: SMATRS asks for a 960x540 framebuffer
  (`FFI_GraphicsSetMainFramebufferSize`); it now sets the engine's internal
  resolution at the script config level, which the next level's config
  rebuild clears. Before, 1-1 played in the corner of a 1280x720 screen.
- **Testing**: `SMBX2COMPAT_SHOTS=300,900` saves those frames as
  `smbx2shot-N.png` in the log folder (macOS keeps the engine's own
  screenshot folder out of reach of a shell).
Not drawn after this round: sprite overrides (`Graphics.sprites.block[id].img
= ...`; SMATRS's camera zoom and block 760 use them). Shaders, capture
buffers, points and lines came in the shader round, sprite overrides in the
sprite override round.

*Shader round (2026-11-04).* SMBX2's shaders and capture buffers work:
- **Translation** (`core/glsl.lua`): SMBX2 writes GLSL 1.20 for LunaLua's
  OpenGL 2.1 compatibility context, using fixed-function built-ins the
  engine's context lacks (macOS: OpenGL 4.1 core; Android: ES). They become
  `xt_*` attributes/uniforms the engine sets (`gl_Vertex` -> `xt_Vertex`,
  `gl_TexCoord[0]` -> `xt_TexCoord0`, `gl_ModelViewProjectionMatrix` ->
  `xt_MVP`, ...), plus `attribute`/`varying` -> `in`/`out`, `texture2D` ->
  `texture`, `gl_FragColor` -> an output. Names later GLSL reserves get an
  `xt_r_` prefix (SMATRS's backgrounds have a uniform called `textureSize`);
  lunadll.lua reports them by their own names. The engine picks the dialect
  (`xtech_gfx_shaderHeader`): `#version 330` on desktop, `300 es` or `100` on
  ES. Every shader SMATRS 1-1 uses compiles on the Mac.
- **Variables** come from GL (`glGetActiveUniform`/`Attrib`), shaped like
  LunaLua's `GLShaderVariableInfo` (id = location, `name[0]` for arrays).
- **Script draws** (`src/core/render_script.h`, `render_gl_script.cpp`): a
  draw with a shader, into or from a capture buffer, or of points/lines runs
  as its own GL draw, like LunaLua's `GLEngineCmd_LuaDraw`: the engine's
  queued draws are drawn first, then this one, with LunaLua's premultiplied
  blending and no depth test. Extra samplers (`silhouetteImage`, a capture
  buffer as a uniform) get texture units 6+ (the engine's use 0-5). Draws
  without a shader that need this path use SMBX2's `standard.vert/frag`.
  Everything else still joins the engine's batches.
- **Premultiplied alpha**: SMBX2's images load premultiplied
  (`StdPictureLoad::premultiply`), as LunaLua's do, so shaders see what they
  expect. Batched draws of them use a program that converts back to the
  engine's straight alpha (`m_program_premultiplied`).
- **Capture buffers** are framebuffers with top-down rows like the game
  buffer, so `gl_FragCoord` and texture coordinates match LunaLua.
  `captureAt` copies the camera's view at its priority, `clear` clears at
  its priority, `glDraw{target = ...}` draws into one. A buffer stays bound
  across consecutive draws into it.
- 1-1 now shows the shaded sunset sky, sand and water layers, Mario in his
  palette colours, the foreground water and the music-name box text.
- Not done: `Graphics.redirectCameraFB` (done in the camera redirect
  round, 2026-11-05), depth buffers as samplers, clip planes, double-precision
  uniforms. On ES, SMBX2's shaders will also need int -> float conversions
  added (desktop GLSL converts implicitly, ES doesn't): Phase 7.

*Where bonus1 and SMATRS 1-1 stand now:* no script errors in SMATRS 1-1 (sound
on, dummy or off); bonus1 has its two old ones, `ffi_graphics.lua:1598`
(`img` type) and `npc-21.lua:42`, plus `HUDOverride.lua:733`, which follows
from the first (bonus1's own `onDraw` error skips HUDOverride's `onDraw`, as
it would in LunaLua). No unknown `mem()` addresses. 1-1 draws its HUD,
shaded parallax backgrounds, BGOs, sloped ground, player palettes, screen
effects and music box at 960x540.
Other logged gaps: window (`LunaLuaSetWindowTitle`/`Icon`, `IsFullscreen`),
`LunaLuaBlocksTestCollision`, `Misc.loadCharacterHitBoxes`/
`registerCharacterId`, rumble, controller power level.
Checked by ear 2026-11-04 (Jake): SMATRS 1-1's sound works.

*Sprite override round (2026-11-04).* `Graphics.sprites.<category>[id].img =
image` now changes what the engine draws, as LunaLua's
`ImageLoader::OverrideByName` does:
- `SpriteOverride_Set` (`src/load_gfx.cpp`) works like the per-level custom
  graphics loader: the slot's texture (`GFXBlockBMP[id]`, `GFXNPCBMP`,
  `GFXEffectBMP`, `GFXBackgroundBMP`, `GFXBackground2BMP`, Yoshi and the five
  characters' power-up sheets) moves into a backup, and the override's file
  loads in its place. `nil` restores it; `ClearLevel` -> `UnloadCustomGFX`
  restores every one before the engine's own custom graphics unwind. Effects
  also get their frame size from the new image, as `loadCGFX` computes it.
- The engine loads its own copy of the file, straight alpha like its other
  sprites, so the premultiplied copy scripts draw with stays as it is.
- lunadll.lua's `FFI_SetSpriteOverride` splits `block-760` into category and
  ID. Overrides of IDs past the engine's limits (Phase 3) and of categories
  the engine has no sprite for (`hardcoded-*`) are kept for scripts and
  logged once.
- In 1-1: `animationPal` hides the engine's Mario and Peach sheets (it draws
  the player itself, so before this the engine drew a second Mario under
  it); `customCamera` hides its camera-zone block (694). Block 760's lock
  image and the badge effect's flipped image use the same path.
- Also: `player:harm()` / `player:kill()` (`Misc._playerHarm`/`_playerKill`)
  call the engine's `PlayerHurt`/`KillPlayer`, as LunaLua calls SMBX's; they
  were stubs, so SMATRS's custom enemies couldn't hurt Mario.
- Found while testing: `Level.exit()` does nothing yet. It writes SMBX's
  mode flags (`0xB2C5B4` episode mode, `0xB2C620` level mode, `0xB2C5D4` win
  type), which `mem()` doesn't emulate (logged as `MemEmu: Unknown ...`).
  Other `Misc` stubs that change the game: `npcToCoins`, `doPOW`,
  `doPSwitch`/`doPSwitchRaw`, `doBombExplosion`, `_npcHarmCombo*`,
  `_npcCollect`.

*ID and collision group round (2026-11-04)* (Phase 3's first half):
- The engine takes SMBX2's limits (LunaLua's `MAX_ID`s): 2000 block types,
  1000 NPC, BGO and effect types (`src/global_constants.h`). SMATRS's
  levels use up to block 1383, NPC 999 and BGO 923, and its effects go to
  975. Nothing in a level or a `mem()` write becomes ID 1 any more, and
  `NPC.spawn` takes LunaLua's 1-1000.
- Three ranges clashed: TheXTech's own NPCs 301-306 (power-ups and the flag
  exit; SMBX2's are Thwimp, Blurp, Torpedo Ted, ...), its conveyor blocks
  701/702 and its generic NPC death effects 149/150 (SMBX2's engine effects
  go to 161). They moved to 1001-1006, 2001/2002 and 1001/1002. Only the
  NPCs appear in files: `src/main/smbx2_ids.h` maps 301-306 to 1001-1006 in
  levels, the editor's level writer and saves when SMBX2's data isn't
  installed, and their images and `npc-N.txt` keep the 301-306 names.
- With SMBX2's data installed, default block/NPC/BGO/effect/background2
  sprites come from SMBX2's `graphics/` folders first (it has its own
  versions of 44 NPCs, 198 blocks and 22 effects that the asset pack also
  has), then the asset pack. Character and Yoshi sheets still come from
  the asset pack (SMBX2's go with its own hitbox files).
- Collision groups reach the engine. LunaLua's extended fields
  (`noblockcollision`, `nonpccollision`, `collisionGroup`; players'
  `nonpcinteraction`, `noplayerinteraction`) now live in the engine:
  inside `NPC_t`/`Block_t`, so they move when the engine moves an object,
  and in an array for players. The arrays SMBX2's `ffi_*.lua` index are
  structs as wide as a whole engine object (built from
  `__xtech_extendedFields`). `src/main/smbx2_collision.h` has the checks,
  placed where LunaLua hooks SMBX: NPC-NPC, held NPC-NPC, NPC-block (an NPC's
  stand-in block uses the NPC's group), player-block, player-NPC and
  player-player. lunadll.lua keeps the group names and copies each
  `Misc.groupsCollide` flip into the engine. `smoke/collisiontest.lvlx`
  checks a group falling through, no group landing, and a flipped pair.
- mememu: NPC `0xE8`/`0xEC` (animation timer and direction, Floats in SMBX)
  take floats without a warning; SMBX2's NPC scripts now run for real IDs,
  and those warnings had reached ~16,000 per 30 s. Block `0x52` (ShakeY)
  writes start the engine's bump (up or down, 6 or 12 px), as SMBX2's
  `Block:hit()` expects; `0x0A`/`0x54`/`0x64` writes from `Block.spawn` are
  accepted quietly.
- Not done: LunaLua's `noblockcollision` also turns off water physics and
  the "killed by a bumped block" check; only the block collisions honour
  it. Group reference counts don't drop when the engine removes an NPC, so
  an unused group name keeps its index until the level ends (harmless).

*Level flow and game actions round (2026-11-04)*:
- `Level.exit()` works. SMBX2 writes SMBX's globals: `0xB2C5D4` is
  `LevelBeatCode` (the win type a level exit unlocks paths with),
  `0xB2C5B4` is `LevelSelect` and `0xB2C620` `GameMenu`. In SMBX, setting
  `LevelSelect` stopped the level's frame loop; here, setting it in a level
  sets `EndLevel` instead, so the engine leaves through its usual level end
  (checkpoints, saves, `onExit`, clearing the level and its Lua state).
  `0xB2C59C` (`EndLevel`) is `Level.finish(0)`. The engine's end
  macros take `LevelMacroCounter = 1000` (`Level.finish` hurrying one).
- SMBX2's end states past SMBX's 7 (switch palace, flagpole, SMW orb) are
  run by its `endstates.lua`; TheXTech's own macro 8 is its flag exit.
  Those values are stored in `LevelMacro` past 1000, where the engine runs
  no macro, and read back as written.
- `Misc` game actions call the engine (`xtech_lua_bindings.cpp`, `LuaMisc`):
  - `npc:harm(type[, damage])` (`_npcHarmCombo*`): `NPCHit` with the dummy
    NPC 0 as the other side, as LunaLua does; the fire/ice/hammer harm
    types set the dummy's type. A damage argument replaces the damage of
    every hit (`g_npcHitDamage` in `npc_hit.cpp`, where LunaLua patches
    SMBX's 32 damage constants). Before this, `npc:harm()` did nothing.
  - `npc:collect(player)`: `TouchBonus`.
  - `Misc.npcToCoins()`: LunaLua's version, which asks SMBX2's
    `notcointransformable` property instead of the engine's list of IDs
    (SMATRS's star system calls it).
  - `Misc.doPOW()`: `PowBlock`. `Misc.doBombExplosion`: `Bomb` (SMBX2
    replaces it with its own `explosion.spawn` anyway).
  - `Misc.doPSwitchRaw` (SMATRS's respawn rooms): the engine's switch can
    stop the frame to run level events, so the request waits for
    `UpdateBlocks` and runs there with its own resume point
    (`PSwitchScript` in `blocks.cpp`). `Misc.doPSwitch` also sets the timer
    and music.
- Fixed: turning bricks back into coins crashed (`Layer[255]` assert) when
  the coin had no layer, which is normal for NPCs spawned by scripts in
  LunaLua; `blocks.cpp` now uses no layer offset for them.
- mememu: 32-bit reads of true/false globals are fine (SMBX2's default HUD
  reads `0xB2C89C` that way every frame; 900+ warnings per run).
- `smoke/actiontest.lvlx` checks each action and ends with `Level.exit()`.
- Not done: `NPC:toCoin()` / `toIce()` call LunaLua's C++ NPC class
  (`LegacyNPC(idx)`), which classes.lua doesn't have; `onNPCCollect` /
  `onNPCHarm` aren't sent from the engine yet (Phase 5).

*Camera redirect round (2026-11-05)*:
- `Graphics.redirectCameraFB(buffer, start, end)`: everything drawn to the
  camera from `start` to `end`, the engine's blocks, NPCs and players too,
  goes into the capture buffer (LunaLua's `GLContextManager` redirect stack).
  The draw queue gets `OP_REDIRECT`/`OP_UNREDIRECT` ops at the two
  priorities, nesting like LunaLua's stack; redirects end with each camera.
  `RenderGL::scriptRedirect` puts the capture buffer in `BUFFER_GAME`'s slot
  (framebuffer and texture), so the engine's own extra passes that rebind
  "the game buffer" (screen copies, lighting, multipass) follow it; a first
  version that only bound the buffer lost every draw after the first such
  pass. The buffer gets its own depth buffer (cleared per redirect) for the
  engine's opaque draws. The camera sits at the buffer's top-left, unscaled,
  as in LunaLua, so it matches the engine's coordinates for one unscaled
  camera only (split screen would need more).
- SMATRS's glowing moon (2-1 Warped Woods, `dynamicBackgrounds.lua`) now
  shows above the level's darkness.
- TheXTech reads SMBX2's section `darkness` settings for its own lighting;
  with SMBX2's `darkness.lua` also running, levels with darkness (1-1, 2-1)
  were darkened twice. The engine's lighting is off in core mode now.
- `playMusic(section)` (a LunaLua global; `Player:teleport` calls it) was
  missing; 2-1's start-up stopped at it.
- Not checked: 2-3, 2-5 and the badge screen, the other redirect users
  (they need playing to reach). Not done: clip planes.

*Performance round (2026-11-05)*: 1-1 went from ~6.6 to ~4.5 ms a frame
(Lua ~4.5 to ~2.5); details in the Performance track, steps 4-10. No
change in what scripts see, apart from the sizable list being rebuilt once a
frame instead of on every read.

*NPC objects round (2026-11-05)*:
- When the engine removes an NPC (`KillNPC`, `npc_kill.cpp`) it moves the
  last NPC into the freed slot. LunaLua then sends
  `onPostNPCRearrangeInternal(newIdx, oldIdx)` (0-based; its `NPCKillHook`),
  and `ffi_npc.lua` moves its NPC object, with `data` and `_settings`, to
  the new index and invalidates the removed one's. Core mode sent nothing,
  so after any removal the moved NPC's Lua object, data and settings were
  the removed NPC's. That was 2-1's box light error (NPC 217, a light, moved
  into slot 207). The engine now calls `xtech_lua_event_npcRearrange` ->
  boot.lua `__xtech_onNPCRearrange`. Not hooked: `npc.cpp:4927` and
  `npc_special_maybe_held.cpp:754` move or drop NPCs created that same
  moment, before a script could hold them (LunaLua doesn't either).
- `smoke/actiontest`'s flaky mushroom check was the test: two goombas
  spawned at tick 60 sometimes landed on the small player and killed them
  (tick ~78). They now spawn well to the left; 8 of 8 runs pass.
- Found, not fixed: P-switches. TheXTech compacts the block array when a
  P-switch turns blocks into coins (`blocks.cpp:1876`: `Block[A] =
  Block[numBlock]; numBlock--`). LunaLua patched SMBX to keep those slots
  instead (`runtimeHookPSwitchStartRemoveBlock` marks them destroyed;
  `runtimeHookPSwitchGetNewBlockAtEnd` reuses them and sends
  `onBlockInvalidateForReuseInternal(idx)`, which `ffi_block.lua` uses to
  drop its Block object and free-list entry). Here, after a P-switch,
  SMBX2's Block objects (and block `data`/`_settings`) can belong to other
  blocks. Fix: keep the slots in core mode, as LunaLua does, or send
  something that moves the objects like the NPC event. Done in the next
  round.

*P-switch block slots round (2026-11-05)*:
- In core mode `PSwitch` (`src/blocks.cpp`) now does what LunaLua's patches
  do. A block that turns into a coin keeps its slot: id 0, hidden, no
  layer, `Block_t::smbx2PSwitchFree` set (LunaLua's "Destroyed PSwitch
  Blocks" layer; nothing in SMBX2 reads that name). Switching off puts each
  returning block into the first such slot (`s_pswitchReuseSlot`, one
  forward pass per switch instead of LunaLua's scan per block), clears it,
  and sends `xtech_lua_event_blockReuse` -> boot.lua `__xtech_onBlockReuse`
  -> `onBlockInvalidateForReuseInternal(idx)` (1-based, as `BlockCache`).
  Only the switch-off direction reuses slots, as in LunaLua (patch at
  `0x9E3E54`). The classic-order re-sort at the end is skipped (LunaLua
  only marks blocks unsorted; `BlocksSorted` is unused since the
  quadtree). A script setting the block's layer (`Block:delete`,
  `Block.spawn`) clears the flag (`s_blockStringFields`), as a new layer
  name does in LunaLua. Outside core mode TheXTech still compacts.
- `smoke/actiontest` has a type-89 block and checks its Block object: kept
  (id 0, hidden, `data` intact) after switching on, invalid after switching
  off, and `Block(idx)` is the same block back at its place. 12 of 12 OK in
  3 runs; 1-1, 2-1, collisiontest unchanged.

*Engine events round (2026-11-05)*:
- Core mode now sends SMBX2 the events LunaLua sends from its SMBX hooks
  (`RuntimeHookHooks.cpp`, `RuntimeHookNpcHarm.cpp`), from the same places
  in the engine, and respects a cancel:

  | Event | Engine function | A cancel... |
  |---|---|---|
  | `onNPCKill` | `KillNPC`, top (after the resume switch) | clears `Killed`, NPC stays |
  | `onNPCHarm` | `NPCHit`, before the freeze and before the per-type logic | skips the hit |
  | `onNPCCollect` | `TouchBonus`, after its early returns | skips it |
  | `onBlockHit` | `BlockHit`, top | skips it |
  | `onBlockRemove` | `KillBlock`, top (also hidden blocks, as LunaLua) | skips it |
  | `onPOW` | `PowBlock`, top | skips it |
  | `onPlayerHarm` | `PlayerHurt`, after its "can't be hurt now" returns | skips it |
  | `onPlayerKill` | `PlayerDead`, top (fixed 2026-11-05; was `KillPlayer`) | skips it |
  | `onWarpEnter` | `checkWarp`, once the player can warp | no warp |
  | `onEventDirect` | `ProcEvent_Safe`, first entry | the event (and what it triggers) doesn't run |
  | `onWarp`, `onSectionChange` | warp exits (instant, pipe, door) | not cancellable |

  Only the main event comes from the engine. SMBX2's `main_events.lua`
  turns the indices into objects and sends `onPostNPCKill` etc. itself.
  `onEvent` is queued for the next frame, as LunaLua's loopable events are.
  Plumbing: `xtech_lua_event_smbx2*` (`script/src/xtech_lua_events.cpp`,
  `s_coreEvent`: core mode only, never in the editor, returns the cancel)
  -> boot.lua `__xtech_on*` -> `sendEvent(name, true, ...)`.
- `onStart` now comes just before the "Level - Start" event (LunaLua's
  `__vbaStrCmp_TriggerSMBXEventHook`), followed by `onSectionChange` for
  each player. Before, it came at the first `onLoop`, after the level's
  start events, and no `onEvent` reached scripts before it.
  `onSectionChange` is queued and sent after the current event, as
  LunaLua's `callEvent` does: on warps that change section, after
  `onStart`, and when a script moves a player (`LunaLuaQueuePlayerSectionChangedEvent`).
- LunaLua's `vulnerableharmtypes` NPC property now works
  (`xtech_lua_smbx2NpcVulnerableHarmTypes`, read by `NPCHit`): an NPC whose
  config lists the hit's harm type dies to it (`Killed = B`), whatever the
  engine would do with its ID. Before, SMBX2's own NPCs (IDs past SMBX 1.3's
  292, set up by `npcManager.registerHarmTypes`) took no damage at all.
  `onNPCHarm` is sent once per hit, before the per-type logic, when that
  property applies or the engine has logic for the NPC (SMBX 1.3's IDs,
  TheXTech's own, coins, bonuses). LunaLua sends it at ~60 places inside
  SMBX's harm code, only where a harm happens, so here a hit that the
  engine then ignores (a hit on a spring, say) can still send it.
- LunaLua's extended NPC/block properties (and the other `mem()` storage)
  go back to their defaults at each core level (`xtech_lua_memNewLevel`),
  as `ResetLunaModule` does. They used to last for the whole session.
- Also: `Block:hit`/`Block:remove` (LunaLua's `LegacyBlock`, in
  `core/classes.lua`, via `xtech_block_hit`/`xtech_block_remove`; a block
  with death events is queued like `SafelyKillBlock`), `Block:collidesWith`
  (`LunaLuaBlocksTestCollision` -> `FindCollision`), and
  `LunaLuaGetSelectedControllerPowerLevel` (-1, as LunaLua without battery
  reporting). The last two became reachable once these events arrived.
- Difference left: `triggerEvent` queues the event for later in the frame
  (`TriggerEvent` -> `UpdateEvents`); LunaLua runs it at once.
- New test level `smoke/eventtest` (data dir): start order, each event
  cancelled once and then let through (with its `onPost*`), the custom-NPC
  harm types, `Block:collidesWith`; 24 of 24 OK. actiontest 12/12,
  collisiontest 3/3, bonus1/errtest their known errors. 1-1 and 2-1: no
  errors, no unknown `mem()`. 1-1 frames 300-900 (Release): 4.98, 4.42,
  4.69 ms (Lua 2.91, 2.74, 2.57), within run-to-run noise of the 4.5 ms
  before.

*Remaining events round (2026-11-05)*:
- The rest of the events SMATRS and SMBX2's libraries listen to, from where
  LunaLua sends them:

  | Event | Where | A cancel... |
  |---|---|---|
  | `onMessageBox` | NPC talk (`UpdatePlayer`), an event's text (`ProcEvent_Safe`), a door's star message (`checkWarp`), `Text.showMessageBox` | no box; the game carries on as if it was closed (talk event and all) |
  | `onPause` | the pause-menu checks in `GameLoop` | no menu (SMATRS cancels it and opens its own) |
  | `onColorSwitch` | switch blocks (`BlockHit`) and switch NPCs (`KillNPC`), after the toggle | not cancellable |
  | `onNPCGenerated` | generators (`UpdateNPCs`) | not cancellable |
  | `onExplosionInternal` | `Bomb`, top | no engine explosion; SMBX2's `explosion.lua` cancels it and makes its own, which sends `onExplosion` |
  | `onNPCTransform` | around `NPCHit` (cause 1) and in `Deactivate` (despawn, 2), when the ID changed | not cancellable |
  | `onKeyboardPress`, `onKeyboardKeyPress`/`Release` | SDL key events (`keyboard.cpp`), queued and sent at the next frame | not cancellable |
  | `onExitLevel` | level unload, now with the win type (`LevelBeatCode`, noted when the level ends) | |

  `onJump` and `onCheckpoint` needed nothing new: SMBX2 sends them in Lua
  (`classicevents.lua`, `checkpoints.lua`). `onJump` was broken by the
  `mem()` flag bug below.
- `Misc.pause()`/`unpause()`/`isPausedByLua()` work (they were stubs, and
  SMATRS's dialogue boxes, pause menu and respawn rooms use them). As in
  LunaLua's `EventStateMachine`, a paused frame only reads input, sends
  `onInputUpdate` and draws (`onDraw`, `onCameraDraw`, `onDrawEnd`, block
  animation); `onTick` and the game logic wait. A request takes effect at
  the next frame (`xtech_lua_smbx2LuaPauseFrame` in `GameLoop`), so
  `Misc.pause(true)` (at frame end) and `Misc.pause()` behave the same here.
- `Text.showMessageBox` sends `onMessageBox`, then shows the engine's box
  (`xtech_misc_showMsg`) unless a script cancelled it.
- `onInputUpdate` and `onTick` now come right after the engine reads input
  (`xtech_lua_smbx2AfterInput`), as LunaLua's `hookInputUpdate`. Before,
  they came before it, so scripts saw last frame's keys, and a script that
  set `player.keys.*` there (to block or press a key) was overwritten.
- `mem()` bug fixed: an engine flag read as `FIELD_WORD` gave 65535 instead
  of -1 (VB6's True, which SMBX keeps). 43 places in SMBX2 and SMATRS test
  `mem(..., FIELD_WORD) == -1`; all of them read "false" before
  (`valueToMem(bool)` in `mememu.cpp`; NPC `0x126`/`0x128` too).
- `NPC:transform` marks its change handled
  (`LunaLuaMarkNPCTransformationAsHandledByLua` -> `xtech_npc_transformHandled`),
  so a transform inside a hit isn't sent twice.
- The fork's own events (`onPause`, `onBlockHit`, ... called by name in
  `_G`) aren't sent in core mode any more; SMBX2 uses those names with
  other arguments.
- Not done: LunaLua's other transform causes (bubbles, eggs, sprouts,
  Yoshi eating, Link's rupees, P-switch coins, about 20 SMBX code sites)
  aren't sent; the `onKeyboardPress` character assumes a US layout and is
  sent with Ctrl/Alt held (LunaLua skips those); `Misc.openPauseMenu` is
  still a stub (SMATRS doesn't call it).
- New test level `smoke/pausetest` (data dir): every event above except
  the keyboard and despawn ones, `Misc.pause`, the -1 flag; 13 of 13 OK.
  eventtest 24/24, actiontest 12/12, collisiontest 3/3, bonus1/errtest/
  spritetest unchanged. 1-1 and 2-1: no errors, no unknown `mem()`. 1-1
  frames 300-900 (Release): 4.52, 4.71, 4.58 ms (Lua 2.56, 2.64, 2.53).
  The keyboard events are untested: nothing here can press a key.

*Next round, in order:* (2026-11-05: Jake moved the world map and episode
flow first, Phase 6; the Chapter 1 sweep waits)
1. Play Chapter 1 (Phase 5's "done when"). This round changed a lot that
   scripts see (pausing, message boxes, the pause menu, input order, -1
   flags), so check SMATRS's dialogue boxes, pause menu and respawn rooms
   by hand, with the keyboard and a controller. SMBX2's custom NPCs can
   also be hurt now; if a script relies on `onNPCHarm` only arriving for
   real harms, move the send into the type branches (see the engine
   events round).
2. More speed, if needed: the Performance track's candidates (struct views
   for SMBX2's field reads, luabind writes).
Load time is ~2.5 s in the Debug build (see the Performance track).

### Phase 2 — `mem()` and object classes (started 2026-11-04)
- Lua `mem(addr, FIELD_*)` and `obj:mem(off, FIELD_*)` backed by `mememu`.
  Extend `mememu` to cover the offsets SMATRS and the libraries use (start with
  the 16 + 92 measured above), plus `Block`/`BGO`/`Layer`/`Section` objects.
- LunaLua-shaped classes: `NPC`, `Block`, `BGO`, `Player`, `Layer`, `Section`,
  `Camera`, `Warp`, `Liquid`, with `get`/`iterate`/`spawn` and the field names
  SMBX2 uses.
- Done when: `npcManager` / `blockManager` load and register SMATRS's custom
  NPCs.

### Phase 3 — Extended IDs and custom NPCs/blocks
- Raise `maxNPCType` / `maxBlockType` / `maxBackgroundType` past SMATRS's needs
  (≥ 1000 / 1300 / 1000), including arrays sized from them and save formats.
  Done 2026-11-04 (Phase 1, "ID and collision group round").
- Load SMBX2-style per-ID config (`npc-N.txt`, `npc-N.ini`) and graphics for IDs
  with no built-in definition. Graphics done; SMBX2's own configs come from
  its `npc-N.lua`/`block-N.lua` (`npcManager.setNpcSettings`) through
  `mem()`, which now reaches the engine's traits for every ID.
- Let Lua own NPC AI for custom IDs (`npcManager` behaviour); engine physics/AI
  runs only when the config asks for it.
- Done when: custom NPCs in 1-1 appear and move.

### Phase 4 — Rendering
- `Graphics.drawImage*` with priority, opacity, source rects, `Graphics.glDraw`
  (vertex arrays), capture buffers, `Graphics.drawBox` / `drawScreen`.
  Done 2026-11-04 (Phase 1 "Drawing round" and "Shader round") and
  `redirectCameraFB` 2026-11-05, except clip planes.
- `Shader` — done 2026-11-04: translated by `core/lunadll.lua`'s `glsl.lua`,
  compiled and drawn by the engine (Phase 1 "Shader round").
- `Darkness`, `particles`, `textplus` fonts, `paralx2` backgrounds.
- Done when: 1-1 looks right.

### Phase 5 — Events, input, audio, saves
- Cancellable events (`eventObj.cancelled`): fire `onNPCHarm` / `onPlayerHarm` /
  `onBlockHit` *before* the engine acts, and respect cancel. Done 2026-11-05
  for LunaLua's object, warp and level-event hooks (Phase 1 "Engine events
  round") and for message boxes, the pause menu, color switches,
  generators, explosions, NPC transforms and the keyboard ("Remaining
  events round"). `Misc.pause` done the same round.
- `onEvent`, `onInputUpdate`, alt-jump/alt-run, `player:harm()` / `kill()`
  (harm/kill done 2026-11-04).
- `SaveData` / `GameData` persisted per episode. `Audio.*` is done (Phase 1,
  "Audio round"); audio sources (`SFX.create`) are SMBX2 Lua on top of it.
- Done when: Chapter 1 levels are completable.

### Phase 6 — World map and episode flow
- SMATRS's 3D world map is a **level** (`World Map.lvlx`), drawn by the
  episode's own `_scripts/smatrs/map.lua` with its `_scripts/lib3d.lua`
  (meshes through `Graphics.glDraw` with shaders and `depthTest`, into a
  capture buffer). `World.wld` is a hub world whose start level is that map,
  so there is no SMBX world map at all, and no level list is needed (Jake,
  2026-11-05: play it as on Windows).
- *Map round (2026-11-05):* the map now renders in core mode (terrain,
  cliffs, objects, water, level cards, HUD):
  - `Graphics.glDraw{depthTest=true}` tests and writes depth (GL_LEQUAL) in
    the capture buffer's own depth buffer, which clearing the buffer clears
    (LunaLua keeps depth on for every draw; only lib3d's draws rely on it).
  - The terrain shader asks for more uniforms than macOS's GL allows (12828
    components of 4096). map.lua retries with smaller sizes when a material
    lacks its uniforms, so a shader over the GPU's limits now reports
    uncompiled with no variables (lunadll.lua), as on a GPU that can't take
    it; it settles at 16 joined pieces.
  - Checked by placing the player through `SaveData.lastEnteredMapLevel`
    (`SMBX2COMPAT_DEBUG`). Launched directly the map counts as "in the
    editor": no main menu, and with no save the player stays at (0,0) over
    open sea.
- *Episode flow round (2026-11-05):* `World.wld` now plays as on Windows.
  New game: the map level loads, SMATRS sends a new save to `_prologue.lvlx`
  (its "How many players?" menu, the storybook, the playable part), whose
  ending `Level.load`s 1-1; beating 1-1 saves and `Level.load`s the map, which
  starts Mario at 1-1 with the world intro flyover; jump on the map opens the
  level-enter menu and enters 1-1. Booting with a save shows SMATRS's start
  menu over the map instead. No script errors in any of them. What it took:
  - `Misc.inEditor()` is SMBX2's `saveSlot == 0`: level tests (`-l`) are slot
    0 ("the editor"); a world started with `--save-slot N`, like the menu
    does, is played. `run-level.sh` starts a `.wld` in slot 3 (1-2 are left
    for playing).
  - TheXTech's command-line world start never copied the chosen characters
    into the session (`init_char_select`), so the episode had 0 players
    (`game_main.cpp`; the menu does it).
  - The map level has no player start (SMATRS places Mario). SMBX never
    checked; TheXTech refused to start it. Skipped with SMBX2 data
    (`g_smbx2Ids`), so the player starts at (0,0) as in SMBX.
  - `Level.load` already worked: SMBX2 writes `GoToLevel` (0xB25720) and
    leaves the level, and TheXTech's hub code loads that level next.
  - `Misc.saveGame` calls the engine's `SaveGame`, which sends `onSaveGame`
    first as LunaLua does (SMBX2's `savedata.lua` then writes
    `<episode>/save<slot>-ext.dat`). The hub's own save on entering a level
    comes after the level's scripts close, in LunaLua too (SMBX clears the
    level first), so scripts don't get it there.
  - `player.rawKeys` (SMATRS's menus read them) were never filled: now each
    player's keys as the engine read them, and last frame's, copied before
    `onInputUpdate` (LunaLua's `runtimeHookCheckInput`). `Misc.GetKeyState`
    is filled from the key events too.
  - SMBX2's `data/config/` (effect, background and character defaults) was
    never extracted from the bundle; `bettereffects.lua` builds
    `Effect.config` from it, and SMATRS's `effectReplacer.lua` failed
    without it. Extracted next to `scripts/` (plain text files).
  - Episode menu: SMATRS lives in `userdir/worlds/smbx/` (the data folder's
    `smatrs/` has a symlink to it). A symlinked episode folder isn't listed on
    macOS: DirManager's `fstatat` path is compiled out there
    (`MAC_OS_X_VERSION_MAX_ALLOWED` is never defined in dirman_posix.cpp, so
    it reads as 0), and the `d_type` fallback skips links.
    `smbx2compat/play.sh` opens the game at the menu with sound on.
  - Testing it: `XTECH_ARGS=-x` runs without the frame limit (the prologue is
    ~20,000 frames). A debug file presses keys by setting the player's
    controls before `core.updateRawKeys` copies them (scratchpad `flow2.lua`:
    finishes the prologue with its own ending code, beats 1-1 with
    `levelEnd.doLevelBeatStuff` + `finishLevel`, presses jump on the map).
- *Jake's first play, fixes (2026-11-05):* Jake played the prologue from
  the menu (slot 1) and reported three things:
  - Dying "went back to the 1/2 player screen" at once. LunaLua's
    `player:kill()` and its `onPlayerKill` hook are SMBX's `PlayerDead`
    (0x9B66D0: death sound, sprite, the 200-frame timer); ours called and
    hooked `KillPlayer`, which removes the player at once, so the level
    ended the frame SMATRS's health ran out, skipping SMATRS's own death
    (`playerHarm.lua`: pauses, "Too bad!", lost coins, fade, then
    `Level.load(Level.filename())`). Now both are `PlayerDead`. Reloading
    the prologue still opens its "How many players?" menu: its `onStart`
    always does (`startBookOpeningMenu`), on Windows too. In 1-1 the reload
    resumes at the checkpoint.
  - Dialogue answers were the bubble's colour: littleDialogue draws them
    with textplus `color =` (SMATRS's style: 0x303030), which LunaLua's
    `FFI_GLDraw` multiplies into the vertex colours; ours dropped it when a
    draw had vertex colours. Any textplus text tinted that way was white.
  - The screen looked shifted right in his window (TheXTech's backdrop on the
    left, the right edge cut off). Not reproduced: the game buffer is right
    and the test window stays 1280x720. Measuring his screenshot, the picture
    was centred for a wider window than the one shown. `UpdateInternalRes`
    skips the placement update while the game isn't active (a window
    manager tiling the window at startup, say), so the renderer now redoes
    the placement whenever the drawable or game size differs from the one it
    was worked out for (`RenderGL::updatePhysicalScreen`). Needs Jake's
    check.
  - `run-level.sh` no longer deletes the user folder's logs and screenshots
    (Jake's play logs live there too); only its own `smbx2shot-*.png`.
- *Storybook, memory warnings, missing APIs, load times (2026-11-05):*
  - Storybook: lib3d's shaders read no `gl_Vertex`, so the linker gave
    `_normaldata` location 0, which every draw fills with the vertex
    coordinates (zeros). The pages' normals were NaN and `pageShader.glsl`'s
    back-side test went its own way in each quarter of the screen (the
    "shifted rectangle" was the left page's text on the back side). Script
    shaders' own attributes are now bound after ours and the program relinked
    (`scriptMoveAttributes`, render_gl_script.cpp). The table artifacts were
    the envelopes fighting the desk through a 16-bit depth buffer; capture
    buffers' depth is 24-bit now, as LunaLua's.
  - Memory warnings: NPC 0x48/0x4A (`Stuck`/`DefaultStuck`, SMBX2's
    `dontMove`) and 0xB8/0xC0 (spawn height/width: from the type's size, or
    what a script set, kept in `NPC_t::smbx2SpawnWidth/Height` and used by
    `ResetLocation`); Player 0x124 as a Double; Float reads and writes of
    Double globals (SMBX's Singles: `Defines.jumpspeed`, `player_grav`, ...);
    the episode list (`NumSelectWorld`, `SelectWorld` with the episode's
    folder: main.lua reads the episode's `sounds.ini` from it), the stars
    (`Star`, respawnRooms), the effects' address, camera control,
    `MagicHand`, `Defines.npc_despawntimer`/`npc_throwfriendlytimer`
    (stored; `yiDoor` read 0 before). `BlocksSorted` cleared quietly.
    `Physics.PlayerRunSpeed/WalkSpeed` are `num_t` now, not `int`: SMATRS
    sets a run speed of 6.5, which became 6.
  - Missing APIs: `Misc.loadCharacterHitBoxes` reads the calibration .ini
    (host.lua; SMBX2's `character_defaults` at every start);
    `registerCharacterId` remembers SMBX2's extra characters (the engine
    plays the five built-in ones); window title, `isFullscreen`, rumble;
    Luna-only Defines report only a change from their default (the engine
    behaves as the defaults); `Animation` setters (SMATRS's effectReplacer
    removes replaced effects by zeroing their timer; the writes were lost,
    so both effects showed). Left as known gaps: SMBX2's NPC type flags
    `isflying`/`isshoe`/`isyoshi`/`isbot`/`isvegetable`/
    `iscollectablegoal` (TheXTech's are fixed per type, so writes are dropped
    and logged once; SMBX2 only writes them false, except `isvegetable` for
    NPC 713, which SMATRS doesn't place). `iswalker` was in this list too
    until the random sample found Grrrol needs it (below).
  - Level loads: a level change took ~4.7 s (prologue), mostly opening files:
    ~0.4 ms per open on this Mac, 1000+ script reads and file probes, and
    each image opened twice. Now: folder listings per level answer "does this
    file exist" (`xtech_misc_pathKind`, cleared at level load and by
    `io.open` writes); file contents are kept across levels while size and
    time match (`xtech_misc_readFileCached`, as LunaLua's cached reads);
    script images are kept across levels the same way, with their textures
    freed at each level end (`s_pictures`, xtech_lua_draw.cpp). Prologue:
    ~2.0 s (`__onInit` 2.9 -> 1.1 s). The first level after starting the game
    still reads everything (~2.1 s for `__onInit`).
- *Loading screens (2026-11-05):* LunaLua runs `scripts/base/engine/
  loadscreen.lua` (which runs the episode's `loadscreen.lua`) in a second Lua
  state on its own thread while SMBX loads, in place of SMBX's enter screen
  ("Mario x lives" and a one-second wait). Ours (`xtech_lua_loadscreen.cpp`,
  `core/loadscreen.lua`): the second state lives for the session, set up by
  `boot.lua` (`__xtech_loadScreen`: no host.lua/classes.lua, loadscreen.lua
  instead of main.lua), and draws a frame whenever 15 ms have passed at the
  calls between load steps: in `OpenLevelData` (cleared, custom config,
  graphics, sounds, file read, objects), in the core-mode level start, and
  in `core.resolve`, which every file the level's scripts look for passes
  through (SMBX2's `bgoconfig.lua` alone probes 1000 `background-N.txt`).
  It starts before `OpenLevel` (after it for `-l` tests, which only then know
  the episode folder) and ends at the level's first render, after running
  until the script's `_loadScreenTimeout` (SMATRS's closing animation, ~0.6 s;
  the game waits, as in LunaLua). Its images, shaders, buffers and draw queue
  are swapped in only while it runs (`xtech_lua_drawSwapLoadScreen`).
  - Found on the way: 10 bindings built their results in the level's state
    (`xtech_lua_getState()`), wrong for any other state; they take the
    calling `lua_State*` now. `core.resolve` treats relative paths as from
    SMBX2's data folder (SMBX2's working folder on Windows; SMATRS's loading
    screen looks for `scripts/shaders/...` that way). A failing episode
    `loadscreen.lua` is logged (patches.lua; LunaLua falls back silently).
  - Measured (Release): ~1.1-3 ms per frame, ~55 fps, ~0.25 s added to a
    3.7 s `-l` load; level changes in the episode 2.0-2.5 s plus the closing
    animation, and no more one-second enter screen. Longest pauses ~110-180 ms
    (one map shader compile or model, the level's custom graphics).
    The log has one line per loading screen (`Lua: loading screen: ...`).
  - Gap: clip planes (the map screen's chapter name should wipe in; it shows
    whole), as everywhere else. Done in the next round.
- *Map speed, shader caches, clip planes (2026-11-05):*
  - The map is cheap to draw (Release, M3 Pro, frames 200-800): 4.3-5.2 ms a
    frame standing, ~4.6-5.1 walking (Lua ~3, engine ~1.5; 1-1 is ~4.1).
    `map.lua`'s `onDraw` ~1 ms, `npcEventManager` ~0.4 ms; LuaJIT's sampler
    shows no single hot spot (lib3d's `drawMesh` ~12%). Occasional slow
    frames: the JIT on the first frames, first use of an image (`map.lua`
    `onTick` 7-8 ms when the Lakitu and splash images load; opening a file
    costs ~0.4 ms on this Mac), a GC step freeing ~1 MB.
  - Level loads, sampled (`SMBX2COMPAT_PROFILE=...,load`): ~28% of a warm
    map load (~0.6 s) was shaders, rebuilt by every level's new Lua state:
    SMBX2's preprocessor (pure-Lua LPeg) ~0.37 s, translation and GL compile
    ~0.25 s. Now kept for the session (CLAUDE.md, "Shaders are kept").
    Warm level changes in the episode: ~2.2 -> ~1.78 s (map and 1-1, same
    flow, caches off/on). Compiling SMBX2's Lua is only ~0.11 s a load; the
    rest is the scripts' own start-up (`npcManager.loadNpcCode` ~30%,
    `map.lua`'s `loadSection` ~12%).
  - Found by checking the episode flow's screenshots: entered from the map,
    1-1 drew in "staircase" copies (its intro zooms with `handycam`, whose
    capture buffer followed the camera's size at `onCameraUpdate`: 1280x720
    there, against a 960x540 screen). TheXTech's `UpdateInternalRes` queues
    screen-size messages only when the size differs from the screen's current
    one, so the level's config reset (1280) then the loading screen's size
    (960) before the messages ran left the screen at 1280
    (`src/change_res.cpp` compares with the size asked for last too).
    `-l` tests never showed it (no intro, no size change).
  - Clip planes: per-pixel in the shaders (CLAUDE.md); the map loading
    screen's chapter name wipes in.
- *Chapter 1 sweep (2026-11-05):* all 15 Chapter 1 levels with `-l` (hold
  right and jump, screenshots), then through `World.wld` with a debug file
  that walks the map's level list (`GameData.menuMode` cleared, the level's
  checkpoint and `SaveData.lastEnteredMapLevel` set, `Level.load`; a level
  that restarts after a death is left again at once). 0 script errors and 0
  unknown `mem()` after the fixes below. Found (Jake watched the runs):
  - 1-3 started Mario at player 2's start: TheXTech filled the start points
    in file order (an upstream TODO) and the LVLX lists ID 2 first. They go
    by their ID now (`OpenLevel_PlayerStart`, `src/main/level_file.cpp`).
  - Rainbow Ruins (1-Ep) turns the player into Peach in `onStart`;
    `Player:transform` takes the powerup from `Player.getTemplate`
    (`Player(id+1000)`), an empty slot that gave powerup 0 (errors, a stuck
    player). The templates are TheXTech's `SavedChar` for SMBX's characters
    (as LunaLua's are SMBX's), others start at powerup 1 and 1 heart, as
    LunaLua starts them (`memTemplate`, `xtech_lua_bindings.cpp`).
  - `-l` tests: SMATRS's loading screen reads the episode folder through
    `mem(0x00B2C61C)` (`FileNamePath`), set only in `OpenLevel`, after the
    loading screen starts; it starts with the folder now.
  - NPCs popped in late at the sides: TheXTech activates NPCs on an 800x600
    screen in the middle of a bigger one unless its dynamic camera logic is
    on; SMBX2 resizes SMBX's own screen, so when a script set its size they
    activate on the visible one (`ModernNPCScreenLogic`, `gfx_update.cpp`).
    They now wake at the screen's edge (x ~958 of 960; was ~880). Other
    levels keep 800x600 (SMBX2's screen); using TheXTech's window-sized
    screen there broke `pausetest`'s timing.
  - Most likely SMATRS's own, the same on Windows (not checked there):
    enemies vanishing while they turn in 1-4,
    1-7, 1-8 (crab, NPC 162) and 1-5 (koopas, 4 and 6). SMATRS's
    `turningNPC.lua` draws frames past the walk frames, and those levels'
    sprite sheets have none (12 frames; the turn asks for 12-17). SMBX's
    level `npc-N.txt` adds to the episode's (1-4's crab sets `gfxoffsety=0`
    to undo the episode's 4, but keeps its `framestyle=1`), and LunaLua's
    `GLDraw::DrawSprite` skips a frame outside the image, as we do. Mario's
    missing eye whites in the level intro (`levelStart/mario.png`, a colour
    no palette row maps) and the plain white back card on the loading
    screen (drawn that way, `loadscreenShared.lua`) are SMATRS's too.
    `1-2 - Jolly Seaside.lvlx` is an unused level with no map spot (leaving
    it puts Mario over open sea); sweeps skip it.
  - TheXTech's controller overlay flashed the input profile's name
    ("Keyboard 1") as a player's controller was assigned; Windows has no
    such thing, so it's off in core mode (`speedRun_renderControls`,
    `src/main/speedrunner.cpp`; Jake). The missing-controller picture
    ("P1 ?") stays: it's the warning a disconnected gamepad needs on
    Android. Runs with no key pressed (all of ours) show it throughout.
  - The rest through `World.wld` (1-B, 1-Bonus, 1-Boss, 1-Ep): 0 errors.
    1-Bonus's and 1-Ep's story scenes play out (1-Ep's intro ends at
    ~2500 frames, then the player walks on); 1-B starts in a closed pit
    (a puzzle held-right can't solve). 1-Ep has no map spot: SMATRS loads
    it from 1-Boss's defeat scene (`blotchDefeatScene.lua`), so leaving it
    for the map puts Mario over open sea, as with Jolly Seaside.
- *Chapter 2 sweep (2026-11-05):* the 13 Chapter 2 levels and 3-Prelude
  with `-l`: 0 script errors, 0 unknown `mem()`. Found:
  - Black bars beside 2-A's launch barrels (Jake saw them): SMBX2's
    `npcutils.hideNPC` hides an NPC with frame -999; LunaLua's
    `GLDraw::DrawSprite` draws nothing for a source outside the image, but
    TheXTech's texture draws only clipped past the right/bottom edge, so the
    GPU stretched the sheet's top row (the barrel's black outline) down the
    sprite. Its texture draws now skip such sources
    (`render_gl_frontend.cpp`). It showed only where a barrel was hidden
    (its "[back only]" ghost-field shader), and only for sheets with opaque
    edge pixels.
  - Logs of 15,000-146,000 lines (2- Hidden Village, 2-6, 2-A, 2-7): every
    write to NPC 0x74 (generator "on screen", set by SMATRS's
    `spawnzones.lua`/`respawnRooms.lua` ~100 times a frame) and 0xE0
    (SMBX2's `spawnAi2`) logged a MemEmu warning. Both are emulated now
    (0xE0 as `ai2` on respawn, as SMBX's `DefaultSpecial2`), and unknown
    object fields log once each.
  - Story scenes (2-Epilogue, 3-Prelude, 2-Boss's intro) play out; in 2-1
    held-right stops at a post.
- *Random sample (2026-11-06):* played through `World.wld` at Chapter 2
  story progress (207): 2- Hidden Village, 2-1, 2-2, 2-A, 2-7, 2-B,
  2-Bonus, 2-Boss, 1-6, 1-4, 1-5, 1-B, then 2-Epilogue at 209, plus the
  map's three sections (0 and 2 on the way back from levels; 1, the
  daredevil area, through the fast-travel option's section load and Lakitu
  drop-off). 0 script errors. Found:
  - Grrrols (SMBX2's NPC 531/532: 22 in 1-5, one each in 1-B and 2-1) sat
    still: SMBX2's `grrrol.lua` sets `iswalker` (SMBX's
    `NPCDefaultMovement`) and leaves the rolling to the engine, and
    TheXTech's walker table is fixed per type. `NPCTraits_t` now has
    `smbx2DefaultMovement` (-1 = the type's own), which the mem() table at
    `0xB25EF0` reads and writes and `npc_movement_logic.cpp` checks; traits
    reset per level (`LoadNPCDefaults`).
  - MemEmu type mismatches logged on every read: the player's `FrameCount`
    (0x118, a Single in SMBX, read in 2-B) and NPC `Effect2` (0x13C, a
    Double, read in 2-7) are integers in TheXTech; values were right. Each
    field's mismatch now logs once, like unknown fields. 2-Epilogue's
    `Player:transform` (to Peach) copies the whole player struct word by
    word into the template (`ffi_player.lua`), so a level with a transform
    logs ~80 such lines once; the template keeps what `SavedChar` has.
  - Writes to SMBX's block column lookup (`0xB25758`/`0xB25774`, SMBX2
    updates it when a block spawns) are ignored quietly now.
  - Looked wrong, but intended: 2-Boss's masking scene is black with
    Starry's dialogue boxes; the loading screens' photo collages have dark
    patches. 2-Boss's "THIS WAY" sign has a pure-black shape between the
    words in every frame, the same black as its outline: most likely art.
- *Done (2026-11-06, Ikoonat round):*
  - Map camera zones: a debug file put the map player in each of
    `World Map.lvlx`'s 9 camera zones; each time `map.lua` found the zone
    and the camera eased to its tilt (-15 to -35, from the default -45;
    zones 1 and 4 also turn it), with screenshots matching. The flatter
    view Jake sees on Windows is these zones.
  - Graphics quality: 1-1, 2-1, 2-2, Hidden Village, 2-4 and the map ran at
    Low, Medium and High (`SWEEP_QUALITY`, sweep.sh): no script errors at
    any, and the screenshots show what `graphicalQuality.lua` asks for
    (Low: no darkness shader but a tinted screen, no weather or color
    correction; Medium: darkness without shadows, rain, color correction
    with nearest LUT sampling; High: everything).
  - Jake spotted 1px seams in 1-1 at Medium: the engine draws an object at
    `floor(CameraAdd + x)` (`CameraAdd` = the whole-pixel camera + 0.5),
    but script image draws in scene coordinates rounded `CameraAdd + x`,
    landing a pixel right of and below it. Every BGO SMBX2 draws
    (`betterbgo`) was off by one against the engine's blocks; gaps showed
    the sea through 1-1's slopes (Medium's nearest-color LUT made them
    stand out; they were there at every quality). Scene draws now take
    `CameraAdd - 0.5` and images/text round as the engine does
    (`xtech_lua_draw.cpp`).
- *Next:*
  - Jake checks the loading screens and the map.
  - Later: the image-load hitches on Android if they show there.
- Done when: Chapter 1 is playable start to finish on desktop, from the
  main menu.
- *Testing after the episode flow works (Jake, 2026-11-05; on hold until
  then):* besides the Chapter 1 sweep (Phase 5 "Next round"), run a random
  sample of levels from the whole episode (both chapters, bonus/boss/special
  levels) and each section of the map level (section 0 Chapter 1, 2 Chapter 2,
  1 the daredevil area; pick one through a debug file setting
  `SaveData.lastEnteredMapLevel` to a level in that section). Tally script
  errors, missing APIs and unknown `mem()` per level, look at screenshots,
  fix what turns up. A cheap way to cover many features at once.

### Phase 7 — Android
- Turn on Lua in `android-project/thextech/build.gradle`
  (`-DTHEXTECH_ENABLE_LUA=ON`). *Done 2026-11-06 with the native library
  (arm64-v8a and x86_64 only); not built yet.*
- LuaJIT cross-compile: arm64-v8a and x86_64 work from a macOS host; 32-bit ABIs
  (armeabi-v7a, x86) need a 32-bit host compiler, which macOS lacks. The target
  (AYN Odin 3) is arm64, so: **arm64-v8a (+ x86_64 for the emulator) only**.
- Build Release with optimisations (the Debug build loads slowly).
- Assets: TheXTech asset pack + SMBX2 built-in scripts/graphics + SMATRS
  (~0.5–1 GB). Sideload to app storage, not bundled in the APK.
- Controls: the Odin 3's built-in gamepad goes through SDL's game-controller
  support; map SMATRS's extra inputs (alt-jump/alt-run, menus). Touch is optional.
- Performance pass on a real device (270k lines of Lua per frame budget).
- Crash and error reports from the Odin (Jake asked, 2026-11-05): a way to
  get what went wrong to Claude without a debugger. What exists: TheXTech's
  `lib/CrashHandler` already catches crashes on Android and writes a stack
  trace (`_Unwind_Backtrace`, raw addresses) into the log file in the
  user folder; Lua errors go to the same log (`[smbx2core] ==>` with a
  traceback). To add:
  1. Logs in a folder Jake can reach from the Odin's file manager (or the
     shared TheXTech folder), and crash logs exempt from the log pruning.
  2. On the next launch after a crash (a marker file the crash handler
     writes), offer "Share crash log" through Android's share sheet (Drive,
     email, ...), with the previous log and the last screenshot attached.
     Also a "Share last log" item in the pause/options menu for script errors
     that don't crash.
  3. Keep the unstripped `libmain.so` of every APK we build (named by the
     build's git hash, which goes into the log header), so a raw backtrace
     can be turned into file:line with `llvm-addr2line`/`ndk-stack` here.
  4. Optional: an on-screen error toast in core mode when a script error is
     logged the first time, so problems show while playing.
  Jake puts a shared log into `../TheXTech-data/odin-logs/`; reading it is
  then the same as reading a desktop run's log.
- Performance settings (Jake, 2026-11-06; after the leak audit, measured
  on the Odin): an "SMBX2" section in TheXTech's own options screen
  (`src/main/screen_options.cpp` lists `src/config.h`'s options, so a new
  option is mostly one declaration). SMBX's logic runs at 64 ticks a second,
  so a battery saver draws every other frame rather than slowing the game
  (the existing frameskip only skips when behind). Ideas: that draw rate, a
  frame-time overlay, a lower render scale for shader passes and capture
  buffers (SMATRS sets its own 960x540, which overrides TheXTech's
  resolution option in its levels), loading screens off. SMATRS's own
  graphical quality option stays the main lever.
  *Done (2026-11-06, on the Mac):* Options > SMBX2 with Draw rate
  (Full/Half), Loading screens and Frame time (avg and slowest ms next to
  the FPS). A frame that isn't drawn still runs every SMBX2 render event
  and the draws into nonskippable capture buffers, as LunaLua's render
  thread does; this also fixes TheXTech's own frameskip in core mode, which
  skipped onDraw/onTickEnd/onDrawEnd outright. 1-1 Release on the Mac:
  6.5 -> 5.3 ms a frame (engine 2.65 -> 1.48 ms; Lua the same, as it should
  be), plus half the GPU work and presents. *Next:* measure both rates on
  the Odin (frame time and battery drain over ~10 minutes); then decide on
  a render-scale option for shader passes if the GPU is the cost there.
- Episode library app (Jake, 2026-11-06; after the leak audit): the APK
  ships no game content (as upstream TheXTech's Android build). Users import
  SMBX2's data folder (`scripts`, `graphics`, `sound`, `music`, `costumes`)
  from their own SMBX2 download and episodes (SMBX 1.3 or SMBX2, zip or
  folder) into the app's folder; `core/` ships in the APK and is copied out
  on first run (now a symlink). Engine side: a configurable SMBX2 data path
  (now `<assets>/smbx2`). Android side (`android-project/.../Launcher.java`,
  `GameSettings.java`): an episode list with Import, an "Import SMBX2 data"
  step with progress, per-episode settings, and "Add to home screen"
  (`ShortcutManager.requestPinShortcut`, starting the game with the
  episode's world and a save slot, as `run-level.sh` does). Own app ID and
  name, so it installs beside TheXTech: *Ikoonat Launcher*, already the
  macOS app's name (`io.github.sortelone.ikoonat`); Android's launcher icons
  (`res/mipmap-*`, adaptive icon) from `resources/ikoonat/leaf.png`.
  One hub for SMBX 1.3 and SMBX2 episodes (Jake, 2026-11-06): today core
  mode runs every level once SMBX2's data is installed (as SMBX2's
  launcher plays old episodes); the library picks per episode instead,
  Auto (SMBX2 mode when the episode has Lua scripts, LVLX/WLDX files or
  SMBX2-only IDs; plain TheXTech for SMBX 1.3 episodes, exact 1.3
  behavior and faster) with a per-episode override. Engine side: a
  per-episode/command-line switch where core mode is decided. TheXTech is GPLv3: an APK given to
  others has to come with the source.
  *Design (planning session with Jake, 2026-11-06):*
  - Where: a library screen inside the game (C++, drawn by the engine), the
    same code on the Mac and the Odin, so it's built and tested on the Mac
    first. Android (Java) code only for what needs Android: the file picker,
    home-screen shortcuts, launches from frontends, the share sheet.
  - Look: clean and modern (Jake chose it over a pixel-art menu): flat
    cards, readable TrueType text (the engine has FreeType, `src/fontman/
    ttf_font.cpp`), the leaf icon as the accent; 16:9, controller first
    (d-pad moves, A opens, Y options), touch too.
  - Library screen: a grid of episode cards (title image, name, mode
    SMBX/SMBX2, stars and play time or "new"), filters (All, SMBX2, SMBX,
    Recent), Import and Settings at the top, an "Add episode" card, and a
    status line (SMBX2 data installed or not, episodes, space used).
  - Episode page: its picture, name, author, mode; Continue (last slot and
    where it was); the three save slots with progress; per-episode settings
    (mode Auto/SMBX/SMBX2, draw rate, players); Add to home screen; Back up
    saves; Remove episode.
  - Title image: captured automatically from the episode's title screen or
    first frame (the screenshot code exists); later maybe choose your own.
  - Import: pick a zip or a folder and the app sorts it itself: SMBX2's data
    (`data/scripts/base/...`), episodes (folders with a `.wld`), or both (the
    SMATRS "Download All" zip has both). TheXTech's SMBX 1.3 asset pack is a
    one-time import too (every episode needs it). Without SMBX2's data only
    SMBX 1.3 episodes play. No downloading episodes from inside the app: the
    user brings the files. Unzipping: Java's `java.util.zip` on Android; on
    the Mac folders first (a zip library would be a new dependency: ask Jake).
  - Storage on Android: a visible `Ikoonat/` folder (all-files permission,
    as upstream TheXTech uses), so episodes, saves and logs survive a
    reinstall and Jake can reach them from the Odin's file manager.
  - First version extras (Jake picked all four): home-screen shortcuts;
    save backup/export and restore (a zip of the episode's saves);
    frontend support (ES-DE/Daijisho launch an episode through an intent
    with the episode and slot); crash-log sharing (the plan above).
  - Library data (per episode: mode override, last slot, play time, title
    image) in one file in the user folder, not inside episode folders.
  - Order: (1) engine side on the Mac (per-episode mode, SMBX2 data path,
    `core/` copied out, library data file); (2) the library screen and
    import on the Mac; (3) the Android pieces on Jake's personal machine;
    (4) on the Odin: controls, draw-rate measurements, crash logs.
  *Step 1 done (2026-11-06, on the Mac):* episode modes
  (`src/main/smbx2_mode.cpp`): auto-detect (Lua files, LVLX/WLDX saved
  with SMBX2's config pack, sprites/configs past the classic IDs), the
  player's choice in `settings/library.ini` or `--episode-mode`; SMBX mode
  is plain TheXTech (no shim either unless a level has scripts). SMBX2's
  data folder from `--smbx2-data`, library.ini, `<user>/smbx2` or
  `<assets>/smbx2`; `core/` ships inside the Mac app. Switching the default
  sprites costs ~1.2-2.9 s (Debug), so the menu keeps them and the game
  starts with the last-played episode's; if the library will switch modes
  often, make the swap cheaper (it reads every sprite file again).
  `library.ini` (`src/main/episode_library.cpp`) keeps per episode the
  mode, the detected mode and why, last played and last slot; play time
  per slot is TheXTech's own `timers<slot>.ini`. Still to do for Android:
  copy `core/` out of the APK to `<user>/smbx2core`.
  *Library screen answers (Jake, 2026-11-06):* the app opens on the
  library (TheXTech's options and controls screens reachable from its
  Settings); a plain background by default, with customization options
  (e.g. background: plain / the selected episode's picture / the title
  level; accent colors); Continue goes straight in with the players and
  character saved in the episode's settings (no TheXTech character
  select; changeable on the episode page); Mac import by drag-and-drop
  onto the window and an Import button with Finder's file picker (zips
  through macOS's own `unzip`, no new library). The TheXTech catch-up
  (merge of TheXTech's main) runs in its own session after the library
  screen, since both would run test games against the same data folder.
  *Step 2 done on the Mac (2026-11-06):* the library screen (grid with
  filters, episode page with Continue, three slots with stars/progress/
  time and Erase-twice to delete, Mode/Character/Players; Settings with
  Theme Dark/Light/Midnight and Accent Leaf/Sky/Berry/Sun, Game options,
  Classic menu, Quit), importing by drag-and-drop or Finder's panel, and
  episode pictures captured ~45 s into play. Not yet: Back up saves,
  Remove episode, background choices (episode picture / title level),
  per-episode draw rate, the TheXTech asset pack import (Android).
  *Restyle (Jake, 2026-11-06):* cleaner and more modern, with episode
  cards like dribbble.com/shots/26033069-Profile-Card; Jake picked the card
  whose picture fills it and fades into the text (name, mode pill, stats
  row, pill Play button, accent ring when selected). Done on Android (below);
  the Mac library stays as it is.
  *Native Android library (Jake, 2026-11-06, replaces "inside the game" for
  Android):* the Android app's library is a native Android screen (Kotlin,
  Jetpack Compose) that starts the engine with the chosen episode, as
  `run-level.sh` does (world file, `--save-slot`, `-n`, `-1 c<char>`); a
  world started that way quits when the player leaves it, and the game runs
  in its own process (`:game`), so the library comes back as it was. Why:
  Android's own UI gives the restyle (rounded corners, shadows, fades,
  animation), the file picker, share sheet, shortcuts and frontend intents
  for free, and opens instantly. The Mac keeps the in-engine library,
  simple, for building and testing. Both read and write the same files:
  `settings/library.ini` (the engine also records each slot's stars,
  progress and play time there when an episode starts, saves and ends, so
  the app never parses save files), episode pictures in
  `settings/library/`. Jake: controller navigation is a must; he can pick
  his own picture for each card (a "launcher" feel), episode pictures are
  the fallback. Claude writes it on the Mac without an Android SDK (no
  compiler for it here); Jake builds it on his machine and tests on the
  Odin. Files: `android-project/thextech/src/main/kotlin/io/github/
  sortelone/ikoonat/`, design notes in its `README.md`.
- Done when: SMATRS 1-1 runs on your phone.

## Performance track (started 2026-11-04)

Jake's main worry is performance: SMATRS runs ~270k lines of SMBX2 Lua on an
emulated core, and the target is an Android handheld (AYN Odin 3). This track
runs alongside the phases. It's meant to start in a fresh session, so it
repeats what that session needs.

**Rules.** Measure before and after every change, on the same level and frame
range. Record the numbers here. Results must stay identical to SMBX2's: check
each replacement against SMBX2's own algorithm, as done for block queries.
Prefer engine-side answers (TheXTech's quadtrees, its index maps) over
re-creating SMBX 1.3's data structures.

**Measuring.** Build Release in its own folder and run it with the probe:

```bash
cmake -S . -B build-release -G Ninja -DCMAKE_BUILD_TYPE=Release -DTHEXTECH_ENABLE_LUA=ON
cmake --build build-release
SMBX2COMPAT_PROFILE=100-400,nosample XTECH_BUILD=build-release smbx2compat/run-level.sh "<level>" 14
```

`core/profile.lua` (the probe; its header lists everything it logs) reports
frame time (the engine's whole frame, with vsync off), Lua time per event and
per library listener, `mem()` calls, the 5 slowest frames, JIT trace events
and flushes, and, without `nosample`, LuaJIT's sampling profiler. Frames
100-400 of 1-1 vary by about +-0.3 ms between runs; compare 3+ runs. The
sampler's function/line attribution is rough (see the probe's header); its
VM-state split (compiled / interpreted / C / GC / JIT compiler) is reliable.
Some runs are ~25% slower in every listener at once (the machine, not the
code); since the performance round, compare the best or median of 3 runs.
`,memcallers` adds which lines read `mem()` most (sampled; slows the run).

For where native time goes, sample the running game without the probe:
start `run-level.sh` in the background, then `sample $(pgrep -nx "Ikoonat Launcher")
10 -file out.txt`. The main thread's tree shows Lua (under `lua_pcall`),
the renderer and the swap; offsets inside a function (`mem_get + 1492`)
map to code with `objdump -d` on the Release binary.

**Done so far** (Release, M3 Pro, SMATRS 1-1 frames 100-400, ms per frame):

| Step | Frame avg | Lua avg | Notes |
|---|---|---|---|
| Debug, before this track | ~9.4 | ~7.6 | the first probe run |
| Release baseline | 3.7-6.4 | 2.5-5.2 | 0 to 116 JIT flushes per run |
| + one 8 MB JIT code area | 3.7-5.1 | 2.6-3.9 | no flushes after loading |
| + `mem()` reads through the FFI | 3.8-3.9 | 2.7-2.8 | 17,400 reads a frame |
| FileFormats round (more SMATRS runs) | 5.2-5.5 | 3.4-3.6 | 33,700 reads a frame |
| Audio round (all `onDraw` handlers run) | 6.7-6.8 | 5.0-5.1 | dummy audio; 7.1 / 5.3 with sound off |
| Drawing round (Lua draws backgrounds, BGOs, sizables, HUD) | 7.8-7.9 | 6.2 | sound off, frames 200-900; engine ~1.6 |
| Shader round (shaders and capture buffers drawn) | 9.7-11.4 | 6.6-7.4 | same; engine 3.1-4.0; runs vary ~1 ms |
| Sprite override round | 8.9 | 6.1 | frames 300-900, real sound (low volume); engine 2.8 |
| ID and collision group round | 11.3 | 8.2 | frames 300-900, muted; engine 3.1; 48,200 `mem()` reads a frame |
| Level flow and game actions round | 10.5 | 7.6 | same; engine 2.9; 12.5 of 13.9 traces abort a frame |
| Camera redirect round | 7.0 | 5.1 | same; engine 1.9 (no TheXTech lighting pass); 5.4 of 6.7 traces abort; Lua drop not explained by the round's changes |
| Same code, start of the performance round | 6.6 | 4.5 | same; engine 2.1; 12.4 of 13.8 traces abort |
| Performance round (steps 4-10 below) | 4.45-4.5 | 2.45-2.55 | same, 3 runs; engine 1.9-2.0; 11,700 `mem()` reads; ~1 of 2 traces aborts |

The FileFormats round lets SMATRS's whole `onStart` chain run, so far more of
its code runs each frame (`cutscenePal` and `darkness` `onDraw` ~0.35-0.6 ms
each, `extraBGOProperties` ~0.15 ms). Image sizes are now cached by path, as
LunaLua caches images: SMATRS's dialogue code rebuilds a font from the same
PNG every time it formats text.

The audio round adds more again: `music.lua`'s `onDraw` errored every frame
before, and one error ends that event's handler loop, so every `onDraw`
handler after it was skipped. Now `sizable.lua` (~1.35 ms, it draws sizable
blocks in Lua and rebuilds the `sBlockArray` list per read) and the rest run.
With sound off SMATRS reopens its music every frame (it never reports
playing); caching resolved paths took that from ~1.9 ms to nothing.

The drawing round sends `onCameraDraw` and `onHUDDraw` for the first time, so
SMBX2 draws backgrounds, BGOs and sizables itself (~1.3 ms of `onCameraDraw`:
`extraBGOProperties` 0.57, `darkness` 0.29, `editorevents` 0.10, `paralx2`
0.10); the engine stops drawing those, so its part stays ~1.6 ms. Top
listener is still `sizable.lua:onDraw` (1.32 ms). One frame per run spiked to
17-20 ms with ~11.5 ms in `onCameraDraw` (frame 831 both times; probably first
use of some picture or code path; not looked at yet).

The shader round draws what was skipped before: per frame in 1-1, ~45 script
draws with shaders (~20 into capture buffers), 5 captures and 6 clears. Each
screen capture is followed by a full-screen shader pass that reads it (three
in a row at priority 0), so they can't be merged. A CPU sample (macOS
`sample`) puts most of the engine's extra ~1.5 ms in Apple's OpenGL-on-Metal
starting render passes: every framebuffer switch or copy of the current
target begins a new one (~0.1 ms per capture; `glBlitFramebuffer` costs the
same). Keeping a capture buffer bound across consecutive draws into it is in;
it didn't measurably help here. Lua grew ~0.4 ms (SMBX2 packing uniforms in
`validateAndConvertVariableTable`). Android's drivers will behave differently;
measure there (Phase 7).

The ID round gives SMBX2's own objects their real IDs (before, SMATRS's 863
SMBX2-only objects in 1-1 were all ID 1), so their scripts now have work:
`blockeventmanager.lua:update` 0.81 ms, `npcEventManager.lua:update` 0.15
ms, and `mem()` reads went from ~34k to ~48k a frame. LuaJIT aborts ~14 of
15 traces it starts each frame (`LLEAVE`/`LUNROLL`/`LINNER` in
`ffi_mem.lua`, `blockeventmanager.lua:156`, `npcEventManager.lua:184`,
`ffi_npc.lua:444`), so much of that code runs interpreted; worth a look.
The frame-831 `onCameraDraw` spike (14 ms) is still there.

bonus1: ~3.4 ms (Lua ~1.8). The engine's own part is ~1 ms.

1. **Block queries** through the block quadtree (`xtech_block_queryIntersecting`,
   patched in `core/patches.lua`): ~20 ms to ~0.15 ms a frame in Debug. A
   camera-sized query is ~0.03 ms and matches a full scan exactly.
2. **JIT flush storms.** LuaJIT keeps compiled code in 64 KB areas, and on
   arm64 every area must sit within branch range (+-64 MB) of the others. As
   the engine loads graphics, that space fills; a new area can't be placed
   (`MCODEAL`), and LuaJIT throws away *all* compiled code and recompiles. In
   1-1 that ranged from never to every 2-3 frames, at random (it depends on
   where memory lands), costing up to ~2.7 ms a frame in the compiler.
   Found with the probe's trace events plus an lldb backtrace on
   `lj_trace_flushall` (the call site follows `cmp w20, #0x1b`, 27 =
   `MCODEAL`). Fix: `boot.lua` sets `sizemcode=8192` (one 8 MB area, equal
   to SMBX2's `maxmcode=8192`) before anything compiles. SMBX2 never sees
   this: it runs 32-bit. What's left is SMBX2's own `maxtrace=5000` limit: one
   flush right after loading (`__onInit` compiles thousands of traces), and
   another every few thousand frames, each costing a frame or two of ~10 ms.
3. **`mem()` reads through the FFI.** `ffi_mem.lua` calls
   `LuaMisc::ffi_mem_get` through a C function pointer (`__xtech_ffiMemGet`,
   set in `xtech_lua_register_bindings`), which LuaJIT compiles into traces;
   no symbol export needed, so it works the same on Android. `mem_get` also
   skips its ~130 pointer-global compares for addresses in the made-up array
   ranges. One read: 50 ns -> 6 ns; `player.x`: 137 -> 50 ns (the rest is
   SMBX2's class lookup). Checked: 27,794 reads across all arrays and globals
   gave identical results both ways. Writes (~90 a frame) stay on luabind:
   some reach engine code, and an FFI-called function must never call back
   into Lua.

Performance round (2026-11-05), each step measured on 1-1 frames 300-900 with
`nosample`. A macOS `sample` of the running game (no probe) found most of
these; see "Measuring" for how.

4. **The sizable list once a frame.** SMBX2's `iterateSizable` reads the
   list's length at every step, and each read rebuilt it (scan every block,
   sort): `memSizableBlockCount` was ~470 of `mem_get`'s 839 samples.
   Now it's rebuilt once a frame (`xtech_lua_memNewFrame`) and after SMBX2
   writes the count or the list (spawning or deleting a sizable).
   `sizable.lua:onDraw` 0.97 -> 0.08 ms; frame 6.57 -> 5.75.
5. **No tail calls in `ffi_mem.lua`.** LuaJIT counts every tail call in a
   trace against its loop-unroll limit (`loopunroll`, 15, `lj_record.c`
   `lj_record_tailcall`), and the counter only resets when a trace starts.
   `mem()` -> `readmem` -> the FFI call was 2 tail calls per read (3 with
   the probe on), and SMBX2's generated field getters (`"=!Block:x"`,
   `ffi_utils.lua`) add one more, so any trace with more than a handful of
   reads aborted (`LUNROLL`). Results now go through a local. 5.75 -> 5.44;
   aborts 13.7 -> 7.5 a frame.
6. **Block and BGO ID scans in the engine.** `Block.iterateByFilterMap` /
   `iterate(ids)` (and BGO's) read every object's ID through `mem()`:
   `darkness.lua:964` and `blockeventmanager.lua:131` each read 14,000 block
   IDs a frame. Patched (`core/patches.lua`) to `__xtech_ffiBlockNext` /
   `__xtech_ffiBgoNext`, which find the next matching engine index, still
   fresh at every step like SMBX2's loop; the ID map becomes a byte table
   (`core.idFilter` in boot.lua, refilled when a loop starts).
   `BGO.getIntersecting` uses the BGO quadtree (`xtech_bgo_queryIntersecting`).
   `mem()` reads 48,200 -> 17,600; `blockeventmanager` update 0.38 -> 0.13
   ms, `darkness` `onDraw` 0.23 -> 0.05.
7. **Pointer globals by binary search.** Global reads walked all ~100
   pointer globals first; reads of object counts (in every BGO field
   access) made that `mem_get`'s hottest part. `mem_get` samples 281 -> 66.
8. **LuaJIT's penalty cache: 64 -> 1024 slots** (`smbx2compat/luajit.patch`).
   A spot that keeps aborting is blacklisted after ~10 aborts, but LuaJIT
   remembers the last 64 spots only; SMATRS has hundreds, so they pushed each
   other out and the same traces were recorded and thrown away every frame.
   Each abort is also a C++-style throw, and on macOS arm64 every throw makes
   dyld look up unwind tables (`_dyld_find_unwind_sections`), so aborts cost
   far more than their recording. The table moved out of `jit_State`: the
   arm64 VM reaches the dispatch table past `jit_State` with 12-bit offsets
   (`GG_G2DISP` must stay under 4096; it went 3992 -> 2976). Aborts 7-10 ->
   ~0.9 a frame; the trace compiler (`lj_ir_kgc`, unwinding) dropped out of
   the sample. Over two minutes, compiling settles at ~0.2 traces a frame
   and nothing flushes.
9. **BGO writes without tree updates.** `extraBGOProperties` hides every BGO
   it draws in `onCameraDraw` and shows it again in `onDrawEnd`; each write
   ran `syncLayers_BGO` (every layer's tree). Hidden writes now just store
   the value (drawing checks `Hidden`, as after `ShowLayer`), and location
   writes resync only when the location changed (`BackgroundMemory`,
   mememu.cpp). `extraBGOProperties` `onDrawEnd` 0.10 ms -> off the list.
10. **BGO count in one call.** Every BGO field read checks the BGO against
   `bgoGetCount()`, two `mem()` reads; now `__xtech_ffiBgoCount` (patched).
   `mem()` reads 17,600 -> 11,700; frame 4.45-4.47 over 3 runs.

Tried and dropped: `hotloop=56,hotexit=10` (LuaJIT's defaults; SMBX2 sets 3)
and `maxrecord=4000` both measured slightly worse; `loopunroll=60` removed
the tail-call aborts but not the time (step 5 does it without the side
effects). `SMBX2COMPAT_JITOPT` (boot.lua) sets JIT options for such trials.

**Open:** since the FileFormats round, every 1-1 run has had one ~31-35 ms
frame (onTick ~15 ms, heap +1.9 MB, dozens of traces compiled); not looked at
yet. The audio round's runs didn't show it (worst after frame 100: ~19-23 ms),
except one sound-off run with a 96 ms frame (frame 187, all in `onDraw`).
The engine's part also went from ~1.1 to ~1.85 ms a frame. Before that, a
rare single frame of ~60 ms (about 1 run in 5; not caught yet). The probe's "slowest" line shows the
events and heap change of such a frame; a large GC step is the main suspect
(SMBX2 runs the GC by hand in `onDrawEnd`, `main_events.lua`).

**Candidates, roughly in order of expected payoff (measure first):**
0. **Struct views.** The 11,700 `mem()` reads left in 1-1 are ordinary field
   reads (`v.x`, `v.id`, `v.width` in `blockeventmanager`, `blockutils`,
   `extraBGOProperties`, `sizable`). Each costs an FFI call plus `mem_get`'s
   range lookup and mememu's field tables (~10-20 ns).
   `extraBGOProperties` `onCameraDraw` (~0.25 ms) is the top listener.
   Scoped 2026-11-05 and parked until the Odin 3 needs the speed; expected
   gain ~0.1-0.25 ms a frame in 1-1 (more if the JIT optimises better
   without the opaque C call). Plan:
   - Not an option: laying `NPC_t` etc. out as SMBX's structs (doubles,
     16-bit VB bools, SMBX padding) would rewrite the engine and its
     fixed-point maths.
   - How reads go now: SMBX2's `ffi_utils.lua` `getFactory2` generates one
     getter per field (chunk `"=!Class:field"`): `classValidityChecker(obj)`
     unless `alwaysValid`, then `metadata.get(obj)` or
     `readmem(obj._ptr + metadata[1], metadata[2])`, then `metadata.decoder`.
     Offset-based fields: NPC 51, Block 13, BGO 11, Player 148.
   - Engine side: export per class (Player/NPC/Block/BGO) the array's base
     pointer, `sizeof` the object, and the plain fields as
     {SMBX offset, engine offset, engine type}. Generate it from mememu's
     tables (`buildTable()` in each `*Memory` class, ~336 `insert(0x...)`
     calls): the `insert(off, &NPC_t::Field)` overloads give the engine
     offset; the lambda ones (bitfields such as `Bouce`, and fields whose
     setters have side effects, e.g. `RealSpeedX` pushing
     `NPCQueues::Unchecked`) stay on `mem()`. The engine arrays are static,
     so a base pointer stays valid for the level; offsets are measured in
     the built engine, so Android needs nothing extra.
   - Lua side: patch `getFactory2` (`patches.lua`) so exported fields read
     with one FFI load: engine index from `_ptr` (our made-up range:
     `(_ptr - rangeBase) / smbxStride`), then convert exactly as mememu's
     `valueToMem` does per `FIELDTYPE` (num_t fixed-point -> double, bool
     -> SMBX's -1/0 or `~= 0` for `FIELD_BOOL`, integer widths). Keep the
     validity check and decoder.
   - Stay on `mem()`: all writes (quadtrees, NPC queues, layer sync), string
     fields, lambda fields.
   - Must have: a check mode that, for a few hundred frames, reads every
     patched field both ways on every object and logs mismatches.
   - Prototype on BGOs first (11 fields; `extraBGOProperties` is the top
     listener), measure, then do the rest.
   - The class layer around the read costs more than the read (candidate 1);
     struct views don't touch it.
1. **SMBX2's class lookup** around `mem()` (`player.x` is ~50 ns, of which
   the read is 6). The sampler shows `ffi_player.lua` `__index`/`get` and
   `classValidityChecker` near the top. Patch carefully: these are SMBX2's
   semantics.
2. **The other full scans in SMBX2's `ffi_*.lua`.** Each is O(objects) `mem()`
   calls per call:
   - `NPC.iterateIntersecting`/`getIntersecting` (`ffi_npc.lua:577`) — the
     NPC tree;
   - `BGO.iterateIntersecting` (`ffi_bgo.lua:345`; `getIntersecting` is
     done) — `treeBackgroundQuery`;
   - `Block.get(id)`/`NPC.get(id)`/`getByFilterMap` reading the type of
     every object (the iterate versions are done);
   - `Events.get(name)` and `Layer.get(name)` reading every name as a string.
     `ffi_events` runs `Events.get` on every triggered event
     (`onPostEventDirect`). Use the engine's `FindEvent`/`FindLayer`.

   Patch these the way `patches.lua` patches the block queries, keeping
   SMBX2's ordering and loop keys. Check the NPC index mapping (SMBX2's
   `NPC(idx)` is 0-based).
3. **Allocation.** String reads build a new `std::string` and Lua string on
   every call. `PlayerSettings`/`Animation` objects and the iterator closures
   are new tables each call.
4. **Logging in hot paths.** mememu's `MemEmu:` warnings aren't capped (a
   per-frame one once logged 29,000 lines). Cap or rate-limit them like
   `mem_unknown`.
5. **Load time.**
   - `npcconfig.loadAllTxt` probes `npc-1..1000.txt` (and blocks to 2000)
     through `core.resolve`'s case-insensitive lookups. Cache directory
     listings.
   - `extrasettings.lua` parses layout JSON on first use per ID.
6. **Android specifics** (with Phase 7). Confirm LuaJIT's JIT is actually on
   for arm64 Android (the probe's first line says `jit on`/`OFF`). LuaJIT
   disables itself if the very first code area can't be allocated. The
   one-area fix above matters there too (same arm64 branch range). Then
   measure on the Odin 3 itself.

## Milestones

1. M0 — `onLoop` errors no longer crash (Phase 0) — reached 2026-11-04
2. M1 — all SMATRS scripts load, stubs logged (Phase 1) — bonus1 boots SMBX2's
   full library set as of 2026-11-04; SMATRS 1-1 not tried yet
3. M2 — 1-1 playable on desktop, rough visuals (Phases 2–3)
4. M3 — 1-1 looks right (Phase 4)
5. M4 — Chapter 1 playable on desktop (Phases 5–6)
6. M5 — Android build with Lua runs the smoke level (Phase 7 setup)
7. M6 — SMATRS on Android

Phases 0–1 are days of work; 2–6 are the bulk and realistically take weeks to
months. Phase 7 setup can start any time after Phase 0.

Before M6: a memory leak audit (Jake asked, 2026-11-05), since our changes
keep engine resources across levels. Each level gets a fresh Lua state, so
Lua's own heap is freed with it; the risk is engine-side things the Lua side
creates or registers: script pictures and capture buffers (FBOs, GL textures)
and shaders (`xtech_lua_draw.cpp`, `render_gl_script.cpp`), sprite overrides
and their backups (`load_gfx.cpp`), audio chunks/streams
(`xtech_lua_audio.cpp`), `mem()` stores and caches, the once-only log sets,
`CustomParams` strings, the collision group tables. How: (1) a soak run
that loads levels over and over (1-1, 2-1, the smoke levels; dying reloads)
and logs resident memory and GL object counts per load; growth per load
points at a leak; (2) macOS's `leaks` tool on the running game (comes with
Xcode's command-line tools; check it's there first) and an
AddressSanitizer build (`-fsanitize=address`, part of clang, no install) for
use-after-free and overruns; (3) read each place above for a matching
free/reset at level unload; (4) the same soak on the Odin (Android's
`dumpsys meminfo`).

*Done on the Mac (2026-11-06):*
- Every core-mode level start logs one line, `[smbx2core] memory: ...`
  (`logMemory` in `xtech_lua_main.cpp`): footprint and resident MB, the
  closed level's and the loading screen's Lua heap, textures, GL programs,
  capture buffers, the session caches, handles left over, sprite overrides,
  sounds. On the Odin the same line goes to its log (resident from
  `/proc/self/statm`; no footprint there), so a shared log shows growth.
- Soak: 1-1, 2-1, 1-4 and 2-7 entered from the map four times over (33 level
  starts, `test/sweep/episode.sh`). Caches fill in the first round and stay:
  script pictures 1912 (9 MB of file data kept), file cache 2933 files
  8.8 MB, session cache 2.7 MB, kept GL programs 151, textures ~100-115.
  Each level's Lua state (~120-240 MB in SMATRS) is freed with it.
- Found and fixed: the loading screen's Lua state grew ~0.5 MB a load (3.9
  to 15.5 MB over 32). SMBX2's `require.lua` lists contexts in
  `childEnvsByGlobal`, and LPegLJ keeps pattern values in `valuetable`;
  both are tables whose entries keep themselves alive (LuaJIT's weak tables
  aren't ephemerons), so every loading screen's context stayed. Windows
  SMBX2 has the same state (LunaLua keeps it for the session), so it most
  likely leaks there too. `core/loadscreen.lua` now drops both before each
  init. After: it cycles 3.8-8 MB with the garbage collector; resident
  memory levels at ~280 MB in rounds 3-4 (it was still rising at 289).
- `leaks` on the running game (Release re-signed with get-task-allow): 20
  KB, all macOS's own (Shortcuts service connections, NSUserDefaults made at
  start), none in the engine or our layer.
- Read for frees at level end: script pictures (textures freed each level,
  file data kept by design), shaders/capture buffers (`drawReset` ->
  `releaseProgram`/`scriptBufferFree`, every GL create has its delete),
  sprite overrides (`SpriteOverride_Reset` puts the backups back and frees
  the override's data), sounds (freed with the Lua state), `mem()` stores and
  folder listings (cleared per level), collision groups (cleared per level).
- Not done: an AddressSanitizer build (done 2026-11-06, below). On the
  Odin: read the memory lines in a long session's log.

*After the TheXTech merge (Jake asked, 2026-11-06; done the same day):*
on the merged engine (TheXTech `bc30bf2f` -> `69d73af1`), Release build.
- The soak as above (1-1, 2-1, 1-4 and 2-7 from the map, four rounds, 33
  level starts): flat once round 1 fills the caches. Resident 263-277 MB
  in rounds 2-4, textures 103-116, GL programs 154, no script errors;
  open files (~50) and threads (8-10) steady (`lsof`/`ps` every 30 s).
- Episode restarts: SMATRS's main-menu Quit calls `Misc.exitEngine`, a stub
  until now, so the episode couldn't be left (on Android only Home got out).
  It now leaves for the menu (see CLAUDE.md, "Episodes"). Continue from the
  library, Quit, Continue again, 19-23 times in one process: resident flat
  at ~189 MB, textures 429, programs 71.
- Found: the loading screen's state still kept each load's context (~0.4 MB
  and 3 images), now through LuaJIT's compiled traces, which hold the
  tables they were compiled against until the next trace flush (every 4-16
  loads here: a 2-9 MB sawtooth). A probe walking strong references from
  the registry found no path to the old contexts; flushing the JIT freed
  them all. `core/loadscreen.lua` now flushes that state's traces before
  each init: its heap stays at ~1.9-2.4 MB and its images at 6 (episode
  restarts) or 25-27 (level changes); resident levels at ~258 MB in round 2.
  The memory line now counts that heap after a full collection (it showed
  garbage as growth); the first version collected without swapping the
  state's draw tables in, so its image finalizers freed from the level's
  table and its own handles stayed (fixed before commit).
- `leaks` on the running Release game after the soak: 418 objects, 20 KB,
  all macOS's own (XPC connections, NSUserDefaults), as before.
- Read for frees: the open single-file save (`s_open_gamesave`, closed by
  `CloseSave` before every reopen), `m_no_tint_program` (reset with the
  others in `render_gl_frontend.cpp`), LevelSaveEntries (every add looks
  the level up first: one entry per level file).
- Two episodes of different modes in one process: done in the next round
  (below). The Odin's memory lines: not yet.

*AddressSanitizer and the SMBX/SMBX2 switch (Jake asked, 2026-11-06):*
- Test options (`test/sweep/README.md`): `SMBX2COMPAT_QUITAFTER=N` leaves
  each episode N frames in, as `Misc.exitEngine` does (both now call
  `QuitEpisodeToMenu` in `game_main.cpp`), so SMBX-mode episodes can be
  left in test runs too; `SMBX2COMPAT_LIBCYCLE="a|b"` makes the library
  select whichever of those episodes was played least recently.
- SMATRS (SMBX2) and The Invasion 2 (SMBX) in turn through the library,
  Release, 15 minutes: 48 episode exits (24 SMATRS starts), default
  sprites switched each way every time (0.4-2.5 s), no script errors.
  Resident 174-200 MB, footprint levels at 332-340 MB after ~5 minutes,
  textures 445-449, GL programs 71, loading screen's heap ~1.9 MB.
- `build-asan` (Debug, `-fsanitize=address`; engine and script library,
  not LuaJIT or the external libraries; see CLAUDE.md, Build): no reports
  in the regression set (`REG_SLOW=3 reg.sh`; results as expected), the
  switch loop (10 minutes, 29 exits), the map soak (`episode.sh` with
  `levels-sample-2026-11-06.txt`, 12 levels and the map between) or 16
  rounds of a library import (zip dropped on the window, imported over the
  existing folder from round 2), play and Quit. A deliberate overflow in a
  small program checked that reports reach `log_path`.

*The Mac after the Android round (Jake asked, 2026-11-23):* `0eeffd4d`
(the 15 commits from the Windows PC: GLSL ES, sleep, Ikoonat's menu).
- Regression set as expected on Release and on ASan (`REG_SLOW=3`), no
  ASan reports. 1-1 Release, 3 runs: 5.26-5.74 ms a frame (Lua ~3.1,
  engine ~2.3; 6.5 on 11-06 at full draw rate), loads 3.4-4.9 s.
- Desktop shaders unchanged: 1-1, 2-1 and the map's screenshots right; the
  map terrain still settles at 16 pieces (`128*16 >> 2`).
- The soak (`episode.sh`, the 11-06 sample, 12 levels): no script errors;
  memory grows only with the caches at new levels (kept programs 75 ->
  169, script pictures 1256 -> 2906), no handles left.
- Switch loop, 5 minutes: 15 exits, no errors, resident 166-168 MB,
  textures 448, GL programs 71. Library import (zip, twice, play, quit) in
  a scratch folder: fine.
- Ikoonat's menu on the Mac (Start + Drop, `SMBX2COMPAT_PADKEYS`, new):
  opens over SMATRS's title, Continue resumes, Quit to Library leaves.

*A second SMBX2 episode: Luigi's Lost Memories (Jake, 2026-12-02).* On
the Odin it stopped at its first scene ("Press JUMP to wake up!",
`!Memory Center`): the level's "Hold in Place" event sets player controls
(Down) and the script waits for `player.rawKeys.jump`. LunaLua's raw keymap
is what SMBX read from the devices, before `ForcedControls`; ours copied
the player's keys after it, so Jump never showed. The engine now keeps
`Controls::g_rawControls` (players 1-2, right after `Record::Sync`) and
`core.updateRawKeys` reads them (`xtech_input_rawKeys`); Ikoonat's menu
combo reads them too, so it opens during such a cutscene. Checked on the
Mac from the title screen (new game, intro not skipped): Luigi wakes and
walks. Not yet looked at: the rest of the episode. On the Mac's 1280x720
view its sky and mountains stop 1024 px across (the Odin's 4:3 picture
didn't show it).
Also: `--library-import` copied episodes to `<user>/worlds/` (the asset
pack, which names the worlds folder, isn't chosen yet there), so the Mac
library didn't list them; it now reads the pack's id from `gameinfo.ini`.
Episodes can be hidden in both libraries (`hidden` in `library.ini`), for
the asset pack's own, which can't be removed. Luigi's Quest - Trouble in
Sarasaland (V1.1.5) imports and plays its opening cutscene without script
errors on the Mac (its dialogue boxes ran off the right edge only while
the test window was 688 px wide, narrower than SMBX2's 800). Jake saw an
"Assertion failed" with it; not seen on the Mac.

*ATWE (Jake, 2026-12-02).* Two fixes. (1) `Misc.resolveDirectory` matched
folders case-sensitively; SMBX2's playerManager uppercases costume names
(`costumes/luigi/SMW-LUIGI-EPISODE` for the episode's `SMW-Luigi-Episode`),
so `Player.setCostume` failed in `onInit` and the episode's `luna.lua`
stopped there. `host.lua`'s `findDirCI` now matches each part like
Windows. (2) Its smwMap (a level drawn wholly by script) parks the player
in section 1, which the map doesn't define (no area); TheXTech's
`CenterScreens` shrinks the view to a smaller section, so the screen was
0x0 (a dot). In SMBX2 mode a section without area no longer shrinks it
(SMBX never does; other small sections still do, as SMATRS has been
tested with). Then: intro, "the house of the yoshi", the map (Yoshi's
House, paths, HUD) with no script errors. Open: with TheXTech's screen
sized to the window (the Mac test settings), SMBX2 episodes drawn for
800x600 sit in its top-left (ATWE's map, Luigi's Lost Memories' sky at
1024 px); SMBX2 itself is always 800x600 unless a script sets a size.

## Risks

- **Scale:** SMATRS leans on almost all of SMBX2. Expect a long tail of
  "one more API".
- **`mem()` fidelity:** libraries poke undocumented SMBX 1.3 offsets; every one
  needs a mapping.
- **Shaders / `lib3d`:** the 3D world map renders since 2026-11-05 (Phase 6);
  its cost per frame isn't measured yet.
- **Licensing:** SMBX2's built-in libraries and SMATRS assets are fine to use
  privately, but never commit or redistribute them.
- **Separate fork:** we no longer merge upstream, so fixes from vkdfkc or TheXTech
  have to be cherry-picked by hand if ever wanted.

## Decisions (Jake, 2026-11-04)

1. **SMBX2 built-in libraries:** approved downloading the SMATRS "Download All"
   bundle to extract `data/scripts` and `data/graphics` (kept in
   `../TheXTech-data/`, nothing from it is run, never committed).
2. **Target device: AYN Odin 3** (Android handheld, arm64, built-in gamepad).
   So: **arm64-v8a only** (+ x86_64 for the emulator); the built-in controls map
   through SDL's game-controller support, so touch controls are low priority. VERIFY
   the device's GLES version and screen resolution when Phase 7 starts; SMATRS
   targets SMBX2's 800×600, so expect letterboxing or a widescreen pass.
3. **World map:** ~~start with a simple level list~~ (2026-11-05) play it as
   intended, through SMATRS's own 3D map level; see Phase 6.
4. **Android data:** ~1 GB sideloaded to the device is fine.
5. **Approach:** run SMBX2's real built-in libraries on an emulated LunaLua core
   (explained in "Strategy decision" above).
6. **Separate fork:** don't merge from vkdfkc or TheXTech going forward; the
   `upstream` remote stays only for reference. Engine code can be changed freely.
7. **Tools:** ask before each install (lldb/Xcode, Android SDK/NDK, Gradle).
8. **LunaLua source:** approved cloning it as a read-only reference (done, see
   Phase 1 plan item 5).
