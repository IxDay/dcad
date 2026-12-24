/**
 * The agent's window onto the D language server.
 *
 * Implements `AgentCodeIntel` on top of `DLspBridge`: it turns the model's
 * 1-based file/line/symbol arguments into LSP positions, runs the blocking
 * request and formats the answer as short text (project-relative paths, the
 * source line next to every location).
 */
module gui.lsp.agent_tools;

import std.algorithm : min, sort;
import std.array : join;
import std.conv : to;
import std.file : readText;
import std.format : format;
import std.path : absolutePath, buildPath, relativePath;
import std.string : indexOf, splitLines, strip;
import std.utf : codeLength;

import gui.agentcore.tools : AgentCodeIntel;
import gui.lsp.bridge : DLspBridge;
import gui.platform : resourceRoot;
import gui.script_host : compilerExecutable;
import gui.lsp.protocol;

final class LspCodeIntel : AgentCodeIntel
{
    private DLspBridge bridge;
    private string[][string] lineCache;

    this(DLspBridge bridge)
    {
        this.bridge = bridge;
    }

    string query(string kind, string file, long line, long column,
                 string symbol, string text, string projectRoot)
    {
        if (!bridge.running)
            return "error: the D language server is not running ("
                ~ bridge.status ~ "). Use the shell and the compiler instead.";
        lineCache = null;
        try
        {
            switch (kind)
            {
                case "diagnostics": return diagnostics(file, projectRoot);
                case "symbols":     return symbols(file, text, projectRoot);
                case "definition":
                case "references":
                case "hover":
                    return positional(kind, file, line, column, symbol,
                                      projectRoot);
                default: return "error: unknown language-server query";
            }
        }
        catch (Exception e)
            return "error: " ~ e.msg;
    }

private:
    string[] linesOf(string absolute)
    {
        if (auto cached = absolute in lineCache) return *cached;
        string[] lines;
        try lines = readText(absolute).splitLines;
        catch (Exception) {}
        lineCache[absolute] = lines;
        return lines;
    }

    string shown(string absolute, string projectRoot)
    {
        auto root = absolutePath(projectRoot);
        auto rel = relativePath(absolute, root);
        return rel.length >= 2 && rel[0 .. 2] == ".." ? absolute : rel;
    }

    string where(LspLocation loc, string projectRoot, bool snippet = true)
    {
        auto head = format("%s:%d:%d", shown(loc.path, projectRoot),
                           loc.line + 1, loc.character + 1);
        if (!snippet) return head;
        auto lines = linesOf(loc.path);
        if (loc.line >= 0 && loc.line < cast(long) lines.length)
            return head ~ "   " ~ lines[cast(size_t) loc.line].strip;
        return head;
    }

    static string severityName(long s)
    {
        switch (s)
        {
            case 1: return "error";
            case 2: return "warning";
            case 3: return "info";
            default: return "hint";
        }
    }

    /// Semantic errors from the compiler itself (`ldc2 -o-`: type-checks the
    /// file and everything it imports without generating code). serve-d's
    /// linter reports style issues; this reports what would fail to build.
    string[] compilerDiagnostics(string file, string projectRoot)
    {
        import std.process : execute, Config;
        string[] result;
        try
        {
            auto root = absolutePath(projectRoot);
            auto r = execute([compilerExecutable(resourceRoot()), "-o-",
                "-I", buildPath(resourceRoot(), "source"), "-I", root,
                buildPath(root, file)], null, Config.none, 1024 * 1024);
            foreach (raw; r.output.splitLines)
            {
                auto text = raw;
                immutable at = text.indexOf("): ");
                if (at < 0 || !(text.indexOf("Error:") > 0
                    || text.indexOf("Warning:") > 0
                    || text.indexOf("Deprecation:") > 0)) continue;
                if (text.length > root.length && text[0 .. root.length] == root)
                    text = text[root.length + 1 .. $];
                result ~= text;
                if (result.length >= 40) break;
            }
        }
        catch (Exception) {}
        return result;
    }

    string diagnostics(string file, string projectRoot)
    {
        string[] out_;
        if (file.length)
        {
            auto compiler = compilerDiagnostics(file, projectRoot);
            if (compiler.length)
                return "compiler (ldc2):\n" ~ compiler.join("\n");

            bool fresh;
            auto list = bridge.diagnosticsFor(file, fresh);
            foreach (d; list)
                out_ ~= format("%s:%d:%d %s: %s", file, d.line + 1,
                               d.character + 1, severityName(d.severity),
                               d.message);
            if (!out_.length)
                return "no errors in " ~ file ~ " (compiler check passed)";
            return out_.join("\n");
        }
        auto all = bridge.allDiagnostics();
        foreach (path; all.keys.dup.sort)
            foreach (d; all[path])
                out_ ~= format("%s:%d:%d %s: %s", shown(path, projectRoot),
                               d.line + 1, d.character + 1,
                               severityName(d.severity), d.message);
        return out_.length ? out_.join("\n")
            : "no diagnostics in the files analysed so far";
    }

    string symbols(string file, string text, string projectRoot)
    {
        LspSymbol[] list;
        if (file.length) list = bridge.symbolsOf(file);
        else if (text.length) list = bridge.workspaceSymbols(text);
        else return "error: give a file to list, or a query to search for";
        if (!list.length) return "no symbols found";
        string[] out_;
        foreach (sym; list)
            out_ ~= format("%s %s%s  %s", sym.kind, sym.name,
                sym.container.length ? " (in " ~ sym.container ~ ")" : "",
                where(sym.location, projectRoot, false));
        return out_.join("\n");
    }

    string positional(string kind, string file, long line, long column,
                      string symbol, string projectRoot)
    {
        if (line < 1) return "error: give the 1-based line number";
        auto absolute = absolutePath(buildPath(projectRoot, file));
        auto lines = linesOf(absolute);
        if (line > cast(long) lines.length)
            return format("error: %s has only %d lines", file, lines.length);
        auto text = lines[cast(size_t)(line - 1)];

        size_t byteColumn;
        if (symbol.length)
        {
            immutable at = text.indexOf(symbol);
            if (at < 0)
                return format("error: '%s' is not on line %d of %s: %s",
                              symbol, line, file, text.strip);
            byteColumn = at + symbol.length / 2;   // inside the identifier
            if (byteColumn > text.length) byteColumn = at;
        }
        else if (column >= 1)
            byteColumn = min(cast(size_t)(column - 1), text.length);
        else
            return "error: give the symbol on that line (or a column)";
        immutable character = codeLength!wchar(text[0 .. byteColumn]);

        switch (kind)
        {
            case "definition":
            {
                auto found = bridge.definitionOf(file, line - 1, character);
                if (!found.length)
                    return "no definition found (the symbol may be built in, or "
                        ~ "the server is still indexing)";
                string[] o;
                foreach (loc; found) o ~= where(loc, projectRoot);
                return o.join("\n");
            }
            case "references":
            {
                auto all = bridge.referencesOf(file, line - 1, character);
                // DCD falls back to a text search that also hits comments in
                // the standard library; only the project's own files matter.
                immutable root = absolutePath(projectRoot) ~ "/";
                LspLocation[] found;
                foreach (loc; all)
                    if (loc.path.length > root.length
                        && loc.path[0 .. root.length] == root)
                        found ~= loc;
                if (!found.length) return "no references found in the project";
                string[] o;
                foreach (loc; found[0 .. min(found.length, 80)])
                    o ~= where(loc, projectRoot);
                return format("%d reference(s) in the project%s:\n", found.length,
                              found.length > 80 ? " (first 80 shown)" : "")
                    ~ o.join("\n");
            }
            default:
            {
                auto info = bridge.hoverOf(file, line - 1, character);
                return info.strip.length ? info.strip : "no information at that position";
            }
        }
    }
}
