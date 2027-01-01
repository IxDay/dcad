/**
 * Synchronous session runner used by the worker thread.
 *
 * It owns one Big Pickle step loop: stream a response, normalize chunks into
 * canonical V2 events, execute permitted tools, and continue until the model
 * stops or the caller cancels. No GUI calls happen here.
 */
module gui.agentcore.runner;

import gui.debuglog : debugEnabled, dlog, dlogBlock;
import std.algorithm : canFind, min, sort;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : endsWith, strip;

import gui.agentcore.credentials : AgentCredential;
import gui.agentcore.events : AgentEvent, decodeAgentEvent;
import gui.agentcore.llm : AgentChatMessage, bigPickleModel,
                           chatCompletionsURL, isAgentStreamDone,
                           makeChatRequest, parseChatCompletionChunk;
import gui.agentcore.patches : AgentChangeRecorder, AgentPatchStore,
                               revertEventData;
import gui.agentcore.permissions : AgentPermissionDecision, AgentPermissionRequest,
                                   AgentPermissions;
import gui.agentcore.schema : AgentFinishReason, agentBoolField, agentField,
                              agentStringField;
import gui.agentcore.sse : AgentSSEEvent, AgentSSEParser;
import gui.agentcore.tools : AgentToolRegistry;
import gui.agentcore.transport : AgentHTTPRequest, AgentHTTPResult, AgentTransport;
import gui.agentcore.conversation : clipToolResult, compactConversation, contextStats;
import core.thread : Thread;
import std.file : thisExePath;
import core.time : MonoTime, msecs;
import std.conv : to;

alias AgentPermissionApprover = bool delegate(AgentPermissionRequest request);

private string platformName()
{
    version (Windows) return "win32";
    else version (OSX) return "darwin";
    else return "linux";
}

/**
 * System prompt for a dcad session.
 *
 * The free gateway only serves anonymous `public` traffic when the system
 * prompt carries the harness environment block in the official format
 * (`<env>` ... `Working directory:` ... `</env>`). Without it the gateway
 * answers every request with a `FreeUsageLimitError` even when the day's
 * allowance is unspent, so the block is part of the wire contract rather
 * than decoration.
 */
string agentSystemPrompt(string projectRoot)
{
    return agentBasePrompt(projectRoot) ~ projectInstructions(projectRoot);
}

/// The project's own `AGENTS.md` (layout conventions, element tree), appended
/// to the system prompt so the model follows the project's structure. Capped
/// so a huge file cannot crowd out the conversation.
private string projectInstructions(string projectRoot)
{
    import std.file : exists, readText;
    import std.path : buildPath;
    enum size_t limit = 24_000;
    if (!projectRoot.length) return "";
    immutable path = buildPath(projectRoot, "AGENTS.md");
    try
    {
        if (!exists(path)) return "";
        auto text = readText(path);
        if (text.length > limit) text = text[0 .. limit] ~ "\n[truncated]";
        return "\n\nProject instructions (AGENTS.md):\n" ~ text;
    }
    catch (Exception)
        return "";
}

private string agentBasePrompt(string projectRoot)
{
    return "You are dcad's embedded coding agent. Work only inside the open "
        ~ "project. Prefer exact edits and explain changes briefly. "
        ~ "Coordinate system: +X right, +Y back (depth), +Z up; units are "
        ~ "millimetres. The viewport labels the axes +X/-X, +Y/-Y and "
        ~ "+Z/-Z, so use those names and directions when describing "
        ~ "geometry. Keep the project root clean: put scratch files, Python "
        ~ "helper scripts and intermediate data in .dcad/work (also "
        ~ "$DCAD_WORK in shell commands), never in the project root; "
        ~ "exported models go in out/. Every subdirectory is an element: give "
        ~ "its assembly.d a `NamedPart[] dcadParts()` (and optionally "
        ~ "`Shape build()`) so it can be run on its own and its parts "
        ~ "get dimensions. Exactly one .d file per distinct piece "
        ~ "(identical copies share it): it builds only that piece (build() at "
        ~ "the origin, dcadMaterial()) and exports `enum source = "
        ~ "sourceFile(__MODULE__)`, which the assembly passes as the "
        ~ "NamedPart's source so that clicking the piece in the preview opens "
        ~ "that file. When changing a piece edit only its file; never inline a "
        ~ "piece in an assembly or share one file between different pieces. "
        ~ "Animations must not collide: after writing or changing any "
        ~ "motion run the check_motion tool on it and fix every collision it "
        ~ "reports (or call plan_motion to have a collision-free order of moves "
~ "found for you, then check it) until it reports none. To reproduce a "
        ~ "joint of the github.com/IxDay/carpentry catalogue (the id is the "
        ~ "name in the URL, e.g. hako-sen-tsugi), call the import_joint tool "
        ~ "with the id and a new directory: it downloads the joint, builds "
        ~ "the geometry and the reference staged motion, and writes a ready "
        ~ "project to verify with check_motion; never rebuild such a joint "
        ~ "by hand or scrape its web page. "
        ~ "Keep tool output small (head, tail, "
        ~ "grep): long outputs are clipped. "
        ~ "Shell commands run with stdin closed and are killed, with "
        ~ "everything they started, after 120 s (the `timeout` argument "
        ~ "raises it to 1800): never start interactive programs or "
        ~ "debuggers (lldb, gdb, REPLs) and never leave a command waiting; "
        ~ "put long jobs in the background and read their log. A program "
        ~ "that crashes under a debugger can hang the debugger: print "
        ~ "diagnostics from the program instead. "
        ~ "When lsp_* tools are available, use them instead "
        ~ "of guessing or rebuilding: lsp_diagnostics after every edit, "
        ~ "lsp_definition / lsp_references / lsp_hover / lsp_symbols to "
        ~ "navigate D code."
        ~ "\n\nHere is some useful information about the environment you "
        ~ "are running in:\n<env>\n  Working directory: " ~ projectRoot
        ~ "\n  Workspace root folder: " ~ projectRoot
        ~ "\n  Platform: " ~ platformName()
        ~ "\n</env>";
}

/// Seconds without any model output (text, reasoning or a tool call) before the
/// request is abandoned and retried. `DCAD_MODEL_STALL` overrides; 0 disables.
private long modelStallSeconds()
{
    import std.process : environment;
    try
    {
        auto v = environment.get("DCAD_MODEL_STALL");
        if (v.length) return v.to!long;
    }
    catch (Exception) {}
    return 120;
}

/// Bytes of conversation (about four per token) allowed before old tool output
/// is compacted. `DCAD_CONTEXT_BYTES` overrides it.
private size_t contextBudgetBytes()
{
    import std.process : environment;
    try
    {
        auto v = environment.get("DCAD_CONTEXT_BYTES");
        if (v.length) return v.to!size_t;
    }
    catch (Exception) {}
    return 220_000;
}

/// Compact `messages` (index 0 is the system prompt and stays whole) when it
/// is over `budget`; `budget` 0 forces it. Only the last `keepLast` messages
/// keep their bulk, so a long single task does not grow without bound.
private void shrinkMessages(ref AgentChatMessage[] messages, size_t budget,
                            size_t keepLast)
{
    if (messages.length < 2) return;
    if (budget > 0 && contextStats(messages).bytes <= budget) return;
    immutable before = contextStats(messages).bytes;
    messages = messages[0 .. 1] ~ compactConversation(messages[1 .. $], keepLast);
    dlog("context compacted: %d -> %d bytes", before, contextStats(messages).bytes);
}

/// A real task can easily exceed eight model/tool rounds (read a few files,
/// inspect output, edit, verify). This is a safety net against a runaway loop,
/// not a small budget; `max_steps` in `.dcad/config.toml` or
/// `DCAD_AGENT_MAX_STEPS` can raise it further.
enum size_t defaultAgentMaxSteps = 64;

/// Child sessions are deliberately bounded, but four rounds was too tight for
/// anything that needs to inspect more than one file.
enum size_t defaultSubagentMaxSteps = 16;

private struct PendingToolCall
{
    string id;
    string name;
    string arguments;
}

/// A failure worth retrying: no HTTP answer at all (connection reset, broken
/// pipe, timeout, DNS) or a rate-limit / server-side status.
private bool isTransientFailure(AgentHTTPResult r, string body)
{
    // A spent free quota does not come back by asking again.
    if (body.canFind("FreeUsageLimitError") || body.canFind("Free usage limit"))
        return false;
    if (r.status == 0) return r.error != "cancelled";
    return r.status == 408 || r.status == 429 || r.status >= 500;
}

final class AgentSessionRunner
{
    private AgentTransport transport;
    private AgentToolRegistry tools;
    private AgentPermissions permissions;
    private AgentCredential credential;
    private string projectRoot;
    private string sessionId;
    private string assistantID;
    private size_t maxSteps;

    this(AgentTransport transport, AgentToolRegistry tools,
         AgentPermissions permissions, AgentCredential credential,
         string projectRoot, string sessionId,
         size_t maxSteps = defaultAgentMaxSteps,
         string assistantID = "a1")
    {
        this.transport = transport;
        this.tools = tools;
        this.permissions = permissions;
        this.credential = credential;
        this.projectRoot = projectRoot;
        this.sessionId = sessionId;
        this.assistantID = assistantID.length ? assistantID : "a1";
        this.maxSteps = maxSteps;
    }

    /// Replace the credential after a token refresh, before a run starts.
    void setCredential(AgentCredential value)
    {
        credential = value;
    }

    /// Run one prompt. `history` is the prior structured conversation (without
    /// the system message); when supplied it is replayed so the model keeps
    /// context across turns. `conversationOut` receives the full conversation
    /// (again without the system message) for persistence.
    void run(string prompt, string activeFile,
             scope void delegate(AgentEvent) emit,
             scope bool delegate() cancelled,
             scope AgentPermissionApprover approve,
             AgentChatMessage[] history = null,
             AgentChatMessage[]* conversationOut = null,
             scope void delegate(AgentChatMessage[]) checkpoint = null)
    {
        AgentChatMessage[] messages;
        messages ~= AgentChatMessage("system", agentSystemPrompt(projectRoot));
        if (history.length) messages ~= history;
        messages ~= AgentChatMessage("user",
            "Project root: " ~ projectRoot ~ "\nActive file: "
            ~ (activeFile.length ? activeFile : "(none)") ~ "\n\n" ~ strip(prompt));

        void saveCheckpoint()
        {
            if (checkpoint !is null)
                checkpoint(messages.length > 1 ? messages[1 .. $].dup : null);
        }

        // Persist the prompt and each completed tool round. Waiting for the
        // final step loses the whole conversation when a turn is stopped,
        // crashes, or is still running when the app quits.
        saveCheckpoint();

        scope(exit)
        {
            if (conversationOut !is null)
                *conversationOut = messages.length > 1
                    ? messages[1 .. $].dup : null;
            saveCheckpoint();
        }

        auto finish = AgentFinishReason.unknown;
        auto changes = new AgentChangeRecorder(projectRoot);
        bool failed;
        int emptySteps;

        bool isCancelled()
        {
            return cancelled !is null && cancelled();
        }

        // `/fix-motion` and `/import-joint` are scripted turns: the tools run
        // in a fixed order and the model is never called.
        immutable scripted = scriptedTurn(prompt, activeFile, messages, emit,
                                          &isCancelled, approve, changes,
                                          &saveCheckpoint);
        if (scripted == ScriptedResult.finished) return;
        immutable alreadyStarted = scripted == ScriptedResult.continued;

        size_t loggedMessages;
        foreach (step; 0 .. maxSteps)
        {
            if (isCancelled()) return interrupted(emit);

            if (step == 0 && !alreadyStarted)
                emit(event("session.execution.started", baseData()));
            emit(event("session.step.started", baseData()));

            auto request = AgentHTTPRequest();
            request.url = chatCompletionsURL(credential.baseURL);
            request.headers["Authorization"] = "Bearer " ~ credential.bearerToken;
            request.headers["Content-Type"] = "application/json";
            // The free gateway only serves anonymous `public` traffic when
            // the request carries a session identifier in the official
            // client's format (see makeSessionId). Mirror the headers the CLI
            // sends so a free dcad session is accepted like an OpenCode one.
            // Custom OpenAI-compatible endpoints get a plain request.
            if (credential.baseURL.canFind("opencode.ai"))
            {
                request.headers["User-Agent"] = "opencode/latest/2.4.3/cli";
                request.headers["x-opencode-client"] = "cli";
                request.headers["x-opencode-session"] = sessionId;
                request.headers["x-opencode-session-id"] = sessionId;
                request.headers["x-session-affinity"] = sessionId;
                request.headers["x-session-id"] = sessionId;
            }
            if (credential.orgID.length)
                request.headers["x-org-id"] = credential.orgID;
            immutable model = credential.model.length
                ? credential.model : bigPickleModel;
            shrinkMessages(messages, contextBudgetBytes(), 12);
            if (debugEnabled())
            {
                // The prompt the model sees: everything new since the last
                // request (the system prompt and the task on the first one).
                if (step == 0) loggedMessages = 0;
                if (loggedMessages > messages.length) loggedMessages = 0;
                string text;
                foreach (i; loggedMessages .. messages.length)
                {
                    auto m = messages[i];
                    text ~= "<" ~ m.role ~ (m.toolCallID.length ? " " ~ m.toolCallID : "") ~ ">\n"
                          ~ m.content ~ "\n";
                    if (m.toolCalls.type == JSONType.array)
                        text ~= "tool calls: " ~ (cast() m.toolCalls).toString() ~ "\n";
                }
                loggedMessages = messages.length;
                dlogBlock(format("PROMPT step %d to %s (%d messages, ~%d tokens, %d tools)",
                                 step, model, messages.length,
                                 contextStats(messages).tokens(),
                                 tools.toolSchemas.length), text);
            }
            request.body = makeChatRequest(model, messages,
                                           JSONValue(tools.toolSchemas)).toString();
            int shrinks;

            auto parser = new AgentSSEParser();
            PendingToolCall[int] pendingCalls;
            size_t ordinal;
            string accumulated;
            string accumulatedReasoning;
            string errorBody;

            bool sawData;
            // Keep-alive frames reset the transport's own timeout, so a model
            // that accepts the request and never answers would hold the turn
            // forever (Enter is ignored while a turn runs). Only real content
            // counts as progress here.
            auto lastContent = MonoTime.currTime;
            bool stalled;
            immutable stallLimit = modelStallSeconds();

            bool cancelOrStall()
            {
                if (isCancelled()) return true;
                if (stallLimit > 0
                    && (MonoTime.currTime - lastContent).total!"seconds" >= stallLimit)
                {
                    stalled = true;
                    return true;
                }
                return false;
            }

            void consumeData(string data)
            {
                sawData = true;
                if (isAgentStreamDone(data)) return;
                auto chunk = parseChatCompletionChunk(data);
                if (chunk.deltaText.length || chunk.reasoningText.length
                    || chunk.toolCalls.length || chunk.finishReason != AgentFinishReason.unknown)
                    lastContent = MonoTime.currTime;

                if (chunk.deltaText.length)
                {
                    JSONValue[string] dataObj = baseDataObject();
                    dataObj["assistantMessageID"] = JSONValue(assistantID);
                    dataObj["ordinal"] = JSONValue(cast(long) ordinal++);
                    dataObj["delta"] = JSONValue(chunk.deltaText);
                    emit(event("session.text.delta", JSONValue(dataObj)));
                    accumulated ~= chunk.deltaText;
                }
                if (chunk.reasoningText.length)
                {
                    JSONValue[string] dataObj = baseDataObject();
                    dataObj["assistantMessageID"] = JSONValue(assistantID);
                    dataObj["delta"] = JSONValue(chunk.reasoningText);
                    emit(event("session.reasoning.delta", JSONValue(dataObj)));
                    accumulatedReasoning ~= chunk.reasoningText;
                }

                foreach (call; chunk.toolCalls)
                {
                    auto stored = call.index in pendingCalls;
                    if (stored is null)
                    {
                        immutable callID = call.id.length
                            ? call.id : format("call_%d_%d", step, call.index);
                        pendingCalls[call.index] = PendingToolCall(
                            callID, call.name, call.arguments);
                    }
                    else
                    {
                        if (call.id.length) stored.id = call.id;
                        if (call.name.length) stored.name = call.name;
                        if (call.arguments.length) stored.arguments ~= call.arguments;
                    }
                }

                if (chunk.finishReason != AgentFinishReason.unknown)
                    finish = chunk.finishReason;
            }

            void consumeChunk(const(char)[] bytes)
            {
                if (errorBody.length < 4096)
                {
                    immutable available = 4096 - errorBody.length;
                    errorBody ~= bytes[0 .. min(bytes.length, available)].idup;
                }
                parser.push(bytes);
                AgentSSEEvent parsed;
                while (parser.pop(parsed))
                    if (parsed.data.length) consumeData(parsed.data);
            }

            // Transient failures (dropped connection, broken pipe, timeout,
            // 429, 5xx) are retried with a growing delay, as long as no
            // streamed data reached the transcript yet (a half-delivered
            // answer cannot be replayed). Each retry is shown to the user.
            enum maxAttempts = 4;
            AgentHTTPResult result;
            foreach (attempt; 1 .. maxAttempts + 1)
            {
                result = transport.stream(request, &consumeChunk, &cancelOrStall);
                if (isCancelled()) return interrupted(emit);
                if (stalled)
                {
                    result.status = 0;
                    result.error = format("the model sent nothing for %d s", stallLimit);
                    dlog("model stalled for %d s (attempt %d); retrying", stallLimit, attempt);
                }
                if (!result.ok && !sawData && shrinks < 3
                    && (errorBody.canFind("context_length")
                        || errorBody.canFind("maximum context length")))
                {
                    // The conversation outgrew the model: shrink it harder
                    // each time and resend instead of failing the task.
                    ++shrinks;
                    shrinkMessages(messages, 0, shrinks == 1 ? 8 : shrinks == 2 ? 4 : 2);
                    JSONValue[string] note = baseDataObject();
                    note["message"] = JSONValue("The conversation was too long "
                        ~ "for the model: compacting old tool output and retrying.");
                    note["id"] = JSONValue(format("shrink-%d-%d", step, shrinks));
                    emit(event("session.retry", JSONValue(note)));
                    request.body = makeChatRequest(model, messages,
                        JSONValue(tools.toolSchemas)).toString();
                    parser = new AgentSSEParser();
                    errorBody = null;
                    continue;
                }
                if (result.ok || (sawData && !stalled) || attempt == maxAttempts
                    || !isTransientFailure(result, errorBody))
                    break;

                immutable waitSeconds = 2 << (attempt - 1);   // 2, 4, 8
                immutable why = result.error.length ? result.error
                    : "HTTP " ~ result.status.to!string;
                dlog("model request failed (%s), retry %d/%d in %ds", why,
                     attempt, maxAttempts - 1, waitSeconds);
                JSONValue[string] retryObj = baseDataObject();
                retryObj["message"] = JSONValue(format(
                    "Connection problem (%s). Retrying in %ds (attempt %d of %d)...",
                    why, waitSeconds, attempt + 1, maxAttempts));
                retryObj["id"] = JSONValue(format("retry-%d-%d", step, attempt));
                emit(event("session.retry", JSONValue(retryObj)));

                foreach (_; 0 .. waitSeconds * 10)
                {
                    if (isCancelled()) return interrupted(emit);
                    Thread.sleep(100.msecs);
                }
                parser = new AgentSSEParser();
                errorBody = null;
                if (stalled)
                {
                    // Start the attempt over: drop what the stalled one built.
                    stalled = false;
                    sawData = false;
                    accumulated = null;
                    accumulatedReasoning = null;
                    pendingCalls = null;
                    lastContent = MonoTime.currTime;
                }
            }
            if (isCancelled()) return interrupted(emit);

            if (!result.ok)
            {
                auto detail = result.error.length
                    ? result.error : "model request failed";
                immutable responseBody = strip(errorBody);
                if (responseBody.length)
                {
                    immutable limit = min(responseBody.length, 1024);
                    detail ~= ": " ~ responseBody[0 .. limit];
                    if (responseBody.canFind("FreeUsageLimitError") ||
                        responseBody.canFind("Free usage limit"))
                        detail ~= "\n\nFree usage limit reached for this " ~
                            "network. Run /models to switch to another " ~
                            "free model, /login to connect an OpenCode " ~
                            "account, or /auth <key> [url] to use your " ~
                            "own provider.";
                }
                JSONValue[string] dataObj = baseDataObject();
                dataObj["error"] = JSONValue(detail);
                emit(event("session.execution.failed", JSONValue(dataObj)));
                return;
            }

            emit(event("session.step.ended", baseData()));
            dlog("step %d ended: finish=%s text=%d reasoning=%d toolCalls=%d error=%s",
                 step, finish, accumulated.length, accumulatedReasoning.length,
                 pendingCalls.length, result.error);

            // A step that only "thought" (no visible text, no tool call) used
            // to end the run as a success, so the user saw nothing happen and
            // every follow-up stalled the same way. Nudge the model to act;
            // give up loudly after two tries. The reasoning-only message is
            // dropped so it is not replayed and inflated on every request.
            if (!strip(accumulated).length && !pendingCalls.length)
            {
                if (emptySteps < 2)
                {
                    emptySteps++;
                    messages ~= AgentChatMessage("user",
                        "Your last turn produced no answer and no tool call. "
                        ~ "Stop deliberating and act now: call the file tools "
                        ~ "to read, create or edit what the request needs "
                        ~ "(files or folders may be missing - recreate them), "
                        ~ "or reply with a short answer.");
                    saveCheckpoint();
                    finish = AgentFinishReason.unknown;
                    continue;
                }
                stageChanges(changes, emit);
                JSONValue[string] dataObj = baseDataObject();
                dataObj["error"] = JSONValue("the model returned no answer "
                    ~ "and no tool call (finish: " ~ finishReasonText(finish)
                    ~ "); resend the request or run /models to switch model");
                emit(event("session.execution.failed", JSONValue(dataObj)));
                return;
            }

            // Some gateways end a tool-calling turn with finish_reason "stop"
            // (seen with Big Pickle), so the calls themselves decide. A
            // truncated ("length") or failed turn must not run half-sent
            // arguments.
            immutable runCalls = pendingCalls.length &&
                (finish == AgentFinishReason.toolCalls ||
                 finish == AgentFinishReason.stop ||
                 finish == AgentFinishReason.unknown);

            JSONValue encodedCalls = JSONValue.emptyArray;
            if (runCalls)
                encodedCalls = JSONValue(encodeToolCalls(pendingCalls));
            if (accumulated.length || accumulatedReasoning.length ||
                encodedCalls.array.length)
            {
                messages ~= AgentChatMessage("assistant", accumulated, "",
                                             encodedCalls, accumulatedReasoning);
                saveCheckpoint();
            }

            if (runCalls)
            {
                executeCalls(pendingCalls, messages, emit, &isCancelled, approve,
                             changes);
                saveCheckpoint();
                finish = AgentFinishReason.unknown;
                continue;
            }

            if (finish == AgentFinishReason.error ||
                finish == AgentFinishReason.contentFilter)
            {
                stageChanges(changes, emit);
                JSONValue[string] dataObj = baseDataObject();
                dataObj["error"] = JSONValue("model finished with "
                    ~ finishReasonText(finish));
                emit(event("session.execution.failed", JSONValue(dataObj)));
                return;
            }

            stageChanges(changes, emit);
            emit(event("session.execution.succeeded", baseData()));
            emit(event("session.idle", baseData()));
            return;
        }

        failed = true;
        if (failed)
        {
            stageChanges(changes, emit);
            JSONValue[string] dataObj = baseDataObject();
            dataObj["error"] = JSONValue(format(
                "agent stopped after %d steps; send 'continue' to keep going",
                maxSteps));
            emit(event("session.step.failed", JSONValue(dataObj)));
            emit(event("session.execution.failed", JSONValue(dataObj)));
        }
    }

    private JSONValue[string] baseDataObject()
    {
        JSONValue[string] data;
        data["sessionID"] = JSONValue(sessionId);
        return data;
    }

    private JSONValue baseData()
    {
        return JSONValue(baseDataObject());
    }

    private AgentEvent event(string name, JSONValue data)
    {
        JSONValue[string] envelope;
        envelope["event"] = JSONValue(name);
        envelope["data"] = data;
        return decodeAgentEvent(JSONValue(envelope).toString());
    }

    private string finishReasonText(AgentFinishReason reason)
    {
        final switch (reason)
        {
            case AgentFinishReason.stop: return "stop";
            case AgentFinishReason.length: return "length";
            case AgentFinishReason.toolCalls: return "tool-calls";
            case AgentFinishReason.contentFilter: return "content-filter";
            case AgentFinishReason.error: return "error";
            case AgentFinishReason.unknown: return "unknown";
        }
    }

    private void interrupted(scope void delegate(AgentEvent) emit)
    {
        emit(event("session.execution.interrupted", baseData()));
    }

    private void stageChanges(AgentChangeRecorder changes,
                              scope void delegate(AgentEvent) emit)
    {
        if (changes is null || !changes.hasChanges()) return;
        auto store = new AgentPatchStore(projectRoot);
        auto staged = store.stage(changes, sessionId);
        if (staged.id.length)
            emit(event("session.revert.staged", revertEventData(staged)));
    }

    private JSONValue[] encodeToolCalls(PendingToolCall[int] calls)
    {
        auto indexes = calls.keys;
        sort(indexes);
        JSONValue[] result;
        foreach (index; indexes)
        {
            auto call = calls[index];
            JSONValue[string] functionObj;
            functionObj["name"] = JSONValue(call.name);
            functionObj["arguments"] = JSONValue(call.arguments.length
                ? call.arguments : "{}");

            JSONValue[string] encoded;
            encoded["id"] = JSONValue(call.id);
            encoded["type"] = JSONValue("function");
            encoded["function"] = JSONValue(functionObj);
            result ~= JSONValue(encoded);
        }
        return result;
    }

    /// Append an assistant message that calls `name`, run it, return its text.
    private string scriptedCall(string name, string arguments,
                                ref AgentChatMessage[] messages,
                                scope void delegate(AgentEvent) emit,
                                scope bool delegate() cancelled,
                                scope AgentPermissionApprover approve,
                                AgentChangeRecorder changes, ref int counter)
    {
        PendingToolCall[int] calls;
        immutable id = format("script_%d", counter++);
        calls[0] = PendingToolCall(id, name, arguments);
        messages ~= AgentChatMessage("assistant", "", "",
                                     JSONValue(encodeToolCalls(calls)), "");
        executeCalls(calls, messages, emit, cancelled, approve, changes);
        return messages[$ - 1].content;
    }

    /// What a prompt asks for that dcad can do without the model.
    private struct Route
    {
        enum Kind { none, fixMotion, importJoint }
        Kind kind;
        string target;       // motion file, or catalogue id
        string dir;          // import directory (optional)
        bool explicit;       // a slash command: answer without the model
        bool collisions;     // the request is about collisions: may rewrite the motion
    }

    /// Slash commands, and natural requests that are clearly one of the
    /// scripted jobs ("fix the collisions of the animation", a link to a
    /// catalogue joint), so users never need to know the commands exist.
    private Route routePrompt(string prompt, string activeFile)
    {
        import std.file : exists;
        import std.path : buildPath, dirName;
        import std.regex : matchFirst, regex;
        import std.string : split, toLower;
        Route r;
        auto words = strip(prompt).split;
        if (words.length == 0) return r;

        if (words[0] == "/import-joint")
        {
            r.kind = Route.Kind.importJoint;
            r.explicit = true;
            if (words.length > 1) r.target = words[1];
            if (words.length > 2) r.dir = words[2];
            return r;
        }
        immutable lower = toLower(strip(prompt));
        string motionFile(string hint)
        {
            auto explicitPath = matchFirst(hint, regex(`[\w./-]*motion\.d`));
            if (!explicitPath.empty && exists(buildPath(projectRoot, explicitPath.hit)))
                return explicitPath.hit;
            auto joint = matchFirst(hint, regex(`joints/([\w-]+)`));
            if (!joint.empty)
            {
                immutable candidate = "joints/" ~ joint[1] ~ "/motion.d";
                if (exists(buildPath(projectRoot, candidate))) return candidate;
            }
            return null;
        }
        if (words[0] == "/fix-motion")
        {
            r.kind = Route.Kind.fixMotion;
            r.explicit = true;
            r.target = words.length > 1 ? words[1]
                : (activeFile.endsWith("motion.d") ? activeFile : "motion.d");
            return r;
        }

        // Natural language. Catalogue joint by link or id.
        auto catalogue = matchFirst(lower,
            regex(`carpentry/(?:#|tree/\w+/joints/|joints/|docs/#)([a-z0-9-]+)`));
        if (!catalogue.empty && !matchFirst(lower,
                regex(`animation|motion|joint|build|import|reproduce|recreate|make`)).empty)
        {
            r.kind = Route.Kind.importJoint;
            r.target = catalogue[1];
            return r;
        }
        // Fixing a motion that collides.
        immutable wantsFix = !matchFirst(lower, regex(
            `collid|collision|overlap|intersect|clip|go(es)? (through|over)|pass(es)? through|interpenetrat|broken|fix|wrong|not working|doesn.t work|bad`)).empty;
        immutable aboutMotion = !matchFirst(lower, regex(
            `animation|motion|take.?apart|explod|keyframe|move`)).empty;
        immutable builds = !matchFirst(lower, regex(
            `\b(create|design|add a|new part|new joint|make a|draw)\b`)).empty;
        if (wantsFix && aboutMotion && !builds)
        {
            auto file = motionFile(lower);
            if (!file.length && activeFile.length)
            {
                if (activeFile.endsWith("motion.d")) file = activeFile;
                else if (exists(buildPath(projectRoot, dirName(activeFile), "motion.d")))
                    file = buildPath(dirName(activeFile), "motion.d");
            }
            if (!file.length && exists(buildPath(projectRoot, "motion.d")))
                file = "motion.d";
            if (file.length)
            {
                r.kind = Route.Kind.fixMotion;
                r.target = file;
                r.collisions = !matchFirst(lower, regex(
                    `collid|collision|overlap|intersect|clip|through|over the (texture|wood|part)|interpenetrat`)).empty;
            }
        }
        return r;
    }

    private enum ScriptedResult { none, finished, continued }

    /// Run the scripted pipeline a prompt maps to. `finished`: the answer is
    /// given and the turn is over; `continued`: the tools ran but the model
    /// should carry on with what is left of the request.
    private ScriptedResult scriptedTurn(string prompt, string activeFile,
                              ref AgentChatMessage[] messages,
                              scope void delegate(AgentEvent) emit,
                              scope bool delegate() cancelled,
                              scope AgentPermissionApprover approve,
                              AgentChangeRecorder changes,
                              scope void delegate() save)
    {
        import std.string : split;
        immutable route = routePrompt(prompt, activeFile);
        if (route.kind == Route.Kind.none) return ScriptedResult.none;

        int counter;
        string answer;
        bool solved;
        emit(event("session.execution.started", baseData()));
        JSONValue args(string[string] fields)
        {
            JSONValue[string] o;
            foreach (k, v; fields)
                o[k] = v == "true" ? JSONValue(true) : JSONValue(v);
            return JSONValue(o);
        }

        if (route.kind == Route.Kind.importJoint)
        {
            if (!route.target.length)
                answer = "Usage: /import-joint <catalogue id> [directory]  "
                    ~ "(for example /import-joint hako-sen-tsugi)";
            else
            {
                string[string] a = ["id": route.target];
                if (route.dir.length) a["dir"] = route.dir;
                answer = scriptedCall("import_joint", args(a).toString(), messages,
                                      emit, cancelled, approve, changes, counter);
                solved = answer.canFind("DONE:");
            }
        }
        else
        {
            // Check; when it collides, plan and apply.
            immutable file = route.target;
            string[string] a = ["file": file];
            auto first = scriptedCall("check_motion", args(a).toString(), messages,
                                      emit, cancelled, approve, changes, counter);
            if (first.canFind("No collisions"))
            {
                answer = file ~ " has no collisions.";
                solved = route.explicit;     // a natural request may mean more
            }
            else if (first.canFind("could not run"))
                answer = "The motion does not compile or run, so it cannot be "
                    ~ "planned automatically:\n" ~ first;
            else if (!route.explicit && !route.collisions)
                answer = first;     // not asked to rewrite: the model decides
            else
            {
                a["apply"] = "true";
                auto second = scriptedCall("plan_motion", args(a).toString(),
                                           messages, emit, cancelled, approve,
                                           changes, counter);
                solved = second.canFind("DONE:");
                answer = solved
                    ? file ~ " rewritten with a collision-free, staged take-apart "
                      ~ "(undo restores the old one).\n\n" ~ second
                    : "Automatic planning did not find a collision-free order.\n\n"
                      ~ second;
            }
        }
        if (isCancelledAny(cancelled)) { interrupted(emit); return ScriptedResult.finished; }

        // Finish here for commands, and for short natural requests the
        // pipeline fully settled; otherwise the model carries on, seeing the
        // tool results above.
        immutable simple = strip(prompt).split.length <= 30;
        if (route.explicit || (solved && simple))
        {
            JSONValue[string] dataObj = baseDataObject();
            dataObj["assistantMessageID"] = JSONValue(assistantID);
            dataObj["ordinal"] = JSONValue(0L);
            dataObj["delta"] = JSONValue(answer);
            emit(event("session.text.delta", JSONValue(dataObj)));
            messages ~= AgentChatMessage("assistant", answer);
            save();
            stageChanges(changes, emit);
            emit(event("session.execution.succeeded", baseData()));
            emit(event("session.idle", baseData()));
            return ScriptedResult.finished;
        }
        messages ~= AgentChatMessage("user",
            "dcad already ran the tools above automatically for this request "
            ~ (solved ? "and they succeeded" : "but they did not fully solve it")
            ~ ". Continue from those results with whatever is left of the "
            ~ "request; do not repeat what they did.");
        save();
        return ScriptedResult.continued;
    }

    private static bool isCancelledAny(scope bool delegate() cancelled)
    {
        return cancelled !is null && cancelled();
    }

    private void executeCalls(ref PendingToolCall[int] calls,
                              ref AgentChatMessage[] messages,
                              scope void delegate(AgentEvent) emit,
                              scope bool delegate() cancelled,
                              scope AgentPermissionApprover approve,
                              AgentChangeRecorder changes)
    {
        auto indexes = calls.keys;
        sort(indexes);

        foreach (index; indexes)
        {
            auto call = calls[index];
            if (cancelled !is null && cancelled()) return interrupted(emit);

            JSONValue parsedInput = JSONValue.emptyObject;
            if (call.arguments.length)
            {
                try parsedInput = parseJSON(call.arguments);
                catch (Exception) { /* keep empty object */ }
            }

            auto called = baseDataObject();
            called["id"] = JSONValue(call.id);
            called["name"] = JSONValue(call.name);
            called["status"] = JSONValue("running");
            called["input"] = parsedInput;
            emit(event("session.tool.called", JSONValue(called)));

            auto request = AgentPermissionRequest();
            request.id = call.id;
            request.sessionID = sessionId;
            request.action = permissionAction(call.name);
            request.resources = [call.arguments];
            request.message = call.name;

            auto decision = permissions.decide(request.action, request.resources);
            bool allowed = decision.allowed();
            if (decision.needsAsk())
            {
                emit(event("permission.asked", JSONValue(called)));
                allowed = approve !is null && approve(request);
                auto replied = baseDataObject();
                replied["id"] = JSONValue(call.id);
                replied["reply"] = JSONValue(allowed ? "once" : "reject");
                emit(event("permission.replied", JSONValue(replied)));
            }

            JSONValue result;
            if (allowed && !decision.denied())
                result = tools.execute(call.name, parsedInput, projectRoot,
                                       cancelled, changes,
                                       delegate(string chunk)
                                       {
                                           auto progress = baseDataObject();
                                           progress["id"] = JSONValue(call.id);
                                           progress["name"] = JSONValue(call.name);
                                           progress["output"] = JSONValue(chunk);
                                           emit(event("session.tool.progress",
                                                      JSONValue(progress)));
                                       });
            else
            {
                JSONValue[string] content;
                content["type"] = JSONValue("text");
                content["text"] = JSONValue("permission denied");
                JSONValue[] contents = [JSONValue(content)];
                JSONValue[string] denied;
                denied["content"] = JSONValue(contents);
                denied["isError"] = JSONValue(true);
                result = JSONValue(denied);
            }

            auto finished = baseDataObject();
            finished["id"] = JSONValue(call.id);
            finished["name"] = JSONValue(call.name);
            auto erroneous = agentBoolField(result, "isError");
            if (erroneous)
            {
                finished["error"] = JSONValue(toolResultText(result));
                emit(event("session.tool.failed", JSONValue(finished)));
            }
            else
            {
                finished["output"] = JSONValue(toolResultText(result));
                emit(event("session.tool.success", JSONValue(finished)));
            }

            // The assistant message carrying all tool calls was appended once
            // when the stream ended; only the tool results follow here.
            messages ~= AgentChatMessage("tool", clipToolResult(toolResultText(result)), call.id);
        }
    }

    private string toolResultText(JSONValue result)
    {
        auto content = agentField(result, "content");
        if (content.type == JSONType.array && content.array.length)
            return agentStringField(content.array[0], "text");
        return result.toString();
    }

    private string permissionAction(string tool)
    {
        switch (tool)
        {
            case "read":
            case "write":
            case "edit":
            case "glob":
            case "grep":
            case "shell":
            case "subagent":
                return tool;
            default:
                return "*";
        }
    }
}
