# Driving dcad from an external agent

Anything that can run shell commands (Claude Code, Codex, a script) can build and
verify dcad projects. Everything below is a plain command with text output and a
meaningful exit status; `dcad-gui --help` lists all options.

Use `-C <project-dir>` to say which project a command is about.

## The take-apart loop

A motion is a list of keyframes; between two keyframes every part moves in a
straight line. A motion is wrong when two parts overlap, by more than touching,
anywhere along those lines.

```
dcad-gui -C <dir> --check-motion motion.d            # 0 clean, 1 collisions, 2 cannot run
dcad-gui -C <dir> --plan-motion motion.d --out motion.d   # 0 found, 1 none, 2 cannot run
```

* `--check-motion` lists every colliding pair: when it starts, how far each
  part had travelled, the overlap size, and how far the moving part would have to
  shift along each axis to clear the other. `MODEL OVERLAP` means the parts
  already overlap when closed: fix the geometry, not the motion.
* `--plan-motion` finds the order. The exploded offsets of the file's current
  motion are the goal; each part is released along a route (straight, or lift
  first then slide, or axes grouped) on which the calculator finds no collision.
  The output is a `motion.d` using `stagedLoop`. Run `--check-motion` on it: it
  must exit 0.

Moving every part straight from closed to exploded collides whenever a part has
to leave a pocket before it can slide away. That is the usual reason a motion
fails; the fix is stages (`stagedLoop` in the project's `utils.d`), which the
planner writes.

## Rebuilding a joint from the carpentry catalogue

github.com/IxDay/carpentry, `joints/`: `sources/<id>.json` holds every timber as
planar face polygons and the assembled-pose offsets; `<id>.glb` holds the
timbers with the reference take-apart baked as animation. Neither is useful to
read by hand, and the source's exploded offsets alone give a motion that
collides (the key goes through the beam). Use the importer:

```
curl -LO https://raw.githubusercontent.com/IxDay/carpentry/main/joints/sources/hako-sen-tsugi.json
curl -LO https://github.com/IxDay/carpentry/raw/main/joints/hako-sen-tsugi.glb
dcad-gui --glb-motion hako-sen-tsugi.glb --source hako-sen-tsugi.json   # the stages, as text
dcad-gui --import-joint hako-sen-tsugi.json --glb hako-sen-tsugi.glb --out ./hako-sen-tsugi
dcad-gui -C ./hako-sen-tsugi --check-motion motion.d                    # exit 0
```

Notes on the data, so nobody has to rediscover them:

* The baked meshes are the **apart** pose. The joint is closed after adding the
  `assemble` offsets; the importer bakes them into the timber files.
* glTF is Y up, in metres; dcad is Z up, in millimetres: `(x, y, z)` becomes
  `(x, -z, y)` times 1000.
* The reference animation loops: apart, together, apart. The importer takes the
  take-apart half and cuts it into stages (a stage ends where a part stops or
  changes direction; moves that overlap in time are one stage).

## Writing geometry

* `block(x0, y0, z0, x1, y1, z1)` for timber, `moved`, `rotatedZ`, `cut`,
  `unionAll`, `prismXY`, `prismXZ` (see `utils.d`).
* `polyhedron(faces)` for a solid given as planar faces (`double[3][][]`): it
  sews them into a watertight solid. Do not drive OCCT through raw bindings:
  a wrong struct layout crashes the process (SIGBUS in `dcad_shape_clone`).
* One file per distinct piece, exporting `enum source = sourceFile(__MODULE__)`
  (see `AGENTS.md` in the project).

## Looking at the result

```
dcad-gui -C <dir> --open main.d --collisions --screenshot /tmp/shot.png --exit-after 120
```

opens the project, runs the collision check and saves the window as a PNG.
