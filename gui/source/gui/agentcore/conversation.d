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
import std.json : JSONType, JSONValue, parseJSON;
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

/// Size of a conversation as the model sees it on every request.
struct ContextStats
{
    size_t messages;
    size_t bytes;
    size_t reasoningBytes;

    /// Rough token estimate: about four bytes per token for English and code.
    size_t tokens() const { return (bytes + 3) / 4; }
}

/// Measure `conversation` plus the fixed system prompt (`systemBytes`).
ContextStats contextStats(const(AgentChatMessage)[] conversation,
                          size_t systemBytes = 0)
{
    ContextStats stats;
    stats.bytes = systemBytes;
    foreach (ref m; conversation)
    {
        ++stats.messages;
        stats.bytes += 16 + m.role.length + m.content.length
                     + m.toolCallID.length + m.reasoning.length;
        stats.reasoningBytes += m.reasoning.length;
        if (m.toolCalls.type != JSONType.null_)
            stats.bytes += (cast() m.toolCalls).toString().length;
    }
    return stats;
}

/// "812", "12.4k" or "1.2M" for a token count.
string formatTokens(size_t tokens)
{
    import std.format : format;
    if (tokens < 1000) return format("%d", tokens);
    if (tokens < 1_000_000) return format("%.1fk", tokens / 1000.0);
    return format("%.1fM", tokens / 1_000_000.0);
}

private string clip(string text, size_t limit, string mark)
{
    if (text.length <= limit) return text;
    size_t cut = limit;
    while (cut > 0 && (text[cut] & 0xC0) == 0x80) --cut;   // keep UTF-8 valid
    return text[0 .. cut] ~ mark;
}

/// Clip one tool result to `limit` bytes keeping its head and its tail (the
/// end of a log is usually the part that matters).
string clipToolResult(string text, size_t limit = 16_000)
{
    if (text.length <= limit) return text;
    size_t head = limit * 2 / 3, tail = limit - head;
    while (head > 0 && (text[head] & 0xC0) == 0x80) --head;
    size_t from = text.length - tail;
    while (from < text.length && (text[from] & 0xC0) == 0x80) ++from;
    import std.format : format;
    return text[0 .. head] ~ format("\n[... %d bytes omitted; rerun with a "
        ~ "narrower command or read a file range ...]\n", from - head) ~ text[from .. $];
}

/**
 * Shrink a conversation without a model call. With `keepLast`, only that many
 * trailing messages keep their bulk, even inside the latest turn. Everything before the latest
 * user prompt keeps its shape (so tool calls still pair with their results)
 * but loses the bulk: reasoning is dropped everywhere, old tool output and
 * tool arguments (usually whole file bodies) are cut to a few lines, long
 * messages are clipped. The latest turn keeps its tool output up to 2000
 * bytes so the model still sees what it just did.
 */
AgentChatMessage[] compactConversation(const(AgentChatMessage)[] conversation,
                                       size_t keepLast = 0)
{
    ptrdiff_t lastUser = -1;
    foreach (i, ref m; conversation)
        if (m.role == "user") lastUser = cast(ptrdiff_t) i;

    AgentChatMessage[] result;
    foreach (i, ref m; conversation)
    {
        auto c = AgentChatMessage(m.role, m.content, m.toolCallID,
                                  m.toolCalls, "");
        immutable old = cast(ptrdiff_t) i < lastUser
            || (keepLast > 0 && i + keepLast < conversation.length);
        final switch (m.role == "tool" ? 0 : m.role == "assistant" ? 1 : 2)
        {
            case 0:
                c.content = clip(m.content, old ? 240 : 2000,
                                 "\n[compacted]");
                break;
            case 1:
                if (old) c.content = clip(m.content, 1200, " [compacted]");
                break;
            case 2:
                c.content = clip(m.content, 1500, " [compacted]");
                break;
        }
        if (old && m.toolCalls.type == JSONType.array)
        {
            auto calls = parseJSON((cast() m.toolCalls).toString());
            foreach (ref call; calls.array)
            {
                auto fn = "function" in call;
                if (fn is null) continue;
                auto args = "arguments" in *fn;
                if (args !is null && args.type == JSONType.string &&
                    args.str.length > 240)
                    fn.object["arguments"] = JSONValue(`{"compacted":true}`);
            }
            c.toolCalls = calls;
        }
        result ~= c;
    }
    return result;
}

unittest
{
    AgentChatMessage[] c;
    c ~= AgentChatMessage("user", "make a floor");
    c ~= AgentChatMessage("assistant", "", "",
        parseJSON(`[{"id":"a","type":"function","function":{"name":"write","arguments":"`
                  ~ "x".replicate(1000) ~ `"}}]`), "long thoughts");
    c ~= AgentChatMessage("tool", "y".replicate(5000), "a");
    c ~= AgentChatMessage("user", "now fix it");
    c ~= AgentChatMessage("tool", "z".replicate(5000), "b");

    immutable before = contextStats(c).bytes;
    auto small = compactConversation(c);
    immutable after = contextStats(small).bytes;
    assert(after < before / 3);
    assert(small.length == c.length);
    assert(small[1].reasoning.length == 0);
    assert(small[2].content.length < 300);              // old tool output
    assert(small[4].content.length > 1500);             // latest turn kept
    assert(small[1].toolCalls.array[0]["function"]["arguments"].str
           == `{"compacted":true}`);
    assert(formatTokens(12400) == "12.4k");
}

private string replicate(string s, size_t n)
{
    string r;
    foreach (_; 0 .. n) r ~= s;
    return r;
}
