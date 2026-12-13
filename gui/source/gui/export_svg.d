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
import std.math : sqrt, abs;
import std.path : absolutePath, dirName;
import gui.dimensions;
import gui.imgui : DcadMesh, dcad_mesh_shape, dcad_mesh_free;
import gui.script_host : ScriptHost;
import dcad.occt.topology : dcad_bbox, dcad_volume;
import dcad.shape : Shape;

/// One element to draw: its name and a native TopoDS_Shape pointer.
struct ReportPart
{
    string name;
    const(void)* shape;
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

/// Build the report. `parts` are the elements at rest; `title` heads the sheet.
string buildReport(ReportPart[] parts, string title)
{
    // Boxes, meshes, volumes.
    Element[] elements;
    Tri[][] meshes;
    double[] volumes;
    double extent = 1;
    foreach (p; parts)
    {
        double[6] b;
        dcad_bbox(p.shape, b.ptr);
        elements ~= Element(p.name, b);
    }
    immutable all = union_(elements);
    foreach (a; 0 .. 3) extent = max(extent, size(all, a));
    immutable deflection = max(0.5, extent / 200.0);
    foreach (p; parts)
    {
        meshes ~= meshOf(p.shape, deflection);
        volumes ~= dcad_volume(p.shape);
    }

    enum double W = 1600, M = 40;
    auto body_ = appender!string();
    double y = 0;

    // --- 1. isometric view with overall dimensions and gaps -----------------
    auto iso = makeView([1.0, -1.0, 0.9]);
    y += 190;
    body_.put(format(`<text class="sec" x="%s" y="%s">1. Isometric view: overall size and gaps between elements</text>` ~ "\n", num(M), num(y - 40)));
    {
        Frame f;
        foreach (c; corners(all)) { auto s = project(iso, c); f.add(s[0], s[1]); }
        immutable off = extent * 0.10;
        // Dimension anchor points, pushed away from the model.
        Vec xa = [all[0], all[1] - off, all[2]], xb = [all[3], all[1] - off, all[2]];
        Vec ya = [all[3] + off, all[1], all[2]], yb = [all[3] + off, all[4], all[2]];
        Vec za = [all[0] - off, all[1] - off, all[2]], zb = [all[0] - off, all[1] - off, all[5]];
        foreach (p; [xa, xb, ya, yb, za, zb]) { auto s = project(iso, p); f.add(s[0], s[1]); }
        f.add(f.minX - extent * 0.08, f.minY);   // room for dimension labels
        f.add(f.maxX + extent * 0.08, f.maxY);
        immutable availW = W - 2 * M, availH = 1000.0;
        immutable scale = min(availW / max(f.maxX - f.minX, 1e-6),
                              availH / max(f.maxY - f.minY, 1e-6));
        immutable ox = M + (availW - (f.maxX - f.minX) * scale) / 2 - f.minX * scale;
        immutable oy = y - f.minY * scale;
        body_.put(`<g id="iso">` ~ "\n");
        // All elements share one painter's order: merge, then paint by depth.
        foreach (i, ref m; meshes)
            paint(body_, m, iso, palette[i % palette.length], ox, oy, scale);
        body_.put("</g>\n");
        void dim(Vec a, Vec b, string label, string color = "#06c")
        {
            auto pa = project(iso, a), pb = project(iso, b);
            dimLine(body_, ox + pa[0] * scale, oy + pa[1] * scale,
                    ox + pb[0] * scale, oy + pb[1] * scale, label, color);
        }
        dim(xa, xb, formatMm(size(all, 0)) ~ " mm", "#b22");
        dim(ya, yb, formatMm(size(all, 1)) ~ " mm", "#b22");
        dim(za, zb, formatMm(size(all, 2)) ~ " mm", "#b22");
        foreach (g; gapsBetween(elements))
            dim(g.from, g.to, formatMm(g.distance));
        y += (f.maxY - f.minY) * scale + 70;
    }

    // --- 2. per-element sheets ---------------------------------------------
    body_.put(format(`<text class="sec" x="%s" y="%s">2. Elements: front, top and right views with dimensions</text>` ~ "\n", num(M), num(y)));
    y += 40;
    immutable cellW = (W - 2 * M) / 3;
    immutable cellH = 380.0;
    struct Named { string label; View view; int hAxis; int vAxis; }
    Named[3] sheets = [
        Named("Front", makeView([0, -1, 0]), 0, 2),
        Named("Top",   makeView([0, 0, 1]),  0, 1),
        Named("Right", makeView([1, 0, 0]),  1, 2),
    ];
    foreach (i, e; elements)
    {
        body_.put(format(`<text class="el" x="%s" y="%s">%s  -  %s x %s x %s mm</text>` ~ "\n",
            num(M), num(y + 30), esc(e.name), formatMm(size(e.box, 0)),
            formatMm(size(e.box, 1)), formatMm(size(e.box, 2))));
        y += 50;
        foreach (c, sh; sheets)
        {
            immutable cx = M + c * cellW;
            Frame f;
            foreach (corner; corners(e.box))
            {
                auto s = project(sh.view, corner);
                f.add(s[0], s[1]);
            }
            immutable bw = max(f.maxX - f.minX, 1e-6);
            immutable bh = max(f.maxY - f.minY, 1e-6);
            immutable pad = 70.0;
            immutable scale = min((cellW - 2 * pad) / bw, (cellH - 2 * pad) / bh);
            immutable ox = cx + (cellW - bw * scale) / 2 - f.minX * scale;
            immutable oy = y + (cellH - bh * scale) / 2 - f.minY * scale;
            body_.put(format(`<rect class="cell" x="%s" y="%s" width="%s" height="%s"/>` ~ "\n",
                num(cx + 6), num(y), num(cellW - 12), num(cellH)));
            body_.put(format(`<text class="lab" x="%s" y="%s">%s</text>` ~ "\n",
                num(cx + 20), num(y + 28), sh.label));
            paint(body_, meshes[i], sh.view, palette[i % palette.length], ox, oy, scale);
            immutable x0 = ox + f.minX * scale, x1 = ox + f.maxX * scale;
            immutable y0 = oy + f.minY * scale, y1 = oy + f.maxY * scale;
            dimLine(body_, x0, y1 + 38, x1, y1 + 38,
                    formatMm(size(e.box, sh.hAxis)));
            dimLine(body_, x1 + 38, y1, x1 + 38, y0,
                    formatMm(size(e.box, sh.vAxis)));
        }
        y += cellH + 30;
    }

    // --- 3. tables ------------------------------------------------------------
    body_.put(format(`<text class="sec" x="%s" y="%s">3. Element sizes and volumes (mm)</text>` ~ "\n", num(M), num(y + 20)));
    y += 60;
    void row(string[] cells, bool head)
    {
        immutable xs = [M, M + 520, M + 760, M + 1000, M + 1240];
        foreach (k, cell; cells)
            body_.put(format(`<text class="%s" x="%s" y="%s">%s</text>` ~ "\n",
                head ? "th" : "tr", num(xs[k]), num(y), esc(cell)));
        y += 40;
    }
    row(["Element", "Width (X)", "Depth (Y)", "Height (Z)", "Volume (cm3)"], true);
    foreach (i, e; elements)
        row([e.name, formatMm(size(e.box, 0)), formatMm(size(e.box, 1)),
             formatMm(size(e.box, 2)), formatMm(volumes[i] / 1000.0)], false);
    row(["Overall", formatMm(size(all, 0)), formatMm(size(all, 1)),
         formatMm(size(all, 2)), ""], true);
    y += 20;
    body_.put(format(`<text class="sec" x="%s" y="%s">4. Gaps between elements (mm)</text>` ~ "\n", num(M), num(y + 20)));
    y += 60;
    auto gaps = gapsBetween(elements);
    if (gaps.length == 0)
    {
        row(["No clear gaps: elements touch or overlap."], false);
    }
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
    o.put("<desc>Isometric view, element sheets and dimension tables. Units mm.</desc>\n");
    o.put(format(`<rect width="%s" height="%s" fill="#fff"/>` ~ "\n", num(W), num(y)));
    o.put("<style>.main{font-size:60px;font-weight:bold;fill:#111}.sec{font-size:44px;font-weight:bold;fill:#111}"
          ~ ".el{font-size:34px;font-weight:bold;fill:#333}.lab{font-size:24px;font-weight:bold;fill:#777}"
          ~ ".cell{fill:none;stroke:#ccc;stroke-width:2}.th{font-size:28px;font-weight:bold;fill:#111}"
          ~ ".tr{font-size:28px;fill:#222}</style>\n");
    o.put(format(`<text class="main" x="%s" y="80">%s</text>` ~ "\n", num(M), esc(title)));
    o.put(`<g transform="translate(0 0)">` ~ "\n");
    o.put(body_.data);
    o.put("</g>\n</svg>\n");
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
