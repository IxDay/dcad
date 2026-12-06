# dcad-gui

Native three-pane GUI shell around the dcad kernel: a collapsible project tree
on the left, a D script editor in the middle, and a live OpenGL preview of the
resulting OCCT shape. For animated scripts the parts list is a borderless,
transparent overlay on the preview.

## Run

```bash
brew install glfw                     # one-time, macOS
dub run :gui
```

A released binary needs no such install. Linux and Windows ship one
self-extracting launcher that expands the embedded GUI, icons, fonts, D sources,
static libraries, project template and OCCT/GLFW libraries into a versioned
cache under the user's data directory. macOS ships `dcad.app` in a zip instead,
because Finder cannot open a bare Unix executable as an app; every Mach-O in the
bundle is ad-hoc signed, since unsigned arm64 code will not run on Apple
Silicon. The Windows launcher uses the GUI subsystem and suppresses the child
console; it redirects the GUI's stdout/stderr to `gui.log` next to the extracted
binary and reports startup failures in a message box. Setup and Gatekeeper
instructions are in the release notes and the root README.

The Windows release embeds a private LDC compiler, its D imports/libraries, a
portable `lld-link`, and the static MSVC CRT/Win32 import libraries used by the
C++ shims. The macOS app embeds the same private compiler and D libraries and
uses the system linker. Neither release needs a host D install. A source
checkout uses the `ldc2` on `PATH`; if it is missing the error is shown in the
editor instead of terminating the GUI.

The interface follows the monitor's HiDPI scale: fonts, spacing, panes and icon
sizes all multiply by the framebuffer/window ratio. Set `DCAD_UI_SCALE` (for
example `DCAD_UI_SCALE=1.5`) to override the detected scale.

The window opens the real tracked file `samples/coffee-table/table.d` and
renders it in your VS Code **Base16 Default Light** palette (`#f8f8f8` editor, `#f9f9f9` sidebar,
`#383838` text, `#7cafc2` accents). The code editor uses D-aware syntax colours
from the same theme, with D keywords and `@attribute` highlighting. The 3D
preview uses an OpenSCAD-style renderer: near-white background, soft directional
shading, and the classic RGB axis cross and ground grid. Axis tips are labelled
`+X`/`-X`, `+Y`/`-Y` and `+Z`/`-Z`; the CAD convention is +X right, +Y back
(depth) and +Z up, with millimetre units. The embedded agent receives the same
convention so its geometry descriptions use those names and directions. Select
the surface
shader from **View > Shader** in the native menu bar: **Default** uses the VS
Code Base16 yellow (`#f7ca88`), and **Wood** reproduces the baked Lambert look
of the joinery project's GLBs. GLFW has no menu API, so each platform supplies
its own bridge: an AppKit `NSMenu` on macOS, a Win32 `HMENU` on Windows, and a
small Xlib menu bar on Linux. All three forward the selection to the renderer
through the same C callback.
Edit the script, press **Cmd/Ctrl+Enter** (or click **Run**) to recompile and
re-mesh.

The left sidebar shows the current project's directory with the exact file icons
VS Code uses (its built-in Seti icon theme, extracted to PNGs). Click a disclosure
arrow to expand or collapse folders, and click a file to load it into the editor.
The sidebar is always visible. With no argument, dcad opens a project from the
launch directory. If it was not launched from a project, it reopens the most
recent project dcad opened or created; the native modal asking whether to open
an existing project or create a new one only appears when there is no usable
recent project. That list lives outside the project in the platform config
directory (`~/Library/Application Support/dcad/projects.json` on macOS,
`%APPDATA%\dcad` on Windows, `$XDG_CONFIG_HOME/dcad` on Linux) and can be
relocated with `DCAD_APP_STATE_DIR` for tests. No sample is opened
implicitly. You can also pass a project directory, `.dcad/config.toml` or a `.d`
file to `dcad-gui` on the command line. **File > New Project...** (Cmd/Ctrl+N) scaffolds
the three-piece joint directly into the folder you choose, which becomes the
project root and the project name, and opens `main.d`, so the Explorer shows the
sample's layout. Loading a project shows a modal progress bar while its script
compiles, without freezing the window.
`samples/coffee-table` is a real project with `.dcad.toml` and `table.d` as its
entry point, so it can be selected in the open dialog to test the full animated
assembly. **Save** always writes the open file in that directory. Each
coffee-table element has its own module, which you can open and Run to preview
that element alone.
When an animated script is loaded, its parts are listed as a transparent overlay
in the top-right of the preview: hovering a part highlights it in the render, and
clicking it opens the source module that builds that part.

The code pane has two fixed tabs. **Code** is the D editor described above.
**Agent** is an embedded, in-process Big Pickle client: the session loop,
canonical V2 events, project tools, permissions, diffs and JSONL history all run
in D. Streaming HTTPS uses a pinned BoringSSL client on every target, always on a worker thread; the UI never blocks on a model call. The
agent sees only the open project, and the active `.d` file is attached to each
prompt. The pane is keyboard-first: Enter submits a prompt, Up/Down cycle the
project's prompt history, Esc interrupts a running turn from any tab, and
Cmd/Ctrl+Enter inserts a newline. Type
`/commands` for every action, including `/stop`, `/diff`, `/keep`, `/undo`,
`/models`, `/model`, `/auth`, `/login`, `/logout` and `/status`. `/models`
opens a keyboard picker:
Up/Down move the highlight, Enter applies, Esc cancels, and clicking a row works
too. `/models <id>` switches directly. The active model is shown in the prompt
hint and saved in `.dcad/config.toml`. If `DCAD_AGENT_MODEL` is exported it wins
over the picker, and dcad says so instead of silently keeping the old model.
Model edits are staged through those slash commands, which
refresh the open editor after a change is applied or restored.
Agent messages wrap to the pane width and are selectable: drag across text,
then Ctrl/Cmd+C copies it; Ctrl/Cmd+A selects the whole message. The transcript
follows new output and jumps to the bottom when the Agent tab opens. Tool calls
are compressed to one sentence describing the action (`Reading main.d`,
`Ran \`mise check\``), like Claude Code's collapsed transcript. While the model
thinks, OpenCode's amber Soft Radar spinner sits beside a black `Thinking`
heading whose shimmer sweeps, followed by a fixed four-line slot showing only
the newest lines of the current thought in light grey. The reserved height never changes, so
the transcript does not jump while text streams; the full reasoning appears
only when expanded.
Long messages (assistant text, errors, expanded tool output) show their first
ten lines and fold the rest behind a `+ N more lines` row; click it to expand
and `- collapse` to fold again, so each step stays easy to find.
A compact activity strip above the transcript counts the current
turn's commands, subagents, edits and tool calls and shows the newest action.
Ctrl/Cmd+O, or the **Details** button, expands every call with its exact input
and full output and colors it by status; the expanded strip also tails the
latest output lines. Shell output is decoded byte-wise and sanitized, so a
command that prints non-UTF-8 bytes no longer fails the whole tool.

Agent history belongs to the project: every created or bare opened project gets
a `.dcad/` directory containing `config.toml` (the canonical project marker),
`history.jsonl` for the visible transcript and prompt history,
`conversations/<session>.jsonl` for the structured message list (including tool
calls and results), and `patches/` for reversible model edits. The structured
conversation is checkpointed during the turn and replayed on the next prompt,
so the agent keeps context across turns and a stopped or interrupted turn is
still recoverable. Each session's `history.jsonl` rows are preserved when
another session is written. `/new` (or `/clear`) starts a fresh conversation while keeping
the recorded ones. `max_steps` in `config.toml` or `DCAD_AGENT_MAX_STEPS` raises
the per-prompt model/tool round budget (default 64; subagents use at most 16).
The config's `name` is optional and defaults to the directory name. API
credentials are dcad-owned and stay in that project config; `/auth` preserves
the project metadata, and the installed OpenCode auth store is not read. `big-pickle` (Big Pickle) needs
no account: dcad sends the public key `public` when no key is configured and
mirrors the official client's session-id format, headers, system-prompt
environment block and tool set. The gateway also decides anonymous free usage
on the **TLS client fingerprint**, so agent traffic uses one pinned BoringSSL
client on every target (`tools/boringssl.pin`, built by
`tools/build_boringssl.py`, CA bundle embedded from `gui/assets/cacert.pem`)
instead of NSURLSession, WinHTTP or libcurl, whose handshakes are rejected
with `FreeUsageLimitError` before a model runs. Free usage can still be
rate-limited per network. `/login` starts
the same OpenCode Console device flow the official
client uses: dcad shows a URL and a short code, then polls for an account token
and stores it in the project config. `/logout` forgets it. The account token is
dcad's own copy; the installed OpenCode auth store is still never read.
`DCAD_AGENT_API_KEY`, `DCAD_AGENT_BASE_URL`,
`DCAD_AGENT_MODEL` and `DCAD_AGENT_CONFIG_DIR` override the persisted values for
automation; an exported `DCAD_AGENT_API_KEY` wins over a saved console login.

The editor uses only the fixed `serve-d` language server. dcad looks for it in
`DCAD_LSP_EXECUTABLE`, then beside the app resources, then on `PATH`; there is no
server/plugin/MCP configuration. `serve-d` diagnostics appear as editor markers,
and Cmd/Ctrl+Space requests completions. If `serve-d` is absent the editor keeps
working with compiler diagnostics and reports that state in the status line.

## Controls

| Action | Input |
|---|---|
| Code / Agent tabs | Click the fixed tabs at the top of the editor pane |
| Run script | Cmd/Ctrl+Enter, or the Run icon (Code tab) |
| Send agent prompt | Enter in the Agent prompt; Cmd/Ctrl+Enter adds a newline |
| Clear agent prompt | Ctrl+U in the Agent prompt (Cmd+U also works on macOS) |
| Cycle agent prompt history | Up/Down in the Agent prompt |
| Select or copy agent text | Drag across a message; Ctrl/Cmd+C copies |
| List or switch free models | `/models` opens the picker; Up/Down, Enter, Esc |
| Sign in to OpenCode Console | `/login` (open the URL, enter the code) |
| Sign out | `/logout` |
| Stop agent turn | Esc, or `/stop` in the Agent prompt |
| Review or revert agent edit | Diff, Keep and Undo (Agent tab) |
| D completion | Cmd/Ctrl+Space in the Code tab (requires `serve-d`) |
| Orbit | Left-drag in the viewport |
| Pan | Middle/Right-drag in the viewport |
| Zoom | Scroll over the viewport |
| Standard view | Icon buttons: fit, iso, up, down, front/back, left/right, reset |
| Display toggles | Icon buttons with check marks: axes, grid, wireframe, orthographic |
| New project | File > New Project... (Cmd/Ctrl+N) → scaffold daimochi-tsugi |
| Save script | Save icon → writes the open script file |
| Project tree | Expand/collapse folders; click a file to open it |
| Parts list | Hover a part to highlight it; click to open its source `.d` file |
| Animate | Play/pause and restart icons, full-width timeline (click/drag to scrub), `FPS`, `Steps` (animated scripts only) |
| Shader | Native menu bar: View > Shader > Default (VS Code yellow) / Wood (joints GLB) |

The sidebar, editor and preview use a fixed 220px sidebar and a 3:2
editor-to-preview split of the remaining width: they cannot be dragged, resized
or re-docked, and none has a title header. The parts overlay appears only for
animated scripts and has no pane, border or background.
File icons are rasterised from the light variants in VS Code's `theme-seti`
extension and UI icons from its codicon font, giving PNGs in
`gui/assets/icons/`. Regenerate them with
`swift gui/assets/extract-vscode-icons.swift`; licences are in
`gui/assets/LICENSES.md`. The UI chrome and code editor use your VS Code Base16
Default Light palette; the 3D render uses the OpenSCAD-style light renderer.
Each pane sizes its main area to the space that remains; the editor and sidebar
keep scrollbars enabled for long content, while the preview pane never scrolls.

### Preview toolbar

The viewport has an OpenSCAD-in-VS-Code style toolbar built from VS Code's own
codicon icons (rasterised to PNG), with hover tooltips.
The first row frames the model or switches to one of the six standard views plus
the default axonometric view. A new mesh or a pane resize refits the camera to the
whole bounding sphere for the current aspect ratio, so the object stays in view.
The second row toggles the axis cross, ground grid,
wireframe rendering and orthographic projection. `Deflection` controls OCCT mesh
density. The pane never scrolls: the animation controls sit above the canvas,
and the image is sized to the space that remains, so everything fits vertically.

### Animation

The animation panel follows OpenSCAD's animation window: **Animate** starts and
pauses playback, the full-width timeline fills as the cycle advances (click or
drag anywhere on it to scrub), and one cycle takes `Steps / FPS` seconds. The
overlay shows elapsed time; the normalised position (0 → 1) is passed to the
script's keyframe sampler internally.

A body-style script opts into playback with two extra locals alongside `result`;
a module-style script exposes them as `dcadParts()` / `dcadPoses()` functions:

```d
auto animParts = parts;            // .id + .shape for each moving part
auto animPoses = allPoses();       // double[3][string][] keyframes, t in [0,1]
```

The wrapper exports them over the plugin ABI. Each part is meshed **once**;
playback only uploads one translation uniform per part per frame, so the 18-part
coffee-table animation runs without any OCCT work in the render loop. Keyframes
are plain data (no delegates), so nothing outlives the script's stack frame.
See [`scripts/coffee-table-animation.d`](scripts/coffee-table-animation.d) for
the full script, and `motion.allPoses()` for the knock-down keyframes.

## Script contract

The editor holds **D source**. On Run the GUI compiles it to a shared library
with `ldc2`, loads it with `dlopen`, and calls a single exported entry point.
There are two source forms, both producing the same shape/mesh and using the
same animation overlay. The released launcher contains the `source/` modules,
sample scripts, project template and static libraries needed for this step; it
expands them into a cache directory and the GUI resolves them through
`gui.platform.resourceRoot()` rather than the process working directory.

### Body-style scripts

The editor text is inserted into a generated `dcad_script_run()` function, so it
must define a local named `result`, of type `Shape` or `Workplane`:

```d
auto model = Workplane.create()
    .box(60, 40, 20)
    .faces(FaceSelector.top)
    .circle(8)
    .cutThruAll();

Shape result = model.shape;
```

An animated script also defines `animParts` and `animPoses` locals (see
[Animation](#animation)). `scripts/default.d` and
`scripts/coffee-table-animation.d` use this form, and the wrapper imports common
kernel modules (`Shape`, `Workplane`, selectors, `std.math`, `std.array`,
`std.algorithm`, …) for it.

### Module-style scripts

A source with a `module` declaration is compiled as its own translation unit.
The host imports it and calls `dcadMain()` — or `build()` for a single element —
so there is no injected function body and no `result` local:

```d
module module_assembly;
import dcad.shape : Shape;

Shape dcadMain() { /* ... */ return shape; }

// Optional animation hooks; the keyframes may come from an imported file.
NamedPart[] dcadParts() { return tableParts(); }
double[3][string][] dcadPoses() { return allPoses(); }
```

Use functions rather than module variables for the hooks: D tries to evaluate
module-level initialisers at compile time, and OCCT calls have no CTFE source.
See [`scripts/module-assembly.d`](scripts/module-assembly.d).

### One file per element

The element files in `samples/coffee-table/` export `Shape build()` and are
always compiled into the plugin. Open `samples/coffee-table/leg.d` from the
project tree and press Run: the host displays that leg alone, with no separate
viewer script. `samples/coffee-table/table.d` imports every element plus the
motion data and exposes the full animated assembly. An assembly script imports
only the elements it needs:

```d
import parts.leg : leg = build;
Shape result = leg();
```

A compile error in either form, or a geometry exception from OCCT, is captured
and shown inline in the editor; the viewport mesh is cleared so a stale render
is never mistaken for a successful build.

### Why hot-loaded shared libraries?

This is option **(a)** from the architecture discussion: the script *is* D, with
the full language and kernel API available. The tradeoff is ~1–2 s compile time
per Run — fine for a manual keybind, too slow for per-keystroke auto-run. The
alternative, an embedded interpreter, would re-run instantly but would require
a custom parser and a restricted subset of the DSL. Both D classes and OCCT
shape pointers cross the plugin boundary safely with LDC 1.43 (verified on
macOS/ARM64: GC allocations, exceptions, and cloned `TopoDS_Shape` handles).
Dynamic loading, plugin link flags and the scratch-directory id are isolated in
`gui/source/gui/platform.d`; Windows uses `LoadLibrary`/`GetProcAddress` while
POSIX uses `dlopen`/`dlsym`.

## Architecture

```
gui/source/gui/app.d           GLFW window, ImGui frame, two panes, main loop
gui/source/gui/script_host.d   compile + dlopen + both script forms + error capture
gui/source/gui/project.d       manifest, project handler, New Project scaffolding
gui/source/gui/viewport.d      FBO render-to-texture, VBO mesh, camera, shading
gui/source/launcher/           embedded payload + self-extracting launcher
project-template/daimochi/     editable D source scaffolded by New Project
samples/coffee-table/          dimensions, util, one file per element, motion, table
gui/source/gui/imgui.d         extern(C) declarations for the C++ shim
gui/shim/dcad_gui_shim.cpp     ImGui + backends + TextEditor + OCCT mesher wrappers
gui/vendor/                    vendored ImGui (docking) + ImGuiColorTextEdit
gui/tools/build-gui-shim.sh    incremental build of the C++ shim archive
```

The C++ shim is needed because ImGui/TextEditor are C++ APIs (like OCCT). It
exposes a flat `extern "C"` surface and also contains the OCCT
`BRepMesh_IncrementalMesh` → triangle extraction (OCCT 7.9's
`Poly_Triangulation::Node`/`Triangle` API). Raw OpenGL is called from D via
`bindbc-opengl`; windowing via `bindbc-glfw` (static configuration).

## Status

Phases 1–3 are working end to end (shell + kernel wiring + camera/shading).
Phase 4 is partially done: script persistence is wired;
debounced auto-run is intentionally left off because the compile-per-Run model
is too slow for it.
