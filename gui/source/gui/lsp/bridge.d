/**
 * Fixed D language-server bridge.
 *
 * dcad talks only to `serve-d` over stdio. The executable is resolved from
 * DCAD_LSP_EXECUTABLE, the application resource directory, then PATH. There is
 * no server discovery, plugin configuration or MCP configuration. Missing
 * serve-d is reported in the UI and the editor keeps its existing compiler
 * diagnostics.
 */
module gui.lsp.bridge;

import core.sync.mutex : Mutex;
import core.thread.osthread : Thread;
import core.time : dur;

import std.algorithm : startsWith;
import std.conv : to;
import std.file : exists;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : absolutePath, baseName, buildPath, dirName;
import std.process : Config, Pid, Redirect, environment,
                    kill, pipeProcess, wait;
import std.stdio : File, stderr;
import std.string : indexOf, split, strip, toLower;

import gui.agentcore.schema : agentField, agentStringField, agentUnsignedField;
import gui.lsp.protocol;
import gui.platform : resourceRoot;

/// Minimal transport seam. The stdio implementation owns serve-d; the memory
/// implementation is deterministic for headless tests.
interface LspChannel
{
    void send(string message);
    bool receive(ref string message);
    /// Stop the source without releasing a handle another thread may be
    /// blocked on. The bridge joins its reader before calling dispose().
    void interrupt();
    void dispose();
    void close();
}

final class LspMemoryChannel : LspChannel
{
    private Mutex mutex;
    private string[] incoming;
    private string[] outgoing;

    this()
    {
        mutex = new Mutex();
    }

    void push(string message)
    {
        synchronized (mutex) incoming ~= message;
    }

    string[] sent()
    {
        synchronized (mutex) return outgoing.dup;
    }

    void send(string message)
    {
        synchronized (mutex) outgoing ~= message;
    }

    bool receive(ref string message)
    {
        synchronized (mutex)
        {
            if (!incoming.length) return false;
            message = incoming[0];
            incoming = incoming[1 .. $];
            return true;
        }
    }

    void interrupt()
    {
        synchronized (mutex) incoming = null;
    }

    void dispose()
    {
    }

    void close()
    {
        interrupt();
    }
}

final class LspStdioChannel : LspChannel
{
    private Mutex mutex;
    private Pid pid;
    private File stdinFile;
    private File stdoutFile;
    private bool closed;

    this(Pid pid, File stdinFile, File stdoutFile)
    {
        mutex = new Mutex();
        this.pid = pid;
        this.stdinFile = stdinFile;
        this.stdoutFile = stdoutFile;
    }

    void send(string message)
    {
        synchronized (mutex)
        {
            if (closed) return;
            try
            {
                stdinFile.rawWrite(message);
                stdinFile.flush();
            }
            catch (Exception)
                closed = true;
        }
    }

    bool receive(ref string message)
    {
        char[] line;
        ulong length;
        while (true)
        {
            synchronized (mutex)
            {
                if (closed) return false;
            }
            try
            {
                if (stdoutFile.readln(line) == 0) return false;
            }
            catch (Exception)
                return false;

            auto header = strip(line);
            if (!header.length) break;

            immutable colon = indexOf(header, ':');
            if (colon < 0 || toLower(strip(header[0 .. colon])) != "content-length")
                continue;
            try length = strip(header[colon + 1 .. $]).to!ulong;
            catch (Exception) return false;
        }

        if (!length || length > 32 * 1024 * 1024) return false;
        try
        {
            auto body = stdoutFile.rawRead(new ubyte[cast(size_t) length]);
            if (body.length != length) return false;
            message = cast(string) body.idup;
            return true;
        }
        catch (Exception)
            return false;
    }

    private int[] children;

    /// serve-d starts dcd-server as a child that survives it; remember the
    /// children while serve-d is alive so they can be stopped afterwards.
    void collectChildren()
    {
        version (Posix)
        {
            import std.process : execute;
            import std.string : splitLines;
            try
            {
                auto r = execute(["pgrep", "-P", pid.osHandle.to!string]);
                foreach (line; r.output.splitLines)
                    if (line.strip.length) children ~= line.strip.to!int;
            }
            catch (Exception) {}
        }
    }

    void killChildren()
    {
        version (Posix)
        {
            import core.sys.posix.signal : posixKill = kill, SIGTERM;
            foreach (c; children) posixKill(c, SIGTERM);
            children = null;
        }
    }

    /// Wait up to `ms` for the process to exit by itself.
    void waitForExit(int ms)
    {
        import std.process : tryWait;
        foreach (_; 0 .. ms / 20)
        {
            try if (tryWait(pid).terminated) { exited = true; return; }
            catch (Exception) return;
            Thread.sleep(dur!"msecs"(20));
        }
    }

    private bool exited;

    void interrupt()
    {
        synchronized (mutex)
        {
            if (closed) return;
            closed = true;
            if (exited) goto closeStdin;
            try kill(pid); catch (Exception) { /* already exited */ }
            try wait(pid); catch (Exception) { /* already reaped */ }
        closeStdin:
            try stdinFile.close(); catch (Exception) { /* already closed */ }
        }
    }

    void dispose()
    {
        synchronized (mutex)
        {
            try stdoutFile.close(); catch (Exception) { /* already closed */ }
        }
    }

    void close()
    {
        interrupt();
        dispose();
    }
}

struct LspSnapshot
{
    bool running;
    string status;
    LspDiagnostic[] diagnostics;
    LspCompletionItem[] completions;
    /// Latest hover answer and the position it was asked for (0-based).
    string hoverText;
    long hoverLine = -1;
    long hoverCharacter = -1;
    /// Latest go-to-definition answer; `definitionSeq` changes with each one.
    LspLocation[] definitions;
    ulong definitionSeq;
}

private string searchPath(string name)
{
    version (Windows) enum separator = ";";
    else enum separator = ":";

    auto directories = split(environment.get("PATH", ""), separator);
    foreach (directory; directories)
    {
        if (!directory.length) continue;
        auto candidate = buildPath(directory, name);
        if (exists(candidate)) return candidate;
    }
    return null;
}

private string resolveServeD()
{
    auto configured = environment.get("DCAD_LSP_EXECUTABLE", "");
    if (configured.length)
    {
        if (exists(configured)) return configured;
        return searchPath(configured);
    }

    version (Windows) enum executable = "serve-d.exe";
    else enum executable = "serve-d";

    auto bundled = buildPath(resourceRoot(), executable);
    if (exists(bundled)) return bundled;
    return searchPath(executable);
}

/// Shared state owned by the GUI thread and the reader worker.
private final class LspBridgeState
{
    Mutex mutex;
    LspChannel channel;
    string projectRoot;
    ulong epoch;
    bool running;
    bool initialized;
    string status = "D language server not started";
    long nextID = 1;
    long initializeID;
    long completionID;
    long[string] versions;
    LspDiagnostic[] diagnostics;
    LspCompletionItem[] completions;

    // Request/response plumbing for blocking callers (the agent's tools).
    bool[long] waiting;
    JSONValue[long] answers;
    // Fire-and-forget requests the GUI polls: id -> "hover" | "definition".
    string[long] asyncKind;
    long[long] asyncLine;
    long[long] asyncChar;
    string hoverText;
    long hoverLine = -1;
    long hoverCharacter = -1;
    LspLocation[] definitions;
    ulong definitionSeq;
    // Diagnostics per file (absolute path) and how many times each was
    // published, so a caller can wait for a fresh answer after an edit.
    LspDiagnostic[][string] diagByPath;
    ulong[string] diagStamp;
    // Documents: opened by the editor (its text is authoritative) or by the
    // agent's disk sync (text last sent, to detect changes).
    bool[string] editorDocs;
    string[string] syncedText;

    this()
    {
        mutex = new Mutex();
    }

    bool isCurrent(ulong candidate)
    {
        synchronized (mutex) return epoch == candidate && running;
    }

    void markStopped(ulong candidate, string reason)
    {
        synchronized (mutex)
        {
            if (epoch != candidate) return;
            running = false;
            status = reason;
        }
    }

    void process(ulong candidate, JSONValue message)
    {
        synchronized (mutex)
        {
            if (epoch != candidate || !running || channel is null) return;

            auto method = agentStringField(message, "method");
            auto id = cast(long) agentUnsignedField(message, "id");
            auto result = agentField(message, "result");
            auto error = agentField(message, "error");

            if (method == "textDocument/publishDiagnostics")
            {
                diagnostics = parseLspDiagnostics(message);
                immutable diagPath = lspURIToPath(
                    agentStringField(agentField(message, "params"), "uri"));
                import gui.debuglog : dlog;
                diagByPath[diagPath] = diagnostics.dup;
                ++diagStamp[diagPath];
                status = "serve-d: " ~ diagnostics.length.to!string
                       ~ " diagnostic(s)";
                return;
            }

            // Server-initiated requests must get a reply or serve-d stalls.
            if (method.length && id)
            {
                JSONValue reply;
                bool replyReady;
                if (method == "workspace/configuration")
                {
                    JSONValue[] values = [JSONValue.emptyObject];
                    reply = lspResponse(id, JSONValue(values));
                    replyReady = true;
                }
                else if (method == "client/registerCapability")
                {
                    reply = lspResponse(id, JSONValue.init);
                    replyReady = true;
                }
                if (replyReady) channel.send(encodeLspMessage(reply));
                return;
            }

            if (id && id in waiting)
            {
                answers[id] = message;
                waiting.remove(id);
                return;
            }

            if (id && id in asyncKind)
            {
                immutable kind = asyncKind[id];
                immutable line = asyncLine[id];
                immutable character = asyncChar[id];
                asyncKind.remove(id); asyncLine.remove(id); asyncChar.remove(id);
                if (kind == "hover")
                {
                    hoverText = error.type == JSONType.null_
                        ? parseLspHover(message) : null;
                    hoverLine = line;
                    hoverCharacter = character;
                }
                else if (kind == "definition")
                {
                    definitions = error.type == JSONType.null_
                        ? parseLspLocations(message) : null;
                    ++definitionSeq;
                }
                return;
            }

            if (id && id == initializeID && result.type != JSONType.null_)
            {
                channel.send(encodeLspMessage(lspInitialized()));
                channel.send(encodeLspMessage(lspDidChangeConfiguration()));
                initialized = true;
                status = "serve-d ready";
                return;
            }

            if (id && id == completionID)
            {
                if (error.type != JSONType.null_)
                {
                    completions = null;
                    status = "serve-d completion failed";
                }
                else
                {
                    completions = parseLspCompletions(message);
                    status = completions.length
                        ? "serve-d: completion available"
                        : "serve-d: no completions";
                }
                completionID = 0;
            }
        }
    }
}

/// Reads serve-d stdout on its own thread. All GUI-owned state is copied into
/// LspBridgeState, never touched directly by the worker.
private final class LspReaderState
{
    LspBridgeState state;
    LspChannel channel;
    ulong epoch;

    this(LspBridgeState state, LspChannel channel, ulong epoch)
    {
        this.state = state;
        this.channel = channel;
        this.epoch = epoch;
    }

    void run()
    {
        while (state.isCurrent(epoch))
        {
            string message;
            bool received;
            try received = channel.receive(message);
            catch (Exception)
            {
                state.markStopped(epoch, "serve-d reader failed");
                return;
            }
            if (!received)
            {
                Thread.sleep(dur!"msecs"(5));
                if (!state.isCurrent(epoch)) return;
                if (cast(LspStdioChannel) channel !is null)
                {
                    state.markStopped(epoch, "serve-d exited");
                    return;
                }
                continue;
            }
            JSONValue decoded;
            try decoded = parseJSON(message);
            catch (Exception) continue;
            state.process(epoch, decoded);
        }
    }
}

final class DLspBridge
{
    private LspBridgeState state;
    private Thread reader;
    private LspChannel injectedChannel;

    /// Inject a channel for tests. Production uses the fixed stdio bridge.
    this(LspChannel injected = null)
    {
        state = new LspBridgeState();
        injectedChannel = injected;
    }

    /// Fail-soft start. Returns false when serve-d is not available.
    bool start(string projectRoot)
    {
        bool wasRunning;
        synchronized (state.mutex) wasRunning = state.running;
        if (wasRunning) shutdown();

        auto channel = injectedChannel;
        if (channel !is null)
            injectedChannel = null;
        else
        {
            auto executable = resolveServeD();
            if (!executable.length)
            {
                synchronized (state.mutex)
                    state.status = "serve-d not found - compiler diagnostics "
                        ~ "only (install: mise run install-serve-d)";
                return false;
            }

            auto args = [executable];
            try
            {
                // serve-d and the DCD server print a lot to stderr (parse
                // errors in library sources); keep that out of the terminal
                // unless DCAD_LSP_STDERR=1.
                import std.process : pipe, spawnProcess;
                auto toServer = pipe();
                auto fromServer = pipe();
                version (Windows) enum devNull = "NUL";
                else enum devNull = "/dev/null";
                auto errFile = environment.get("DCAD_LSP_STDERR", "") == "1"
                    ? stderr : File(devNull, "w");
                auto pid = spawnProcess(args, toServer.readEnd,
                    fromServer.writeEnd, errFile, environment.toAA(),
                    Config.none, absolutePath(projectRoot));
                toServer.readEnd.close();
                fromServer.writeEnd.close();
                channel = new LspStdioChannel(pid, toServer.writeEnd,
                                              fromServer.readEnd);
            }
            catch (Exception e)
            {
                synchronized (state.mutex)
                    state.status = "serve-d failed to start: " ~ e.msg;
                return false;
            }
        }

        ulong epoch;
        synchronized (state.mutex)
        {
            state.channel = channel;
            state.projectRoot = absolutePath(projectRoot);
            state.diagnostics = null;
            state.completions = null;
            state.versions = null;
            state.initialized = false;
            state.waiting = null;
            state.answers = null;
            state.asyncKind = null;
            state.diagByPath = null;
            state.diagStamp = null;
            state.editorDocs = null;
            state.syncedText = null;
            state.hoverText = null;
            state.definitions = null;
            ++state.epoch;
            epoch = state.epoch;
            state.running = true;
            state.status = "serve-d starting";
            state.initializeID = state.nextID++;
            channel.send(encodeLspMessage(
                lspInitialize(state.initializeID,
                              lspPathToURI(state.projectRoot))));
        }

        auto workerState = new LspReaderState(state, channel, epoch);
        reader = new Thread(&workerState.run);
        reader.isDaemon = true;
        reader.start();
        return true;
    }

    private string documentURI(string path)
    {
        synchronized (state.mutex)
        {
            if (!state.projectRoot.length) return lspPathToURI(absolutePath(path));
            return lspPathToURI(absolutePath(buildPath(state.projectRoot, path)));
        }
    }

    private long bumpVersion(string uri)
    {
        synchronized (state.mutex)
        {
            auto found = uri in state.versions;
            if (found !is null) return ++(*found);
            state.versions[uri] = 1;
            return 1;
        }
    }

    private void sendMessage(JSONValue message)
    {
        synchronized (state.mutex)
        {
            if (state.channel !is null && state.running)
                state.channel.send(encodeLspMessage(message));
        }
    }

    void openDocument(string path, string text)
    {
        auto uri = documentURI(path);
        bool agentHadIt;
        synchronized (state.mutex)
        {
            state.editorDocs[uri] = true;
            agentHadIt = (uri in state.syncedText) !is null;
            state.syncedText.remove(uri);
        }
        // Already open on the server through the agent's disk sync: a second
        // didOpen would break the protocol, so continue with a change.
        if (agentHadIt)
            sendMessage(lspDidChange(uri, text, bumpVersion(uri)));
        else
            sendMessage(lspDidOpen(uri, text, bumpVersion(uri)));
    }

    void changeDocument(string path, string text)
    {
        auto uri = documentURI(path);
        synchronized (state.mutex) state.editorDocs[uri] = true;
        sendMessage(lspDidChange(uri, text, bumpVersion(uri)));
    }

    void saveDocument(string path, string text)
    {
        sendMessage(lspDidSave(documentURI(path), text));
    }

    void closeDocument(string path)
    {
        auto uri = documentURI(path);
        synchronized (state.mutex)
        {
            state.editorDocs.remove(uri);
            state.syncedText.remove(uri);
        }
        sendMessage(lspDidClose(uri));
    }

    void requestCompletion(string path, long line, long character)
    {
        long id;
        synchronized (state.mutex)
        {
            if (!state.running || state.channel is null) return;
            id = state.nextID++;
            state.completionID = id;
            state.completions = null;
            state.status = "serve-d: completion requested";
        }
        sendMessage(lspCompletion(id, documentURI(path),
                                  LspPosition(line, character)));
    }

    // ---- Editor queries: asynchronous, answers arrive through drain() ----

    private void sendAsync(string kind, string path, long line, long character,
                           JSONValue delegate(long id, string uri) build)
    {
        long id;
        synchronized (state.mutex)
        {
            if (!state.running || state.channel is null) return;
            id = state.nextID++;
            state.asyncKind[id] = kind;
            state.asyncLine[id] = line;
            state.asyncChar[id] = character;
        }
        sendMessage(build(id, documentURI(path)));
    }

    void requestHover(string path, long line, long character)
    {
        sendAsync("hover", path, line, character, (id, uri) =>
            lspPositionRequest(id, "textDocument/hover", uri,
                               LspPosition(line, character)));
    }

    void requestDefinition(string path, long line, long character)
    {
        sendAsync("definition", path, line, character, (id, uri) =>
            lspPositionRequest(id, "textDocument/definition", uri,
                               LspPosition(line, character)));
    }

    // ---- Agent queries: blocking, run on the agent's thread ----

    /// True once serve-d has answered `initialize`.
    bool ready()
    {
        synchronized (state.mutex)
            return state.running && state.initialized;
    }

    string status()
    {
        synchronized (state.mutex) return state.status;
    }

    bool running()
    {
        synchronized (state.mutex) return state.running;
    }

    /// Send a request and wait for its answer. Returns JSONValue.init on
    /// timeout or when the server is not running.
    JSONValue request(JSONValue delegate(long id) build, int timeoutMs = 8000)
    {
        // serve-d answers nothing before `initialize` has completed.
        foreach (_; 0 .. 1000)
        {
            if (ready() || !running()) break;
            Thread.sleep(dur!"msecs"(10));
        }
        long id;
        synchronized (state.mutex)
        {
            if (!state.running || state.channel is null || !state.initialized)
                return JSONValue.init;
            id = state.nextID++;
            state.waiting[id] = true;
        }
        sendMessage(build(id));
        immutable limit = timeoutMs / 5;
        foreach (_; 0 .. limit)
        {
            synchronized (state.mutex)
            {
                if (auto a = id in state.answers)
                {
                    auto answer = *a;
                    state.answers.remove(id);
                    return answer;
                }
                if (!state.running) break;
            }
            Thread.sleep(dur!"msecs"(5));
        }
        synchronized (state.mutex)
        {
            state.waiting.remove(id);
            state.answers.remove(id);
        }
        return JSONValue.init;
    }

    /// Make the server see the file as it is on disk (agent edits go to disk).
    /// Files the editor has open are left alone: the editor's text wins.
    /// Returns "" when synced, otherwise a reason; sets `changed` when the
    /// server was told about new content.
    string syncFromDisk(string path, out bool changed)
    {
        changed = false;
        import std.file : readText;
        auto uri = documentURI(path);
        string text;
        try text = readText(absolutePath(
            state.projectRoot.length ? buildPath(state.projectRoot, path) : path));
        catch (Exception e) return "cannot read " ~ path ~ ": " ~ e.msg;
        bool known, edited;
        synchronized (state.mutex)
        {
            if (!state.running) return "serve-d is not running";
            edited = (uri in state.editorDocs) !is null;
            if (edited) return "";
            auto prev = uri in state.syncedText;
            known = prev !is null;
            if (known && *prev == text) return "";
            state.syncedText[uri] = text;
        }
        changed = true;
        if (known) sendMessage(lspDidChange(uri, text, bumpVersion(uri)));
        else sendMessage(lspDidOpen(uri, text, bumpVersion(uri)));
        // serve-d lints (syntax errors, style) when a file is saved.
        sendMessage(lspDidSave(uri, text));
        return "";
    }

    /// Diagnostics for `path` after syncing the file from disk. Waits up to
    /// `waitMs` for serve-d to publish (it analyses after a short delay).
    LspDiagnostic[] diagnosticsFor(string path, out bool fresh, int waitMs = 10000)
    {
        fresh = false;
        auto full = state.projectRoot.length
            ? absolutePath(buildPath(state.projectRoot, path)) : absolutePath(path);
        ulong before;
        synchronized (state.mutex) before = state.diagStamp.get(full, 0);
        bool changed;
        syncFromDisk(path, changed);
        immutable needFresh = changed || before == 0;
        // serve-d publishes more than once per change (parser, then linter):
        // wait for the first fresh publish, then until it has been quiet.
        ulong last = before;
        int quiet;
        bool sawFresh = !needFresh;
        foreach (_; 0 .. waitMs / 20)
        {
            synchronized (state.mutex)
            {
                immutable now = state.diagStamp.get(full, 0);
                if (now != last) { last = now; quiet = 0; sawFresh = true; }
                else if (sawFresh && ++quiet >= 75)     // 1.5 s without news
                {
                    fresh = true;
                    return state.diagByPath.get(full, null).dup;
                }
                if (!state.running) break;
            }
            Thread.sleep(dur!"msecs"(20));
        }
        fresh = sawFresh;
        synchronized (state.mutex) return state.diagByPath.get(full, null).dup;
    }

    /// Every file the server has published diagnostics for (non-empty only).
    LspDiagnostic[][string] allDiagnostics()
    {
        LspDiagnostic[][string] copy;
        synchronized (state.mutex)
            foreach (path, list; state.diagByPath)
                if (list.length) copy[path] = list.dup;
        return copy;
    }

    string projectRoot()
    {
        synchronized (state.mutex) return state.projectRoot;
    }

    LspLocation[] definitionOf(string path, long line, long character)
    {
        bool changed;
        syncFromDisk(path, changed);
        auto uri = documentURI(path);
        auto answer = request((id) => lspPositionRequest(
            id, "textDocument/definition", uri, LspPosition(line, character)));
        return parseLspLocations(answer);
    }

    LspLocation[] referencesOf(string path, long line, long character)
    {
        bool changed;
        syncFromDisk(path, changed);
        auto uri = documentURI(path);
        auto answer = request((id) => lspPositionRequest(
            id, "textDocument/references", uri, LspPosition(line, character),
            true), 15000);
        return parseLspLocations(answer);
    }

    string hoverOf(string path, long line, long character)
    {
        bool changed;
        syncFromDisk(path, changed);
        auto uri = documentURI(path);
        auto answer = request((id) => lspPositionRequest(
            id, "textDocument/hover", uri, LspPosition(line, character)));
        return parseLspHover(answer);
    }

    LspSymbol[] symbolsOf(string path)
    {
        bool changed;
        syncFromDisk(path, changed);
        auto uri = documentURI(path);
        auto answer = request((id) => lspDocumentSymbolRequest(id, uri));
        return parseLspSymbols(answer, absolutePath(
            state.projectRoot.length ? buildPath(state.projectRoot, path) : path));
    }

    LspSymbol[] workspaceSymbols(string query)
    {
        auto answer = request((id) => lspWorkspaceSymbolRequest(id, query));
        return parseLspSymbols(answer);
    }

    /// Copy worker-produced state onto the GUI thread.
    void drain(ref LspSnapshot destination)
    {
        synchronized (state.mutex)
        {
            destination.running = state.running;
            destination.status = state.status;
            destination.diagnostics = state.diagnostics.dup;
            destination.completions = state.completions.dup;
            destination.hoverText = state.hoverText;
            destination.hoverLine = state.hoverLine;
            destination.hoverCharacter = state.hoverCharacter;
            destination.definitions = state.definitions.dup;
            destination.definitionSeq = state.definitionSeq;
        }
    }

    void shutdown()
    {
        LspChannel channel;
        Thread worker;
        synchronized (state.mutex)
        {
            ++state.epoch;
            state.running = false;
            channel = state.channel;
            state.channel = null;
            state.status = "D language server stopped";
            worker = reader;
            reader = null;
        }
        // Ask serve-d to quit: it then stops its DCD server too. Killing it
        // outright would leave dcd-server running.
        if (channel !is null)
        {
            auto stdio = cast(LspStdioChannel) channel;
            if (stdio !is null)
            {
                long id;
                synchronized (state.mutex) id = state.nextID++;
                stdio.collectChildren();
                channel.send(encodeLspMessage(lspShutdown(id)));
                channel.send(encodeLspMessage(lspExit()));
                stdio.waitForExit(1500);
            }
        }
        // Stop the process and unblock the reader before touching the stdout
        // handle, then join so no worker outlives the bridge.
        if (channel !is null) channel.interrupt();
        if (auto stdio = cast(LspStdioChannel) channel) stdio.killChildren();
        if (worker !is null) worker.join();
        if (channel !is null) channel.dispose();
    }
}
