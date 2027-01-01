/**
 * Headless collision check of a project's motion.
 *
 *   dcad-gui --check-motion <project-dir> <file.d> [--json]
 *
 * Compiles and runs the file exactly as the GUI does (same plugin cache), then
 * runs the collision calculator (`dcad.collision`) over its animation and
 * prints what collides, when, and how to get out. Exit status: 0 no collision,
 * 1 collisions found, 2 the file could not be run.
 *
 * It runs in its own process on purpose: the agent and the Collisions button
 * call it without touching the GUI's loaded plugin, and a failure in OCCT
 * cannot take the editor down.
 */
module gui.motion_check;

import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
import std.json : JSONValue;
import std.path : absolutePath, buildPath;
import std.stdio : stderr, stdout, writeln;

import dcad.collision;
import gui.platform : processId, resourceRoot;
import gui.script_host : ScriptHost;

private extern(C) nothrow @nogc void dcad_bbox(const(void)* shape, double* six);

/// Names for the usual 5-frame take-apart loop; other lengths are numbered.
string[] frameNames(size_t frames)
{
    if (frames == 5)
        return ["closed", "hold", "exploded", "hold", "closed"];
    string[] names;
    foreach (i; 0 .. frames) names ~= "frame " ~ i.to!string;
    return names;
}

struct MotionReport
{
    bool ran;
    string error;
    MotionCheck check;
    PartInfo[] parts;
    string text;
}

private void removeQuietly(string dir)
{
    try rmdirRecurse(dir);
    catch (Exception) {}
}

/// A project file run, with everything the collision tools need. Keep it
/// alive while the shapes are used: they belong to the loaded plugin.
final class LoadedMotion
{
    ScriptHost host;
    PartInfo[] parts;
    const(void)*[] shapes;
    Vec3[][] keyframes;
    string error;
    string projectDir;
    string file;
    string note;          // set when there is nothing to check
    private string work;

    ~this() { removeQuietly(work); }
}

/// Compile and run `file` of `projectDir`; collect parts, shapes and keyframes.
LoadedMotion loadMotion(string projectDir, string file)
{
    auto lm = new LoadedMotion;
    lm.projectDir = projectDir;
    lm.file = file;
    immutable root = resourceRoot();
    lm.work = buildPath(tempDir(), "dcad-motion-" ~ processId.to!string);
    mkdirRecurse(lm.work);
    lm.host = new ScriptHost(lm.work, root, projectDir);
    immutable path = buildPath(projectDir, file);
    if (!exists(path))
    {
        lm.error = "no such file: " ~ file;
        return lm;
    }
    auto source = readText(path);
    auto prepared = lm.host.prepare(source, null);
    auto run = lm.host.runPrepared(prepared, source);
    if (!run.ok())
    {
        lm.error = run.error.length ? run.error : "the file failed to run";
        return lm;
    }
    immutable count = lm.host.animPartCount();
    immutable frames = lm.host.animPoseFrames();
    if (count < 2 || frames < 2)
    {
        lm.note = "Motion check: " ~ file ~ " has "
            ~ (count < 2 ? "fewer than two parts" : "no motion (dcadPoses)")
            ~ ", nothing to check.";
        return lm;
    }
    foreach (i; 0 .. count)
    {
        auto shape = lm.host.animPartShape(i);
        lm.shapes ~= shape;
        PartInfo info;
        info.id = lm.host.animPartId(i);
        info.name = lm.host.animPartName(i);
        if (shape !is null) dcad_bbox(shape, info.box.ptr);
        lm.parts ~= info;
    }
    foreach (f; 0 .. frames)
    {
        auto offsets = lm.host.animPose(cast(double) f / (frames - 1), count);
        Vec3[] row;
        foreach (i; 0 .. count)
            row ~= [offsets[i * 3], offsets[i * 3 + 1], offsets[i * 3 + 2]];
        lm.keyframes ~= row;
    }
    return lm;
}

/// Run `file` of `projectDir` and check its motion.
MotionReport checkProjectMotion(string projectDir, string file,
                                CheckOptions options = CheckOptions())
{
    MotionReport report;
    auto lm = loadMotion(projectDir, file);
    if (lm.error.length) { report.error = lm.error; return report; }
    report.ran = true;
    if (lm.note.length) { report.text = lm.note; return report; }
    report.parts = lm.parts;
    report.check = checkMotion(lm.parts, lm.keyframes, occtOverlap(lm.shapes),
                               options);
    report.text = describe(report.check, report.parts,
                           frameNames(lm.keyframes.length));
    return report;
}

private JSONValue toJson(MotionReport r)
{
    JSONValue[string] root;
    root["ok"] = JSONValue(r.ran);
    if (!r.ran) { root["error"] = JSONValue(r.error); return JSONValue(root); }
    JSONValue[] contacts;
    foreach (c; r.check.contacts)
    {
        JSONValue[string] o;
        o["a"] = JSONValue(cast(long) c.a);
        o["b"] = JSONValue(cast(long) c.b);
        o["aId"] = JSONValue(r.parts[c.a].id);
        o["bId"] = JSONValue(r.parts[c.b].id);
        o["aName"] = JSONValue(r.parts[c.a].name);
        o["bName"] = JSONValue(r.parts[c.b].name);
        o["atRest"] = JSONValue(c.atRest);
        o["t"] = JSONValue(c.t);
        o["endT"] = JSONValue(c.endT);
        o["volume"] = JSONValue(c.volume);
        contacts ~= JSONValue(o);
    }
    root["collisions"] = JSONValue(cast(long) r.check.collisions);
    root["contacts"] = JSONValue(contacts);
    root["text"] = JSONValue(r.text);
    return JSONValue(root);
}

/// `--check-motion` entry point. Returns true when the arguments were such a
/// request (the process then exits with `code`).
bool handleMotionCheckArg(string[] args, out int code, string projectOption = null)
{
    code = 0;
    if (args.length < 3 || args[1] != "--check-motion") return false;
    // `--check-motion [project-dir] <file> [--json]`; the project may also come
    // from the global -C/--project option, else it is the current directory.
    bool json;
    string[] positional;
    foreach (a; args[2 .. $])
    {
        if (a == "--json") json = true;
        else positional ~= a;
    }
    if (positional.length == 0) return false;
    immutable projectDir = positional.length >= 2 ? positional[0]
        : projectOption.length ? projectOption : ".";
    immutable file = positional[$ - 1];

    MotionReport report;
    try
        report = checkProjectMotion(absolutePath(projectDir), file);
    catch (Throwable e)
    {
        report.error = "motion check failed: " ~ e.msg;
    }
    if (json)
        writeln(toJson(report).toString());
    else if (!report.ran)
        writeln("Motion check could not run ", file, ":\n", report.error);
    else
        writeln(report.text);
    stdout.flush();
    code = !report.ran ? 2 : report.check.collisions > 0 ? 1 : 0;
    return true;
}
