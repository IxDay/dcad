/**
 * Shape helpers for this project.
 *
 * These are deliberately thin: a block is an OCCT box translated by a
 * gp_Trsf, and a part is the sequential fuse of its blocks. Keeping the helper
 * local makes the geometry files read as data, not as kernel plumbing.
 */
module utils;

import std.string : toStringz;
import dcad.shape : Shape, checkOcct;
import dcad.occt.topology : TopoDS_Shape, dcad_shape_free;

extern(C) nothrow @nogc
{
    int dcad_guarded_box(double dx, double dy, double dz, void** out_);
    int dcad_guarded_fuse(const(void)* a, const(void)* b, void** out_);
    int dcad_guarded_transform(const(void)* shape, int mirrorMode,
                               double rotZDeg, double dx, double dy, double dz,
                               void** out_);
    int dcad_make_compound(const(void)** shapes, int n, void** out_);
}

private Shape fromNative(void* p)
{
    auto shape = new Shape(*cast(TopoDS_Shape*) p);
    dcad_shape_free(p);
    return shape;
}

/// A box from two opposite corners, both in millimetres.
Shape block(double x0, double y0, double z0,
            double x1, double y1, double z1)
{
    immutable dx = x1 - x0;
    immutable dy = y1 - y0;
    immutable dz = z1 - z0;
    if (!(dx > 0 && dy > 0 && dz > 0))
    {
        import std.format : format;
        assert(false, format("block corners are reversed or flat: "
            ~ "(%s, %s, %s) -> (%s, %s, %s)", x0, y0, z0, x1, y1, z1));
    }

    void* boxed;
    checkOcct(dcad_guarded_box(dx, dy, dz, &boxed), "box");
    auto result = fromNative(boxed);

    void* placed;
    checkOcct(dcad_guarded_transform(cast(const(void)*)&result.native(),
                                     0, 0, x0, y0, z0, &placed), "translate");
    return fromNative(placed);
}

/// Translate a finished part; used for the exploded keyframes.
Shape moved(Shape shape, double dx, double dy, double dz)
{
    void* placed;
    checkOcct(dcad_guarded_transform(cast(const(void)*)&shape.native(),
                                     0, 0, dx, dy, dz, &placed), "translate");
    return fromNative(placed);
}

/// Fuse blocks into one solid. The blocks may touch or overlap.
Shape unionAll(Shape[] shapes...)
{
    assert(shapes.length > 0, "unionAll needs at least one block");
    auto result = shapes[0];
    foreach (shape; shapes[1 .. $])
    {
        void* fused;
        checkOcct(dcad_guarded_fuse(cast(const(void)*)&result.native(),
                                    cast(const(void)*)&shape.native(), &fused),
                  "fuse");
        result = fromNative(fused);
    }
    return result;
}

/// An assembly is a compound: the pieces keep their own identity in the
/// preview's parts list instead of being merged into one solid.
Shape compound(Shape[] shapes...)
{
    const(void)*[] ptrs;
    foreach (shape; shapes)
        ptrs ~= cast(const(void)*)&shape.native();
    void* result;
    checkOcct(dcad_make_compound(ptrs.ptr, cast(int) ptrs.length, &result),
              "compound");
    return fromNative(result);
}

/// The animation protocol uses these three fields.
struct NamedPart
{
    string id;
    string name;
    Shape shape;
    /// Optional look: a preset ("concrete", "bitumen", "wood", "steel", ...) or "#rrggbb".
    string material;
    /// The file that builds the piece (`sourceFile(__MODULE__)` of its leaf
    /// module). Clicking the piece in the preview opens it.
    string source;
}

/// Project-relative path of a module's file: "basement.plank" becomes
/// "basement/plank.d". Every piece file exports `enum source = sourceFile(__MODULE__);`.
string sourceFile(string mod)
{
    import std.array : replace;
    return mod.replace(".", "/") ~ ".d";
}

/// Prefix every part id with its element name: "pad-fl" -> "basement/pad-fl".
/// A parent does this when it takes a child's parts, so ids stay unique across
/// the whole tree and the GUI can open the child's assembly.d from the id.
NamedPart[] prefixed(string element, NamedPart[] parts)
{
    NamedPart[] result;
    foreach (part; parts)
        result ~= NamedPart(element ~ "/" ~ part.id, part.name, part.shape,
                           part.material, part.source);
    return result;
}

/// Move a child's parts into the parent's frame. Every element is modelled in
/// its own frame (origin = front, left, bottom corner of its main body); the
/// parent offsets it.
NamedPart[] shifted(NamedPart[] parts, double dx, double dy, double dz)
{
    NamedPart[] result;
    foreach (part; parts)
        result ~= NamedPart(part.id, part.name, moved(part.shape, dx, dy, dz),
                           part.material, part.source);
    return result;
}

/// The parts of an element as one compound: what `build()` returns.
Shape assemble(NamedPart[] parts)
{
    Shape[] shapes;
    foreach (part; parts)
        shapes ~= part.shape;
    return compound(shapes);
}

/// One keyframe: part id -> [dX, dY, dZ] offset from the assembled position.
alias Pose = double[3][string];

/// Prefix the ids of every frame, to match `prefixed` on the parts.
Pose[] prefixedPoses(string element, Pose[] poses)
{
    Pose[] result;
    foreach (frame; poses)
    {
        Pose copy;
        foreach (id, offset; frame)
            copy[element ~ "/" ~ id] = offset;
        result ~= copy;
    }
    return result;
}

/// Frame-wise sum of several motions. Parts only one motion mentions keep
/// their offset; a part in several gets the offsets added. Every motion must
/// have the same number of frames (use `splitLoop`: always 5).
Pose[] combinePoses(Pose[][] motions...)
{
    Pose[] result;
    foreach (motion; motions)
    {
        if (result.length == 0)
            result.length = motion.length;
        assert(motion.length == result.length, "motions differ in frame count");
        foreach (i, frame; motion)
            foreach (id, offset; frame)
            {
                if (auto have = id in result[i])
                    foreach (k; 0 .. 3) (*have)[k] += offset[k];
                else
                    result[i][id] = offset;
            }
    }
    return result;
}

/// The standard take-apart loop: closed, hold, exploded, hold, closed.
Pose[] splitLoop(Pose closed, Pose exploded)
{
    return [closed, closed, exploded, exploded, closed];
}

/// Every listed part moved by the same offset in the exploded frames: how a
/// parent slides a whole child away. Combine it with the child's own motion.
Pose[] slidePoses(NamedPart[] parts, double dx, double dy, double dz)
{
    Pose closed;
    Pose exploded;
    foreach (part; parts)
    {
        closed[part.id] = [0.0, 0.0, 0.0];
        exploded[part.id] = [dx, dy, dz];
    }
    return splitLoop(closed, exploded);
}
