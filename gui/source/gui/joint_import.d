/**
 * Reference animations and joint models from the carpentry catalogue.
 *
 * A reference joint comes as
 *   - `joints/sources/<id>.json`: every timber as planar face polygons
 *     (metres, Y up), the assembled pose, the exploded offsets;
 *   - `joints/<id>.glb`: the timbers with the reference take-apart animation
 *     baked as glTF translation tracks (the only place the *order* of the
 *     moves exists: which part leaves first, along which axis).
 * Neither is something an agent can read by eye, and the exploded offsets
 * alone are not enough: moving every part straight from closed to exploded
 * makes the key go through the beam.
 *
 *   dcad-gui --glb-motion <file.glb>                 decompose the animation
 *   dcad-gui --import-joint <source.json> --out <dir> [--glb <file.glb>]
 *                                                    write a ready dcad project
 *
 * The animation is cut into translation stages: each stage is a time span in
 * which parts move in a straight line, listed with their offsets in dcad's
 * frame (millimetres, Z up; glTF's (x, y, z) becomes (x, -z, y)). The import
 * writes one file per timber (`polyhedron` of its faces), the assembly, and a
 * `motion.d` using `stagedLoop` with exactly those stages; `--check-motion` on
 * the result is the proof that the stages are collision-free.
 */
module gui.joint_import;

import std.algorithm : canFind, max, min, sort;
import std.array : join, replace;
import std.conv : to;
import std.file : exists, mkdirRecurse, read, readText, remove, write,
                  dirEntries, SpanMode;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.math : abs, sqrt;
import std.path : absolutePath, baseName, buildPath;
import std.stdio : stderr, stdout, writeln;
import std.string : startsWith, toLower;

import gui.platform : resourceRoot;
import gui.project : Project;

alias Vec3 = double[3];

struct Track
{
    string name;
    double[] times;
    Vec3[] values;      // glTF translation, metres
}

struct GlbMotion
{
    string animation;
    Track[] tracks;
    double duration = 0;
}

/// glTF (Y up, metres) to dcad (Z up, millimetres).
Vec3 toDcad(Vec3 g)
{
    return [g[0] * 1000.0, -g[2] * 1000.0, g[1] * 1000.0];
}

private double[] readAccessor(JSONValue gltf, const(ubyte)[] bin, long index,
                              size_t components)
{
    auto acc = gltf["accessors"][cast(size_t) index];
    auto view = gltf["bufferViews"][cast(size_t) acc["bufferView"].integer];
    size_t offset = ("byteOffset" in view ? cast(size_t) view["byteOffset"].integer : 0)
                  + ("byteOffset" in acc ? cast(size_t) acc["byteOffset"].integer : 0);
    immutable count = cast(size_t) acc["count"].integer;
    immutable stride = "byteStride" in view
        ? cast(size_t) view["byteStride"].integer : components * 4;
    double[] out_;
    foreach (i; 0 .. count)
        foreach (c; 0 .. components)
        {
            immutable at = offset + i * stride + c * 4;
            float f = *cast(const(float)*)(bin.ptr + at);
            out_ ~= f;
        }
    return out_;
}

/// The first animation of a GLB, as translation tracks per node.
GlbMotion readGlbMotion(string path)
{
    auto data = cast(const(ubyte)[]) read(path);
    if (data.length < 20 || data[0 .. 4] != cast(const(ubyte)[]) "glTF")
        throw new Exception(path ~ " is not a binary glTF (.glb) file");
    JSONValue gltf;
    const(ubyte)[] bin;
    size_t off = 12;
    while (off + 8 <= data.length)
    {
        immutable len = *cast(const(uint)*)(data.ptr + off);
        immutable type = *cast(const(uint)*)(data.ptr + off + 4);
        off += 8;
        if (type == 0x4E4F534A)
            gltf = parseJSON(cast(string) data[off .. off + len].idup);
        else if (type == 0x004E4942)
            bin = data[off .. off + len];
        off += len;
    }
    GlbMotion m;
    if ("animations" !in gltf || gltf["animations"].array.length == 0)
        throw new Exception(path ~ " has no animation");
    auto anim = gltf["animations"][0];
    m.animation = "name" in anim ? anim["name"].str : "animation";
    foreach (ch; anim["channels"].array)
    {
        if (ch["target"]["path"].str != "translation") continue;
        auto sampler = anim["samplers"][cast(size_t) ch["sampler"].integer];
        Track t;
        auto node = gltf["nodes"][cast(size_t) ch["target"]["node"].integer];
        t.name = "name" in node ? node["name"].str : "node";
        t.times = readAccessor(gltf, bin, sampler["input"].integer, 1);
        auto v = readAccessor(gltf, bin, sampler["output"].integer, 3);
        foreach (i; 0 .. v.length / 3)
            t.values ~= [v[i * 3], v[i * 3 + 1], v[i * 3 + 2]];
        if (t.times.length) m.duration = max(m.duration, t.times[$ - 1]);
        m.tracks ~= t;
    }
    return m;
}

private Vec3 sampleAt(const Track t, double time)
{
    if (t.times.length == 0) return [0, 0, 0];
    if (time <= t.times[0]) return t.values[0];
    if (time >= t.times[$ - 1]) return t.values[$ - 1];
    size_t i = 0;
    while (i + 1 < t.times.length && t.times[i + 1] < time) ++i;
    immutable f = (time - t.times[i]) / (t.times[i + 1] - t.times[i]);
    Vec3 r;
    foreach (k; 0 .. 3)
        r[k] = t.values[i][k] + (t.values[i + 1][k] - t.values[i][k]) * f;
    return r;
}

private double dist(Vec3 a, Vec3 b)
{
    double s = 0;
    foreach (k; 0 .. 3) s += (a[k] - b[k]) * (a[k] - b[k]);
    return sqrt(s);
}

/// One stage of the take-apart: the moment it ends and every part's offset
/// (dcad frame, mm) there. Between two stages every part moves in a line.
struct Stage
{
    double time;
    Vec3[string] offsets;
}

struct Decomposition
{
    bool reversed;            // the file plays assembly forwards: time flipped
    double closedAt;          // when the parts leave the closed pose
    Stage[] stages;
    string[] ids;
}

/**
 * Cut the take-apart half of the animation (from the last moment everything is
 * closed until the end) into translation stages. A stage boundary is where any
 * part starts moving, stops, or changes direction.
 */
Decomposition decompose(GlbMotion m, string[] extraIds = null,
                        Vec3[string] assembled = null)
{
    Decomposition d;
    foreach (t; m.tracks) d.ids ~= t.name;
    foreach (id; extraIds)
        if (!d.ids.canFind(id)) d.ids ~= id;

    // Time grid: every keyframe time of every track.
    double[] grid;
    foreach (t; m.tracks) grid ~= t.times;
    grid.sort();
    double[] g;
    foreach (x; grid)
        if (g.length == 0 || x - g[$ - 1] > 1e-6) g ~= x;
    if (g.length < 2) return d;

    // The mesh positions in the file are NOT the assembled joint: the source
    // lists the offsets that assemble it (`assembled`, glTF metres). Poses are
    // taken relative to that closed joint, in dcad's frame.
    Vec3 closedOffset(string name)
    {
        return name in assembled ? toDcad(assembled[name]) : [0.0, 0, 0];
    }
    Vec3[][] pos;                       // [time][track], dcad mm, relative
    foreach (x; g)
    {
        Vec3[] row;
        foreach (t; m.tracks)
        {
            auto v = toDcad(sampleAt(t, x));
            auto c = closedOffset(t.name);
            row ~= [v[0] - c[0], v[1] - c[1], v[2] - c[2]];
        }
        pos ~= row;
    }

    // Which end of the animation is the assembled joint? The file may play
    // the assembly (apart -> together) or the take-apart. Walk it from the
    // assembled end.
    double startOff = 0, endOff = 0;
    foreach (r; pos[0]) startOff = max(startOff, dist(r, [0.0, 0, 0]));
    foreach (r; pos[$ - 1]) endOff = max(endOff, dist(r, [0.0, 0, 0]));
    d.reversed = startOff > endOff;
    if (d.reversed)
    {
        Vec3[][] flipped;
        foreach_reverse (r; pos) flipped ~= r;
        pos = flipped;
        double[] gt;
        foreach_reverse (x; g) gt ~= g[$ - 1] - x;
        g = gt;
    }

    // Closed = the end of the initial hold at the assembled pose.
    size_t closed = 0;
    foreach (i; 0 .. g.length)
    {
        bool zero = true;
        foreach (v; pos[i])
            if (dist(v, [0.0, 0, 0]) > 0.05) zero = false;
        if (!zero) break;
        closed = i;
    }
    d.closedAt = g[closed];

    // Phases per track: a run of grid steps in which the part moves along one
    // direction. A change of direction or a pause starts a new phase.
    struct Phase { size_t a, b, track; }
    Phase[] phases;
    foreach (ti; 0 .. m.tracks.length)
    {
        bool open;
        Phase cur;
        Vec3 dirPrev;
        foreach (i; closed .. g.length - 1)
        {
            Vec3 step;
            foreach (k; 0 .. 3) step[k] = pos[i + 1][ti][k] - pos[i][ti][k];
            immutable len = dist(step, [0.0, 0, 0]);
            immutable moving = len > 0.8;           // mm per grid step
            Vec3 dir;
            if (moving) dir = [step[0] / len, step[1] / len, step[2] / len];
            bool turned;
            if (moving && open)
                turned = dir[0] * dirPrev[0] + dir[1] * dirPrev[1]
                       + dir[2] * dirPrev[2] < 0.96;
            if (open && (!moving || turned))
            {
                cur.b = i;
                phases ~= cur;
                open = false;
            }
            if (moving && !open)
            {
                cur = Phase(i, i + 1, ti);
                open = true;
            }
            if (moving) { dirPrev = dir; cur.b = i + 1; }
        }
        if (open) phases ~= cur;
    }
    // Eased moves have long, nearly still tails below the detection threshold.
    // Extend every phase over them, so it ends where the part really stops.
    double stepLen(size_t ti, size_t i)
    {
        return dist(pos[i + 1][ti], pos[i][ti]);
    }
    bool along(size_t ti, size_t i, Vec3 dir)
    {
        immutable len = stepLen(ti, i);
        if (len <= 0.02) return false;
        double c = 0;
        foreach (k; 0 .. 3)
            c += (pos[i + 1][ti][k] - pos[i][ti][k]) / len * dir[k];
        return c > 0.9;
    }
    foreach (ref ph; phases)
    {
        Vec3 net;
        foreach (k; 0 .. 3) net[k] = pos[ph.b][ph.track][k] - pos[ph.a][ph.track][k];
        immutable nl = dist(net, [0.0, 0, 0]);
        if (nl < 1e-9) continue;
        foreach (ref c; net) c /= nl;
        while (ph.b + 1 < g.length && along(ph.track, ph.b, net)) ++ph.b;
        while (ph.a > closed && along(ph.track, ph.a - 1, net)) --ph.a;
    }
    phases.sort!((x, y) => x.a != y.a ? x.a < y.a : x.b < y.b);

    // Phases that overlap in time are one stage (simultaneous moves, whose
    // eased starts and ends differ by a few samples); phases that merely
    // follow each other are separate stages.
    size_t[] stageEnds;
    if (phases.length)
    {
        size_t groupEnd = phases[0].b;
        foreach (ph; phases[1 .. $])
        {
            // Simultaneous = overlapping by more than 0.1 s; the eased tails of
            // two consecutive moves overlap by a few samples only.
            if (ph.a < groupEnd && g[groupEnd] - g[ph.a] > 0.1)
                groupEnd = max(groupEnd, ph.b);
            else
            {
                stageEnds ~= groupEnd;
                groupEnd = ph.b;
            }
        }
        stageEnds ~= groupEnd;
    }
    size_t[] kept = [closed];
    kept ~= stageEnds;

    foreach (i; kept)
    {
        Stage s;
        s.time = g[i];
        foreach (ti, t; m.tracks)
            s.offsets[t.name] = [snap(pos[i][ti][0]), snap(pos[i][ti][1]),
                                 snap(pos[i][ti][2])];
        foreach (id; d.ids)
            if (id !in s.offsets) s.offsets[id] = [0.0, 0, 0];
        d.stages ~= s;
    }
    // Drop the closed frame itself and stages equal to their predecessor.
    Stage[] stages;
    foreach (i, s; d.stages)
    {
        if (i == 0) continue;
        if (stages.length && sameOffsets(stages[$ - 1], s, d.ids)) continue;
        if (stages.length == 0 && sameOffsets(d.stages[0], s, d.ids)) continue;
        stages ~= s;
    }
    // A looping file continues with the assembly. The take-apart ends where
    // the parts are farthest from the closed joint.
    size_t best;
    double bestSpread = -1;
    foreach (i, st; stages)
    {
        double spread = 0;
        foreach (id; d.ids) spread += dist(st.offsets[id], [0.0, 0, 0]);
        if (spread > bestSpread + 1.0) { bestSpread = spread; best = i; }
    }
    if (stages.length) stages = stages[0 .. best + 1];
    d.stages = stages;
    return d;
}

/// Offsets under 1 mm are the eased tail of another move, not a real offset.
private double snap(double v)
{
    return abs(v) < 1.0 ? 0.0 : round1(v);
}

private double round1(double v)
{
    import std.math : round;
    immutable r = round(v * 10.0) / 10.0;
    return r == 0 ? 0.0 : r;     // no negative zero
}

private bool sameOffsets(Stage a, Stage b, string[] ids)
{
    foreach (id; ids)
        if (dist(a.offsets[id], b.offsets[id]) > 0.05) return false;
    return true;
}

private string num(double v)
{
    immutable r = round1(v);
    return r == cast(long) r ? (cast(long) r).to!string : format("%.1f", r);
}

/// Human-readable translation stages: the answer to "in which order and along
/// which axis do the parts move".
string describeStages(Decomposition d, GlbMotion m)
{
    string[] lines;
    lines ~= format("animation \"%s\", %.1f s; tracks: %s", m.animation,
                    m.duration, d.ids.join(", "));
    lines ~= format("%sthe joint is closed until t=%.2f s; the take-apart below "
        ~ "runs from there. Offsets are mm from the closed joint, in dcad's "
        ~ "frame (X, Y, Z up), converted from glTF's (x, y, z) as (x, -z, y).",
        d.reversed ? "(the file plays the assembly, so its time axis is "
                     ~ "reversed here) " : "", d.closedAt);
    Vec3[string] prev;
    foreach (id; d.ids) prev[id] = [0.0, 0, 0];
    foreach (i, s; d.stages)
    {
        string[] moves;
        foreach (id; d.ids)
        {
            Vec3 delta;
            foreach (k; 0 .. 3) delta[k] = s.offsets[id][k] - prev[id][k];
            if (dist(delta, [0.0, 0, 0]) < 0.05) continue;
            string[] axes;
            foreach (k, name; ["X", "Y", "Z"])
                if (abs(delta[k]) > 0.05)
                    axes ~= format("%s%s mm %s", delta[k] > 0 ? "+" : "-",
                                   num(abs(delta[k])), name);
            moves ~= id ~ " " ~ axes.join(", ");
        }
        lines ~= format("stage %d (until t=%.2f s): %s", i + 1, s.time,
                        moves.join("; "));
        prev = s.offsets.dup;
    }
    return lines.join("\n");
}

private string poseLiteral(Vec3[string] offsets, string[] ids, string indent)
{
    string[] parts;
    foreach (id; ids)
        parts ~= format("%s    \"%s\": [%.1f, %.1f, %.1f]", indent, id,
                        offsets[id][0] + 0.0, offsets[id][1] + 0.0,
                        offsets[id][2] + 0.0);
    return "[\n" ~ parts.join(",\n") ~ ",\n" ~ indent ~ "]";
}

/// `motion.d` for the decomposed reference animation.
string motionSource(Decomposition d, string title,
                    string origin = "the reference animation",
                    string moduleLine = null, string assemblyImport = null)
{
    Vec3[string] zero;
    foreach (id; d.ids) zero[id] = [0.0, 0, 0];
    string code = "/**\n * Take-apart of " ~ title ~ ", from " ~ origin ~ ": every stage is a\n"
        ~ " * straight translation of one or more parts, in the order listed. Verified with `dcad-gui --check-motion motion.d`.\n */\n"
        ~ (moduleLine.length ? moduleLine : "module motion;") ~ "\n\nimport utils : NamedPart, Pose, stagedLoop;\n"
        ~ (assemblyImport.length ? assemblyImport : "import assembly : jointParts;") ~ "\n\n"
        ~ "Pose[] poses()\n{\n    Pose closed = " ~ poseLiteral(zero, d.ids, "    ") ~ ";\n";
    string[] names;
    foreach (i, s; d.stages)
    {
        immutable name = "stage" ~ (i + 1).to!string;
        names ~= name;
        code ~= "    Pose " ~ name ~ " = " ~ poseLiteral(s.offsets, d.ids, "    ")
              ~ ";\n";
    }
    code ~= "    return stagedLoop(closed, [" ~ names.join(", ") ~ "]);\n}\n\n"
          ~ "/// Run this file on its own: the joint and its take-apart.\n"
          ~ "NamedPart[] dcadParts() { return jointParts(); }\nPose[] dcadPoses() { return poses(); }\n";
    return code;
}

private string moduleName(string id)
{
    return id.replace("-", "_");
}

private string niceName(string id, string name)
{
    return name.length ? name : id;
}

/// Write a dcad project for the joint described by `sourceJson`.
/// `glb` (optional) supplies the staged take-apart; without it the project
/// gets the naive closed -> exploded motion from the source's offsets.
string importJoint(string sourceJson, string outDir, string glb,
                   string prefix = null)
{
    // `prefix` (e.g. "joints.hako_sen_tsugi") puts the joint inside an existing
    // project as an element: namespaced modules, the project's own utils.d and
    // no project scaffolding.
    immutable nested = prefix.length > 0;
    string qual(string m) { return nested ? prefix ~ "." ~ m : m; }
    auto entry = parseJSON(readText(sourceJson))[0];
    immutable id = entry["id"].str;
    immutable title = "title" in entry ? entry["title"].str : id;
    outDir = absolutePath(outDir);

    if (nested)
    {
        import std.file : mkdirRecurse;
        mkdirRecurse(outDir);
        write(buildPath(outDir, "geometry.d"), geometrySource(qual("geometry")));
    }
    else
    {
        auto project = Project.create(outDir, resourceRoot());
        // Replace the template's sample timbers with the imported ones.
        foreach (name; ["main.d", "motion.d", "part_a.d", "part_b.d", "key.d",
                        "dimensions.d", "README.md"])
            if (exists(buildPath(outDir, name))) remove(buildPath(outDir, name));
    }

    Vec3[string] assembled;
    if ("assemble" in entry)
        foreach (key, v; entry["assemble"].object)
            assembled[key] = [v[0].floating, v[1].floating, v[2].floating];

    struct PieceOut { string id, name, module_; }
    PieceOut[] pieces;
    foreach (p; entry["pieces"].array)
    {
        immutable pid = p["id"].str;
        immutable mod = moduleName(pid);
        pieces ~= PieceOut(pid, niceName(pid, "name" in p ? p["name"].str : ""), mod);
        string[] solids;
        foreach (solid; p["solids"].array)
        {
            string[] faces;
            foreach (face; solid["faces"].array)
            {
                string[] pts;
                foreach (pt; face["points"].array)
                {
                    // The faces are the baked mesh; the joint is closed after
                    // the assemble offset.
                    Vec3 g = [pt[0].floating, pt[1].floating, pt[2].floating];
                    if (pid in assembled)
                        foreach (k; 0 .. 3) g[k] += assembled[pid][k];
                    auto m = toDcad(g);
                    pts ~= format("[%.3f, %.3f, %.3f]", m[0], m[1], m[2]);
                }
                faces ~= "        [" ~ pts.join(", ") ~ "]";
            }
            solids ~= "polyhedron([\n" ~ faces.join(",\n") ~ "\n    ])";
        }
        immutable material = pid.startsWith("key") ? "#8a5a2b" : "wood";
        immutable build_ = solids.length == 1
            ? "    return " ~ solids[0] ~ ";"
            : "    return compound(" ~ solids.join(",\n        ") ~ ");";
        write(buildPath(outDir, mod ~ ".d"),
            "/**\n * " ~ niceName(pid, "name" in p ? p["name"].str : "")
            ~ " of " ~ title ~ ": the timber as planar faces (mm, Z up), in its\n"
            ~ " * closed position. Generated by `dcad-gui --import-joint`.\n */\n"
            ~ "module " ~ qual(mod) ~ ";\n\n"
            ~ "import dcad.shape : Shape;\nimport utils : compound, sourceFile;\n"
            ~ "import " ~ (nested ? qual("geometry") : "utils") ~ " : polyhedron;\n\n"
            ~ "/// This file, carried by the part so a click in the preview opens it.\n"
            ~ "enum source = sourceFile(__MODULE__);\n\n"
            ~ "Shape build()\n{\n" ~ build_ ~ "\n}\n\n"
            ~ "string dcadMaterial() { return \"" ~ material ~ "\"; }\n");
    }

    // Motion: staged from the reference animation, else the naive two poses.
    string[] ids;
    foreach (p; pieces) ids ~= p.id;
    string report;
    if (glb.length)
    {
        auto m = readGlbMotion(glb);
        auto d = decompose(m, ids, assembled);
        report = describeStages(d, m);
        write(buildPath(outDir, "motion.d"), motionSource(d, title, "the reference animation",
            nested ? "module " ~ qual("motion") ~ ";" : null,
            nested ? "import " ~ qual("assembly") ~ " : jointParts;" : null));
    }
    else
    {
        Vec3[string] exploded, closed;
        foreach (i2; ids) { closed[i2] = [0.0, 0, 0]; exploded[i2] = [0.0, 0, 0]; }
        // Apart = the baked mesh position = minus the assemble offset.
        foreach (key, v; assembled)
            if (key in exploded)
            {
                auto o = toDcad(v);
                exploded[key] = [-o[0] + 0.0, -o[1] + 0.0, -o[2] + 0.0];
            }
        Decomposition d;
        d.ids = ids;
        Stage s;
        s.offsets = exploded;
        d.stages = [s];
        report = "no --glb given: motion.d moves every part straight from closed "
               ~ "to the source's exploded offsets. That is usually NOT collision-free; "
               ~ "pass the reference .glb to get the real order of moves.";
        write(buildPath(outDir, "motion.d"), motionSource(d, title, "the reference animation",
            nested ? "module " ~ qual("motion") ~ ";" : null,
            nested ? "import " ~ qual("assembly") ~ " : jointParts;" : null));
    }

    string imports, parts;
    foreach (p; pieces)
    {
        imports ~= "import " ~ qual(p.module_) ~ " : " ~ p.module_ ~ "Build = build, "
                ~ p.module_ ~ "Source = source;\n";
        parts ~= "        NamedPart(\"" ~ p.id ~ "\", \"" ~ p.name ~ "\", "
              ~ p.module_ ~ "Build(), \""
              ~ (p.id.startsWith("key") ? "#8a5a2b" : "wood") ~ "\", "
              ~ p.module_ ~ "Source),\n";
    }
    write(buildPath(outDir, "assembly.d"),
        "/**\n * " ~ title ~ ": the closed joint. One file per timber (part_a.d, ...); this\n"
        ~ " * file only places them. Run it on its own for the closed joint.\n */\n"
        ~ "module " ~ qual("assembly") ~ ";\n\nimport dcad.shape : Shape;\n"
        ~ "import utils : NamedPart, assemble;\n"
        ~ imports ~ "\nNamedPart[] jointParts()\n{\n    return [\n" ~ parts
        ~ "    ];\n}\n\nShape build() { return assemble(jointParts()); }\n"
        ~ "NamedPart[] dcadParts() { return jointParts(); }\n");
    if (nested)
    {
        // An element of a bigger project: the parent composes it, so no
        // entry point; assembly.d and motion.d run on their own.
        return report;
    }
    write(buildPath(outDir, "main.d"),
        "/**\n * " ~ title ~ " — the project's entry point: the closed joint and its\n"
        ~ " * take-apart animation. Open a timber's file to see it alone.\n */\n"
        ~ "module joint_main;\n\nimport dcad.shape : Shape;\n"
        ~ "import utils : NamedPart, Pose;\nimport assembly : build, jointParts;\n"
        ~ "import motion : poses;\n\n"
        ~ "Shape dcadMain() { return build(); }\n"
        ~ "NamedPart[] dcadParts() { return jointParts(); }\n"
        ~ "Pose[] dcadPoses() { return poses(); }\n");
    write(buildPath(outDir, "README.md"),
        "# " ~ title ~ "\n\nImported by `dcad-gui --import-joint` from the carpentry "
        ~ "catalogue (`" ~ baseName(sourceJson) ~ "`" ~ (glb.length ? " + `" ~ baseName(glb) ~ "`" : "")
        ~ ").\n\nOpen `main.d` for the joint and its animation; check it with "
        ~ "`dcad-gui -C . --check-motion motion.d`.\n\n```\n" ~ report ~ "\n```\n");
    return report;
}

/// A self-contained `polyhedron` for imported elements, so they do not depend
/// on the parent project's utils.d having it.
private string geometrySource(string moduleName)
{
    return "/**\n * Solid from planar faces, for the timbers imported from the carpentry\n"
        ~ " * catalogue. Generated by `dcad-gui --import-joint`.\n */\n"
        ~ "module " ~ moduleName ~ ";\n\n"
        ~ "import dcad.shape : Shape, checkOcct;\n"
        ~ "import dcad.occt.topology : TopoDS_Shape, dcad_shape_free;\n\n"
        ~ "extern(C) nothrow @nogc int dcad_guarded_polyhedron(const(double)* pts, "
        ~ "const(int)* counts, int nFaces, void** out_);\n\n"
        ~ "/// Each face is a list of its corner points in millimetres; the faces must\n"
        ~ "/// close up into a watertight shell.\n"
        ~ "Shape polyhedron(double[3][][] faces)\n{\n"
        ~ "    double[] pts;\n    int[] counts;\n"
        ~ "    foreach (face; faces)\n    {\n"
        ~ "        counts ~= cast(int) face.length;\n"
        ~ "        foreach (v; face) pts ~= v[];\n    }\n"
        ~ "    void* made;\n"
        ~ "    checkOcct(dcad_guarded_polyhedron(pts.ptr, counts.ptr, cast(int) faces.length, &made),\n"
        ~ "              \"polyhedron\");\n"
        ~ "    auto shape = new Shape(*cast(TopoDS_Shape*) made);\n"
        ~ "    dcad_shape_free(made);\n    return shape;\n}\n";
}

/// `--glb-motion <file.glb>` and `--import-joint <source.json> --out <dir>
/// [--glb <file.glb>]`. Returns true when the arguments were such a request.
/// Download a catalogue joint (github.com/IxDay/carpentry: `joints/<id>.glb`
/// and `joints/sources/<id>.json`) and import it into `outDir`.
string fetchJoint(string id, string outDir, string prefix = null,
                  string repo = "IxDay/carpentry", string branch = "main")
{
    import std.file : mkdirRecurse, exists, getSize;
    import std.path : buildPath;
    import std.regex : matchFirst, regex;
    import gui.proc : ProcSpec, runBounded;
    if (matchFirst(id, regex(`^[A-Za-z0-9_-]+$`)).empty)
        throw new Exception("bad joint id: " ~ id);
    immutable work = buildPath(outDir ~ ".fetch");
    mkdirRecurse(work);
    immutable base = "https://raw.githubusercontent.com/" ~ repo ~ "/" ~ branch ~ "/joints/";
    string[2] files = [buildPath(work, id ~ ".json"), buildPath(work, id ~ ".glb")];
    string[2] urls = [base ~ "sources/" ~ id ~ ".json", base ~ id ~ ".glb"];
    foreach (i; 0 .. 2)
    {
        ProcSpec spec;
        spec.argv = ["curl", "-fsSL", "--max-time", "60", "-o", files[i], urls[i]];
        spec.timeoutSeconds = 90;
        spec.label = "fetch " ~ urls[i];
        auto run = runBounded(spec);
        if (run.status != 0 || !exists(files[i]) || getSize(files[i]) == 0)
            throw new Exception("could not download " ~ urls[i] ~ "\n" ~ run.output
                ~ "\nThe id is the catalogue name, e.g. hako-sen-tsugi "
                ~ "(joints/<id>.glb must exist in " ~ repo ~ ").");
    }
    auto report = importJoint(files[0], outDir, files[1], prefix);
    import std.file : rmdirRecurse;
    try rmdirRecurse(work); catch (Exception) {}
    return report;
}

bool handleJointArgs(string[] args, out int code)
{
    code = 0;
    if (args.length < 3) return false;
    try
    {
        if (args[1] == "--fetch-joint")
        {
            string outDir, prefix;
            for (size_t i = 3; i + 1 < args.length; ++i)
            {
                if (args[i] == "--out") outDir = args[i + 1];
                else if (args[i] == "--module-prefix") prefix = args[i + 1];
            }
            if (!outDir.length)
            {
                stderr.writeln("--fetch-joint <id> needs --out <directory>");
                code = 2;
                return true;
            }
            writeln(fetchJoint(args[2], outDir, prefix));
            return true;
        }
        if (args[1] == "--glb-motion")
        {
            // --source <source.json> supplies the assembled-pose offsets, which
            // say which end of the animation is the closed joint.
            Vec3[string] assembled;
            string[] ids;
            for (size_t i = 3; i + 1 < args.length; ++i)
                if (args[i] == "--source")
                {
                    auto entry = parseJSON(readText(args[i + 1]))[0];
                    if ("assemble" in entry)
                        foreach (key, v; entry["assemble"].object)
                            assembled[key] = [v[0].floating, v[1].floating,
                                              v[2].floating];
                    foreach (p; entry["pieces"].array) ids ~= p["id"].str;
                }
            auto m = readGlbMotion(args[2]);
            writeln(describeStages(decompose(m, ids, assembled), m));
            return true;
        }
        if (args[1] == "--import-joint")
        {
            string outDir, glb;
            for (size_t i = 3; i < args.length; ++i)
            {
                if (args[i] == "--out" && i + 1 < args.length) outDir = args[++i];
                else if (args[i] == "--glb" && i + 1 < args.length) glb = args[++i];
            }
            if (!outDir.length)
            {
                stderr.writeln("--import-joint needs --out <directory>");
                code = 2;
                return true;
            }
            writeln(importJoint(args[2], outDir, glb));
            writeln("\nproject written to ", absolutePath(outDir));
            return true;
        }
    }
    catch (Exception e)
    {
        stderr.writeln("error: ", e.msg);
        code = 2;
        return true;
    }
    return false;
}

unittest
{
    // Part "a" slides 0.1 m along glTF +x during 0..1 s, then part "b" rises
    // 0.05 m along glTF +y during 1..2 s. In dcad's frame that is +100 mm X
    // for a, then +50 mm Z for b: two stages.
    GlbMotion m;
    m.animation = "test";
    Track a, b;
    a.name = "a";
    b.name = "b";
    foreach (i; 0 .. 41)
    {
        immutable t = i * 0.05;
        a.times ~= t;
        b.times ~= t;
        immutable fa = t < 0.2 ? 0.0 : t > 1.0 ? 1.0 : (t - 0.2) / 0.8;
        immutable fb = t < 1.2 ? 0.0 : t > 2.0 ? 1.0 : (t - 1.2) / 0.8;
        a.values ~= [0.1 * fa, 0.0, 0.0];
        b.values ~= [0.0, 0.05 * fb, 0.0];
    }
    m.tracks = [a, b];
    auto d = decompose(m);
    assert(d.stages.length == 2, "two sequential moves are two stages");
    assert(abs(d.stages[0].offsets["a"][0] - 100.0) < 0.2);
    assert(abs(d.stages[0].offsets["b"][2]) < 0.2);
    assert(abs(d.stages[1].offsets["b"][2] - 50.0) < 0.2);
}
