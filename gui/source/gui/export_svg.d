/**
 * SVG report: an annotated isometric view of the whole model, orthographic
 * sheets (front, top, right) for each element with their dimensions, and
 * tables of element sizes and the gaps between elements. Units are mm.
 *
 * Geometry is the real OCCT triangulation, projected and painted back to
 * front, so the drawings show the actual shapes rather than boxes.
 */
module gui.export_svg;

import std.algorithm.comparison : max, min;
import std.algorithm.sorting : sort;
import std.array : appender, Appender;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.format : format;
import std.math : sqrt, abs, cos, sin;
import std.path : absolutePath, dirName;
import gui.dimensions;
import gui.imgui : DcadMesh, dcad_mesh_shape, dcad_mesh_free;
import gui.script_host : ScriptHost;
import dcad.occt.topology : dcad_bbox, dcad_volume;
import dcad.shape : Shape;
import gui.angles : AngleMark, FeatureEdge, featureEdges, oddAngles, formatDegrees;
import std.range : walkLength;

/// One element to draw: its name and a native TopoDS_Shape pointer.
/// `exploded` is its offset in the farthest-apart pose of the animation.
struct ReportPart
{
    string name;
    const(void)* shape;
    double[3] exploded = [0, 0, 0];
}

private alias Vec = double[3];

private struct Tri
{
    Vec[3] p;
    Vec n;
}

private struct View
{
    Vec right;
    Vec up;
    Vec eye;     /// direction from the model towards the viewer
}

private Vec cross(Vec a, Vec b)
{
    return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0]];
}
private double dot(Vec a, Vec b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }
private Vec norm(Vec a)
{
    immutable l = sqrt(dot(a, a));
    return l > 1e-12 ? [a[0] / l, a[1] / l, a[2] / l] : a;
}

private View makeView(Vec eye)
{
    eye = norm(eye);
    Vec right = abs(eye[0]) < 1e-9 && abs(eye[1]) < 1e-9
        ? [1.0, 0, 0] : norm(cross([-eye[0], -eye[1], -eye[2]], [0.0, 0, 1]));
    return View(right, norm(cross(eye, right)), eye);
}

private immutable string[] palette = [
    "#d9bb8c", "#a9c4d9", "#c9d9a9", "#d9a9b4", "#c4a9d9", "#d9d0a9",
    "#a9d9cf", "#d9b8a9",
];

private Tri[] meshOf(const(void)* shape, double deflection)
{
    DcadMesh m;
    if (dcad_mesh_shape(shape, deflection, &m) != 0) return null;
    scope(exit) dcad_mesh_free(&m);
    Tri[] tris;
    tris.length = m.triangles;
    foreach (t; 0 .. m.triangles)
    {
        foreach (v; 0 .. 3)
            foreach (k; 0 .. 3)
                tris[t].p[v][k] = m.vertices[t * 9 + v * 3 + k];
        Vec n = [0.0, 0, 0];
        foreach (v; 0 .. 3)
            foreach (k; 0 .. 3)
                n[k] += m.normals[t * 9 + v * 3 + k];
        tris[t].n = norm(n);
    }
    return tris;
}

private struct Frame
{
    double minX = double.infinity, minY = double.infinity;
    double maxX = -double.infinity, maxY = -double.infinity;
    void add(double x, double y)
    {
        minX = min(minX, x); maxX = max(maxX, x);
        minY = min(minY, y); maxY = max(maxY, y);
    }
}

private double[2] project(View v, Vec p)
{
    return [dot(p, v.right), -dot(p, v.up)];   // SVG y grows downward
}

private Vec[8] corners(Box b)
{
    Vec[8] c;
    foreach (i; 0 .. 8)
        c[i] = [(i & 1) ? b[3] : b[0], (i & 2) ? b[4] : b[1],
                (i & 4) ? b[5] : b[2]];
    return c;
}

private string num(double v) { return format("%.1f", v); }

private string esc(string s)
{
    string r;
    foreach (c; s)
        switch (c)
        {
            case '&': r ~= "&amp;"; break;
            case '<': r ~= "&lt;"; break;
            case '>': r ~= "&gt;"; break;
            default: r ~= c;
        }
    return r;
}

/// Paint `tris` of one element, back to front, into `o`. `ox/oy` and `scale`
/// map projected model coordinates to sheet coordinates.
private void paint(ref Appender!string o, Tri[] tris, View v, string color,
                   double ox, double oy, double scale)
{
    struct Item { double depth; size_t i; }
    Item[] items;
    foreach (i, ref t; tris)
    {
        if (dot(t.n, v.eye) <= 0.0) continue;       // back face
        Vec c = [(t.p[0][0] + t.p[1][0] + t.p[2][0]) / 3,
                 (t.p[0][1] + t.p[1][1] + t.p[2][1]) / 3,
                 (t.p[0][2] + t.p[1][2] + t.p[2][2]) / 3];
        items ~= Item(dot(c, v.eye), i);
    }
    items.sort!((a, b) => a.depth < b.depth);
    Vec light = norm([v.eye[0] * 1.0 - v.right[0] * 0.5 + v.up[0] * 0.6,
                      v.eye[1] * 1.0 - v.right[1] * 0.5 + v.up[1] * 0.6,
                      v.eye[2] * 1.0 - v.right[2] * 0.5 + v.up[2] * 0.6]);
    // Shade by drawing the base colour with a black/white overlay opacity:
    // one fill per triangle, no per-triangle colour maths on the hex string.
    int r0 = to!int(color[1 .. 3], 16), g0 = to!int(color[3 .. 5], 16),
        b0 = to!int(color[5 .. 7], 16);
    foreach (it; items)
    {
        auto t = tris[it.i];
        immutable k = 0.62 + 0.38 * max(0.0, dot(t.n, light));
        o.put(format(`<polygon fill="#%02x%02x%02x" stroke="#%02x%02x%02x" stroke-width="0.7" points="`,
            cast(int)(r0 * k), cast(int)(g0 * k), cast(int)(b0 * k),
            cast(int)(r0 * k), cast(int)(g0 * k), cast(int)(b0 * k)));
        foreach (q; 0 .. 3)
        {
            auto s = project(v, t.p[q]);
            o.put(num(ox + s[0] * scale) ~ "," ~ num(oy + s[1] * scale) ~ " ");
        }
        o.put("\"/>\n");
    }
}

private void dimLine(ref Appender!string o, double ax, double ay, double bx,
                     double by, string label, string color = "#06c")
{
    o.put(format(`<g stroke="%s" fill="%s">` ~ "\n", color, color));
    o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke-width="2"/>` ~ "\n",
                 num(ax), num(ay), num(bx), num(by)));
    immutable dx = bx - ax, dy = by - ay;
    immutable len = sqrt(dx * dx + dy * dy);
    if (len > 1)
    {
        immutable nx = -dy / len * 7, ny = dx / len * 7;
        o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke-width="2"/>` ~ "\n",
            num(ax - nx), num(ay - ny), num(ax + nx), num(ay + ny)));
        o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke-width="2"/>` ~ "\n",
            num(bx - nx), num(by - ny), num(bx + nx), num(by + ny)));
    }
    o.put("</g>\n");
    o.put(format(`<text x="%s" y="%s" text-anchor="middle" font-size="22" font-weight="bold" fill="%s" stroke="#fff" stroke-width="5" paint-order="stroke">%s</text>` ~ "\n",
                 num((ax + bx) / 2), num((ay + by) / 2 - 6), color, esc(label)));
}


// ---------------------------------------------------------------------------
// Label placement: every label is put where it overlaps no other label and
// its leader line crosses no other leader, dimension or mark.
// ---------------------------------------------------------------------------

private struct Rect { double x0, y0, x1, y1; }

private bool hits(Rect a, Rect b)
{
    return a.x0 < b.x1 && b.x0 < a.x1 && a.y0 < b.y1 && b.y0 < a.y1;
}

private double cr(double ax, double ay, double bx, double by) { return ax * by - ay * bx; }

private bool segCross(double[2] p, double[2] q, double[2] r, double[2] s)
{
    immutable d1 = cr(q[0] - p[0], q[1] - p[1], r[0] - p[0], r[1] - p[1]);
    immutable d2 = cr(q[0] - p[0], q[1] - p[1], s[0] - p[0], s[1] - p[1]);
    immutable d3 = cr(s[0] - r[0], s[1] - r[1], p[0] - r[0], p[1] - r[1]);
    immutable d4 = cr(s[0] - r[0], s[1] - r[1], q[0] - r[0], q[1] - r[1]);
    return d1 * d2 < 0 && d3 * d4 < 0;
}

private bool segInRect(double[2] p, double[2] q, Rect r)
{
    foreach (k; 0 .. 11)
    {
        immutable t = k / 10.0;
        immutable x = p[0] + (q[0] - p[0]) * t, y = p[1] + (q[1] - p[1]) * t;
        if (x > r.x0 && x < r.x1 && y > r.y0 && y < r.y1) return true;
    }
    return false;
}

private struct Placer
{
    Rect bounds;
    Rect[] boxes;
    double[2][2][] segs;

    void block(Rect r) { boxes ~= r; }
    void seg(double ax, double ay, double bx, double by) { segs ~= [[ax, ay], [bx, by]]; }

    /// Put `text` near (mx, my): beside it when free, else on a leader line.
    void label(ref Appender!string o, double mx, double my, string text,
               string color, double fs = 20)
    {
        immutable w = text.walkLength * fs * 0.58 + 8, h = fs + 4;
        double bestScore = double.infinity;
        double bx = mx, by = my - fs;
        double[2] dirs = [0, 0];
        foreach (d; [0.0, 30, 55, 85, 120])
            foreach (k; 0 .. (d == 0 ? 1 : 12))
            {
                immutable ang = k * 3.14159265 / 6.0;
                immutable cx = d == 0 ? mx : mx + cos(ang) * (d + w / 2 * abs(cos(ang)));
                immutable cy = d == 0 ? my - h : my + sin(ang) * (d + h / 2 * abs(sin(ang)));
                auto r = Rect(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2);
                double score = d * 0.05;
                if (r.x0 < bounds.x0 || r.x1 > bounds.x1 || r.y0 < bounds.y0
                    || r.y1 > bounds.y1) score += 1000;
                foreach (b; boxes) if (hits(r, b)) score += 100;
                foreach (s; segs)
                    if (segInRect(s[0], s[1], r)) score += 30;
                if (d > 0)
                {
                    double[2] p = [mx, my], q = [cx, cy];
                    foreach (s; segs) if (segCross(p, q, s[0], s[1])) score += 60;
                    foreach (b; boxes) if (segInRect(p, q, b)) score += 40;
                }
                if (score < bestScore) { bestScore = score; bx = cx; by = cy; dirs = [d, 0]; }
            }
        if (dirs[0] > 0)
        {
            o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke="%s" stroke-width="1" opacity="0.7"/>` ~ "\n",
                         num(mx), num(my), num(bx), num(by), color));
            seg(mx, my, bx, by);
        }
        o.put(format(`<circle cx="%s" cy="%s" r="2.5" fill="%s"/>` ~ "\n", num(mx), num(my), color));
        o.put(format(`<text x="%s" y="%s" text-anchor="middle" font-size="%s" font-weight="bold" fill="%s" stroke="#fff" stroke-width="4" paint-order="stroke">%s</text>` ~ "\n",
                     num(bx), num(by + fs * 0.35), num(fs), color, esc(text)));
        block(Rect(bx - w / 2, by - h / 2, bx + w / 2, by + h / 2));
    }
}

/// A dimension line whose label is registered with the placer.
private void quote(ref Appender!string o, ref Placer pl, double ax, double ay,
                   double bx, double by, string label, string color = "#06c")
{
    dimLine(o, ax, ay, bx, by, label, color);
    immutable mx = (ax + bx) / 2, my = (ay + by) / 2 - 6;
    immutable w = label.walkLength * 22 * 0.6 + 10;
    pl.block(Rect(mx - w / 2, my - 24, mx + w / 2, my + 4));
    pl.seg(ax, ay, bx, by);
}

private struct PieceData
{
    string name;
    Element element;
    Tri[] mesh;
    AngleMark[] angles;
    FeatureEdge[] feats;
    double volume;
    string color;
    Vec exploded;
}

private Tri[] moved(const Tri[] m, Vec d)
{
    Tri[] r = m.dup;
    foreach (ref t; r)
        foreach (ref p; t.p)
            foreach (k; 0 .. 3) p[k] += d[k];
    return r;
}

/// Draw `ps` (each shifted by `offs`) in `view` inside the rectangle
/// (x0, y0, w, h): the overall quotes, and per piece its own global size.
/// With `gaps` the clear gaps between pieces are quoted as well.
private double scene(ref Appender!string o, double x0, double y0, double w,
                     double h, View view, PieceData[] ps, Vec[] offs,
                     bool gaps, bool pieceLabels)
{
    Element[] els;
    foreach (i, ref p; ps)
        els ~= Element(p.name, translated(p.element.box, offs[i][0], offs[i][1], offs[i][2]));
    immutable all = union_(els);
    double extent = 1;
    foreach (a; 0 .. 3) extent = max(extent, size(all, a));
    Frame f;
    foreach (c; corners(all)) { auto s = project(view, c); f.add(s[0], s[1]); }
    immutable off = extent * 0.10;
    // Quotes go on the sides facing the viewer, never behind the model.
    immutable yNear = view.eye[1] >= 0 ? all[4] + off : all[1] - off;
    immutable xNear = view.eye[0] >= 0 ? all[3] + off : all[0] - off;
    immutable xFar = view.eye[0] >= 0 ? all[0] - off : all[3] + off;
    Vec xa = [all[0], yNear, all[2]], xb = [all[3], yNear, all[2]];
    Vec ya = [xNear, all[1], all[2]], yb = [xNear, all[4], all[2]];
    Vec za = [xFar, yNear, all[2]], zb = [xFar, yNear, all[5]];
    foreach (p; [xa, xb, ya, yb, za, zb]) { auto s = project(view, p); f.add(s[0], s[1]); }
    f.add(f.minX - extent * 0.08, f.minY);
    f.add(f.maxX + extent * 0.08, f.maxY);
    immutable scale = min(w / max(f.maxX - f.minX, 1e-6), h / max(f.maxY - f.minY, 1e-6));
    immutable ox = x0 + (w - (f.maxX - f.minX) * scale) / 2 - f.minX * scale;
    immutable oy = y0 - f.minY * scale;
    immutable used = (f.maxY - f.minY) * scale;
    Placer pl;
    pl.bounds = Rect(x0, y0 - 10, x0 + w, y0 + used + 10);
    o.put(`<g>` ~ "\n");
    // One painter's order per piece (pieces are painted whole, far to near).
    size_t[] order;
    foreach (i; 0 .. ps.length) order ~= i;
    order.sort!((a, b) => dot([(els[a].box[0] + els[a].box[3]) / 2, (els[a].box[1] + els[a].box[4]) / 2,
                               (els[a].box[2] + els[a].box[5]) / 2], view.eye)
                        < dot([(els[b].box[0] + els[b].box[3]) / 2, (els[b].box[1] + els[b].box[4]) / 2,
                               (els[b].box[2] + els[b].box[5]) / 2], view.eye));
    Tri[] mergedAll;
    string[] colors;
    foreach (i; order)
        paint(o, moved(ps[i].mesh, offs[i]), view, ps[i].color, ox, oy, scale);
    o.put("</g>\n");
    void dim(Vec a, Vec b, string label, string color)
    {
        auto pa = project(view, a), pb = project(view, b);
        quote(o, pl, ox + pa[0] * scale, oy + pa[1] * scale,
              ox + pb[0] * scale, oy + pb[1] * scale, label, color);
    }
    dim(xa, xb, formatMm(size(all, 0)) ~ " mm", "#b22");
    dim(ya, yb, formatMm(size(all, 1)) ~ " mm", "#b22");
    dim(za, zb, formatMm(size(all, 2)) ~ " mm", "#b22");
    if (gaps)
        foreach (g; gapsBetween(els))
            dim(g.from, g.to, formatMm(g.distance), "#06c");
    if (pieceLabels)
        foreach (i, ref e; els)
        {
            Vec c = [(e.box[0] + e.box[3]) / 2, (e.box[1] + e.box[4]) / 2, e.box[5]];
            auto s = project(view, c);
            pl.label(o, ox + s[0] * scale, oy + s[1] * scale,
                e.name ~ ": " ~ formatMm(size(e.box, 0)) ~ " x "
                ~ formatMm(size(e.box, 1)) ~ " x " ~ formatMm(size(e.box, 2)),
                "#222", 19);
        }
    return used;
}

private struct Named { string label; View view; }

/// One orthographic cell of a piece sheet, with its quotes, angles and cuts.
private void cell(ref Appender!string o, double cx, double cy, double cw,
                  double ch, Named nv, ref PieceData p, size_t[] angleIdx,
                  size_t[] featIdx)
{
    auto box = p.element.box;
    Frame f;
    foreach (c; corners(box)) { auto s = project(nv.view, c); f.add(s[0], s[1]); }
    immutable bw = max(f.maxX - f.minX, 1e-6), bh = max(f.maxY - f.minY, 1e-6);
    immutable pad = 80.0;
    immutable scale = min((cw - 2 * pad) / bw, (ch - 2 * pad) / bh);
    immutable ox = cx + (cw - bw * scale) / 2 - f.minX * scale;
    immutable oy = cy + (ch - bh * scale) / 2 - f.minY * scale;
    o.put(format(`<rect fill="none" stroke="#ccc" stroke-width="2" x="%s" y="%s" width="%s" height="%s"/>` ~ "\n",
                 num(cx + 6), num(cy), num(cw - 12), num(ch)));
    o.put(format(`<text font-size="24" font-weight="bold" fill="#777" x="%s" y="%s">%s</text>` ~ "\n",
                 num(cx + 20), num(cy + 28), nv.label));
    paint(o, p.mesh, nv.view, p.color, ox, oy, scale);
    Placer pl;
    pl.bounds = Rect(cx + 8, cy + 36, cx + cw - 8, cy + ch - 4);
    immutable x0 = ox + f.minX * scale, x1 = ox + f.maxX * scale;
    immutable y0 = oy + f.minY * scale, y1 = oy + f.maxY * scale;
    // The silhouette is not an obstacle for labels, its outline is for leaders.
    pl.seg(x0, y0, x1, y0); pl.seg(x1, y0, x1, y1);
    pl.seg(x1, y1, x0, y1); pl.seg(x0, y1, x0, y0);
    quote(o, pl, x0, y1 + 38, x1, y1 + 38, formatMm(bw));
    quote(o, pl, x1 + 38, y1, x1 + 38, y0, formatMm(bh));
    auto pt(Vec v) { auto s = project(nv.view, v); return [ox + s[0] * scale, oy + s[1] * scale]; }
    foreach (k; angleIdx)
    {
        auto m = p.angles[k];
        auto a = pt(m.a), b = pt(m.b);
        o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke="#8c26bf" stroke-width="3"/>` ~ "\n",
                     num(a[0]), num(a[1]), num(b[0]), num(b[1])));
        pl.seg(a[0], a[1], b[0], b[1]);
    }
    foreach (k; featIdx)
    {
        auto m = p.feats[k];
        auto a = pt(m.a), b = pt(m.b);
        o.put(format(`<line x1="%s" y1="%s" x2="%s" y2="%s" stroke="#1a8073" stroke-width="3" stroke-dasharray="8 4"/>` ~ "\n",
                     num(a[0]), num(a[1]), num(b[0]), num(b[1])));
        pl.seg(a[0], a[1], b[0], b[1]);
    }
    foreach (k; angleIdx)
    {
        auto m = p.angles[k];
        auto a = pt(m.a), b = pt(m.b);
        pl.label(o, (a[0] + b[0]) / 2, (a[1] + b[1]) / 2, formatDegrees(m.degrees), "#8c26bf");
    }
    foreach (k; featIdx)
    {
        auto m = p.feats[k];
        auto a = pt(m.a), b = pt(m.b);
        pl.label(o, (a[0] + b[0]) / 2, (a[1] + b[1]) / 2, formatMm(m.length), "#1a8073");
    }
}

/// Which views show which angle / cut: each mark goes to the face view where
/// it is on the visible side and appears longest, so it is quoted once.
private void assign(ref PieceData p, Named[] views, ref size_t[][] angleIdx,
                    ref size_t[][] featIdx)
{
    angleIdx = new size_t[][](views.length);
    featIdx = new size_t[][](views.length);
    Vec c = [(p.element.box[0] + p.element.box[3]) / 2,
             (p.element.box[1] + p.element.box[4]) / 2,
             (p.element.box[2] + p.element.box[5]) / 2];
    size_t best(Vec a, Vec b)
    {
        Vec m = [(a[0] + b[0]) / 2 - c[0], (a[1] + b[1]) / 2 - c[1], (a[2] + b[2]) / 2 - c[2]];
        size_t pick = 0;
        double top = -1;
        foreach (k, ref v; views)
        {
            immutable facing = dot(m, v.view.eye) >= -0.5;
            auto pa = project(v.view, a), pb = project(v.view, b);
            immutable l = sqrt((pa[0] - pb[0]) ^^ 2 + (pa[1] - pb[1]) ^^ 2)
                        + (facing ? 1e6 : 0);
            if (l > top + 1e-9) { top = l; pick = k; }
        }
        return pick;
    }
    foreach (i, ref m; p.angles) angleIdx[best(m.a, m.b)] ~= i;
    foreach (i, ref m; p.feats) featIdx[best(m.a, m.b)] ~= i;
}

/// Build the report. `parts` are the pieces at rest; `title` heads the sheet.
string buildReport(ReportPart[] parts, string title)
{
    PieceData[] ps;
    double extent = 1;
    Element[] elements;
    foreach (p; parts)
    {
        double[6] b;
        dcad_bbox(p.shape, b.ptr);
        elements ~= Element(p.name, b);
    }
    immutable all = union_(elements);
    foreach (a; 0 .. 3) extent = max(extent, size(all, a));
    immutable deflection = max(0.5, extent / 200.0);
    bool anyExploded;
    foreach (i, p; parts)
    {
        PieceData d;
        d.name = p.name;
        d.element = elements[i];
        d.color = palette[i % palette.length];
        d.exploded = p.exploded;
        foreach (k; 0 .. 3) if (abs(p.exploded[k]) > 0.05) anyExploded = true;
        d.mesh = meshOf(p.shape, deflection);
        d.volume = dcad_volume(p.shape);
        DcadMesh m;
        if (dcad_mesh_shape(p.shape, deflection, &m) == 0)
        {
            scope(exit) dcad_mesh_free(&m);
            immutable n = cast(size_t) m.triangles * 9;
            d.angles = oddAngles(m.vertices[0 .. n], m.normals[0 .. n], 60);
            d.feats = featureEdges(m.vertices[0 .. n], m.normals[0 .. n], d.element.box);
        }
        ps ~= d;
    }

    enum double W = 1600, M = 40;
    auto body_ = appender!string();
    double y = 0;
    void heading(string text, double size = 44)
    {
        body_.put(format(`<text font-size="%s" font-weight="bold" fill="#111" x="%s" y="%s">%s</text>` ~ "\n",
                         num(size), num(M), num(y), esc(text)));
    }

    // --- 1. the assembly, in a few scenes --------------------------------------
    y += 190;
    Vec[] rest = new Vec[ps.length];
    foreach (ref r; rest) r = [0.0, 0, 0];
    struct Scene { string caption; View view; bool exploded; bool gaps; }
    Scene[] scenes = [
        Scene("Assembled, seen from the front right", makeView([1.0, -1.0, 0.9]), false, true),
        Scene("Assembled, seen from the back left", makeView([-1.0, 1.0, 0.9]), false, false),
    ];
    if (anyExploded)
        scenes ~= Scene("Taken apart (farthest pose of the animation)",
                        makeView([1.0, -1.0, 0.9]), true, false);
    foreach (si, sc; scenes)
    {
        heading(format("%d. %s", si + 1, sc.caption), 38);
        y += 20;
        Vec[] offs;
        foreach (ref p; ps) offs ~= sc.exploded ? p.exploded : [0.0, 0, 0];
        y += scene(body_, M, y, W - 2 * M, 900, sc.view, ps, offs, sc.gaps, true) + 70;
    }

    // --- pieces: every face, the isometric view, every angle and cut -------------
    Named[] faces = [
        Named("Front", makeView([0, -1, 0])), Named("Top", makeView([0, 0, 1])),
        Named("Right", makeView([1, 0, 0])), Named("Back", makeView([0, 1, 0])),
        Named("Bottom", makeView([0, 0, -1])), Named("Left", makeView([-1, 0, 0])),
    ];
    immutable sectionNo = scenes.length + 1;
    heading(format("%d. Pieces: every face, isometric view, angles and cuts", sectionNo));
    y += 30;
    immutable cw = (W - 2 * M) / 3, chh = 470.0;
    foreach (i, ref p; ps)
    {
        y += 20;
        body_.put(format(`<text font-size="36" font-weight="bold" fill="#333" x="%s" y="%s">%s  -  %s x %s x %s mm</text>` ~ "\n",
            num(M), num(y + 30), esc(p.name), formatMm(size(p.element.box, 0)),
            formatMm(size(p.element.box, 1)), formatMm(size(p.element.box, 2))));
        y += 50;
        size_t[][] ai, fi;
        assign(p, faces, ai, fi);
        foreach (k, nv; faces)
            cell(body_, M + (k % 3) * cw, y + (k / 3) * chh, cw, chh, nv, p, ai[k], fi[k]);
        // Third row: the isometric view (two cells wide) and the list of marks.
        immutable ry = y + 2 * chh;
        body_.put(format(`<rect fill="none" stroke="#ccc" stroke-width="2" x="%s" y="%s" width="%s" height="%s"/>` ~ "\n",
                         num(M + 6), num(ry), num(2 * cw - 12), num(chh)));
        body_.put(format(`<text font-size="24" font-weight="bold" fill="#777" x="%s" y="%s">Isometric</text>` ~ "\n",
                         num(M + 20), num(ry + 28)));
        scene(body_, M + 60, ry + 60, 2 * cw - 120, chh - 120, makeView([1.0, -1.0, 0.9]),
              [p], [[0.0, 0, 0]], false, false);
        immutable lx = M + 2 * cw + 20;
        double ly = ry + 30;
        void line(string text, string color, bool bold = false)
        {
            body_.put(format(`<text font-size="22" %s fill="%s" x="%s" y="%s">%s</text>` ~ "\n",
                             bold ? `font-weight="bold"` : "", color, num(lx), num(ly), esc(text)));
            ly += 28;
        }
        line(format("Volume %s cm3", formatMm(p.volume / 1000.0)), "#222", true);
        line(format("Angles (%d):", p.angles.length), "#8c26bf", true);
        foreach (k, m; p.angles)
            if (k < 7) line(formatDegrees(m.degrees) ~ "  on an edge of " ~ formatMm(m.length()) ~ " mm", "#8c26bf");
        if (p.angles.length > 7) line(format("... and %d more", p.angles.length - 7), "#8c26bf");
        line(format("Cuts (%d):", p.feats.length), "#1a8073", true);
        foreach (k, m; p.feats)
            if (k < 5) line(formatMm(m.length) ~ " mm", "#1a8073");
        if (p.feats.length > 5) line(format("... and %d more", p.feats.length - 5), "#1a8073");
        y += 3 * chh + 30;
    }

    // --- tables ---------------------------------------------------------------------
    heading(format("%d. Piece sizes and volumes (mm)", sectionNo + 1));
    y += 40;
    void row(string[] cells, bool head)
    {
        immutable xs = [M, M + 520, M + 760, M + 1000, M + 1240];
        foreach (k, cellText; cells)
            body_.put(format(`<text %s x="%s" y="%s">%s</text>` ~ "\n",
                head ? `font-size="28" font-weight="bold" fill="#111"`
                     : `font-size="28" fill="#222"`, num(xs[k]), num(y), esc(cellText)));
        y += 40;
    }
    row(["Piece", "Width (X)", "Depth (Y)", "Height (Z)", "Volume (cm3)"], true);
    foreach (ref p; ps)
        row([p.name, formatMm(size(p.element.box, 0)), formatMm(size(p.element.box, 1)),
             formatMm(size(p.element.box, 2)), formatMm(p.volume / 1000.0)], false);
    row(["Overall", formatMm(size(all, 0)), formatMm(size(all, 1)),
         formatMm(size(all, 2)), ""], true);
    y += 20;
    heading(format("%d. Gaps between pieces (mm)", sectionNo + 2));
    y += 40;
    auto gaps = gapsBetween(elements);
    if (gaps.length == 0)
        row(["No clear gaps: pieces touch or overlap."], false);
    else
    {
        row(["From", "To", "Axis", "Distance", ""], true);
        foreach (g; gaps)
            row([elements[g.a].name, elements[g.b].name, "XYZ"[g.axis .. g.axis + 1] ~ "",
                 formatMm(g.distance), ""], false);
    }
    y += 40;

    auto o = appender!string();
    o.put(format(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %s %s" width="%s" height="%s" font-family="Helvetica, Arial, sans-serif" data-units="mm">` ~ "\n",
                 num(W), num(y), num(W), num(y)));
    o.put("<title>" ~ esc(title) ~ "</title>\n");
    o.put("<desc>Assembly scenes, every face of every piece with its angles, cuts and quotes, dimension tables. Units mm.</desc>\n");
    o.put(format(`<rect width="%s" height="%s" fill="#fff"/>` ~ "\n", num(W), num(y)));
    o.put(format(`<text font-size="60" font-weight="bold" fill="#111" x="%s" y="80">%s</text>` ~ "\n", num(M), esc(title)));
    o.put(body_.data);
    o.put("</svg>\n");
    return o.data;
}

/// Parts of the last run at rest: the named animation parts, or the whole
/// shape as one element.
ReportPart[] reportParts(ScriptHost host, Shape whole, string wholeName)
{
    ReportPart[] parts;
    foreach (i; 0 .. host.animPartCount())
    {
        auto p = host.animPartShape(i);
        if (p is null) continue;
        auto name = host.animPartName(i);
        parts ~= ReportPart(name.length ? name : "Part " ~ (i + 1).to!string, p);
    }
    // Farthest pose of the animation: the parts' exploded offsets.
    if (host.hasAnimation && parts.length > 1)
    {
        immutable n = host.animPartCount();
        double bestSpread = 0;
        double[] bestPose;
        foreach (s; 0 .. 41)
        {
            auto pose = host.animPose(s / 40.0, cast(int) n);
            double spread = 0;
            foreach (v; pose) spread += abs(v);
            if (spread > bestSpread) { bestSpread = spread; bestPose = pose; }
        }
        size_t k;
        foreach (i; 0 .. n)
        {
            if (host.animPartShape(i) is null) continue;
            if (bestPose.length >= (i + 1) * 3)
                parts[k].exploded = [bestPose[i * 3], bestPose[i * 3 + 1], bestPose[i * 3 + 2]];
            ++k;
        }
    }
    if (parts.length == 0 && whole !is null)
        parts ~= ReportPart(wholeName, cast(const(void)*) &whole.native());
    return parts;
}

/// Write the report to `path`. Returns an empty string on success.
string exportSvg(ScriptHost host, Shape whole, string path, string title)
{
    path = absolutePath(path);
    try
    {
        auto parts = reportParts(host, whole, title);
        if (parts.length == 0) return "nothing to export: run the project first";
        mkdirRecurse(dirName(path));
        write(path, buildReport(parts, title));
    }
    catch (Exception e)
        return e.msg;
    return null;
}
