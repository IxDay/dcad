/**
 * Dimensions ("cotes") between the elements of a model.
 *
 * Everything here is plain geometry on axis-aligned bounding boxes, in
 * millimetres and the CAD frame (X right, Y back, Z up). The viewport draws
 * the result as an overlay and the SVG report writes the same numbers, so the
 * two always agree.
 */
module gui.dimensions;

import std.algorithm.comparison : max, min;
import std.math : abs, round;

/// Axis-aligned box: [xmin, ymin, zmin, xmax, ymax, zmax].
alias Box = double[6];

struct Element
{
    string name;
    Box box;
}

/// A clear gap between two elements along one axis. `from`/`to` are the facing
/// points of the two elements; the line is drawn between them.
struct Gap
{
    size_t a;
    size_t b;
    int axis;           /// 0 = X, 1 = Y, 2 = Z
    double distance;    /// always > 0
    double[3] from;
    double[3] to;
}

/// Elements whose faces are closer than this are considered touching.
enum double touchTolerance = 0.01;

Box translated(Box box, double dx, double dy, double dz)
{
    return [box[0] + dx, box[1] + dy, box[2] + dz,
            box[3] + dx, box[4] + dy, box[5] + dz];
}

Box union_(const Element[] elements)
{
    Box result = [double.infinity, double.infinity, double.infinity,
                  -double.infinity, -double.infinity, -double.infinity];
    foreach (e; elements)
        foreach (i; 0 .. 3)
        {
            result[i] = min(result[i], e.box[i]);
            result[i + 3] = max(result[i + 3], e.box[i + 3]);
        }
    return result;
}

double size(const Box box, int axis) { return box[axis + 3] - box[axis]; }

/// Round to 0.1 mm and drop a useless ".0": 900 -> "900", 12.5 -> "12.5".
string formatMm(double value)
{
    import std.format : format;
    immutable rounded = round(value * 10) / 10;
    auto text = format("%.1f", rounded);
    if (text.length > 2 && text[$ - 2 .. $] == ".0")
        text = text[0 .. $ - 2];
    return text;
}

private bool overlaps(const Box a, const Box b, int axis)
{
    return min(a[axis + 3], b[axis + 3]) - max(a[axis], b[axis]) > touchTolerance;
}

/**
 * For every element and every axis direction, the nearest element facing it
 * with a clear gap. Only elements whose projections overlap on the other two
 * axes count, so the dimension runs straight from face to face. Each pair is
 * reported once.
 */
Gap[] gapsBetween(const Element[] elements)
{
    Gap[] gaps;
    bool[ulong] seen;
    foreach (a, ea; elements)
        foreach (axis; 0 .. 3)
        {
            // Nearest neighbour on the positive side of `a`.
            double best = double.infinity;
            size_t bestIndex = size_t.max;
            foreach (b, eb; elements)
            {
                if (a == b) continue;
                immutable gap = eb.box[axis] - ea.box[axis + 3];
                if (gap <= touchTolerance || gap >= best) continue;
                bool facing = true;
                foreach (other; 0 .. 3)
                    if (other != axis && !overlaps(ea.box, eb.box, other))
                        facing = false;
                if (!facing) continue;
                best = gap;
                bestIndex = b;
            }
            if (bestIndex == size_t.max) continue;
            immutable key = cast(ulong) min(a, bestIndex) << 34
                          | cast(ulong) max(a, bestIndex) << 4 | axis;
            if (key in seen) continue;
            seen[key] = true;

            auto eb = elements[bestIndex];
            Gap g;
            g.a = a;
            g.b = bestIndex;
            g.axis = axis;
            g.distance = best;
            foreach (other; 0 .. 3)
            {
                if (other == axis) continue;
                immutable lo = max(ea.box[other], eb.box[other]);
                immutable hi = min(ea.box[other + 3], eb.box[other + 3]);
                g.from[other] = g.to[other] = (lo + hi) / 2;
            }
            g.from[axis] = ea.box[axis + 3];
            g.to[axis] = eb.box[axis];
            gaps ~= g;
        }
    return gaps;
}

unittest
{
    Element[] e = [
        Element("a", [0, 0, 0, 100, 50, 20]),
        Element("b", [130, 0, 0, 200, 50, 20]),
        Element("c", [0, 0, 20, 100, 50, 40]),   // touches a: no gap
    ];
    auto gaps = gapsBetween(e);
    assert(gaps.length == 1);
    assert(gaps[0].axis == 0 && abs(gaps[0].distance - 30) < 1e-9);
    assert(formatMm(12.5) == "12.5" && formatMm(900) == "900");
    assert(size(union_(e), 0) == 200);
}
