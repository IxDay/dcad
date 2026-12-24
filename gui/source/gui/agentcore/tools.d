/**
 * Built-in project tools for the embedded agent. Every file tool resolves
 * paths lexically inside the project root; shell execution runs in that root
 * and is gated by the permission engine in the runner.
 */
module gui.agentcore.tools;

import std.algorithm : min, sort, startsWith;
import std.conv : to;
import std.file : dirEntries, exists, isDir, mkdirRecurse, readText, write, SpanMode;
import std.json : JSONType, JSONValue;
import std.path : absolutePath, buildPath, dirName;
import std.process : Config, pipeShell, Redirect, wait;
import std.regex : matchFirst, regex;
import std.string : indexOf, join, splitLines, strip;
import gui.agentcore.events : AgentEvent;
import gui.agentcore.patches : AgentChangeRecorder;
import gui.agentcore.permissions : agentWildcardMatch;
import gui.agentcore.schema : agentField, agentStringField, agentUnsignedField;

version (Windows) private enum pathSep = "\\";
else private enum pathSep = "/";

alias AgentSubagentRunner = string delegate(string prompt, string activeFile,
                                            scope void delegate(AgentEvent) emit,
                                            scope bool delegate() cancelled);

/// Code intelligence provider (the D language server). Lives behind an
/// interface so the agent core does not depend on the GUI's LSP bridge.
interface AgentCodeIntel
{
    /// `kind`: diagnostics | definition | references | hover | symbols.
    /// `line` and `column` are 1-based; 0 means "not given". Returns text for
    /// the model; errors are plain sentences, never exceptions.
    string query(string kind, string file, long line, long column,
                 string symbol, string text, string projectRoot);
}

private __gshared AgentCodeIntel g_codeIntel;

/// Install the provider before agent sessions start. Registries created
/// afterwards expose the `lsp_*` tools.
void setAgentCodeIntel(AgentCodeIntel provider)
{
    g_codeIntel = provider;
}

interface AgentTool
{
    string name();
    string description();
    JSONValue inputSchema();
    JSONValue execute(JSONValue input, string projectRoot,
                      bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null);
}

private JSONValue textResult(string text, bool isError = false)
{
    JSONValue[string] content;
    content["type"] = JSONValue("text");
    content["text"] = JSONValue(text);
    JSONValue[] contents = [JSONValue(content)];

    JSONValue[string] result;
    result["content"] = JSONValue(contents);
    if (isError) result["isError"] = JSONValue(true);
    return JSONValue(result);
}

private bool wasCancelled(bool delegate() cancelled)
{
    return cancelled !is null && cancelled();
}

private string pathField(JSONValue input)
{
    auto path = agentStringField(input, "file");
    if (!path.length) path = agentStringField(input, "path");
    return path;
}

private string resolveProjectPath(string projectRoot, string path)
{
    if (!path.length) throw new Exception("missing path");
    auto root = absolutePath(projectRoot);
    while (root.length > 1 && root[$ - 1] == pathSep[0]) root = root[0 .. $ - 1];
    auto resolved = absolutePath(buildPath(root, path));
    auto prefix = root ~ pathSep;
    if (resolved != root && !resolved.startsWith(prefix))
        throw new Exception("path outside project: " ~ path);
    return resolved;
}

private string relativeName(string root, string path)
{
    auto prefix = root ~ pathSep;
    return path.startsWith(prefix) ? path[prefix.length .. $] : path;
}

private bool isHiddenAgentDir(string path)
{
    import std.path : baseName;
    return baseName(path) == ".dcad";
}

private JSONValue simpleSchema(string property, string description)
{
    JSONValue[string] properties;
    JSONValue[string] field;
    field["type"] = JSONValue("string");
    field["description"] = JSONValue(description);
    properties[property] = JSONValue(field);

    JSONValue[string] schema;
    schema["type"] = JSONValue("object");
    schema["properties"] = JSONValue(properties);
    schema["required"] = JSONValue([JSONValue(property)]);
    return JSONValue(schema);
}

private final class AgentReadTool : AgentTool
{
    string name() { return "read"; }
    string description() { return "Read a text file in the project"; }
    JSONValue inputSchema() { return simpleSchema("file", "Project-relative file path"); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        try
        {
            auto path = resolveProjectPath(projectRoot, pathField(input));
            if (!exists(path)) return textResult("file not found", true);
            return textResult(readText(path));
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

private final class AgentWriteTool : AgentTool
{
    string name() { return "write"; }
    string description() { return "Write a text file in the project"; }
    JSONValue inputSchema()
    {
        JSONValue[string] properties;
        JSONValue[string] file;
        file["type"] = JSONValue("string");
        properties["file"] = JSONValue(file);
        JSONValue[string] content;
        content["type"] = JSONValue("string");
        properties["content"] = JSONValue(content);

        JSONValue[string] schema;
        schema["type"] = JSONValue("object");
        schema["properties"] = JSONValue(properties);
        return JSONValue(schema);
    }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        try
        {
            auto path = resolveProjectPath(projectRoot, pathField(input));
            if (recorder !is null)
                recorder.capture(relativeName(absolutePath(projectRoot), path));
            mkdirRecurse(dirName(path));
            write(path, agentStringField(input, "content"));
            return textResult("wrote " ~ relativeName(absolutePath(projectRoot), path));
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

private final class AgentEditTool : AgentTool
{
    string name() { return "edit"; }
    string description() { return "Replace exact text in a project file"; }
    JSONValue inputSchema()
    {
        return (new AgentWriteTool).inputSchema();
    }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        try
        {
            auto path = resolveProjectPath(projectRoot, pathField(input));
            if (recorder !is null)
                recorder.capture(relativeName(absolutePath(projectRoot), path));
            auto text = readText(path);
            auto oldText = agentStringField(input, "oldString");
            auto newText = agentStringField(input, "newString");
            auto at = text.indexOf(oldText);
            if (at < 0) return textResult("oldString not found", true);
            text = text[0 .. at] ~ newText ~ text[at + oldText.length .. $];
            write(path, text);
            return textResult("edited " ~ relativeName(absolutePath(projectRoot), path));
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

private final class AgentGlobTool : AgentTool
{
    string name() { return "glob"; }
    string description() { return "Find project files matching a wildcard"; }
    JSONValue inputSchema() { return simpleSchema("pattern", "Wildcard such as *.d"); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        try
        {
            auto root = absolutePath(projectRoot);
            auto pattern = agentStringField(input, "pattern", "*");
            string[] matches;
            foreach (entry; dirEntries(root, SpanMode.depth))
            {
                if (cancelled !is null && cancelled()) return textResult("cancelled", true);
                if (isHiddenAgentDir(entry.name)) continue;
                if (entry.isDir) continue;
                auto relative = relativeName(root, entry.name);
                if (agentWildcardMatch(pattern, relative) ||
                    agentWildcardMatch("**/" ~ pattern, relative))
                    matches ~= relative;
                if (matches.length >= 200) break;
            }
            sort(matches);
            return textResult(matches.length ? matches.join("\n") : "no matches");
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

private final class AgentGrepTool : AgentTool
{
    string name() { return "grep"; }
    string description() { return "Search project text files with a regex"; }
    JSONValue inputSchema() { return simpleSchema("pattern", "Regular expression"); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        try
        {
            auto root = absolutePath(projectRoot);
            auto expression = regex(agentStringField(input, "pattern"));
            auto limit = agentUnsignedField(input, "maxResults");
            if (!limit) limit = 100;

            string[] matches;
            foreach (entry; dirEntries(root, SpanMode.depth))
            {
                if (cancelled !is null && cancelled()) return textResult("cancelled", true);
                if (isHiddenAgentDir(entry.name) || entry.isDir) continue;
                auto relative = relativeName(root, entry.name);
                foreach (lineNumber, line; readText(entry.name).splitLines())
                {
                    if (matchFirst(line, expression))
                    {
                        import std.conv : to;
                        matches ~= relative ~ ":" ~ (lineNumber + 1).to!string ~ ":" ~ line;
                        if (matches.length >= limit) break;
                    }
                }
                if (matches.length >= limit) break;
            }
            return textResult(matches.length ? matches.join("\n") : "no matches");
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

/// Keep a command from exhausting memory while still draining its output.
private enum size_t maxShellOutput = 256 * 1024;

/// Replace invalid UTF-8 bytes with U+FFFD. A command can print arbitrary
/// bytes (a locale-encoded error, a binary diagnostic), and `std.process`
/// decodes its output as UTF-8, which used to abort the whole tool with
/// "Invalid UTF-8 sequence". The tail must survive that.
private string sanitizeOutput(const(ubyte)[] bytes)
{
    import std.array : appender;

    auto result = appender!string;
    size_t index;
    while (index < bytes.length)
    {
        immutable b = bytes[index];
        if (b < 0x80)
        {
            result.put(cast(char) b);
            index++;
            continue;
        }

        immutable length = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 0;
        bool valid = length != 0 && index + length <= bytes.length;
        uint codePoint = length ? (b & (0xFF >> (length + 1))) : 0;
        if (valid)
        {
            foreach (offset; 1 .. length)
            {
                immutable continuation = bytes[index + offset];
                if ((continuation & 0xC0) != 0x80)
                {
                    valid = false;
                    break;
                }
                codePoint = (codePoint << 6) | (continuation & 0x3F);
            }
        }
        if (valid)
        {
            // Reject overlong encodings, UTF-16 surrogates and out-of-range
            // code points, not just truncated sequences.
            if ((length == 2 && codePoint < 0x80) ||
                (length == 3 && codePoint < 0x800) ||
                (length == 4 && codePoint < 0x10000) ||
                (codePoint >= 0xD800 && codePoint <= 0xDFFF) ||
                codePoint > 0x10FFFF)
                valid = false;
        }

        if (valid)
        {
            foreach (offset; 0 .. length)
                result.put(cast(char) bytes[index + offset]);
            index += length;
        }
        else
        {
            result.put("\uFFFD");
            index++;
        }
    }
    return result.data;
}

private struct AgentShellResult
{
    string output;
    int status;
}

/// Last few non-empty lines, for the live progress tail.
private string recentLines(string text, size_t limit = 12)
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

private AgentShellResult runShell(string command, string projectRoot,
                                  scope void delegate(string) progress)
{
    // Scratch output (temporary files, Python bytecode, intermediate data)
    // goes to `.dcad/work` so the project root only holds real sources.
    string[string] env;
    try
    {
        immutable work = buildPath(projectRoot, ".dcad", "work");
        mkdirRecurse(work);
        env["DCAD_WORK"] = work;
        env["TMPDIR"] = work;
        env["PYTHONPYCACHEPREFIX"] = buildPath(work, "pycache");
        env["PYTHONDONTWRITEBYTECODE"] = "1";
    }
    catch (Exception) {}
    auto pipes = pipeShell(command, Redirect.stdout | Redirect.stderrToStdout,
                           env, Config.none, projectRoot);
    ubyte[] stored;
    string tail;
    foreach (ubyte[] chunk; pipes.stdout.byChunk(4096))
    {
        if (stored.length < maxShellOutput)
        {
            immutable room = maxShellOutput - stored.length;
            stored ~= chunk[0 .. min(chunk.length, room)];
        }
        if (progress !is null)
        {
            auto text = sanitizeOutput(chunk);
            if (text.length)
            {
                tail = recentLines(tail ~ "\n" ~ text);
                progress(tail);
            }
        }
    }
    immutable status = wait(pipes.pid);
    return AgentShellResult(sanitizeOutput(stored), status);
}

private final class AgentShellTool : AgentTool
{
    string name() { return "shell"; }
    string description() { return "Run a shell command in the project root"; }
    JSONValue inputSchema() { return simpleSchema("command", "Command line"); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        auto command = agentStringField(input, "command");
        if (!command.length) return textResult("missing command", true);
        try
        {
            if (recorder !is null) recorder.captureAll();
            auto result = runShell(command, projectRoot, progress);
            if (recorder !is null) recorder.captureMissing();
            auto text = result.output.length ? result.output : "exit " ~ result.status.to!string;
            return textResult(text, result.status != 0);
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

private final class AgentSubagentTool : AgentTool
{
    private AgentSubagentRunner runner;

    this(AgentSubagentRunner runner)
    {
        this.runner = runner;
    }

    string name() { return "subagent"; }
    string description()
    {
        return "Run a focused task in a child session and return its answer";
    }

    JSONValue inputSchema()
    {
        JSONValue[string] properties;
        JSONValue[string] prompt;
        prompt["type"] = JSONValue("string");
        prompt["description"] = JSONValue("Task for the child agent");
        properties["prompt"] = JSONValue(prompt);
        JSONValue[string] description;
        description["type"] = JSONValue("string");
        properties["description"] = JSONValue(description);

        JSONValue[string] schema;
        schema["type"] = JSONValue("object");
        schema["properties"] = JSONValue(properties);
        schema["required"] = JSONValue([JSONValue("prompt")]);
        return JSONValue(schema);
    }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        auto prompt = agentStringField(input, "prompt");
        if (!prompt.length) prompt = agentStringField(input, "description");
        if (!prompt.length) return textResult("missing prompt", true);
        if (runner is null) return textResult("subagent is unavailable", true);

        auto label = agentStringField(input, "description", "subagent");
        return textResult("Task: " ~ label ~ "\n" ~ runner(prompt, "", null, cancelled));
    }
}

private JSONValue lspSchema(bool needsFile, string extra)
{
    JSONValue[string] properties;
    void add(string name, string type, string description)
    {
        JSONValue[string] field;
        field["type"] = JSONValue(type);
        field["description"] = JSONValue(description);
        properties[name] = JSONValue(field);
    }
    add("file", "string", "Project-relative path of a .d file");
    if (extra.length >= 8 && extra[0 .. 8] == "position")
    {
        add("line", "integer", "1-based line number");
        add("symbol", "string",
            "Identifier on that line (preferred over column)");
        add("column", "integer", "1-based column, if no symbol is given");
    }
    else if (extra == "query")
        add("query", "string", "Symbol name to search the whole project for");
    JSONValue[string] schema;
    schema["type"] = JSONValue("object");
    schema["properties"] = JSONValue(properties);
    if (needsFile)
        schema["required"] = JSONValue([JSONValue("file")]);
    return JSONValue(schema);
}

private final class AgentLspTool : AgentTool
{
    private string toolName, toolDescription, kind, schemaKind;
    private bool needsFile;

    this(string name, string description, string kind, bool needsFile,
         string schemaKind)
    {
        this.toolName = name;
        this.toolDescription = description;
        this.kind = kind;
        this.needsFile = needsFile;
        this.schemaKind = schemaKind;
    }

    string name() { return toolName; }
    string description() { return toolDescription; }
    JSONValue inputSchema() { return lspSchema(needsFile, schemaKind); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        if (g_codeIntel is null)
            return textResult("the D language server is not available", true);
        try
        {
            auto file = pathField(input);
            if (needsFile && !file.length)
                return textResult("missing file", true);
            if (file.length) resolveProjectPath(projectRoot, file);   // stays inside
            immutable line = cast(long) agentUnsignedField(input, "line");
            immutable column = cast(long) agentUnsignedField(input, "column");
            auto text = g_codeIntel.query(kind, file, line, column,
                agentStringField(input, "symbol"),
                agentStringField(input, "query"), projectRoot);
            immutable failed = text.length >= 6 && text[0 .. 6] == "error:";
            return textResult(text, failed);
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

final class AgentToolRegistry
{
    private AgentTool[string] tools;

    this(AgentSubagentRunner subagentRunner = null)
    {
        register(new AgentReadTool);
        register(new AgentWriteTool);
        register(new AgentEditTool);
        register(new AgentGlobTool);
        register(new AgentGrepTool);
        register(new AgentShellTool);
        register(new AgentSubagentTool(subagentRunner));
        if (g_codeIntel !is null)
        {
            register(new AgentLspTool("lsp_diagnostics",
                "Compiler/language-server errors and warnings for a D file "
                ~ "(or all analysed files when file is omitted). Faster than "
                ~ "rebuilding; use it after editing.",
                "diagnostics", false, "file"));
            register(new AgentLspTool("lsp_definition",
                "Find where a D symbol is defined (file:line:column plus the "
                ~ "source line). Give file, line and the symbol on that line.",
                "definition", true, "position"));
            register(new AgentLspTool("lsp_references",
                "Find every use of a D symbol across the project.",
                "references", true, "position"));
            register(new AgentLspTool("lsp_hover",
                "Type and documentation of the D symbol at a position.",
                "hover", true, "position"));
            register(new AgentLspTool("lsp_symbols",
                "List the declarations in a D file (give file), or search "
                ~ "the project for a symbol by name (give query).",
                "symbols", false, "query"));
        }
    }

    void register(AgentTool tool)
    {
        tools[tool.name] = tool;
    }

    AgentTool find(string name)
    {
        if (auto found = name in tools) return *found;
        return null;
    }

    JSONValue[] toolSchemas()
    {
        auto names = tools.keys;
        sort(names);
        JSONValue[] result;
        foreach (name; names)
        {
            auto tool = tools[name];
            JSONValue[string] functionObj;
            functionObj["name"] = JSONValue(tool.name);
            functionObj["description"] = JSONValue(tool.description);
            functionObj["parameters"] = tool.inputSchema();

            JSONValue[string] entry;
            entry["type"] = JSONValue("function");
            entry["function"] = JSONValue(functionObj);
            result ~= JSONValue(entry);
        }
        return result;
    }

    JSONValue execute(string name, JSONValue input, string projectRoot,
                      bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (auto tool = find(name))
            return tool.execute(input, projectRoot, cancelled, recorder,
                                progress);
        return textResult("unknown tool: " ~ name, true);
    }
}
