/**
 * Pure helpers for renaming and moving project files.
 *
 * Every `.d` file of a project declares a module that matches its path
 * (`foundation/fl/x.d` is `foundation.fl.x`). When a file or folder moves,
 * the module declarations and the imports that name it must follow, or the
 * project stops compiling.
 */
module gui.project_files;

import std.algorithm.searching : startsWith;
import std.array : replace, split, join;
import std.conv : to;
import std.file : exists;
import std.path : buildPath;
import std.string : strip;

/// Module name implied by a project-relative path: "a/b/c.d" -> "a.b.c".
string moduleOf(string relPath)
{
    if (relPath.length > 2 && relPath[$ - 2 .. $] == ".d")
        relPath = relPath[0 .. $ - 2];
    return relPath.replace("/", ".");
}

private bool isNameChar(char c) pure nothrow @nogc
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_';
}

/// Replace `from` with `to` where it stands as a whole dotted name.
private string replaceWholeName(string line, string from, string to)
{
    string result;
    size_t i;
    while (i < line.length)
    {
        immutable end = i + from.length;
        immutable boundaryBefore = i == 0 ||
            !(isNameChar(line[i - 1]) || line[i - 1] == '.');
        if (end <= line.length && line[i .. end] == from && boundaryBefore &&
            (end == line.length || !(isNameChar(line[end]) || line[end] == '.')))
        {
            result ~= to;
            i = end;
        }
        else
            result ~= line[i++];
    }
    return result;
}

private bool isModuleLine(string line)
{
    auto text = line.strip;
    foreach (prefix; ["public ", "private ", "static "])
        if (text.startsWith(prefix))
            text = text[prefix.length .. $].strip;
    return text.startsWith("import ") || text.startsWith("module ");
}

/// Rewrite the `module` and `import` lines of `text` for the given
/// (old, new) module name pairs. Other lines are left alone, so identifiers
/// that merely share a module's name are not touched.
string rewriteModuleRefs(string text, const string[2][] renames)
{
    if (renames.length == 0) return text;
    string[] lines = text.split("\n");
    foreach (ref line; lines)
    {
        if (!isModuleLine(line)) continue;
        foreach (rename; renames)
            line = replaceWholeName(line, rename[0], rename[1]);
    }
    return lines.join("\n");
}

/// First free `<stem><ext>`, then `<stem>-1<ext>`, `<stem>-2<ext>`, ... in `dir`.
string uniqueFilePath(string dir, string stem, string ext)
{
    auto path = buildPath(dir, stem ~ ext);
    for (int n = 1; exists(path); ++n)
        path = buildPath(dir, stem ~ "-" ~ n.to!string ~ ext);
    return path;
}

unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, write;
    auto dir = buildPath(tempDir, "dcad-unique-test");
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    assert(uniqueFilePath(dir, "carpentry", ".svg") == buildPath(dir, "carpentry.svg"));
    write(buildPath(dir, "carpentry.svg"), "");
    assert(uniqueFilePath(dir, "carpentry", ".svg") == buildPath(dir, "carpentry-1.svg"));
    write(buildPath(dir, "carpentry-1.svg"), "");
    assert(uniqueFilePath(dir, "carpentry", ".svg") == buildPath(dir, "carpentry-2.svg"));
}

unittest
{
    assert(moduleOf("a/b/c.d") == "a.b.c");
    assert(moduleOf("utils.d") == "utils");

    immutable string[2][] one = [["basement.plank", "pad.plank"]];
    auto text = "module basement.plank;\nimport basement.plank : x;\n"
              ~ "// basement.plank is fine\nauto plank = 1;\n"
              ~ "import basement.plank_extra;";
    auto changed = rewriteModuleRefs(text, one);
    assert(changed == "module pad.plank;\nimport pad.plank : x;\n"
                    ~ "// basement.plank is fine\nauto plank = 1;\n"
                    ~ "import basement.plank_extra;");

    immutable string[2][] root = [["motion", "moves"]];
    assert(rewriteModuleRefs("import motion : poses;\nPose[] motion;", root)
           == "import moves : poses;\nPose[] motion;");
}
