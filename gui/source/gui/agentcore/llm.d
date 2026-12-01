/**
 * OpenAI-compatible chat-completions client for Big Pickle (`big-pickle`).
 *
 * This module builds requests and normalizes streamed chunks; the actual HTTP
 * transport is kept separate so tests can drive it with SSE fixtures. Wire
 * shape follows vendor/opencode-v2.3.2/packages/ai/src/protocols/openai-chat.ts.
 */
module gui.agentcore.llm;

import std.json : JSONType, JSONValue, parseJSON;
import std.string : strip;
import gui.agentcore.schema : AgentFinishReason, AgentTokenUsage,
                              agentField, agentStringField,
                              agentUnsignedField, normalizeFinishReason,
                              parseAgentTokenUsage;

/// Wire model ID. The inference endpoint rejects the provider-qualified form.
enum bigPickleModel = "big-pickle";

struct AgentModelInfo
{
    string id;
    string name;
}

/// Free chat models exposed by the OpenCode inference endpoint. Only these are
/// selectable without a paid subscription.
enum AgentModelInfo[] freeAgentModels = [
    AgentModelInfo("big-pickle", "Big Pickle"),
    AgentModelInfo("mimo-v2.6-flash-free", "MiMo-V2.6-Flash Free"),
    AgentModelInfo("deepseek-v4.1-flash-free", "DeepSeek V4.1 Flash Free"),
    AgentModelInfo("iceman-free", "Iceman Free"),
    AgentModelInfo("beam-free", "Beam Free"),
    AgentModelInfo("flint-40b-free", "Flint 40B Free"),
    AgentModelInfo("nemotron-3.5-super-vl-free", "Nemotron 3.5 Super VL Free"),
    AgentModelInfo("nemotron-3.5-lightning-free", "Nemotron 3.5 Lightning Free"),
    AgentModelInfo("hy4-flash-free", "Hy4 Flash Free"),
    AgentModelInfo("seaglass-alpha-free", "Seaglass Alpha Free"),
];

bool isFreeAgentModel(string id)
{
    foreach (model; freeAgentModels)
        if (model.id == id) return true;
    return false;
}

/// Position of a model in the picker list, or 0 when it is not in the catalog
/// (the picker always opens on a valid row).
int freeAgentModelIndex(string id)
{
    foreach (index, model; freeAgentModels)
        if (model.id == id) return cast(int) index;
    return 0;
}

string agentModelName(string id)
{
    foreach (model; freeAgentModels)
        if (model.id == id) return model.name;
    return id;
}

string freeAgentModelHelp(string active)
{
    string result;
    foreach (model; freeAgentModels)
        result ~= (model.id == active ? "* " : "  ") ~ model.id
               ~ " - " ~ model.name ~ "\n";
    return result;
}

struct AgentChatMessage
{
    string role;
    string content;
    /// Tool result messages use tool_call_id.
    string toolCallID;
    JSONValue toolCalls;
    /// Replayed Big Pickle reasoning, sent as `reasoning_content` upstream.
    string reasoning;

    JSONValue toJSON()
    {
        JSONValue[string] object;
        object["role"] = JSONValue(role);
        object["content"] = JSONValue(content);
        if (toolCallID.length) object["tool_call_id"] = JSONValue(toolCallID);
        if (toolCalls.type != JSONType.null_) object["tool_calls"] = toolCalls;
        if (reasoning.length) object["reasoning_content"] = JSONValue(reasoning);
        return JSONValue(object);
    }
}

struct AgentToolCallDelta
{
    int index;
    string id;
    string name;
    string arguments;
}

struct AgentCompletionChunk
{
    string id;
    string model;
    AgentFinishReason finishReason;
    string rawFinishReason;
    string deltaText;
    string reasoningText;
    AgentToolCallDelta[] toolCalls;
    AgentTokenUsage usage;

    bool hasToolCalls() const @property
    {
        return toolCalls.length != 0;
    }
}

string chatCompletionsURL(string baseURL)
{
    auto trimmed = strip(baseURL);
    while (trimmed.length && trimmed[$ - 1] == '/')
        trimmed = trimmed[0 .. $ - 1];
    return trimmed ~ "/chat/completions";
}

JSONValue makeChatRequest(string model, AgentChatMessage[] messages,
                          JSONValue tools = JSONValue.init)
{
    JSONValue[string] object;
    object["model"] = JSONValue(model.length ? model : bigPickleModel);
    object["stream"] = JSONValue(true);

    JSONValue[] encoded;
    foreach (message; messages) encoded ~= message.toJSON();
    object["messages"] = JSONValue(encoded);

    if (tools.type != JSONType.null_)
        object["tools"] = tools;

    return JSONValue(object);
}

bool isAgentStreamDone(string data)
{
    return strip(data) == "[DONE]";
}

AgentToolCallDelta parseAgentToolCallDelta(JSONValue value)
{
    AgentToolCallDelta result;
    result.index = cast(int) agentUnsignedField(value, "index");
    result.id = agentStringField(value, "id");

    auto fn = agentField(value, "function");
    if (fn.type == JSONType.object)
    {
        result.name = agentStringField(fn, "name");
        result.arguments = agentStringField(fn, "arguments");
    }
    return result;
}

/// Parse one non-[DONE] SSE `data` payload from /chat/completions.
AgentCompletionChunk parseChatCompletionChunk(string json)
{
    AgentCompletionChunk result;
    auto root = parseJSON(strip(json));
    result.id = agentStringField(root, "id");
    result.model = agentStringField(root, "model");

    auto choices = agentField(root, "choices");
    if (choices.type == JSONType.array && choices.array.length)
    {
        auto choice = choices.array[0];
        result.rawFinishReason = agentStringField(choice, "finish_reason");
        result.finishReason = normalizeFinishReason(result.rawFinishReason);

        auto delta = agentField(choice, "delta");
        result.deltaText = agentStringField(delta, "content");
        result.reasoningText = agentStringField(delta, "reasoning_content");
        if (!result.reasoningText.length)
            result.reasoningText = agentStringField(delta, "reasoning");

        auto calls = agentField(delta, "tool_calls");
        if (calls.type == JSONType.array)
            foreach (call; calls.array)
                result.toolCalls ~= parseAgentToolCallDelta(call);
    }

    result.usage = parseAgentTokenUsage(agentField(root, "usage"));
    return result;
}
