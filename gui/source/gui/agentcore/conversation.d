/**
 * Structured project conversation storage.
 *
 * `history.jsonl` is the flattened, human-readable transcript used by the
 * chat pane and prompt history. This module keeps the exact
 * OpenAI-compatible message list, including assistant tool calls and tool
 * results, so the next prompt can replay the conversation with full context.
 *
 * Files live in `<project>/.dcad/conversations/<session>.jsonl`, one session
 * per file, which keeps conversations inspectable and survives a cleared app
 * cache or a moved project.
 */
module gui.agentcore.conversation;

import std.algorithm.searching : endsWith;
import std.algorithm.sorting : sort;
import std.datetime.systime : SysTime;
import std.file : dirEntries, exists, mkdirRecurse, remove, rename, SpanMode,
                  timeLastModified;
import std.json : JSONType, parseJSON;
import std.path : baseName;
import std.stdio : File;
import std.string : strip;

import gui.agentcore.llm : AgentChatMessage;
import gui.agentcore.paths : agentConversationPath, agentConversationsDir;
import gui.agentcore.schema : agentField, agentStringField;

/// Replace the session's conversation file with `conversation`.
void writeAgentConversation(string projectRoot, string sessionId,
                            AgentChatMessage[] conversation)
{
    if (!projectRoot.length || !sessionId.length) return;

    mkdirRecurse(agentConversationsDir(projectRoot));
    auto path = agentConversationPath(projectRoot, sessionId);
    auto temporary = path ~ ".tmp";

    auto file = File(temporary, "w");
    foreach (message; conversation)
        file.writeln(message.toJSON().toString());
    file.close();

    if (exists(path)) remove(path);
    rename(temporary, path);
}

/// Read a session's structured conversation. A missing or corrupt file is an
/// empty conversation rather than an error.
AgentChatMessage[] readAgentConversation(string projectRoot, string sessionId)
{
    AgentChatMessage[] result;
    if (!projectRoot.length || !sessionId.length) return result;

    auto path = agentConversationPath(projectRoot, sessionId);
    if (!exists(path)) return result;

    foreach (line; File(path, "r").byLine())
    {
        auto text = strip(line.idup);
        if (!text.length) continue;
        try
        {
            auto root = parseJSON(text);
            if (root.type != JSONType.object) continue;
            AgentChatMessage message;
            message.role = agentStringField(root, "role");
            message.content = agentStringField(root, "content");
            message.toolCallID = agentStringField(root, "tool_call_id");
            message.toolCalls = agentField(root, "tool_calls");
            message.reasoning = agentStringField(root, "reasoning_content");
            if (message.role.length) result ~= message;
        }
        catch (Exception)
        {
            // Ignore a truncated final line from an interrupted write.
        }
    }
    return result;
}

/// Session id of the most recently written conversation, or null.
string latestAgentConversationSession(string projectRoot)
{
    auto dir = agentConversationsDir(projectRoot);
    if (!exists(dir)) return null;

    string latest;
    SysTime latestTime;
    foreach (entry; dirEntries(dir, SpanMode.shallow))
    {
        if (!entry.isFile || !entry.name.endsWith(".jsonl")) continue;
        auto time = timeLastModified(entry.name);
        if (!latest.length || time > latestTime)
        {
            latestTime = time;
            latest = entry.name;
        }
    }
    if (!latest.length) return null;
    return baseName(latest)[0 .. $ - ".jsonl".length];
}

/// All recorded session ids, newest first.
string[] agentConversationSessions(string projectRoot)
{
    auto dir = agentConversationsDir(projectRoot);
    if (!exists(dir)) return null;

    struct Session
    {
        string id;
        SysTime time;
    }
    Session[] sessions;
    foreach (entry; dirEntries(dir, SpanMode.shallow))
    {
        if (!entry.isFile || !entry.name.endsWith(".jsonl")) continue;
        sessions ~= Session(
            baseName(entry.name)[0 .. $ - ".jsonl".length],
            timeLastModified(entry.name));
    }
    sessions.sort!((a, b) => a.time > b.time);
    string[] result;
    foreach (session; sessions) result ~= session.id;
    return result;
}
