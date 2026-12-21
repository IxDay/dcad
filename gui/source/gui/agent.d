/**
 * Agent tab bridge.
 *
 * This module is now a compatibility façade: the legacy installed-CLI path is
 * still here for the transition, while the embedded Big Pickle port lives in
 * gui.agentcore.* modules. The replacement keeps all model/tool work off the GUI
 * thread and drains events once per frame.
 *
 * Project history is stored in <project>/.dcad/history.jsonl and agent config
 * in <project>/.dcad/config.toml. The installed OpenCode auth store is never
 * read.
 */
module gui.agent;

public import gui.agentcore.messages : AgentMessage, AgentRole;
public import gui.agentcore.events : AgentEvent, AgentEventType,
                                agentToolArgument, agentToolSentence,
                                decodeAgentEvent, projectAgentEvent;
public import gui.agentcore.history : AgentHistoryEntry, appendAgentHistory,
                                PromptHistory, promptHistoryEntries,
                                readAgentHistory, writeAgentHistorySnapshot;
public import gui.agentcore.conversation : agentConversationSessions,
                                latestAgentConversationSession,
                                readAgentConversation, writeAgentConversation,
                                compactConversation, contextStats, ContextStats,
                                formatTokens;
public import gui.agentcore.llm : AgentChatMessage, AgentCompletionChunk,
                                AgentModelInfo, agentModelName, bigPickleModel,
                                chatCompletionsURL, freeAgentModelHelp,
                                freeAgentModelIndex, freeAgentModels,
                                isAgentStreamDone,
                                isFreeAgentModel, makeChatRequest,
                                parseChatCompletionChunk;
public import gui.agentcore.credentials : AgentCredential, AgentCredentials,
                                defaultAgentBaseURL, publicAgentAPIKey;
public import gui.agentcore.sse : AgentSSEEvent, AgentSSEParser;
public import gui.agentcore.paths : agentConfigDir, agentHistoryDir;
public import gui.agentcore.transport : AgentHTTPRequest, AgentHTTPResult,
                                AgentMemoryTransport, AgentTransport,
                                AgentUnavailableTransport;
public import gui.agentcore.permissions : AgentPermissionDecision,
                                AgentPermissionEffect, AgentPermissionReply,
                                AgentPermissionRequest, AgentPermissionRule,
                                AgentPermissions;
public import gui.agentcore.tools : AgentSubagentRunner, AgentTool,
                                AgentToolRegistry;
public import gui.agentcore.runner : AgentPermissionApprover,
                                AgentSessionRunner, defaultAgentMaxSteps,
                                defaultSubagentMaxSteps;
public import gui.agentcore.patches : AgentFileDiff, AgentPatchSet,
                                AgentPatchStore, revertEventData;
public import gui.agentcore.schema : AgentFinishReason, AgentModelRef,
                                AgentPromptInput, AgentSessionInfo,
                                AgentToolCall, AgentToolState, agentBoolField,
                                agentField, agentStringField,
                                normalizeFinishReason, parseAgentSessionInfo,
                                parseAgentPromptInput;

import gui.agentcore.runner : agentSystemPrompt;
import gui.debuglog : dlog, debugState;
import gui.agentcore.paths : agentAppCacheDir, agentHistoryPath;
import gui.agentcore.credentials : AgentCredentials;
public import gui.agentcore.console_auth : AgentConsoleAuth, AgentConsoleTokens,
                                    AgentDeviceCode, AgentTokenPoll,
                                    AgentTokenPollResult;
import gui.agentcore.native_transport : AgentNativeTransport;
import gui.agentcore.permissions : AgentPermissions;
import gui.agentcore.runner : AgentSessionRunner;
import gui.agentcore.tools : AgentToolRegistry;
import gui.agentcore.transport : AgentTransport;
import std.algorithm : min, startsWith;
import std.algorithm.searching : canFind;
import core.sync.mutex : Mutex;
import core.thread.osthread : Thread;
import core.time : dur;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, mkdirRecurse, readText, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.random : uniform;
import std.process : Config, Pid, Redirect, environment, pipeProcess,
                     wait, kill;
import std.stdio : File;
import std.string : indexOf, splitLines, strip;

/// Messages sent from the CLI reader thread to the GUI thread.
private struct AgentPipeLine
{
    ulong generation;
    string text;
}

private struct AgentProcessDone
{
    ulong generation;
    int code;
    string error;
}

/// Events emitted by the embedded runner, tagged so stale work is discarded.
private struct AgentCoreEvent
{
    ulong generation;
    AgentEvent event;
}

private struct AgentCoreDone
{
    ulong generation;
    string error;
    /// Structured conversation after the turn, for project persistence and
    /// replay on the next prompt.
    AgentChatMessage[] conversation;
}

/// Device-login progress from the worker to the GUI thread.
private struct AgentLoginEvent
{
    ulong generation;
    string kind;      // "code", "success", "refreshed", "error"
    string url;
    string code;
    string error;
    string access;
    string refresh;
    string orgID;
    long expiresAt;
}

final class AgentCancelToken
{
    private Mutex mutex;
    private bool cancelled;

    this()
    {
        mutex = new Mutex();
    }

    void cancel()
    {
        synchronized (mutex) cancelled = true;
    }

    bool isCancelled()
    {
        synchronized (mutex) return cancelled;
    }
}

/// Thread-safe mailbox between workers and the GUI thread.
private final class AgentChannel
{
    private Mutex mutex;
    private AgentPipeLine[] lines;
    private AgentProcessDone[] results;
    private AgentCoreEvent[] coreEvents;
    private AgentCoreDone[] coreResults;
    private AgentLoginEvent[] loginEvents;

    this()
    {
        mutex = new Mutex();
    }

    void pushLine(ulong generation, string text)
    {
        synchronized (mutex)
            lines ~= AgentPipeLine(generation, text);
    }

    void pushDone(ulong generation, int code, string error)
    {
        synchronized (mutex)
            results ~= AgentProcessDone(generation, code, error);
    }

    void pushEvent(ulong generation, AgentEvent event)
    {
        dlog("agent event: %s", event.type);
        synchronized (mutex)
            coreEvents ~= AgentCoreEvent(generation, event);
    }

    void pushCoreDone(ulong generation, string error,
                      AgentChatMessage[] conversation = null)
    {
        synchronized (mutex)
            coreResults ~= AgentCoreDone(generation, error, conversation);
    }

    void pushLogin(ulong generation, string kind, string url, string code,
                   string error, AgentConsoleTokens tokens)
    {
        synchronized (mutex)
            loginEvents ~= AgentLoginEvent(generation, kind, url, code, error,
                                           tokens.accessToken,
                                           tokens.refreshToken,
                                           tokens.orgID,
                                           tokens.expiresAt);
    }

    void takeLogin(ref AgentLoginEvent[] outEvents)
    {
        synchronized (mutex)
        {
            outEvents = loginEvents;
            loginEvents = null;
        }
    }

    void take(ref AgentPipeLine[] outLines, ref AgentProcessDone[] outResults)
    {
        synchronized (mutex)
        {
            outLines = lines;
            outResults = results;
            lines = null;
            results = null;
        }
    }

    void takeCore(ref AgentCoreEvent[] outEvents,
                  ref AgentCoreDone[] outResults)
    {
        synchronized (mutex)
        {
            outEvents = coreEvents;
            outResults = coreResults;
            coreEvents = null;
            coreResults = null;
        }
    }
}

/// Owns the child's output handle on the reader thread. Keeping it in a class
/// instance avoids capturing a stack local that vanishes when send() returns.
private final class AgentWorkerState
{
    File output;
    Pid pid;
    ulong generation;
    AgentChannel channel;

    this(File output, Pid pid, ulong generation, AgentChannel channel)
    {
        this.output = output;
        this.pid = pid;
        this.generation = generation;
        this.channel = channel;
    }

    void run()
    {
        try
        {
            foreach (line; output.byLine())
                channel.pushLine(generation, line.idup);
            channel.pushDone(generation, wait(pid), null);
        }
        catch (Exception e)
            channel.pushDone(generation, -1, e.msg);
    }
}

/// Runs the embedded session core entirely off the GUI thread.
private final class AgentCoreWorkerState
{
    AgentSessionRunner runner;
    AgentTransport transport;
    AgentCredential credential;
    AgentPermissions permissions;
    string projectRoot;
    string sessionId;
    string prompt;
    string activeFile;
    ulong generation;
    AgentChannel channel;
    AgentCancelToken token;
    /// Prior structured conversation, replayed for multi-turn context.
    AgentChatMessage[] history;
    /// Updated by the runner with the conversation after this turn.
    AgentChatMessage[] conversation;

    this(AgentSessionRunner runner, AgentTransport transport,
         AgentCredential credential, AgentPermissions permissions,
         string projectRoot, string sessionId, string prompt, string activeFile,
         ulong generation, AgentChannel channel, AgentCancelToken token,
         AgentChatMessage[] history = null)
    {
        this.runner = runner;
        this.transport = transport;
        this.credential = credential;
        this.permissions = permissions;
        this.projectRoot = projectRoot;
        this.sessionId = sessionId;
        this.prompt = prompt;
        this.activeFile = activeFile;
        this.generation = generation;
        this.channel = channel;
        this.token = token;
        this.history = history;
    }

    /// Child session used by the `subagent` tool. It cannot spawn further
    /// subagents and only forwards useful transcript events to the UI.
    string runSubagent(string task, string activeFile,
                       scope void delegate(AgentEvent) emit,
                       scope bool delegate() cancelled)
    {
        auto childID = makeSessionId();
        auto childTools = new AgentToolRegistry();
        immutable childSteps = credential.maxSteps
            ? min(credential.maxSteps, defaultSubagentMaxSteps)
            : defaultSubagentMaxSteps;
        auto childRunner = new AgentSessionRunner(
            transport, childTools, permissions, credential,
            projectRoot, childID, childSteps, "subagent-" ~ childID);

        string answer;
        void collect(AgentEvent event)
        {
            // Child sessions reuse ids such as "a1" and "call_1". Tag forwarded
            // events with the child session so their transcript messages and
            // activity rows stay separate from the parent's.
            auto tagged = event;
            tagged.parentID = childID;
            final switch (event.type)
            {
                case AgentEventType.textDelta:
                    answer ~= event.delta;
                    channel.pushEvent(generation, tagged);
                    break;
                case AgentEventType.toolCalled:
                case AgentEventType.toolProgress:
                case AgentEventType.toolSuccess:
                case AgentEventType.toolFailed:
                    channel.pushEvent(generation, tagged);
                    break;
                case AgentEventType.serverConnected:
                case AgentEventType.executionStarted:
                case AgentEventType.executionSucceeded:
                case AgentEventType.executionFailed:
                case AgentEventType.executionInterrupted:
                case AgentEventType.stepStarted:
                case AgentEventType.stepFirstToken:
                case AgentEventType.stepStreamed:
                case AgentEventType.stepEnded:
                case AgentEventType.stepFailed:
                case AgentEventType.retrying:
                case AgentEventType.reasoningDelta:
                case AgentEventType.toolInputStarted:
                case AgentEventType.toolInputDelta:
                case AgentEventType.toolInputEnded:
                case AgentEventType.permissionAsked:
                case AgentEventType.permissionReplied:
                case AgentEventType.sessionIdle:
                case AgentEventType.revertStaged:
                case AgentEventType.revertCleared:
                case AgentEventType.revertCommitted:
                case AgentEventType.unknown:
                    break;
            }
        }
        AgentChatMessage[] childConversation;
        childRunner.run(task, activeFile, &collect, cancelled,
                        delegate(AgentPermissionRequest) { return true; },
                        null, &childConversation,
                        delegate(AgentChatMessage[] snapshot) {
                            try
                                writeAgentConversation(projectRoot, childID,
                                                       snapshot);
                            catch (Exception) { }
                        });
        try
            writeAgentConversation(projectRoot, childID, childConversation);
        catch (Exception) { }
        return answer.length ? answer : "subagent completed without text";
    }

    void run()
    {
        try
        {
            if (credential.needsRefresh(Clock.currTime().toUnixTime()))
            {
                auto auth = new AgentConsoleAuth(transport);
                auto refreshed = auth.refresh(credential.refreshToken);
                if (refreshed.kind == AgentTokenPoll.success)
                {
                    credential.accessToken = refreshed.tokens.accessToken;
                    credential.refreshToken = refreshed.tokens.refreshToken;
                    credential.expiresAt = refreshed.tokens.expiresAt;
                    if (refreshed.tokens.orgID.length)
                        credential.orgID = refreshed.tokens.orgID;
                    runner.setCredential(credential);
                    channel.pushLogin(generation, "refreshed", "", "", "",
                                      refreshed.tokens);
                }
                else if (refreshed.kind == AgentTokenPoll.failed)
                {
                    if (refreshed.error.canFind("invalid_grant"))
                    {
                        // The account signed out; drop the dead tokens and
                        // fall back to the saved key or the public tier.
                        credential.accessToken = null;
                        credential.refreshToken = null;
                        credential.expiresAt = 0;
                        credential.orgID = null;
                        runner.setCredential(credential);
                        channel.pushLogin(generation, "expired", "", "",
                                          refreshed.error,
                                          AgentConsoleTokens.init);
                    }
                    else
                        channel.pushLogin(generation, "refresh_failed", "", "",
                                          refreshed.error,
                                          AgentConsoleTokens.init);
                }
            }
            runner.run(prompt, activeFile,
                delegate(AgentEvent event) {
                    channel.pushEvent(generation, event);
                },
                delegate() { return token.isCancelled(); },
                delegate(AgentPermissionRequest) { return true; },
                history, &conversation,
                delegate(AgentChatMessage[] snapshot) {
                    // Write from the worker so a long turn is recoverable even
                    // if the GUI is closed before the final event arrives.
                    try
                        writeAgentConversation(projectRoot, sessionId, snapshot);
                    catch (Exception)
                    {
                        // The final GUI-thread write below can still succeed.
                    }
                });
            channel.pushCoreDone(generation, null, conversation);
        }
        catch (Exception e)
            channel.pushCoreDone(generation, e.msg, conversation);
    }
}

/// Runs the OpenCode Console device login off the GUI thread.
private final class AgentLoginWorkerState
{
    AgentTransport transport;
    ulong generation;
    AgentChannel channel;
    AgentCancelToken token;

    this(AgentTransport transport, ulong generation, AgentChannel channel,
         AgentCancelToken token)
    {
        this.transport = transport;
        this.generation = generation;
        this.channel = channel;
        this.token = token;
    }

    void run()
    {
        try
        {
            auto auth = new AgentConsoleAuth(transport);
            auto device = auth.startDevice(delegate() {
                return token.isCancelled();
            });
            if (!device.valid)
            {
                channel.pushLogin(generation, "error", "", "",
                    "Could not start the OpenCode login flow",
                    AgentConsoleTokens.init);
                return;
            }

            channel.pushLogin(generation, "code", device.verificationURL,
                              device.userCode, "", AgentConsoleTokens.init);

            immutable deadline = Clock.currTime().toUnixTime() + device.expiresIn;
            int wait = device.interval;
            while (!token.isCancelled() &&
                   Clock.currTime().toUnixTime() < deadline)
            {
                Thread.sleep(dur!"seconds"(wait));
                if (token.isCancelled()) break;
                auto result = auth.poll(device.deviceCode, delegate() {
                    return token.isCancelled();
                });
                final switch (result.kind)
                {
                    case AgentTokenPoll.pending:
                        break;
                    case AgentTokenPoll.slowDown:
                        wait += 5;
                        break;
                    case AgentTokenPoll.success:
                        channel.pushLogin(generation, "success", "", "", "",
                                          result.tokens);
                        return;
                    case AgentTokenPoll.failed:
                        channel.pushLogin(generation, "error", "", "",
                                          result.error,
                                          AgentConsoleTokens.init);
                        return;
                }
            }
            if (!token.isCancelled())
                channel.pushLogin(generation, "error", "", "",
                    "The login code expired. Run /login again.",
                    AgentConsoleTokens.init);
        }
        catch (Exception e)
        {
            channel.pushLogin(generation, "error", "", "", e.msg,
                              AgentConsoleTokens.init);
        }
    }
}

private ulong fnv1a(string text)
{
    ulong hash = 14_695_981_039_346_656_037UL;
    foreach (ubyte c; text)
    {
        hash ^= c;
        hash *= 1_099_511_628_211UL;
    }
    return hash;
}

private string hex(ulong value)
{
    enum digits = "0123456789abcdef";
    char[16] outBuf = void;
    foreach (i; 0 .. 16)
        outBuf[15 - i] = digits[(value >> (i * 4)) & 0xf];
    return outBuf.idup;
}

/// App-cache location for transitional CLI state. Project config now lives in
/// `<project>/.dcad/config.toml`.
string agentCacheDir()
{
    return agentAppCacheDir();
}

/// Project-owned transcript location used by the embedded agent core.
string agentHistoryFilePath(string projectRoot)
{
    return agentHistoryPath(projectRoot);
}

private string agentCachePath(string projectRoot)
{
    return buildPath(agentCacheDir(), hex(fnv1a(projectRoot)) ~ ".json");
}

/// Session identifiers must keep the shape the official client sends. The
/// free gateway decodes the creation time from the first 12 hex characters
/// (a bitwise complement of the millisecond timestamp, shifted left by 12);
/// an unrecognised prefix is refused as "free usage limit reached" even when
/// the request is otherwise identical. The remaining 14 characters are
/// base62 randomness, matching `SessionID` in OpenCode 2.4.
string makeSessionId()
{
    enum base62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    enum hexDigits = "0123456789abcdef";

    immutable unixMs = cast(ulong) Clock.currTime().toUnixTime() * 1000;
    immutable packed = (unixMs << 12) | 1;
    immutable flipped = ~packed;

    char[26] suffix = void;
    foreach (i; 0 .. 6)
    {
        immutable b = cast(uint) ((flipped >> (40 - i * 8)) & 0xff);
        suffix[i * 2] = hexDigits[b >> 4];
        suffix[i * 2 + 1] = hexDigits[b & 0xf];
    }
    foreach (i; 12 .. 26)
        suffix[i] = base62[uniform(0, 62)];

    return "ses_" ~ suffix[].idup;
}

/// Whether `id` has the shape the official client (and thus the free
/// gateway) expects. Legacy `ses_dcad_*` ids are replaced on load.
bool isOfficialSessionId(string id)
{
    if (id.length != 30 || !id.startsWith("ses_")) return false;
    foreach (char c; id[4 .. 16])
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
            return false;
    foreach (char c; id[16 .. $])
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
              (c >= 'a' && c <= 'z')))
            return false;
    return true;
}

private JSONValue jsonField(JSONValue value, string key)
{
    if (value.type == JSONType.object)
    {
        if (auto found = key in value.object)
            return *found;
    }
    return JSONValue.init;
}

private string jsonText(JSONValue value)
{
    if (value.type == JSONType.null_) return null;
    return value.type == JSONType.string ? value.str : value.toString();
}

private string jsonFieldText(JSONValue value, string key)
{
    return jsonText(jsonField(value, key));
}

private void appendMessage(ref AgentMessage[] messages, AgentMessage message)
{
    messages ~= message;
    if (messages.length > 500)
        messages = messages[$ - 500 .. $];
}

private string truncate(string text, size_t limit)
{
    return text.length > limit ? text[0 .. limit] ~ "..." : text;
}

private string roleName(AgentRole role)
{
    final switch (role)
    {
        case AgentRole.user:      return "user";
        case AgentRole.assistant: return "assistant";
        case AgentRole.tool:      return "tool";
        case AgentRole.error:     return "error";
        case AgentRole.status:    return "status";
    }
}

private AgentRole parseRole(string name)
{
    switch (name)
    {
        case "user":      return AgentRole.user;
        case "assistant": return AgentRole.assistant;
        case "tool":      return AgentRole.tool;
        case "error":     return AgentRole.error;
        default:          return AgentRole.status;
    }
}

/**
 * Decode one JSON line from `opencode run --format json`.
 *
 * Assistant text arrives in small deltas carrying a stable part id; consecutive
 * deltas for the same part are coalesced into one transcript entry. Non-JSON
 * output is kept as a status line so CLI diagnostics remain visible.
 */
bool decodeAgentLine(string line, ref AgentMessage[] messages, ref string status)
{
    line = line.strip();
    if (!line.length) return false;

    try
    {
        auto event = parseJSON(line);
        immutable kind = jsonFieldText(event, "type");

        if (kind == "text" || kind == "reasoning")
        {
            auto part = jsonField(event, "part");
            immutable delta = jsonFieldText(part, "text");
            if (!delta.length) return true;
            immutable key = jsonFieldText(part, "id");
            if (messages.length && messages[$ - 1].role == AgentRole.assistant &&
                messages[$ - 1].key == key && key.length)
                messages[$ - 1].text ~= delta;
            else
                appendMessage(messages, AgentMessage(AgentRole.assistant, delta, key));
            messages[$ - 1].reasoning = kind == "reasoning";
            status = "Agent working...";
            return true;
        }

        if (kind == "tool_use")
        {
            auto part = jsonField(event, "part");
            auto state = jsonField(part, "state");
            immutable title = jsonFieldText(state, "title");
            immutable rawTool = jsonFieldText(part, "tool");
            immutable tool = rawTool.length
                ? rawTool : (title.length ? title : "tool");
            immutable stateText = jsonFieldText(state, "status");
            auto detail = stateText == "error"
                ? jsonFieldText(state, "error") : jsonFieldText(state, "output");
            if (!detail.length) detail = jsonText(jsonField(state, "input"));
            immutable input = jsonField(state, "input");
            immutable argument = agentToolArgument(tool, input);
            auto message = AgentMessage(AgentRole.tool,
                agentToolSentence(tool, argument,
                                  stateText.length ? stateText : "running"));
            message.tool = tool;
            message.toolInput = argument;
            message.toolStatus = stateText;
            message.detail = input.type == JSONType.object
                && input.object.length ? input.toString() : "";
            if (stateText == "completed" || stateText == "error")
                message.output = truncate(detail, 32000);
            appendMessage(messages, message);
            status = "Agent working...";
            return true;
        }

        if (kind == "error")
        {
            auto error = jsonField(event, "error");
            auto text = jsonFieldText(error, "message");
            if (!text.length) text = jsonText(error);
            immutable type = jsonFieldText(error, "type");
            if (type.length && !text.startsWith(type)) text = type ~ ": " ~ text;
            appendMessage(messages, AgentMessage(AgentRole.error, text));
            status = "Agent error";
            return true;
        }

        if (kind == "step_start") status = "Agent working...";
        if (kind == "step_finish") status = "Agent finished; ready";
        if (kind == "background_wait") status = "Agent waiting for background tools";
        return true;
    }
    catch (Exception)
    {
        // Some CLI diagnostics are plain text even in --format json mode.
        appendMessage(messages, AgentMessage(AgentRole.status, line.strip()));
        return false;
    }
}

/// Arguments for the legacy official-client bridge. The selected model is
/// forwarded so `/models` keeps working when prompts run through the client.
string[] agentCliArgs(string sessionId, string projectRoot, string projectName,
                      string activeFile, string model, string prompt)
{
    string[] args = [
        "opencode", "--standalone", "run",
        "--session", sessionId,
        "--format", "json",
        "--auto",
        "--archived",
        "--title", "dcad - " ~ (projectName.length ? projectName : "project")
    ];
    if (model.length) args ~= ["--model", "opencode/" ~ model];
    if (activeFile.length) args ~= ["--file", activeFile];
    args ~= format("dcad project: %s\nProject root: %s\nActive file: %s\n\n%s",
        projectName.length ? projectName : "(unnamed)",
        projectRoot, activeFile.length ? activeFile : "(none)", prompt);
    return args;
}

/// One tool invocation in the current turn. The transcript shows the full
/// conversation; this compact list answers "what did the agent actually do?"
/// without scrolling through every message.
struct AgentActivityEntry
{
    string id;
    string tool;
    string summary;
    string status;
    /// Last few non-empty output lines, for the live tail.
    string tail;
}

/// Live bridge owned by the GUI thread.
final class AgentBridge
{
    string sessionId;
    string projectRoot;
    string projectName;
    AgentMessage[] messages;
    /// Structured, OpenAI-compatible conversation (without the system
    /// message) replayed to the model on the next prompt.
    AgentChatMessage[] conversation;
    /// Tool calls made during the current prompt, in execution order.
    AgentActivityEntry[] activity;
    bool busy;
    string status = "Agent ready";

    /// Incremented whenever the transcript changes, so the UI can auto-scroll.
    ulong revision;
    /// Incremented whenever the activity strip changes, so its tail follows
    /// the newest output without fighting the transcript's own scroll.
    ulong activityRevision;

    private Pid pid;
    private bool hasPid;
    private ulong generation;
    private bool dirty;
    private size_t changesSinceSave;
    private AgentChannel channel;

    /// Set by dcad when the embedded core is selected. Null keeps the legacy
    /// installed-CLI bridge available during the transition.
    AgentTransport transport;

    private AgentCancelToken cancelToken;
    private AgentCancelToken loginToken;
    private ulong loginGeneration;
    private bool loginActive;
    private string loginURL;
    private string loginCode;
    private string stagedPatchID;
    private bool editorRefreshRequested;

    this()
    {
        channel = new AgentChannel();
    }

    /// Select the in-process agent core. The transport is supplied by dcad so
    /// tests can inject a deterministic implementation.
    void useEmbedded(AgentTransport selected)
    {
        close();
        transport = selected;
    }

    /// True when prompts run in the in-process D core rather than the
    /// installed opencode client.
    bool isEmbedded() const @property
    {
        return transport !is null;
    }

    /// Route prompts through the installed official client. Its own transport
    /// and credentials carry the free-tier entitlement that the public
    /// inference key does not. Kept for the transition; the embedded core is
    /// the default and the two paths share the same free-tier quota.
    void useCli()
    {
        close();
        transport = null;
    }

    /// Current project credential. Environment overrides win over the saved
    /// value; free Big Pickle uses the public key when none is configured.
    AgentCredential credential()
    {
        return (new AgentCredentials()).load(projectRoot);
    }

    /// User prompts available to the Agent input history, oldest first. The
    /// persisted file is the source of truth; live messages cover prompts that
    /// have not been flushed yet.
    string[] promptHistory()
    {
        if (!projectRoot.length) return null;
        string[] result = promptHistoryEntries(projectRoot);
        foreach (message; messages)
        {
            if (message.role != AgentRole.user) continue;
            immutable text = strip(message.text);
            if (text.length && !canFind(result, text)) result ~= text;
        }
        return result;
    }

    /// Persist credentials beside the project history in `.dcad/config.toml`.
    void saveCredential(string apiKey, string baseURL)
    {
        auto saved = (new AgentCredentials()).load(projectRoot);
        saved.apiKey = strip(apiKey);
        saved.baseURL = strip(baseURL);
        (new AgentCredentials()).save(saved, projectRoot);
    }

    /// Persist the selected free model without touching credentials or URL.
    void saveModel(string model)
    {
        model = strip(model);
        if (!model.length) return;
        auto saved = (new AgentCredentials()).load(projectRoot);
        saved.model = model;
        (new AgentCredentials()).save(saved, projectRoot);
    }

    /// True while the device login is waiting for the browser.
    bool loginWaiting() const @property
    {
        return loginActive;
    }

    /// Start the OpenCode Console device login. The worker requests a code,
    /// reports it through drain(), then polls until the account authorizes it.
    bool beginLogin()
    {
        if (!projectRoot.length) return false;
        if (loginActive)
        {
            note("Already waiting for login. Open " ~ loginURL ~
                 " and enter " ~ loginCode ~ ".");
            return false;
        }
        loginActive = true;
        loginURL = null;
        loginCode = null;
        loginToken = new AgentCancelToken();
        immutable myGeneration = ++loginGeneration;

        auto authTransport = transport !is null
            ? transport : cast(AgentTransport) new AgentNativeTransport();
        auto state = new AgentLoginWorkerState(
            authTransport, myGeneration, channel, loginToken);
        auto worker = new Thread(&state.run);
        worker.isDaemon = true;
        worker.start();

        status = "Waiting for browser login...";
        note("Requesting an OpenCode login code...");
        return true;
    }

    /// Stop waiting for the device login.
    void cancelLogin()
    {
        if (!loginActive) return;
        loginGeneration++;
        loginActive = false;
        if (loginToken !is null)
        {
            loginToken.cancel();
            loginToken = null;
        }
        note("Login cancelled");
    }

    /// Forget the saved console login; the manual key (or `public`) remains.
    void logout()
    {
        if (!credential().usesOAuth)
        {
            note("Not signed in to OpenCode Console");
            return;
        }
        (new AgentCredentials()).clearOAuth(projectRoot);
        note("Signed out. Using the saved key or the free public tier.");
    }

    /// Append a local UI message without invoking the model. Used by slash
    /// commands and keyboard shortcuts so command output stays in the transcript.
    void note(string text)
    {
        appendMessage(messages, AgentMessage(AgentRole.status, text, "ui:" ~ text));
        status = text;
        revision++;
        flush();
    }

    /// Compact, human-readable summary of the current turn's tool activity.
    /// Empty before the first tool call.
    string activitySummary() const
    {
        if (!activity.length) return "";

        size_t commands, agents, edits;
        foreach (entry; activity)
        {
            switch (entry.tool)
            {
                case "shell": ++commands; break;
                case "subagent": ++agents; break;
                case "write":
                case "edit": ++edits; break;
                default: break;
            }
        }

        string result;
        static void appendCount(ref string text, size_t count,
                                string singular, string plural)
        {
            if (!count) return;
            if (text.length) text ~= ", ";
            text ~= to!string(count) ~ " " ~ (count == 1 ? singular : plural);
        }
        appendCount(result, commands, "command", "commands");
        appendCount(result, agents, "agent", "agents");
        appendCount(result, edits, "edit", "edits");
        appendCount(result, activity.length, "tool", "tools");
        return result;
    }

    /// Record tool lifecycle events for the activity summary. Called from
    /// drain() before the event is projected into the transcript.
    private void recordActivity(AgentEvent event)
    {
        switch (event.type)
        {
            case AgentEventType.toolCalled:
            {
                auto id = event.toolID.length ? event.toolID : event.id;
                if (event.parentID.length && id.length)
                    id = event.parentID ~ ":" ~ id;
                foreach (entry; activity)
                    if (id.length && entry.id == id)
                        return;
                AgentActivityEntry entry;
                entry.id = id;
                entry.tool = event.toolName.length ? event.toolName : "tool";
                entry.summary = activityInputSummary(event);
                entry.status = "running";
                activity ~= entry;
                activityRevision++;
                break;
            }
            case AgentEventType.toolProgress:
            {
                auto id = event.toolID.length ? event.toolID : event.id;
                if (event.parentID.length && id.length)
                    id = event.parentID ~ ":" ~ id;
                foreach (ref entry; activity)
                {
                    if (!id.length || entry.id != id) continue;
                    entry.status = "running";
                    // Progress carries the cumulative tail, not just a chunk.
                    entry.tail = outputTail(event.detail);
                    activityRevision++;
                    break;
                }
                break;
            }
            case AgentEventType.toolSuccess:
            case AgentEventType.toolFailed:
            {
                auto id = event.toolID.length ? event.toolID : event.id;
                if (event.parentID.length && id.length)
                    id = event.parentID ~ ":" ~ id;
                foreach (ref entry; activity)
                {
                    if (!id.length || entry.id != id) continue;
                    entry.status = event.type == AgentEventType.toolSuccess
                        ? "done" : "failed";
                    entry.tail = outputTail(event.detail.length
                                            ? event.detail : event.error);
                    activityRevision++;
                    break;
                }
                break;
            }
            default:
                break;
        }
    }

    /// The most useful argument for a tool call, short enough for one row.
    private static string activityInputSummary(AgentEvent event)
    {
        return agentToolArgument(event.toolName,
                                 agentField(event.data, "input"));
    }

    /// Last few non-empty output lines, short enough for the live tail.
    private static string outputTail(string text, size_t limit = 12)
    {
        string[] lines;
        foreach (line; text.splitLines())
        {
            auto trimmed = line.strip;
            if (trimmed.length) lines ~= trimmed;
        }
        if (lines.length > limit) lines = lines[$ - limit .. $];

        string result;
        foreach (index, line; lines)
        {
            if (index) result ~= "\n";
            result ~= line.length > 160 ? line[0 .. 157] ~ "..." : line;
        }
        return result;
    }

    /// True when a model edit has an undoable project patch.
    bool hasPatch() const @property
    {
        return stagedPatchID.length != 0;
    }

    /// Unified diff for the staged change; empty when nothing is staged.
    string patchDiff()
    {
        if (!hasPatch || !projectRoot.length) return "";
        return (new AgentPatchStore(projectRoot)).patchText(stagedPatchID);
    }

    /// Project-relative files touched by the staged change.
    string[] patchFiles()
    {
        if (!hasPatch || !projectRoot.length) return null;
        auto set = (new AgentPatchStore(projectRoot)).load(stagedPatchID);
        string[] result;
        foreach (file; set.files) result ~= file.file;
        return result;
    }

    /// True once after a staged change touches the file open in the editor.
    bool consumeEditorRefresh()
    {
        immutable requested = editorRefreshRequested;
        editorRefreshRequested = false;
        return requested;
    }

    /// Restore project files to their state before the staged change.
    bool undoLastChange()
    {
        if (!hasPatch || !projectRoot.length || busy) return false;
        auto store = new AgentPatchStore(projectRoot);
        if (!store.undo(stagedPatchID)) return false;
        appendMessage(messages, AgentMessage(AgentRole.status, "Change undone",
                                             "undo:" ~ stagedPatchID));
        editorRefreshRequested = true;
        stagedPatchID = null;
        status = "Change undone";
        revision++;
        flush();
        return true;
    }

    /// Keep the staged edits and drop the undo snapshot.
    bool keepLastChange()
    {
        if (!hasPatch || !projectRoot.length || busy) return false;
        auto store = new AgentPatchStore(projectRoot);
        if (!store.clear(stagedPatchID)) return false;
        appendMessage(messages, AgentMessage(AgentRole.status, "Change kept",
                                             "keep:" ~ stagedPatchID));
        stagedPatchID = null;
        status = "Change kept";
        revision++;
        flush();
        return true;
    }

    /// Explicit Stop for the UI. Stale worker events are discarded by the
    /// generation guard in drain().
    void stop()
    {
        if (!busy) return;
        close();
        appendMessage(messages, AgentMessage(AgentRole.status, "Agent interrupted",
                                             "interrupt:ui"));
        status = "Agent stopped";
        revision++;
        flush();
    }

    private void refreshPatch()
    {
        stagedPatchID = null;
        if (!projectRoot.length) return;
        auto latest = (new AgentPatchStore(projectRoot)).latest();
        stagedPatchID = latest.id;
    }

    private static string patchIDFromEvent(AgentEvent event)
    {
        if (event.revert.type != JSONType.object) return "";
        if (auto value = "snapshot" in event.revert.object)
            if (value.type == JSONType.string) return value.str;
        if (auto value = "messageID" in event.revert.object)
            if (value.type == JSONType.string) return value.str;
        return "";
    }

    /// Write queued transcript changes to the app cache immediately.
    void persist()
    {
        flush();
    }

    /// Switch projects: persist the old transcript, then load the new one.
    void open(string root, string name)
    {
        if (projectRoot.length) flush();
        close();
        projectRoot = root;
        projectName = name;
        activity = null;
        activityRevision++;
        conversation = null;
        load();
        refreshPatch();
        status = messages.length ? "Ready - continue the session"
                                 : "Ready - ask the agent";
        revision++;
    }

    /// Start a fresh conversation without deleting any recorded session. An
    /// empty conversation file becomes the newest one, so reopening the
    /// project starts here rather than resuming the previous chat.
    /// Context the next request will carry: conversation plus system prompt.
    /// Cached because the UI asks every frame.
    ContextStats contextInfo()
    {
        immutable key = conversation.length * 31
                      + (conversation.length ? conversation[$ - 1].content.length : 0)
                      + cast(size_t) conversation.ptr;
        if (!contextCached || key != contextKey)
        {
            contextKey = key;
            contextCached = true;
            context = contextStats(conversation,
                                   agentSystemPrompt(projectRoot).length);
        }
        return context;
    }

    /// `/compact`: shrink the stored conversation (see compactConversation).
    void compact()
    {
        if (busy) { note("Stop the current turn first"); return; }
        if (!conversation.length) { note("Nothing to compact"); return; }
        immutable before = contextInfo();
        conversation = compactConversation(conversation);
        contextCached = false;
        try
            writeAgentConversation(projectRoot, sessionId, conversation);
        catch (Exception) { }
        immutable after = contextInfo();
        note("Compacted context: ~" ~ formatTokens(before.tokens) ~ " -> ~"
             ~ formatTokens(after.tokens) ~ " tokens (reasoning dropped, old "
             ~ "tool output and file bodies shortened)");
    }

    private ContextStats context;
    private size_t contextKey;
    private bool contextCached;

    void newSession()
    {
        if (!projectRoot.length || busy) return;
        flush();
        messages = null;
        conversation = null;
        activity = null;
        activityRevision++;
        sessionId = makeSessionId();
        status = "Ready - new session";
        revision++;
        try
            writeAgentConversation(projectRoot, sessionId, null);
        catch (Exception) { }
        dirty = true;
        flush();
    }

    /// Stop a running worker or CLI process. Safe when nothing is running.
    void close()
    {
        generation++;
        if (cancelToken !is null)
        {
            cancelToken.cancel();
            cancelToken = null;
        }
        if (loginToken !is null)
        {
            loginToken.cancel();
            loginToken = null;
        }
        loginGeneration++;
        loginActive = false;
        if (hasPid)
        {
            try
                kill(pid);
            catch (Exception)
            {
                // Already exited; the reader thread will report completion.
            }
            hasPid = false;
        }
        busy = false;
    }

    /// Submit a prompt. The active file is attached with `opencode run --file`.
    bool send(string prompt, string activeFile)
    {
        dlog("agent prompt (%d chars), active file: %s", prompt.length, activeFile);
        debugState("agent", "prompt sent, active file " ~ activeFile);
        prompt = prompt.strip();
        if (busy || !prompt.length || !projectRoot.length) return false;

        // The activity strip describes this turn, not the whole session.
        activity = null;
        activityRevision++;
        appendMessage(messages, AgentMessage(AgentRole.user, prompt));
        revision++;
        markDirty();

        if (!isOfficialSessionId(sessionId))
            sessionId = makeSessionId();

        if (transport !is null)
            return sendEmbedded(activeFile);

        string[] args = agentCliArgs(sessionId, projectRoot, projectName,
                                     activeFile, credential().model, prompt);

        // A private server honours OPENCODE_DB, keeping opencode's own session
        // database in dcad's app cache. Config/auth paths stay unchanged so the
        // user's existing credentials continue to work.
        auto childEnv = environment.toAA();
        mkdirRecurse(agentCacheDir());
        childEnv["OPENCODE_DB"] = buildPath(agentCacheDir(), "opencode.db");

        busy = true;
        status = "Agent starting...";
        immutable myGeneration = ++generation;
        try
        {
            auto pipes = pipeProcess(args, Redirect.stdout | Redirect.stderrToStdout,
                                     childEnv, Config.none, projectRoot);
            pid = pipes.pid;
            hasPid = true;
            auto state = new AgentWorkerState(
                pipes.stdout, pid, myGeneration, channel);
            auto worker = new Thread(&state.run);
            worker.isDaemon = true;
            worker.start();
        }
        catch (Exception e)
        {
            busy = false;
            hasPid = false;
            auto text = "Cannot start opencode: " ~ e.msg
                      ~ "\nInstall the opencode CLI and make sure it is on PATH.";
            appendMessage(messages, AgentMessage(AgentRole.error, text));
            status = "Agent unavailable";
            revision++;
            flush();
            return false;
        }
        return true;
    }

    private bool sendEmbedded(string activeFile)
    {
        auto credential = this.credential();
        if (!credential.hasKey)
        {
            appendMessage(messages, AgentMessage(AgentRole.error,
                "dcad agent has no API key. Use /auth <key> [url]."));
            status = "Agent unavailable";
            revision++;
            flush();
            return false;
        }

        auto permissions = new AgentPermissions();
        cancelToken = new AgentCancelToken();
        busy = true;
        status = "Agent working...";
        immutable myGeneration = ++generation;

        auto state = new AgentCoreWorkerState(
            null, transport, credential, permissions, projectRoot, sessionId,
            promptTextForRun(activeFile), activeFile,
            myGeneration, channel, cancelToken, conversation);
        auto tools = new AgentToolRegistry(
            delegate(string task, string childFile,
                     scope void delegate(AgentEvent) emit,
                     scope bool delegate() cancelled) {
                return state.runSubagent(task, childFile, emit, cancelled);
            });
        auto runner = new AgentSessionRunner(
            transport, tools, permissions, credential,
            projectRoot, sessionId,
            credential.maxSteps ? credential.maxSteps : defaultAgentMaxSteps);
        state.runner = runner;

        auto worker = new Thread(&state.run);
        worker.isDaemon = true;
        worker.start();
        return true;
    }

    /// Rebuild the user prompt for the runner. send() already appended the same
    /// text to the transcript, so this is only the worker's input payload.
    private string promptTextForRun(string activeFile)
    {
        if (!messages.length ||
            messages[$ - 1].role != AgentRole.user)
            return "";
        return messages[$ - 1].text;
    }

    /// Drain all messages queued by the reader thread. Call once per frame.
    void drain()
    {
        AgentPipeLine[] lines;
        AgentProcessDone[] results;
        AgentCoreEvent[] coreEvents;
        AgentCoreDone[] coreResults;
        AgentLoginEvent[] loginEvents;
        channel.take(lines, results);
        channel.takeCore(coreEvents, coreResults);
        channel.takeLogin(loginEvents);

        foreach (msg; loginEvents)
        {
            if (msg.kind == "refreshed")
            {
                // Refresh is reported with the session generation, not the
                // login generation. Persist the rotated refresh token even if
                // the prompt that triggered the refresh was cancelled.
                if (msg.generation != generation &&
                    msg.generation != loginGeneration)
                    continue;
                (new AgentCredentials()).saveOAuth(
                    msg.access, msg.refresh, msg.expiresAt, msg.orgID,
                    projectRoot);
                markDirty();
                continue;
            }
            if (msg.kind == "expired" || msg.kind == "refresh_failed")
            {
                if (msg.generation != generation &&
                    msg.generation != loginGeneration)
                    continue;
                if (msg.kind == "expired")
                {
                    (new AgentCredentials()).clearOAuth(projectRoot);
                    appendMessage(messages, AgentMessage(AgentRole.error,
                        "OpenCode Console session expired. Run /login to "
                        ~ "reconnect. This turn uses the saved key or the "
                        ~ "public free tier."));
                    status = "Agent signed out";
                }
                else
                    appendMessage(messages, AgentMessage(AgentRole.error,
                        "Could not refresh the OpenCode Console token: " ~
                        msg.error));
                revision++;
                markDirty();
                continue;
            }
            if (msg.generation != loginGeneration) continue;
            switch (msg.kind)
            {
                case "code":
                    loginURL = msg.url;
                    loginCode = msg.code;
                    appendMessage(messages, AgentMessage(AgentRole.status,
                        "Open " ~ msg.url ~ "\nEnter code: " ~ msg.code));
                    status = "Waiting for browser login...";
                    revision++;
                    break;
                case "success":
                    loginActive = false;
                    loginToken = null;
                    (new AgentCredentials()).saveOAuth(
                        msg.access, msg.refresh, msg.expiresAt, msg.orgID,
                        projectRoot);
                    appendMessage(messages, AgentMessage(AgentRole.status,
                        "Signed in to OpenCode Console. The next prompt uses "
                        ~ "the account token."));
                    status = "Agent ready";
                    revision++;
                    break;
                case "error":
                    loginActive = false;
                    loginToken = null;
                    appendMessage(messages, AgentMessage(AgentRole.error,
                        "Login failed: " ~ msg.error));
                    status = "Login failed";
                    revision++;
                    break;
                default:
                    break;
            }
            markDirty();
        }

        foreach (msg; lines)
        {
            if (msg.generation != generation) continue;
            immutable before = messages.length;
            if (decodeAgentLine(msg.text, messages, status))
            {
                if (messages.length != before || status == "Agent working...")
                    revision++;
            }
            else
                revision++;
            markDirty();
        }

        foreach (msg; coreEvents)
        {
            if (msg.generation != generation) continue;
            recordActivity(msg.event);
            // projectAgentEvent() returns true whenever the transcript or
            // status changed. Text deltas grow the last message without adding
            // a new one, so comparing message counts would miss them and the
            // log would stop following the stream.
            if (projectAgentEvent(msg.event, messages, status))
                revision++;
            final switch (msg.event.type)
            {
                case AgentEventType.revertStaged:
                {
                    immutable previous = stagedPatchID;
                    stagedPatchID = patchIDFromEvent(msg.event);
                    if (stagedPatchID.length && stagedPatchID != previous)
                        editorRefreshRequested = true;
                    break;
                }
                case AgentEventType.revertCleared:
                case AgentEventType.revertCommitted:
                    stagedPatchID = null;
                    break;
                case AgentEventType.serverConnected:
                case AgentEventType.executionStarted:
                case AgentEventType.executionSucceeded:
                case AgentEventType.executionFailed:
                case AgentEventType.executionInterrupted:
                case AgentEventType.stepStarted:
                case AgentEventType.stepFirstToken:
                case AgentEventType.stepStreamed:
                case AgentEventType.stepEnded:
                case AgentEventType.stepFailed:
                case AgentEventType.retrying:
                case AgentEventType.textDelta:
                case AgentEventType.reasoningDelta:
                case AgentEventType.toolInputStarted:
                case AgentEventType.toolInputDelta:
                case AgentEventType.toolInputEnded:
                case AgentEventType.toolCalled:
                case AgentEventType.toolProgress:
                case AgentEventType.toolSuccess:
                case AgentEventType.toolFailed:
                case AgentEventType.permissionAsked:
                case AgentEventType.permissionReplied:
                case AgentEventType.sessionIdle:
                case AgentEventType.unknown:
                    break;
            }
            markDirty();
        }

        foreach (msg; coreResults)
        {
            if (msg.generation != generation) continue;
            busy = false;
            cancelToken = null;
            if (msg.error.length)
            {
                status = "Agent failed: " ~ msg.error;
                appendMessage(messages, AgentMessage(AgentRole.error, status));
                revision++;
            }
            else
                status = "Agent ready";

            // Keep the structured conversation in the project even if the
            // turn failed or was interrupted: the next prompt can continue.
            if (msg.conversation.length)
            {
                conversation = msg.conversation;
                try
                    writeAgentConversation(projectRoot, sessionId,
                                           conversation);
                catch (Exception)
                {
                    // Best effort; the in-memory context still works.
                }
            }
            flush();
        }

        foreach (msg; results)
        {
            if (msg.generation != generation) continue;
            busy = false;
            hasPid = false;
            if (msg.code == 0)
                status = "Agent ready";
            else
            {
                status = msg.code == -1
                    ? "Agent failed: " ~ (msg.error.length ? msg.error : "reader error")
                    : format("Agent exited with code %d", msg.code);
                appendMessage(messages, AgentMessage(AgentRole.status, status));
                revision++;
            }
            flush();
        }
    }

    private void markDirty()
    {
        dirty = true;
        if (++changesSinceSave >= 32) flush();
    }

    private void flush()
    {
        if (!dirty || !projectRoot.length) return;
        save();
        dirty = false;
        changesSinceSave = 0;
    }

    private void save()
    {
        mkdirRecurse(agentCacheDir());
        auto root = JSONValue.emptyObject;
        root["project"] = JSONValue(projectRoot);
        root["session"] = JSONValue(sessionId);

        auto entries = JSONValue.emptyArray;
        foreach (msg; messages)
        {
            auto entry = JSONValue.emptyObject;
            entry["role"] = JSONValue(roleName(msg.role));
            entry["text"] = JSONValue(msg.text);
            if (msg.key.length) entry["key"] = JSONValue(msg.key);
            if (msg.tool.length) entry["tool"] = JSONValue(msg.tool);
            if (msg.toolInput.length) entry["toolInput"] = JSONValue(msg.toolInput);
            if (msg.toolStatus.length) entry["toolStatus"] = JSONValue(msg.toolStatus);
            if (msg.detail.length) entry["detail"] = JSONValue(msg.detail);
            if (msg.output.length) entry["output"] = JSONValue(msg.output);
            if (msg.reasoning) entry["reasoning"] = JSONValue(true);
            entries.array ~= entry;
        }
        root["messages"] = entries;
        write(agentCachePath(projectRoot), root.toString());

        // The project-owned history file is the source of truth going forward.
        // Mirror the legacy bridge's transcript until the embedded runner
        // replaces this save path.
        try
            writeAgentHistorySnapshot(projectRoot, sessionId, messages);
        catch (Exception)
        {
            // A history write failure must not lose the app-cache transcript.
        }
    }

    /// Older history rows stored tool output inline as
    /// `Tool name (status)\noutput`. Turn that back into the compressed action
    /// sentence while keeping the exact output for expanded mode.
    private static void normalizeToolMessage(ref AgentMessage message)
    {
        if (message.role != AgentRole.tool || message.tool.length) return;
        if (!message.text.startsWith("Tool ")) return;

        auto text = message.text;
        immutable newline = text.indexOf('\n');
        auto header = newline >= 0 ? text[0 .. newline] : text;
        auto output = newline >= 0 ? text[newline + 1 .. $] : "";
        auto name = header[5 .. $].strip;
        string status;
        immutable open = name.indexOf(" (");
        if (open >= 0)
        {
            immutable close = name.indexOf(')', open);
            if (close > open)
            {
                status = name[open + 2 .. close].strip;
                name = name[0 .. open].strip;
            }
        }
        if (!name.length || name == "result") return;

        message.tool = name;
        message.toolStatus = status;
        if (output.length) message.output = output;
        message.text = agentToolSentence(name, "", status);
    }

    private void load()
    {
        messages = null;
        conversation = null;
        sessionId = null;

        // Project-owned history is the source of truth. Prefer the most
        // recently written structured conversation, then rebuild the visible
        // transcript from history.jsonl for that session.
        bool structured;
        auto latest = latestAgentConversationSession(projectRoot);
        if (latest.length && isOfficialSessionId(latest))
        {
            structured = true;
            sessionId = latest;
            conversation = readAgentConversation(projectRoot, sessionId);
            foreach (entry; readAgentHistory(projectRoot))
            {
                if (entry.session != sessionId || entry.kind != "message")
                    continue;
                auto text = agentStringField(entry.data, "text");
                if (!text.length) continue;
                auto restored = AgentMessage(
                    parseRole(agentStringField(entry.data, "role")), text,
                    agentStringField(entry.data, "key"));
                restored.tool = agentStringField(entry.data, "tool");
                restored.toolInput = agentStringField(entry.data, "toolInput");
                restored.toolStatus = agentStringField(entry.data, "toolStatus");
                restored.detail = agentStringField(entry.data, "detail");
                restored.output = agentStringField(entry.data, "output");
                restored.reasoning = agentBoolField(entry.data, "reasoning") ||
                    restored.key.indexOf("reasoning:") >= 0;
                normalizeToolMessage(restored);
                appendMessage(messages, restored);
            }
        }

        // Older projects have no structured conversation yet: keep the
        // app-cache transcript and reconstruct a basic replay history.
        if (!structured)
        {
            immutable path = agentCachePath(projectRoot);
            if (exists(path))
            {
                try
                {
                    auto root = parseJSON(readText(path));
                    sessionId = jsonFieldText(root, "session");
                    auto entries = jsonField(root, "messages");
                    if (entries.type == JSONType.array)
                        foreach (entry; entries.array)
                        {
                            auto text = jsonFieldText(entry, "text");
                            if (!text.length) continue;
                            auto restored = AgentMessage(
                                parseRole(jsonFieldText(entry, "role")),
                                text, jsonFieldText(entry, "key"));
                            restored.tool = jsonFieldText(entry, "tool");
                            restored.toolInput = jsonFieldText(entry, "toolInput");
                            restored.toolStatus = jsonFieldText(entry, "toolStatus");
                            restored.detail = jsonFieldText(entry, "detail");
                            restored.output = jsonFieldText(entry, "output");
                            restored.reasoning = agentBoolField(entry,
                                                                "reasoning") ||
                                restored.key.indexOf("reasoning:") >= 0;
                            normalizeToolMessage(restored);
                            appendMessage(messages, restored);
                        }
                }
                catch (Exception)
                {
                    sessionId = null;
                    messages = null;
                }
            }
        }

        // An intentionally empty structured conversation means "new chat";
        // do not fall back to the previous transcript just because it is empty.
        if (structured)
        {
            if (!messages.length)
                rebuildMessagesFromConversation();
            if (!conversation.length)
                rebuildConversation();
        }

        if (!isOfficialSessionId(sessionId))
            sessionId = makeSessionId();
    }

    /// Rebuild the visible transcript when only the structured conversation
    /// survived (for example after history.jsonl was deleted by hand).
    private void rebuildMessagesFromConversation()
    {
        foreach (message; conversation)
        {
            if (message.role == "user")
                messages ~= AgentMessage(AgentRole.user, message.content);
            else if (message.role == "assistant" && message.content.length)
                messages ~= AgentMessage(AgentRole.assistant, message.content);
            else if (message.role == "tool" && message.content.length)
            {
                auto restored = AgentMessage(AgentRole.tool, "Tool result");
                restored.output = message.content;
                messages ~= restored;
            }
        }
    }

    /// Best-effort replay history for transcripts recorded before structured
    /// conversations existed. Tool output is left out because the flattened
    /// form has no tool-call ids to pair it with.
    private void rebuildConversation()
    {
        conversation = null;
        foreach (message; messages)
        {
            final switch (message.role)
            {
                case AgentRole.user:
                    conversation ~= AgentChatMessage("user", message.text);
                    break;
                case AgentRole.assistant:
                    if (message.text.length)
                        conversation ~= AgentChatMessage("assistant",
                                                         message.text);
                    break;
                case AgentRole.tool:
                    if (message.output.length)
                        conversation ~= AgentChatMessage("tool",
                                                         message.output);
                    break;
                case AgentRole.error:
                case AgentRole.status:
                    break;
            }
        }
    }
}
