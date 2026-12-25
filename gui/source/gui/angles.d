/**
 * Non-right angles of a part, for the viewport's hover annotation.
 *
 * Works on the tessellated mesh (9 floats per triangle). Every mesh edge
 * shared by two triangles with different normals is a crease; creases that
 * lie on one straight line and share an angle are merged into one mark.
 * Right angles, coplanar triangulation edges and the faint creases of curved
 * surfaces are left out. The reported angle is the one between the two faces
 * (180 degrees minus the angle between their normals), so a 45 degree chamfer
 * cut on a square timber shows 135 and its mitred end shows 45.
 */
module gui.angles;

import std.algorithm.sorting : sort;
import std.math : abs, acos, round, sqrt, PI;

struct AngleMark
{
    double[3] a;
    double[3] b;
    double degrees;

    double length() const
    {
        double s = 0;
        foreach (i; 0 .. 3) s += (b[i] - a[i]) * (b[i] - a[i]);
        return sqrt(s);
    }
}

private alias V3 = double[3];

private V3 sub(V3 a, V3 b) { return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]; }
private double dot(V3 a, V3 b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }
private V3 cross(V3 a, V3 b)
{
    return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0]];
}
private double norm(V3 a) { return sqrt(dot(a, a)); }

private struct EdgeKey
{
    long[6] k;
}

private struct EdgeData
{
    V3 p, q;
    V3[2] n;
    int count;
}

private long quant(double v) { return cast(long) round(v * 1000.0); }

/**
 * Marks for the mesh `verts` (x,y,z per vertex, 3 vertices per triangle) with
 * outward per-vertex `normals` (same layout, used only to orient each triangle).
 */
private EdgeData[EdgeKey] buildEdges(const(float)[] verts,
                                    const(float)[] normals)
{
    EdgeData[EdgeKey] edges;
    immutable triangles = verts.length / 9;
    foreach (t; 0 .. triangles)
    {
        V3[3] p;
        foreach (i; 0 .. 3)
            p[i] = [verts[t * 9 + i * 3], verts[t * 9 + i * 3 + 1],
                    verts[t * 9 + i * 3 + 2]];
        V3 n = cross(sub(p[1], p[0]), sub(p[2], p[0]));
        immutable len = norm(n);
        if (len < 1e-9) continue;
        foreach (ref c; n) c /= len;
        if (normals.length >= t * 9 + 3)
        {
            V3 given = [normals[t * 9], normals[t * 9 + 1], normals[t * 9 + 2]];
            if (dot(n, given) < 0) foreach (ref c; n) c = -c;
        }
        foreach (i; 0 .. 3)
        {
            V3 a = p[i];
            V3 b = p[(i + 1) % 3];
            EdgeKey key;
            immutable qa = [quant(a[0]), quant(a[1]), quant(a[2])];
            immutable qb = [quant(b[0]), quant(b[1]), quant(b[2])];
            bool swap = false;
            foreach (j; 0 .. 3)
            {
                if (qa[j] != qb[j]) { swap = qa[j] > qb[j]; break; }
            }
            if (swap) { auto tmp = a; a = b; b = tmp; }
            foreach (j; 0 .. 3)
            {
                key.k[j] = swap ? qb[j] : qa[j];
                key.k[j + 3] = swap ? qa[j] : qb[j];
            }
            auto e = key in edges;
            if (e is null)
            {
                EdgeData d;
                d.p = a; d.q = b; d.n[0] = n; d.count = 1;
                edges[key] = d;
            }
            else
            {
                if (e.count == 1) e.n[1] = n;
                ++e.count;
            }
        }
    }

    return edges;
}

/**
 * The part's visible skeleton as line segments (6 floats each: x,y,z,x,y,z):
 * every mesh edge where two faces meet at more than `minTheta` degrees, 90 and
 * 45 degree edges alike, plus open boundary edges. Facet edges of curved
 * surfaces fall under the threshold and are not drawn.
 */
float[] creaseEdges(const(float)[] verts, const(float)[] normals,
                    double minTheta = 25.0)
{
    float[] lines;
    foreach (ref e; buildEdges(verts, normals))
    {
        bool draw = e.count == 1;
        if (e.count == 2)
        {
            immutable c = dot(e.n[0], e.n[1]);
            immutable theta = acos(c < -1 ? -1 : c > 1 ? 1 : c) * 180.0 / PI;
            draw = theta >= minTheta;
        }
        if (!draw) continue;
        lines ~= [cast(float) e.p[0], cast(float) e.p[1], cast(float) e.p[2],
                  cast(float) e.q[0], cast(float) e.q[1], cast(float) e.q[2]];
    }
    return lines;
}

AngleMark[] oddAngles(const(float)[] verts, const(float)[] normals,
                      size_t maxMarks = 40)
{
    auto edges = buildEdges(verts, normals);

    // Crease segments, merged along their supporting line.
    struct Line { V3 dir; V3 moment; double degrees; double t0, t1; V3 origin; }
    Line[string] lines;
    foreach (ref e; edges)
    {
        if (e.count != 2) continue;
        immutable c = dot(e.n[0], e.n[1]);
        immutable theta = acos(c < -1 ? -1 : c > 1 ? 1 : c) * 180.0 / PI;
        if (theta < 2.0) continue;                  // coplanar / triangulation
        if (abs(theta - 90.0) < 0.3) continue;      // right angle
        immutable degrees = 180.0 - theta;

        V3 d = sub(e.q, e.p);
        immutable dl = norm(d);
        if (dl < 1e-6) continue;
        foreach (ref x; d) x /= dl;
        // Canonical direction sign.
        if (d[0] < -1e-9 || (abs(d[0]) <= 1e-9 && (d[1] < -1e-9 ||
            (abs(d[1]) <= 1e-9 && d[2] < 0))))
            foreach (ref x; d) x = -x;
        immutable m = cross(e.p, d);

        import std.format : format;
        immutable key = format("%d,%d,%d|%d,%d,%d|%d",
            cast(long) round(d[0] * 1000), cast(long) round(d[1] * 1000),
            cast(long) round(d[2] * 1000),
            cast(long) round(m[0] / 0.05), cast(long) round(m[1] / 0.05),
            cast(long) round(m[2] / 0.05), cast(long) round(degrees * 2));
        immutable t1 = dot(e.p, d);
        immutable t2 = dot(e.q, d);
        immutable lo = t1 < t2 ? t1 : t2;
        immutable hi = t1 < t2 ? t2 : t1;
        auto l = key in lines;
        if (l is null)
            lines[key] = Line(d, m, degrees, lo, hi, e.p);
        else
        {
            if (lo < l.t0) l.t0 = lo;
            if (hi > l.t1) l.t1 = hi;
        }
    }

    AngleMark[] marks;
    foreach (ref l; lines)
    {
        // origin projected onto the line gives the parameter-zero point.
        immutable base = dot(l.origin, l.dir);
        V3 p0, p1;
        foreach (i; 0 .. 3)
        {
            p0[i] = l.origin[i] + l.dir[i] * (l.t0 - base);
            p1[i] = l.origin[i] + l.dir[i] * (l.t1 - base);
        }
        marks ~= AngleMark(p0, p1, l.degrees);
    }

    // Faint creases that repeat in parallel are the facets of a curved
    // surface, not designed angles.
    AngleMark[] kept;
    foreach (i, ref m; marks)
    {
        if (m.degrees > 155.0)
        {
            size_t similar;
            V3 di = sub(m.b, m.a);
            immutable li = norm(di);
            foreach (j, ref o; marks)
            {
                if (i == j || abs(o.degrees - m.degrees) > 1.5) continue;
                V3 dj = sub(o.b, o.a);
                immutable lj = norm(dj);
                if (li < 1e-9 || lj < 1e-9) continue;
                if (abs(dot(di, dj)) / (li * lj) > 0.995) ++similar;
            }
            if (similar >= 2) continue;
        }
        kept ~= m;
    }

    kept.sort!((a, b) => a.length > b.length);
    if (kept.length > maxMarks) kept.length = maxMarks;
    return kept;
}


/// An axis-aligned edge of a part worth a dimension line.
struct FeatureEdge
{
    double[3] a;
    double[3] b;
    double length;
}

/**
 * The dimensions that describe a part's features: every straight, axis-aligned
 * edge of the skeleton (a tenon's width, a mortise's depth, a shoulder), merged
 * along its line and listed once per distinct length and axis. Edges as long as
 * the part's overall size are left out (the overall quotes already show them),
 * as are slivers under 1 mm. `overall` is the part's bounding box
 * (xmin, ymin, zmin, xmax, ymax, zmax).
 */
FeatureEdge[] featureEdges(const(float)[] verts, const(float)[] normals,
                           double[6] overall, size_t maxEdges = 14)
{
    import std.format : format;

    struct Seg { double lo, hi; }
    struct Line { int axis; double c1, c2; Seg[] segs; }
    Line[string] lines;

    foreach (ref e; buildEdges(verts, normals))
    {
        bool sharp = e.count == 1;
        if (e.count == 2)
        {
            immutable c = dot(e.n[0], e.n[1]);
            immutable theta = acos(c < -1 ? -1 : c > 1 ? 1 : c) * 180.0 / PI;
            sharp = theta >= 45.0;
        }
        if (!sharp) continue;
        immutable d = sub(e.q, e.p);
        immutable len = norm(d);
        if (len < 1e-6) continue;
        int axis = -1;
        foreach (k; 0 .. 3)
            if (abs(d[k]) > 0.9995 * len) axis = k;
        if (axis < 0) continue;
        immutable c1 = e.p[(axis + 1) % 3];
        immutable c2 = e.p[(axis + 2) % 3];
        immutable key = format("%d|%d|%d", axis, cast(long) round(c1 / 0.05),
                               cast(long) round(c2 / 0.05));
        immutable lo = e.p[axis] < e.q[axis] ? e.p[axis] : e.q[axis];
        immutable hi = e.p[axis] < e.q[axis] ? e.q[axis] : e.p[axis];
        auto l = key in lines;
        if (l is null) lines[key] = Line(axis, c1, c2, [Seg(lo, hi)]);
        else l.segs ~= Seg(lo, hi);
    }

    FeatureEdge[string] chosen;
    foreach (ref l; lines)
    {
        l.segs.sort!((a, b) => a.lo < b.lo);
        Seg cur = l.segs[0];
        void emit(Seg s)
        {
            immutable length = s.hi - s.lo;
            if (length < 1.0) return;
            if (abs(length - (overall[l.axis + 3] - overall[l.axis])) < 0.5)
                return;
            immutable key = format("%d|%d", l.axis, cast(long) round(length * 2));
            double[3] a, b;
            a[l.axis] = s.lo; b[l.axis] = s.hi;
            a[(l.axis + 1) % 3] = b[(l.axis + 1) % 3] = l.c1;
            a[(l.axis + 2) % 3] = b[(l.axis + 2) % 3] = l.c2;
            auto have = key in chosen;
            // Deterministic pick among equal edges: the one nearest the origin.
            if (have is null || a[0] + a[1] + a[2] < have.a[0] + have.a[1] + have.a[2])
                chosen[key] = FeatureEdge(a, b, length);
        }
        foreach (s; l.segs[1 .. $])
        {
            if (s.lo <= cur.hi + 0.05)
            {
                if (s.hi > cur.hi) cur.hi = s.hi;
            }
            else
            {
                emit(cur);
                cur = s;
            }
        }
        emit(cur);
    }

    auto result = chosen.values;
    result.sort!((a, b) => a.length > b.length);
    if (result.length > maxEdges) result.length = maxEdges;
    return result;
}

/// "75" or "112.5" with a degree sign.
string formatDegrees(double value)
{
    import std.format : format;
    immutable r = round(value * 10.0) / 10.0;
    return r == cast(long) r ? format("%d°", cast(long) r)
                             : format("%.1f°", r);
}

unittest
{
    // Right-triangle prism: legs along X and Y, extruded along Z.
    // A(0,0) B(10,0) C(0,10); the hypotenuse edges meet the legs at 45 degrees.
    immutable float[] v = [
        // bottom (z=0), normal -Z, wound clockwise seen from +Z
        0,0,0,  0,10,0,  10,0,0,
        // top (z=5), normal +Z
        0,0,5,  10,0,5,  0,10,5,
        // leg AB (y=0), normal -Y
        0,0,0,  10,0,0,  10,0,5,    0,0,0,  10,0,5,  0,0,5,
        // leg AC (x=0), normal -X
        0,0,0,  0,0,5,  0,10,5,     0,0,0,  0,10,5,  0,10,0,
        // hypotenuse BC, normal (+1,+1,0)/sqrt2
        10,0,0, 0,10,0, 0,10,5,     10,0,0, 0,10,5,  10,0,5,
    ];
    float[] n;
    foreach (face; [[0f,0,-1],[0f,0,1],[0f,-1,0],[0f,-1,0],[-1f,0,0],[-1f,0,0],
                    [0.7071f,0.7071f,0],[0.7071f,0.7071f,0]])
        foreach (_; 0 .. 3) n ~= face;

    auto marks = oddAngles(v, n);
    assert(marks.length == 2, "two 45 degree creases");
    foreach (m; marks)
    {
        assert(abs(m.degrees - 45.0) < 0.5);
        assert(abs(m.length - 5.0) < 0.01);
    }

    // A plain box has none.
    immutable float[] box = [
        0,0,0, 10,0,0, 10,10,0,  0,0,0, 10,10,0, 0,10,0,   // bottom
        0,0,10, 10,10,10, 10,0,10,  0,0,10, 0,10,10, 10,10,10, // top
    ];
    assert(oddAngles(box, null).length == 0);
    assert(featureEdges(box, null, [0.0, 0, 0, 10, 10, 10]).length == 0);
    assert(formatDegrees(45.0) == "45°");
}
