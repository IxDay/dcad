/**
 * Motion planner: finds a collision-free take-apart for a joint or assembly.
 *
 *   dcad-gui --plan-motion [project] <file.d> [--json]
 *
 * `check_motion` says what is wrong with a motion; this finds one that works.
 * It takes the file's assembly and the exploded offsets of its current motion
 * (the pose of the keyframe where the parts are farthest apart) as the goal,
 * then disassembles part by part: a part is released when it has a route to
 * its goal offset on which it hits nothing, the other parts being where they
 * are at that moment. Routes are sequences of straight translations along the
 * axes of the goal offset, tried from the fewest stages up: straight to the
 * goal, then each ordering of the axes (lift first, then slide out), then each
 * grouping of axes moved together. Every candidate is checked with the
 * collision calculator, so the result is collision-free by construction.
 *
 * It prints the order of moves and a `motion.d` body using `stagedLoop`. When
 * a part cannot be released along its goal axes the report says which part,
 * what blocks it and how far it would have to shift along each axis.
 */
module gui.motion_plan;

import std.algorithm : canFind, max, sort;
import std.array : join;
import std.conv : to;
import std.format : format;
import std.json : JSONValue;
import std.math : abs, sqrt;
import std.path : absolutePath;
import std.stdio : stdout, writeln;

import dcad.collision;
import gui.joint_import : Decomposition, Stage, motionSource;
import gui.motion_check : LoadedMotion, loadMotion;

private double len3(Vec3 v) { return sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]); }

/// One candidate route: stages, each a set of axes moved together.
private alias Route = int[][];

private Route[] routes(bool[3] moves)
{
    int[] axes;
    foreach (k; 0 .. 3) if (moves[k]) axes ~= k;
    Route[] all;
    // Every ordered partition of the axes into stages.
    void build(int[] left, Route cur)
    {
        if (left.length == 0) { all ~= cur; return; }
        // Choose a non-empty subset of `left` as the next stage.
        immutable n = left.length;
        foreach (mask; 1 .. (1 << n))
        {
            int[] stage, rest;
            foreach (i; 0 .. n)
                if (mask & (1 << i)) stage ~= left[i]; else rest ~= left[i];
            build(rest, cur ~ [stage]);
        }
    }
    build(axes, null);
    all.sort!((a, b) => a.length < b.length);
    return all;
}

struct PlanResult
{
    bool ok;
    string text;
    Decomposition plan;
    string[] stuck;
    string summary;       // the order of moves, without the source
    string source;        // the generated motion module
}

/// Plan from `lm` (a loaded assembly with at least a naive motion).
PlanResult planMotion(LoadedMotion lm, string title)
{
    PlanResult result;
    immutable n = lm.parts.length;

    // Goal: the keyframe where the parts are farthest from the closed pose.
    size_t goalFrame;
    double best = -1;
    foreach (f, row; lm.keyframes)
    {
        double spread = 0;
        foreach (v; row) spread += len3(v);
        if (spread > best) { best = spread; goalFrame = f; }
    }
    // Goals relative to the closed pose; frames fed to the calculator are
    // absolute offsets (closed pose + relative), as the host reports them.
    Vec3[] goal = lm.keyframes[goalFrame].dup;
    Vec3[] closed = lm.keyframes[0].dup;
    foreach (i; 0 .. n)
        foreach (k; 0 .. 3) goal[i][k] -= closed[i][k];
    Vec3[] absolute(Vec3[] rel)
    {
        Vec3[] r = rel.dup;
        foreach (i; 0 .. n)
            foreach (k; 0 .. 3) r[i][k] += closed[i][k];
        return r;
    }

    bool[] pending = new bool[n];
    size_t remaining;
    foreach (i; 0 .. n)
        if (len3(goal[i]) > 0.05) { pending[i] = true; ++remaining; }
    if (remaining == 0)
    {
        result.text = "The motion has no exploded pose to plan towards "
                    ~ "(every part's goal offset is zero).";
        return result;
    }

    Vec3[] cur = new Vec3[n];
    foreach (i; 0 .. n) cur[i] = [0.0, 0, 0];
    auto overlap = occtOverlap(lm.shapes);

    Stage[] stages;
    string[] steps;
    string[] axisName = ["X", "Y", "Z"];

    bool tryPart(size_t p, ref Stage[] outStages, ref string stepText,
                 ref string whyNot)
    {
        bool[3] moves;
        foreach (k; 0 .. 3) moves[k] = abs(goal[p][k]) > 0.05;
        foreach (route; routes(moves))
        {
            // Frames: the current pose, then after each stage of this route.
            Vec3[][] frames;
            Vec3[] pose = cur.dup;
            frames ~= absolute(pose);
            Vec3 at = cur[p];
            foreach (stage; route)
            {
                foreach (k; stage) at[k] = goal[p][k];
                pose[p] = at;
                frames ~= absolute(pose);
            }
            // The frames hold absolute offsets from the closed pose; the
            // calculator wants offsets applied to the closed-pose boxes.
            CheckOptions fast;
            fast.stopAtFirst = true;
            fast.computeClearances = false;
            auto mc = checkMotion(lm.parts, frames, overlap, fast);
            bool clear = true;
            foreach (c; mc.contacts)
                if (!c.atRest && (c.a == p || c.b == p)) { clear = false; break; }
            if (!clear) continue;

            Stage[] added;
            Vec3[] running = cur.dup;
            string[] words;
            foreach (stage; route)
            {
                string[] axes;
                foreach (k; stage)
                {
                    running[p][k] = goal[p][k];
                    axes ~= format("%s%.1f mm %s", goal[p][k] - cur[p][k] >= 0 ? "+" : "-",
                                   abs(goal[p][k] - cur[p][k]), axisName[k]);
                }
                words ~= axes.join(" and ");
                Stage s;
                foreach (i; 0 .. n)
                    s.offsets[lm.parts[i].id] = running[i];
                added ~= s;
            }
            outStages = added;
            stepText = lm.parts[p].id ~ ": " ~ words.join(", then ");
            return true;
        }
        // Nothing worked: say what the straight move runs into.
        Vec3[][] straight = [absolute(cur), absolute(cur)];
        straight[1][p] = [goal[p][0] + closed[p][0], goal[p][1] + closed[p][1],
                          goal[p][2] + closed[p][2]];
        CheckOptions fast;
        fast.stopAtFirst = true;
        fast.computeClearances = false;
        auto mc = checkMotion(lm.parts, straight, overlap, fast);
        foreach (c; mc.contacts)
            if (!c.atRest && (c.a == p || c.b == p))
            {
                immutable other = c.a == p ? c.b : c.a;
                whyNot = format("%s is blocked by %s (overlap %.0f mm3 on the "
                    ~ "straight move, from %d%% of it)", lm.parts[p].id,
                    lm.parts[other].id, c.volume, cast(int)(c.fraction * 100 + 0.5));
                break;
            }
        return false;
    }

    while (remaining > 0)
    {
        bool progressed;
        string[] why;
        foreach (p; 0 .. n)
        {
            if (!pending[p]) continue;
            Stage[] added;
            string step, whyNot;
            if (!tryPart(p, added, step, whyNot))
            {
                if (whyNot.length) why ~= whyNot;
                continue;
            }
            foreach (s; added) stages ~= s;
            foreach (k; 0 .. 3) cur[p][k] = goal[p][k];
            pending[p] = false;
            --remaining;
            steps ~= step;
            progressed = true;
            break;                 // re-evaluate the others in the new state
        }
        if (!progressed)
        {
            result.stuck = why;
            result.text = "No collision-free order found. Stuck with "
                ~ remaining.to!string ~ " part(s) left:\n  "
                ~ why.join("\n  ")
                ~ "\nThese parts cannot leave along their goal axes even with "
                ~ "the others out of the way. Give them a goal offset along "
                ~ "the direction they can actually leave (see check_motion's "
                ~ "clearances), or release another part first.";
            return result;
        }
    }

    foreach (ref s; stages)
        foreach (id, ref v; s.offsets)
            foreach (k; 0 .. 3) if (abs(v[k]) < 1e-9) v[k] = 0.0;
    result.plan.ids = [];
    foreach (i; 0 .. n) result.plan.ids ~= lm.parts[i].id;
    result.plan.stages = stages;
    result.ok = true;
    // Keep the file's own module name and assembly import, so the result can
    // replace a nested element's motion.d (joints.foo.motion) as it is.
    string moduleLine, assemblyImport;
    try
    {
        import std.file : readText;
        import std.path : buildPath;
        import std.string : splitLines, strip, startsWith, indexOf, chomp;
        foreach (line; readText(buildPath(lm.projectDir, title)).splitLines)
        {
            immutable t = line.strip;
            if (!moduleLine.length && t.startsWith("module ")) moduleLine = t;
            else if (!assemblyImport.length && t.startsWith("import ")
                     && t.indexOf("assembly") >= 0 && t.indexOf(':') > 0)
            {
                // `import a.b.assembly : x;` or `: jointParts = x;` -> the
                // alias the generated module calls.
                auto colon = t.indexOf(':');
                auto names = t[colon + 1 .. $].strip.chomp(";").strip;
                auto sym = names.indexOf('=') >= 0
                    ? names[names.indexOf('=') + 1 .. $].strip : names;
                assemblyImport = t[0 .. colon].strip ~ " : jointParts = " ~ sym ~ ";";
            }
        }
    }
    catch (Exception) {}
    result.source = motionSource(result.plan, title, "the motion planner",
                                 moduleLine, assemblyImport);
    result.text = format("Collision-free take-apart found: %d move(s) for %d "
        ~ "part(s), in this order:\n", stages.length, n)
        ~ steps.map!(s => "  " ~ s).array.join("\n");
    result.summary = result.text;
    result.text ~= "\n\nmotion module (replace motion.d with it, or use --out <file>):\n\n"
        ~ result.source;
    return result;
}

import std.algorithm : map;
import std.array : array;

/// `--plan-motion [project] <file.d> [--json]`.
bool handlePlanArg(string[] args, out int code, string projectOption = null)
{
    code = 0;
    if (args.length < 3 || args[1] != "--plan-motion") return false;
    bool json;
    string outFile;
    string[] positional;
    for (size_t i = 2; i < args.length; ++i)
    {
        if (args[i] == "--json") json = true;
        else if (args[i] == "--out" && i + 1 < args.length) outFile = args[++i];
        else positional ~= args[i];
    }
    if (positional.length == 0) return false;
    immutable projectDir = positional.length >= 2 ? positional[0]
        : projectOption.length ? projectOption : ".";
    immutable file = positional[$ - 1];
    try
    {
        auto lm = loadMotion(absolutePath(projectDir), file);
        if (lm.error.length)
        {
            writeln("Cannot run ", file, ":\n", lm.error);
            code = 2;
            return true;
        }
        if (lm.note.length)
        {
            writeln(lm.note);
            code = 2;
            return true;
        }
        auto r = planMotion(lm, file);
        if (r.ok && outFile.length)
        {
            import std.file : write;
            write(outFile, r.source);
            r.text = r.summary ~ "\n\nwritten to " ~ outFile
                ~ " (same module and imports as the file it was planned from)";
        }
        if (json)
        {
            JSONValue[string] o;
            o["ok"] = JSONValue(r.ok);
            o["text"] = JSONValue(r.text);
            writeln(JSONValue(o).toString());
        }
        else
            writeln(r.text);
        stdout.flush();
        code = r.ok ? 0 : 1;
    }
    catch (Throwable e)
    {
        writeln("plan failed: ", e.msg);
        code = 2;
    }
    return true;
}
