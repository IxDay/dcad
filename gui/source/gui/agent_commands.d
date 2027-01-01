/**
 * Slash commands for dcad's keyboard-first Agent pane.
 *
 * The pane deliberately has no buttons: this parser lets every UI action be
 * typed into the prompt, including credentials and staged-change review.
 */
module gui.agent_commands;

import std.string : strip, toLower;

struct AgentCommand
{
    /// True when the input starts with '/'.
    bool valid;

    /// Command name without the leading '/' and lower-cased.
    string name;

    /// Remaining arguments, trimmed.
    string args;
}

/// Parse a prompt line. Plain text is left for the model and is not a command.
AgentCommand parseAgentCommand(string input)
{
    immutable text = strip(input);
    if (!text.length || text[0] != '/') return AgentCommand.init;

    size_t end = 1;
    while (end < text.length && text[end] != ' ' && text[end] != '\t')
        ++end;
    return AgentCommand(true, toLower(text[1 .. end]), strip(text[end .. $]));
}

/// Split whitespace-separated command arguments.
string[] agentCommandArgs(string args)
{
    string[] result;
    size_t index = 0;
    while (index < args.length)
    {
        while (index < args.length && (args[index] == ' ' || args[index] == '\t'))
            ++index;
        immutable start = index;
        while (index < args.length && args[index] != ' ' && args[index] != '\t')
            ++index;
        if (index > start) result ~= args[start .. index];
    }
    return result;
}

/// Move the `/models` picker highlight by `delta` rows, wrapping at either
/// end. An empty list has no valid row.
int agentModelPickerMove(int index, int delta, int count)
{
    if (count <= 0) return -1;
    if (index < 0 || index >= count) return 0;
    int next = (index + delta) % count;
    if (next < 0) next += count;
    return next;
}

/// Text shown by `/commands` and `/help`.
string agentCommandHelp()
{
    return "Agent commands\n"
         ~ "/commands, /help     show this list\n"
         ~ "/new, /clear         start a fresh conversation\n"
         ~ "/compact            shrink the context (drops reasoning, old tool output)\n"
         ~ "/context            show how big the context is\n"
         ~ "/stop                interrupt the running turn (Esc)\n"
         ~ "/diff                show or hide the staged diff\n"
         ~ "/keep                keep staged edits\n"
         ~ "/undo                revert staged edits\n"
         ~ "/models              open the free-model picker\n"
         ~ "/models <id>         switch directly to a free model\n"
         ~ "/model [id]          show the active model or switch it\n"
         ~ "/auth <key|public>   save key/URL in .dcad/config.toml\n"
         ~ "/login               sign in to OpenCode Console (device code)\n"
         ~ "/logout              forget the console login\n"
         ~ "/status              show session and agent state\n"
         ~ "(plain requests such as \"the animation collides, fix it\" or a link to a\n"
         ~ " catalogue joint run these automatically, without the model)\n"
         ~ "/fix-motion [file]   check a motion and, if it collides, plan and write a\n"
         ~ "                     collision-free staged one (no model call, seconds)\n"
         ~ "/import-joint <id>   import a carpentry catalogue joint with its motion\n"
         ~ "                     (no model call)\n";
}
