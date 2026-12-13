# AGENTS.md — how this project is laid out

Read this before creating or moving files. Units are millimetres. Axes: +X
right, +Y back (depth), +Z up.

## The idea: a tree of elements

The model is a **tree of elements**. An element is a directory. A leaf element
is one shape; every other element **assembles its sub-elements** into a bigger
structure, and its parent assembles it in turn:

```
main.d                  root: assembles the top-level elements
utils.d                 shared helpers (blocks, compound, prefixed, shifted, assemble)
basement/               element: a course of concrete pads
  dimensions.d            every number of this element, in mm
  concrete.d              leaf shape: one block              (runnable)
  assembly.d              assembles the blocks into pads     (runnable)
floor/                  element: rim joists, joists, deck
  dimensions.d
  joist.d
  assembly.d
  frame/                sub-element: a directory inside an element
    dimensions.d
    assembly.d
```

A directory inside an element is a sub-element, with exactly the same layout.
Nest as deep as the structure needs; each level only knows its direct children.

## Files of an element (directory `<name>/`)

| File | Role | Module name |
|---|---|---|
| `dimensions.d` | The numbers: sizes, offsets, spacing. Nothing else reads a literal. | `<name>.dimensions` |
| `<leaf>.d` | One shape builder per kind of piece (`joist.d`, `concrete.d`). | `<name>.<leaf>` |
| `assembly.d` | Assembles the leaves and child elements. | `<name>.assembly` |

For a nested element the module path follows the directories:
`floor/frame/assembly.d` is `module floor.frame.assembly;`.

Every `.d` file must start with a `module` declaration matching its path, and
every directory of `.d` files is compiled automatically (hidden folders and
`out/` are skipped).

## Code contract

**`dimensions.d`** — `enum double` constants only, in the element's own frame:

```d
module basement.dimensions;
enum double blockLength = 400.0;   // along X
enum double blockWidth  = 200.0;   // along Y
enum double blockHeight = 200.0;   // along Z
enum double basementTop = blockHeight;   // where the next layer lands
```

**Leaf file** — builds one `Shape`, and has a `build()` so it can be run alone:

```d
module basement.concrete;
import dcad.shape : Shape;
import utils : block;
import basement.dimensions : blockLength, blockWidth, blockHeight;

Shape concreteBlock(double x, double y)
{
    return block(x, y, 0, x + blockLength, y + blockWidth, blockHeight);
}

/// Run this file on its own.
Shape build() { return concreteBlock(0, 0); }
```

**`assembly.d`** — returns the element's parts in the element's own frame and is
runnable on its own:

```d
module basement.assembly;
import dcad.shape : Shape;
import utils : NamedPart, assemble;

/// Parts in this element's frame. Ids are unique inside the element.
NamedPart[] parts()
{
    NamedPart[] result;
    foreach (pad; pads())
        result ~= NamedPart(pad.id, pad.name, concreteBlock(pad.x, pad.y));
    return result;
}

Shape build() { return assemble(parts()); }          // run this file alone
NamedPart[] dcadParts() { return parts(); }          // shown with dimensions
```

`parts()` is the name a parent imports. `build()` and `dcadParts()` make the
file runnable: press Run on it to see just this element. `build()` alone is
enough for a leaf.

**A parent assembling children** (`main.d` or a parent's `assembly.d`):

```d
import utils : NamedPart, assemble, prefixed, shifted;
import basement.assembly : basementParts = parts;   // rename: every child has `parts`
import floor.assembly : floorParts = parts;
import basement.dimensions : basementTop;

NamedPart[] shedParts()
{
    NamedPart[] result;
    result ~= shifted(prefixed("basement", basementParts()), 0, 0, 0);
    result ~= shifted(prefixed("floor", floorParts()), 0, 0, basementTop);
    return result;
}
```

- `prefixed("child", parts)` turns id `pad-fl` into `child/pad-fl`, so ids stay
  unique in the whole tree and clicking the part opens `child/assembly.d`.
- `shifted(parts, dx, dy, dz)` moves a child into the parent's frame. Every
  element is modelled with its origin at its **front, left, bottom** corner and
  placed by its parent. The offset comes from the parent's or the child's
  `dimensions.d` (for example the child below's top face), never a magic number.
- Import selectively and rename (`parts` → `basementParts`) to avoid clashes.

**Root `main.d`** also exposes the model to the viewer:

```d
Shape dcadMain()         { return assemble(shedParts()); }
NamedPart[] dcadParts()  { return shedParts(); }          // part list
Pose[] dcadPoses()       { ... }   // optional take-apart animation
```

`dcadPoses()` returns keyframes: each is `double[3][string]` mapping a part id
(the *prefixed* id) to a `[dX, dY, dZ]` offset. Keep first and last frames
equal for a seamless loop.

## Creating a new element — checklist

1. Make the directory `<name>/` (lower-case, singular, one word if possible).
2. `dimensions.d` first: all sizes and the surface the next layer lands on.
3. One leaf file per kind of piece, each with `build()`.
4. `assembly.d` with `parts()`, `build()`, `dcadParts()`; ids are short and
   stable (`pad-fl`), names are human (`Front left pad`).
5. Add the element to its parent's parts function with `prefixed` and `shifted`.
6. Nothing outside the element duplicates its numbers: import from its
   `dimensions.d`.
7. Run the leaf, then `assembly.d`, then `main.d` — each must run on its own.

## Rules

- Keep files small and named for what they build; numbers live in
  `dimensions.d`.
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
NamedPart("pad-fl", "Front left block", concreteBlock(x, y), "concrete")
```

Presets: `concrete`, `bitumen` (damp-proof course), `wood`, `pine`, `steel`,
`brick`, `glass`, `insulation`, `plaster`. Any other colour: `"#rrggbb"`.
Leave it out to use the active shader colour. `prefixed` and `shifted` keep
the material, so set it once at the leaf element and parents inherit it.
