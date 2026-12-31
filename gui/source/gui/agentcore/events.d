/**
 * Canonical OpenCode V2 event projection for the embedded agent core.
 *
 * The legacy CLI adapter in gui.agent still understands short names such as
 * "text" and "tool_use"; this module speaks the V2 event names used by the
 * pinned source and maps them onto the flattened Agent transcript.
 */
module gui.agentcore.events;

import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, strip;
import gui.agentcore.messages : AgentMessage, AgentRole;
import gui.agentcore.schema : agentField, agentStringField, agentUnsignedField;

enum AgentEventType
{
    serverConnected,
    executionStarted,
    executionSucceeded,
    executionFailed,
    executionInterrupted,
    stepStarted,
    stepFirstToken,
    stepStreamed,
    stepEnded,
    stepFailed,
    retrying,
    textDelta,
    reasoningDelta,
    toolInputStarted,
    toolInputDelta,
    toolInputEnded,
    toolCalled,
    toolProgress,
    toolSuccess,
    toolFailed,
    permissionAsked,
    permissionReplied,
    sessionIdle,
    revertStaged,
    revertCleared,
    revertCommitted,
    unknown
}

struct AgentEvent
{
    bool ok;
    AgentEventType type;
    string name;
    string sessionID;
    string assistantMessageID;
    string parentID;
    string id;
    string toolID;
    string toolName;
    string toolStatus;
    string delta;
    string detail;
    string error;
    ulong ordinal;
    JSONValue data;
    /// Nested V2 `Revert` payload for session.revert.* events.
    JSONValue revert;
}

AgentEventType agentEventType(string name)
{
    switch (name)
    {
        case "server.connected": return AgentEventType.serverConnected;
        case "session.execution.started": return AgentEventType.executionStarted;
        case "session.execution.succeeded": return AgentEventType.executionSucceeded;
        case "session.execution.failed": return AgentEventType.executionFailed;
        case "session.execution.interrupted": return AgentEventType.executionInterrupted;
        case "session.step.started": return AgentEventType.stepStarted;
        case "session.step.first-token": return AgentEventType.stepFirstToken;
        case "session.step.streamed": return AgentEventType.stepStreamed;
        case "session.step.ended": return AgentEventType.stepEnded;
        case "session.step.failed": return AgentEventType.stepFailed;
        case "session.retry": return AgentEventType.retrying;
        case "session.text.delta": return AgentEventType.textDelta;
        case "session.reasoning.delta": return AgentEventType.reasoningDelta;
        case "session.tool.input.started": return AgentEventType.toolInputStarted;
        case "session.tool.input.delta": return AgentEventType.toolInputDelta;
        case "session.tool.input.ended": return AgentEventType.toolInputEnded;
        case "session.tool.called": return AgentEventType.toolCalled;
        case "session.tool.progress": return AgentEventType.toolProgress;
        case "session.tool.success": return AgentEventType.toolSuccess;
        case "session.tool.failed": return AgentEventType.toolFailed;
        case "permission.asked": return AgentEventType.permissionAsked;
        case "permission.replied": return AgentEventType.permissionReplied;
        case "session.idle": return AgentEventType.sessionIdle;
        case "session.revert.staged": return AgentEventType.revertStaged;
        case "session.revert.cleared": return AgentEventType.revertCleared;
        case "session.revert.committed": return AgentEventType.revertCommitted;
        default: return AgentEventType.unknown;
    }
}

/// Decode one SSE `data` payload from the V2 event stream. Both the canonical
/// `{ "event": ..., "data": ... }` envelope and a flat fixture shape are
/// accepted so golden fixtures from upstream remain readable.
AgentEvent decodeAgentEvent(string line)
{
    AgentEvent result;
    try
    {
        auto root = parseJSON(strip(line));
        result.ok = true;
        result.name = agentStringField(root, "event");
        if (!result.name.length) result.name = agentStringField(root, "type");

        auto data = agentField(root, "data");
        if (data.type == JSONType.null_ ||
            (data.type == JSONType.object && data.object.length == 0))
            data = root;
        result.data = data;
        result.type = agentEventType(result.name);

        result.sessionID = agentStringField(data, "sessionID");
        result.assistantMessageID = agentStringField(data, "assistantMessageID");
        result.parentID = agentStringField(data, "parentID");
        result.id = agentStringField(data, "id");
        result.toolID = agentStringField(data, "toolID");
        if (!result.toolID.length) result.toolID = agentStringField(data, "id");
        result.toolName = agentStringField(data, "name");
        if (!result.toolName.length) result.toolName = agentStringField(data, "tool");
        result.toolStatus = agentStringField(data, "status");
        result.delta = agentStringField(data, "delta");
        result.detail = agentStringField(data, "output");
        if (!result.detail.length) result.detail = agentStringField(data, "message");
        result.error = agentStringField(agentField(data, "error"), "message");
        if (!result.error.length) result.error = agentStringField(data, "error");
        result.ordinal = agentUnsignedField(data, "ordinal");
        result.revert = agentField(data, "revert");
    }
    catch (Exception e)
    {
        result.ok = false;
        result.type = AgentEventType.unknown;
        result.error = e.msg;
    }
    return result;
}

private string truncateDetail(string text)
{
    enum limit = 32000;
    if (text.length <= limit) return text;
    return text[0 .. limit] ~ "\n... (truncated)";
}

/// Compact primary argument for a tool call: the command, path or pattern.
/// This is the part that belongs in a one-line action sentence.
string agentToolArgument(string tool, JSONValue input)
{
    string summary;
    switch (tool)
    {
        case "shell":
            summary = agentStringField(input, "command");
            break;
        case "read":
        case "write":
        case "edit":
            summary = agentStringField(input, "file");
            if (!summary.length) summary = agentStringField(input, "path");
            break;
        case "glob":
        case "grep":
            summary = agentStringField(input, "pattern");
            break;
        case "subagent":
            summary = agentStringField(input, "description");
            if (!summary.length) summary = agentStringField(input, "prompt");
            break;
        default:
            foreach (field; ["command", "file", "path", "pattern", "query",
                             "description", "prompt"])
            {
                summary = agentStringField(input, field);
                if (summary.length) break;
            }
            break;
    }

    summary = summary.strip;
    if (summary.length)
    {
        immutable newline = summary.indexOf('\n');
        if (newline >= 0) summary = summary[0 .. newline].strip ~ " ...";
        if (summary.length > 96) summary = summary[0 .. 93] ~ "...";
    }
    return summary;
}

/// One short sentence that describes what the tool is doing. The transcript
/// shows this while collapsed; the full input and output live in `detail`.
string agentToolSentence(string tool, string argument, string status)
{
    immutable running = status == "running" || status == "progress";
    immutable failed = status == "error" || status == "failed";

    string verb;
    string object = argument;
    switch (tool)
    {
        case "shell":
            verb = running ? "Running" : failed ? "Failed" : "Ran";
            if (object.length) object = "`" ~ object ~ "`";
            else object = "a command";
            break;
        case "read":
            verb = running ? "Reading" : failed ? "Could not read" : "Read";
            break;
        case "write":
            verb = running ? "Writing" : failed ? "Could not write" : "Wrote";
            break;
        case "edit":
            verb = running ? "Editing" : failed ? "Could not edit" : "Edited";
            break;
        case "glob":
        case "grep":
            verb = running ? "Searching for"
                 : failed ? "Could not search for" : "Searched for";
            break;
        case "plan_motion":
            verb = running ? "Planning the take-apart of"
                 : failed ? "No take-apart found for" : "Planned the take-apart of";
            if (!object.length) object = "the motion";
            break;
        case "check_motion":
            verb = running ? "Checking collisions in"
                 : failed ? "Collisions found in" : "No collisions in";
            if (!object.length) object = "the motion";
            break;
        case "lsp_diagnostics":
        case "lsp_definition":
        case "lsp_references":
        case "lsp_hover":
        case "lsp_symbols":
            verb = running ? "Asking the language server about"
                 : failed ? "Language server failed on" : "Asked the language server about";
            if (!object.length) object = tool["lsp_".length .. $];
            break;
        case "subagent":
            verb = running ? "Starting a subagent"
                 : failed ? "Could not start a subagent" : "Ran a subagent";
            break;
        default:
            immutable name = tool.length ? tool : "tool";
            verb = running ? "Calling" : failed ? "Could not call" : "Called";
            if (!object.length) object = name;
            break;
    }
    return object.length ? verb ~ " " ~ object : verb;
}

private string toolInputDetail(JSONValue input)
{
    if (input.type != JSONType.object || input.object.length == 0) return "";
    return input.toString();
}

private void updateToolMessage(ref AgentMessage[] messages, string key,
                               AgentEvent event, string status)
{
    immutable name = event.toolName.length ? event.toolName : "tool";
    auto input = agentField(event.data, "input");
    immutable argument = agentToolArgument(name, input);
    immutable inputDetail = toolInputDetail(input);
    immutable done = event.type == AgentEventType.toolSuccess ||
                     event.type == AgentEventType.toolFailed;
    auto output = event.detail.length ? event.detail : event.error;

    foreach (ref message; messages)
    {
        if (message.role != AgentRole.tool || message.key != key) continue;
        if (name.length) message.tool = name;
        if (argument.length) message.toolInput = argument;
        message.toolStatus = status;
        if (event.type == AgentEventType.toolCalled)
            message.detail = inputDetail;
        else if (done && output.length)
            message.output = truncateDetail(output);
        message.text = agentToolSentence(message.tool, message.toolInput,
                                         status);
        return;
    }

    AgentMessage message;
    message.role = AgentRole.tool;
    message.key = key;
    message.tool = name;
    message.toolInput = argument;
    message.toolStatus = status;
    message.detail = inputDetail;
    if (done && output.length)
        message.output = truncateDetail(output);
    message.text = agentToolSentence(name, argument, status);
    messages ~= message;
    if (messages.length > 500)
        messages = messages[$ - 500 .. $].dup;
}

private void appendMessage(ref AgentMessage[] messages, AgentRole role,
                           string text, string key)
{
    messages ~= AgentMessage(role, text, key);
    if (messages.length > 500)
        messages = messages[$ - 500 .. $].dup;
}

private string revertID(AgentEvent event)
{
    if (event.id.length) return event.id;
    auto snapshot = agentStringField(event.revert, "snapshot");
    if (snapshot.length) return snapshot;
    return agentStringField(event.revert, "messageID");
}

private size_t revertFileCount(AgentEvent event)
{
    auto files = agentField(event.revert, "files");
    return files.type == JSONType.array ? files.array.length : 0;
}

/// Project an event onto the UI transcript. Returns true when the transcript
/// or status string changed.
bool projectAgentEvent(AgentEvent event, ref AgentMessage[] messages,
                       ref string status)
{
    final switch (event.type)
    {
        case AgentEventType.textDelta:
        case AgentEventType.reasoningDelta:
            if (!event.delta.length) return false;
            {
                auto key = event.assistantMessageID.length
                    ? event.assistantMessageID : "assistant";
                immutable isReasoning =
                    event.type == AgentEventType.reasoningDelta;
                if (isReasoning)
                    key = "reasoning:" ~ key;
                // Child-session ids can match the parent's, so keep their
                // streamed text in its own transcript entry.
                if (event.parentID.length)
                    key = event.parentID ~ ":" ~ key;
                if (messages.length && messages[$ - 1].role == AgentRole.assistant &&
                    messages[$ - 1].key == key)
                    messages[$ - 1].text ~= event.delta;
                else
                    appendMessage(messages, AgentRole.assistant, event.delta, key);
                messages[$ - 1].reasoning = isReasoning;
            }
            status = "Agent working...";
            return true;

        case AgentEventType.toolInputStarted:
        case AgentEventType.toolInputDelta:
        case AgentEventType.toolInputEnded:
        case AgentEventType.toolProgress:
            // Streaming tool arguments and output belong to the activity
            // strip, not the transcript. The transcript keeps one action
            // sentence; expanded mode shows the final exact input/output.
            return false;

        case AgentEventType.toolCalled:
        case AgentEventType.toolSuccess:
        case AgentEventType.toolFailed:
            {
                auto toolStatus = event.toolStatus;
                if (!toolStatus.length)
                    toolStatus = event.type == AgentEventType.toolSuccess
                        ? "completed"
                        : event.type == AgentEventType.toolFailed
                            ? "error" : "running";
                auto key = event.toolID.length ? event.toolID : event.id;
                if (event.parentID.length && key.length)
                    key = event.parentID ~ ":" ~ key;
                updateToolMessage(messages, key, event, toolStatus);
            }
            status = "Agent working...";
            return true;

        case AgentEventType.permissionAsked:
            appendMessage(messages, AgentRole.status,
                          "Permission required: " ~ (event.detail.length ? event.detail : "tool use"),
                          "permission:" ~ event.id);
            status = "Permission required";
            return true;

        case AgentEventType.permissionReplied:
            status = "Agent working...";
            return true;

        case AgentEventType.executionStarted:
        case AgentEventType.stepStarted:
        case AgentEventType.stepFirstToken:
        case AgentEventType.stepStreamed:
        case AgentEventType.serverConnected:
            status = "Agent working...";
            return true;

        case AgentEventType.stepEnded:
        case AgentEventType.executionSucceeded:
        case AgentEventType.sessionIdle:
            status = "Agent ready";
            return true;

        case AgentEventType.retrying:
            appendMessage(messages, AgentRole.status,
                          event.detail.length ? event.detail : "Retrying the request",
                          "retry:" ~ event.id);
            status = "Retrying...";
            return true;

        case AgentEventType.executionFailed:
        case AgentEventType.stepFailed:
            appendMessage(messages, AgentRole.error,
                          event.error.length ? event.error : "Agent step failed",
                          "error:" ~ event.id);
            status = "Agent error";
            return true;

        case AgentEventType.executionInterrupted:
            appendMessage(messages, AgentRole.status, "Agent interrupted",
                          "interrupt:" ~ event.id);
            status = "Agent stopped";
            return true;

        case AgentEventType.revertStaged:
            appendMessage(messages, AgentRole.status,
                          "Change staged: " ~ revertFileCount(event).to!string
                          ~ " file(s). Use Undo to restore before the edit.",
                          "revert:" ~ revertID(event));
            status = "Agent ready";
            return true;

        case AgentEventType.revertCleared:
            appendMessage(messages, AgentRole.status, "Change kept",
                          "revert:" ~ revertID(event));
            status = "Agent ready";
            return true;

        case AgentEventType.revertCommitted:
            appendMessage(messages, AgentRole.status, "Change undone",
                          "revert:" ~ revertID(event));
            status = "Agent ready";
            return true;

        case AgentEventType.unknown:
            return false;
    }
}
