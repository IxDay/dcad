/**
 * dcad-gui -- project tree, Code/Agent editor + live 3D preview.
 *
 * Left pane: project tree.
 * Middle pane: fixed Code (ImGuiColorTextEdit) / Agent (OpenCode) tabs.
 * Right pane: OpenGL framebuffer texture showing the resulting OCCT shape.
 * Run with Ctrl+Enter (Cmd+Enter on macOS) or the Run button.
 */
module gui.app;

import gui.materials : materialColor;
import gui.project_files : moduleOf, rewriteModuleRefs, uniqueFilePath;
import gui.svg_preview : SvgText, parseSvgTexts;
import std.stdio : stderr, writeln;
import std.file : getcwd, rmdirRecurse, mkdirRecurse, exists, readText, write, dirEntries,
                  SpanMode, isDir, tempDir, remove, rename;
import std.path : absolutePath, buildPath, baseName, dirName, extension, relativePath;
import std.uni : toLower;
import gui.git_status : GitState, GitStatusMap, GitStatusWatcher;
import gui.script_job : ScriptJobRunner, JobDone;
import gui.angles : AngleMark, FeatureEdge, featureEdges, oddAngles, formatDegrees;
import std.string : toStringz, fromStringz, format, splitLines, startsWith,
                    endsWith, indexOf, lastIndexOf, strip, stripRight;
import std.algorithm.sorting : sort;
import std.algorithm.iteration : filter;
import std.algorithm.searching : canFind, any;
import std.array : array, join, split;
import std.conv : to;
import std.math : abs, cos, exp, sqrt;
import std.process : environment;
import core.sync.mutex : Mutex;
import core.thread.osthread : Thread;
import std.json : JSONType, parseJSON;
import core.time : dur, MonoTime;

import gui.agent : AgentBridge, AgentRole, PromptHistory, agentModelName,
                   agentToolSentence,
                   defaultAgentBaseURL, freeAgentModelHelp, freeAgentModelIndex,
                   freeAgentModels, isFreeAgentModel, formatTokens;
import gui.agent_commands : parseAgentCommand, agentCommandArgs,
                            agentCommandHelp, agentModelPickerMove;
import gui.agentcore.native_transport : AgentNativeTransport;
import gui.platform : processId, nativeHandles, resourceRoot;
import gui.debuglog : debugEnabled, dumpException, handleCrashReportArg, initDebug, dlog, debugState, debugPhase, debugPhaseEnd, debugHeartbeat;
import gui.project : Project, ProjectChoice, askProjectChoice,
                     chooseExistingProject, chooseProjectParent,
                     fallbackProjectRoot, newProjectRoot;
import gui.recent_projects : recentProjects, rememberProject;

import bindbc.glfw;
import bindbc.opengl;

import gui.imgui;
import gui.dimensions : Element, Box, Gap, gapsBetween, union_, size, formatMm, translated;
import dcad.occt.topology : dcad_bbox;
import gui.export_glb : exportGlb, chooseSaveGlb, chooseSaveFile, GlbOptions;
import gui.export_svg : exportSvg;
import gui.agentcore.tools : setAgentCodeIntel;
import gui.cli : CliOptions, extractGlobalOptions, helpText, wantsHelp;
import gui.proc : ProcSpec, runBounded;
import gui.joint_import : handleJointArgs;
import gui.motion_check : handleMotionCheckArg;
import gui.motion_plan : handlePlanArg;
import gui.png : writePng;
import gui.lsp.agent_tools : LspCodeIntel;
import gui.lsp.bridge : DLspBridge, LspSnapshot;
import gui.lsp.protocol : LspDiagnostic;
import gui.viewport : Viewport, ShaderMode, noMaterial;
import gui.script_host : ScriptHost, RunResult, PreparedPlugin;

import dcad.shape : Shape;

// Native menus call back into D with plain C function pointers. The shader
// callback is static state; New Project needs the editor's local variables, so
// it dispatches through a short-lived delegate installed for the session.
private Viewport g_menuViewport;
private void delegate() g_newProjectAction;
private void delegate(int) g_exportAction;
private bool g_projectLoading;

private struct AgentPromptHistoryContext
{
    PromptHistory* history;
}

private AgentPromptHistoryContext g_agentPromptHistoryContext;

/// History callback invoked from the multiline prompt's CallbackAlways hook.
/// It runs while ImGui owns the active text state, so replacing the buffer here
/// is the only way to update a focused multiline InputText.
extern(C) int dcad_agent_prompt_history(int key, char* buf, int bufSize,
                                        void* userData)
{
    try
    {
        auto context = cast(AgentPromptHistoryContext*) userData;
        if (context is null || context.history is null || buf is null ||
            bufSize <= 0)
            return 0;

        string replacement;
        if (key == keyUpArrow)
            replacement = context.history.previous(fromStringz(buf).idup);
        else if (key == keyDownArrow)
            replacement = context.history.next();
        else
            return 0;

        if (!replacement.length ||
            replacement.length >= cast(size_t) bufSize)
            return 0;
        buf[0 .. replacement.length] = replacement[];
        buf[replacement.length] = '\0';
        return 1;
    }
    catch (Throwable)
        return 0;
}

extern(C) void dcad_shader_menu_callback(int mode)
{
    if (g_projectLoading || g_menuViewport is null) return;
    g_menuViewport.setShaderMode(mode == 1 ? ShaderMode.wood
                                           : ShaderMode.vscodeYellow);
}

extern(C) void dcad_new_project_callback()
{
    if (g_projectLoading || g_newProjectAction is null) return;
    g_newProjectAction();
}

extern(C) void dcad_export_menu_callback(int format)
{
    // Format 0 is GLB, 1 is the SVG report.
    if (g_projectLoading || g_exportAction is null) return;
    g_exportAction(format);
}

// Startup opens a real project from the launch directory or the first-run
// modal. There is no hidden session file and no implicitly opened sample.
private enum string defaultProjectDir = "samples/coffee-table";
// Layout values are authored at 100% and multiplied by the display scale.
private enum float sidebarWidthBase = 220f;
private enum float iconSizeBase = 18f;
private float uiScale = 1f;
private float sidebarWidth = sidebarWidthBase;
private float iconSize = iconSizeBase;

private float px(float value)
{
    return value * uiScale;
}

/// ImGui owns fixed buffers while a field is active; copy without reallocating.
private void fillTextBuffer(char[] buffer, string text)
{
    buffer[] = '\0';
    immutable limit = text.length < buffer.length - 1
        ? text.length : buffer.length - 1;
    foreach (index; 0 .. limit) buffer[index] = text[index];
}

private string oneLine(string text)
{
    string result;
    foreach (ch; text)
        result ~= (ch == '\r' || ch == '\n' || ch == '\t') ? ' ' : ch;
    return result;
}

/// Clean one line of reasoning for the live tail: drop markdown noise and
/// collapse whitespace so it reads as a plain activity line.
private string reasoningLine(string line)
{
    auto value = line.strip;
    while (value.length && (value[0] == '#' || value[0] == '*' ||
                            value[0] == '>' || value[0] == '-' ||
                            value[0] == '+'))
        value = value[1 .. $].strip;
    // Drop a leading ordered-list marker (`1.` / `1)`).
    size_t digits;
    while (digits < value.length && value[digits] >= '0' && value[digits] <= '9')
        ++digits;
    if (digits && digits + 1 < value.length &&
        (value[digits] == '.' || value[digits] == ')') &&
        value[digits + 1] == ' ')
        value = value[digits + 2 .. $].strip;
    string result;
    bool space;
    foreach (immutable char raw; value)
    {
        char ch = raw;
        if (ch == '`' || ch == '\r' || ch == '\t') ch = ' ';
        if (ch == ' ')
        {
            if (!space) result ~= ch;
            space = true;
        }
        else
        {
            result ~= ch;
            space = false;
        }
    }
    return result.strip;
}

/// The latest markdown heading in the reasoning, used as opencode's
/// `Thinking: <title>` label. Returns an empty string when there is none.
private string reasoningHeading(string text)
{
    string heading;
    foreach (raw; text.splitLines)
    {
        auto line = raw.strip;
        if (!line.length) continue;
        if (line[0] == '#')
        {
            auto title = line;
            while (title.length && title[0] == '#') title = title[1 .. $];
            title = title.strip;
            if (title.length) heading = title;
        }
        else if (line.length > 4 && line.startsWith("**") &&
                 line.endsWith("**"))
        {
            auto title = line[2 .. $ - 2].strip;
            if (title.length) heading = title;
        }
    }
    // Keep the heading on one short line.
    heading = reasoningLine(heading);
    if (heading.length > 72) heading = heading[0 .. 72].strip ~ "…";
    return heading;
}

/// One titled part of a reasoning block: a markdown heading (`## x` or
/// `**x**`) and the lines that follow it.
private struct ReasoningSection
{
    string title;
    string body;
}

/// Split reasoning into its headed sections so each becomes a step the user can
/// open. Text before the first heading is a section without a title.
private ReasoningSection[] reasoningSections(string text)
{
    ReasoningSection[] sections;
    ReasoningSection current;
    bool started;
    void flush()
    {
        if (started && (current.title.length || current.body.strip.length))
            sections ~= current;
        current = ReasoningSection.init;
        started = true;
    }
    foreach (raw; text.splitLines)
    {
        auto line = raw.strip;
        string title;
        if (line.length && line[0] == '#')
        {
            auto t = line;
            while (t.length && t[0] == '#') t = t[1 .. $];
            title = t.strip;
        }
        else if (line.length > 4 && line.startsWith("**") &&
                 line.endsWith("**"))
            title = line[2 .. $ - 2].strip;

        if (title.length)
        {
            flush();
            title = reasoningLine(title);
            if (title.length > 72) title = title[0 .. 72].strip ~ "…";
            current.title = title;
        }
        else
        {
            started = true;
            current.body ~= raw ~ "\n";
        }
    }
    flush();
    return sections;
}

/// The last few non-empty reasoning lines, newest last: the small "tail of
/// what is going on" shown while the model thinks.
private string[] reasoningTail(string text, size_t maxLines = 3)
{
    string[] lines;
    foreach (raw; text.splitLines)
    {
        auto line = reasoningLine(raw);
        if (!line.length) continue;
        lines ~= line;
        if (lines.length > maxLines) lines = lines[$ - maxLines .. $];
    }
    return lines;
}

/// TextEditor markers use one `line<TAB>message` record per line.
private string lspMarkerText(LspDiagnostic[] diagnostics, string projectRoot,
                             string activeFile)
{
    if (!activeFile.length) return "";
    immutable activePath = absolutePath(buildPath(projectRoot, activeFile));
    string result;
    size_t count;
    foreach (diagnostic; diagnostics)
    {
        if (absolutePath(diagnostic.path) != activePath) continue;
        result ~= (diagnostic.line + 1).to!string ~ "\t"
               ~ oneLine(diagnostic.message.length
                         ? diagnostic.message : "D diagnostic") ~ "\n";
        if (++count >= 256) break;
    }
    return result;
}

// Split the space left after the sidebar: code editor and preview start at
// 1/2 each; the divider between them can be dragged (see the splitter handle).
private enum float editorShareDefault = 0.5f;
private enum float editorShareMin = 0.2f;
private enum float editorShareMax = 0.8f;

/// Lines of a long transcript message shown before it folds into a
/// click-to-expand row.
private enum size_t agentFoldLines = 10;

// Icon textures rasterised from VS Code's own assets: the `theme-seti`
// extension's light file icons and codicons for folders/toolbar. See
// gui/assets/extract-vscode-icons.swift and LICENSES.md.
private enum iconFolder      = "folder";
private enum iconFolderOpen  = "folder-open";
private enum iconCube        = "iso";
private enum iconFit         = "fit";
private enum iconUp          = "up";
private enum iconDown        = "down";
private enum iconFront       = "front";
private enum iconBack        = "back";
private enum iconRight       = "right";
private enum iconLeft        = "left";
private enum iconRefresh     = "refresh";
private enum iconCrosshair   = "axes";
private enum iconGrid        = "grid";
private enum iconWire        = "wire";
private enum iconSquare      = "ortho";
private enum iconDims        = "dims";
private enum iconCheck       = "check";
private enum iconPlay        = "play";
private enum iconPause       = "pause";
private enum iconRestart     = "restart";
private enum iconSave        = "save";

private struct FileIcon { string texture; }

private enum iconFileD         = FileIcon("file-d");
private enum iconFileJson      = FileIcon("file-json");
private enum iconFileMarkdown  = FileIcon("file-markdown");
private enum iconFileText      = FileIcon("file");
private enum iconFileShell     = FileIcon("file-shell");
private enum iconFileConfig    = FileIcon("file-config");

private void*[string] iconCache;

/// Source module of an animation part, from its stable id. The part ids are
/// shared with the motion keyframes, so this stays a pure naming convention:
/// clicking a row in the parts list opens the file that builds that geometry.
private string partSourceFile(string id, string projectRoot)
{
    if (id.length == 0) return null;
    // A project's part ids are its source file names (part-a.d, key.d, ...).
    // That keeps new projects free of GUI-side naming conventions.
    auto local = buildPath(projectRoot, id ~ ".d");
    if (exists(local)) return id ~ ".d";
    // Parts of a nested element carry its path in the id
    // ("foundation/fl/concrete"): open the deepest leaf file or element
    // assembly that exists along that path.
    auto segments = id.split('/');
    for (size_t n = segments.length; n >= 1 && segments.length > 1; --n)
    {
        immutable prefix = segments[0 .. n].join("/");
        if (n == segments.length && exists(buildPath(projectRoot, prefix ~ ".d")))
            return prefix ~ ".d";
        auto assembly = prefix ~ "/assembly.d";
        if (exists(buildPath(projectRoot, assembly))) return assembly;
    }

    string moduleName;
    if (id.startsWith("leg-"))                   moduleName = "leg";
    else if (id.startsWith("apron-side-"))       moduleName = "side_apron";
    else if (id.startsWith("apron-end-"))        moduleName = "end_apron";
    else if (id.startsWith("rail-cross-"))       moduleName = "cross_rail";
    else if (id.startsWith("top-") && id.endsWith("-outer"))
                                                  moduleName = "top_outer";
    else if (id.startsWith("top-") && id.endsWith("-inner"))
                                                  moduleName = "top_inner";
    else if (id.startsWith("wedge-"))            moduleName = "wedge";
    else return null;

    // New projects opened from the sample directory use flat module names;
    // older launches used the cache root with samples/coffee-table nested.
    auto relative = moduleName ~ ".d";
    if (exists(buildPath(projectRoot, relative))) return relative;
    relative = buildPath(defaultProjectDir, moduleName ~ ".d");
    if (exists(buildPath(projectRoot, relative))) return relative;
    return null;
}

/// Name of a release plugin that can replace the first startup compile. The
/// key beside the plugin is checked before it is used, so a user-edited source
/// still falls back to the normal compiler.
private string precompiledBase(string root, string projectRoot,
                               string currentFile)
{
    if (projectRoot == buildPath(root, "samples", "coffee-table") &&
        currentFile == "table.d")
        return "dcad-coffee-table";
    if (currentFile == "main.d" &&
        (exists(buildPath(projectRoot, ".dcad", "config.toml")) ||
         exists(buildPath(projectRoot, ".dcad.toml"))))
        return "dcad-daimochi";
    return null;
}

private void* iconTexture(string name)
{
    if (auto cached = name in iconCache)
        return *cached;
    void* tex = dcad_gui_icon(name.toStringz);
    iconCache[name] = tex;
    return tex;
}

private struct FileEntry
{
    string name;
    string path;
    bool isDir;
}

/// Runs the first script compile off the UI thread so a loading modal can be
/// drawn while ldc2 and the plugin entry point are busy.
private FileIcon fileIcon(string name)
{
    switch (extension(name))
    {
        case ".d":
        case ".di":
            return iconFileD;
        case ".json":
            return iconFileJson;
        case ".sdl":
            return iconFileConfig;
        case ".md":
        case ".markdown":
            return iconFileMarkdown;
        case ".sh":
            return iconFileShell;
        default:
            return iconFileText;
    }
}

/// Compile and run `projectDir`'s entry file, then write the GLB. Returns the
/// process exit code.
private int exportHeadless(string root, string outPath, string projectDir,
                           GlbOptions glb)
{
    Project headless;
    try
        headless = Project.open(projectDir);
    catch (Exception e)
    {
        stderr.writeln("cannot open project ", projectDir, ": ", e.msg);
        return 1;
    }
    immutable work = buildPath(tempDir(), "dcad-export-" ~ processId.to!string);
    mkdirRecurse(work);
    scope(exit) rmdirRecurse(work);
    auto exporter = new ScriptHost(work, root, headless.root);
    auto result = exporter.run(readText(headless.entryPath));
    if (!result.ok)
    {
        stderr.writeln("run failed: ", result.error);
        return 1;
    }
    auto err = outPath.endsWith(".svg")
        ? exportSvg(exporter, result.shape, outPath, headless.name)
        : exportGlb(exporter, result.shape, outPath, glb);
    if (err.length)
    {
        stderr.writeln("GLB export failed: ", err);
        return 1;
    }
    writeln("wrote ", absolutePath(outPath));
    return 0;
}

void main(string[] args)
{
    try guiMain(args);
    catch (Throwable t)
    {
        // Last gate: an exception or Error that nothing handled is written to
        // a report (trace, state, heap, recent log) before the process dies.
        dumpException(t, "main thread", true);
        throw t;
    }
}

void guiMain(string[] args)
{
    // All runtime files live beside the released binary. In a source checkout
    // the repository root is found instead, so `dub run :gui` keeps working.
    // The crash handler's helper: print a saved report, demangled, and exit.
    if (wantsHelp(args))
    {
        import std.stdio : stdout;
        stdout.write(helpText());
        stdout.flush();
        return;
    }
    if (handleCrashReportArg(args)) return;
    // Global options (-C/--project, --open, --screenshot, --exit-after) work in
    // every mode; the rest of the parsing sees the usual positional form.
    auto cli = extractGlobalOptions(args);
    if (cli.project.length && args.length == 1) args ~= cli.project;
    {
        // Headless collision check (agent tool, Collisions button). Handled
        // before initDebug so it never prints or consumes a crash report.
        int checkCode;
        if (handleMotionCheckArg(args, checkCode, cli.project)
            || handleJointArgs(args, checkCode)
            || handlePlanArg(args, checkCode, cli.project))
        {
            import core.stdc.stdlib : exit;
            exit(checkCode);
        }
    }
    args = initDebug(args);
    immutable root = resourceRoot();
    dcad_gui_set_resource_root(root.toStringz);
    dlog("resource root: %s", root);

    // Headless acceptance hook: proves the packaged launcher actually started
    // the embedded GUI before any GLFW/window work is attempted.
    immutable smokeFile = environment.get("DCAD_SMOKE_FILE", "");
    if (smokeFile.length)
    {
        write(smokeFile, root);
        return;
    }

    // Headless export: `dcad-gui --export <out.glb> [project-dir]` compiles
    // and runs the project, writes the GLB and exits without opening a
    // window. The project's `mise run export` task calls this.
    if (args.length > 2 && args[1] == "--export")
    {
        import core.stdc.stdlib : exit;
        // Optional: --shader wood|default, --steps N, --fps F, then the project.
        GlbOptions glb;
        string projectDir = cli.project.length ? cli.project : getcwd();
        for (size_t i = 3; i < args.length; ++i)
        {
            if (args[i] == "--shader" && i + 1 < args.length)
                glb.wood = args[++i] == "wood";
            else if (args[i] == "--steps" && i + 1 < args.length)
                glb.steps = args[++i].to!int;
            else if (args[i] == "--fps" && i + 1 < args.length)
                glb.fps = args[++i].to!float;
            else
                projectDir = args[i];
        }
        immutable code = exportHeadless(root, args[2], projectDir, glb);
        exit(code);
    }

    // Headless agent probe: `dcad-gui --agent-run "<prompt>" [project-dir]
    // [active-file]` sends one prompt to the embedded agent exactly as the
    // Agent tab does, prints every transcript message, then reloads the
    // project the way the GUI does after a turn (compile + run the entry).
    // Combine with --debug to get the log and crash report.
    if (args.length > 2 && args[1] == "--agent-run")
    {
        import core.stdc.stdlib : exit;
        import std.datetime : Clock;
        import std.stdio : writefln;
        immutable dir = args.length > 3 ? absolutePath(args[3])
            : cli.project.length ? absolutePath(cli.project) : getcwd();
        immutable active = args.length > 4 ? args[4] : "main.d";
        Project p;
        try p = Project.open(dir);
        catch (Exception e)
        {
            stderr.writeln("cannot open project: ", e.msg);
            exit(2);
        }
        auto probe = new AgentBridge();
        probe.useEmbedded(new AgentNativeTransport());
        probe.open(p.root, p.name);
        if (cli.newSession) probe.newSession();
        dlog("agent-run: project %s prompt %s", p.root, args[2]);
        if (!probe.send(args[2], active))
        {
            stderr.writeln("agent could not start: ", probe.status);
            exit(3);
        }
        size_t shown;
        immutable began = Clock.currTime;
        while (probe.busy || shown == 0)
        {
            probe.drain();
            while (shown < probe.messages.length)
            {
                auto m = probe.messages[shown++];
                writefln("[%s] %s%s", m.role, m.tool.length ? m.tool ~ " " : "",
                         m.text.length > 400 ? m.text[0 .. 400] ~ "..." : m.text);
            }
            if ((Clock.currTime - began) > dur!"minutes"(10)) break;
            Thread.sleep(dur!"msecs"(100));
        }
        probe.drain();
        while (shown < probe.messages.length)
        {
            auto m = probe.messages[shown++];
            writefln("[%s] %s%s", m.role, m.tool.length ? m.tool ~ " " : "",
                     m.text.length > 400 ? m.text[0 .. 400] ~ "..." : m.text);
        }
        writeln("agent finished; staged patch: ", probe.hasPatch,
                "; status: ", probe.status);
        dlog("agent-run finished; patch %s", probe.hasPatch);
        probe.persist();
        GlbOptions glb;
        immutable out_ = buildPath(tempDir(), "dcad-agent-run.glb");
        debugPhase("reload after agent turn");
        immutable code = exportHeadless(root, out_, p.root, glb);
        debugPhaseEnd();
        writeln("reload (compile + run + export) exit code: ", code);
        exit(code);
    }

    // Project handler: `dcad-gui <project-dir|.dcad.toml|source.d>` opens a
    // project, while `--new-project <project-dir>` scaffolds the daimochi
    // sample directly into that directory. With no argument, a project in the
    // launch directory is opened; otherwise a native modal offers Open
    // Existing / Create New. No sample project is opened implicitly.
    Project project;
    immutable explicitArg = args.length > 1;
    if (explicitArg && args[1] == "--new-project")
    {
        immutable target = args.length > 2
            ? newProjectRoot(args[2]) : fallbackProjectRoot();
        try
            project = Project.create(target, root);
        catch (Exception e)
            stderr.writeln("new project failed: ", e.msg);
    }
    else if (explicitArg)
    {
        try
            project = Project.open(args[1]);
        catch (Exception e)
            stderr.writeln("cannot open project ", args[1], ": ", e.msg);
    }
    else
    {
        try
            project = Project.open(getcwd());
        catch (Exception)
        {
            // No project in the launch directory: reopen the most recent one.
            // This is why Finder/Start-menu launches do not show the startup
            // chooser on every run. Missing or moved projects are skipped.
            foreach (candidate; recentProjects())
            {
                try
                {
                    project = Project.open(candidate.path);
                    break;
                }
                catch (Exception)
                {
                    // Keep walking the list: the path may have been deleted.
                }
            }
        }
    }

    if (project.root.length == 0)
    {
        final switch (askProjectChoice())
        {
            case ProjectChoice.none:
                stderr.writeln("no project selected; exiting");
                return;
            case ProjectChoice.openExisting:
            {
                auto path = chooseExistingProject();
                if (path.length)
                {
                    try
                        project = Project.open(path);
                    catch (Exception e)
                        stderr.writeln("cannot open project ", path, ": ",
                                       e.msg);
                }
                break;
            }
            case ProjectChoice.createNew:
            {
                auto chosen = chooseProjectParent();
                immutable target = chosen is null
                    ? fallbackProjectRoot() : newProjectRoot(chosen);
                try
                {
                    project = Project.create(target, root);
                    if (project.gitError.length)
                        stderr.writeln(project.gitError);
                }
                catch (Exception e)
                    stderr.writeln("new project failed: ", e.msg);
                break;
            }
        }
    }
    if (project.root.length == 0)
    {
        stderr.writeln("no project selected; exiting");
        return;
    }
    string projectRoot = project.root;
    string currentFile = project.entry;
    debugState("project", project.root);
    debugState("file", currentFile);
    dlog("project: %s entry: %s", project.root, currentFile);

    // Remember every project the app actually opened or created, so the next
    // launch can reopen it before showing the chooser.
    rememberProject(projectRoot, project.name);

    // Headless startup probe: report which project a normal launch resolved
    // (without creating a window) so startup restore can be tested.
    immutable projectProbe = environment.get("DCAD_PROJECT_PROBE", "");
    if (projectProbe.length)
    {
        write(projectProbe, projectRoot);
        return;
    }

    // The embedded Big Pickle core owns model calls and project tools. History
    // belongs to the project; credentials stay in dcad's app cache.
    auto agent = new AgentBridge();
    agent.useEmbedded(new AgentNativeTransport());
    agent.open(projectRoot, project.name);
    scope(exit)
    {
        agent.close();
        agent.persist();
    }

    // --- GLFW / OpenGL ----------------------------------------------------
    // On Windows a DPI-unaware process reports virtualised window sizes, so
    // the framebuffer/window ratio below would always be 1 and the UI would
    // stay tiny on high-DPI displays. Do this before GLFW creates any window.
    dcad_gui_enable_dpi_awareness();
    if (glfwInit() != GLFW_TRUE)
    {
        stderr.writeln("failed to initialise GLFW");
        return;
    }
    scope(exit) glfwTerminate();

    // Size to the monitor so a 120-character editor still leaves a useful
    // preview pane. The window stays smaller than the screen on small displays.
    // A display can disappear while the process starts (sleep/wake, headless
    // sessions). GLFW's macOS backend dereferences the monitor here, so check
    // it before asking for its mode.
    auto primaryMonitor = glfwGetPrimaryMonitor();
    auto mode = primaryMonitor is null ? null : glfwGetVideoMode(primaryMonitor);
    int windowW = 1440;
    int windowH = 900;
    if (mode !is null)
    {
        windowW = mode.width;
        windowH = mode.height - 60;
    }

    // macOS needs a compatibility profile for GL 2.1 shaders (GLSL 120).
    glfwWindowHint(GLFW_CONTEXT_VERSION_MAJOR, 2);
    glfwWindowHint(GLFW_CONTEXT_VERSION_MINOR, 1);
    // The first project compile runs behind a loading modal. Until it is done
    // the window is only that modal: small, borderless and centred on the
    // screen, so the application never appears half-built. It is turned into
    // the full editor window right after the first load.
    enum int loadWindowW = 480;
    enum int loadWindowH = 200;
    glfwWindowHint(GLFW_DECORATED, GLFW_FALSE);
    auto window = glfwCreateWindow(loadWindowW, loadWindowH,
                                   "dcad - editor + preview", null, null);
    glfwWindowHint(GLFW_DECORATED, GLFW_TRUE);
    if (window is null)
    {
        stderr.writeln("failed to create GLFW window");
        return;
    }
    if (primaryMonitor !is null && mode !is null)
    {
        int monitorX, monitorY;
        glfwGetMonitorPos(primaryMonitor, &monitorX, &monitorY);
        glfwSetWindowPos(window,
                         monitorX + (mode.width - loadWindowW) / 2,
                         monitorY + (mode.height - loadWindowH) / 2);
    }
    scope(exit) glfwDestroyWindow(window);
    glfwMakeContextCurrent(window);
    glfwSwapInterval(1);

    // ImGui layout coordinates are screen points. On macOS the GLFW backend
    // already reports Retina density through DisplayFramebufferScale, which
    // ImGui 1.93 uses for font rasterization; scaling layout here as well would
    // make every control twice as large. Windows needs its content scale
    // applied because its framebuffer scale stays 1. DCAD_UI_SCALE remains an
    // explicit override for mixed-DPI setups.
    float forcedScale = 0f;
    immutable scaleOverride = environment.get("DCAD_UI_SCALE", "");
    if (scaleOverride.length)
    {
        try
            forcedScale = scaleOverride.to!float;
        catch (Exception)
            forcedScale = 0f;
    }
    bool imguiReady;

    float detectedScale(GLFWwindow* w)
    {
        version (OSX)
        {
            // Retina density is handled by ImGui's backend via
            // DisplayFramebufferScale. GLFW window sizes are already in points,
            // so applying content scale to layout would overscale the UI.
            return 1f;
        }
        else
        {
            float sx = 0f, sy = 0f;
            glfwGetWindowContentScale(w, &sx, &sy);
            float scale = sx > sy ? sx : sy;
            int framebufferW, framebufferH, windowWPoints, windowHPoints;
            glfwGetFramebufferSize(w, &framebufferW, &framebufferH);
            glfwGetWindowSize(w, &windowWPoints, &windowHPoints);
            if (windowWPoints > 0 && framebufferW > 0)
            {
                immutable ratio = cast(float) framebufferW / windowWPoints;
                if (ratio > scale) scale = ratio;
            }
            return scale > 0f ? scale : 1f;
        }
    }

    void refreshUiScale(GLFWwindow* w)
    {
        immutable requested = forcedScale > 0f ? forcedScale : detectedScale(w);
        immutable clamped = requested < 0.5f ? 0.5f
                          : requested > 4f ? 4f : requested;
        if (clamped > uiScale + 0.01f || clamped < uiScale - 0.01f)
        {
            uiScale = clamped;
            sidebarWidth = px(sidebarWidthBase);
            iconSize = px(iconSizeBase);
            dcad_gui_set_scale(uiScale);
            if (imguiReady) dcad_gui_apply_light_theme();
        }
    }

    refreshUiScale(window);

    void updateTitle()
    {
        auto label = "dcad - " ~ project.name ~ " - " ~ baseName(currentFile);
        glfwSetWindowTitle(window, label.toStringz);
    }
    updateTitle();

    const glSupport = loadOpenGL();
    if (glSupport == GLSupport.noLibrary || glSupport == GLSupport.badLibrary)
    {
        stderr.writeln("failed to load OpenGL: ", glSupport);
        return;
    }

    // --- ImGui ------------------------------------------------------------
    dcad_gui_init(cast(void*) window, "#version 120");
    scope(exit) dcad_gui_shutdown();
    dcad_gui_apply_light_theme(); // Visual Studio Code Light+
    imguiReady = true;

    // --- Application state ------------------------------------------------
    auto editor = dcad_textedit_new();
    scope(exit) dcad_textedit_free(editor);
    dcad_textedit_set_light_palette(editor);

    // Fixed serve-d bridge. It is fail-soft: without serve-d the compiler
    // error list below remains the diagnostics channel.
    auto lsp = new DLspBridge();
    scope(exit) lsp.shutdown();
    lsp.start(projectRoot);
    setAgentCodeIntel(new LspCodeIntel(lsp));
    auto lspText = readText(buildPath(projectRoot, currentFile));
    lsp.openDocument(currentFile, lspText);
    LspSnapshot lspSnapshot;
    // Editor hover / Cmd-Ctrl-click navigation state.
    int hoverLastLine = -1, hoverLastIndex = -1;
    MonoTime hoverSince;
    bool hoverAsked;
    ulong definitionSeenSeq;
    bool definitionPending;
    // Browser-style history of the files shown in the preview.
    string[] navBack, navForward;
    bool navigating;
    bool partPressed;
    string revealPending;     // Explorer row to scroll to after an open
    int partPressIndex = -1;
    float partPressX = 0, partPressY = 0;

    // Hot-load artefacts live in the system temp dir, never in the repo.
    immutable workDir = buildPath(tempDir(), "dcad-gui-" ~ processId.to!string);
    mkdirRecurse(workDir);

    auto host = new ScriptHost(workDir, root, project.root);
    auto jobs = new ScriptJobRunner(host);
    double[string] lastRunSeconds;   // per file: how long its last run took
    string lastRunKey;               // file|source-key of the last good run
    bool autoFixPending;             // an agent turn is waiting for its run
    double runDueAt = -1;            // debounced auto-run after opening a file
    int autoFixAttempts;   // automatic repair rounds since the user's prompt
    enum maxAutoFixAttempts = 2;

    auto viewport = new Viewport();
    scope(exit) viewport.dispose(); // context is still current at scope exit

    // Open a real project file, so the tab name is always truthful and Save
    // never needs a hidden scratch destination.
    dcad_textedit_set_text(editor,
                           readText(buildPath(projectRoot, currentFile)).toStringz);

    string status = "Ready - press Ctrl+Enter (Cmd+Enter) or Run";
    string lastError;
    bool showError;
    float deflection = 1.0f;
    Shape currentShape;

    // Editor pane tabs. The prompt buffer is fixed so ImGui never reallocates
    // it while the UI owns the text; it is cleared after a successful send.
    enum size_t agentPromptCapacity = 8192;
    char[agentPromptCapacity] agentPrompt;
    agentPrompt[] = '\0';

    PromptHistory agentPromptHistory;
    agentPromptHistory.setEntries(agent.promptHistory());
    g_agentPromptHistoryContext.history = &agentPromptHistory;
    scope(exit) g_agentPromptHistoryContext.history = null;
    bool agentPromptFocus;

    // /models picker: -1 closed, otherwise the highlighted catalog row. While
    // it is open the prompt input is hidden so Up/Down drive the list, not the
    // prompt history.
    int agentModelPicker = -1;
    bool agentModelPickerApply;

    bool showAgentDiff;
    /// Expand the per-turn tool/command/subagent summary in the Agent pane.
    bool showAgentActivity;
    /// Last activity revision whose live tail was scrolled to the bottom.
    ulong agentActivityRevision;
    /// Force one scroll-to-bottom after switching to the Agent tab, even when
    /// the transcript has not changed since the last visit.
    bool agentScrollPending;
    // Explorer git colours: the editor's Base16 syntax palette.
    auto gitWatch = new GitStatusWatcher();
    GitStatusMap gitMap;
    double nextGitRefresh = 0;
    float editorShareNow = editorShareDefault;   // code pane share, draggable

    void setGitLabelColor(string rel, bool isDir)
    {
        // The project's state folder and the export folder are always drawn as
        // ignored (both are in .gitignore), even in
        // a folder that is not (yet) a git repository.
        if (rel == ".dcad" || rel.startsWith(".dcad/") ||
            rel == "out" || rel.startsWith("out/"))
        {
            dcad_gui_set_next_label_palette(1);
            return;
        }
        // Palette kinds are shared with the editor's syntax colours.
        final switch (gitMap.stateOf(rel, isDir))
        {
            case GitState.clean: break;
            case GitState.ignored: dcad_gui_set_next_label_palette(1); break;
            case GitState.untracked:
            case GitState.added: dcad_gui_set_next_label_palette(2); break;
            case GitState.modified: dcad_gui_set_next_label_palette(3); break;
            case GitState.deleted:
            case GitState.conflicted: dcad_gui_set_next_label_palette(4); break;
        }
    }

    /// Transcript messages whose long body the user expanded. Keyed by message
    /// index; cleared when a new session starts.
    bool[size_t] agentExpandedMsgs;
    /// Tool steps the user opened to see their exact input and output.
    bool[size_t] agentOpenSteps;

    // Transcript search (Ctrl+F / Cmd+F on the Agent tab). Hits are message
    // indices; the current one is scrolled to and drawn in a stronger colour.
    bool agentSearchOpen;
    bool agentSearchFocus;
    char[256] agentSearchBuf;
    string agentSearchQuery;
    size_t[] agentSearchHits;
    bool[size_t] agentSearchHitSet;
    int agentSearchCur = -1;
    long agentSearchJump = -1;      // message to scroll to on the next draw
    ulong agentSearchSeenRevision = ulong.max;

    void agentSearchGoto()
    {
        if (agentSearchCur < 0 || agentSearchCur >= cast(int) agentSearchHits.length)
            return;
        immutable at = agentSearchHits[agentSearchCur];
        agentSearchJump = cast(long) at;
        // Make the hit visible: open its tool step and unfold long bodies.
        agentOpenSteps[at * 1024] = true;
        agentExpandedMsgs[at] = true;
    }

    void agentSearchRefresh(bool newQuery)
    {
        agentSearchHits = null;
        agentSearchHitSet = null;
        immutable q = agentSearchQuery.toLower;
        if (q.length)
            foreach (i, m; agent.messages)
            {
                if (m.reasoning || m.key.indexOf("reasoning:") >= 0) continue;
                if ((m.text ~ "\n" ~ m.detail ~ "\n" ~ m.output)
                        .toLower.indexOf(q) >= 0)
                {
                    agentSearchHits ~= i;
                    agentSearchHitSet[i] = true;
                }
            }
        agentSearchSeenRevision = agent.revision;
        if (newQuery)
            agentSearchCur = cast(int) agentSearchHits.length - 1; // newest
        else if (agentSearchCur >= cast(int) agentSearchHits.length)
            agentSearchCur = cast(int) agentSearchHits.length - 1;
        if (newQuery && agentSearchCur >= 0)
            agentSearchGoto();
    }



    int currentTab;
    ulong agentRevision = agent.revision;
    bool suppressRun;
    bool playFromAgentTab;
    // Explorer actions. Dialogs and moves run after the tree is drawn, never
    // while it is being walked.
    bool runAfterOpen;
    /// A save asks for a run: the preview follows the saved file, and keeps
    /// the previous model and animation when the new code does not compile.
    bool runAfterSave;
    // SVG preview: replaces the 3D viewport while an .svg file is selected.
    bool showSvg;
    void* svgTex;
    float svgDocW = 1;
    float svgDocH = 1;
    SvgText[] svgTexts;
    float svgZoom = 1;
    float svgPanX = 0;
    float svgPanY = 0;
    float svgLastMx = 0;
    float svgLastMy = 0;
    int dialogKind;               // 0 none, 1 rename, 2 delete
    bool dialogPendingOpen;
    bool dialogFocus;
    string dialogAbs;
    string dialogKey;
    char[256] dialogBuf;
    string pendingMoveFrom;
    string pendingMoveToDir;
    bool pendingMoveSet;

    void undoAgentChange()
    {
        if (!agent.hasPatch || agent.busy) return;
        bool undoAffectsActive;
        foreach (file; agent.patchFiles())
            if (file == currentFile) undoAffectsActive = true;
        if (agent.undoLastChange() && undoAffectsActive)
        {
            immutable path = buildPath(projectRoot, currentFile);
            if (exists(path))
            {
                auto restored = readText(path);
                dcad_textedit_set_text(editor, restored.toStringz);
                lsp.changeDocument(currentFile, restored);
            }
        }
    }

    bool setAgentModel(string id)
    {
        id = id.strip;
        auto cred = agent.credential();
        if (!isFreeAgentModel(id))
        {
            agent.note("Unknown or paid model: " ~ (id.length ? id : "(none)") ~
                       "\nOnly free models are selectable.\n" ~
                       freeAgentModelHelp(cred.model));
            return false;
        }
        agent.saveModel(id);
        // Read the saved value back: an exported DCAD_AGENT_MODEL wins over the
        // project selection, and silently ignoring /models would look like the
        // request came from the old model.
        auto applied = agent.credential();
        if (applied.model != id)
        {
            agent.note("Saved " ~ id ~ " but the active model is still " ~
                       applied.model ~
                       "\nDCAD_AGENT_MODEL overrides the project selection; " ~
                       "unset it to use " ~ id ~ ".");
            return false;
        }
        agent.note("Model set to " ~ id ~ " (" ~ agentModelName(id) ~ ")" ~
                   "\nThe next prompt uses this model.");
        return true;
    }

    void runAgentCommand(string input)
    {
        immutable command = parseAgentCommand(input);
        switch (command.name)
        {
            case "commands":
            case "help":
                agent.note(agentCommandHelp());
                break;
            case "stop":
                if (agent.busy) agent.stop();
                else agent.note("Nothing running");
                break;
            case "new":
            case "clear":
                if (agent.busy) agent.note("Stop the current turn first");
                else { agent.newSession(); agentExpandedMsgs.clear(); agentOpenSteps.clear(); }
                break;
            case "compact":
                agent.compact();
                break;
            case "context":
            {
                immutable info = agent.contextInfo();
                agent.note("Context: ~" ~ formatTokens(info.tokens)
                    ~ " tokens, " ~ (info.bytes / 1024).to!string ~ " KB, "
                    ~ info.messages.to!string ~ " messages ("
                    ~ (info.reasoningBytes / 1024).to!string
                    ~ " KB of it reasoning). /compact shrinks it.");
                break;
            }
            case "diff":
                if (!agent.hasPatch) agent.note("No staged change");
                else
                {
                    showAgentDiff = !showAgentDiff;
                    agent.note(showAgentDiff ? "Diff shown" : "Diff hidden");
                }
                break;
            case "keep":
                if (!agent.hasPatch || agent.busy)
                    agent.note("No staged change to keep");
                else
                    agent.keepLastChange();
                break;
            case "undo":
                if (!agent.hasPatch || agent.busy)
                    agent.note("No staged change to undo");
                else
                    undoAgentChange();
                break;
            case "models":
            {
                auto parts = agentCommandArgs(command.args);
                if (parts.length)
                {
                    setAgentModel(parts[0]);
                    break;
                }
                // Open the keyboard picker instead of printing ten ids to type.
                agentModelPicker = freeAgentModelIndex(agent.credential().model);
                agentModelPickerApply = false;
                break;
            }
            case "model":
            {
                auto parts = agentCommandArgs(command.args);
                if (parts.length)
                {
                    setAgentModel(parts[0]);
                    break;
                }
                auto cred = agent.credential();
                agent.note("Model: " ~ cred.model ~ "\nEndpoint: " ~
                           (cred.baseURL.length ? cred.baseURL : defaultAgentBaseURL) ~
                           "\nUse /models to list free models.");
                break;
            }
            case "auth":
            {
                auto parts = agentCommandArgs(command.args);
                if (parts.length < 1)
                {
                    agent.note("Usage: /auth <key|public> [base-url]");
                    break;
                }
                immutable url = parts.length > 1 ? parts[1] : defaultAgentBaseURL;
                agent.saveCredential(parts[0], url);
                status = "Agent credentials saved";
                agent.note("Credentials saved in .dcad/config.toml");
                break;
            }
            case "login":
                agent.beginLogin();
                break;
            case "logout":
                agent.logout();
                break;
            case "fix-motion":
            case "import-joint":
                if (agent.busy) agent.note("Stop the current turn first");
                else agent.send(input, currentFile);
                break;
            case "status":
            {
                auto session = agent.sessionId.length ? agent.sessionId : "(new)";
                auto cred = agent.credential();
                agent.note("Session: " ~ session ~ "\nRunning: " ~
                           (agent.busy ? "yes" : "no") ~ "\nStaged change: " ~
                           (agent.hasPatch ? "yes" : "no") ~ "\nAccount: " ~
                           (cred.usesOAuth
                                ? "OpenCode Console" ~
                                  (cred.orgID.length ? " (" ~ cred.orgID ~ ")" : "")
                                : "free public key"));
                break;
            }
            default:
                agent.note("Unknown command: /" ~ command.name ~
                           "\nType /commands for the command list");
                break;
        }
    }

    // Project tree state. The empty key is the root accordion; every other
    // key is a project-relative directory path. New projects start collapsed
    // below the root, like VS Code's Explorer.
    bool[string] folderOpen;
    folderOpen[""] = true;

    /// Show an .svg file in the viewport pane (its text stays in the editor).
    void showSvgPreview(string absPath)
    {
        if (svgTex !is null) dcad_gui_svg_free(svgTex);
        svgTex = dcad_gui_svg_load(absPath.toStringz, 3200, &svgDocW, &svgDocH);
        showSvg = svgTex !is null;
        svgTexts = null;
        svgZoom = 1;
        svgPanX = svgPanY = 0;
        if (!showSvg)
        {
            status = "Cannot render " ~ baseName(absPath);
            return;
        }
        try svgTexts = parseSvgTexts(readText(absPath));
        catch (Exception) {}
    }

    /// Open a project file in the editor; .svg files also replace the 3D
    /// view, buildable .d files are run so the element shows at once.
    void openProjectFile(string key, string absPath)
    {
        dlog("open file: %s", key);
        debugState("file", key);
        // Show the file in the Explorer: open its folders, highlight the row
        // and scroll to it.
        {
            string dir = dirName(key);
            while (dir.length && dir != ".")
            {
                folderOpen[dir] = true;
                dir = dirName(dir);
            }
            revealPending = key;
        }
        if (!navigating && currentFile.length && key != currentFile)
        {
            navBack ~= currentFile;
            if (navBack.length > 50) navBack = navBack[1 .. $];
            navForward = null;
        }
        auto openedText = readText(absPath);
        lsp.closeDocument(currentFile);
        dcad_textedit_set_text(editor, openedText.toStringz);
        currentFile = key;
        lsp.openDocument(key, openedText);
        status = "Opened " ~ key;
        updateTitle();
        if (key.endsWith(".svg"))
            showSvgPreview(absPath);
        else
            showSvg = false;
        runAfterOpen = key.endsWith(".d") &&
            ["build()", "dcadMain()", "dcadParts()"]
                .any!(m => openedText.canFind(m));
    }

    /// Back / forward through the files opened so far (a click on a piece, the
    /// Explorer, a go-to-definition all add to the history).
    void navigateHistory(bool back)
    {
        if (back ? navBack.length == 0 : navForward.length == 0) return;
        string target;
        if (back)
        {
            target = navBack[$ - 1];
            navBack = navBack[0 .. $ - 1];
            navForward ~= currentFile;
        }
        else
        {
            target = navForward[$ - 1];
            navForward = navForward[0 .. $ - 1];
            navBack ~= currentFile;
        }
        immutable absTarget = buildPath(projectRoot, target);
        if (!exists(absTarget))
        {
            status = target ~ " no longer exists";
            return;
        }
        navigating = true;
        scope(exit) navigating = false;
        try openProjectFile(target, absTarget);
        catch (Exception)
            status = "Cannot open " ~ target;
    }

    /// Open the file that builds animation part `index`. The part names its
    /// own source (the piece file); projects that do not fall back to the id
    /// convention.
    void openPartSource(int index)
    {
        auto partName = host.animPartName(index);
        auto rel = host.animPartSource(index);
        if (rel !is null && (!rel.length
            || !exists(buildPath(projectRoot, rel))))
            rel = null;
        if (rel is null)
            rel = partSourceFile(host.animPartId(index), projectRoot);
        if (rel is null && partName.length)
            rel = partSourceFile(partName, projectRoot);
        if (rel is null)
        {
            status = "No source file for " ~ partName;
            return;
        }
        dlog("part %d (%s) -> %s", index, host.animPartId(index), rel);
        try openProjectFile(rel, buildPath(projectRoot, rel));
        catch (Exception)
            status = "Cannot open " ~ rel;
    }

    /// Open the current file's text in the editor after a file operation.
    void loadEditorFile(string key)
    {
        auto path = buildPath(projectRoot, key);
        if (!exists(path)) return;
        auto text = readText(path);
        dcad_textedit_set_text(editor, text.toStringz);
        currentFile = key;
        lsp.openDocument(key, text);
        updateTitle();
    }

    /// Rename or move a file or folder (both project-relative keys). Module
    /// declarations and imports follow, so the project keeps compiling.
    /// Returns an error message, or null on success.
    string moveEntry(string oldKey, string newKey)
    {
        if (oldKey == newKey) return null;
        immutable from = buildPath(projectRoot, oldKey);
        immutable to = buildPath(projectRoot, newKey);
        if (!exists(from)) return oldKey ~ " no longer exists";
        if (exists(to)) return newKey ~ " already exists";
        if (newKey.startsWith(oldKey ~ "/"))
            return "cannot move a folder into itself";
        try
        {
            // Keep unsaved edits of the open file: the move reads from disk.
            if (currentFile.length && exists(buildPath(projectRoot, currentFile)))
                write(buildPath(projectRoot, currentFile),
                      fromStringz(dcad_textedit_get_text(editor)).idup);

            string[2][] renames;
            if (isDir(from))
            {
                foreach (e; dirEntries(from, "*.d", SpanMode.depth))
                {
                    immutable rel = e.name[projectRoot.length + 1 .. $];
                    renames ~= [moduleOf(rel),
                                moduleOf(newKey ~ rel[oldKey.length .. $])];
                }
            }
            else if (oldKey.endsWith(".d") && newKey.endsWith(".d"))
                renames ~= [moduleOf(oldKey), moduleOf(newKey)];

            mkdirRecurse(dirName(to));
            rename(from, to);

            if (renames.length)
                foreach (e; dirEntries(projectRoot, "*.d", SpanMode.depth))
                {
                    immutable rel = e.name[projectRoot.length .. $];
                    if (rel.canFind("/.") || rel.startsWith("/out/")) continue;
                    auto before = readText(e.name);
                    auto after = rewriteModuleRefs(before, renames);
                    if (after != before) write(e.name, after);
                }

            bool[string] moved;
            foreach (k, v; folderOpen)
                if (k == oldKey || k.startsWith(oldKey ~ "/"))
                    moved[newKey ~ k[oldKey.length .. $]] = v;
            foreach (k; folderOpen.keys)
                if (k == oldKey || k.startsWith(oldKey ~ "/"))
                    folderOpen.remove(k);
            foreach (k, v; moved) folderOpen[k] = v;

            lsp.closeDocument(currentFile);
            string next = currentFile;
            if (currentFile == oldKey || currentFile.startsWith(oldKey ~ "/"))
                next = newKey ~ currentFile[oldKey.length .. $];
            loadEditorFile(next);
        }
        catch (Exception e)
            return e.msg;
        return null;
    }

    string deleteEntry(string key)
    {
        immutable path = buildPath(projectRoot, key);
        try
        {
            if (!exists(path)) return key ~ " no longer exists";
            if (isDir(path)) rmdirRecurse(path); else remove(path);
            foreach (k; folderOpen.keys)
                if (k == key || k.startsWith(key ~ "/"))
                    folderOpen.remove(k);
            if (currentFile == key || currentFile.startsWith(key ~ "/"))
            {
                lsp.closeDocument(currentFile);
                if (exists(buildPath(projectRoot, project.entry)))
                    loadEditorFile(project.entry);
                else
                {
                    currentFile = "";
                    dcad_textedit_set_text(editor, "");
                    updateTitle();
                }
            }
        }
        catch (Exception e)
            return e.msg;
        return null;
    }

    /// Right-click menu for the Explorer row just drawn.
    void pathContextMenu(string absPath, string key)
    {
        if (dcad_gui_begin_item_context(("##ctx-" ~ key).toStringz) == 0)
            return;
        if (dcad_gui_selectable("Rename...", 0) != 0)
        {
            dialogKind = 1;
            dialogAbs = absPath;
            dialogKey = key;
            dialogBuf[] = '\0';
            auto name = baseName(key);
            dialogBuf[0 .. name.length < 255 ? name.length : 255] =
                name[0 .. name.length < 255 ? name.length : 255];
            dialogPendingOpen = true;
            dialogFocus = true;
        }
        if (dcad_gui_selectable("Delete...", 0) != 0)
        {
            dialogKind = 2;
            dialogAbs = absPath;
            dialogKey = key;
            dialogPendingOpen = true;
        }
        if (dcad_gui_selectable("Copy path", 0) != 0)
        {
            dcad_gui_set_clipboard(absPath.toStringz);
            status = "Copied " ~ absPath;
        }
        if (dcad_gui_selectable("Copy relative path", 0) != 0)
        {
            dcad_gui_set_clipboard((key.length ? key : ".").toStringz);
            status = "Copied " ~ (key.length ? key : ".");
        }
        dcad_gui_end_popup();
    }

    /// Right-click menu and drag and drop of the Explorer row just drawn.
    /// `dropDir` is the folder (project-relative, "" for the root) that
    /// dropped entries land in.
    void rowInteractions(string absPath, string key, string dropDir)
    {
        dcad_gui_drag_source(key.toStringz);
        if (auto dropped = dcad_gui_drop_target())
        {
            pendingMoveFrom = fromStringz(dropped).idup;
            pendingMoveToDir = dropDir;
            pendingMoveSet = true;
        }
        pathContextMenu(absPath, key);
    }

    /// Pending drop and the rename/delete dialogs. Called once per frame at a
    /// fixed place in the Explorer so the popup ids stay stable.
    void explorerDialogs()
    {
        if (pendingMoveSet)
        {
            pendingMoveSet = false;
            immutable newKey = (pendingMoveToDir.length
                ? pendingMoveToDir ~ "/" : "") ~ baseName(pendingMoveFrom);
            if (newKey != pendingMoveFrom)
            {
                auto err = moveEntry(pendingMoveFrom, newKey);
                status = err is null
                    ? "Moved " ~ pendingMoveFrom ~ " to " ~ newKey
                    : "Cannot move: " ~ err;
            }
        }
        if (dialogKind == 0) return;
        immutable popup = (dialogKind == 1 ? "Rename" : "Delete") ~ "##explorer";
        if (dialogPendingOpen)
        {
            dcad_gui_open_popup(popup.toStringz);
            dialogPendingOpen = false;
        }
        if (dcad_gui_begin_modal(popup.toStringz) == 0)
        {
            dialogKind = 0;
            return;
        }
        bool close;
        if (dialogKind == 1)
        {
            dcad_gui_text(("Rename " ~ dialogKey).toStringz);
            if (dialogFocus)
            {
                dcad_gui_set_keyboard_focus_here();
                dialogFocus = false;
            }
            bool accept = dcad_gui_input_text_enter(
                "##rename-name", dialogBuf.ptr, cast(int) dialogBuf.length,
                px(280)) != 0;
            if (dcad_gui_button("Rename")) accept = true;
            dcad_gui_same_line();
            if (dcad_gui_button("Cancel")) close = true;
            if (accept)
            {
                immutable name = fromStringz(dialogBuf.ptr).idup.strip;
                if (!name.length || name.canFind('/') || name.canFind('\\'))
                    status = "Invalid name";
                else
                {
                    immutable parent = dirName(dialogKey);
                    immutable newKey = (parent == "." ? "" : parent ~ "/") ~ name;
                    auto err = moveEntry(dialogKey, newKey);
                    status = err is null ? "Renamed to " ~ newKey
                                         : "Cannot rename: " ~ err;
                    if (err is null) close = true;
                }
            }
        }
        else
        {
            dcad_gui_text(("Delete " ~ dialogKey ~ "?").toStringz);
            dcad_gui_text("This cannot be undone.");
            if (dcad_gui_button("Delete"))
            {
                auto err = deleteEntry(dialogKey);
                status = err is null ? "Deleted " ~ dialogKey
                                     : "Cannot delete: " ~ err;
                close = true;
            }
            dcad_gui_same_line();
            if (dcad_gui_button("Cancel")) close = true;
        }
        if (close)
        {
            dcad_gui_close_current_popup();
            dialogKind = 0;
        }
        dcad_gui_end_popup();
    }

    void drawFileTree(string absDir, string relDir)
    {
        FileEntry[] entries;
        foreach (entry; dirEntries(absDir, SpanMode.shallow))
        {
            auto name = baseName(entry.name);
            // `.dcad` (agent state, cache) is shown, greyed like an ignored
            // folder; other dot-folders such as `.git` stay hidden.
            if ((name.startsWith(".") && name != ".dcad") || name == "build" ||
                name == "vendor" ||
                name == "node_modules") continue;
            if (!entry.isDir && extension(name).length == 0) continue;
            entries ~= FileEntry(name, entry.name, entry.isDir);
        }
        sort!((a, b) => a.isDir != b.isDir ? a.isDir : a.name < b.name)(entries);

        foreach (e; entries)
        {
            immutable key = relDir.length ? relDir ~ "/" ~ e.name : e.name;
            if (e.isDir)
            {
                int open = folderOpen.get(key, false) ? 1 : 0;
                setGitLabelColor(key, true);
                immutable nodeOpen = dcad_gui_tree_node_icon(
                        key.toStringz, e.name.toStringz, &open,
                        iconTexture(open != 0 ? iconFolderOpen : iconFolder),
                        px(16), px(16)) != 0;
                rowInteractions(e.path, key, key);
                if (nodeOpen)
                {
                    folderOpen[key] = true;
                    drawFileTree(e.path, key);
                    dcad_gui_tree_pop();
                }
                else
                    folderOpen[key] = false;
                dcad_gui_tree_gap();
            }
            else
            {
                int selected = key == currentFile ? 1 : 0;
                auto fi = fileIcon(e.name);
                immutable id = "##" ~ key;
                setGitLabelColor(key, false);
                if (dcad_gui_selectable_icon(
                        id.toStringz, e.name.toStringz, selected,
                        iconTexture(fi.texture), px(16), px(16)) != 0)
                {
                    try
                        openProjectFile(key, e.path);
                    catch (Exception)
                        status = "Cannot open " ~ key;
                }
                if (revealPending == key)
                {
                    dcad_gui_set_scroll_here_y(0.5f);
                    revealPending = null;
                }
                immutable parentDir = dirName(key);
                rowInteractions(e.path, key, parentDir == "." ? "" : parentDir);
            }
        }
    }

    /// Compact VS Code icon button with a hover tooltip.
    bool iconButton(string icon, string tip)
    {
        immutable pressed = dcad_gui_icon_button(
            ("##" ~ icon).toStringz, iconTexture(icon), iconSize) != 0;
        dcad_gui_set_item_tooltip(tip.toStringz);
        return pressed;
    }

    /// Write the editor text to the current file (Save button, both tabs).
    void saveCurrentFile()
    {
        if (!currentFile.length)
            currentFile = project.entry;
        immutable target = buildPath(projectRoot, currentFile);
        auto editorText = fromStringz(dcad_textedit_get_text(editor)).idup;
        write(target, editorText);
        lsp.saveDocument(currentFile, editorText);
        status = "Saved " ~ target;
        if (currentFile.endsWith(".d")) runAfterSave = true;
        nextGitRefresh = 0;     // the Explorer colours follow the save
        updateTitle();
    }

    /// The SVG preview: fit, wheel zoom around the cursor, drag to pan.
    void svgPane()
    {
        float x, y, w, h;
        dcad_gui_get_window_pos(&x, &y);
        dcad_gui_get_window_size(&w, &h);
        dcad_gui_text((baseName(currentFile) ~ "   SVG preview").toStringz);
        dcad_gui_same_line();
        if (iconButton(iconFit, "Fit to window"))
        {
            svgZoom = 1;
            svgPanX = svgPanY = 0;
        }
        dcad_gui_separator();

        float cursorX, cursorY;
        dcad_gui_get_cursor_screen_pos(&cursorX, &cursorY);
        immutable cw = w - px(16) > px(16) ? w - px(16) : px(16);
        immutable ch = (y + h - px(8)) - cursorY > px(80)
            ? (y + h - px(8)) - cursorY : px(80);
        dcad_gui_invisible_button("##svgcanvas", cw, ch);
        immutable hovered = dcad_gui_is_item_hovered() != 0;
        immutable dragging = dcad_gui_is_item_active() != 0;

        immutable fit = (cw / svgDocW < ch / svgDocH ? cw / svgDocW : ch / svgDocH) * 0.96f;
        float mx, my;
        dcad_gui_get_mouse_pos(&mx, &my);
        if (dragging)
        {
            svgPanX += mx - svgLastMx;
            svgPanY += my - svgLastMy;
        }
        svgLastMx = mx;
        svgLastMy = my;
        immutable wheel = hovered ? dcad_gui_get_mouse_wheel_y() : 0f;
        if (wheel != 0)
        {
            // Keep the document point under the cursor fixed while zooming.
            immutable oldScale = fit * svgZoom;
            immutable cxMid = cursorX + cw / 2 + svgPanX;
            immutable cyMid = cursorY + ch / 2 + svgPanY;
            immutable docX = (mx - cxMid) / oldScale;
            immutable docY = (my - cyMid) / oldScale;
            float zoom = svgZoom * (wheel > 0 ? 1.15f : 1 / 1.15f);
            if (zoom < 0.2f) zoom = 0.2f;
            if (zoom > 40f) zoom = 40f;
            svgZoom = zoom;
            svgPanX = mx - (cursorX + cw / 2) - docX * fit * svgZoom;
            svgPanY = my - (cursorY + ch / 2) - docY * fit * svgZoom;
        }

        immutable scale = fit * svgZoom;
        immutable originX = cursorX + cw / 2 + svgPanX - svgDocW * scale / 2;
        immutable originY = cursorY + ch / 2 + svgPanY - svgDocH * scale / 2;
        dcad_gui_push_clip(cursorX, cursorY, cursorX + cw, cursorY + ch);
        dcad_gui_overlay_image(svgTex, originX, originY,
                               originX + svgDocW * scale, originY + svgDocH * scale);
        foreach (t; svgTexts)
        {
            immutable size = cast(float)(t.size * scale);
            if (size < 3) continue;     // too small to read: skip the work
            auto label = t.text.toStringz;
            float tx = originX + cast(float) t.x * scale;
            immutable width = dcad_gui_text_width_sized(label, size);
            if (t.anchor == 1) tx -= width / 2;
            else if (t.anchor == 2) tx -= width;
            immutable ty = originY + cast(float) t.y * scale - size * 0.82f;
            if (t.halo)
                foreach (d; [[-1f, 0f], [1f, 0f], [0f, -1f], [0f, 1f]])
                    dcad_gui_overlay_text_sized(tx + d[0] * size * 0.12f,
                        ty + d[1] * size * 0.12f, label, size, 1, 1, 1, 1);
            dcad_gui_overlay_text_sized(tx, ty, label, size,
                                        t.color[0], t.color[1], t.color[2], 1);
        }
        dcad_gui_pop_clip();
    }

    bool toggleIconButton(string icon, string tip, bool active)
    {
        immutable pressed = dcad_gui_toggle_icon_button(
            ("##" ~ icon).toStringz, iconTexture(icon), iconTexture(iconCheck),
            iconSize, active ? 1 : 0) != 0;
        dcad_gui_set_item_tooltip(tip.toStringz);
        return pressed;
    }

    // Animation state. Parts are meshed once; each frame only updates a
    // per-part translation uniform, so playback is independent of OCCT.
    bool hasAnimation;
    bool showDims;                // "Dimensions" overlay toggle
    Element[] dimElements;        // element boxes at rest, for the overlay
    int hoverDimPart = -1;        // part under the mouse (picked in the render)
    AngleMark[] hoverAngles;      // non-right angles of that part (rest pose)
    // Collision check of the current motion (Check collisions button): runs
    // `dcad-gui --check-motion --json` in a thread and shows the pairs found.
    struct GuiContact
    {
        int a, b;
        bool atRest;
        double t, endT, volume;
        string aName, bName;
    }
    GuiContact[] collisionList;
    bool collisionRunning, collisionShow, collisionReady;
    string collisionFile, collisionMessage, collisionRaw;
    int collisionStatus, collisionSel = -1;
    bool collisionTimedOut;
    Mutex collisionLock;

    void startCollisionCheck()
    {
        if (collisionRunning || !currentFile.length) return;
        if (collisionLock is null) collisionLock = new Mutex;
        immutable file = currentFile;
        immutable root = projectRoot;
        collisionRunning = true;
        collisionShow = true;
        collisionFile = file;
        collisionSel = -1;
        collisionList = null;
        collisionMessage = "Checking " ~ file ~ " (saved version) ...";
        auto worker = new Thread({
            import std.file : thisExePath;
            ProcSpec spec;
            spec.argv = [thisExePath(), "--check-motion", root, file, "--json"];
            spec.workDir = root;
            spec.timeoutSeconds = 300;
            spec.maxOutput = 256 * 1024;
            spec.label = "check-motion " ~ file;
            auto run = runBounded(spec);
            synchronized (collisionLock)
            {
                collisionRaw = run.output;
                collisionStatus = run.status;
                collisionTimedOut = run.timedOut;
                collisionReady = true;
            }
        });
        worker.isDaemon = true;
        worker.start();
    }

    void pollCollisionCheck()
    {
        if (!collisionRunning || collisionLock is null) return;
        string raw;
        int status;
        bool timedOut;
        synchronized (collisionLock)
        {
            if (!collisionReady) return;
            collisionReady = false;
            raw = collisionRaw;
            status = collisionStatus;
            timedOut = collisionTimedOut;
        }
        collisionRunning = false;
        collisionList = null;
        if (timedOut)
        {
            collisionMessage = "Collision check timed out (300 s)";
            return;
        }
        try
        {
            auto json = parseJSON(raw);
            if (!json["ok"].boolean)
            {
                collisionMessage = "Cannot check: " ~ json["error"].str;
                return;
            }
            foreach (c; json["contacts"].array)
                collisionList ~= GuiContact(
                    cast(int) c["a"].integer, cast(int) c["b"].integer,
                    c["atRest"].type == JSONType.true_,
                    c["t"].floating, c["endT"].floating, c["volume"].floating,
                    c["aName"].str, c["bName"].str);
            immutable n = json["collisions"].integer;
            collisionMessage = n == 0
                ? (collisionList.length ? "No collisions (model overlaps in the closed pose)"
                                        : "No collisions")
                : n.to!string ~ " collision(s)";
            dlog("collision check of %s: %s", collisionFile, collisionMessage);
        }
        catch (Exception e)
        {
            collisionMessage = "Collision check failed (exit " ~ status.to!string
                ~ ")";
            dlog("collision check output: %s", raw);
        }
    }

    FeatureEdge[] soloFeatures;   // feature quotes of a single-element view
    AngleMark[] soloAngles;       // non-right angles of a single-element view
    FeatureEdge[] hoverFeatures;  // feature quotes of the hovered piece

    /// Feature dimensions (tenon, mortise, shoulders) of a shape, from its
    /// tessellation. `box` is the shape's bounding box.
    FeatureEdge[] featuresOf(const(void)* shape, double[6] box)
    {
        if (shape is null) return null;
        DcadMesh m;
        if (dcad_mesh_shape(shape, deflection, &m) != 0) return null;
        scope(exit) dcad_mesh_free(&m);
        immutable n = cast(size_t) m.triangles * 9;
        return featureEdges(m.vertices[0 .. n], m.normals[0 .. n], box);
    }
    int hoverAnglesPart = -2;
    double[] poseOffsets;         // current per-part offsets (3 per part)
    bool animPlaying;
    double animTime;              // seconds into the current cycle
    float animFps = 10.0f;        // OpenSCAD-style animation settings
    int animSteps = 100;
    double lastFrameTime = glfwGetTime();

    /// One full cycle takes `steps / fps` seconds, as in OpenSCAD.
    double cycleSeconds()
    {
        return animSteps > 0 && animFps > 0
            ? cast(double) animSteps / animFps : 1.0;
    }

    void applyRunResult(RunResult result)
    {
        showSvg = false;
        dlog("run result for %s: %s", currentFile,
             result.ok() ? "ok" : "error: " ~ result.error);
        if (result.ok())
        {
            currentShape = result.shape;
            hasAnimation = host.hasAnimation;
            dlog("run ok: %s hasAnimation=%s parts=%d", currentFile, hasAnimation, host.animPartCount());
            immutable count = host.animPartCount();
            if (hasAnimation)
            {
                const(void)*[] ptrs;
                foreach (i; 0 .. count)
                {
                    auto p = host.animPartShape(i);
                    if (p !is null) ptrs ~= p;
                }
                immutable tris = viewport.setParts(ptrs, deflection);
                dlog("applied %s: %d parts, %d shapes meshed, %d triangles", currentFile, count, ptrs.length, tris);
                immutable clickId = environment.get("DCAD_DEBUG_CLICK_ID", "");
                if (clickId.length)
                    foreach (pi; 0 .. count)
                        if (host.animPartId(cast(int) pi) == clickId)
                        {
                            openPartSource(cast(int) pi);
                            dlog("debug click %s -> current file %s", clickId, currentFile);
                            break;
                        }
                if (debugEnabled)
                {
                    bool[string] sources;
                    size_t without;
                    foreach (pi; 0 .. count)
                    {
                        auto src = host.animPartSource(cast(int) pi);
                        if (src.length) sources[src] = true; else ++without;
                        if (environment.get("DCAD_DEBUG_SOURCES", "") == "1")
                            dlog("part %d %s -> %s", pi, host.animPartId(cast(int) pi), src);
                    }
                    dlog("part sources: %d distinct files, %d parts without: %s",
                         sources.length, without, sources.keys);
                }
                float[4][] colors;
                foreach (i; 0 .. count)
                {
                    double[3] c;
                    if (host.animPartShape(i) is null) continue;
                    colors ~= materialColor(host.animPartMaterial(i), c)
                        ? [cast(float) c[0], cast(float) c[1], cast(float) c[2], 1f]
                        : noMaterial;
                }
                viewport.setPartColors(colors);
                animTime = 0;
                animPlaying = true;
                status = "OK - " ~ count.to!string ~ " parts, " ~
                         tris.to!string ~ " triangles (animated)";
            }
            else
            {
                immutable tris = viewport.setShape(
                    cast(const(void)*)&currentShape.native(), deflection);
                // An element file may declare its material (dcadMaterial());
                // otherwise it gets the active shader's colour, like any part.
                double[3] mc;
                viewport.setMeshColor(materialColor(host.scriptMaterial(), mc)
                    ? [cast(float) mc[0], cast(float) mc[1],
                       cast(float) mc[2], 1f]
                    : noMaterial);
                dlog("single shape %s material=\"%s\"", currentFile, host.scriptMaterial());
                status = "OK - " ~ tris.to!string ~ " triangles";
            }
            dimElements = null;
            poseOffsets = null;
            hoverAnglesPart = -2;
            if (hasAnimation)
            {
                foreach (i; 0 .. count)
                {
                    auto p = host.animPartShape(i);
                    if (p is null) continue;
                    double[6] b;
                    dcad_bbox(p, b.ptr);
                    auto name = host.animPartName(i);
                    dimElements ~= Element(name.length ? name
                        : "Part " ~ (i + 1).to!string, b);
                }
            }
            else
                dimElements ~= Element(baseName(currentFile),
                                       currentShape.bounds());
            soloFeatures = null;
            soloAngles = null;
            hoverFeatures = null;
            if (dimElements.length == 1)
            {
                const(void)* soloShape;
                if (hasAnimation)
                {
                    foreach (i; 0 .. count)
                        if (host.animPartShape(i) !is null)
                        {
                            soloShape = host.animPartShape(i);
                            break;
                        }
                }
                else
                    soloShape = cast(const(void)*)&currentShape.native();
                soloFeatures = featuresOf(soloShape, dimElements[0].box);
                if (soloShape !is null)
                {
                    // Angles belong to the piece view: every crease that is
                    // not a right angle, marked where it is.
                    DcadMesh m;
                    if (dcad_mesh_shape(soloShape, deflection, &m) == 0)
                    {
                        scope(exit) dcad_mesh_free(&m);
                        immutable n = cast(size_t) m.triangles * 9;
                        soloAngles = oddAngles(m.vertices[0 .. n], m.normals[0 .. n]);
                    }
                }
                dlog("feature quotes of %s: %d, angles: %d", currentFile,
                     soloFeatures.length, soloAngles.length);
                foreach (f; soloFeatures)
                    dlog("  feature %.1f along %s at (%.0f, %.0f, %.0f)", f.length,
                         f.b[0] != f.a[0] ? "X" : f.b[1] != f.a[1] ? "Y" : "Z",
                         f.a[0], f.a[1], f.a[2]);
            }
            lastError = null;
            showError = false;
        }
        else
        {
            // Keep what is on screen (model, animation, playback): a typo in a
            // saved file should not blank the preview. The error is shown
            // below the editor; the next successful run replaces the preview.
            lastError = result.error;
            showError = true;
            status = hasAnimation || currentShape !is null
                ? "Script failed - the previous preview is kept; see error below"
                : "Script failed - see error below";
        }
    }

    /// Progress of the running job, 0..0.95, that only ever goes up. With a
    /// known duration (the file's last run) it is elapsed / expected;
    /// otherwise it eases towards 0.9 (1 - e^(-t/2.5)). Reaching the geometry
    /// stage also lifts it to at least 0.35, so a switch never moves it back.
    float runProgress(float elapsed, double expected, string stage)
    {
        float f = expected > 0.3
            ? elapsed / cast(float) expected
            : 0.9f * (1.0f - exp(-elapsed / 2.5f));
        if (stage == "Building geometry" && f < 0.35f) f = 0.35f;
        return f > 0.95f ? 0.95f : f;
    }

    /// Queue the open file on the worker thread. The window stays responsive:
    /// the previous model remains on screen and a loading bar appears over the
    /// preview when the run takes longer than a moment. `allowSkip` (used for
    /// the automatic run after opening a file) skips the run when nothing
    /// changed since the last successful one.
    void startRun(bool allowSkip)
    {
        if (currentFile.endsWith(".svg"))
        {
            status = "An SVG is selected: open a .d file to run it";
            return;
        }
        auto src = fromStringz(dcad_textedit_get_text(editor)).idup;
        if (allowSkip && !jobs.busy)
        {
            host.refreshSources();
            if (lastRunKey == currentFile ~ "|" ~ host.sourceCacheKey(src))
            {
                status = "Up to date";
                return;
            }
        }
        debugPhase("run script " ~ currentFile);
        g_projectLoading = true;       // menu actions wait for the worker
        jobs.submit(src, precompiledBase(root, projectRoot, currentFile),
                    currentFile);
    }

    void doRunScript() { startRun(false); }

    /// Agent turn finished: with the run result in, either hand an error back
    /// to the agent (a couple of rounds) or ask the user for details.
    void afterAgentRun()
    {
        if (lastError.length && autoFixAttempts < maxAutoFixAttempts)
        {
            ++autoFixAttempts;
            enum limit = 3000;
            immutable shown = lastError.length > limit
                ? lastError[0 .. limit] ~ "\n[truncated]" : lastError;
            immutable fixPrompt =
                "After your last change, running " ~ currentFile
                ~ " failed (automatic check "
                ~ autoFixAttempts.to!string ~ "/"
                ~ maxAutoFixAttempts.to!string ~ "). Fix the cause in "
                ~ "the files you changed; read the failing source before "
                ~ "editing, and make sure every value the error mentions "
                ~ "is positive/valid.\n\nError:\n" ~ shown;
            dlog("auto-fix round %d: %s", autoFixAttempts,
                 lastError.length > 200 ? lastError[0 .. 200] : lastError);
            if (agent.send(fixPrompt, currentFile))
                status = "Agent repairing: " ~ autoFixAttempts.to!string
                       ~ "/" ~ maxAutoFixAttempts.to!string;
        }
        else if (lastError.length)
        {
            // Automatic rounds are used up: stop looping and ask the user
            // for the missing information instead of guessing again.
            dlog("auto-fix gave up after %d rounds", autoFixAttempts);
            agent.note("I could not make " ~ currentFile ~ " run after "
                ~ autoFixAttempts.to!string ~ " automatic attempts. Last "
                ~ "error:\n" ~ (lastError.length > 600
                    ? lastError[0 .. 600] ~ "..." : lastError)
                ~ "\n\nHelp me with details: which part or dimension "
                ~ "looks wrong, what the joint should look like, or "
                ~ "paste more of the error. Then send your next prompt.");
            autoFixAttempts = 0;
        }
        else
            autoFixAttempts = 0;
    }

    /// Frame hook: take a finished run from the worker and show it.
    void pollRunResult()
    {
        JobDone done;
        if (!jobs.poll(done)) return;
        g_projectLoading = false;
        debugPhaseEnd();
        lastRunSeconds[done.file] = done.seconds;
        dlog("run finished: %s in %.2f s (%s)", done.file, done.seconds,
             done.result.ok() ? "ok" : "error");
        applyRunResult(done.result);
        lastRunKey = done.result.ok() ? done.file ~ "|" ~ done.key : null;
        lastFrameTime = glfwGetTime();
        if (autoFixPending)
        {
            autoFixPending = false;
            afterAgentRun();
        }
    }

    /// Modal variant for startup and project switches: draws the "Loading
    /// project" panel until the worker has finished, then applies the result.
    void runWithLoading()
    {
        g_projectLoading = true;
        scope(exit) g_projectLoading = false;
        auto src = fromStringz(dcad_textedit_get_text(editor)).idup;
        jobs.submit(src, precompiledBase(root, projectRoot, currentFile),
                    currentFile);

        immutable started = glfwGetTime();
        enum int loadingFlags = windowFlagsNoTitleBar | windowFlagsNoResize |
                                windowFlagsNoMove | windowFlagsNoSavedSettings |
                                windowFlagsNoDocking;
        JobDone done;
        while (!jobs.poll(done))
        {
            dcad_native_menu_poll();
            glfwPollEvents();
            debugHeartbeat();
            refreshUiScale(window);
            if (glfwWindowShouldClose(window))
                return;

            // Only the modal is drawn in this nested loop, so paint a stable
            // backdrop instead of relying on undefined swapped-buffer contents.
            glClearColor(0.97f, 0.97f, 0.97f, 1.0f);
            glClear(GL_COLOR_BUFFER_BIT);
            dcad_gui_new_frame();
            float vw, vh;
            dcad_gui_get_viewport_size(&vw, &vh);
            immutable boxW = px(420);
            immutable boxH = px(150);
            dcad_gui_set_next_window_pos(vw / 2 - boxW / 2,
                                         vh / 2 - boxH / 2, condAlways);
            dcad_gui_set_next_window_size(boxW, boxH, condAlways);
            // The loading panel is a plain panel on the backdrop: no title
            // bar and no window border.
            dcad_gui_push_borderless_window();
            if (dcad_gui_begin("Loading project", loadingFlags))
            {
                auto label = "Loading " ~ baseName(project.entry) ~ "...";
                dcad_gui_spacing();
                dcad_gui_text(label.toStringz);
                dcad_gui_spacing();
                immutable elapsed = cast(float)(glfwGetTime() - started);
                immutable fraction = runProgress(
                    elapsed, lastRunSeconds.get(currentFile, 0.0), jobs.stage());
                dcad_gui_progress_bar_follow(fraction, -1f, px(22),
                                      (jobs.stage() ~ "...").toStringz);
                dcad_gui_spacing();
                dcad_gui_text_wrapped(
                    "Preparing the script and 3D preview.".toStringz);
            }
            dcad_gui_end();
            dcad_gui_pop_style_var();
            dcad_gui_render();
            glfwSwapBuffers(window);
            Thread.sleep(dur!"msecs"(8));
        }
        lastRunSeconds[done.file] = done.seconds;
        applyRunResult(done.result);
        lastRunKey = done.result.ok() ? done.file ~ "|" ~ done.key : null;
        lastFrameTime = glfwGetTime();
    }

    // Dock / Cmd+Tab icon. A packaged .app gets it from Info.plist; this
    // covers runs from a source checkout (`mise run app`).
    version (OSX)
    {
        foreach (candidate; [buildPath(root, "assets", "dcad-icon.png"),
                             buildPath(root, "gui", "assets", "dcad-icon.png")])
            if (exists(candidate))
            {
                dcad_set_app_icon(candidate.toStringz);
                break;
            }
    }

    // Initial run so the viewport is not empty on startup. The loading modal
    // covers the compile; the native menu is installed afterwards so no menu
    // callback can mutate ScriptHost while the worker owns it.
    runWithLoading();

    // The modal window becomes the application window.
    glfwSetWindowAttrib(window, GLFW_DECORATED, GLFW_TRUE);
    glfwSetWindowSize(window, windowW, windowH);
    glfwSetWindowPos(window, 0, 40);

    g_menuViewport = viewport;
    scope(exit) g_menuViewport = null;
    auto native = nativeHandles(cast(void*) window);
    dcad_install_native_menu(native.window, native.display,
                             &dcad_shader_menu_callback,
                             &dcad_new_project_callback);

    /// File > New Project: choose the project directory, scaffold the daimochi
    /// sample into it from the embedded template, switch the host to it and
    /// rebuild. The chosen directory is the project root.
    void createNewProject()
    {
        auto chosen = chooseProjectParent();
        immutable usedFallback = chosen is null;
        immutable target = usedFallback
            ? fallbackProjectRoot() : newProjectRoot(chosen);

        try
        {
            auto created = Project.create(target, root);
            destroy(host);
            host = new ScriptHost(workDir, root, created.root);
            jobs.setHost(host);
            lastRunKey = null;
            project = created;
            projectRoot = created.root;
            currentFile = created.entry;
            rememberProject(created.root, created.name);
            agent.open(created.root, created.name);
            agentPrompt[] = '\0';
            agentRevision = agent.revision;
            immutable createdText = readText(created.entryPath());
            dcad_textedit_set_text(editor, createdText.toStringz);
            lsp.shutdown();
            lsp.start(created.root);
            lsp.openDocument(created.entry, createdText);
            updateTitle();
            runWithLoading();
            status = "Created " ~ created.root
                   ~ (usedFallback ? " (folder picker unavailable)" : "")
                   ~ (created.gitError.length
                        ? " (" ~ created.gitError ~ ")" : " (git repo on main)");
        }
        catch (Exception e)
            status = "New project failed: " ~ e.msg;
    }

    g_newProjectAction = &createNewProject;
    scope(exit) g_newProjectAction = null;

    /// File > Export > GLB / SVG report: ask for a file name (default
    /// out/<project>.<ext>) and write the last run's model.
    void exportAction(int format)
    {
        if (currentShape is null)
        {
            status = "Nothing to export: run the project first";
            return;
        }
        immutable outDir = buildPath(project.root, "out");
        try mkdirRecurse(outDir);
        catch (Exception) {}
        immutable svg = format == 1;
        // SVG reports always go to out/<project>.svg, numbered when taken.
        auto chosen = svg
            ? uniqueFilePath(outDir, project.name, ".svg")
            : chooseSaveGlb(outDir, project.name);
        if (chosen is null) return;
        string err;
        if (svg)
        {
            // The report covers the whole directory of the open file: its
            // assembly (assembly.d, motion.d or main.d) gives every piece.
            // When the open file is not that assembly it is run on its own.
            ScriptHost source = host;
            string title = project.name;
            immutable dir = dirName(currentFile);
            if (host.animPartCount() < 2 && dir != ".")
            {
                foreach (cand; ["assembly.d", "motion.d", "main.d"])
                {
                    immutable rel = buildPath(dir, cand);
                    if (!exists(buildPath(projectRoot, rel))) continue;
                    status = "Exporting " ~ dir ~ " ...";
                    try
                    {
                        auto other = new ScriptHost(buildPath(workDir, "svg-export"),
                                                    root, projectRoot);
                        mkdirRecurse(buildPath(workDir, "svg-export"));
                        auto r = other.run(readText(buildPath(projectRoot, rel)));
                        if (r.ok() && other.animPartCount() > 0)
                        {
                            source = other;
                            title = baseName(dir);
                            break;
                        }
                    }
                    catch (Exception) {}
                }
            }
            else if (dir != ".")
                title = baseName(dir);
            err = exportSvg(source, currentShape, chosen, title);
        }
        else
        {
            GlbOptions glb;
            glb.wood = viewport.currentShaderMode == ShaderMode.wood;
            glb.steps = animSteps;
            glb.fps = animFps;
            err = exportGlb(host, currentShape, chosen, glb);
        }
        status = err.length ? "Export failed: " ~ err : "Exported " ~ chosen;
        if (err.length) { lastError = err; showError = true; }
        else if (svg)
        {
            try openProjectFile(relativePath(chosen, projectRoot), chosen);
            catch (Exception) {}
        }
        lastFrameTime = glfwGetTime();
    }
    g_exportAction = &exportAction;
    scope(exit) g_exportAction = null;
    dcad_set_export_callback(&dcad_export_menu_callback);

    bool agentWasBusy;

    // Debug aid: DCAD_DEBUG_OPEN="a.d,dir/b.d" opens those files 6 s apart, as
    // if clicked in the Explorer, so UI stalls can be reproduced hands-free.
    string[] scriptedOpens;
    {
        immutable spec = environment.get("DCAD_DEBUG_OPEN", "");
        if (spec.length) scriptedOpens = spec.split(",");
    }
    // --open: files opened in order once the previous one has finished running.
    string[] cliOpens = cli.open.dup;
    double nextCliOpen = glfwGetTime() + 0.5;
    double nextScriptedOpen = glfwGetTime() + 8.0;
    // --screenshot / --exit-after: scripted capture of the finished window.
    immutable programStart = glfwGetTime();
    double idleSince = -1;
    bool collisionStarted;
    int framesSinceIdle;

    // --- Main loop --------------------------------------------------------
    while (glfwWindowShouldClose(window) == 0)
    {
        pollRunResult();
        pollCollisionCheck();
        if (cli.exitAfter > 0 && glfwGetTime() - programStart > cli.exitAfter)
            glfwSetWindowShouldClose(window, 1);
        if (cliOpens.length && glfwGetTime() >= nextCliOpen && !jobs.busy)
        {
            immutable key = cliOpens[0];
            cliOpens = cliOpens[1 .. $];
            nextCliOpen = glfwGetTime() + 0.5;
            dlog("cli open: %s", key);
            try openProjectFile(key, buildPath(projectRoot, key));
            catch (Exception e)
                stderr.writeln("cannot open ", key, ": ", e.msg);
        }
        if (cli.collisions && !collisionStarted && cliOpens.length == 0
            && !jobs.busy && hasAnimation && glfwGetTime() >= nextCliOpen)
        {
            collisionStarted = true;
            startCollisionCheck();
        }
        if (cli.collisions && collisionStarted && !collisionRunning
            && collisionSel < 0 && collisionList.length)
        {
            foreach (i, c; collisionList)
                if (!c.atRest)
                {
                    collisionSel = cast(int) i;
                    animTime = c.t * cycleSeconds();
                    animPlaying = false;
                    break;
                }
        }
        if (scriptedOpens.length && glfwGetTime() >= nextScriptedOpen)
        {
            immutable key = scriptedOpens[0];
            scriptedOpens = scriptedOpens[1 .. $];
            nextScriptedOpen = glfwGetTime() + 6.0;
            dlog("scripted open: %s", key);
            openProjectFile(key, buildPath(projectRoot, key));
        }
        // X11 needs to drain events for the menu bar's own windows before
        // GLFW polls; other platforms make this a no-op.
        dcad_native_menu_poll();
        glfwPollEvents();
        debugHeartbeat();
        // Moving the window to a monitor with a different DPI changes the
        // framebuffer ratio; rebuild fonts and layout when that happens.
        refreshUiScale(window);
        // OpenCode-style global interrupt: Esc stops the running turn even if
        // the user has switched to the Code tab while the agent works.
        immutable interruptedThisFrame = agent.busy &&
            dcad_gui_key_chord_pressed(keyEscape) != 0;
        if (interruptedThisFrame) agent.stop();
        // CLI output is collected on a reader thread; move it to GUI-owned
        // state before any widget reads the transcript.
        agent.drain();
        if (agent.consumeEditorRefresh())
        {
            bool touchedActiveFile;
            foreach (file; agent.patchFiles())
                if (file == currentFile) touchedActiveFile = true;
            if (touchedActiveFile)
            {
                immutable path = buildPath(projectRoot, currentFile);
                if (exists(path))
                {
                    auto refreshed = readText(path);
                    dcad_textedit_set_text(editor, refreshed.toStringz);
                    lsp.changeDocument(currentFile, refreshed);
                }
            }
        }
        // When the agent finishes a turn that changed files, reload the open
        // file and restart the script (and its animation) from the start.
        // The open file is main.d unless the user switched to another one.
        {
            immutable gitNow = glfwGetTime();
            if (gitNow >= nextGitRefresh)
            {
                nextGitRefresh = gitNow + 2.0;
                gitWatch.request(projectRoot);
            }
            gitMap = gitWatch.current(projectRoot);
        }
        immutable agentBusyNow = agent.busy;
        if (agentWasBusy && !agentBusyNow && agent.hasPatch)
        {
            dlog("agent turn finished with staged changes; reloading %s", currentFile);
            nextGitRefresh = 0;
            // Relaunch the motion file of the directory the prompt was about
            // (the active file's folder): it shows the element taking itself
            // apart. Folders without one just reload the open file.
            immutable motionKey = dirName(currentFile) == "."
                ? "motion.d" : buildPath(dirName(currentFile), "motion.d");
            immutable motionPath = buildPath(projectRoot, motionKey);
            if (motionKey != currentFile && exists(motionPath))
            {
                dlog("agent turn done: relaunching %s", motionKey);
                openProjectFile(motionKey, motionPath);
                runAfterOpen = false;   // runWithLoading below does the run
            }
            else
            {
                immutable path = buildPath(projectRoot, currentFile);
                if (exists(path))
                {
                    auto refreshed = readText(path);
                    dcad_textedit_set_text(editor, refreshed.toStringz);
                    lsp.changeDocument(currentFile, refreshed);
                }
            }
            autoFixPending = true;
            startRun(false);
        }
        if (agentWasBusy && !agentBusyNow)
            dlog("agent idle (patch staged: %s)", agent.hasPatch);
        agentWasBusy = agentBusyNow;
        lsp.drain(lspSnapshot);
        immutable markerText = lspMarkerText(lspSnapshot.diagnostics,
                                             projectRoot, currentFile);
        dcad_textedit_set_error_markers(editor, markerText.toStringz);
        dcad_gui_new_frame();

        // Fixed layout rebuilt every frame: project tree / editor / preview.
        // Nothing can be dragged, resized or re-docked. The parts list is an
        // overlay inside the preview, not a fourth pane.
        float vw, vh;
        dcad_gui_get_viewport_size(&vw, &vh);
        // Fixed 3/5 - 2/5 split of the space left after the sidebar: nothing
        // can be dragged or resized, and the preview never gets squeezed out.
        immutable availableW = vw - sidebarWidth;
        // An SVG selected in the Explorer is shown alone, full width: the
        // code pane is hidden while the rendered preview is up.
        immutable svgFull = showSvg && svgTex !is null;
        immutable editorW = svgFull ? 0f : availableW * editorShareNow;
        // A small gap between the panes holds the draggable divider.
        immutable gapHalf = svgFull ? 0f : px(2);
        immutable viewportW = availableW - editorW;
        int hoveredPart = -1;
        bool uiCaptured;

        // Run trigger: global key chord, or the editor's Run button. This is
        // recomputed per frame; the Agent tab clears it before it can reach
        // the script host.
        bool doRun = dcad_gui_key_chord_pressed(modCtrl | keyEnter) != 0;
        suppressRun = false;
        if (dcad_gui_key_chord_pressed(modCtrl | keyS) != 0 && !svgFull
            && currentFile.length)
            saveCurrentFile();

        // ---------------- Project sidebar (always visible) ----------------
        dcad_gui_set_next_window_pos(0, 0, condAlways);
        dcad_gui_set_next_window_size(sidebarWidth, vh, condAlways);
        if (dcad_gui_begin("Project", viewportPaneFlags))
        {
            float sx, sy, sw, sh;
            dcad_gui_get_window_pos(&sx, &sy);
            dcad_gui_get_window_size(&sw, &sh);
            float cx, cy;
            dcad_gui_get_cursor_screen_pos(&cx, &cy);
            immutable treeH = (sy + sh - px(8)) - cy;
            if (dcad_gui_begin_child("##tree", 0,
                                     treeH > px(40) ? treeH : px(40),
                                     childFlagsNone))
            {
                int rootOpen = folderOpen[""] ? 1 : 0;
                immutable projectTitle = project.name.length
                    ? project.name : baseName(projectRoot);
                if (dcad_gui_tree_node_icon(
                        "##project-root", projectTitle.toStringz, &rootOpen,
                        iconTexture(rootOpen != 0 ? iconFolderOpen : iconFolder),
                        px(16), px(16)) != 0)
                {
                    drawFileTree(projectRoot, "");
                    dcad_gui_tree_pop();
                }
                if (auto dropped = dcad_gui_drop_target())
                {
                    pendingMoveFrom = fromStringz(dropped).idup;
                    pendingMoveToDir = "";
                    pendingMoveSet = true;
                }
                folderOpen[""] = rootOpen != 0;
                explorerDialogs();
                dcad_gui_tree_gap();
            }
            dcad_gui_end_child();
        }
        dcad_gui_end();

        // ---------------- Editor pane ----------------
        // Computed here so a click in the file tree updates the label on the
        // same frame. The built-in script gets a real name, never "untitled".
        auto displayName = currentFile.length
            ? baseName(currentFile) : "default.d";
        if (displayName.length > 20)
            displayName = displayName[0 .. 17] ~ "...";

        dcad_gui_set_next_window_pos(sidebarWidth, 0, condAlways);
        dcad_gui_set_next_window_size(editorW - gapHalf, vh, condAlways);
        if (!svgFull && dcad_gui_begin("Script", fixedPaneFlags))
        {
            // Two fixed views share this pane. Neither tab can be dragged,
            // reordered or closed, so the pane split itself stays fixed.
            immutable previousTab = currentTab;
            int activeTab = currentTab;
            if (dcad_gui_begin_tab_bar("##code-tabs", tabBarFlagsNone))
            {
                if (dcad_gui_begin_tab_item("Code", tabItemFlagsNoReorder))
                {
                    activeTab = 0;
                    dcad_gui_end_tab_item();
                }
                if (dcad_gui_begin_tab_item("Agent", tabItemFlagsNoReorder))
                {
                    activeTab = 1;
                    dcad_gui_end_tab_item();
                }
                dcad_gui_end_tab_bar();
            }
            currentTab = activeTab;
            // The Agent view is deliberately borderless and chrome-free; the
            // Code view keeps its separator before the script action row.
            dcad_gui_separator();

            float wx, wy, ww, wh;
            dcad_gui_get_window_pos(&wx, &wy);
            dcad_gui_get_window_size(&ww, &wh);

            if (activeTab == 0)
            {
                // Action row at the top of this pane; no menu-bar header.
                if (iconButton(iconPlay, "Run script (Cmd/Ctrl+Enter)") || doRun)
                    doRun = true;
                dcad_gui_same_line();
                if (iconButton(iconSave, "Save script"))
                    saveCurrentFile();
                dcad_gui_same_line();
                dcad_gui_align_text_to_frame_padding();
                dcad_gui_text_colored(displayName.toStringz,
                                      0.35f, 0.35f, 0.35f, 1);
                dcad_gui_separator();

                // Editor takes whatever is left after the status / error strip,
                // so the pane fits vertically. Scrolling stays enabled for
                // long files.
                float cursorX, cursorY;
                dcad_gui_get_cursor_screen_pos(&cursorX, &cursorY);
                immutable completionReserve =
                    lspSnapshot.completions.length ? px(118) : 0;
                immutable bottomReserve = (showError ? px(168) : px(64))
                                        + completionReserve;
                immutable available = (wy + wh - px(8)) - cursorY - bottomReserve;
                immutable editorH = available > px(80) ? available : px(80);
                dcad_textedit_render(editor, "##script", ww - px(24), editorH);

                if (dcad_textedit_text_changed(editor) != 0)
                    lsp.changeDocument(currentFile,
                        fromStringz(dcad_textedit_get_text(editor)).idup);

                // Language-server hover (mouse at rest over code) and
                // go-to-definition (Cmd/Ctrl-click).
                {
                    int hl, hi;
                    if (dcad_textedit_hover(editor, &hl, &hi) != 0
                        && dcad_gui_mouse_down(mouseLeft) == 0)
                    {
                        if (hl != hoverLastLine || hi != hoverLastIndex)
                        {
                            hoverLastLine = hl;
                            hoverLastIndex = hi;
                            hoverSince = MonoTime.currTime;
                            hoverAsked = false;
                        }
                        else if (!hoverAsked && (MonoTime.currTime - hoverSince)
                                 > dur!"msecs"(450))
                        {
                            hoverAsked = true;
                            lsp.requestHover(currentFile, hl, hi);
                        }
                        if (lspSnapshot.hoverLine == hl
                            && lspSnapshot.hoverCharacter == hi
                            && lspSnapshot.hoverText.length
                            && (MonoTime.currTime - hoverSince) > dur!"msecs"(450))
                        {
                            auto tip = lspSnapshot.hoverText;
                            if (tip.length > 700) tip = tip[0 .. 700] ~ "...";
                            dcad_gui_set_item_tooltip(tip.toStringz);
                        }
                    }
                    else
                        hoverLastLine = -1;

                    if (dcad_textedit_ctrl_clicked(editor) != 0)
                    {
                        int cl, ci;
                        if (dcad_textedit_hover(editor, &cl, &ci) != 0)
                        {
                            definitionSeenSeq = lspSnapshot.definitionSeq;
                            definitionPending = true;
                            lsp.requestDefinition(currentFile, cl, ci);
                            status = "Looking up definition...";
                        }
                    }
                    if (definitionPending
                        && lspSnapshot.definitionSeq != definitionSeenSeq)
                    {
                        definitionPending = false;
                        if (!lspSnapshot.definitions.length)
                            status = "No definition found";
                        else
                        {
                            auto target = lspSnapshot.definitions[0];
                            immutable here = absolutePath(
                                buildPath(projectRoot, currentFile));
                            immutable rel = relativePath(target.path,
                                                         absolutePath(projectRoot));
                            if (target.path == here)
                                dcad_textedit_goto(editor,
                                    cast(int) target.line,
                                    cast(int) target.character);
                            else if (!rel.startsWith("..") && exists(target.path))
                            {
                                openProjectFile(rel, target.path);
                                dcad_textedit_goto(editor, cast(int) target.line,
                                                   cast(int) target.character);
                            }
                            else
                                status = format("Definition is outside the project: %s:%d",
                                                target.path, target.line + 1);
                        }
                    }
                }
                if (dcad_gui_is_item_active() != 0 &&
                    dcad_gui_key_chord_pressed(modCtrl | keySpace) != 0)
                {
                    int line, column;
                    dcad_textedit_cursor(editor, &line, &column);
                    lsp.requestCompletion(currentFile, line, column);
                }

                dcad_gui_align_text_to_frame_padding();
                dcad_gui_text_colored(status.toStringz, 0.63f, 0.71f, 0.42f, 1);
                dcad_gui_same_line();
                dcad_gui_align_text_to_frame_padding();
                dcad_gui_text_colored(lspSnapshot.status.toStringz,
                                      0.40f, 0.40f, 0.40f, 1);

                if (showError && lastError.length)
                {
                    dcad_gui_text_colored("ERROR:".toStringz,
                                          0.67f, 0.27f, 0.26f, 1);
                    float errX, errY;
                    dcad_gui_get_cursor_screen_pos(&errX, &errY);
                    immutable errRoom = (wy + wh - px(8)) - errY;
                    if (dcad_gui_begin_child("##error", 0,
                                             errRoom > px(60) ? errRoom : px(60),
                                             childFlagsBorders))
                        dcad_gui_text_selectable("##error-text",
                            lastError.toStringz, 0.25f, 0.25f, 0.25f, 1);
                    dcad_gui_end_child();
                }

                if (lspSnapshot.completions.length)
                {
                    dcad_gui_text_colored("D completions".toStringz,
                                          0.45f, 0.45f, 0.45f, 1);
                    float listX, listY;
                    dcad_gui_get_cursor_screen_pos(&listX, &listY);
                    immutable listRoom = (wy + wh - px(8)) - listY;
                    if (dcad_gui_begin_child("##completions", 0,
                            listRoom > px(72) ? listRoom : px(72),
                            childFlagsBorders))
                    {
                        foreach (completion; lspSnapshot.completions[0 .. $])
                        {
                            auto label = completion.detail.length
                                ? completion.label ~ "  " ~ completion.detail
                                : completion.label;
                            if (dcad_gui_selectable(label.toStringz, 0) != 0)
                                dcad_textedit_insert_text(editor,
                                    completion.insertText.toStringz);
                        }
                    }
                    dcad_gui_end_child();
                }
            }
            else
            {
                // Cmd/Ctrl+Enter belongs to the chat input here; script Run
                // stays on the Code tab. The Agent pane has no buttons or
                // borders: Enter sends, Esc interrupts, and /commands exposes
                // every other action.
                suppressRun = true;

                // Same Play and Save buttons as the Code tab, so a turn can be
                // followed by a run without switching tabs. (Cmd/Ctrl+Enter
                // stays with the chat input; the button runs explicitly.)
                if (iconButton(iconPlay, "Run script"))
                    playFromAgentTab = true;
                dcad_gui_same_line();
                if (iconButton(iconSave, "Save script"))
                    saveCurrentFile();
                dcad_gui_same_line();
                dcad_gui_align_text_to_frame_padding();
                dcad_gui_text_colored(displayName.toStringz,
                                      0.35f, 0.35f, 0.35f, 1);
                dcad_gui_separator();

                // Ctrl/Cmd+O mirrors Claude Code: the transcript is compressed
                // to one sentence per action by default, and this reveals the
                // exact tool input and output for the current turn.
                if (agentModelPicker < 0 &&
                    dcad_gui_key_chord_pressed(modCtrl | keyO) != 0)
                {
                    showAgentActivity = !showAgentActivity;
                    agentScrollPending = true;
                }

                if ((activeTab == 1 && previousTab != 1) || interruptedThisFrame)
                {
                    agentPromptFocus = true;
                    agentPromptHistory.setEntries(agent.promptHistory());
                    agentScrollPending = true;
                }

                // Context size: what every request carries. Turns amber and
                // red as it grows; /compact shrinks it.
                {
                    immutable info = agent.contextInfo();
                    immutable big = info.tokens >= 80_000;
                    immutable mid = info.tokens >= 40_000;
                    dcad_gui_align_text_to_frame_padding();
                    dcad_gui_text_colored(
                        ("Context ~" ~ formatTokens(info.tokens) ~ " tokens, "
                         ~ info.messages.to!string ~ " msgs"
                         ~ (mid ? "  -  /compact to shrink" : "")).toStringz,
                        big ? 0.80f : mid ? 0.75f : 0.40f,
                        big ? 0.25f : mid ? 0.55f : 0.40f,
                        big ? 0.20f : mid ? 0.15f : 0.40f, 1);
                }

                // Find in transcript: Ctrl+F (Cmd+F on macOS). Enter goes to
                // the next (newer) hit, Shift+Enter to the previous, Esc closes.
                if (dcad_gui_key_chord_pressed(modCtrl | keyF) != 0)
                {
                    agentSearchOpen = true;
                    agentSearchFocus = true;
                }
                if (agentSearchOpen)
                {
                    dcad_gui_align_text_to_frame_padding();
                    dcad_gui_text("Find:");
                    dcad_gui_same_line();
                    if (agentSearchFocus)
                    {
                        dcad_gui_set_keyboard_focus_here();
                        agentSearchFocus = false;
                    }
                    immutable entered = dcad_gui_input_text_enter(
                        "##agent-search", agentSearchBuf.ptr,
                        cast(int) agentSearchBuf.length, px(240)) != 0;
                    immutable typed = fromStringz(agentSearchBuf.ptr).idup;
                    if (typed != agentSearchQuery)
                    {
                        agentSearchQuery = typed;
                        agentSearchRefresh(true);
                    }
                    else if (agent.revision != agentSearchSeenRevision)
                        agentSearchRefresh(false);

                    immutable hitCount = cast(int) agentSearchHits.length;
                    void step(int delta)
                    {
                        if (hitCount == 0) return;
                        agentSearchCur = (agentSearchCur + delta + hitCount)
                                         % hitCount;
                        agentSearchGoto();
                    }
                    if (entered)
                    {
                        step(dcad_gui_key_chord_pressed(modShift | keyEnter) != 0
                             ? -1 : 1);
                        agentSearchFocus = true;
                    }
                    dcad_gui_same_line();
                    immutable label = agentSearchQuery.length == 0 ? ""
                        : hitCount == 0 ? "no match"
                        : (agentSearchCur + 1).to!string ~ "/" ~ hitCount.to!string;
                    dcad_gui_align_text_to_frame_padding();
                    dcad_gui_text_colored(label.toStringz, 0.40f, 0.40f, 0.40f, 1);
                    dcad_gui_same_line();
                    if (dcad_gui_button("prev##agent-search-prev")) step(-1);
                    dcad_gui_same_line();
                    if (dcad_gui_button("next##agent-search-next")) step(1);
                    dcad_gui_same_line();
                    if (dcad_gui_button("close##agent-search-close") ||
                        dcad_gui_is_key_pressed(keyEscape) != 0)
                    {
                        agentSearchOpen = false;
                        agentSearchHits = null;
                        agentSearchHitSet = null;
                        agentSearchCur = -1;
                        agentSearchQuery = null;
                        agentSearchBuf[] = '\0';
                        agentPromptFocus = true;
                    }
                }

                // Activity strip: a compact count of what the current turn has
                // done plus one sentence for the newest action. It sits above
                // the transcript so the work stays visible while the log
                // scrolls. Ctrl/Cmd+O (or Details) expands the exact calls and
                // output, matching Claude Code's transcript toggle.
                if (agent.activity.length)
                {
                    dcad_gui_align_text_to_frame_padding();
                    auto summary = agent.activitySummary();
                    if (agent.busy) summary = "working - " ~ summary;
                    dcad_gui_text_colored(("Activity: " ~ summary).toStringz,
                                          0.40f, 0.40f, 0.40f, 1);
                    dcad_gui_same_line();
                    if (dcad_gui_button(
                            (showAgentActivity
                                ? "Hide details (ctrl+o)"
                                : "Details (ctrl+o)").toStringz) != 0)
                    {
                        showAgentActivity = !showAgentActivity;
                        agentScrollPending = true;
                    }

                    // Collapsed: only the newest action, as a plain sentence.
                    // Expanded: every call from this turn with its output tail.
                    immutable total = agent.activity.length;
                    immutable count = showAgentActivity ? total : 1;
                    immutable first = total - count;

                    size_t lineCount = count;
                    if (showAgentActivity)
                        foreach (entry; agent.activity[first .. $])
                            lineCount += entry.tail.length
                                ? entry.tail.splitLines.length : 0;

                    float actX, actY;
                    dcad_gui_get_cursor_screen_pos(&actX, &actY);
                    immutable actRoom = (wy + wh - px(8)) - actY - px(160);
                    immutable wanted = px(18) * cast(float) lineCount + px(10);
                    immutable actH = actRoom > px(60)
                        ? (wanted < actRoom
                            ? (wanted < px(280) ? wanted : px(280))
                            : actRoom)
                        : px(60);
                    if (dcad_gui_begin_child("##agent-activity", 0, actH,
                                             childFlagsBorders))
                    {
                        foreach (entry; agent.activity[first .. $])
                        {
                            auto sentence = agentToolSentence(
                                entry.tool, entry.summary, entry.status);
                            if (agent.busy && entry.status == "running")
                                sentence = "> " ~ sentence;
                            else
                                sentence = "  " ~ sentence;
                            if (showAgentActivity)
                                sentence ~= "  [" ~ entry.status ~ "]";

                            float r = 0.42f, g = 0.42f, b = 0.42f;
                            if (entry.status == "done")
                            {
                                r = 0.34f; g = 0.55f; b = 0.38f;
                            }
                            else if (entry.status == "failed")
                            {
                                r = 0.72f; g = 0.32f; b = 0.30f;
                            }
                            else if (entry.status == "running")
                            {
                                r = 0.76f; g = 0.62f; b = 0.28f;
                            }
                            dcad_gui_text_colored(sentence.toStringz, r, g, b, 1);
                            if (showAgentActivity && entry.tail.length)
                                foreach (line; entry.tail.splitLines)
                                    dcad_gui_text_colored(
                                        ("  | " ~ line).toStringz,
                                        0.36f, 0.36f, 0.36f, 1);
                        }
                        // Follow the newest output while a turn is running.
                        if (agent.busy &&
                            agent.activityRevision != agentActivityRevision)
                        {
                            dcad_gui_set_scroll_here_y(1.0f);
                            agentActivityRevision = agent.activityRevision;
                        }
                    }
                    dcad_gui_end_child();
                }

                float cursorX, cursorY;
                dcad_gui_get_cursor_screen_pos(&cursorX, &cursorY);
                // One config read per frame drives the picker marker and hint.
                auto agentCred = agent.credential();
                immutable agentModelID = agentCred.model;
                immutable logReserve = agentModelPicker >= 0 ? px(240) : px(104);
                immutable logRoom = (wy + wh - px(8)) - cursorY - logReserve;
                if (dcad_gui_begin_child("##agent-log", 0,
                                         logRoom > px(80) ? logRoom : px(80),
                                         childFlagsNone))
                {
                    // The newest reasoning part is the one that can still be
                    // streaming. Its full text stays hidden; the live block
                    // shows opencode's spinner, shimmering heading and a short
                    // tail of the most recent lines.
                    bool searchScrolled;
                    size_t liveReasoning = size_t.max;
                    foreach (index, msg; agent.messages)
                        if (msg.reasoning || msg.key.indexOf("reasoning:") >= 0)
                            liveReasoning = index;

                    // One transcript step: a light-grey sentence with its
                    // `details` toggle and a small Ctrl+O hint right-aligned on
                    // the same line. Opening the step shows exactly what it did
                    // (tool input/output, or the full thought), folded when long.
                    void drawStep(size_t key, string sentence, string details,
                                  float r, float g, float b)
                    {
                        immutable hasDetails = details.strip.length > 0;
                        immutable open = hasDetails &&
                            (key in agentOpenSteps) !is null;
                        string text = "  " ~ sentence ~ "\n";
                        size_t hidden = 0;
                        bool fold = false;
                        if (open)
                        {
                            auto lines = details.stripRight.splitLines;
                            if (lines.length > agentFoldLines + 2)
                            {
                                fold = true;
                                if (key !in agentExpandedMsgs)
                                {
                                    hidden = lines.length - agentFoldLines;
                                    lines = lines[0 .. agentFoldLines];
                                }
                            }
                            text ~= lines.join("\n") ~ "\n";
                        }

                        float stepX, stepY;
                        dcad_gui_get_cursor_screen_pos(&stepX, &stepY);
                        dcad_gui_text_selectable(
                            format("##agent-step-%d", key).toStringz,
                            text.toStringz, r, g, b, 1);
                        if (hasDetails &&
                            dcad_gui_step_actions(
                                format("##agent-step-act-%d", key).toStringz,
                                stepY, open ? "- hide details" : "+ details",
                                "(ctrl+o to expand)") != 0)
                        {
                            if (open) agentOpenSteps.remove(key);
                            else agentOpenSteps[key] = true;
                        }
                        if (fold)
                        {
                            auto toggle = hidden > 0
                                ? format("  + %d more lines (click to expand)##agent-step-fold-%d",
                                         hidden, key)
                                : format("  - collapse##agent-step-fold-%d", key);
                            // A Selectable reports the click on mouse release, so
                            // testing "pressed this frame" as well never fired.
                            if (dcad_gui_selectable(toggle.toStringz, 0) != 0)
                            {
                                if (hidden > 0) agentExpandedMsgs[key] = true;
                                else agentExpandedMsgs.remove(key);
                            }
                            dcad_gui_spacing();
                        }
                    }

                    foreach (index, msg; agent.messages)
                    {
                        string prefix;
                        float r, g, b;
                        final switch (msg.role)
                        {
                            case AgentRole.user:
                                prefix = "> ";
                                r = 0.49f; g = 0.69f; b = 0.76f;
                                break;
                            case AgentRole.assistant:
                                prefix = "";
                                r = 0.22f; g = 0.22f; b = 0.22f;
                                break;
                            case AgentRole.tool:
                                prefix = "";
                                r = 0.40f; g = 0.40f; b = 0.40f;
                                break;
                            case AgentRole.error:
                                prefix = "Error: ";
                                r = 0.67f; g = 0.27f; b = 0.26f;
                                break;
                            case AgentRole.status:
                                prefix = "";
                                r = 0.56f; g = 0.56f; b = 0.56f;
                                break;
                        }

                        immutable isReasoning = msg.reasoning ||
                            msg.key.indexOf("reasoning:") >= 0;

                        // Search hits: amber text, the current one orange.
                        if (agentSearchOpen && index in agentSearchHitSet)
                        {
                            immutable current = agentSearchCur >= 0 &&
                                agentSearchHits[agentSearchCur] == index;
                            r = current ? 0.90f : 0.72f;
                            g = current ? 0.40f : 0.52f;
                            b = current ? 0.00f : 0.08f;
                        }
                        if (cast(long) index == agentSearchJump)
                        {
                            // Scrolls to the item drawn just before this one.
                            dcad_gui_set_scroll_here_y(0.15f);
                            agentSearchJump = -1;
                            searchScrolled = true;
                        }
                        immutable liveNow = isReasoning && agent.busy &&
                            index == liveReasoning &&
                            index + 1 == agent.messages.length;

                        // Reasoning is a series of steps, one per heading
                        // (`Thought: FRONT VIEW`, `Thought: PLAN VIEW`, ...).
                        // Finished sections stay in the transcript and open in
                        // place; only the newest section of a streaming thought
                        // is the animated `Thinking` block with its short tail.
                        if (isReasoning && !showAgentActivity)
                        {
                            auto sections = reasoningSections(msg.text);
                            immutable steps = liveNow && sections.length
                                ? sections.length - 1 : sections.length;
                            foreach (k; 0 .. steps)
                                drawStep(index * 1024 + (k < 1023 ? k : 1023),
                                    sections[k].title.length
                                        ? "Thought: " ~ sections[k].title
                                        : "Thought",
                                    sections[k].body, 0.50f, 0.50f, 0.50f);
                            if (!liveNow) continue;

                            immutable now = cast(float) glfwGetTime();
                            auto title = reasoningHeading(msg.text);
                            auto label = title.length
                                ? "Thinking: " ~ title : "Thinking";
                            // A spinner with a fading trail plus a gray label
                            // that a near-black highlight sweeps across, so it
                            // reads as black text with opencode's motion.
                            dcad_gui_thinking_heading(label.toStringz,
                                                      0.46f, 0.46f, 0.46f,
                                                      0.02f, 1, now);

                            auto tail = reasoningTail(msg.text);
                            if (tail.length)
                            {
                                string tailText;
                                foreach (line; tail)
                                    tailText ~= line ~ "\n";
                                dcad_gui_text_wrapped_colored(
                                    tailText.toStringz,
                                    0.62f, 0.62f, 0.62f, 1);
                            }
                            dcad_gui_spacing();
                            continue;
                        }
                        if (isReasoning)
                        {
                            r = 0.50f; g = 0.50f; b = 0.50f;
                        }

                        // Tool calls are compressed to one sentence by
                        // default, like Claude Code's collapsed transcript. Each
                        // opens in place; Ctrl/Cmd+O (or Details) opens them all.
                        if (msg.role == AgentRole.tool && !showAgentActivity)
                        {
                            auto sentence = msg.text.length
                                ? msg.text : "Tool call";
                            immutable newline = sentence.indexOf('\n');
                            if (newline >= 0) sentence = sentence[0 .. newline];
                            string details;
                            if (msg.detail.length)
                                details ~= "  input: " ~ msg.detail ~ "\n";
                            if (msg.output.length)
                                details ~= "  output:\n" ~ msg.output ~ "\n";
                            drawStep(index * 1024, sentence, details, r, g, b);
                            continue;
                        }

                        string line;
                        if (isReasoning)
                            line = "  Thinking:\n" ~ msg.text ~ "\n\n";
                        else if (msg.role == AgentRole.tool)
                        {
                            auto sentence = msg.text.length
                                ? msg.text : "Tool call";
                            line = "  " ~ sentence ~ "\n";
                            if (msg.detail.length)
                                line ~= "  input: " ~ msg.detail ~ "\n";
                            if (msg.output.length)
                                line ~= "  output:\n" ~ msg.output ~ "\n";
                            if (!msg.detail.length && !msg.output.length)
                                line ~= "  (no detail recorded)\n";
                        }
                        else
                            line = prefix ~ msg.text ~ "\n\n";

                        // Long bodies are one step among many: keep the first
                        // lines visible and fold the rest behind a clickable
                        // row so important steps stay findable.
                        size_t hiddenLines = 0;
                        bool canFold = false;
                        if (msg.role != AgentRole.user && !isReasoning)
                        {
                            auto allLines = line.splitLines;
                            if (allLines.length > agentFoldLines + 2)
                            {
                                canFold = true;
                                if (index !in agentExpandedMsgs)
                                {
                                    hiddenLines = allLines.length - agentFoldLines;
                                    line = allLines[0 .. agentFoldLines].join("\n")
                                         ~ "\n";
                                }
                            }
                        }

                        // Read-only inputs give each message drag-selection,
                        // Ctrl/Cmd+C and word wrap while keeping its role colour.
                        dcad_gui_text_selectable(
                            format("##agent-msg-%d", cast(int) index).toStringz,
                            line.toStringz, r, g, b, 1);

                        if (canFold)
                        {
                            immutable folded = hiddenLines > 0;
                            auto toggle = folded
                                ? format("  + %d more lines (click to expand)##fold-%d",
                                         hiddenLines, cast(int) index)
                                : format("  - collapse##fold-%d", cast(int) index);
                            // A Selectable reports the click on mouse release, so
                            // testing "pressed this frame" as well never fired.
                            if (dcad_gui_selectable(toggle.toStringz, 0) != 0)
                            {
                                if (folded) agentExpandedMsgs[index] = true;
                                else agentExpandedMsgs.remove(index);
                            }
                            dcad_gui_spacing();
                        }
                    }
                    if (!searchScrolled &&
                        (agent.revision != agentRevision || agentScrollPending))
                    {
                        dcad_gui_set_scroll_here_y(1.0f);
                        agentRevision = agent.revision;
                        agentScrollPending = false;
                    }
                }
                dcad_gui_end_child();

                if (showAgentDiff && agent.hasPatch)
                {
                    dcad_gui_spacing();
                    if (dcad_gui_begin_child("##agent-diff", 0, px(96),
                                             childFlagsNone))
                        dcad_gui_text_selectable("##agent-diff-text",
                            agent.patchDiff().toStringz, 0.25f, 0.25f, 0.25f, 1);
                    dcad_gui_end_child();
                }

                dcad_gui_spacing();
                if (agentModelPicker >= 0)
                {
                    // Keyboard picker for /models: Up/Down move the highlight,
                    // Enter applies, Esc cancels. The prompt input is hidden so
                    // its history callback cannot swallow the arrow keys.
                    immutable rows = cast(int) freeAgentModels.length;
                    if (agentModelPicker >= rows) agentModelPicker = rows - 1;

                    dcad_gui_align_text_to_frame_padding();
                    dcad_gui_text_colored("Free models - Up/Down select, Enter apply, Esc cancel"
                                          .toStringz, 0.40f, 0.40f, 0.40f, 1);

                    immutable activeModel = freeAgentModelIndex(agentModelID);
                    float pickX, pickY;
                    dcad_gui_get_cursor_screen_pos(&pickX, &pickY);
                    immutable pickRoom = (wy + wh - px(8)) - pickY - px(40);
                    if (dcad_gui_begin_child("##agent-models", 0,
                            pickRoom > px(120) ? pickRoom : px(120),
                            childFlagsNone))
                    {
                        foreach (index, model; freeAgentModels)
                        {
                            auto label = (cast(int) index == activeModel
                                          ? "* " : "  ") ~ model.id
                                       ~ " - " ~ model.name;
                            if (dcad_gui_selectable(label.toStringz,
                                    cast(int) index == agentModelPicker ? 1 : 0) != 0 &&
                                dcad_gui_mouse_clicked(mouseLeft) != 0)
                            {
                                agentModelPicker = cast(int) index;
                                agentModelPickerApply = true;
                            }
                        }
                    }
                    dcad_gui_end_child();

                    if (dcad_gui_is_key_pressed(keyUpArrow) != 0)
                        agentModelPicker = agentModelPickerMove(agentModelPicker, -1, rows);
                    if (dcad_gui_is_key_pressed(keyDownArrow) != 0)
                        agentModelPicker = agentModelPickerMove(agentModelPicker, 1, rows);
                    if (dcad_gui_is_key_pressed(keyEnter) != 0)
                        agentModelPickerApply = true;
                    if (dcad_gui_is_key_pressed(keyEscape) != 0)
                    {
                        agentModelPicker = -1;
                        agentPromptFocus = true;
                    }
                    if (agentModelPickerApply && agentModelPicker >= 0)
                    {
                        setAgentModel(freeAgentModels[agentModelPicker].id);
                        agentModelPicker = -1;
                        agentModelPickerApply = false;
                        agentPromptFocus = true;
                    }
                }
                else
                {
                    if (agentPromptFocus)
                    {
                        dcad_gui_set_keyboard_focus_here();
                        agentPromptFocus = false;
                    }
                    bool submit = dcad_gui_input_text_multiline_plain_history(
                        "##agent-prompt", agentPrompt.ptr,
                        cast(int) agentPrompt.length, ww - px(24), px(64),
                        inputTextFlagsEnterReturnsTrue |
                        inputTextFlagsCtrlEnterForNewLine |
                        inputTextFlagsNoHorizontalScroll |
                        inputTextFlagsWordWrap,
                        &dcad_agent_prompt_history,
                        &g_agentPromptHistoryContext) != 0;

                    // A vertical bar down the input's left edge: what is
                    // typed here is the user's, everything above is the model's.
                    {
                        float px0, py0, px1, py1;
                        dcad_gui_get_item_rect(&px0, &py0, &px1, &py1);
                        dcad_gui_overlay_line(px0 - px(4), py0, px0 - px(4), py1,
                                              0.514f, 0.703f, 0.774f, 1, px(3));
                    }

                    if (dcad_gui_is_item_active() != 0 &&
                        dcad_gui_key_chord_pressed(keyEnter) != 0)
                        submit = true;

                    if (submit)
                    {
                        agentPromptFocus = true;
                        auto text = fromStringz(agentPrompt.ptr).idup;
                        immutable command = parseAgentCommand(text);
                        if (command.valid)
                        {
                            agentPrompt[] = '\0';
                            runAgentCommand(text);
                        }
                        else if (!agent.busy && text.strip.length &&
                                 agent.send(text, currentFile))
                        {
                            agentPrompt[] = '\0';
                            autoFixAttempts = 0;
                            agentPromptHistory.setEntries(agent.promptHistory());
                            status = "Prompt sent to " ~
                                     agentModelName(agentModelID);
                        }
                    }
                }

                dcad_gui_spacing();
                dcad_gui_align_text_to_frame_padding();
                auto hint = agentModelPicker >= 0
                    ? "Up/Down select - Enter apply - Esc cancel"
                    : (agent.busy
                        ? "Esc interrupts - /commands - " ~
                          agentModelName(agentModelID) ~
                          (agentCred.usesOAuth ? " - console" : " - public")
                        : "Enter sends - Esc interrupts - /commands - " ~
                          agentModelName(agentModelID) ~
                          (agentCred.usesOAuth ? " - console" : " - public"));
                dcad_gui_text_colored(hint.toStringz, 0.40f, 0.40f, 0.40f, 1);
            }
        }
        if (!svgFull) dcad_gui_end();

        // Run after the editor frame so text is up to date.
        if ((doRun && !suppressRun) || playFromAgentTab || runAfterSave)
        {
            runAfterSave = false;
            runAfterOpen = false;
            runDueAt = -1;
            playFromAgentTab = false;
            startRun(false);
        }
        else if (runAfterOpen)
        {
            // Debounced: clicking through several files only runs the last.
            runAfterOpen = false;
            runDueAt = glfwGetTime() + 0.2;
        }
        if (runDueAt > 0 && glfwGetTime() >= runDueAt)
        {
            runDueAt = -1;
            startRun(true);
        }

        // ---------------- Viewport pane ----------------
        dcad_gui_set_next_window_pos(sidebarWidth + editorW + gapHalf, 0, condAlways);
        dcad_gui_set_next_window_size(viewportW - gapHalf, vh, condAlways);
        immutable svgMode = showSvg && svgTex !is null;
        if (svgMode)
        {
            if (dcad_gui_begin("3D Viewport", viewportPaneFlags))
                svgPane();
        }
        else if (dcad_gui_begin("3D Viewport", viewportPaneFlags))
        {
            float x, y, w, h;
            dcad_gui_get_window_pos(&x, &y);
            dcad_gui_get_window_size(&w, &h);

            // History: back and forward through the files shown here.
            dcad_gui_begin_disabled(navBack.length == 0 ? 1 : 0);
            if (dcad_gui_button("<##navback") != 0) navigateHistory(true);
            dcad_gui_end_disabled();
            dcad_gui_set_item_tooltip(navBack.length
                ? ("Back to " ~ navBack[$ - 1]).toStringz : "Back".toStringz);
            dcad_gui_same_line();
            dcad_gui_begin_disabled(navForward.length == 0 ? 1 : 0);
            if (dcad_gui_button(">##navforward") != 0) navigateHistory(false);
            dcad_gui_end_disabled();
            dcad_gui_set_item_tooltip(navForward.length
                ? ("Forward to " ~ navForward[$ - 1]).toStringz
                : "Forward".toStringz);
            dcad_gui_same_line();

            // Row 1: standard views, with Fit and a full camera reset.
            if (iconButton(iconFit, "Fit all")) viewport.fitAll();
            dcad_gui_same_line();
            if (iconButton(iconCube, "Isometric view")) viewport.viewIso();
            dcad_gui_same_line();
            if (iconButton(iconUp, "Top view")) viewport.viewTop();
            dcad_gui_same_line();
            if (iconButton(iconDown, "Bottom view")) viewport.viewBottom();
            dcad_gui_same_line();
            if (iconButton(iconFront, "Front view")) viewport.viewFront();
            dcad_gui_same_line();
            if (iconButton(iconBack, "Back view")) viewport.viewBack();
            dcad_gui_same_line();
            if (iconButton(iconRight, "Right view")) viewport.viewRight();
            dcad_gui_same_line();
            if (iconButton(iconLeft, "Left view")) viewport.viewLeft();
            dcad_gui_same_line();
            if (iconButton(iconRefresh, "Reset camera")) viewport.resetCamera();

            // Row 2: display toggles and OCCT mesh density.
            if (toggleIconButton(iconCrosshair, "Axes", viewport.axesEnabled()))
                viewport.setAxes(!viewport.axesEnabled());
            dcad_gui_same_line();
            if (toggleIconButton(iconGrid, "Grid", viewport.gridEnabled()))
                viewport.setGrid(!viewport.gridEnabled());
            dcad_gui_same_line();
            if (toggleIconButton(iconWire, "Wireframe",
                                 viewport.wireframeEnabled()))
                viewport.setWireframe(!viewport.wireframeEnabled());
            dcad_gui_same_line();
            if (toggleIconButton(iconSquare, "Orthographic projection",
                                 viewport.orthographicEnabled()))
                viewport.setOrthographic(!viewport.orthographicEnabled());
            dcad_gui_same_line();
            if (toggleIconButton(iconDims,
                    "Detail quotes: every element's size and the gaps between elements (mm)",
                    showDims))
                showDims = !showDims;
            dcad_gui_same_line();
            dcad_gui_set_next_item_width(px(110));
            if (dcad_gui_slider_float("Deflection", &deflection, 0.05f, 5.0f) != 0 &&
                currentShape !is null)
            {
                int tris;
                if (hasAnimation)
                {
                    const(void)*[] ptrs;
                    foreach (i; 0 .. host.animPartCount())
                    {
                        auto p = host.animPartShape(i);
                        if (p !is null) ptrs ~= p;
                    }
                    tris = viewport.setParts(ptrs, deflection);
                }
                else
                    tris = viewport.setShape(
                        cast(const(void)*)&currentShape.native(), deflection);
                status = "Remeshed - " ~ tris.to!string ~ " triangles";
            }

            // Row 3: OpenSCAD-style animation panel for opt-in scripts.
            if (hasAnimation)
            {
                if (toggleIconButton(animPlaying ? iconPause : iconPlay,
                                     "Play/Pause animation", animPlaying))
                    animPlaying = !animPlaying;
                dcad_gui_same_line();
                if (iconButton(iconRestart, "Restart animation"))
                {
                    animTime = 0;
                    animPlaying = true;
                }
                dcad_gui_same_line();
                dcad_gui_set_next_item_width(px(50));
                if (dcad_gui_input_float("FPS", &animFps, 1) != 0 && animFps < 1)
                    animFps = 1;
                dcad_gui_same_line();
                dcad_gui_set_next_item_width(px(55));
                if (dcad_gui_input_int("Steps", &animSteps, 1) != 0 &&
                    animSteps < 1)
                    animSteps = 1;
                dcad_gui_same_line();
                if (dcad_gui_button(collisionRunning ? "Checking...##coll"
                                                      : "Check collisions##coll") != 0)
                    startCollisionCheck();
                dcad_gui_set_item_tooltip(
                    "Run the collision calculator on this motion (the saved file)");

                // Result list: click a pair to jump to the moment it starts.
                if (collisionShow && collisionFile == currentFile
                    && collisionMessage.length)
                {
                    dcad_gui_text_colored(collisionMessage.toStringz,
                        collisionList.length ? 0.75f : 0.30f,
                        collisionList.length ? 0.15f : 0.55f,
                        collisionList.length ? 0.15f : 0.30f, 1);
                    if (collisionList.length)
                    {
                        dcad_gui_begin_child("##collisions", 0,
                            px(22.0f * (collisionList.length < 5 ? collisionList.length : 5) + 8),
                            childFlagsBorders);
                        foreach (i, c; collisionList)
                        {
                            auto label = format("%s%s  x  %s   from %d%% to %d%%   %.0f mm3##coll%d",
                                c.atRest ? "[closed pose] " : "", c.aName, c.bName,
                                cast(int)(c.t * 100 + 0.5), cast(int)(c.endT * 100 + 0.5),
                                c.volume, cast(int) i);
                            if (dcad_gui_selectable(label.toStringz,
                                    collisionSel == cast(int) i ? 1 : 0) != 0)
                            {
                                collisionSel = cast(int) i;
                                animTime = c.t * cycleSeconds();
                                animPlaying = false;
                            }
                        }
                        dcad_gui_end_child();
                    }
                }

                // Timeline: a bar that fills the full pane width. Its fill
                // grows with time (no moving cursor); click/drag to scrub.
                immutable cycle = cycleSeconds();
                dcad_gui_progress_bar(cast(float)(animTime / cycle),
                    dcad_gui_content_region_avail_x(), px(20),
                    format("  %.2f / %.2f s  ", animTime, cycle).toStringz);
                float barX0, barY0, barX1, barY1;
                dcad_gui_get_item_rect(&barX0, &barY0, &barX1, &barY1);
                float mx, my;
                dcad_gui_get_mouse_pos(&mx, &my);
                if (mx >= barX0 && mx <= barX1 && my >= barY0 && my <= barY1)
                {
                    uiCaptured = true;
                    if (dcad_gui_mouse_down(mouseLeft) && barX1 > barX0)
                        animTime = (mx - barX0) / (barX1 - barX0) * cycle;
                }
            }
            dcad_gui_separator();

            // The canvas takes exactly the space left in the pane.
            float cursorX, cursorY;
            dcad_gui_get_cursor_screen_pos(&cursorX, &cursorY);
            immutable imgW = w - px(16) > px(16) ? w - px(16) : px(16);
            immutable remaining = (y + h - px(8)) - cursorY;
            immutable imgH = remaining > px(80) ? remaining : px(80);

            // Camera interaction: left drag orbit, right/middle drag pan, wheel zoom.
            if (dcad_gui_is_window_hovered() && !uiCaptured)
            {
                float dx, dy;
                dcad_gui_get_io_mouse_delta(&dx, &dy);
                if (dcad_gui_mouse_down(mouseLeft))
                    viewport.orbit(dx, dy);
                else if (dcad_gui_mouse_down(mouseMiddle) ||
                         dcad_gui_mouse_down(mouseRight))
                    viewport.pan(dx, dy);

                const wheel = dcad_gui_get_mouse_wheel_y();
                if (wheel != 0)
                    viewport.zoom(wheel);
            }

            // Advance the animation. Only a translation uniform is uploaded;
            // the OCCT meshes stay static for the whole playback.
            immutable now = glfwGetTime();
            if (hasAnimation && !jobs.busy)
            {
                immutable cycle = cycleSeconds();
                // Resting the mouse on a piece freezes the animation so it can
                // be read; it carries on when the mouse leaves.
                if (animPlaying && hoverDimPart < 0)
                    animTime += now - lastFrameTime;
                while (animTime >= cycle)
                    animTime -= cycle;
                poseOffsets = host.animPose(animTime / cycle,
                                            host.animPartCount());
                viewport.setOffsets(poseOffsets);
            }
            lastFrameTime = now;

            // Render the FBO at the panel's pixel size, then display it.
            immutable pw = cast(int)(imgW * 2);
            immutable ph = cast(int)(imgH * 2);
            {
                float pmx, pmy;
                dcad_gui_get_mouse_pos(&pmx, &pmy);
                immutable u = (pmx - cursorX) / imgW;
                immutable v = (pmy - cursorY) / imgH;
                if (dimElements.length && dcad_gui_is_window_hovered() && !uiCaptured
                    && u >= 0 && u <= 1 && v >= 0 && v <= 1
                    && !dcad_gui_mouse_down(mouseLeft)
                    && !dcad_gui_mouse_down(mouseMiddle)
                    && !dcad_gui_mouse_down(mouseRight))
                    viewport.requestPick(u, v);
            }
            // Debug aid: DCAD_DEBUG_PICK=u,v probes the pick at a canvas point.
            immutable probe = environment.get("DCAD_DEBUG_PICK", "");
            if (probe.length && dimElements.length)
            {
                auto uv = probe.split(",");
                if (uv.length == 2)
                    viewport.requestPick(uv[0].to!float, uv[1].to!float);
            }
            // A click (press and release in place, no orbit drag) on the
            // highlighted piece opens the file that builds it, which shows it
            // alone in the preview.
            if (dcad_gui_mouse_clicked(mouseLeft) != 0 && hoverDimPart >= 0
                && dcad_gui_is_window_hovered() && !uiCaptured)
            {
                partPressed = true;
                partPressIndex = hoverDimPart;
                dcad_gui_get_mouse_pos(&partPressX, &partPressY);
            }
            if (partPressed && dcad_gui_mouse_down(mouseLeft) == 0)
            {
                partPressed = false;
                float rx, ry;
                dcad_gui_get_mouse_pos(&rx, &ry);
                immutable moved = (rx - partPressX) * (rx - partPressX)
                                + (ry - partPressY) * (ry - partPressY);
                if (moved < px(5) * px(5) && partPressIndex >= 0)
                    openPartSource(partPressIndex);
            }
            viewport.render(pw, ph);
            if (probe.length && dimElements.length)
                dlog("pick probe %s -> part %d (%s, source %s)", probe,
                     viewport.pickedPartIndex(),
                     host.animPartId(viewport.pickedPartIndex()),
                     host.animPartSource(viewport.pickedPartIndex()));
            hoveredPart = viewport.pickedPartIndex();
            hoverDimPart = hoveredPart;
            if (hoveredPart < 0 && collisionShow && collisionSel >= 0
                && collisionSel < cast(int) collisionList.length
                && collisionFile == currentFile)
            {
                // The pair picked in the collision list is lit up.
                viewport.setHighlightPart(collisionList[collisionSel].a);
                viewport.setHighlightPart2(collisionList[collisionSel].b);
            }
            else
            {
                viewport.setHighlightPart(hoveredPart);
                viewport.setHighlightPart2(-1);
            }
            dcad_gui_image(viewport.textureID(), imgW, imgH);

            // Axis names stay in screen space so they remain readable while
            // the model rotates. The LLM receives the same convention below.
            float ix0, iy0, ix1, iy1;
            dcad_gui_get_item_rect(&ix0, &iy0, &ix1, &iy1);
            foreach (label; viewport.axisLabels())
            {
                immutable lx = ix0 + label.nx * (ix1 - ix0) + px(4);
                immutable ly = iy0 + label.ny * (iy1 - iy0) - px(6);
                dcad_gui_overlay_text(lx, ly, label.text.toStringz,
                                      label.color[0], label.color[1],
                                      label.color[2], 1);
            }

            // Overall size of the element, always visible: bottom-left of the
            // preview. For an assembly it is the assembled (rest) extent; while
            // the pieces are apart a second figure gives the current extent.
            if (dimElements.length)
            {
                immutable rest = union_(dimElements);
                string text = "Overall " ~ formatMm(size(rest, 0)) ~ " x "
                    ~ formatMm(size(rest, 1)) ~ " x " ~ formatMm(size(rest, 2))
                    ~ " mm";
                if (hasAnimation && poseOffsets.length >= dimElements.length * 3)
                {
                    Element[] moved_;
                    foreach (i, e; dimElements)
                        moved_ ~= Element(e.name, translated(e.box,
                            poseOffsets[i * 3], poseOffsets[i * 3 + 1],
                            poseOffsets[i * 3 + 2]));
                    immutable now_ = union_(moved_);
                    bool differs;
                    foreach (k; 0 .. 3)
                        if (abs(size(now_, k) - size(rest, k)) > 0.5)
                            differs = true;
                    if (differs)
                        text ~= "   |   now " ~ formatMm(size(now_, 0)) ~ " x "
                            ~ formatMm(size(now_, 1)) ~ " x "
                            ~ formatMm(size(now_, 2)) ~ " mm";
                }
                dcad_gui_overlay_text(ix0 + px(10), iy1 - px(24),
                                      text.toStringz, 0.30f, 0.30f, 0.30f, 1);
            }

            // A run that takes longer than a moment shows a loading bar over
            // the preview (the previous model stays visible underneath). The
            // bar fills against how long this file took last time.
            if (jobs.busy && jobs.elapsed() > 0.25)
            {
                immutable el = cast(float) jobs.elapsed();
                immutable expected = lastRunSeconds.get(jobs.file(), 0.0);
                immutable fraction = runProgress(el, expected, jobs.stage());
                immutable barW = px(280);
                immutable barX = (ix0 + ix1) / 2 - barW / 2;
                immutable barY = (iy0 + iy1) / 2;
                dcad_gui_set_cursor_screen_pos(barX, barY - px(26));
                dcad_gui_text(("Running " ~ baseName(jobs.file()) ~ " - "
                               ~ jobs.stage()).toStringz);
                dcad_gui_set_cursor_screen_pos(barX, barY);
                dcad_gui_progress_bar_follow(fraction, barW, px(18),
                    format("%.1f s", el).toStringz);
            }

            // Quotes: always the overall size (one element: its own size; an
            // assembly: the global size). The Dimensions toggle adds the detail,
            // each element's size and the gaps between them, and hovering a piece
            // shows that piece's quotes. Nothing else, so the view stays readable.
            if (dimElements.length)
            {
                // Boxes follow the animation: add the part's current offset.
                Element[] posed;
                foreach (i, e; dimElements)
                {
                    auto box = e.box;
                    if (hasAnimation && poseOffsets.length >= (i + 1) * 3)
                        box = translated(box, poseOffsets[i * 3],
                                         poseOffsets[i * 3 + 1],
                                         poseOffsets[i * 3 + 2]);
                    posed ~= Element(e.name, box);
                }
                immutable cw = ix1 - ix0;
                immutable ch = iy1 - iy0;
                bool toScreen(double[3] p, ref float sx, ref float sy)
                {
                    float nx, ny;
                    if (!viewport.projectWorld(
                            [cast(float) p[0], cast(float) p[1],
                             cast(float) p[2]], nx, ny))
                        return false;
                    sx = ix0 + nx * cw;
                    sy = iy0 + ny * ch;
                    return true;
                }
                void dimLine(double[3] a, double[3] b, string label,
                             float r, float g, float bl)
                {
                    float ax, ay, bx, by;
                    if (!toScreen(a, ax, ay) || !toScreen(b, bx, by)) return;
                    dcad_gui_overlay_line(ax, ay, bx, by, r, g, bl, 1, 2);
                    // End ticks perpendicular to the line.
                    immutable dx = bx - ax;
                    immutable dy = by - ay;
                    immutable len = sqrt(dx * dx + dy * dy);
                    if (len > 1)
                    {
                        immutable nxp = -dy / len * px(4);
                        immutable nyp = dx / len * px(4);
                        dcad_gui_overlay_line(ax - nxp, ay - nyp, ax + nxp,
                                              ay + nyp, r, g, bl, 1, 2);
                        dcad_gui_overlay_line(bx - nxp, by - nyp, bx + nxp,
                                              by + nyp, r, g, bl, 1, 2);
                    }
                    dcad_gui_overlay_text((ax + bx) / 2 - px(14),
                                          (ay + by) / 2 - px(8),
                                          label.toStringz, r, g, bl, 1);
                }
                if (showDims && posed.length > 1)
                {
                // Gaps between elements (blue).
                foreach (gap; gapsBetween(posed))
                    dimLine(gap.from, gap.to, formatMm(gap.distance),
                            0.0f, 0.40f, 0.80f);
                // Each element's own size (grey): width x depth x height.
                    foreach (e; posed)
                    {
                        float sx, sy;
                        double[3] c = [(e.box[0] + e.box[3]) / 2,
                                       (e.box[1] + e.box[4]) / 2,
                                       e.box[5]];
                        if (toScreen(c, sx, sy))
                            dcad_gui_overlay_text(sx - px(30), sy - px(6),
                                (formatMm(size(e.box, 0)) ~ " x "
                                 ~ formatMm(size(e.box, 1)) ~ " x "
                                 ~ formatMm(size(e.box, 2))).toStringz,
                                0.30f, 0.30f, 0.30f, 1);
                    }
                }
                // Overall size along three edges of the bounding box (red): the
                // element's own size, or the global size of an assembly. While a
                // piece is hovered its own quotes take over, so the two sets
                // never pile up.
                if (hoverDimPart < 0 || showDims)
                {
                auto all = union_(posed);
                dimLine([all[0], all[1], all[2]], [all[3], all[1], all[2]],
                        formatMm(size(all, 0)), 0.75f, 0.15f, 0.15f);
                dimLine([all[3], all[1], all[2]], [all[3], all[4], all[2]],
                        formatMm(size(all, 1)), 0.75f, 0.15f, 0.15f);
                dimLine([all[0], all[1], all[2]], [all[0], all[1], all[5]],
                        formatMm(size(all, 2)), 0.75f, 0.15f, 0.15f);
                }

                // A single element also shows its features: a tenon's size, a
                // mortise, a shoulder (teal).
                void angleMark(AngleMark mark, double[3] po)
                {
                    double[3] mid = [
                        (mark.a[0] + mark.b[0]) / 2 + po[0],
                        (mark.a[1] + mark.b[1]) / 2 + po[1],
                        (mark.a[2] + mark.b[2]) / 2 + po[2]];
                    float ax, ay, bx2, by2, mx, my;
                    if (toScreen([mark.a[0] + po[0], mark.a[1] + po[1],
                                  mark.a[2] + po[2]], ax, ay) &&
                        toScreen([mark.b[0] + po[0], mark.b[1] + po[1],
                                  mark.b[2] + po[2]], bx2, by2) &&
                        toScreen(mid, mx, my))
                    {
                        // The crease itself in violet, the angle beside it.
                        dcad_gui_overlay_line(ax, ay, bx2, by2,
                                              0.55f, 0.15f, 0.75f, 1, 3);
                        dcad_gui_overlay_text(mx + px(5), my - px(14),
                            formatDegrees(mark.degrees).toStringz,
                            0.55f, 0.15f, 0.75f, 1);
                    }
                }
                // The piece view carries the detail: tenons, mortises and
                // shoulders (teal) and every angle that is not 90 degrees.
                // The assembly view keeps only width, depth and length.
                if (dimElements.length == 1)
                {
                    foreach (f; soloFeatures)
                        dimLine(f.a, f.b, formatMm(f.length),
                                0.10f, 0.50f, 0.45f);
                    foreach (mark; soloAngles)
                        angleMark(mark, [0.0, 0.0, 0.0]);
                }

                // Hovering a part in the list shows all of its dimensions,
                // even with the Dimensions overlay off: its three sizes
                // (orange) and the clear gaps to its neighbours (blue).
                if (hoverDimPart >= 0 && hoverDimPart < cast(int) posed.length)
                {
                    immutable hp = cast(size_t) hoverDimPart;
                    immutable bx = posed[hp].box;
                    // Hovering an assembled piece shows only its name and its
                    // three sizes (length, width, depth): gaps, angles and
                    // cuts are read in the piece's own view (click it).
                    dimLine([bx[0], bx[1], bx[2]], [bx[3], bx[1], bx[2]],
                            formatMm(size(bx, 0)), 0.90f, 0.45f, 0.0f);
                    dimLine([bx[3], bx[1], bx[2]], [bx[3], bx[4], bx[2]],
                            formatMm(size(bx, 1)), 0.90f, 0.45f, 0.0f);
                    dimLine([bx[0], bx[1], bx[2]], [bx[0], bx[1], bx[5]],
                            formatMm(size(bx, 2)), 0.90f, 0.45f, 0.0f);
                    float tx, ty;
                    if (toScreen([(bx[0] + bx[3]) / 2, (bx[1] + bx[4]) / 2,
                                  bx[5]], tx, ty))
                        dcad_gui_overlay_text(tx - px(40), ty - px(22),
                            (posed[hp].name ~ ": " ~ formatMm(size(bx, 0))
                             ~ " x " ~ formatMm(size(bx, 1)) ~ " x "
                             ~ formatMm(size(bx, 2))).toStringz,
                            0.90f, 0.45f, 0.0f, 1);
                }
            }

        }
        dcad_gui_end();

        // Divider between the code pane and the preview: drag to resize.
        if (!svgFull)
        {
            float dragX = 0;
            if (dcad_gui_splitter_handle("##splitter", sidebarWidth + editorW,
                                         vh, px(4), &dragX) != 0 && dragX != 0)
            {
                float share = editorShareNow + dragX / availableW;
                if (share < editorShareMin) share = editorShareMin;
                if (share > editorShareMax) share = editorShareMax;
                editorShareNow = share;
            }
        }

        dcad_gui_render();
        if (cli.screenshot.length)
        {
            // Capture once the opens are done and nothing has been running
            // for `screenshotDelay` seconds, then leave.
            immutable idle = cliOpens.length == 0 && !jobs.busy && !agent.busy
                && !collisionRunning && (!cli.collisions || collisionStarted)
                && glfwGetTime() >= nextCliOpen;
            if (!idle) { idleSince = -1; framesSinceIdle = 0; }
            else
            {
                if (idleSince < 0) idleSince = glfwGetTime();
                ++framesSinceIdle;
            }
            if (idle && framesSinceIdle > 5
                && glfwGetTime() - idleSince >= cli.screenshotDelay)
            {
                int fw, fh;
                glfwGetFramebufferSize(window, &fw, &fh);
                auto pixels = new ubyte[cast(size_t) fw * fh * 4];
                glReadBuffer(GL_BACK);
                glReadPixels(0, 0, fw, fh, GL_RGBA, GL_UNSIGNED_BYTE, pixels.ptr);
                // OpenGL rows start at the bottom; PNG rows start at the top.
                auto flipped = new ubyte[pixels.length];
                foreach (y; 0 .. fh)
                    flipped[cast(size_t)(fh - 1 - y) * fw * 4 ..
                            cast(size_t)(fh - y) * fw * 4] =
                        pixels[cast(size_t) y * fw * 4 .. cast(size_t)(y + 1) * fw * 4];
                try
                {
                    writePng(cli.screenshot, flipped, fw, fh);
                    writeln("screenshot saved: ", cli.screenshot, " (", fw, "x", fh, ")");
                }
                catch (Exception e)
                    stderr.writeln("screenshot failed: ", e.msg);
                glfwSetWindowShouldClose(window, 1);
            }
        }
        glfwSwapBuffers(window);
    }
}
