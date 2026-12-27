# Changelog

## v1.3.6 (December 2026)

A small update. If you use 1.3.1 to 1.3.4, please read the notes of 1.3.5 below: update in the order given there.

### Fixed
- **Aseprite could stop connecting when it stayed open for a while without your AI client.** While the server was not running, every attempt to connect left files open, on Linux and macOS, and their number kept growing. After a long time Aseprite could fail to connect even when the server was back. The extension now cleans up after every attempt.
- **Aseprite connects again sooner after your AI client was restarted.** When the server was gone for more than a few seconds, the extension went round all five ports and could need 15 to 20 seconds to come back to the right one. It now keeps trying the port that worked before, also while it looks at the others. On Windows it also did not notice that a server had ended without saying goodbye (for example when the client was closed by the Task Manager), and waited for up to 20 seconds. It notices within about a second now.
- **macOS: `export_layers`, `export_tags_as_sheets` and the other exports no longer write two pictures to one file** when two names differ only in a way macOS does not tell apart, such as `ß` and `ss`, or `é` stored as one character and as two. The second one gets a number, as names that differ in upper and lower case do already. File names on Windows and Linux are the same as before.
- While the extension was looking for the server, the window could stand still for a second now and then, when another program that does not answer uses one of the five ports. It is about 0.2 seconds now.
- The port you choose in Help → MCP Pro: Settings is kept while the server is away. Before, the extension moved on to the next port after the first failed attempt.

Only the extension has changed. The server has a new version number and is otherwise the same.

**How to update without losing your settings:** copy the new files over the old ones. INSTALL.md used to say "delete the old extension folder" first, but `__pref.lua` in that folder holds your port and your Godot auto-sync settings. If you deleted it in an earlier update, set them again once.

### Tested
- With the official Aseprite 1.3.18.7 on Windows 11, Linux (Ubuntu 22.04) and macOS (Apple silicon): all 129 tools, a server that ends without a word and comes back 1 to 25 seconds later (connected again within 2.3 seconds every time), and stopping and starting the server 60 times in a row.

### Known limits
- When the server comes back on **another** port than before, connecting again can still take a while: up to 21.5 seconds in our tests on Windows (24.5 seconds with 1.3.5). This happens, for example, when another program has taken the port in the meantime.
- Node.js 26: use 26.15.1 or later. Earlier versions of 26 have a security problem in Node.js itself (CVE-2026-143945).

## v1.3.5 (2026-12-27)

**Please update if you use 1.3.1 to 1.3.4.** With these versions Aseprite can freeze, for up to an hour, at the moment you close or restart your AI client (Claude, Cursor, ...). If you have to end Aseprite then, changes you had not saved are lost. We saw it on Windows; the cause is the same on macOS and Linux, but we did not see it there.

**How to update:** update both parts, the extension and the server.
1. Save your pictures and close Aseprite **first**. Then close your AI client. Do it in this order until you have updated.
2. Replace the `extension` and the `server` folder and run `npm install --production` in `server` (see INSTALL.md).

The freeze is fixed in the extension: a new server with an old extension still has it.

### Fixed
- **Aseprite froze now and then when the AI client was closed or restarted** (see above).
- A command that was still waiting in a connection that had ended could run later, after your AI had been told that it failed. It is now dropped.
- **Web pages can no longer connect to the server.** The server now refuses connections that come from a web page.

### Tested
- With the official Aseprite 1.3.18.7 on Windows 11, Linux (Ubuntu 22.04) and macOS (Apple silicon, the first test there): all 129 tools, saving and overwriting, updating from 1.3.4, and stopping and starting the server again and again.

### Known limits
- macOS: `export_layers` and `export_tags_as_sheets` can write two layers or tags to one file when their names differ only in a way macOS does not tell apart in file names, such as `ß` and `ss`, or the same accented letter stored in two ways. Upper and lower case are handled. Give such layers clearly different names.

## v1.3.4 (2026-12-24)

This version is about work that got lost, or changed, without a word in the answer. Update both parts (extension and server).

### Changed — calls that worked before and are refused now
- **The Godot exports no longer replace files that are not theirs.** `export_for_godot`, `sync_to_godot_project`, `batch_export_for_godot` and the auto-sync refuse to write over a PNG that is another picture and has no `.tres` beside it, a `.tres` that is no SpriteFrames or belongs to another picture, and a `.json` that is no sheet layout. Exporting again over an earlier export works as before.
- **`export_tileset_for_godot` refuses to replace a `.tres` with the tiles of another layer or another tile size, or with settings made in Godot** such as collisions and terrains, and to replace a PNG that is another picture. Before, a second export without `name` replaced the first, and collisions were gone.
- `generate_animation_player_tres` refuses when the file also has animations no tag has, more tracks, a track for another property, or is another kind of resource. `generate_spriteframes_tres` refuses over another kind of resource. `export_atlas_texture` and `export_9patch_for_godot` refuse over files edited in Godot.
- **All of these take `overwrite: true` (new) to replace the file anyway.** The error names the file, the reason and this option. A file that Godot has only saved again is not refused. With an older extension, a call with `overwrite` is refused, and the answer to one without it says that nothing is protected (`extension_outdated`).
- `close_sprite` refuses when the sprite has unsaved changes and the copy described below cannot be written.

### Changed — other results than before
- **`close_sprite` keeps unsaved changes.** They used to be gone for good. Now a full copy is written to the temporary folder first, and the answer says where (`unsaved_copy`). The same happens when the file is saved but its type cannot hold everything, such as layers in a PNG. The copies are not deleted automatically.
- **Drawing no longer follows the settings for drawing by hand.** With symmetry, snap to grid or tiled mode switched on, `draw_rect`, `draw_line`, `draw_ellipse`, `draw_brush_stroke` and `flood_fill` drew in other places than asked, and the options of the paint bucket changed what `flood_fill` filled. Your settings are the same afterwards.
- **`flatten_sprite` keeps hidden layers that are in visible groups.** They were deleted.
- **A SpriteFrames `.tres` that you changed is kept before it is replaced:** as `.tres.bak`, with its picture as `.png.bak`. This happens when the new file lacks animations the old one had (made in Godot, or the tag was renamed), and when the old file was changed after its export, for example a speed. A file Godot has only saved again is not copied. `warnings` says so. Nothing is exported when the old file cannot be kept. Files exported before 1.3.4 do not say whether they were changed, so they are copied once when the new content differs.
- **An exported PNG that you painted on is kept as well** (`export_for_godot`, `export_tileset_for_godot` and the other Godot exports that write a sheet): the picture and its `.tres` are copied to `.bak` before they are replaced, and `warnings` says so. To compare, the export reads the old files first, so Aseprite asks for access more often (see *Not changed / limits*).
- `load_reference_image` and `create_tileset_template` no longer leave their helper layer active, so the next drawing without a layer name does not land on the reference picture.
- `duplicate_layer` with a new name is one undo step. `create_character_template` leaves frame 1 active, not frame 14.
- Exported tilesets and SpriteFrames have two more lines: `metadata/aseprite_picture` in both, `metadata/aseprite_layer` in tilesets and `metadata/aseprite_export` in SpriteFrames.

### Added — the answer now says it
The result of these calls is the same as before; the answer tells the AI what else happened and what to do.
- **Linked cels:** a change to one cel changes every linked frame. The answer lists them (`linked_frames`) and says how to change one frame only.
- **`save_sprite` to PNG, GIF and other picture files** lists what is not in the file (`not_saved`): layers, hidden layers, tags, slices, tilemaps, half-transparent pixels (GIF), the times of the frames, exact colors (GIF, JPEG and others). A copy (without `rename`) says in `note` when its colors are not the same.
- GIF: frame times that are rounded to 10 ms, half-transparent pixels that become solid or clear, colors that change (more than 256 in a frame, or nearly the same).
- Exports: a helper layer of `load_reference_image` or `create_tileset_template` is in the exported picture (layers made with this version).
- Drawing: a selection cut the drawing off (`only_selection`); the tile drawn on is used in more cells, also of other layers with the same tileset (`shared_tile_cells`); the layer is hidden or locked.
- `open_sprite`: the file is open already (`already_open`). `link_cels`: pictures that were replaced (`replaced_frames`). `delete_frame`: tags that went with it (`removed_tags`). `merge_layer_down`: a hidden layer was involved. `flip_sprite` and `rotate_sprite`: slices stayed where they were. `resize_sprite`: tiles that do not scale to whole pixels. `save_sprite` with `rename`: the auto-sync does not follow.

### License
- The MCP server's license label now matches its commercial terms: proprietary, see `LICENSE`. The Aseprite extension stays MIT. Copies of earlier versions are not affected.

### Not changed / limits
- Exporting a SpriteFrames `.tres` again still sets the speed and loop of an animation back to those of its tag, also when they were edited in Godot. The answer says so now, and the old file is kept (see above).
- With a 1.3.3 or older Aseprite extension, a Godot export without `overwrite` still replaces a file of the same name, also another picture, and the answer says so only afterwards. Install the extension of this version as well: only it can refuse.
- **More permission prompts when you export to Godot again.** Without a remembered permission, a second export asked 9 times in our test (6 to read, 3 to write), and 13 times when the `.tres` had been edited; the first one asked 3 times. Choose "Don't ask me again ... for any file in this directory" in the prompt, or give the extension full access. When you deny, the old files stay as they are.
- When the auto-sync stops because another picture is in the way, Aseprite shows nothing. `get_godot_autosync_status` has the error.
- Not noticed, as in 1.3.3: in a sheet exported before 1.3.4, an edit that only changed the color of fully transparent pixels; frames with the same picture that a WebP file joins into one, with their times; a line named `metadata/aseprite_picture` or `metadata/aseprite_export` that you added to an AtlasTexture inside a SpriteFrames `.tres`.

### Verified / not verified
- Verified on Windows 11 with Aseprite 1.3.18.6 (built from source), with and without its window: more than 1290 checks that call all 129 tools and compare the answers with the real sprite, pixels and files. More than 90 of them fail with the 1.3.3 extension. The Godot files were loaded and saved again in Godot 4.5.1 (also in its editor), then exported again. The permission prompts, saving with Ctrl+S while the auto-sync is on, and undo were also checked one by one in the window.
- **Not verified:** macOS and Linux, and other Aseprite versions.

## v1.3.3 (2026-12-16)

Every one of the 129 tools was called with good and bad input, and its answer was compared with what had really happened to the sprite, its pixels and the files. Wherever the two differed, the tool was fixed: it now does what it says, or says what it did. Update both parts (extension and server).

### Fixed — wrong results
- **Indexed sprites were exported as black pictures.** `export_png`, `export_sprite_sheet`, `export_tileset`, `export_layers`, `export_tags_as_sheets`, `export_tileset_for_godot` and `get_animation_preview` wrote the palette indices without a palette. They now write the colors you see. Transparent pixels of indexed sprites are no longer counted as black either.
- **`sort_palette` and `generate_palette_from_sprite` recolored indexed sprites.** The pixels now move along with their colors, so the picture stays the same; half-transparent entries and tiles that are in no map are kept. A sprite whose palette changes from frame to frame is refused.
- **`rotate_sprite` and `flip_sprite` damaged sprites whose cels do not fill the canvas,** and left out layers inside groups. They now turn the whole canvas. `shift_cel` moves a small cel on the canvas instead of cutting it off, and with `wrap` what hangs over the edge comes back on the other side.
- **`export_png` without `{frame}` wrote every frame into the same file.** It now writes one file per frame and lists them (`files`). `scale` works.
- **`export_sprite_sheet` ignored `json_path`, `rows`, `inner_padding`, `trim` and `scale`,** and exported all frames when the tag did not exist. All options work now; the JSON has the form of Aseprite's own sheet data; an unknown tag is an error.
- **`interpolate_frames` with 2 or more steps mixed the wrong frames.** Every step is right now, also inside groups; a fade keeps its color instead of getting darker; a cel that exists in only one of the two frames fades in or out.
- `resize_sprite` with `scale_content: false` really resizes the canvas. `flatten_sprite` no longer brings hidden layers back. `compare_frames` uses its `layer`. `draw_rect` and `draw_ellipse` outlines are outlines.
- Tilemaps: flipped tiles are reported as their tile number plus `flip_x` / `flip_y` / `flip_d` instead of a huge number; maps that start left of or above the canvas are addressed correctly by `set_tile` and `get_tile`.
- Sprites whose palette changes from frame to frame: colors are read, matched and drawn with the palette of the frame in question.
- `select_by_color` on indexed sprites compares the pixels with the color you gave, not with the nearest palette entry.
- `generate_animation_player_tres` follows the tag direction (reverse, ping-pong). `copy_between_sprites` converts colors between color modes and palettes and keeps the cel opacity.

### Fixed — success reported although nothing (or something else) happened
- **Saving and exporting:** a read-only file, a folder that cannot be created or an unknown file type is now an error. Before, Aseprite gave no sign and the tools answered "success". A failed Save As no longer renames the sprite or takes away its unsaved mark. File names a tool makes up itself (frame numbers, layer and tag names, the sprite's name) never overwrite the picture an open sprite was opened from; `save_sprite` with several frames checks this too.
- `export_sprite_sheet` and the Godot exports check the JSON and `.tres` files before they write the picture, so a failure does not leave half of an export.
- **Text that is no color** ("reddish", "#12") used to draw or store black. It is refused.
- **Numbers out of range** (zero or negative sizes, frame 2.5, opacity 300, palette index 256, scale 0 …) are refused with the allowed range instead of being clamped, rounded or ignored.
- **Drawing that could not show up** is an error or is pointed out: on a group, entirely outside the canvas, outside the active selection, on a locked layer.
- Godot tools: a mistyped project path is an error and creates no folders; a folder without `project.godot`, duplicate tag names and a JSON file that could not be written appear in `warnings`; `batch_export_for_godot` says which sprites failed.
- `undo` / `redo` return the number of steps that really happened.

### Fixed — only visible in an Aseprite with a window
- **The canvas often did not show what was drawn** until you moved the view or clicked somewhere. Every change is on the screen at once now.
- **`open_sprite` hung until the 60 s timeout on numbered pictures** (`walk1.png` next to `walk2.png`), because Aseprite asked whether to load them as an animation. It opens only the file you name; `sequence: true` (new) loads the whole sequence.
- **`link_cels` only copied the picture when the timeline was hidden.** The cels are really linked now.
- **`save_sprite` to a type that cannot hold the color mode** (an RGB sprite as `.fli`, an indexed one as `.webp` or `.jpg` …) opened an error window that had to be closed by hand. It is refused before, with the reason.
- **Layer and tag names in Japanese and other scripts were damaged in exported file names** on Windows, which could also cut the connection.
- After a Save As (`save_sprite` with `rename`) the tab shows the new name at once.
- No Console window pops up when the connection ends while a command is running.
- *MCP Pro: Settings* refuses a port the server cannot use instead of taking it silently.
- A timeout now says that Aseprite may be waiting for an answer in one of its windows.

### Fixed — HTTP mode (`--http`)
- A second client, or the same client after a restart, could not connect. Every client gets its own session now (up to 16 at a time; a session nobody has used for an hour ends).
- **The server was reachable from the whole network.** It answers only on this computer now; `--http-host 0.0.0.0` (new) opens it deliberately. Requests with a foreign `Host` header are refused.

### Updated dependencies
- `ws` 8.23.2, `@modelcontextprotocol/sdk` 1.32.2 and the packages they bring. `npm audit` listed 12 known problems in the old versions and lists none now. Node.js 20 or later is recommended: on Node.js 18 the server still runs, but `npm install` prints a warning (`EBADENGINE`). **Run `npm install --production` again in the new `server` folder.**

### Fixed — safety
- **`execute_script` could crash Aseprite** by returning a table that contains itself. Such values, functions, infinity and broken UTF-8 are answered as text. An answer that cannot be sent is an error at once instead of a timeout.
- Cels are no longer moved to places an `.aseprite` file cannot hold (beyond 32767 pixels), where they would be lost after saving.
- An answer over 100 MB is an error instead of a lost connection.
- Absurd sizes (a character template of 100000 pixels, tile index 20000, a map cell at 65000/65000, a 4000x4000 sprite at scale 8) are refused before Aseprite runs out of memory.
- **Everything an AI draws can be undone.** `put_pixel`, `put_pixels`, `replace_color`, `outline`, `clear_image`, `set_image_data`, `set_tile`, `fill_tiles`, `apply_dither`, `flip_sprite` and `shift_cel` changed pixels without an undo step. Each call is one undo step now.
- `close_sprite` and `set_active_sprite` no longer pick a sprite by a similar name; when several open sprites match, they list the ids. `close_sprite` and `get_sprite_info` accept `id`.

### Changed — worth checking if you use it in scripts
- Calls with impossible input that used to answer "success" now return an error.
- `close_sprite` needs the whole file name (with its type), or better the `id`.
- `export_layers` with format `aseprite`: each file holds its layer alone (before, the others were in it, hidden).
- `get_image_data` with `hex_array` gives up to 4 million pixels; use `base64_png` for more.
- `close_sprite` / `get_sprite_info` by `id`, the `sequence` of `open_sprite` and the offsets of `set_image_data` need the 1.3.3 extension too. With an older one the server says so instead of doing the wrong thing.
- `export_png` for an animation without `{frame}` writes `name001.png`, `name002.png` … instead of one `name.png`.
- `get_tile` answers `tile_index: -1, empty: true` outside the map.
- `export_tileset_for_godot` refuses a `tile_size` that differs from the tiles (it cut them up before), and finds the texture path inside the Godot project like the other exporters.
- Exported PNG files are always RGBA.
- The first time `export_gif` overwrites an existing file, Aseprite asks for permission to access it.
- HTTP mode: clients on other computers need `--http-host` now.
- New fields in answers: `note`, `warnings`, `files`, `drawn_color`, `empty_tiles_added` and a few more. No field was removed.

### Tests
- New `npm run test:truth`: 978 checks that call all 129 tools through the real server and extension in a headless Aseprite (with a settings folder of its own; 986 with `-- --window`, in an Aseprite with its window) and compare answers with the real state. About 450 of them fail with the 1.3.2 extension.
- The Godot resources were loaded in Godot 4.6.2 (regions, margins, durations, names with quotes, 9-patch, tile set).

### Verified / not verified
- Verified on Windows 11 with Aseprite 1.3.18.6 (built from source): all checks in batch mode and again in an Aseprite with a window; by hand: permission windows (allowed and denied), Ctrl+Z, auto-sync through Ctrl+S, the Help menu windows, reconnecting, a 4096x4096 sprite.
- **Not verified:** macOS and Linux with this version, and other Aseprite versions.

## v1.3.2 (2026-12-10)

Two fixes found while checking the package on Linux, plus Linux notes. Update both parts (extension and server); the server change is the version number only.

### Fixed — extension
- **`export_gif` and `save_sprite` to a flat format hung until the 60 s timeout on a fresh Aseprite profile.** Aseprite shows "File format doesn't support Layers/Tags — continue?", the "GIF Options" dialog and "Export the animation as a sequence?" whenever a UI exists, even for `SaveFileCopyAs { ui = false }` and `Sprite:saveCopyAs()`. Nobody answers them during an MCP call. Profiles where "Don't show this alert again" had been ticked never saw them, which hid the bug. The extension now turns these alerts off only while it saves (Aseprite then uses "Yes" and the stored options) and restores the user's settings afterwards. Also applied to `export_layers` for single-frame sprites. This is not Linux-specific: any OS with a fresh Aseprite profile is affected.

### Fixed — package
- **Release zip paths.** The v1.3.0 and v1.3.1 zips were made with Windows PowerShell's `Compress-Archive`, which stores paths as `extension\plugin.lua`. Info-ZIP `unzip` converts them (with a warning), but Python's `zipfile` and some Linux archive managers unpack 108 flat files with backslashes in their names. `build-release.sh` now writes the zip with `/` and checks the layout.

### Verified / not verified
- Linux (Ubuntu, Node 24): Aseprite 1.3.18.6 built from source, extension and server from the release zip, 24 tool calls over MCP stdio (drawing, frames, tags, colour tools, PNG / sheet / GIF / per-layer export, `.aseprite` save, Godot export) with a fresh Aseprite profile. The user's alert settings were unchanged afterwards.
- **Not verified:** the alert fix on Windows and macOS with a fresh profile (same Aseprite code path, so expected to behave the same), and Aseprite's official Linux builds (only a source build was used).

## v1.3.1 (2026-12-08)

Connection-stability fix for a user report against v1.2.2 on Windows 11 + Claude Desktop: (1) two MCP server processes are started, one fails with `EADDRINUSE` and never recovers; (2) the Aseprite extension connects twice and keeps connecting and disconnecting. Neither was fully fixed by the fixed-port / generation-tag work in 1.2.1 or the connect guard in 1.3.0.

### Root cause
- **Server, symptom 1:** every server process tried to own an Aseprite port by itself. With `ASEPRITE_MCP_PORT` pinned (or when two processes scanned at the same moment — the free-port check and the bind were two separate steps), the second process hit `EADDRINUSE`, logged "will retry on first command", but never retried: the failed WebSocket server object stayed set, so `connect()` returned early forever and every tool call answered "Aseprite is not connected". Without a pin the second process landed on 6516, which the extension (one socket, sticky to the port that worked) never dialled. Whichever process the client talked to might be the one without Aseprite. Processes also stayed alive after the client closed their stdin, keeping the port and the Aseprite socket.
- **Extension + server, symptom 2:** Aseprite's `WebSocket` (IXWebSocket) reconnects on its own by default, in parallel with the extension's own reconnect timer. A superseded socket came back as a second connection, and the server's "newest connection wins" rule closed the live one in its favour; the extension then reconnected and kicked the other one off — a self-sustaining connect/disconnect loop. Any second socket (a leftover one, or a second Aseprite window) triggered the same fight.

### Fixed — server
- **One primary per port, other processes become proxies.** A process that finds the port taken probes it (`GET /aseprite-mcp-pro/hello`); if an Aseprite MCP Pro 1.3.1+ server owns it, the process attaches as a proxy (`/aseprite-mcp-pro/peer`) and forwards its commands through the primary's single Aseprite connection. All processes of a client therefore reach the same Aseprite, with or without `ASEPRITE_MCP_PORT`.
- **Takeover:** when the primary exits, a proxy re-runs the election within ~0.25 s and binds the port; the extension reconnects to the same port.
- **Standby instead of dead:** a port held by something else (another program, or an older Aseprite MCP Pro) is skipped; if no port is usable the process retries every 2 s and on every tool call instead of staying broken. The bind is attempted directly (no separate free-port check to race).
- **Duplicate Aseprite sockets are rejected, not obeyed.** v1.3.1 extensions send a `hello` (instance id + connection generation). A newer generation of the same Aseprite replaces the old socket; a same/older generation, a silent extra socket next to an identified live one, or another Aseprite window while the current one is healthy is rejected (`rejected` notice, close 4001/4002) and the live connection stays. Extensions older than 1.3.1 (no `hello`) keep the old behaviour.
- The server exits when the MCP client closes stdin (stdio mode), releasing the port to the next process.
- `get_server_info` adds `mcp_server` (`role`: primary / proxy / standby, `port`, `pid`, `proxies_attached`).

### Fixed — extension
- The library's built-in auto-reconnect is pushed out (`minreconnectwait`/`maxreconnectwait` = 1 h); the extension's timer is the only reconnect path. An OPEN on a socket the extension already dropped is closed immediately.
- Sends `hello` with its instance id and generation after every connect; handles the server's `welcome` / `rejected`.
- **Backoff:** connections that die within 10 s count as flaps and back off exponentially (3 s → 60 s); a rejection backs off as well, and a "busy" rejection (another Aseprite owns that server) moves on to the next port. Help › MCP Pro: Reconnect resets the backoff. The Status dialog shows "retrying in N s" and `get_server_info.connection` reports instance id, generation, flap count and last rejection.

### Tests
- New `npm test` (`mcp/server/test/connection.test.mjs`, Node's built-in runner, 11 tests): two servers on a pinned port (primary + proxy, both reach Aseprite), two scanning servers share one port, proxy takeover after the primary exits, standby on a port held by a foreign program, proxy errors while Aseprite is absent, a zombie socket from the same instance is rejected without dropping the live one, repeated duplicates never flap the live socket, a newer generation replaces the old one, a second Aseprite instance cannot steal a healthy connection, legacy (no-hello) clients keep newest-wins, and the hello endpoint. The same scenarios against the v1.3.0 server reproduce both symptoms (second process: `EADDRINUSE`, then "not connected" forever; live socket closed by a duplicate).
- `npm run lint` (`tsc --noEmit`, strict) passes.

### Verified / not verified
- Verified: the server-side behaviour above on Windows 11 (Node 24) with a scripted fake extension, plus a smoke run of two real `node build/index.js` processes on a pinned port (one primary, one proxy; closing the primary's stdin makes it exit and the proxy takes the port over).
- Verified live (2026-12-08) against Aseprite 1.3.18.6-dev on Windows 11 with the 1.3.1 extension and two real MCP client processes (MCP SDK over stdio), in both auto-port and pinned-port (`ASEPRITE_MCP_PORT=6515`) modes: one server became primary and the other a proxy (no EADDRINUSE dead end), both could drive Aseprite (`create_sprite` through one, `get_sprite_info` through the other), and after the primary exited the proxy took the port over and the extension reconnected within 5 s. A single connection stayed up for 70 s with an unchanged generation (no connect/disconnect loop). The extension's port scan and the Status / log views were checked in the UI.
- **Not verified:** Claude Desktop itself as the client (the test used a scripted MCP client), Aseprite versions other than 1.3.18.6, and the reporter's exact setup. The claim that Aseprite's WebSocket auto-reconnects by default comes from the IXWebSocket defaults, not from the reporter's logs.
- Mixed versions: while a 1.3.0 server held 6515, the 1.3.1 extension stayed on it and the new servers could not reach Aseprite, as documented — update both parts.

### Fixed (found during the live check)
- Connection errors repeated "Make sure the Aseprite MCP Pro extension is installed and Aseprite is running." twice.

## v1.3.0 (2026-11-27)

Aseprite 1.3.18 integration release: Godot auto-sync on save, a native "Godot SpriteFrames" export format, an eyedropper tool and tile-rect tools — plus fixes to the Godot exporters and the end of the Console window popping up on every connect. **129 tools** (66 in `--lite` mode). Tested live against Aseprite 1.3.18.6; generated resources verified loading in Godot 4.6.2. Every new Aseprite API is feature-detected, so older Aseprite 1.3.x keeps working.

### Added
- **Godot auto-sync on save** — `enable_godot_autosync`, `disable_godot_autosync`, `get_godot_autosync_status`. After every save of a `.aseprite` file (Ctrl+S in Aseprite, or `save_sprite`), the extension re-exports the sheet PNG + SpriteFrames `.tres` into `<godot_project_path>/<target_dir>` with the same options as `sync_to_godot_project`. The configuration is persisted per file path in the extension preferences and re-attaches when the file is reopened (also after restarting Aseprite). The export never re-saves the source sprite. **Requires Aseprite 1.3.18.2+** (API 41, sprite `save` event); older versions get a clear error.
- **"Godot SpriteFrames" file format** — File › Export As… `name.spriteframes` (or `aseprite -b x.aseprite --save-as x.spriteframes`) writes `name.tres` + `name.png` next to it, plus a small JSON manifest in the `.spriteframes` file. The texture path is `res://…` when a `project.godot` is found above the folder, else relative to the `.tres` (Godot resolves it). Opening a `.spriteframes` file reports "import not supported". A dedicated extension is used because Aseprite matches only the last extension (so `.spriteframes.tres` cannot work) and claiming `.tres` would hijack a generic Godot resource extension. **Requires Aseprite 1.3.18+** (API 40, `plugin:newFileFormat`); not registered on older versions.
- **`pick_color`** — samples the composited sprite (all visible layers) at x,y on any frame, returning `#RRGGBBAA`, and can set the result as FG or BG (left untouched by default). Uses the native `app.useTool{ tool="eyedropper" }` on **Aseprite 1.3.18+**, and an equivalent Lua composite on older versions (`method: "composite"` forces it).
- **`fill_tiles`** — fills a tile rectangle with a tile index (optional x/y/diagonal flip flags); creates or grows the tilemap cel (also left/up) and appends empty tiles if the index does not exist yet.
- **`copy_tiles`** — copies a tile rectangle (indices + flip flags) to another tilemap layer, frame or position. Same tileset: copied as-is; different tilesets: each tile is remapped to an identical tile image in the destination, missing ones are appended (`add_missing_tiles`, default true) and reported. Overlapping areas are safe; one undo step. Works on Aseprite 1.3+ (it does not use the clipboard, whose tilemap copy/paste between layers Aseprite fixed in 1.3.18.4–1.3.18.6).
- `get_server_info` now also returns `recent_log`, `connected`, `verbose_logging`, `autosync_entries` and a `features` map (which 1.3.18 integrations are active on this Aseprite).
- Godot exporters gain `columns` / `rows` (and `get_animation_data` / `generate_spriteframes_tres` / `sync_to_godot_project` / `batch_export_for_godot` gain `scale` / `trim`), all sharing one code path.

### Fixed
- **Console window popping up over the canvas**: the extension `print()`ed on every connect attempt, reconnect and stale cycle, which opens Aseprite's Console for every user. All routine messages now go to a silent 50-line ring buffer (Help › MCP Pro: Status › Show Log, or `get_server_info.recent_log`). A new **Verbose** checkbox in Help › MCP Pro: Settings echoes them to the Console when wanted.
- **`export_for_godot` ignored `scale` and `trim`** (read but never applied). Scale now resizes every frame (nearest neighbour) and the `.tres` regions are in scaled pixels; trim crops each frame to its opaque bounds and stores the offset in the AtlasTexture `margin`, so trimmed animations keep their exact placement in Godot (frames still report the full size).
- **`sheet_type: "rows"` / `"columns"` silently fell back to horizontal** in `export_for_godot` (and `sync_to_godot_project` / `batch_export_for_godot` / `generate_spriteframes_tres` disagreed with each other about the layout). Both are implemented: `rows` = row-major grid with `columns` cells per row, `columns` = column-major grid with `rows` cells per column (default ceil(√frames)). Unknown values are rejected instead of falling back.
- **Tag direction was lost in the SpriteFrames `.tres`** (Godot has no playback direction): reverse tags now list their frames in reverse; ping-pong tags append the reversed inner frames (a..b, b-1..a+1), ping-pong-reverse the mirror of that.
- `batch_export_for_godot` / `export_for_godot` referenced the texture as `res://<name>.png` even inside a project subfolder; `batch_export_for_godot` now uses `res://<target_dir>/<name>.png`, and `export_for_godot` derives the `res://` path from the enclosing Godot project when `texture_path` is omitted.
- `create_tilemap_layer` (and `add_layer(type:"tilemap")`) inherited the tile size of the active tilemap layer instead of the requested one.
- Animation names containing `"` or `\` no longer break the generated `.tres`.

### Fixed — newer Aseprite permission system (1.3.19 beta, aseprite#5965)
- Tested on the Aseprite beta 1.3.18.6-195 (per-extension `permissions.json` prompts, curl-based WebSocket): all features pass once the permissions are granted.
- Before this fix, denying the network prompt raised an error inside `init()`, so the MCP Pro menu commands were never registered. The first connect now runs after `init()`, and WebSocket creation is guarded. After a denial, auto-reconnect pauses (no re-prompt every 3 s, no port hunting) until Help › MCP Pro: Reconnect; the Status dialog shows the state.
- No second connect is started while a permission prompt is still open (timers keep ticking under modal dialogs).
- CLI/batch runs (e.g. `--save-as x.spriteframes`) no longer open a socket that could replace the GUI instance's MCP connection.
- `open_sprite` on a missing file returns "File not found" instead of making Aseprite pop its Console.

### Changed
- The startup log line counts registered tools instead of printing a stale hard-coded number ("109 tools"); README / INSTALL / package descriptions now state 129 tools (66 lite).
- `save_sprite` reports the auto-sync result (`autosync`) when the saved file has an auto-sync configuration, and returns an error instead of a Lua exception when the save fails.
- MCP Pro: Settings only reconnects when the port actually changed.
- Version 1.3.0 across `plugin.lua`, `extension/package.json` and the server. The extension manifest keeps `api: 27`, so Aseprite 1.3.x without the 1.3.18 APIs still loads it.

### Known Aseprite behaviour
- After a custom-format save Aseprite marks the document as saved, even for File › Export. The extension restores the "unsaved changes" mark right after a `.spriteframes` export (a tiny undoable no-op), so closing Aseprite still prompts to save the `.aseprite`.

## v1.2.2 (2026-07-21)

Self-review pass over v1.2.1, plus a retry of the one deferred item — which turned out to already work.

### Selection clipping: fully covered after all
- **`draw_rect` / `draw_ellipse` / `flood_fill` / `draw_line` / `draw_brush_stroke` natively honor the active selection** — Aseprite's `app.useTool` pipeline clips to the mask (verified in-engine with per-pixel checks: inside painted, outside preserved; flood fill seeded outside a selection does not leak in, and vice versa). The v1.2.1 changelog wrongly stated these "still draw unclipped"; that was a mis-diagnosis caused by Aseprite trimming the cel to the drawn region and out-of-bounds reads returning garbage during testing. Combined with v1.2.1's `replace_color` / `clear_image` support, the whole drawing group now respects the selection.

### Fixed
- **`get_autotile_rules` returned `rules: null`**: the decoded rules (Aseprite JSON userdata) were embedded directly in the response, and re-encoding nested userdata silently yields null. Rules are rebuilt as plain tables (`index`, `col`, `row`, `bitmask`/`edge_mask`).
- **Port hunting never actually rotated on normal networking**: a dead port fails instantly with ECONNREFUSED, and the reconnect loop retried the same port forever (the rotation only fired via the 20 s stale timer, i.e. effectively only under WSL mirrored networking). Failed connects now rotate to the next port until the first session is established; after that, the port that carried the session is preferred across a few failures before rotating (and the scan cycles back to it), preserving v1.2.1's anti-drift behaviour.

## v1.2.1 (2026-07-21)

Follow-up to the v1.2.0 audit: the reporter re-tested all 121 tools against v1.2.0 and flagged a small set of remaining issues. Thanks again.

### Fixed — connection stability
- **Stale-socket CLOSE tore down the live connection** (the "MCP connection keeps dropping" flap on a single client): each socket is now tagged with a generation number and ignores its own events once superseded, and CLOSE/ERROR close *that* socket rather than the shared handle. This removes the self-sustaining reconnect/close storm.
- **Port drift under WSL mirrored networking**: once a connection is established the extension stays on that port instead of rotating away when a reconnect is needed (a dead-port connect hangs rather than erroring under WSL mirrored mode, which previously caused it to drift off a live server). It only rotates while still hunting for a listener, or after several consecutive stale cycles. An out-of-range inherited port preference is clamped back into 6515–6519.
- **Server: `ASEPRITE_MCP_PORT` now pins the port** (binds exactly that port with no scan), so a user can fix the port at both ends — the reliable single-owner setup. Without it, the free-port scan is unchanged. Note: running multiple MCP servers against one Aseprite still needs a single-owner broker in front of one socket; that architectural change is not included.

### Fixed — remaining false success / correctness
- **`export_tags_as_sheets(json: true)`** now writes a per-tag sheet JSON (frame regions, durations, loop, direction) — the flag was read but never used.
- **`export_png` / `save_sprite`** now include a `path_rewritten` flag when a POSIX-style absolute path is silently remapped to a Windows drive path, so a client no longer has to diff two fields to notice.
- **`sync_to_godot_project`** and **`export_tags_as_sheets`** return single-separator filesystem paths (`app.fs.joinPath` / `normalizePath`); the `res://` path keeps forward slashes.
- **`get_image_data(hex_array)`** now emits 8-digit `#RRGGBBAA` uniformly, so a `get → set` round-trip is byte-identical regardless of opacity.

### Added
- **Stable sprite id**: `list_open_sprites` returns a per-session `id`, and `set_active_sprite` / `copy_between_sprites` accept it (unambiguous when several unsaved sprites share the name "Sprite"). Filenames still work.
- **`get_autotile_rules`**: reads back the metadata stored by `define_autotile_rules` (previously write-only).
- **Selection-aware editing**: `replace_color` and `clear_image` now restrict their effect to the active selection when one exists. (Shape/fill tools — `draw_rect`/`draw_ellipse`/`flood_fill` — still draw unclipped; that remains future work.)

## v1.2.0 (2026-07-20)

Bug-fix release addressing an external user's full functional audit of all 121 tools (each invoked against a live Aseprite instance and verified by pixel read-back / filesystem inspection). Huge thanks to the reporter. All fixes were re-verified against Aseprite 1.3.x, and the three Godot resource generators were confirmed to load correctly in Godot 4.6.

### Fixed — systemic root causes
- **Decoded-JSON array guards**: `draw_brush_stroke` and `set_palette` rejected every valid array because Aseprite's `json.decode` returns *userdata*, not a Lua table, and a `type(x) ~= "table"` guard failed on it. Both tools work now. Integer params that arrive as floats are coerced with `math.floor`.
- **Unchecked file writes reported false success**: 7 text-resource writers (`.tres`/`.txt`) returned success even when `io.open` failed because the target directory did not exist. All writers now create the parent directory first and return a real error on failure (`export_for_godot`, `export_atlas_texture`, `export_9patch_for_godot`, `export_tileset_for_godot`, `generate_spriteframes_tres`, `sync_to_godot_project`, `generate_animation_player_tres`).
- **Pixel writes silently discarded outside the cel**: Aseprite bounds cels to their content, so after a partial draw, `put_pixel`/`put_pixels`/`draw_symmetry`/`clear_image(color)` dropped any write outside the cel rectangle while reporting success. Cels now grow to include the target pixels. `put_pixels` reports the real written count.

### Fixed — blockers (previously unusable tools)
- **`reverse_frames`** and **`link_cels`** crashed with a `__setters` error (index-assigning into `app.range.frames`). Both are reimplemented against the Sprite API directly; `reverse_frames` also reverses frame durations.
- **`select_ellipse`** called a non-existent `SelectEllipse` command. It now builds the selection from per-row ellipse spans and honours the `mode` parameter.
- **`set_tile`** refused to run because no tool created a tilemap cel. It now creates the tilemap cel (and grows the tileset) on demand.
- **`add_layer(type:"tilemap")`** created a normal layer; it now creates a real tilemap layer and honours `parent` / `below`.
- **`create_tilemap_layer`** leaked an orphan empty layer on every call.

### Fixed — silent data loss / wrong results
- **POSIX paths silently written to the wrong filesystem** (WSL/remote): `save_sprite`, `export_png`, `export_sprite_sheet` now return the normalized absolute path Aseprite actually used plus an `exists` flag.
- **`export_for_godot`** now writes the sheet JSON that `json_path` advertised (or omits the field), and accepts an explicit `texture_path`.
- **`export_layers`** returned paths that did not match the files written on multi-frame sprites; it now renders each frame explicitly with deterministic, sanitized filenames and returns the real list.
- **`batch_export_for_godot`** overwrote unsaved sprites (all named "Sprite") onto the same files; output names are now de-duplicated.
- **`export_gif`** hung on modal dialogs; it now uses the non-interactive `SaveFileCopyAs{ ui=false }`.
- **Selection `mode`** (add/subtract/intersect) is now applied by `select_rect` / `select_ellipse` / `select_by_color` instead of always replacing.
- **`add_frame` / `duplicate_frame`** reported the reference frame number instead of the created one.
- **Reconnect**: the plugin now tracks a last-activity timestamp (driven by server pings) and force-reconnects when the peer vanishes without a CLOSE/ERROR event.
- **Port scanning**: failed reconnects now rotate through ports 6515–6519 instead of dialing a single hard-coded port.

### Fixed — Godot resource generators (verified loading in Godot 4.6)
- **`SpriteFrames` .tres**: frame regions were emitted as an unsupported `"region"` key, so every frame showed the whole sheet. Regions now come from per-frame `AtlasTexture` sub-resources; animation names are `StringName`s and `speed` (FPS) is derived from frame durations.
- **`generate_animation_player_tres`**: emitted `_data` once per animation (only the last survived) with a wrong `load_steps` and an unused `ext_resource`. Now emits a single merged `_data` dictionary with correct `load_steps`.
- **`export_tileset_for_godot`**: produced a TileSet with no sources (zero tiles). Now emits a `TileSetAtlasSource` sub-resource with one entry per tile, and derives the `res://` texture path (accepts `texture_path`).
- **`export_9patch_for_godot`**: wrote a commented-out `.txt`; now emits a usable `.tscn` containing a configured `NinePatchRect`.

### Improved — ergonomics
- Enum fields (`color_mode`, `blend_mode`, `ani_dir`) now serialize as names (`"rgba"`, `"multiply"`, `"ping_pong"`) instead of raw integers, so read values can be written back.
- `set_image_data` implements the advertised `hex_array` format (round-trips with `get_image_data`).
- `find_unused_colors` adds `max_colors`, collapses duplicates, and reports `total_unused`.
- `generate_color_ramp` now returns exactly `steps` colors.
- `save_sprite` gains an optional `rename` for a real Save As.
- Returned paths use `app.fs.joinPath` (no more mixed `/`/`\` separators).
- New `get_server_info` tool reports extension version, tool count, Aseprite version and `apiVersion`.
- **Version metadata unified to 1.2.0** across `plugin.lua`, `extension/package.json`, and the server.

## v1.0.0 (2026-03-31)

### Initial Release

**96 tools across 13 categories:**

#### Sprite Tools (12)
- create_sprite, open_sprite, save_sprite, close_sprite
- get_sprite_info, list_open_sprites, set_active_sprite
- resize_sprite, crop_sprite, flatten_sprite
- get_sprite_screenshot, set_sprite_grid

#### Layer Tools (10)
- get_layers, add_layer, delete_layer, rename_layer
- set_layer_visibility, set_layer_opacity, set_layer_blend_mode
- reorder_layer, duplicate_layer, merge_layer_down

#### Frame Tools (8)
- get_frames, add_frame, delete_frame
- set_frame_duration, set_frame_range_duration
- set_active_frame, duplicate_frame, reverse_frames

#### Cel Tools (5)
- get_cel, set_cel_position, set_cel_opacity
- clear_cel, link_cels

#### Drawing Tools (13)
- put_pixel, put_pixels, get_pixel
- get_image_data, set_image_data
- draw_line, draw_rect, draw_ellipse
- flood_fill, draw_brush_stroke
- clear_image, replace_color, outline

#### Selection Tools (7)
- select_rect, select_ellipse, select_all, deselect
- select_by_color, get_selection, invert_selection

#### Palette Tools (10)
- get_palette, set_palette_color, set_palette
- add_palette_color, resize_palette
- load_palette, save_palette
- set_fg_color, set_bg_color, generate_palette_from_sprite

#### Tag Tools (6)
- get_tags, create_tag, delete_tag
- rename_tag, set_tag_color, set_tag_range

#### Slice Tools (5)
- get_slices, create_slice, delete_slice
- set_slice_9patch, set_slice_pivot

#### Tilemap Tools (5)
- create_tilemap_layer, get_tileset
- set_tile, get_tile, get_tilemap_info

#### Export Tools (6)
- export_png, export_sprite_sheet, export_gif
- export_tileset, export_layers, export_tags_as_sheets

#### Godot Integration Tools (8)
- export_for_godot, export_atlas_texture
- export_9patch_for_godot, export_tileset_for_godot
- get_animation_data, generate_spriteframes_tres
- sync_to_godot_project, batch_export_for_godot

#### Analysis Tools (5)
- get_color_stats, compare_frames, find_unused_colors
- get_sprite_bounds, validate_animation
