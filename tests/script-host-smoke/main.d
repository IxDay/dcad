/**
 * Smoke test for the GUI script host's two source forms.
 *
 * Runs a legacy body-style script, a single element module directly, and a
 * module-style assembly with animation hooks, then checks the part count.
 */
module script_host_smoke;

import std.stdio : writeln, stderr, stdout;
private extern(C) nothrow @nogc void dcad_bbox(const(void)* shape, double* six);
import core.thread.osthread : Thread;
import core.time : dur;
import std.algorithm : startsWith;
import std.algorithm.searching : canFind;
import std.file : append, exists, isDir, readText, mkdirRecurse, tempDir, getcwd,
                  chdir, copy, write;
import std.path : absolutePath, baseName, buildPath;
import std.process : environment;
import std.string : strip;
import std.conv : to;
import std.datetime : Clock;
import std.json : JSONType, JSONValue, parseJSON;
import gui.agent : AgentBridge, AgentChatMessage, AgentEvent, AgentEventType,
                   AgentHistoryEntry, AgentMemoryTransport, AgentMessage,
                   AgentPatchStore, AgentPermissionEffect, AgentPermissions,
                   AgentPermissionRequest, AgentPermissionRule, AgentRole,
                   AgentSessionRunner, AgentToolRegistry, agentCacheDir,
                   agentHistoryFilePath, agentModelName, appendAgentHistory,
                   bigPickleModel, chatCompletionsURL, decodeAgentLine,
                   decodeAgentEvent, freeAgentModels, isAgentStreamDone,
                   isFreeAgentModel, freeAgentModelIndex, makeChatRequest,
                   parseChatCompletionChunk,
                   projectAgentEvent, makeSessionId, isOfficialSessionId,
                   PromptHistory,
                   promptHistoryEntries, readAgentHistory,
                   writeAgentHistorySnapshot, agentCliArgs,
                   AgentConsoleAuth, AgentTokenPoll;
import gui.agentcore.credentials : AgentCredential, AgentCredentials,
                              defaultAgentBaseURL, publicAgentAPIKey;
import gui.agentcore.native_transport : AgentNativeTransport;
import gui.agentcore.runner : agentSystemPrompt;
import gui.agentcore.patches : AgentChangeRecorder, revertEventData;
import gui.agentcore.schema : AgentFinishReason, agentBoolField, agentField,
                          agentStringField, finishReasonName,
                          normalizeFinishReason, parseAgentPromptInput,
                          parseAgentSessionInfo;
import gui.agent_commands : agentCommandArgs, agentCommandHelp,
                            agentModelPickerMove, parseAgentCommand;
import gui.agentcore.sse : AgentSSEEvent, AgentSSEParser;
import gui.imgui : dcad_gui_font_selftest;
import gui.lsp.bridge : DLspBridge, LspMemoryChannel, LspSnapshot;
import gui.lsp.protocol : LspFrameReader, encodeLspMessage,
                          lspNotification, lspPathToURI, lspResponse,
                          parseLspCompletions, parseLspDiagnostics;
import gui.platform : processId, resourceRoot, sharedLibraryExtension;
import gui.project : Project, newProjectRoot;
import gui.recent_projects : recentProjects, rememberProject;
import gui.script_host : ScriptHost;

int main(string[] args)
{
    // Manual probe for the real device endpoint; CI never sets this.
    if (environment.get("DCAD_LIVE_LOGIN", "") == "1")
    {
        auto auth = new AgentConsoleAuth(new AgentNativeTransport());
        auto device = auth.startDevice();
        writeln("device valid=", device.valid, " code=", device.userCode,
                " url=", device.verificationURL,
                " expires=", device.expiresIn,
                " interval=", device.interval);
        if (device.valid)
        {
            auto pending = auth.poll(device.deviceCode);
            writeln("first poll=", pending.kind);
        }
        return device.valid ? 0 : 1;
    }

    // Manual probe for the real free gateway through dcad's own transport;
    // CI never sets this. It verifies the request shape (official session id
    // plus the harness environment block) is accepted without an account.
    if (environment.get("DCAD_LIVE_AGENT", "") == "1")
    {
        bool liveCancel() { return false; }
        bool liveApprove(AgentPermissionRequest request) { return true; }
        bool liveFailed;
        string liveFailure;
        string liveText;
        void liveEmit(AgentEvent event)
        {
            if (event.name == "session.text.delta") liveText ~= event.delta;
            if (event.name == "session.execution.failed")
            {
                liveFailed = true;
                liveFailure = event.error;
            }
        }
        auto liveTools = new AgentToolRegistry();
        if (environment.get("DCAD_LIVE_AGENT_DUMP", "") == "1")
        {
            auto dumpCredential = AgentCredential();
            writeln(makeChatRequest(dumpCredential.model,
                [AgentChatMessage("system", agentSystemPrompt(getcwd())),
                 AgentChatMessage("user", "Reply with exactly: pong")],
                JSONValue(liveTools.toolSchemas)).toString());
            return 0;
        }
        auto liveRunner = new AgentSessionRunner(new AgentNativeTransport(),
            liveTools, new AgentPermissions(), AgentCredential(),
            getcwd(), makeSessionId());
        liveRunner.run("Reply with exactly: pong", "", &liveEmit,
                       &liveCancel, &liveApprove);
        writeln("live agent failed=", liveFailed,
                " text=", liveText.strip,
                liveFailed ? " error=" ~ liveFailure : "");
        return liveFailed ? 1 : 0;
    }

    // Release CI points this at the extracted launcher payload, so the same
    // script tests run against the private toolchain shipped to users.
    immutable overrideRoot = environment.get("DCAD_SCRIPT_HOST_ROOT", "");
    immutable root = overrideRoot.length ? overrideRoot : resourceRoot();

    // Build-time mode: print the cache key ScriptHost will require for a
    // project. tools/build_resources.py compares it with the emitted .key so a
    // stale plugin from an older build cannot be shipped silently.
    if (args.length >= 3 && args[1] == "--plugin-key")
    {
        immutable projectDir = args[2];
        immutable entry = args.length > 3 ? args[3] : "main.d";
        immutable source = readText(buildPath(projectDir, entry));
        immutable keyWork = buildPath(tempDir(), "dcad-plugin-key-"
                                     ~ processId.to!string);
        mkdirRecurse(keyWork);
        auto keyHost = new ScriptHost(keyWork, root, projectDir);
        writeln(keyHost.sourceCacheKey(source));
        return 0;
    }

    // Stress mode: `--stress <project> <file> <count>` runs the file on the
    // worker thread `count` times, each with a fresh compile (a comment is
    // appended to the source), the way repeated agent turns do. Any crash
    // shows up as a crash report; a run that returns an error is printed.
    // `--lsp <project> <file> <line> <symbol>`: run the agent's language-server
    // tools against a real serve-d (DCAD_LSP_EXECUTABLE or ./serve-d).
    if (args.length >= 6 && args[1] == "--lsp")
    {
        import gui.lsp.agent_tools : LspCodeIntel;
        immutable projectDir = absolutePath(args[2]);
        auto bridge = new DLspBridge();
        if (!bridge.start(projectDir))
        {
            writeln("LSP unavailable: ", bridge.status);
            return 2;
        }
        auto intel = new LspCodeIntel(bridge);
        immutable file = args[3];
        immutable line = args[4].to!long;
        foreach (kind; ["diagnostics", "symbols", "hover", "definition", "references"])
        {
            writeln("== ", kind);
            writeln(intel.query(kind, file, line, 0, args[5], "", projectDir));
        }
        Thread.sleep(dur!"seconds"(8));
        writeln("== all diagnostics after waiting");
        writeln(intel.query("diagnostics", "", 0, 0, "", "", projectDir));
        writeln("== workspace symbols for ", args[5]);
        writeln(intel.query("symbols", "", 0, 0, "", args[5], projectDir));
        bridge.shutdown();
        return 0;
    }

    if (args.length >= 5 && args[1] == "--stress")
    {
        import gui.script_job : ScriptJobRunner, JobDone;
        immutable projectDir = absolutePath(args[2]);
        immutable entry = args[3];
        immutable count = args[4].to!int;
        auto work = buildPath(tempDir(), "dcad-stress-" ~ processId.to!string);
        mkdirRecurse(work);
        auto stressHost = new ScriptHost(work, root, projectDir);
        // Optional background noise that mimics the UI thread: GC churn and
        // tessellating shapes while the worker builds geometry.
        shared bool stopNoise;
        Thread[] noiseThreads;
        immutable noise = environment.get("STRESS_NOISE", "");
        if (noise.length && noise != "0")
        {
            import gui.imgui : DcadMesh, dcad_mesh_shape, dcad_mesh_free;
            import dcad.dsl.workplane : Workplane;
            auto churn = new Thread({
                while (!stopNoise)
                {
                    string[] junk;
                    foreach (i; 0 .. 2000) junk ~= "line " ~ i.to!string;
                    ubyte[][] blobs;
                    foreach (i; 0 .. 200) blobs ~= new ubyte[4096];
                    Thread.sleep(dur!"msecs"(2));
                }
            });
            if (noise == "1" || noise == "churn") churn.start();
            auto mesher = new Thread({
                while (!stopNoise)
                {
                    auto box = Workplane.create().box(10, 20, 30).shape;
                    DcadMesh m;
                    if (dcad_mesh_shape(cast(const(void)*)&box.native(), 0.5,
                                        &m) == 0)
                        dcad_mesh_free(&m);
                    Thread.sleep(dur!"msecs"(1));
                }
            });
            if (noise == "1" || noise == "mesh") mesher.start();
            noiseThreads = [churn, mesher];
        }
        auto runner = new ScriptJobRunner(stressHost);
        immutable base = readText(buildPath(projectDir, entry));
        foreach (i; 0 .. count)
        {
            import core.memory : GC;
            immutable usedBefore = GC.stats().usedSize;
            runner.submit(base ~ "\n// stress " ~ i.to!string ~ "\n", null,
                          entry);
            JobDone done;
            while (!runner.poll(done))
                Thread.sleep(dur!"msecs"(20));
            writeln("host GC used: ", usedBefore, " -> ", GC.stats().usedSize);
            writeln("run ", i, ": ", done.result.ok() ? "ok" : "ERROR " ~
                    done.result.error[0 .. (done.result.error.length < 200
                        ? done.result.error.length : 200)],
                    " parts=", stressHost.animPartCount(),
                    " (", done.seconds, " s)");
            stdout.flush();
        }
        stopNoise = true;
        foreach (t; noiseThreads)
            if (t.isRunning) t.join();
        writeln("stress finished without a crash");
        return 0;
    }

    // Build-time mode: compile a project's plugin and copy it, with its source
    // key, into build/ so the payload can load it without invoking ldc2 on
    // startup. This uses the same ScriptHost path as an ordinary Run.
    if (args.length >= 4 && args[1] == "--emit-plugin")
    {
        immutable outputBase = args[2];
        immutable projectDir = args[3];
        immutable entry = args.length > 4 ? args[4] : "main.d";
        immutable source = readText(buildPath(projectDir, entry));
        immutable emitWork = buildPath(tempDir(), "dcad-plugin-emit-"
                                       ~ processId.to!string ~ "-"
                                       ~ baseName(outputBase));
        mkdirRecurse(emitWork);
        auto emitHost = new ScriptHost(emitWork, root, projectDir);
        auto emitted = emitHost.run(source);
        if (!emitted.ok())
        {
            stderr.writeln("plugin emission failed: ", emitted.error);
            return 1;
        }
        immutable loaded = emitHost.loadedPath();
        if (!loaded.length || !exists(loaded))
        {
            stderr.writeln("plugin emission lost its loaded image");
            return 1;
        }
        copy(loaded, outputBase ~ sharedLibraryExtension());
        write(outputBase ~ ".key", emitHost.sourceCacheKey(source) ~ "\n");
        writeln("PASS: emitted ", outputBase);
        return 0;
    }

    // Force the no-bundled-font fallback at a scaled size and run ImGui's
    // frame-2 checks; this used to assert at startup on Windows high-DPI.
    // Run from an empty directory so the shim cannot find the checkout's
    // gui/assets through its relative fallback candidates.
    immutable fontWorkDir = buildPath(tempDir(), "dcad-font-selftest-"
                                      ~ processId.to!string);
    mkdirRecurse(fontWorkDir);
    immutable savedCwd = getcwd();
    chdir(fontWorkDir);
    immutable fontOk = dcad_gui_font_selftest() == 1;
    chdir(savedCwd);
    if (!fontOk)
    {
        stderr.writeln("ImGui fallback font self-test failed");
        return 1;
    }

    immutable workDir = buildPath(tempDir(), "dcad-script-host-smoke-"
                                  ~ processId.to!string);
    mkdirRecurse(workDir);

    // The coffee table is a real project, but never an implicit default. The
    // first-run modal can open it by selecting samples/coffee-table.
    auto sample = Project.open(buildPath(root, "samples", "coffee-table"));
    if (baseName(sample.root) != "coffee-table" ||
        sample.entry != "table.d" || !exists(sample.entryPath()) ||
        !exists(buildPath(sample.root, ".dcad.toml")))
    {
        stderr.writeln("coffee-table sample is not a valid dcad project");
        return 1;
    }

    immutable beforeLaunchDir = getcwd();
    chdir(sample.root);
    auto launchedHere = Project.open(".");
    chdir(beforeLaunchDir);
    if (baseName(launchedHere.root) != "coffee-table" ||
        launchedHere.entry != "table.d")
    {
        stderr.writeln("launch-directory project detection failed");
        return 1;
    }

    auto host = new ScriptHost(workDir, root);

    // Acceptance mode used after launcher extraction: prove startup can load
    // the shipped plugin instead of invoking the bundled compiler again.
    if (environment.get("DCAD_CHECK_PRECOMPILED", "") == "1")
    {
        auto shipped = host.runPrecompiled(
            readText(buildPath(root, "samples", "coffee-table", "table.d")),
            "dcad-coffee-table");
        if (!shipped.ok())
        {
            stderr.writeln("precompiled coffee-table failed: ", shipped.error);
            return 1;
        }
        immutable expected = "dcad-coffee-table" ~ sharedLibraryExtension();
        if (baseName(host.loadedPath()) != expected)
        {
            stderr.writeln("startup recompiled instead of loading ", expected,
                           ": ", host.loadedPath());
            return 1;
        }
    }

    // Legacy body-style script: the source is injected into dcad_script_run.
    auto body = host.run("Shape result = Workplane.create().box(2, 2, 2).shape;");
    if (!body.ok())
    {
        stderr.writeln("body form failed: ", body.error);
        return 1;
    }

    // One element module, opened and run directly from the project tree.
    auto element = host.run(readText(buildPath(root, "samples/coffee-table/leg.d")));
    if (!element.ok())
    {
        stderr.writeln("element module failed: ", element.error);
        return 1;
    }

    // Module-style assembly with animation hooks imported from other files.
    auto assembly = host.run(readText(buildPath(root, "gui/scripts/module-assembly.d")));
    if (!assembly.ok())
    {
        stderr.writeln("module form failed: ", assembly.error);
        return 1;
    }
    if (host.animPartCount() != 18)
    {
        stderr.writeln("module animation parts: ", host.animPartCount(),
                       " (expected 18)");
        return 1;
    }

    // Code that does not compile must not cost the loaded animation: the
    // preview keeps the previous model until a run works.
    auto broken = host.run(readText(buildPath(root, "gui/scripts/module-assembly.d"))
                           ~ "\nthis is not D code;\n");
    if (broken.ok())
    {
        stderr.writeln("a script with a syntax error ran");
        return 1;
    }
    if (host.animPartCount() != 18 || host.animPose(0.5, 18).length != 54)
    {
        stderr.writeln("a failed compile dropped the previous animation: parts ",
                       host.animPartCount());
        return 1;
    }

    // File > New Project uses the same template; check it compiles and
    // exposes the three joints expected by the parts overlay.
    // The folder chosen in the native picker is the project root itself.
    immutable projectDir = buildPath(workDir, "my-new-project");
    mkdirRecurse(projectDir);
    immutable target = newProjectRoot(projectDir);
    if (target != absolutePath(projectDir))
    {
        stderr.writeln("new project root was replaced with a child: ", target);
        return 1;
    }
    auto project = Project.create(target, root);
    if (exists(buildPath(project.root, "daimochi-tsugi")))
    {
        stderr.writeln("new project contains a nested daimochi-tsugi folder");
        return 1;
    }

    // A folder that already has content is never used as a fresh project.
    immutable occupied = buildPath(workDir, "occupied-project-dir");
    mkdirRecurse(occupied);
    write(buildPath(occupied, "keep.txt"), "keep");
    bool rejectedOccupied = false;
    try
        Project.create(occupied, root);
    catch (Exception)
        rejectedOccupied = true;
    if (!rejectedOccupied)
    {
        stderr.writeln("new project overwrote a non-empty directory");
        return 1;
    }
    foreach (name; [".dcad/config.toml", ".dcad/history.jsonl",
                    ".dcad/patches/.keep", "README.md", "main.d",
                    "dimensions.d", "utils.d", "part_a.d", "part_b.d",
                    "key.d", "motion.d"])
        if (!exists(buildPath(project.root, name)))
        {
            stderr.writeln("new project missing ", name);
            return 1;
        }
    if (!isDir(buildPath(project.root, ".dcad", "patches")))
    {
        stderr.writeln("new project has no patches directory");
        return 1;
    }
    foreach (legacy; [".dcad.toml", "dcad.toml", "dcad.json"])
        if (exists(buildPath(project.root, legacy)))
        {
            stderr.writeln("new project has a legacy root manifest: ", legacy);
            return 1;
        }
    immutable configText = readText(buildPath(project.root, ".dcad",
                                              "config.toml"));
    if (!canFind(configText, "entry = \"main.d\"") ||
        !canFind(configText, "name = \"my-new-project\""))
    {
        stderr.writeln("new project config does not describe the directory");
        return 1;
    }

    // The canonical config is the project root: opening the directory, the
    // config itself or a source file must all resolve to the directory name.
    foreach (candidate; [project.root,
                         buildPath(project.root, ".dcad", "config.toml"),
                         project.entryPath])
    {
        auto opened = Project.open(candidate);
        if (opened.name != "my-new-project" || opened.entry != "main.d")
        {
            stderr.writeln("project marker failed for ", candidate, ": ",
                           opened.name, " / ", opened.entry);
            return 1;
        }
    }

    // A config without a name uses the directory name, and saving credentials
    // into that same file must not erase project metadata.
    immutable plainDir = buildPath(workDir, "plain-project");
    mkdirRecurse(buildPath(plainDir, ".dcad"));
    write(buildPath(plainDir, "main.d"),
          "void main() {}\n");
    write(buildPath(plainDir, ".dcad", "config.toml"),
          "entry = \"main.d\"\ndescription = \"no explicit name\"\n");
    auto plain = Project.open(plainDir);
    if (plain.name != "plain-project" || plain.entry != "main.d")
    {
        stderr.writeln("directory-name project fallback failed: ", plain.name);
        return 1;
    }
    auto markerHolder = new AgentCredentials();
    AgentCredential markerCredential;
    markerCredential.apiKey = "secret";
    markerCredential.baseURL = "https://example.invalid/v1";
    markerHolder.save(markerCredential, plainDir);
    auto plainConfig = readText(buildPath(plainDir, ".dcad", "config.toml"));
    if (!canFind(plainConfig, "entry = \"main.d\"") ||
        !canFind(plainConfig, "description = \"no explicit name\"") ||
        !canFind(plainConfig, "api_key = \"secret\""))
    {
        stderr.writeln("/auth erased project config metadata");
        return 1;
    }

    // App-level project memory: the next launch reopens the most recent project
    // instead of always showing the startup chooser.
    immutable savedStateDir = environment.get("DCAD_APP_STATE_DIR", "");
    immutable stateDir = buildPath(workDir, "app-state");
    environment["DCAD_APP_STATE_DIR"] = stateDir;
    scope(exit)
    {
        if (savedStateDir.length)
            environment["DCAD_APP_STATE_DIR"] = savedStateDir;
        else
            environment.remove("DCAD_APP_STATE_DIR");
    }
    rememberProject(project.root, project.name);
    rememberProject(plainDir, plain.name);
    auto remembered = recentProjects();
    if (remembered.length != 2 ||
        remembered[0].path != absolutePath(plainDir) ||
        remembered[0].name != "plain-project" ||
        remembered[1].path != project.root)
    {
        stderr.writeln("recent-project order is wrong");
        return 1;
    }
    // Re-opening moves a project to the front instead of duplicating it.
    rememberProject(project.root, project.name);
    remembered = recentProjects();
    if (remembered.length != 2 || remembered[0].path != project.root)
    {
        stderr.writeln("recent-project deduplication failed");
        return 1;
    }
    // A corrupt store degrades to an empty list, so startup falls back to the
    // chooser rather than failing.
    write(buildPath(stateDir, "projects.json"), "{");
    if (recentProjects().length)
    {
        stderr.writeln("corrupt recent-project store was not ignored");
        return 1;
    }

    // A distinct scratch dir avoids reusing a dylib path from the first host:
    // dlopen can hand back the old image if its dlclose was not final.
    immutable projectWorkDir = buildPath(tempDir(), "dcad-project-smoke-"
                                          ~ processId.to!string);
    mkdirRecurse(projectWorkDir);
    auto projectHost = new ScriptHost(projectWorkDir, root, project.root);
    auto joint = projectHost.run(readText(project.entryPath));
    if (!joint.ok())
    {
        stderr.writeln("new project failed: ", joint.error);
        return 1;
    }
    if (projectHost.animPartCount() != 3)
    {
        stderr.writeln("new project parts: ", projectHost.animPartCount(),
                       " (expected 3)");
        return 1;
    }

    // The Agent pane is keyboard-first: plain text goes to the model, while
    // slash commands drive every UI action that used to be a button.
    auto plainPrompt = parseAgentCommand("hello /commands");
    auto commandsPrompt = parseAgentCommand("  /Commands  ");
    auto authPrompt = parseAgentCommand(
        "/auth test-key http://127.0.0.1:1/v1");
    auto modelsPrompt = parseAgentCommand("/models deepseek-v4.1-flash-free");
    auto authArgs = agentCommandArgs(authPrompt.args);
    auto modelArgs = agentCommandArgs(modelsPrompt.args);
    auto help = agentCommandHelp();
    if (plainPrompt.valid ||
        !commandsPrompt.valid || commandsPrompt.name != "commands" ||
        !authPrompt.valid || authPrompt.name != "auth" ||
        !modelsPrompt.valid || modelsPrompt.name != "models" ||
        modelArgs.length != 1 ||
        modelArgs[0] != "deepseek-v4.1-flash-free" ||
        authArgs.length != 2 || authArgs[0] != "test-key" ||
        authArgs[1] != "http://127.0.0.1:1/v1" ||
        !help.canFind("/stop") || !help.canFind("/diff") ||
        !help.canFind("/keep") || !help.canFind("/undo") ||
        !help.canFind("/models") || !help.canFind("/auth") ||
        !help.canFind("/login") || !help.canFind("/logout") ||
        !help.canFind("/status"))
    {
        stderr.writeln("agent slash command parsing failed");
        return 1;
    }

    // /models opens a keyboard picker: navigation wraps, and the active model
    // always resolves to a valid start row.
    immutable pickerCount = cast(int) freeAgentModels.length;
    if (agentModelPickerMove(freeAgentModelIndex(bigPickleModel), -1, pickerCount)
            != pickerCount - 1 ||
        agentModelPickerMove(pickerCount - 1, 1, pickerCount) != 0 ||
        agentModelPickerMove(0, 1, pickerCount) != 1 ||
        agentModelPickerMove(0, -1, 0) != -1 ||
        freeAgentModelIndex("deepseek-v4.1-flash-free") != 2 ||
        freeAgentModelIndex("not-a-model") != 0)
    {
        stderr.writeln("model picker navigation failed");
        return 1;
    }

    // The legacy client bridge forwards the selected model so /models keeps
    // working there during the transition.
    auto cliArgs = agentCliArgs(
        "ses_test", "/tmp/project", "project", "",
        "deepseek-v4.1-flash-free", "hello");
    if (!cliArgs.canFind("--model") ||
        !cliArgs.canFind("opencode/deepseek-v4.1-flash-free"))
    {
        stderr.writeln("official-client model forwarding failed");
        return 1;
    }

    // Agent tab: the legacy CLI decoder is retained for the transition, while
    // the embedded core uses canonical V2 events and project-owned history.
    AgentMessage[] transcript;
    string agentStatus = "idle";
    decodeAgentLine(`{"type":"text","part":{"id":"p1","text":"Hello "}}`,
                    transcript, agentStatus);
    decodeAgentLine(`{"type":"text","part":{"id":"p1","text":"world"}}`,
                    transcript, agentStatus);
    if (transcript.length != 1 ||
        transcript[0].role != AgentRole.assistant ||
        transcript[0].text != "Hello world")
    {
        stderr.writeln("agent text deltas were not coalesced");
        return 1;
    }
    decodeAgentLine(`{"type":"tool_use","part":{"tool":"read","state":` ~
                    `{"status":"completed","title":"Read file","output":"ok"}}}`,
                    transcript, agentStatus);
    if (transcript.length != 2 || transcript[1].role != AgentRole.tool ||
        transcript[1].text != "Read" || transcript[1].output != "ok")
    {
        stderr.writeln("agent tool event was not displayed");
        return 1;
    }
    decodeAgentLine(`{"type":"error","error":{"type":"provider.free-limit",` ~
                    `"message":"limit reached"}}`, transcript, agentStatus);
    if (transcript.length != 3 || transcript[2].role != AgentRole.error ||
        agentStatus != "Agent error")
    {
        stderr.writeln("agent error event was not displayed");
        return 1;
    }

    // Canonical V2 event names are the embedded core's contract.
    AgentMessage[] canonical;
    string canonicalStatus = "idle";
    auto first = decodeAgentEvent(`{"event":"session.text.delta","data":` ~
        `{"sessionID":"ses1","assistantMessageID":"a1","ordinal":0,` ~
        `"delta":"Embedded "}}`);
    auto second = decodeAgentEvent(`{"event":"session.text.delta","data":` ~
        `{"sessionID":"ses1","assistantMessageID":"a1","ordinal":1,` ~
        `"delta":"agent"}}`);
    auto called = decodeAgentEvent(`{"event":"session.tool.called","data":` ~
        `{"id":"c1","name":"read","status":"running","input":{"file":"main.d"}}}`);
    if (first.type != AgentEventType.textDelta ||
        second.type != AgentEventType.textDelta ||
        called.type != AgentEventType.toolCalled ||
        !projectAgentEvent(first, canonical, canonicalStatus) ||
        !projectAgentEvent(second, canonical, canonicalStatus) ||
        !projectAgentEvent(called, canonical, canonicalStatus))
    {
        stderr.writeln("canonical V2 events were not decoded");
        return 1;
    }
    auto failed = decodeAgentEvent(`{"event":"session.execution.failed",` ~
        `"data":{"sessionID":"ses1","error":{"message":"limit reached"}}}`);
    auto toolDone = decodeAgentEvent(`{"event":"session.tool.success","data":` ~
        `{"id":"c1","name":"read","output":"contents"}}`);
    if (!projectAgentEvent(toolDone, canonical, canonicalStatus) ||
        canonical.length != 2 ||
        canonical[1].text != "Read main.d" ||
        canonical[1].toolStatus != "completed" ||
        canonical[1].output != "contents")
    {
        stderr.writeln("completed tool call was not compressed");
        return 1;
    }
    if (!projectAgentEvent(failed, canonical, canonicalStatus) ||
        canonical.length != 3 ||
        canonical[0].text != "Embedded agent" ||
        canonical[0].key != "a1" ||
        canonical[1].role != AgentRole.tool ||
        canonical[1].text != "Read main.d" ||
        canonical[1].tool != "read" ||
        !canonical[1].detail.canFind(`"file":"main.d"`) ||
        canonical[2].role != AgentRole.error ||
        canonicalStatus != "Agent error")
    {
        stderr.writeln("canonical event projection failed");
        return 1;
    }

    // Reasoning is kept in the transcript but marked so the UI can hide it in
    // the collapsed view.
    AgentMessage[] reasoningTranscript;
    string reasoningStatus = "idle";
    auto thought = decodeAgentEvent(`{"event":"session.reasoning.delta","data":` ~
        `{"sessionID":"ses1","assistantMessageID":"a1","delta":"thinking"}}`);
    if (!projectAgentEvent(thought, reasoningTranscript, reasoningStatus) ||
        reasoningTranscript.length != 1 ||
        !reasoningTranscript[0].reasoning ||
        reasoningTranscript[0].text != "thinking")
    {
        stderr.writeln("reasoning event was not marked");
        return 1;
    }

    // Schema fields and finish reasons keep upstream names.
    auto info = parseAgentSessionInfo(parseJSON(
        `{"id":"ses1","parentID":"ses0","model":{"id":"big-pickle",` ~
        `"providerID":"opencode"},"tokens":{"input":7,"output":3,` ~
        `"cache":{"read":2,"write":1}},"location":{"directory":"/p"}}`));
    auto prompt = parseAgentPromptInput(parseJSON(
        `{"id":"m1","text":"hi","delivery":"queue","resume":false}`));
    if (info.parentID != "ses0" || info.model.id != "big-pickle" ||
        info.tokens.input != 7 || info.tokens.cacheRead != 2 ||
        info.directory != "/p" || prompt.resume ||
        prompt.delivery != "queue" ||
        normalizeFinishReason("tool_calls") != AgentFinishReason.toolCalls ||
        finishReasonName(AgentFinishReason.toolCalls) != "tool-calls")
    {
        stderr.writeln("agent schema projection failed");
        return 1;
    }

    // Big Pickle requests and streamed chat-completion chunks keep the
    // OpenAI-compatible wire shape normalized by the pinned upstream source.
    auto request = makeChatRequest(bigPickleModel,
                                   [AgentChatMessage("user", "hello")]);
    auto chunk = parseChatCompletionChunk(
        `{"id":"c1","model":"opencode/big-pickle","choices":[{"index":0,` ~
        `"delta":{"content":"Hi","tool_calls":[{"index":0,"id":"call_1",` ~
        `"type":"function","function":{"name":"read",` ~
        `"arguments":"{\"file\":"}}]},"finish_reason":"tool_calls"}],` ~
        `"usage":{"input":10,"output":2,"cache":{"read":1,"write":0}}}`);
    if (chatCompletionsURL("https://example.test/v1/") !=
            "https://example.test/v1/chat/completions" ||
        bigPickleModel != "big-pickle" ||
        request.object["model"].str != bigPickleModel ||
        request.object["stream"].type != JSONType.true_ ||
        chunk.deltaText != "Hi" ||
        chunk.finishReason != AgentFinishReason.toolCalls ||
        chunk.toolCalls.length != 1 ||
        chunk.toolCalls[0].id != "call_1" ||
        chunk.toolCalls[0].name != "read" ||
        chunk.toolCalls[0].arguments != `{"file":` ||
        chunk.usage.input != 10 || !isAgentStreamDone("[DONE]"))
    {
        stderr.writeln("Big Pickle chat protocol failed");
        return 1;
    }

    if (freeAgentModels.length < 2 ||
        !isFreeAgentModel(bigPickleModel) ||
        !isFreeAgentModel("deepseek-v4.1-flash-free") ||
        isFreeAgentModel("claude-opus-5") ||
        agentModelName(bigPickleModel) != "Big Pickle")
    {
        stderr.writeln("free model catalog is wrong");
        return 1;
    }

    // Permission rules keep upstream last-match-wins and multi-resource
    // precedence, and saved approvals cannot override a configured deny.
    auto permissions = new AgentPermissions();
    if (!permissions.decide("read", ["config.env"]).needsAsk() ||
        !permissions.decide("read", ["config.env.example"]).allowed())
    {
        stderr.writeln("base permission rules are wrong");
        return 1;
    }
    permissions.addRule(AgentPermissionRule(
        "shell", "*", AgentPermissionEffect.deny));
    permissions.addSavedAllow(AgentPermissionRule(
        "shell", "*", AgentPermissionEffect.allow));
    if (!permissions.decide("shell", ["pwd"]).denied())
    {
        stderr.writeln("saved permission overrode configured deny");
        return 1;
    }

    // File tools stay inside the project root and support the first edit path.
    string toolText(JSONValue result)
    {
        return result.object["content"].array[0].object["text"].str;
    }

    immutable toolProject = buildPath(workDir, "tool-project");
    mkdirRecurse(toolProject);
    auto tools = new AgentToolRegistry();
    auto schemas = tools.toolSchemas();
    if (schemas.length == 0 ||
        agentStringField(schemas[0], "type") != "function" ||
        agentField(schemas[0], "function").object["name"].str.length == 0 ||
        agentField(agentField(schemas[0], "function"), "parameters").type !=
            JSONType.object)
    {
        stderr.writeln("tool schemas are not OpenAI function definitions");
        return 1;
    }
    JSONValue[string] writeInput;
    writeInput["file"] = JSONValue("note.txt");
    writeInput["content"] = JSONValue("alpha beta");
    auto wrote = tools.execute("write", JSONValue(writeInput), toolProject, null);

    JSONValue[string] readInput;
    readInput["file"] = JSONValue("note.txt");
    auto readBack = tools.execute("read", JSONValue(readInput), toolProject, null);

    JSONValue[string] editInput;
    editInput["file"] = JSONValue("note.txt");
    editInput["oldString"] = JSONValue("beta");
    editInput["newString"] = JSONValue("gamma");
    auto edited = tools.execute("edit", JSONValue(editInput), toolProject, null);

    JSONValue[string] globInput;
    globInput["pattern"] = JSONValue("*.txt");
    auto globbed = tools.execute("glob", JSONValue(globInput), toolProject, null);

    JSONValue[string] grepInput;
    grepInput["pattern"] = JSONValue("gamma");
    auto grepped = tools.execute("grep", JSONValue(grepInput), toolProject, null);

    JSONValue[string] escapeInput;
    escapeInput["file"] = JSONValue("../outside.txt");
    auto escaped = tools.execute("read", JSONValue(escapeInput), toolProject, null);

    // A command may emit bytes that are not valid UTF-8 (locale-encoded
    // diagnostics, binary output). It must not abort the tool, and the live
    // progress callback must receive the sanitized tail. `printf` octal
    // escapes are POSIX; the Windows shell has no equivalent here.
    bool binaryOk = true;
    version (Windows)
    {
        // The Windows shell has no POSIX printf escapes.
    }
    else
    {
        JSONValue[string] binaryInput;
        binaryInput["command"] = JSONValue(`printf '\377\376tail line\n'`);
        string shellProgress;
        auto binary = tools.execute("shell", JSONValue(binaryInput), toolProject,
                                    null, null,
                                    delegate(string chunk) {
                                        shellProgress ~= chunk;
                                    });
        binaryOk = !agentBoolField(binary, "isError") &&
                   toolText(binary).canFind("tail line") &&
                   shellProgress.canFind("tail line");
    }

    if (agentBoolField(wrote, "isError") ||
        toolText(readBack) != "alpha beta" ||
        agentBoolField(edited, "isError") ||
        !toolText(globbed).canFind("note.txt") ||
        !toolText(grepped).canFind("note.txt:1:alpha gamma") ||
        !agentBoolField(escaped, "isError") ||
        !binaryOk)
    {
        stderr.writeln("embedded project tools failed");
        return 1;
    }

    // The runner streams a tool call, executes it, then continues to a final
    // answer. Everything is driven by a deterministic in-memory transport.
    string ssePayload(string payload)
    {
        return "data: " ~ payload ~ "\n\ndata: [DONE]\n\n";
    }

    auto toolResponse = ssePayload(
        `{"id":"c1","model":"opencode/big-pickle","choices":[{"index":0,` ~
        `"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function",` ~
        `"function":{"name":"write","arguments":` ~
        `"{\"file\":\"agent-note.txt\",\"content\":\"hello embedded\"}"}}]},` ~
        `"finish_reason":"tool_calls"}]}`);
    auto finalResponse = ssePayload(
        `{"id":"c2","model":"opencode/big-pickle","choices":[{"index":0,` ~
        `"delta":{"content":"Done"},"finish_reason":"stop"}]}`);
    auto transport = new AgentMemoryTransport([toolResponse, finalResponse]);
    auto runner = new AgentSessionRunner(
        transport, tools, new AgentPermissions(),
        AgentCredential("test-key", "https://opencode.ai/inference/openai/v1",
                        "deepseek-v4.1-flash-free"),
        toolProject, "ses-runner");

    AgentEvent[] events;
    void collect(AgentEvent event) { events ~= event; }
    bool neverCancel() { return false; }
    bool approve(AgentPermissionRequest) { return true; }
    AgentChatMessage[][] checkpoints;
    runner.run("write a note", "main.d", &collect, &neverCancel, &approve,
               null, null,
               delegate(AgentChatMessage[] conversation) {
                   checkpoints ~= conversation.dup;
               });

    // The prompt, the tool-call round and the final answer are checkpointed
    // during the turn, not only when the runner returns.
    bool checkpointedToolResult;
    if (checkpoints.length < 3)
    {
        stderr.writeln("runner did not checkpoint the conversation");
        return 1;
    }
    foreach (message; checkpoints[$ - 1])
        if (message.role == "tool" &&
            message.content.canFind("wrote agent-note.txt"))
            checkpointedToolResult = true;
    if (!checkpointedToolResult ||
        checkpoints[$ - 1][$ - 1].content != "Done")
    {
        stderr.writeln("runner checkpoint lost tool results or the answer");
        return 1;
    }

    size_t toolSuccesses;
    size_t finalDeltas;
    bool sawIdle;
    foreach (event; events)
    {
        if (event.name == "session.tool.success") ++toolSuccesses;
        if (event.name == "session.text.delta" && event.delta == "Done")
            ++finalDeltas;
        if (event.name == "session.idle") sawIdle = true;
    }
    if (transport.calls != 2 ||
        transport.lastRequest.url !=
            "https://opencode.ai/inference/openai/v1/chat/completions" ||
        transport.lastHeaders["Authorization"] != "Bearer test-key" ||
        transport.lastHeaders["x-opencode-client"] != "cli" ||
        transport.lastHeaders["x-opencode-session"] != "ses-runner" ||
        transport.lastHeaders["x-opencode-session-id"] != "ses-runner" ||
        transport.lastHeaders["x-session-affinity"] != "ses-runner" ||
        transport.lastHeaders["x-session-id"] != "ses-runner" ||
        !transport.lastHeaders["User-Agent"].startsWith("opencode/") ||
        toolSuccesses != 1 || finalDeltas != 1 || !sawIdle ||
        !exists(buildPath(toolProject, "agent-note.txt")) ||
        readText(buildPath(toolProject, "agent-note.txt")) != "hello embedded")
    {
        stderr.writeln("embedded session runner failed");
        return 1;
    }

    // The continuation request must replay one legal assistant message with
    // tool_calls and a linked tool result, plus OpenAI-style tool definitions.
    auto continuation = parseJSON(transport.lastRequest.body);
    auto wireMessages = continuation.object["messages"].array;
    auto wireTools = continuation.object["tools"].array;
    bool sawToolCallMessage;
    bool sawToolResultMessage;
    bool sawAxisConvention;
    bool sawEnvironmentBlock;
    foreach (msg; wireMessages)
    {
        auto object = msg.object;
        if ("content" !in object)
        {
            stderr.writeln("chat message omitted content");
            return 1;
        }
        auto messageJSON = JSONValue(object);
        auto role = agentStringField(messageJSON, "role");
        if (role == "assistant" &&
            agentField(messageJSON, "tool_calls").type == JSONType.array)
            sawToolCallMessage = true;
        if (role == "tool" &&
            agentStringField(messageJSON, "tool_call_id") == "call_1")
            sawToolResultMessage = true;
        if (role == "system" &&
            canFind(agentStringField(messageJSON, "content"), "+Z up") &&
            canFind(agentStringField(messageJSON, "content"), "+X right"))
            sawAxisConvention = true;
        if (role == "system" &&
            canFind(agentStringField(messageJSON, "content"), "<env>") &&
            canFind(agentStringField(messageJSON, "content"),
                    "Working directory:") &&
            canFind(agentStringField(messageJSON, "content"), "</env>"))
            sawEnvironmentBlock = true;
    }
    if (!sawToolCallMessage || !sawToolResultMessage || !sawAxisConvention ||
        !sawEnvironmentBlock ||
        agentStringField(continuation, "model") !=
            "deepseek-v4.1-flash-free" ||
        wireTools.length == 0 ||
        agentStringField(wireTools[0], "type") != "function" ||
        agentStringField(agentField(wireTools[0], "function"), "name").length == 0)
    {
        stderr.writeln("multi-step chat request is not OpenAI-compatible");
        return 1;
    }

    // Provider error bodies reach the transcript instead of a bare HTTP code.
    auto failedTransport = new AgentMemoryTransport([
        `{"error":{"message":"Model is unavailable."}}`]);
    failedTransport.status = 400;
    auto failedRunner = new AgentSessionRunner(
        failedTransport, tools, new AgentPermissions(),
        AgentCredential("test-key", "http://127.0.0.1:1/v1"),
        toolProject, "ses-failed");
    AgentEvent[] failedEvents;
    void collectFailure(AgentEvent event) { failedEvents ~= event; }
    failedRunner.run("why?", "main.d", &collectFailure, &neverCancel, &approve);
    bool sawProviderDetail;
    foreach (event; failedEvents)
        if (event.name == "session.execution.failed" &&
            event.error.canFind("Model is unavailable."))
            sawProviderDetail = true;
    if (!sawProviderDetail)
    {
        stderr.writeln("provider error detail was lost");
        return 1;
    }

    // A spent free-tier window explains itself instead of surfacing a bare 429.
    auto limitedTransport = new AgentMemoryTransport([
        `{"type":"error","error":{"type":"FreeUsageLimitError",` ~
        `"message":"Free usage limit reached."}}`]);
    limitedTransport.status = 429;
    auto limitedRunner = new AgentSessionRunner(
        limitedTransport, tools, new AgentPermissions(),
        AgentCredential("test-key", "http://127.0.0.1:1/v1"),
        toolProject, "ses-limited");
    AgentEvent[] limitedEvents;
    void collectLimited(AgentEvent event) { limitedEvents ~= event; }
    limitedRunner.run("why?", "main.d", &collectLimited, &neverCancel, &approve);
    bool sawQuotaHint;
    foreach (event; limitedEvents)
        if (event.name == "session.execution.failed" &&
            event.error.canFind("Free usage limit reached") &&
            event.error.canFind("/login") &&
            event.error.canFind("/models"))
            sawQuotaHint = true;
    if (!sawQuotaHint)
    {
        stderr.writeln("free-tier quota hint was lost");
        return 1;
    }

    // The `subagent` tool runs a bounded child session and returns its answer.
    auto childAnswer = ssePayload(
        `{"id":"child","model":"opencode/big-pickle","choices":[{"index":0,` ~
        `"delta":{"content":"child answer"},"finish_reason":"stop"}]}`);
    string runChild(string task, string childFile,
                    scope void delegate(AgentEvent) emit,
                    scope bool delegate() cancelled)
    {
        auto childTransport = new AgentMemoryTransport([childAnswer]);
        auto childRunner = new AgentSessionRunner(
            childTransport, new AgentToolRegistry(), new AgentPermissions(),
            AgentCredential("test-key", "http://127.0.0.1:1/v1"),
            toolProject, "ses-child", 4, "subagent-child");
        string answer;
        void collect(AgentEvent event)
        {
            if (event.type == AgentEventType.textDelta) answer ~= event.delta;
        }
        childRunner.run(task, childFile, &collect, cancelled,
                        delegate(AgentPermissionRequest) { return true; });
        return answer;
    }

    auto parentTools = new AgentToolRegistry(&runChild);
    JSONValue[string] subagentInput;
    subagentInput["description"] = JSONValue("answer a question");
    subagentInput["prompt"] = JSONValue("what is two plus two?");
    auto subagentResult = parentTools.execute("subagent",
        JSONValue(subagentInput), toolProject, null);
    if (!toolText(subagentResult).canFind("child answer"))
    {
        stderr.writeln("embedded subagent task failed");
        return 1;
    }

    // Project edits are staged as upstream-shaped revert patches and can be
    // undone byte-for-byte from the project's .dcad directory.
    auto patchProject = buildPath(workDir, "patch-project");
    mkdirRecurse(patchProject);
    write(buildPath(patchProject, "source.txt"), "one\ntwo\nthree\n");
    auto patchRecorder = new AgentChangeRecorder(patchProject);
    patchRecorder.capture("source.txt");
    write(buildPath(patchProject, "source.txt"), "one\nTWO\nthree\n");
    auto patchStore = new AgentPatchStore(patchProject);
    auto stagedPatch = patchStore.stage(patchRecorder, "msg-patch");
    auto revertData = revertEventData(stagedPatch);
    auto revertEvent = decodeAgentEvent(
        `{"event":"session.revert.staged","data":` ~ revertData.toString() ~ `}`);
    if (!stagedPatch.id.length || stagedPatch.files.length != 1 ||
        stagedPatch.files[0].additions != 1 ||
        stagedPatch.files[0].deletions != 1 ||
        !patchStore.patchText(stagedPatch.id).canFind("-two") ||
        !patchStore.patchText(stagedPatch.id).canFind("+TWO") ||
        revertEvent.type != AgentEventType.revertStaged ||
        revertEvent.revert.object["snapshot"].str != stagedPatch.id ||
        !patchStore.undo(stagedPatch.id) ||
        readText(buildPath(patchProject, "source.txt")) != "one\ntwo\nthree\n" ||
        patchStore.latest().id.length != 0)
    {
        stderr.writeln("project patch staging or undo failed");
        return 1;
    }

    // AgentBridge can run that same core asynchronously, draining events on
    // the GUI-thread API while the worker owns the transport.
    immutable savedHome = environment.get("HOME", "");
    scope(exit)
    {
        if (savedHome.length) environment["HOME"] = savedHome;
        else environment.remove("HOME");
    }
    immutable agentHome = buildPath(workDir, "agent-home");
    mkdirRecurse(agentHome);
    environment["HOME"] = agentHome;
    environment["DCAD_AGENT_API_KEY"] = "test-key";
    environment["DCAD_AGENT_BASE_URL"] = "http://127.0.0.1:1/v1";

    auto bridge = new AgentBridge();
    scope(exit)
    {
        bridge.close();
        bridge.persist();
    }
    bridge.useEmbedded(new AgentMemoryTransport([finalResponse]));
    bridge.open(toolProject, "tool-project");
    if (!bridge.send("hello bridge", "note.txt")) return 1;
    foreach (_; 0 .. 2000)
    {
        if (!bridge.busy) break;
        bridge.drain();
        Thread.sleep(dur!"msecs"(1));
    }
    bridge.drain();

    bool sawBridgeAnswer;
    foreach (message; bridge.messages)
        if (message.role == AgentRole.assistant &&
            message.text.canFind("Done"))
            sawBridgeAnswer = true;
    if (bridge.busy || !sawBridgeAnswer || bridge.status != "Agent ready")
    {
        stderr.writeln("async AgentBridge embedded core failed: ", bridge.status);
        return 1;
    }

    // A staged edit is reported to the GUI exactly once so an open editor can
    // reload it; undo restores the file and requests a second refresh.
    immutable refreshProject = buildPath(workDir, "refresh-project");
    mkdirRecurse(refreshProject);
    immutable refreshFile = buildPath(refreshProject, "edit.txt");
    write(refreshFile, "before\n");
    auto refreshToolResponse = ssePayload(
        `{"id":"c1","model":"opencode/big-pickle","choices":[{"index":0,` ~
        `"delta":{"tool_calls":[{"index":0,"id":"call_2","type":"function",` ~
        `"function":{"name":"write","arguments":` ~
        `"{\"file\":\"edit.txt\",\"content\":\"changed\"}"}}]},` ~
        `"finish_reason":"tool_calls"}]}`);
    auto refreshBridge = new AgentBridge();
    scope(exit) refreshBridge.close();
    refreshBridge.useEmbedded(new AgentMemoryTransport(
        [refreshToolResponse, finalResponse]));
    refreshBridge.open(refreshProject, "refresh-project");
    if (!refreshBridge.send("edit the open file", "edit.txt")) return 1;
    foreach (_; 0 .. 2000)
    {
        if (!refreshBridge.busy) break;
        refreshBridge.drain();
        Thread.sleep(dur!"msecs"(1));
    }
    refreshBridge.drain();
    // The Agent pane's activity strip counts the current turn's tool calls so
    // commands/agents are visible without reading the whole transcript.
    if (refreshBridge.activity.length != 1 ||
        refreshBridge.activity[0].tool != "write" ||
        refreshBridge.activity[0].status != "done" ||
        refreshBridge.activity[0].summary != "edit.txt" ||
        refreshBridge.activitySummary() != "1 edit, 1 tool")
    {
        stderr.writeln("agent activity summary failed: ",
                       refreshBridge.activitySummary());
        return 1;
    }

    // The structured conversation is recorded inside the project, including
    // tool calls and results, and reloads without the app cache.
    immutable conversationPath = buildPath(refreshProject, ".dcad",
        "conversations", refreshBridge.sessionId ~ ".jsonl");
    if (!exists(conversationPath) || refreshBridge.conversation.length < 4)
    {
        stderr.writeln("structured conversation was not recorded in .dcad");
        return 1;
    }
    auto reloadedBridge = new AgentBridge();
    scope(exit) reloadedBridge.close();
    reloadedBridge.open(refreshProject, "refresh-project");
    if (reloadedBridge.sessionId != refreshBridge.sessionId ||
        reloadedBridge.conversation.length != refreshBridge.conversation.length ||
        reloadedBridge.messages.length == 0)
    {
        stderr.writeln("structured conversation was not reloaded from .dcad");
        return 1;
    }

    // A follow-up prompt replays the prior turn so the model keeps context.
    auto followTransport = new AgentMemoryTransport([finalResponse]);
    refreshBridge.useEmbedded(followTransport);
    if (!refreshBridge.send("what changed?", "edit.txt")) return 1;
    foreach (_; 0 .. 2000)
    {
        if (!refreshBridge.busy) break;
        refreshBridge.drain();
        Thread.sleep(dur!"msecs"(1));
    }
    refreshBridge.drain();
    auto followBody = parseJSON(followTransport.lastRequest.body);
    bool sawPriorPrompt;
    bool sawPriorAnswer;
    foreach (message; followBody.object["messages"].array)
    {
        auto text = agentStringField(message, "content");
        if (text.canFind("edit the open file")) sawPriorPrompt = true;
        if (text.canFind("Done")) sawPriorAnswer = true;
    }
    if (!sawPriorPrompt || !sawPriorAnswer)
    {
        stderr.writeln("follow-up prompt did not replay the conversation");
        return 1;
    }

    // /new starts an empty conversation and records it as the newest one, so
    // reopening the project does not silently resume the old chat.
    auto freshBridge = new AgentBridge();
    scope(exit) freshBridge.close();
    freshBridge.open(refreshProject, "refresh-project");
    immutable previousSession = freshBridge.sessionId;
    freshBridge.newSession();
    if (freshBridge.sessionId == previousSession ||
        freshBridge.messages.length != 0 ||
        freshBridge.conversation.length != 0 ||
        !exists(buildPath(refreshProject, ".dcad", "conversations",
                          freshBridge.sessionId ~ ".jsonl")))
    {
        stderr.writeln("/new did not start a fresh conversation");
        return 1;
    }

    auto refreshFiles = refreshBridge.patchFiles();
    auto refreshDiff = refreshBridge.patchDiff();
    if (refreshBridge.busy || !refreshBridge.hasPatch ||
        !refreshBridge.consumeEditorRefresh() ||
        refreshBridge.consumeEditorRefresh() ||
        refreshFiles.length != 1 || refreshFiles[0] != "edit.txt" ||
        !refreshDiff.canFind("-before") || !refreshDiff.canFind("+changed") ||
        !refreshBridge.undoLastChange() ||
        readText(refreshFile) != "before\n" ||
        !refreshBridge.consumeEditorRefresh() || refreshBridge.hasPatch)
    {
        stderr.writeln("agent patch editor refresh failed");
        return 1;
    }

    // SSE framing must survive chunks split inside a data line.
    auto sse = new AgentSSEParser();
    sse.push("data: {\"x\":\n");
    sse.push("data: 1}\n\n: ping\n\n");
    sse.push("event: message\ndata: {\"choices\":[]}\n\n");
    sse.push("data: [DONE]\n\n");
    AgentSSEEvent[] sseEvents;
    AgentSSEEvent sseEvent;
    while (sse.pop(sseEvent)) sseEvents ~= sseEvent;
    if (sseEvents.length != 3 ||
        sseEvents[0].data != "{\"x\":\n1}" ||
        sseEvents[1].name != "message" ||
        sseEvents[2].name != "[DONE]")
    {
        stderr.writeln("agent SSE framing failed");
        return 1;
    }

    // Config is project-owned beside history; env overrides still win and the
    // installed OpenCode auth store is never read.
    immutable savedConfigDir = environment.get("DCAD_AGENT_CONFIG_DIR", "");
    immutable savedKey = environment.get("DCAD_AGENT_API_KEY", "");
    immutable savedURL = environment.get("DCAD_AGENT_BASE_URL", "");
    immutable savedModel = environment.get("DCAD_AGENT_MODEL", "");
    scope(exit)
    {
        if (savedConfigDir.length) environment["DCAD_AGENT_CONFIG_DIR"] = savedConfigDir;
        else environment.remove("DCAD_AGENT_CONFIG_DIR");
        if (savedKey.length) environment["DCAD_AGENT_API_KEY"] = savedKey;
        else environment.remove("DCAD_AGENT_API_KEY");
        if (savedURL.length) environment["DCAD_AGENT_BASE_URL"] = savedURL;
        else environment.remove("DCAD_AGENT_BASE_URL");
        if (savedModel.length) environment["DCAD_AGENT_MODEL"] = savedModel;
        else environment.remove("DCAD_AGENT_MODEL");
    }
    environment["DCAD_AGENT_CONFIG_DIR"] = "";
    environment["DCAD_AGENT_API_KEY"] = "";
    environment["DCAD_AGENT_BASE_URL"] = "";
    environment["DCAD_AGENT_MODEL"] = "";
    immutable configProject = buildPath(workDir, "config-project");
    mkdirRecurse(configProject);
    auto credentials = new AgentCredentials();
    credentials.save(AgentCredential("test-key", "http://127.0.0.1:1/v1",
                                     "mimo-v2.6-flash-free"), configProject);
    immutable configFile = buildPath(configProject, ".dcad", "config.toml");
    auto stored = credentials.load(configProject);
    auto freeDefault = credentials.load(buildPath(workDir, "no-config"));
    environment["DCAD_AGENT_API_KEY"] = "env-key";
    environment["DCAD_AGENT_MODEL"] = "beam-free";
    auto overridden = credentials.load(configProject);
    if (!exists(configFile) ||
        !stored.hasKey || stored.apiKey != "test-key" ||
        stored.baseURL != "http://127.0.0.1:1/v1" ||
        stored.model != "mimo-v2.6-flash-free" ||
        freeDefault.apiKey != publicAgentAPIKey ||
        freeDefault.model != bigPickleModel ||
        overridden.apiKey != "env-key" ||
        overridden.model != "beam-free" ||
        defaultAgentBaseURL != "https://opencode.ai/inference/openai/v1")
    {
        stderr.writeln("project-local agent config failed");
        return 1;
    }
    environment["DCAD_AGENT_API_KEY"] = "";
    environment["DCAD_AGENT_MODEL"] = "";

    // The device login stores console tokens beside the manual key. The access
    // token is the bearer while it is present, and an environment key wins.
    credentials.saveOAuth("access-1", "refresh-1", 1_800_000_000, "org-1",
                          configProject);
    auto oauth = credentials.load(configProject);
    if (!oauth.usesOAuth || oauth.bearerToken != "access-1" ||
        oauth.refreshToken != "refresh-1" || oauth.orgID != "org-1" ||
        oauth.expiresAt != 1_800_000_000 || oauth.apiKey != "test-key")
    {
        stderr.writeln("console token persistence failed");
        return 1;
    }
    environment["DCAD_AGENT_API_KEY"] = "env-key";
    auto envOauth = credentials.load(configProject);
    if (envOauth.usesOAuth || envOauth.bearerToken != "env-key")
    {
        stderr.writeln("environment key did not override console login");
        return 1;
    }
    environment["DCAD_AGENT_API_KEY"] = "";
    credentials.clearOAuth(configProject);
    auto cleared = credentials.load(configProject);
    if (cleared.usesOAuth || cleared.bearerToken != "test-key" ||
        cleared.refreshToken.length || cleared.expiresAt != 0)
    {
        stderr.writeln("console logout did not restore the manual key");
        return 1;
    }

    // Device flow: request a code, resolve the relative verification URL, and
    // turn authorization_pending into an access token.
    auto deviceTransport = new AgentMemoryTransport([
        `{"device_code":"dc1","user_code":"ABCD-EFGH",` ~
        `"verification_uri_complete":"/console/device?user_code=ABCD-EFGH&client_id=opencode-cli",` ~
        `"expires_in":600,"interval":5}`,
        `{"_tag":"DeviceTokenError","error":"authorization_pending"}`,
        `{"access_token":"tok1","refresh_token":"ref1",` ~
        `"expires_in":3600,"org_id":"org1"}`,
    ]);
    auto consoleAuth = new AgentConsoleAuth(deviceTransport);
    auto device = consoleAuth.startDevice();
    auto pending = consoleAuth.poll(device.deviceCode);
    auto success = consoleAuth.poll(device.deviceCode);
    if (!device.valid || device.userCode != "ABCD-EFGH" ||
        device.verificationURL !=
            "https://opencode.ai/console/device?user_code=ABCD-EFGH&client_id=opencode-cli" ||
        device.expiresIn != 600 || device.interval != 5 ||
        pending.kind != AgentTokenPoll.pending ||
        success.kind != AgentTokenPoll.success ||
        success.tokens.accessToken != "tok1" ||
        success.tokens.refreshToken != "ref1" ||
        success.tokens.orgID != "org1" || !success.tokens.valid ||
        deviceTransport.calls != 3 ||
        deviceTransport.lastRequest.url !=
            "https://opencode.ai/console/auth/device/token" ||
        !deviceTransport.lastRequest.body.canFind(
            "urn:ietf:params:oauth:grant-type:device_code"))
    {
        stderr.writeln("console device flow failed");
        return 1;
    }

    // Refresh rotates both tokens, and an expired access token is refreshed
    // before the next prompt instead of being sent until it 401s.
    auto refreshTransport = new AgentMemoryTransport([
        `{"access_token":"tok2","refresh_token":"ref2",` ~
        `"expires_in":3600,"org_id":"org2"}`,
    ]);
    auto refreshAuth = new AgentConsoleAuth(refreshTransport);
    auto refreshed = refreshAuth.refresh("ref1");
    auto expiring = AgentCredential("test-key", defaultAgentBaseURL,
                                    "big-pickle");
    expiring.accessToken = "old";
    expiring.refreshToken = "ref1";
    expiring.expiresAt = 1_000;
    auto fresh = expiring;
    fresh.accessToken = "new";
    fresh.expiresAt = 4_000_000_000;
    if (refreshed.kind != AgentTokenPoll.success ||
        refreshed.tokens.accessToken != "tok2" ||
        refreshed.tokens.refreshToken != "ref2" ||
        refreshed.tokens.orgID != "org2" ||
        !refreshTransport.lastRequest.body.canFind("refresh_token") ||
        !refreshTransport.lastRequest.body.canFind("ref1") ||
        !expiring.needsRefresh(1_001) ||
        fresh.needsRefresh(1_001) ||
        expiring.bearerToken != "old" ||
        !expiring.usesOAuth)
    {
        stderr.writeln("console token refresh failed");
        return 1;
    }

    // The override relocates config.toml for automation and CI.
    environment["DCAD_AGENT_CONFIG_DIR"] = buildPath(workDir, "agent-config");
    credentials.save(AgentCredential("override-key", defaultAgentBaseURL));
    auto overriddenDir = credentials.load();
    if (overriddenDir.apiKey != "override-key" ||
        overriddenDir.model != bigPickleModel ||
        !exists(buildPath(workDir, "agent-config", "config.toml")))
    {
        stderr.writeln("DCAD_AGENT_CONFIG_DIR override failed");
        return 1;
    }
    environment["DCAD_AGENT_CONFIG_DIR"] = "";

    // History is append-only, project-owned JSONL and tolerates a truncated
    // final line from an interrupted write.
    immutable historyProject = buildPath(workDir, "history-project");
    mkdirRecurse(historyProject);
    JSONValue[string] payload;
    payload["text"] = JSONValue("hello");
    appendAgentHistory(historyProject,
                       AgentHistoryEntry("", "ses-h", "", "user", JSONValue(payload)));
    appendAgentHistory(historyProject,
                       AgentHistoryEntry("", "ses-h", "ses-h", "assistant", JSONValue(payload)));
    append(agentHistoryFilePath(historyProject), "{truncated\n");
    auto entries = readAgentHistory(historyProject);
    if (entries.length != 2 ||
        entries[0].kind != "user" || entries[0].session != "ses-h" ||
        entries[1].parent != "ses-h" || entries[1].kind != "assistant" ||
        entries[0].timestamp.length == 0)
    {
        stderr.writeln("project history JSONL was not persisted");
        return 1;
    }

    auto prompts = promptHistoryEntries(historyProject);
    if (prompts.length != 1 || prompts[0] != "hello")
    {
        stderr.writeln("prompt history did not collect user prompts");
        return 1;
    }

    PromptHistory cursor;
    cursor.setEntries(["one", "two", "three"]);
    immutable up1 = cursor.previous("draft");
    immutable up2 = cursor.previous("draft");
    immutable down1 = cursor.next();
    immutable down2 = cursor.next();
    immutable down3 = cursor.next();
    if (up1 != "three" || up2 != "two" || down1 != "three" ||
        down2 != "draft" || down3 != "")
    {
        stderr.writeln("prompt history navigation failed");
        return 1;
    }

    // The transitional bridge mirrors its transcript into the same file.
    immutable mirrorProject = buildPath(workDir, "history-mirror");
    mkdirRecurse(mirrorProject);
    writeAgentHistorySnapshot(mirrorProject, "ses-mirror",
                              [AgentMessage(AgentRole.user, "mirrored", "")]);
    auto mirrored = readAgentHistory(mirrorProject);
    if (mirrored.length != 1 || mirrored[0].kind != "message" ||
        mirrored[0].data.object["role"].str != "user" ||
        mirrored[0].data.object["text"].str != "mirrored")
    {
        stderr.writeln("legacy transcript was not mirrored to project history");
        return 1;
    }

    // Rewriting one session must not erase another session's recorded
    // conversation, and a new empty session must leave the old one intact.
    writeAgentHistorySnapshot(mirrorProject, "ses-other",
                              [AgentMessage(AgentRole.user, "other", "")]);
    writeAgentHistorySnapshot(mirrorProject, "ses-mirror",
                              [AgentMessage(AgentRole.user, "mirrored2", "")]);
    writeAgentHistorySnapshot(mirrorProject, "ses-empty", null);
    auto merged = readAgentHistory(mirrorProject);
    bool keptOther;
    bool keptMirror;
    foreach (entry; merged)
    {
        if (entry.session == "ses-other" &&
            entry.data.object["text"].str == "other")
            keptOther = true;
        if (entry.session == "ses-mirror" &&
            entry.data.object["text"].str == "mirrored2")
            keptMirror = true;
        if (entry.session == "ses-mirror" &&
            entry.data.object["text"].str == "mirrored")
        {
            stderr.writeln("history snapshot did not replace the old session");
            return 1;
        }
    }
    if (!keptOther || !keptMirror || merged.length != 2)
    {
        stderr.writeln("history snapshot discarded another session");
        return 1;
    }

    immutable session = makeSessionId();
    immutable history = agentHistoryFilePath(project.root);
    // The gateway reads the creation time from the complemented 48-bit
    // prefix (the low 36 timestamp bits fit before the 12-bit shift), so
    // check it decodes to roughly now, not just to 12 hex digits.
    immutable nowMs = cast(ulong) Clock.currTime().toUnixTime() * 1000;
    enum window = 1UL << 36;
    immutable decodedMs =
        ((~to!ulong(session[4 .. 16], 16)) & ((1UL << 48) - 1)) >> 12;
    immutable epochDelta =
        (decodedMs + window - (nowMs % window)) % window;
    if (!isOfficialSessionId(session) ||
        (epochDelta > 5_000 && epochDelta < window - 5_000) ||
        isOfficialSessionId("ses_dcad_legacy") ||
        !history.startsWith(project.root) ||
        baseName(history) != "history.jsonl" ||
        agentCacheDir().startsWith(project.root))
    {
        stderr.writeln("agent history is not project-local: ", session,
                       " / ", history);
        return 1;
    }

    // The fixed D LSP bridge uses Content-Length framing and a worker thread.
    // Split a frame at an arbitrary boundary to prove incremental decoding.
    auto framed = encodeLspMessage(lspNotification("initialized",
                                                  JSONValue.emptyObject));
    auto frameReader = new LspFrameReader();
    frameReader.push(framed[0 .. 13]);
    frameReader.push(framed[13 .. $]);
    JSONValue frameMessage;
    if (!frameReader.pop(frameMessage) ||
        frameMessage.object["method"].str != "initialized")
    {
        stderr.writeln("LSP Content-Length framing failed");
        return 1;
    }

    JSONValue[string] lspStart;
    lspStart["line"] = JSONValue(4);
    lspStart["character"] = JSONValue(9);
    JSONValue[string] lspRange;
    lspRange["start"] = JSONValue(lspStart);
    lspRange["end"] = JSONValue(lspStart);
    JSONValue[string] lspEntry;
    lspEntry["range"] = JSONValue(lspRange);
    lspEntry["severity"] = JSONValue(2);
    lspEntry["message"] = JSONValue("unknown identifier");
    JSONValue[string] lspParams;
    lspParams["uri"] = JSONValue(lspPathToURI(buildPath(workDir, "lsp.d")));
    lspParams["diagnostics"] = JSONValue([JSONValue(lspEntry)]);
    auto lspNotificationMessage = lspNotification(
        "textDocument/publishDiagnostics", JSONValue(lspParams));
    auto lspDiagnostics = parseLspDiagnostics(lspNotificationMessage);
    if (lspDiagnostics.length != 1 || lspDiagnostics[0].line != 4 ||
        lspDiagnostics[0].character != 9 || lspDiagnostics[0].severity != 2 ||
        !lspDiagnostics[0].message.canFind("unknown identifier"))
    {
        stderr.writeln("LSP diagnostic decoding failed");
        return 1;
    }

    JSONValue[string] completionItem;
    completionItem["label"] = JSONValue("writeln");
    completionItem["insertText"] = JSONValue("writeln");
    auto lspCompletions = parseLspCompletions(
        lspResponse(7, JSONValue([JSONValue(completionItem)])));
    if (lspCompletions.length != 1 || lspCompletions[0].label != "writeln" ||
        lspCompletions[0].insertText != "writeln")
    {
        stderr.writeln("LSP completion decoding failed");
        return 1;
    }

    {
        import gui.lsp.protocol : parseLspHover, parseLspLocations, parseLspSymbols;
        auto def = parseJSON(`{"result":[{"targetUri":"file:///p/a.d","targetSelectionRange":{"start":{"line":4,"character":2}}}]}`);
        auto locs = parseLspLocations(def);
        auto hov = parseJSON(`{"result":{"contents":[{"value":"int f()"},"doc"]}}`);
        auto syms = parseJSON(`{"result":[{"name":"S","kind":23,"children":[{"name":"x","kind":8,"selectionRange":{"start":{"line":1,"character":4}}}],"selectionRange":{"start":{"line":0,"character":7}}}]}`);
        auto parsed = parseLspSymbols(syms, "/p/a.d");
        if (locs.length != 1 || locs[0].path != "/p/a.d" || locs[0].line != 4
            || parseLspHover(hov) != "int f()\ndoc" || parsed.length != 2
            || parsed[0].kind != "struct" || parsed[1].container != "S")
        {
            stderr.writeln("LSP location/hover/symbol decoding failed");
            return 1;
        }
    }

    {
        // The shell tool's process runner must never hang: a stopped program
        // (what a debugger leaves behind), a reader of stdin, and a background
        // job that keeps the output pipe open.
        import gui.proc : ProcSpec, runBounded;
        import std.datetime.stopwatch : StopWatch, AutoStart;
        ProcSpec spec;
        spec.workDir = ".";

        spec.shell = "sleep 30";
        spec.timeoutSeconds = 1;
        auto sw = StopWatch(AutoStart.yes);
        auto r = runBounded(spec);
        if (!r.timedOut || sw.peek.total!"seconds" > 5)
        {
            stderr.writeln("runBounded did not stop a command that hangs");
            return 1;
        }

        spec.shell = "sh -c 'kill -STOP $$' ; echo unreachable";
        sw.reset();
        r = runBounded(spec);
        if (!r.timedOut)
        {
            stderr.writeln("runBounded did not stop a stopped program");
            return 1;
        }

        spec.shell = "cat; echo done";          // stdin is closed: cat returns
        spec.timeoutSeconds = 10;
        r = runBounded(spec);
        if (r.timedOut || r.status != 0 || r.output.strip != "done")
        {
            stderr.writeln("runBounded left stdin open: ", r);
            return 1;
        }

        spec.shell = "(sleep 20 &) ; echo started";   // pipe inherited by a job
        sw.reset();
        r = runBounded(spec);
        if (r.timedOut || !r.pipeHeld || r.output.strip != "started"
            || sw.peek.total!"seconds" > 8)
        {
            stderr.writeln("runBounded blocked on a background job: ", r);
            return 1;
        }
        // The job outlives us unless killed; tidy up.
        import std.process : executeShell;
        executeShell("pkill -f 'sleep 20' || true");

        bool stop;
        spec.shell = "sleep 30";
        spec.timeoutSeconds = 60;
        sw.reset();
        auto canceller = new Thread({
            Thread.sleep(dur!"msecs"(700)); stop = true; });
        canceller.start();
        r = runBounded(spec, () => stop);
        canceller.join();
        if (!r.cancelled || sw.peek.total!"seconds" > 5)
        {
            stderr.writeln("runBounded ignored cancellation");
            return 1;
        }
    }

    {
        // Collision calculator on real OCCT solids: A (10 mm cube) slides +X
        // through B (offset 20 mm), then a detour over the top does not hit.
        import dcad.collision : PartInfo, Vec3, checkMotion, occtOverlap;
        import dcad.dsl.workplane : Workplane;
        auto cubeA = Workplane.create().box(10, 10, 10).shape;
        auto cubeB = Workplane.create().box(10, 10, 10).shape;
        double[6] bb;
        dcad_bbox(cast(const(void)*)&cubeA.native(), bb.ptr);
        PartInfo[] ps = [PartInfo("a", "A", bb), PartInfo("b", "B", bb)];
        const(void)*[] shapes = [cast(const(void)*)&cubeA.native(),
                                 cast(const(void)*)&cubeB.native()];
        Vec3[][] through = [
            [[0.0, 0, 0], [20.0, 0, 0]],
            [[40.0, 0, 0], [20.0, 0, 0]],
        ];
        auto hit = checkMotion(ps, through, occtOverlap(shapes));
        Vec3[][] over = [
            [[0.0, 0, 0], [20.0, 0, 0]],
            [[0.0, 0, 15], [20.0, 0, 0]],
            [[40.0, 0, 15], [20.0, 0, 0]],
        ];
        auto clear = checkMotion(ps, over, occtOverlap(shapes));
        if (hit.collisions != 1 || hit.contacts[0].volume < 100
            || clear.collisions != 0 || hit.failedChecks != 0)
        {
            stderr.writeln("collision calculator on OCCT solids failed: ",
                           hit.collisions, " ", clear.collisions, " ", hit.failedChecks);
            return 1;
        }
    }

    {
        // Reference-animation decomposition: part a slides, then b rises.
        import gui.joint_import : GlbMotion, Track, decompose;
        import std.math : abs;
        GlbMotion m;
        Track ta, tb;
        ta.name = "a";
        tb.name = "b";
        foreach (i; 0 .. 41)
        {
            immutable t = i * 0.05;
            ta.times ~= t;
            tb.times ~= t;
            immutable fa = t < 0.2 ? 0.0 : t > 1.0 ? 1.0 : (t - 0.2) / 0.8;
            immutable fb = t < 1.2 ? 0.0 : t > 2.0 ? 1.0 : (t - 1.2) / 0.8;
            ta.values ~= [0.1 * fa, 0.0, 0.0];
            tb.values ~= [0.0, 0.05 * fb, 0.0];
        }
        m.tracks = [ta, tb];
        auto d = decompose(m);
        if (d.stages.length != 2 || abs(d.stages[0].offsets["a"][0] - 100.0) > 0.2
            || abs(d.stages[1].offsets["b"][2] - 50.0) > 0.2)
        {
            stderr.writeln("animation decomposition failed: ", d.stages.length);
            return 1;
        }
    }

    auto lspChannel = new LspMemoryChannel();
    auto lspBridge = new DLspBridge(lspChannel);
    if (!lspBridge.start(workDir))
    {
        stderr.writeln("injected LSP bridge did not start");
        return 1;
    }
    lspBridge.openDocument("bridge.d", "module bridge;\n");
    lspBridge.requestCompletion("bridge.d", 1, 0);
    lspChannel.push(`{"jsonrpc":"2.0","id":1,"result":{}}`);
    lspChannel.push(lspNotificationMessage.toString());
    auto completionResponse = lspResponse(2, JSONValue([JSONValue(completionItem)]));
    lspChannel.push(completionResponse.toString());

    LspSnapshot lspSnapshot;
    foreach (attempt; 0 .. 200)
    {
        lspBridge.drain(lspSnapshot);
        if (lspSnapshot.diagnostics.length && lspSnapshot.completions.length)
            break;
        Thread.sleep(dur!"msecs"(5));
    }
    auto lspSent = lspChannel.sent();
    if (!lspSnapshot.running || lspSnapshot.diagnostics.length != 1 ||
        lspSnapshot.completions.length != 1 ||
        !lspSnapshot.completions[0].label.canFind("writeln") ||
        lspSent.length < 4 ||
        !lspSent[0].canFind("initialize") ||
        !lspSent[1].canFind("didOpen") ||
        !lspSent[2].canFind("completion"))
    {
        stderr.writeln("LSP bridge lifecycle failed");
        return 1;
    }
    lspBridge.shutdown();

    // The fixed bridge is fail-soft: a missing serve-d becomes a status line,
    // never a startup exception or an alternate language server.
    immutable savedLspExecutable =
        environment.get("DCAD_LSP_EXECUTABLE", "");
    scope(exit)
    {
        if (savedLspExecutable.length)
            environment["DCAD_LSP_EXECUTABLE"] = savedLspExecutable;
        else
            environment.remove("DCAD_LSP_EXECUTABLE");
    }
    environment["DCAD_LSP_EXECUTABLE"] = "dcad-no-such-serve-d-b7c4";
    auto missingLspBridge = new DLspBridge();
    if (missingLspBridge.start(workDir))
    {
        stderr.writeln("missing serve-d was incorrectly started");
        return 1;
    }
    LspSnapshot missingLspSnapshot;
    missingLspBridge.drain(missingLspSnapshot);
    if (!missingLspSnapshot.status.canFind("not found"))
    {
        stderr.writeln("missing serve-d status was not reported");
        return 1;
    }
    missingLspBridge.shutdown();

    // A missing compiler must become a visible script error, not an uncaught
    // exception that makes the packaged GUI exit with status 1.
    immutable savedPath = environment.get("PATH", "");
    scope(exit) environment["PATH"] = savedPath;
    environment["PATH"] = workDir;
    environment["DCAD_NO_COMPILER_PROBE"] = "1";
    scope(exit) environment.remove("DCAD_NO_COMPILER_PROBE");
    immutable bareWorkDir = buildPath(workDir, "no-compiler");
    mkdirRecurse(bareWorkDir);
    auto bareHost = new ScriptHost(bareWorkDir, workDir);
    auto noCompiler = bareHost.run(
        "Shape result = Workplane.create().box(1, 1, 1).shape;");
    if (noCompiler.ok() || noCompiler.error.length == 0 ||
        !noCompiler.error.canFind("ldc2"))
    {
        stderr.writeln("missing ldc2 was not reported: ", noCompiler.error);
        return 1;
    }

    writeln("PASS: script host forms, TOML scaffold, daimochi joint, embedded-agent core and slash commands");
    return 0;
}
