/**
 * Collision check for take-apart motions.
 *
 * A motion is a list of keyframes (one 3D offset per part); between two
 * keyframes every part moves in a straight line. So the motion is a chain of
 * translation segments, and a collision is two parts that overlap, by more
 * than touching, somewhere along one of those segments.
 *
 * The check decomposes the motion exactly that way:
 *   1. per segment, a part pair is only a candidate if the boxes the two parts
 *      sweep out overlap (cheap, discards almost every pair);
 *   2. a candidate pair is sampled along the segment, finely enough that the
 *      thinner part cannot be skipped (half its thickness per step);
 *   3. at each sample a box test comes first and the exact interference volume
 *      (OCCT boolean "common") only runs when the boxes overlap;
 *   4. a pair that already overlaps in the closed pose is a modelling overlap,
 *      reported as such; later contacts must exceed it.
 * For each collision the report says when it starts, how far each part had
 * travelled, how big the overlap is and, from the colliding pose, how far the
 * moving part would have to go along each axis to clear the other: the
 * information needed to re-order or re-route the translations.
 *
 * The exact overlap is a callback so the algorithm is testable without OCCT.
 */
module dcad.collision;

import std.algorithm : max, min, sort;
import std.array : join;
import std.conv : to;
import std.format : format;
import std.math : abs, ceil, sqrt;

alias Vec3 = double[3];
alias Box = double[6];          // xmin ymin zmin xmax ymax zmax

struct PartInfo
{
    string id;
    string name;
    Box box;                    /// bounding box in the closed pose
}

/// Exact overlap volume (mm3) of part `i` shifted by `oi` and part `j`
/// shifted by `oj`. `box` receives the bounding box of the common part.
alias OverlapFn = double delegate(size_t i, Vec3 oi, size_t j, Vec3 oj,
                                  ref Box box);

struct CheckOptions
{
    double minVolume = 1.0;     /// mm3 below which an overlap is a graze
    double boxTolerance = 0.01; /// mm: boxes closer than this count as touching
    int maxSteps = 240;         /// samples per segment and pair, at most
    long maxExact = 30_000;     /// exact checks in total, then stop
    double minStep = 0.5;       /// mm, smallest sampling step
    /// mm: an overlap whose mean depth (volume / the largest face of its box)
    /// is below this is surfaces touching within modelling tolerance, not a
    /// collision. Imported meshes interpenetrate by hundredths of a mm.
    double grazeDepth = 0.15;
    /// Planning mode: stop at the first collision and skip the clearances.
    bool stopAtFirst;
    bool computeClearances = true;
}

struct Clearance
{
    string direction;           /// "+X", "-Z", ...
    double distance;            /// mm along it until the parts no longer overlap
    bool found;
}

struct Contact
{
    size_t a, b;                /// part indices (a < b)
    bool atRest;                /// already overlapping in the closed pose
    size_t segment;             /// keyframe the segment starts at
    double fraction;            /// 0..1 along that segment at first contact
    double t;                   /// 0..1 along the whole motion
    double endT;                /// last sample with an overlap
    double volume;              /// largest overlap volume (mm3)
    Box overlapBox;             /// bounding box of that largest overlap
    Vec3 motionA, motionB;      /// planned offsets change over the segment
    double travelA, travelB;    /// distance moved before first contact
    Clearance[] clearances;     /// ways out, from the colliding pose
}

struct MotionCheck
{
    Contact[] contacts;
    size_t parts, frames;
    size_t pairsSwept;          /// pairs whose swept boxes overlapped
    long exactChecks;
    long failedChecks;          /// exact checks OCCT could not compute
    bool truncated;             /// stopped at the exact-check budget
    double seconds;

    size_t collisions() const
    {
        size_t n;
        foreach (c; contacts) if (!c.atRest) ++n;
        return n;
    }
}

extern(C) nothrow @nogc
int dcad_overlap(const(void)* a, const(double)* offA, const(void)* b,
                 const(double)* offB, double* volume, double* box6);

/// The exact overlap callback for OCCT shapes (`shapes[i]` is a TopoDS_Shape*).
OverlapFn occtOverlap(const(void)*[] shapes)
{
    return delegate double(size_t i, Vec3 oi, size_t j, Vec3 oj, ref Box box) {
        double volume = 0;
        Box b;
        if (dcad_overlap(shapes[i], oi.ptr, shapes[j], oj.ptr, &volume, b.ptr) != 0)
            return -1;       // a failed boolean: counted, treated as no overlap
        if (volume > 0) box = b;
        return volume;
    };
}

private Vec3 add(Vec3 a, Vec3 b) { return [a[0] + b[0], a[1] + b[1], a[2] + b[2]]; }
private Vec3 sub(Vec3 a, Vec3 b) { return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]; }
private Vec3 scale(Vec3 a, double k) { return [a[0] * k, a[1] * k, a[2] * k]; }
private double length(Vec3 a) { return sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]); }
private Vec3 lerp(Vec3 a, Vec3 b, double f) { return add(a, scale(sub(b, a), f)); }

private Box shifted(Box b, Vec3 o)
{
    return [b[0] + o[0], b[1] + o[1], b[2] + o[2],
            b[3] + o[0], b[4] + o[1], b[5] + o[2]];
}

private Box unionOf(Box a, Box b)
{
    return [min(a[0], b[0]), min(a[1], b[1]), min(a[2], b[2]),
            max(a[3], b[3]), max(a[4], b[4]), max(a[5], b[5])];
}

/// True when the boxes overlap by more than `tol` on every axis.
private bool overlaps(Box a, Box b, double tol)
{
    foreach (k; 0 .. 3)
        if (a[k + 3] - b[k] <= tol || b[k + 3] - a[k] <= tol)
            return false;
    return true;
}

/// True when an overlap is only surfaces touching within tolerance.
private bool graze(double volume, Box box, CheckOptions opt)
{
    if (volume <= 0) return true;
    immutable dx = box[3] - box[0], dy = box[4] - box[1], dz = box[5] - box[2];
    immutable face = max(dx * dy, max(dx * dz, dy * dz));
    return face > 0 && volume / face < opt.grazeDepth;
}

private double thickness(Box b)
{
    return max(0.5, min(b[3] - b[0], min(b[4] - b[1], b[5] - b[2])));
}

private enum string[3] axisNames = ["X", "Y", "Z"];

/**
 * Check `frames` (frames[f][part] = offset of the part at keyframe f).
 * Returns every colliding pair, earliest first.
 */
MotionCheck checkMotion(PartInfo[] parts, Vec3[][] frames,
                        scope OverlapFn overlap, CheckOptions opt = CheckOptions())
{
    import std.datetime.stopwatch : StopWatch, AutoStart;
    auto timer = StopWatch(AutoStart.yes);

    MotionCheck result;
    result.parts = parts.length;
    result.frames = frames.length;
    immutable n = parts.length;
    if (n < 2 || frames.length < 1) return result;

    Contact[size_t] found;
    double[size_t] baseline;
    size_t key(size_t i, size_t j) { return i * n + j; }

    bool stop;
    bool budgetLeft() { return !stop && result.exactChecks < opt.maxExact; }

    double exact(size_t i, Vec3 oi, size_t j, Vec3 oj, ref Box box)
    {
        ++result.exactChecks;
        immutable v = overlap(i, oi, j, oj, box);
        if (v < 0) { ++result.failedChecks; return 0; }
        return graze(v, box, opt) ? 0 : v;
    }

    // ---- closed pose: overlaps the model already has --------------------
    foreach (i; 0 .. n)
        foreach (j; i + 1 .. n)
        {
            if (!overlaps(shifted(parts[i].box, frames[0][i]),
                          shifted(parts[j].box, frames[0][j]), opt.boxTolerance))
                continue;
            Box cb;
            immutable v = exact(i, frames[0][i], j, frames[0][j], cb);
            baseline[key(i, j)] = v;
            if (v > opt.minVolume)
            {
                Contact c;
                c.a = i; c.b = j; c.atRest = true; c.segment = 0;
                c.volume = v; c.overlapBox = cb;
                found[key(i, j)] = c;
            }
        }

    // ---- every translation segment ---------------------------------------
    immutable span = frames.length > 1 ? cast(double)(frames.length - 1) : 1.0;
    foreach (seg; 0 .. frames.length - 1)
    {
        if (!budgetLeft()) { result.truncated = true; break; }
        auto p0 = frames[seg];
        auto p1 = frames[seg + 1];
        bool[] moving = new bool[n];
        foreach (i; 0 .. n)
            moving[i] = length(sub(p1[i], p0[i])) > 1e-9;

        foreach (i; 0 .. n)
            foreach (j; i + 1 .. n)
            {
                if (!moving[i] && !moving[j]) continue;
                // Swept boxes: where each part can be during the segment.
                immutable sweepI = unionOf(shifted(parts[i].box, p0[i]),
                                           shifted(parts[i].box, p1[i]));
                immutable sweepJ = unionOf(shifted(parts[j].box, p0[j]),
                                           shifted(parts[j].box, p1[j]));
                if (!overlaps(sweepI, sweepJ, opt.boxTolerance)) continue;
                ++result.pairsSwept;

                immutable rel = sub(sub(p1[i], p0[i]), sub(p1[j], p0[j]));
                immutable dist = length(rel);
                immutable step = max(opt.minStep,
                    0.5 * min(thickness(parts[i].box), thickness(parts[j].box)));
                int samples = cast(int) ceil(dist / step);
                if (samples < 1) samples = 1;
                if (samples > opt.maxSteps) samples = opt.maxSteps;

                immutable k = key(i, j);
                immutable base = k in baseline ? baseline[k] : 0.0;
                bool hitHere;
                foreach (s; 1 .. samples + 1)
                {
                    if (!budgetLeft()) { result.truncated = true; break; }
                    immutable f = cast(double) s / samples;
                    immutable oi = lerp(p0[i], p1[i], f);
                    immutable oj = lerp(p0[j], p1[j], f);
                    if (!overlaps(shifted(parts[i].box, oi),
                                  shifted(parts[j].box, oj), opt.boxTolerance))
                        continue;
                    // Once a pair is known to collide in this segment only
                    // every fourth sample is measured (for the maximum).
                    if (hitHere && (s % 4) != 0 && s != samples) continue;
                    Box cb;
                    immutable v = exact(i, oi, j, oj, cb);
                    if (v <= base + opt.minVolume) continue;
                    auto have = k in found;
                    double hitF = f;
                    Box hitBox = cb;
                    double hitV = v;
                    if (have is null)
                    {
                        // The sampling step is coarse: bisect between the last
                        // clear sample and this one for the real start of the
                        // contact.
                        double lo = cast(double)(s - 1) / samples;
                        double hi = f;
                        foreach (_; 0 .. 10)
                        {
                            if (!budgetLeft()) break;
                            immutable mid = (lo + hi) / 2;
                            Box mb;
                            immutable mv = exact(i, lerp(p0[i], p1[i], mid),
                                                 j, lerp(p0[j], p1[j], mid), mb);
                            if (mv > base + opt.minVolume)
                            {
                                hi = mid; hitV = mv; hitBox = mb;
                            }
                            else lo = mid;
                        }
                        hitF = hi;
                    }
                    immutable t = (cast(double) seg + hitF) / span;
                    if (have is null)
                    {
                        Contact c;
                        c.a = i; c.b = j; c.segment = seg; c.fraction = hitF;
                        c.t = t; c.endT = (cast(double) seg + f) / span;
                        c.volume = max(v, hitV); c.overlapBox = v >= hitV ? cb : hitBox;
                        c.motionA = sub(p1[i], p0[i]);
                        c.motionB = sub(p1[j], p0[j]);
                        c.travelA = length(c.motionA) * hitF;
                        c.travelB = length(c.motionB) * hitF;
                        found[k] = c;
                        if (opt.stopAtFirst) stop = true;
                    }
                    else
                    {
                        immutable tNow = (cast(double) seg + f) / span;
                        if (tNow > have.endT) have.endT = tNow;
                        if (v > have.volume) { have.volume = v; have.overlapBox = cb; }
                    }
                    hitHere = true;
                }
            }
    }

    // ---- ways out of each collision ---------------------------------------
    foreach (ref c; found)
    {
        if (c.atRest || !opt.computeClearances || result.exactChecks >= opt.maxExact)
            continue;
        c.clearances = clearances(parts, frames, c, overlap, opt, result);
    }

    foreach (c; found) result.contacts ~= c;
    result.contacts.sort!((x, y) => x.atRest != y.atRest ? x.atRest
                                  : x.t != y.t ? x.t < y.t : x.volume > y.volume);
    result.seconds = timer.peek.total!"msecs" / 1000.0;
    return result;
}

/// From the pose at first contact, how far the part that was moving more has
/// to travel along each axis for the pair to stop overlapping.
private Clearance[] clearances(PartInfo[] parts, Vec3[][] frames,
                               const Contact c, scope OverlapFn overlap,
                               CheckOptions opt, ref MotionCheck result)
{
    immutable seg = c.segment;
    immutable f = c.fraction;
    immutable movesA = length(c.motionA) >= length(c.motionB);
    immutable mover = movesA ? c.a : c.b;
    immutable other = movesA ? c.b : c.a;
    immutable oMover = lerp(frames[seg][mover], frames[seg + 1][mover], f);
    immutable oOther = lerp(frames[seg][other], frames[seg + 1][other], f);

    double extent = 0;
    foreach (k; 0 .. 3)
        extent = max(extent, parts[mover].box[k + 3] - parts[mover].box[k]);
    immutable limit = max(50.0, 1.5 * extent);

    Clearance[] outs;
    foreach (axis; 0 .. 3)
        foreach (sign; [1.0, -1.0])
        {
            Clearance cl;
            cl.direction = (sign > 0 ? "+" : "-") ~ axisNames[axis];
            immutable march = max(1.0, limit / 120.0);
            double lastBlocked = 0;
            int spent;
            for (double d = march; d <= limit && spent < 300; d += march)
            {
                if (result.exactChecks >= opt.maxExact) break;
                Vec3 dir = [0, 0, 0];
                dir[axis] = sign * d;
                immutable moved = add(oMover, dir);
                bool clear = !overlaps(shifted(parts[mover].box, moved),
                                       shifted(parts[other].box, oOther),
                                       opt.boxTolerance);
                if (!clear)
                {
                    Box cb;
                    ++result.exactChecks;
                    ++spent;
                    double v = movesA
                        ? overlap(mover, moved, other, oOther, cb)
                        : overlap(other, oOther, mover, moved, cb);
                    if (v < 0) { ++result.failedChecks; v = 0; }
                    clear = v <= opt.minVolume || graze(v, cb, opt);
                }
                if (clear)
                {
                    // Refine between the last blocked and this distance.
                    double lo = lastBlocked, hi = d;
                    foreach (_; 0 .. 5)
                    {
                        if (hi - lo < 0.5) break;
                        immutable mid = (lo + hi) / 2;
                        Vec3 md = [0, 0, 0];
                        md[axis] = sign * mid;
                        immutable mm = add(oMover, md);
                        Box mb;
                        ++result.exactChecks;
                        double mv = movesA
                            ? overlap(mover, mm, other, oOther, mb)
                            : overlap(other, oOther, mover, mm, mb);
                        if (mv < 0) { ++result.failedChecks; mv = 0; }
                        if (mv <= opt.minVolume || graze(mv, mb, opt)) hi = mid;
                        else lo = mid;
                    }
                    cl.distance = hi;
                    cl.found = true;
                    break;
                }
                lastBlocked = d;
            }
            outs ~= cl;
        }
    return outs;
}

private string vec(Vec3 v)
{
    return format("(%s, %s, %s)", num(v[0]), num(v[1]), num(v[2]));
}

private string num(double v)
{
    immutable r = cast(long)(v < 0 ? v - 0.5 : v + 0.5);
    return abs(v - r) < 0.05 ? r.to!string : format("%.1f", v);
}

/// What the agent and the log see: one block per collision, with the numbers
/// needed to fix the motion.
string describe(const MotionCheck mc, PartInfo[] parts,
                string[] frameNames = null)
{
    string label(size_t i)
    {
        return "\"" ~ parts[i].name ~ "\" (" ~ parts[i].id ~ ")";
    }
    string frameName(size_t k)
    {
        return k < frameNames.length ? frameNames[k] : "frame " ~ k.to!string;
    }

    string[] lines;
    immutable rest = mc.contacts.length - mc.collisions;
    lines ~= format("Motion check: %d parts, %d keyframes, %d collision(s)%s "
                    ~ "[%d box-swept pairs, %d exact checks, %.1f s]",
                    mc.parts, mc.frames, mc.collisions,
                    rest ? format(", %d overlap(s) already in the closed pose", rest) : "",
                    mc.pairsSwept, mc.exactChecks, mc.seconds);
    if (mc.failedChecks)
        lines ~= format("WARNING: %d overlap computation(s) failed in OCCT and "
                        ~ "were treated as no overlap.", mc.failedChecks);
    if (mc.truncated)
        lines ~= "WARNING: stopped at the exact-check budget; later segments "
               ~ "were not fully checked.";

    size_t number;
    foreach (c; mc.contacts)
    {
        if (c.atRest)
        {
            lines ~= format("MODEL OVERLAP: %s and %s overlap by %s mm3 in the "
                ~ "closed pose already (box %s x %s x %s mm). Fix the geometry "
                ~ "or the placement, not the motion.",
                label(c.a), label(c.b), num(c.volume),
                num(c.overlapBox[3] - c.overlapBox[0]),
                num(c.overlapBox[4] - c.overlapBox[1]),
                num(c.overlapBox[5] - c.overlapBox[2]));
            continue;
        }
        ++number;
        lines ~= format("COLLISION %d: %s x %s", number, label(c.a), label(c.b));
        lines ~= format("  starts in the move %s -> %s, %d%% of the way "
            ~ "(t=%.2f), still overlapping at t=%.2f; largest overlap %s mm3 "
            ~ "(box %s x %s x %s mm)",
            frameName(c.segment), frameName(c.segment + 1),
            cast(int)(c.fraction * 100 + 0.5), c.t, c.endT, num(c.volume),
            num(c.overlapBox[3] - c.overlapBox[0]),
            num(c.overlapBox[4] - c.overlapBox[1]),
            num(c.overlapBox[5] - c.overlapBox[2]));
        lines ~= format("  planned move in that segment: %s %s, %s %s",
            parts[c.a].id, vec(c.motionA), parts[c.b].id, vec(c.motionB));
        lines ~= format("  before touching, %s had travelled %s mm and %s %s mm",
            parts[c.a].id, num(c.travelA), parts[c.b].id, num(c.travelB));
        string[] ways;
        foreach (cl; c.clearances)
            ways ~= cl.found ? cl.direction ~ " " ~ num(cl.distance) ~ " mm"
                             : cl.direction ~ " blocked";
        if (ways.length)
            lines ~= "  the part that moves more would clear the other by "
                   ~ "shifting: " ~ ways.join(", ");
    }
    if (mc.collisions == 0 && rest == 0)
        lines ~= "No collisions: no two parts overlap at any point of the motion.";
    return lines.join("\n");
}

unittest
{
    // Two 10 mm cubes. B sits at x 20..30; A starts at x 0..10 and moves +X by
    // 40 mm: it passes through B.
    PartInfo[] parts = [
        PartInfo("a", "A", [0, 0, 0, 10, 10, 10]),
        PartInfo("b", "B", [20, 0, 0, 30, 10, 10]),
    ];
    Vec3[][] frames = [
        [[0.0, 0, 0], [0.0, 0, 0]],
        [[40.0, 0, 0], [0.0, 0, 0]],
    ];
    double boxOverlap(size_t i, Vec3 oi, size_t j, Vec3 oj, ref Box box)
    {
        auto x = shifted(parts[i].box, oi);
        auto y = shifted(parts[j].box, oj);
        double v = 1;
        foreach (k; 0 .. 3)
        {
            immutable lo = max(x[k], y[k]);
            immutable hi = min(x[k + 3], y[k + 3]);
            if (hi <= lo) return 0;
            box[k] = lo; box[k + 3] = hi;
            v *= hi - lo;
        }
        return v;
    }
    auto mc = checkMotion(parts, frames, &boxOverlap);
    assert(mc.collisions == 1, "A passes through B");
    assert(mc.contacts[0].t > 0.2 && mc.contacts[0].t < 0.3,
           "first contact when A's front reaches B (x travel 10 of 40)");
    bool freeUp;
    foreach (cl; mc.contacts[0].clearances)
        if (cl.direction == "+Z" && cl.found) freeUp = true;
    assert(freeUp, "moving A up clears B");

    // Moving A up first, then across, does not collide.
    Vec3[][] detour = [
        [[0.0, 0, 0], [0.0, 0, 0]],
        [[0.0, 0, 20], [0.0, 0, 0]],
        [[40.0, 0, 20], [0.0, 0, 0]],
    ];
    assert(checkMotion(parts, detour, &boxOverlap).collisions == 0);

    // Touching faces are not a collision.
    Vec3[][] touch = [
        [[0.0, 0, 0], [0.0, 0, 0]],
        [[10.0, 0, 0], [0.0, 0, 0]],
    ];
    assert(checkMotion(parts, touch, &boxOverlap).collisions == 0);
}
