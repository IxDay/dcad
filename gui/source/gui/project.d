/**
 * Project format and scaffolding.
 *
 * A project is a plain directory with a `.dcad/config.toml` marker and D
 * sources. The marker's directory is the project root, so `dcad-gui` accepts
 * the directory, the config file, or any source file inside it as its first
 * argument. Older `.dcad.toml`, `dcad.toml` and `dcad.json` manifests are still
 * read and migrated to `.dcad/config.toml`.
 *
 * The same module creates File > New Project from the template embedded in the
 * runtime payload, so the menu and the command-line path cannot diverge.
 */
module gui.project;

import std.file : exists, isDir, mkdirRecurse, readText, write, dirEntries, SpanMode;
import std.json : parseJSON, JSONType;
import std.path : relativePath, absolutePath, baseName, buildNormalizedPath, buildPath,
                  dirName, extension;
import std.process : execute, Config;
import std.algorithm.searching : canFind, countUntil, endsWith, startsWith;
import std.string : strip, splitLines;

import gui.agentcore.paths : agentHistoryPath, agentPatchesDir;
import gui.platform : resourceRoot;

/// The canonical project marker. It doubles as the agent configuration file,
/// so project identity and credentials live in the same hidden directory.
private enum string projectConfigRel = ".dcad/config.toml";

/// Older manifest names, kept readable so existing projects keep working.
private enum string[] legacyManifestNames = [".dcad.toml", "dcad.toml",
                                             "dcad.json"];

/// Project marker path. This deliberately does not use the agent config
/// override: that override is for automation, not for project detection.
private string projectConfigPath(string root)
{
    return buildPath(root, buildPath(".dcad", "config.toml"));
}

/// Parsed project manifest.
struct Project
{
    /// Absolute project directory.
    string root;

    /// Human-readable name from the manifest (or the directory name).
    string name;

    /// Source opened on launch, relative to `root`.
    string entry = "main.d";

    string description;

    /// Absolute path of the assembly entry source.
    string entryPath() const
    {
        return buildPath(root, entry);
    }

    /// Open a project from a directory, a marker file, or any source file
    /// inside a project. A bare source file is opened as the entry point.
    static Project open(string path)
    {
        auto resolved = absolutePath(path).buildNormalizedPath;
        Project result;
        string requestedSource;
        if (exists(resolved) && isDir(resolved))
        {
            result.root = resolved;
        }
        else
        {
            auto file = baseName(resolved);
            auto parent = dirName(resolved);
            if (isProjectConfig(resolved))
            {
                // `.dcad/config.toml` identifies its parent's parent, not the
                // hidden state directory itself.
                result.root = dirName(parent);
            }
            else
            {
                result.root = parent;
                if (!isManifestName(file))
                {
                    requestedSource = file;
                    // A source inside a project subdirectory belongs to the
                    // nearest ancestor that carries a project marker.
                    for (auto dir = parent; dirName(dir) != dir; dir = dirName(dir))
                    {
                        bool marked = exists(projectConfigPath(dir));
                        foreach (legacy; legacyManifestNames)
                            marked = marked || exists(buildPath(dir, legacy));
                        if (marked)
                        {
                            result.root = dir;
                            requestedSource = relativePath(resolved, dir);
                            break;
                        }
                    }
                }
            }
        }

        // Read legacy metadata first and let the canonical config override it.
        // A config that only stores credentials therefore inherits the old
        // marker's name/entry instead of losing them.
        bool hadLegacyManifest;
        foreach (candidate; legacyManifestNames)
        {
            immutable manifest = buildPath(result.root, candidate);
            if (exists(manifest))
            {
                hadLegacyManifest = true;
                result.readManifest(manifest);
            }
        }
        immutable config = projectConfigPath(result.root);
        if (exists(config))
            result.readManifest(config);

        // An explicitly named source wins over the manifest's default entry.
        if (requestedSource.length)
            result.entry = requestedSource;
        if (!result.name.length)
            result.name = baseName(result.root);
        if (!result.entry.length)
            result.entry = "main.d";
        immutable entryPath = buildPath(result.root, result.entry);
        if (!exists(entryPath))
            throw new Exception("source not found: " ~ entryPath);
        // Opening a bare directory promotes it to the canonical layout. Legacy
        // manifests stay untouched so source checkouts are not modified.
        // Failure is ignored: read-only projects still open normally.
        if (!hadLegacyManifest)
            result.writeConfigIfMissing();
        return result;
    }

    /// Copy the bundled template into `target`. The target must be a new or
    /// empty directory; an existing project is never overwritten.
    static Project create(string target, string templateRoot)
    {
        import std.exception : enforce;

        target = absolutePath(target);
        if (exists(target))
        {
            enforce(isDir(target), "project path is not a directory: " ~ target);
            // The selected folder becomes the project root. Accept an already
            // created empty folder, but never overwrite an existing project.
            bool empty = true;
            foreach (entry; dirEntries(target, SpanMode.shallow))
            {
                if (baseName(entry.name) == ".DS_Store") continue;
                empty = false;
                break;
            }
            enforce(empty, "project directory is not empty: " ~ target);
        }
        else
            mkdirRecurse(target);

        immutable source = buildPath(templateRoot, "project-template", "daimochi");
        enforce(exists(source), "project template is missing: " ~ source);
        foreach (item; dirEntries(source, SpanMode.shallow))
        {
            if (!item.isFile) continue;
            auto name = baseName(item.name);
            // Generated projects use only `.dcad/config.toml`. Never copy a
            // legacy root manifest from an older template into a new project.
            if (legacyManifestNames.canFind(name)) continue;
            if (!extension(name).length && !name.startsWith(".")) continue;
            write(buildPath(target, name), readText(item.name));
        }

        // Read the template's metadata without copying its identity: a new
        // project is named after the directory the user chose.
        Project scaffold;
        immutable templateConfig = projectConfigPath(source);
        if (exists(templateConfig)) scaffold.readManifest(templateConfig);
        Project result;
        result.root = target;
        result.name = baseName(target);
        result.entry = scaffold.entry.length ? scaffold.entry : "main.d";
        result.description = scaffold.description;
        result.writeConfigIfMissing();
        result.writeScaffoldFiles();
        enforce(exists(result.entryPath),
                "project template is missing entry: " ~ result.entry);
        return result;
    }

private:
    /// Files every new project gets beside its sources: a `.gitignore` that
    /// keeps agent state (`.dcad/`) and exports (`out/`) out of version
    /// control, and a `mise.toml` whose `export` task writes the GLB.
    void writeScaffoldFiles() const
    {
        try
        {
            mkdirRecurse(buildPath(root, "out"));
            write(buildPath(root, ".gitignore"), ".dcad/\nout/\n");
            immutable stem = name.length ? name : "model";
            write(buildPath(root, "mise.toml"),
                "# Project tasks. `mise run export` writes out/" ~ stem
                ~ ".glb.\n"
                ~ "# Set DCAD_BIN to the dcad-gui binary when it is not on PATH.\n"
                ~ "# Options: --shader wood|default, --steps N, --fps F.\n\n"
                ~ "[tasks.export]\n"
                ~ "description = \"Export the model to GLB in out/\"\n"
                ~ "run = '${DCAD_BIN:-dcad-gui} --export out/" ~ stem
                ~ ".glb --shader wood .'\n");
        }
        catch (Exception)
        {
            // A read-only project is still a valid project.
        }
    }

    static bool isManifestName(string name)
    {
        if (name == "config.toml") return true;
        foreach (candidate; legacyManifestNames)
            if (name == candidate) return true;
        return false;
    }

    static bool isProjectConfig(string path)
    {
        return baseName(path) == "config.toml" &&
               baseName(dirName(path)) == ".dcad";
    }

    /// Create the canonical marker when an older layout is opened. Project
    /// identity is written explicitly so a bare directory keeps whatever name
    /// was resolved from a legacy manifest or its directory name.
    void writeConfigIfMissing() const
    {
        immutable path = projectConfigPath(root);
        if (!exists(path))
        {
            try
            {
                mkdirRecurse(dirName(path));
                string text = "# dcad project configuration\n";
                if (name.length)
                    text ~= "name = " ~ quoteToml(name) ~ "\n";
                text ~= "entry = " ~ quoteToml(entry.length ? entry : "main.d")
                     ~ "\n";
                if (description.length)
                    text ~= "description = " ~ quoteToml(description) ~ "\n";
                write(path, text);
            }
            catch (Exception)
            {
                // A read-only project is still a valid project.
            }
        }
        ensureAgentState(root);
    }

    /// Create the project-local agent state eagerly. History is appended to
    /// later, but an empty file and the patch directory make a newly created
    /// project self-describing and match the documented `.dcad/` layout.
    private static void ensureAgentState(string root)
    {
        try
        {
            mkdirRecurse(agentPatchesDir(root));
            immutable history = agentHistoryPath(root);
            if (!exists(history)) write(history, "");
            immutable keep = buildPath(agentPatchesDir(root), ".keep");
            if (!exists(keep)) write(keep, "");
        }
        catch (Exception)
        {
            // A read-only project is still a valid project.
        }
    }

    void readManifest(string path)
    {
        if (path.endsWith(".toml")) readToml(path);
        else readLegacyJson(path);
    }

    /// Minimal TOML reader for the flat key/value table we need. Values are
    /// basic strings; keys are `name`, `entry` and `description`. Anything
    /// else is ignored so future fields can be added without breaking the GUI.
    void readToml(string path)
    {
        foreach (raw; splitLines(readText(path)))
        {
            auto line = strip(raw);
            if (!line.length || line[0] == '#') continue;
            auto equal = countUntil(line, '=');
            if (equal < 0) continue;
            auto key = strip(line[0 .. equal]);
            auto value = unquoteToml(line[equal + 1 .. $]);
            switch (key)
            {
                case "name":        this.name = value; break;
                case "entry":       this.entry = value; break;
                case "description": this.description = value; break;
                default: break;
            }
        }
    }

    void readLegacyJson(string path)
    {
        auto json = parseJSON(readText(path));
        if (json.type != JSONType.object)
            return;
        if (auto name = "name" in json)
            if (name.type == JSONType.string)
                this.name = name.str;
        if (auto entry = "entry" in json)
            if (entry.type == JSONType.string)
                this.entry = entry.str;
        if (auto description = "description" in json)
            if (description.type == JSONType.string)
                this.description = description.str;
    }
}

/// Strip TOML basic-string quotes and the escapes we emit in the template.
private string unquoteToml(string value)
{
    value = strip(value);
    if (value.length < 2 || value[0] != '"' || value[$-1] != '"')
        return value;
    auto inner = value[1 .. $-1];
    string result;
    for (size_t i = 0; i < inner.length; ++i)
    {
        if (inner[i] != '\\' || i + 1 == inner.length)
        {
            result ~= inner[i];
            continue;
        }
        ++i;
        switch (inner[i])
        {
            case 'n': result ~= '\n'; break;
            case 't': result ~= '\t'; break;
            case 'r': result ~= '\r'; break;
            case '"': result ~= '"'; break;
            case '\\': result ~= '\\'; break;
            default:  result ~= inner[i]; break;
        }
    }
    return result;
}

/// Quote a value for the flat project config we emit.
private string quoteToml(string value)
{
    string result = "\"";
    foreach (char c; value)
    {
        switch (c)
        {
            case '\n': result ~= "\\n"; break;
            case '\t': result ~= "\\t"; break;
            case '\r': result ~= "\\r"; break;
            case '"':  result ~= "\\\""; break;
            case '\\': result ~= "\\\\"; break;
            default:   result ~= c; break;
        }
    }
    return result ~ "\"";
}

/// Make a non-existing sibling of `parent`, e.g. `daimochi-tsugi-1`.
string uniqueProjectPath(string parent, string baseName_)
{
    import std.conv : to;

    auto candidate = buildPath(parent, baseName_);
    for (int index = 1; exists(candidate); ++index)
        candidate = buildPath(parent, baseName_ ~ "-" ~ index.to!string);
    return candidate;
}

/// The folder chosen in the new-project picker is the project root. The sample
/// sources are copied directly into it so the Explorer immediately shows the
/// file decomposition and animation modules.
string newProjectRoot(string chosen)
{
    return absolutePath(chosen);
}

/// Last-resort project root used when no folder picker is available. Give the
/// generated project its own directory under the fallback parent instead of
/// scattering template files into a shared location.
string fallbackProjectRoot()
{
    return uniqueProjectPath(fallbackProjectParent(), "daimochi-tsugi");
}

/// Choice presented by the native first-run modal. No project is opened by
/// default: the user either picks an existing one or scaffolds a new one.
enum ProjectChoice
{
    none,
    openExisting,
    createNew,
}

/// Ask for a directory with the platform's native folder picker. Returns null
/// on cancel or when no picker is installed; callers decide whether to fall
/// back to a documented directory or abort.
private string chooseFolder(string prompt)
{
    version (OSX)
    {
        auto result = execute([
            "osascript", "-e",
            `tell application "System Events" to activate`,
            "-e",
            `set dir to POSIX path of (choose folder with prompt "` ~ prompt ~ `")`,
            "-e", `return dir`,
        ]);
        if (result.status == 0)
        {
            auto path = strip(result.output);
            if (path.length) return path;
        }
    }
    else version (Windows)
    {
        enum scriptHead =
            `Add-Type -AssemblyName System.Windows.Forms; ` ~
            `$d = New-Object System.Windows.Forms.FolderBrowserDialog; ` ~
            `$d.Description = '`;
        enum scriptTail =
            `'; ` ~
            `if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $d.SelectedPath }`;
        auto result = execute(["powershell.exe", "-NoProfile", "-STA",
                               "-Command", scriptHead ~ prompt ~ scriptTail]);
        if (result.status == 0)
        {
            auto path = strip(result.output);
            if (path.length) return path;
        }
    }
    else
    {
        auto zenity = execute(["zenity", "--directory", "--title=" ~ prompt]);
        if (zenity.status == 0)
        {
            auto path = strip(zenity.output);
            if (path.length) return path;
        }
        auto kdialog = execute(["kdialog", "--getexistingdirectory",
                                "--title", prompt]);
        if (kdialog.status == 0)
        {
            auto path = strip(kdialog.output);
            if (path.length) return path;
        }
    }
    return null;
}

/// Ask whether the new project should also be a git repository. A native
/// folder picker cannot carry a checkbox, so this is a second native prompt
/// right after it. Returns false on "No", cancel or when no dialog exists.
bool askInitGit()
{
    enum question = "Also initialize a git repository (branch main) in the project folder?";
    version (OSX)
    {
        auto r = execute(["osascript", "-e",
            `button returned of (display dialog "` ~ question ~
            `" buttons {"No", "Yes"} default button "Yes" with title "New project")`]);
        return r.status == 0 && strip(r.output) == "Yes";
    }
    else version (Windows)
    {
        auto r = execute(["powershell.exe", "-NoProfile", "-Command",
            `Add-Type -AssemblyName System.Windows.Forms; ` ~
            `$r = [System.Windows.Forms.MessageBox]::Show('` ~ question ~
            `', 'New project', 'YesNo'); Write-Output $r`]);
        return r.status == 0 && strip(r.output) == "Yes";
    }
    else
    {
        auto r = execute(["zenity", "--question", "--title=New project",
                          "--text=" ~ question]);
        return r.status == 0;
    }
}

/// `git init -b main` at the project root (no-op when it is already a
/// repository). Returns an error message, or null on success.
string initGitRepo(string dir)
{
    if (exists(buildPath(dir, ".git"))) return null;
    try
    {
        auto r = execute(["git", "init", "-b", "main"], null,
                         Config.none, size_t.max, dir);
        if (r.status != 0) return "git init failed: " ~ strip(r.output);
    }
    catch (Exception e)
        return "git init failed: " ~ e.msg;
    return null;
}

/// Ask where a new project should be created.
string chooseProjectParent()
{
    return chooseFolder("Choose a folder for the new D/OCCT project");
}

/// Ask which existing project directory to open.
string chooseExistingProject()
{
    return chooseFolder("Choose an existing dcad project folder");
}

/// Native modal shown when no project was supplied or found in the launch
/// directory. Cancelling returns `ProjectChoice.none`.
ProjectChoice askProjectChoice()
{
    version (OSX)
    {
        auto result = execute(["osascript", "-e",
            `display dialog "dcad needs a project. Open an existing project, or create a new one?" ` ~
            `buttons {"Open Existing", "Create New", "Cancel"} ` ~
            `default button "Open Existing" cancel button "Cancel"`]);
        if (result.status != 0) return ProjectChoice.none;
        auto answer = strip(result.output);
        if (answer.canFind("Create New")) return ProjectChoice.createNew;
        if (answer.canFind("Open Existing")) return ProjectChoice.openExisting;
    }
    else version (Windows)
    {
        enum script =
            `Add-Type -AssemblyName System.Windows.Forms; ` ~
            `$r = [System.Windows.Forms.MessageBox]::Show(` ~
            `'dcad needs a project. Open an existing project, or create a new one?', ` ~
            `'dcad', [System.Windows.Forms.MessageBoxButtons]::YesNoCancel, ` ~
            `[System.Windows.Forms.MessageBoxIcon]::Question); ` ~
            `if ($r -eq [System.Windows.Forms.DialogResult]::Yes) { Write-Output 'open' } ` ~
            `elseif ($r -eq [System.Windows.Forms.DialogResult]::No) { Write-Output 'new' }`;
        auto result = execute(["powershell.exe", "-NoProfile", "-STA",
                               "-Command", script]);
        if (result.status == 0)
        {
            auto answer = strip(result.output);
            if (answer == "open") return ProjectChoice.openExisting;
            if (answer == "new") return ProjectChoice.createNew;
        }
    }
    else
    {
        auto zenity = execute(["zenity", "--question",
                               "--title=dcad",
                               "--text=Open an existing dcad project, or create a new one?",
                               "--ok-label=Open Existing",
                               "--cancel-label=Create New"]);
        if (zenity.status == 0) return ProjectChoice.openExisting;
        if (zenity.status == 1) return ProjectChoice.createNew;

        auto kdialog = execute(["kdialog", "--yesno",
                                "Open an existing dcad project?"]);
        if (kdialog.status == 0) return ProjectChoice.openExisting;
        if (kdialog.status == 1) return ProjectChoice.createNew;
    }
    return ProjectChoice.none;
}

/// Default location used when the folder picker is cancelled or unavailable.
string fallbackProjectParent()
{
    import std.file : getcwd;

    version (Windows)
    {
        if (auto local = env("LOCALAPPDATA"))
            return buildPath(local, "dcad", "projects");
    }
    else version (Posix)
    {
        if (auto home = env("HOME"))
            return buildPath(home, "dcad-projects");
    }
    return getcwd();
}

private string env(string name)
{
    import core.stdc.stdlib : getenv;
    import std.string : fromStringz, toStringz;

    const value = getenv(name.toStringz);
    return value is null ? null : fromStringz(value).idup;
}
