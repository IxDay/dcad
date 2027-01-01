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
import gui.proc : ProcSpec, runBounded;
import gui.agentcore.patches : AgentChangeRecorder;
import gui.agentcore.permissions : agentWildcardMatch;
import gui.agentcore.schema : agentBoolField, agentField, agentStringField, agentUnsignedField;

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

private enum double defaultShellTimeout = 120;
private enum double maxShellTimeout = 1800;

/// Run a shell command that can never hang the agent: stdin closed, a timeout,
/// cancellation (Esc), and the whole process tree killed when it gives up.
private AgentShellResult runShell(string command, string projectRoot,
                                  double timeoutSeconds,
                                  bool delegate() cancelled,
                                  scope void delegate(string) progress)
{
    // Scratch output (temporary files, Python bytecode, intermediate data)
    // goes to `.dcad/work` so the project root only holds real sources.
    ProcSpec spec;
    try
    {
        immutable work = buildPath(projectRoot, ".dcad", "work");
        mkdirRecurse(work);
        spec.env["DCAD_WORK"] = work;
        spec.env["TMPDIR"] = work;
        spec.env["PYTHONPYCACHEPREFIX"] = buildPath(work, "pycache");
        spec.env["PYTHONDONTWRITEBYTECODE"] = "1";
    }
    catch (Exception) {}
    spec.shell = command;
    spec.workDir = projectRoot;
    spec.timeoutSeconds = timeoutSeconds;
    spec.maxOutput = maxShellOutput;
    spec.label = command.length > 160 ? command[0 .. 160] ~ "..." : command;

    auto run = runBounded(spec, cancelled,
        (string tail, double seconds) {
            if (progress is null) return;
            progress(tail.length
                ? tail ~ "\n[running for " ~ (cast(int) seconds).to!string ~ " s]"
                : "[running for " ~ (cast(int) seconds).to!string ~ " s]");
        });

    string output = sanitizeOutput(cast(const(ubyte)[]) run.output);
    if (run.truncated)
        output ~= "\n[output truncated]";
    if (run.pipeHeld)
        output ~= "\n[a background process started by this command is still "
                ~ "running and holds its output; it was left alone]";
    if (run.timedOut)
        output ~= "\n[dcad stopped this command after "
                ~ (cast(int) timeoutSeconds).to!string ~ " s and killed it and "
                ~ "everything it started. It was still running: waiting for "
                ~ "input, stuck in a debugger, or just slow. Commands run with "
                ~ "stdin closed. Do not start interactive programs or "
                ~ "debuggers; for a long job pass a larger `timeout` (max "
                ~ (cast(int) maxShellTimeout).to!string ~ ") or run it in the "
                ~ "background (cmd > $DCAD_WORK/log 2>&1 &) and read the log.]";
    if (run.cancelled)
        output ~= "\n[cancelled by the user]";
    immutable status = run.timedOut ? -9999 : run.status;
    return AgentShellResult(output, status);
}

private JSONValue shellSchema()
{
    JSONValue[string] command;
    command["type"] = JSONValue("string");
    command["description"] = JSONValue("Command line");
    JSONValue[string] timeout;
    timeout["type"] = JSONValue("integer");
    timeout["description"] = JSONValue(
        "Seconds before the command is killed (default 120, max 1800)");
    JSONValue[string] properties;
    properties["command"] = JSONValue(command);
    properties["timeout"] = JSONValue(timeout);
    JSONValue[string] schema;
    schema["type"] = JSONValue("object");
    schema["properties"] = JSONValue(properties);
    schema["required"] = JSONValue([JSONValue("command")]);
    return JSONValue(schema);
}

private final class AgentShellTool : AgentTool
{
    string name() { return "shell"; }
    string description()
    {
        return "Run a shell command in the project root. It runs with stdin "
            ~ "closed and is killed (with everything it started) after "
            ~ "`timeout` seconds, default 120, so never start interactive "
            ~ "programs or debuggers without a batch mode.";
    }
    JSONValue inputSchema() { return shellSchema(); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        auto command = agentStringField(input, "command");
        if (!command.length) return textResult("missing command", true);
        double timeout = defaultShellTimeout;
        {
            import std.process : environment;
            immutable fromEnv = environment.get("DCAD_SHELL_TIMEOUT", "");
            if (fromEnv.length)
                try timeout = fromEnv.to!double; catch (Exception) {}
        }
        immutable asked = cast(long) agentUnsignedField(input, "timeout");
        if (asked > 0) timeout = asked;
        if (timeout > maxShellTimeout) timeout = maxShellTimeout;
        try
        {
            if (recorder !is null) recorder.captureAll();
            auto result = runShell(command, projectRoot, timeout, cancelled,
                                   progress);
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

private JSONValue motionSchema(string fileDescription)
{
    JSONValue[string] file, project, properties, schema;
    file["type"] = JSONValue("string");
    file["description"] = JSONValue(fileDescription);
    project["type"] = JSONValue("string");
    project["description"] = JSONValue("Optional project directory inside the "
        ~ "open project when the file belongs to a self-contained project "
        ~ "(e.g. one written by import_joint); `file` is then relative to it");
    properties["file"] = JSONValue(file);
    properties["project"] = JSONValue(project);
    schema["type"] = JSONValue("object");
    schema["properties"] = JSONValue(properties);
    return JSONValue(schema);
}

/// The directory a motion tool runs in: the open project, or a project
/// directory inside it.
private string motionProject(JSONValue input, string projectRoot)
{
    immutable sub = agentStringField(input, "project");
    if (!sub.length) return absolutePath(projectRoot);
    return resolveProjectPath(projectRoot, sub);
}

/// Downloads a catalogue joint and writes it as a ready project.
private final class AgentImportTool : AgentTool
{
    string name() { return "import_joint"; }
    string description()
    {
        return "Import a joint of the github.com/IxDay/carpentry catalogue "
            ~ "(give its id, e.g. hako-sen-tsugi) into a new directory of the "
            ~ "project: downloads the joint, builds one file per timber and the "
            ~ "reference staged take-apart motion from the catalogue animation. "
            ~ "Then run check_motion with project=<dir>, file=motion.d. "
            ~ "Use this instead of rebuilding a catalogue joint by hand.";
    }
    JSONValue inputSchema()
    {
        JSONValue[string] id, dir, properties, schema;
        id["type"] = JSONValue("string");
        id["description"] = JSONValue("Catalogue id, e.g. hako-sen-tsugi");
        dir["type"] = JSONValue("string");
        dir["description"] = JSONValue("New directory inside the project (default joints/<id>)");
        properties["id"] = JSONValue(id);
        properties["dir"] = JSONValue(dir);
        schema["type"] = JSONValue("object");
        schema["properties"] = JSONValue(properties);
        schema["required"] = JSONValue([JSONValue("id")]);
        return JSONValue(schema);
    }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        immutable id = agentStringField(input, "id");
        if (!id.length) return textResult("missing id", true);
        auto dir = agentStringField(input, "dir");
        import std.array : replace;
        if (!dir.length) dir = "joints/" ~ id.replace("-", "_");
        try
        {
            immutable target = resolveProjectPath(projectRoot, dir);
            import std.file : thisExePath, exists;
            if (exists(target))
                return textResult(dir ~ " already exists; pick another dir or "
                    ~ "edit it in place.", true);
            ProcSpec spec;
            // The joint becomes an element of this project: module names
            // follow its directory (joints/hako_sen_tsugi -> joints.hako_sen_tsugi).
            import std.array : split;
            import std.regex : matchFirst, regex;
            immutable cleanDir = dir.replace("\\", "/");
            if (matchFirst(cleanDir, regex(`^[A-Za-z_][A-Za-z0-9_]*(/[A-Za-z_][A-Za-z0-9_]*)*$`)).empty)
                return textResult("dir must be made of identifier-like folder names "
                    ~ "(letters, digits, underscores), e.g. joints/hako_sen_tsugi.", true);
            spec.argv = [thisExePath(), "--fetch-joint", id, "--out", target,
                         "--module-prefix", cleanDir.replace("/", ".")];
            spec.workDir = projectRoot;
            spec.timeoutSeconds = 300;
            spec.maxOutput = 64 * 1024;
            spec.label = "import_joint " ~ id;
            auto run = runBounded(spec, cancelled);
            if (run.timedOut) return textResult("import_joint timed out", true);
            if (run.cancelled) return textResult("cancelled", true);
            if (run.status != 0) return textResult(run.output, true);
            // Verify at once, so the agent gets the verdict with the import.
            ProcSpec check;
            check.argv = [thisExePath(), "--check-motion", absolutePath(projectRoot),
                          dir ~ "/motion.d"];
            check.workDir = projectRoot;
            check.timeoutSeconds = 300;
            check.maxOutput = 64 * 1024;
            check.label = "import_joint check " ~ id;
            auto verdict = runBounded(check, cancelled);
            immutable clean = verdict.status == 0;
            return textResult(run.output ~ "\n\n" ~ verdict.output
                ~ (clean
                    ? "\nDONE: " ~ dir ~ " is now an element of the project (one file per "
                      ~ "timber; assembly.d is the closed joint, motion.d the animation). The motion is the "
                      ~ "catalogue's own and has been checked collision-free. Nothing "
                      ~ "else is needed: do not rebuild, copy or move files. Answer the "
                      ~ "user with a short summary."
                    : "\nThe imported motion has collisions: use plan_motion with file=\""
                      ~ dir ~ "/motion.d\" (apply=true)."),
                !clean);
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

/// Runs the collision calculator on a motion file, in a separate dcad process
/// (`dcad-gui --check-motion`), so the GUI's loaded plugin is not touched and a
/// failure in OCCT cannot take the editor down.
private final class AgentMotionTool : AgentTool
{
    string name() { return "check_motion"; }
    string description()
    {
        return "Check a take-apart motion for collisions. Runs the file "
            ~ "(motion.d of an element, default the root motion.d) and reports "
            ~ "every pair of parts that overlap at any point of the motion: "
            ~ "when it starts, how far each part had travelled, the overlap "
            ~ "size and which axis shifts would clear it. Run it after every "
            ~ "change to a motion and fix everything it reports.";
    }
    JSONValue inputSchema() { return motionSchema("Project-relative motion file, e.g. floor/motion.d (default motion.d)"); }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        auto file = pathField(input);
        if (!file.length) file = "motion.d";
        try
        {
            resolveProjectPath(projectRoot, file);
            import std.file : thisExePath;
            ProcSpec spec;
            spec.argv = [thisExePath(), "--check-motion", motionProject(input, projectRoot), file];
            spec.workDir = projectRoot;
            spec.timeoutSeconds = 300;
            spec.maxOutput = 128 * 1024;
            spec.label = "check_motion " ~ file;
            auto run = runBounded(spec, cancelled,
                (string tail, double seconds) {
                    if (progress !is null)
                        progress("checking " ~ file ~ " ("
                                 ~ (cast(int) seconds).to!string ~ " s)");
                });
            if (run.timedOut)
                return textResult("check_motion did not finish in 300 s and was "
                    ~ "stopped. The motion has too many parts or too much travel "
                    ~ "to check at once: check a child element's motion.d.", true);
            if (run.cancelled) return textResult("cancelled", true);
            if (run.status < 0)
                return textResult("check_motion crashed (signal " ~ (-run.status).to!string
                    ~ "). Output so far:\n" ~ run.output, true);
            // Exit 0: no collision. 1: collisions (the report lists them). 2:
            // the file could not run (the report carries the compiler error).
            return textResult(run.output.length ? run.output : "no output",
                              run.status != 0);
        }
        catch (Exception e) return textResult(e.msg, true);
    }
}

/// Finds a collision-free take-apart (`dcad-gui --plan-motion`), in a separate
/// process like check_motion.
private final class AgentPlanTool : AgentTool
{
    string name() { return "plan_motion"; }
    string description()
    {
        return "Find a collision-free take-apart order for an assembly. "
            ~ "Takes the file's parts and the exploded offsets of its current "
            ~ "motion as the goal and returns the moves (which part leaves "
            ~ "first, along which axes) plus a ready motion.d using "
            ~ "stagedLoop. Use it when check_motion reports collisions that "
            ~ "moving parts straight to their exploded position cannot avoid.";
    }
    JSONValue inputSchema()
    {
        auto schema = motionSchema("Motion file, e.g. joints/a/motion.d (default motion.d)");
        JSONValue[string] apply;
        apply["type"] = JSONValue("boolean");
        apply["description"] = JSONValue("Write the planned motion into the file "
            ~ "(same module and imports) and check it; without it only the "
            ~ "order of moves is reported");
        schema["properties"].object["apply"] = JSONValue(apply);
        return schema;
    }

    JSONValue execute(JSONValue input, string projectRoot, bool delegate() cancelled,
                      AgentChangeRecorder recorder = null,
                      scope void delegate(string) progress = null)
    {
        if (wasCancelled(cancelled)) return textResult("cancelled", true);
        auto file = pathField(input);
        if (!file.length) file = "motion.d";
        try
        {
            resolveProjectPath(projectRoot, file);
            import std.file : thisExePath;
            ProcSpec spec;
            immutable apply = agentBoolField(input, "apply");
            immutable projectDir = motionProject(input, projectRoot);
            immutable target = buildPath(projectDir, file);
            immutable staged = target ~ ".plan.tmp";
            spec.argv = [thisExePath(), "--plan-motion", projectDir, file];
            if (apply) spec.argv ~= ["--out", staged];
            spec.workDir = projectRoot;
            spec.timeoutSeconds = 600;
            spec.maxOutput = 128 * 1024;
            spec.label = "plan_motion " ~ file;
            auto run = runBounded(spec, cancelled,
                (string tail, double seconds) {
                    if (progress !is null)
                        progress("planning " ~ file ~ " ("
                                 ~ (cast(int) seconds).to!string ~ " s)");
                });
            if (run.timedOut)
                return textResult("plan_motion did not finish in 600 s and was stopped.", true);
            if (run.cancelled) return textResult("cancelled", true);
            if (run.status < 0)
                return textResult("plan_motion crashed (signal " ~ (-run.status).to!string
                    ~ "). Output so far:\n" ~ run.output, true);
            if (!apply || run.status != 0)
                return textResult(run.output.length ? run.output : "no output",
                                  run.status != 0);
            // Install the plan (recorded, so Undo restores the old motion)
            // and verify it straight away.
            import std.file : rename, exists;
            if (recorder !is null)
                recorder.capture(relativeName(absolutePath(projectRoot), target));
            rename(staged, target);
            ProcSpec check;
            check.argv = [thisExePath(), "--check-motion", projectDir, file];
            check.workDir = projectDir;
            check.timeoutSeconds = 300;
            check.maxOutput = 64 * 1024;
            check.label = "plan_motion check " ~ file;
            auto verdict = runBounded(check, cancelled);
            import std.array : replace;
            return textResult(run.output.replace(staged, target) ~ "\n\n" ~ verdict.output
                ~ (verdict.status == 0 ? "\nDONE: " ~ file ~ " now holds the "
                    ~ "collision-free motion. Nothing else to do for the motion."
                    : "\nThe written motion still reports problems (above)."),
                verdict.status != 0);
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
        register(new AgentMotionTool);
        register(new AgentPlanTool);
        register(new AgentImportTool);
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
