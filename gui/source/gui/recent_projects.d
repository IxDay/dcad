/**
 * App-level project memory.
 *
 * dcad keeps this list outside any project so a fresh launch can reopen the
 * project the user had open last, even when the process starts in an unrelated
 * working directory (Finder, Start menu, a terminal elsewhere). Project data
 * itself stays in `<project>/.dcad/`; this file only records paths and names.
 *
 * `DCAD_APP_STATE_DIR` relocates the store for tests and automation.
 */
module gui.recent_projects;

import std.file : exists, mkdirRecurse, readText, tempDir, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : absolutePath, buildNormalizedPath, buildPath;
import std.process : environment;

/// Keep the list small; it is a convenience, not a project database.
enum size_t maxRecentProjects = 20;

struct RecentProject
{
    string path;
    string name;
}

string appStateDir()
{
    auto overrideDir = environment.get("DCAD_APP_STATE_DIR", "");
    if (overrideDir.length) return overrideDir;

    version (Windows)
    {
        auto roaming = environment.get("APPDATA", "");
        if (roaming.length) return buildPath(roaming, "dcad");
        auto local = environment.get("LOCALAPPDATA", "");
        if (local.length) return buildPath(local, "dcad");
        auto profile = environment.get("USERPROFILE", "");
        if (profile.length)
            return buildPath(profile, "AppData", "Roaming", "dcad");
    }
    else version (OSX)
    {
        auto home = environment.get("HOME", "");
        if (home.length)
            return buildPath(home, "Library", "Application Support", "dcad");
    }
    else
    {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length) return buildPath(xdg, "dcad");
        auto home = environment.get("HOME", "");
        if (home.length) return buildPath(home, ".config", "dcad");
    }

    return buildPath(tempDir(), "dcad-state");
}

string recentProjectsPath()
{
    return buildPath(appStateDir(), "projects.json");
}

/// Projects opened or created by dcad, most recent first. A missing or corrupt
/// file is treated as an empty list so startup can fall back to the chooser.
RecentProject[] recentProjects()
{
    RecentProject[] result;
    try
    {
        immutable path = recentProjectsPath();
        if (!exists(path)) return result;
        auto document = parseJSON(readText(path));
        if (document.type != JSONType.object) return result;
        auto projects = "projects" in document;
        if (projects is null || projects.type != JSONType.array) return result;

        foreach (item; projects.array)
        {
            if (item.type != JSONType.object) continue;
            auto pathValue = "path" in item;
            if (pathValue is null || pathValue.type != JSONType.string ||
                !pathValue.str.length)
                continue;
            RecentProject entry;
            entry.path = pathValue.str;
            if (auto nameValue = "name" in item)
                if (nameValue.type == JSONType.string)
                    entry.name = nameValue.str;
            result ~= entry;
            if (result.length >= maxRecentProjects) break;
        }
    }
    catch (Exception)
    {
        // State is a convenience; never block startup on a bad cache file.
    }
    return result;
}

/// Move `root` to the front of the list. Write failures are ignored: a
/// read-only home directory must not stop a project from opening.
void rememberProject(string root, string name)
{
    if (!root.length) return;

    string normalized;
    try
        normalized = absolutePath(root).buildNormalizedPath;
    catch (Exception)
        normalized = root;

    RecentProject[] entries;
    entries ~= RecentProject(normalized, name);
    foreach (entry; recentProjects())
    {
        if (entry.path == normalized) continue;
        entries ~= entry;
    }
    if (entries.length > maxRecentProjects)
        entries = entries[0 .. maxRecentProjects];

    JSONValue[] items;
    foreach (entry; entries)
    {
        JSONValue[string] item;
        item["path"] = JSONValue(entry.path);
        item["name"] = JSONValue(entry.name);
        items ~= JSONValue(item);
    }
    JSONValue[string] document;
    document["version"] = JSONValue(1);
    document["projects"] = JSONValue(items);

    try
    {
        mkdirRecurse(appStateDir());
        write(recentProjectsPath(), JSONValue(document).toString() ~ "\n");
    }
    catch (Exception)
    {
        // See above: remembering is best-effort.
    }
}
