/**
 * Small UI-facing transcript types shared by the legacy CLI adapter and the
 * embedded agent core. The schema port lives in gui.agentcore.schema; these types
 * are the flattened projection consumed by the Agent tab.
 */
module gui.agentcore.messages;

enum AgentRole
{
    user,
    assistant,
    tool,
    error,
    status
}

struct AgentMessage
{
    AgentRole role;
    string text;
    /// Assistant part id used to coalesce streamed text deltas.
    string key;
    /// Tool name for role == tool. Empty on messages recorded before tool
    /// metadata was kept.
    string tool;
    /// Compact primary argument (command, file or pattern) for role == tool.
    string toolInput;
    /// Tool lifecycle state: running, completed or error.
    string toolStatus;
    /// Exact tool input JSON. Shown only in expanded transcript mode.
    string detail;
    /// Exact tool result/output. Shown only in expanded transcript mode and
    /// replayed as the tool result when a conversation is reconstructed.
    string output;
    /// True for model reasoning/thinking. Hidden in the collapsed transcript
    /// and revealed by Ctrl/Cmd+O.
    bool reasoning;
}

/// Stable role name used in project history JSONL.
string agentRoleName(AgentRole role)
{
    final switch (role)
    {
        case AgentRole.user: return "user";
        case AgentRole.assistant: return "assistant";
        case AgentRole.tool: return "tool";
        case AgentRole.error: return "error";
        case AgentRole.status: return "status";
    }
}
