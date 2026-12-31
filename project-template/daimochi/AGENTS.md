# AGENTS.md — how this project is laid out

Read this before creating or moving files. Units are millimetres. Axes: +X
right, +Y back (depth), +Z up.

## The idea: a tree of elements

The model is a **tree of elements**. An element is a directory. A leaf shape is
one file; every directory **assembles its children** into a bigger structure,
and its parent assembles it in turn. Each level only knows its direct children.

```
main.d                  entry point: runs the root element + its motion
shed.d                  root element: assembles the top-level directories
motion.d                root motion: combines the children's motions
utils.d                 shared helpers (block, compound, prefixed, shifted, ...)
foundation/             element: REPEATS the basement at the four corners
  dimensions.d
  assembly.d
  motion.d
basement/               element: ONE pad
  dimensions.d
  concrete.d              leaf: one block      (runnable alone)
  membrane.d              leaf: the membrane   (runnable alone)
  plank.d                 leaf: the plank      (runnable alone)
  assembly.d              ONE pad, all leaves  (runnable alone)
  motion.d                how one pad comes apart (runnable alone)
```

A parent imports its children's `assembly.d` and `motion.d`; nothing else
imports them. A directory may also contain sub-directories with the same
layout (module path `parent.child.assembly`).

## The four rules (always apply them)

1. **An element is ONE thing; repetition happens one level up.** An element's
   `assembly.d` builds a single instance. If a pad, joist, stud or window must
   appear four, twelve or thirty times, the **parent** element places the child
   that many times (with `prefixed` and `shifted`). Never loop over positions
   inside the child. If you find yourself writing a loop of placements in an
   element that is also meant to be a unit, split it: make the unit a child
   directory and loop in the new parent.
2. **Everything is visible by itself.** Every `.d` file that builds geometry
   is runnable alone and shows that piece at its real size: a plank file shows
   one plank, the membrane file shows just the membrane, `assembly.d` shows
   the pieces assembled. Leaf files model their piece at the origin; only the
   assembly decides where it sits.
3. **Every directory has a `motion.d`.** It describes how that element comes
   apart (a take-apart loop): its own parts separate, and its children's
   motions are combined. Running `motion.d` shows the animation of that
   element alone. The root has one too (`motion.d` beside `main.d`).
4. **Exactly one file per piece.** Every distinct piece the model makes has
   its own `.d` file, and every piece file builds exactly one piece. Identical
   copies (the left and right post, the four corner planks) are placements of
   the same piece: one file, placed several times by the assembly. A variant
   with different geometry (a mirrored beam, a plank with a mortise) is a
   different piece and gets its own file. Never inline a piece in
   `assembly.d`, never put two pieces in one file. Each piece file exports
   `enum source = sourceFile(__MODULE__);` and the assembly hands it to the
   part (5th field of `NamedPart`): clicking a piece in the preview opens that
   exact file and shows the piece alone. When you change a piece, edit only its
   file (the assembly just places it); when you add one, create its file first,
   then place it. A piece file must read well on its own: real size at the
   origin via `build()`, its material via `dcadMaterial()`, and a human name in
   the `NamedPart` that places it. Geometry shared by several piece files
   (polygons, a parametric builder) goes in the element's `builders.d`, which
   builds no piece itself.

## Files of an element (directory `<name>/`)

| File | Role | Module name |
|---|---|---|
| `dimensions.d` | The numbers: sizes, offsets, spacing. Nothing else holds a literal. | `<name>.dimensions` |
| `<leaf>.d` | ONE piece, at the origin, with `build()` and `source`. | `<name>.<leaf>` |
| `builders.d` | Optional shared geometry for several leaves; builds no piece. | `<name>.builders` |
| `assembly.d` | ONE instance of the element: its leaves and/or child elements. | `<name>.assembly` |
| `motion.d` | The take-apart keyframes of the element. | `<name>.motion` |

For a nested element the module path follows the directories:
`floor/frame/assembly.d` is `module floor.frame.assembly;`.
Every `.d` file starts with a `module` declaration matching its path; all
directories are compiled automatically (hidden folders and `out/` are skipped).

**Frame:** every element is modelled with its origin at the front-left-bottom
corner of its main body. Thin accessories (membranes, flashings) may extend into
negative coordinates. The parent places the element.

## Code contract

**`dimensions.d`** — `enum double` constants only, in the element's own frame:

```d
module basement.dimensions;
enum double blockLength = 400.0;   // along X
enum double blockWidth  = 200.0;   // along Y
enum double blockHeight = 200.0;   // along Z
enum double plankZ      = blockHeight + 3.0;   // where the plank sits
enum double basementTop = plankZ + 27.0;       // where the next layer lands
```

**Leaf file** — one `Shape` at the origin, plus `build()` so it runs alone:

```d
module basement.plank;
import dcad.shape : Shape;
import utils : block, sourceFile;
import basement.dimensions : plankLength, plankWidth, plankThickness;

/// This file, carried by the parts built from it so a click opens it.
enum source = sourceFile(__MODULE__);

Shape douglasPlank() { return block(0, 0, 0, plankLength, plankWidth, plankThickness); }

/// Run this file on its own: the plank at its real size.
Shape build() { return douglasPlank(); }
```

**`assembly.d`** — ONE instance. `parts()` is what the parent imports;
`build()` and `dcadParts()` make the file runnable:

```d
module basement.assembly;
import dcad.shape : Shape;
import utils : NamedPart, moved, assemble;
import basement.concrete : concreteBlock, concreteSource = source;
import basement.plank : douglasPlank, plankSource = source;

NamedPart[] parts()
{
    return [
        NamedPart("concrete", "Concrete block", concreteBlock(), "concrete",
                  concreteSource),
        NamedPart("plank", "Douglas plank", moved(douglasPlank(), 0, 0, plankZ),
                  "wood", plankSource),
    ];
}

Shape build() { return assemble(parts()); }
NamedPart[] dcadParts() { return parts(); }
```

Ids are short and unique inside the element (`concrete`, `plank`); names are
human. The optional fourth field is the material (see Materials); the fifth
is the piece's `source` file.

**`motion.d`** — keyframes in the element's own ids, built with `splitLoop`:

```d
module basement.motion;
import utils : NamedPart, Pose, splitLoop;
import basement.assembly : basementParts = parts;

Pose[] poses()                       // what a parent imports
{
    Pose closed, exploded;
    foreach (i, part; basementParts())
    {
        closed[part.id]   = [0.0, 0.0, 0.0];
        exploded[part.id] = [0.0, 0.0, i * 90.0];     // offsets in mm
    }
    return splitLoop(closed, exploded);   // closed, hold, exploded, hold, closed
}

NamedPart[] dcadParts() { return basementParts(); }   // makes it runnable
Pose[] dcadPoses() { return poses(); }
```

Between two keyframes every part moves in a straight line (a translation), at
constant speed. `splitLoop` gives the simple loop of 5 frames (closed, hold,
exploded, hold, closed): every part goes straight from closed to exploded.
When parts would hit each other doing that, use `stagedLoop(closed, stage1,
stage2, ...)`: each stage is a full pose, so parts move in turns (first the
pin straight out, then the board sideways, then the board away). Motions of
different lengths combine exactly (`combinePoses` merges their keyframes).

### Motions must not collide

A motion where parts pass through each other is wrong. The `check_motion` tool
(or `dcad-gui -C <project> --check-motion <file>`) runs the collision
calculator on a motion file and lists every pair of parts that overlap at any
point: when it starts (which move, how far along), how far each part had
travelled, the overlap size, and how far the moving part would have to shift
along each axis (+X, -Z, ...) to clear the other. Touching faces are fine.

After writing or changing ANY `motion.d`, run `check_motion` on it and on its
parent's `motion.d`, and fix every reported collision before you finish:

1. Read the report. "MODEL OVERLAP" means two parts already overlap when
   closed: fix the geometry or placement, not the motion.
2. For a COLLISION, find a direction in the clearances list that is free for
   the part that moves more, usually the axis the part was inserted along (a
   tenon comes out along its tenon, a pin along its hole).
3. Or let the planner find the order: the `plan_motion` tool (or
   `dcad-gui -C <project> --plan-motion <file> --out <file>`) tries routes for
   each part (straight, lift first then slide, axes grouped) against the
   calculator and writes a `stagedLoop` motion. Check it, then keep it.
   By hand: split the move into translations: move that part along the free axis first
   (one stage), then sideways or away (next stage), with `stagedLoop`. Parts
   that block each other move in different stages; parts that do not can share
   a stage.
4. Run `check_motion` again. Done only when it reports no collisions.

**A parent repeating and assembling children** (`foundation/assembly.d`):

```d
module foundation.assembly;
import utils : NamedPart, assemble, prefixed, shifted;
import basement.assembly : basementParts = parts;   // rename: every child has `parts`

NamedPart[] parts()
{
    NamedPart[] result;
    foreach (corner; corners())                     // repetition lives HERE
        result ~= shifted(prefixed(corner.tag, basementParts()), corner.x, corner.y, 0);
    return result;
}
Shape build() { return assemble(parts()); }
NamedPart[] dcadParts() { return parts(); }
```

- `prefixed("fl", parts)` turns `concrete` into `fl/concrete` so ids stay
  unique across the tree; clicking a part opens the nearest file for its path.
- `shifted(parts, dx, dy, dz)` places the child in the parent's frame. Offsets
  come from a `dimensions.d` (the parent's, or the child's top face), never a
  magic number.
- Import selectively and rename (`parts` → `basementParts`).

**A parent's `motion.d`** combines its children (`prefixedPoses` matches
`prefixed`) and may slide whole children (`slidePoses`):

```d
Pose[] poses()
{
    Pose[][] motions;
    foreach (corner; corners())
    {
        motions ~= prefixedPoses(corner.tag, basementPoses());
        motions ~= slidePoses(prefixed(corner.tag, basementParts()), dx, dy, 0);
    }
    return combinePoses(motions);        // offsets of the same id add up
}
```

**Root** — `shed.d` (module `shed`) assembles the top level with `shedParts()`;
`main.d` just exposes it to the viewer:

```d
Shape dcadMain()         { return build(); }
NamedPart[] dcadParts()  { return shedParts(); }
Pose[] dcadPoses()       { return poses(); }      // from the root motion.d
```

## Creating a new element — checklist

1. Make the directory `<name>/` (lower-case, singular, one word if possible).
2. `dimensions.d` first: all sizes and the surface the next layer lands on.
3. Exactly one leaf file per distinct piece, at the origin, each with
   `build()` that shows just that piece, `dcadMaterial()` and `source`.
4. `assembly.d`: ONE instance, with `parts()`, `build()`, `dcadParts()`. If the
   thing repeats, it does not repeat here: create the parent that repeats it.
5. `motion.d`: `poses()` (`splitLoop`, or `stagedLoop` when parts must move in turns), plus `dcadParts()` and
   `dcadPoses()`.
6. Add the element to its parent's `assembly.d` with `prefixed` and `shifted`,
   and to its parent's `motion.d` with `prefixedPoses` / `combinePoses`.
7. Nothing outside the element duplicates its numbers: import `dimensions.d`.
8. Run every file: each leaf, `assembly.d`, `motion.d`, then `main.d`. Each
   must show its own piece and none may fail. Then run `check_motion` on each
   `motion.d` (see Motions must not collide).

## Rules

- Never rename or drop `parts()`, `build()`, `dcadParts()`, `poses()`,
  `dcadPoses()`: the viewer, the parent and the export need these names.
- Keep files small and named for what they build; numbers live in
  `dimensions.d`.
- Speed: boolean operations (`unionAll`, cuts) cost seconds. Model each
  distinct piece once per call (`auto beam = longBeam();`) and place copies with
  `moved(beam, ...)`/`shifted`; never call a piece's builder inside a loop or
  once per copy. Every file click reruns the element, so slow builds are felt.
- Every leaf element file (the ones that only have `build()`) ends with
  `string dcadMaterial() { return "wood"; }` (preset name or "#rrggbb"), the
  same material its parent's `NamedPart` uses, so the piece looks identical
  alone and inside the assembly. Without it the default surface colour is used.
- Never change `utils.d` signatures; extend it only if no helper fits.
- Scratch files, Python helpers and intermediate data go in `.dcad/work`
  (`$DCAD_WORK`), never in the project root. Exports go in `out/`
  (`mise run export` writes the GLB there).
- Do not leave temporary or generated files in element directories.
- Use the Dimensions button to check sizes and gaps between elements; a gap
  that should be zero (parts that touch) must not be drawn.

## Materials

`NamedPart` has an optional fourth field, `material`. Set it so each part gets
its own look in the viewport and in the GLB export:

```d
NamedPart("concrete", "Concrete block", concreteBlock(), "concrete")
```

Presets: `concrete`, `bitumen` (damp-proof course), `wood`, `pine`, `steel`,
`brick`, `glass`, `insulation`, `plaster`. Any other colour: `"#rrggbb"`.
Leave it out to use the active shader colour. `prefixed` and `shifted` keep
the material, so set it once at the leaf element and parents inherit it.
