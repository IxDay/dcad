/**
 * Global command-line options, valid in every mode, so a script (or the
 * agent) can launch dcad on a given project and drive it:
 *
 *   -C, --project <dir>     the project directory (instead of the positional)
 *   --open <file[,file..]>  open these project files at startup, in order
 *   --screenshot <out.png>  once everything is loaded and idle, save the
 *                           window as a PNG and exit
 *   --screenshot-delay <s>  idle time before the capture (default 1.5)
 *   --exit-after <s>        quit after this many seconds (0 = never)
 *   --new-session           (--agent-run) start a fresh agent conversation
 *   --collisions            once the files are open, run the collision check
 *                           and select the first collision
 *
 * They are removed from `args`, so the existing positional handling
 * (`dcad-gui <dir>`, `--export`, `--agent-run`, `--check-motion`) is untouched.
 */
module gui.cli;

import std.array : split;
import std.conv : to;

struct CliOptions
{
    string project;
    string[] open;
    string screenshot;
    double screenshotDelay = 1.5;
    double exitAfter = 0;
    bool collisions;
    bool newSession;
}

CliOptions extractGlobalOptions(ref string[] args)
{
    CliOptions o;
    string[] rest = args.length ? [args[0]] : null;
    for (size_t i = 1; i < args.length; ++i)
    {
        immutable a = args[i];
        immutable hasValue = i + 1 < args.length;
        if ((a == "-C" || a == "--project") && hasValue)
            o.project = args[++i];
        else if (a == "--open" && hasValue)
            o.open ~= args[++i].split(",");
        else if (a == "--screenshot" && hasValue)
            o.screenshot = args[++i];
        else if (a == "--screenshot-delay" && hasValue)
            o.screenshotDelay = args[++i].to!double;
        else if (a == "--new-session")
            o.newSession = true;
        else if (a == "--collisions")
            o.collisions = true;
        else if (a == "--exit-after" && hasValue)
            o.exitAfter = args[++i].to!double;
        else
            rest ~= a;
    }
    args = rest;
    return o;
}

/// True when the arguments ask for the usage text.
bool wantsHelp(const(string)[] args)
{
    foreach (a; args[args.length ? 1 : 0 .. $])
        if (a == "--help" || a == "-h") return true;
    return false;
}

/// Everything that can be passed on the command line.
string helpText()
{
    return q"HELP
dcad-gui: a CAD editor for D projects (OCCT, ImGui) with an embedded agent.

USAGE
  dcad-gui [options] [project]            open a project in the editor
  dcad-gui --new-project <dir>            create the sample project in <dir>
  dcad-gui --export <out.glb> [options] [project]
  dcad-gui --agent-run "<prompt>" [project] [active-file] [options]
  dcad-gui --check-motion [project] <file.d> [--json] [options]
  dcad-gui --plan-motion [project] <file.d> [--out motion.d] [--json] [options]
  dcad-gui --glb-motion <file.glb> [--source <source.json>]
  dcad-gui --import-joint <source.json> --out <dir> [--glb <file.glb>]
  dcad-gui --fetch-joint <id> --out <dir> [--module-prefix a.b]
  dcad-gui --help | -h

OPENING A PROJECT
  project                   a project directory, its .dcad/config.toml, or a .d
                            file. Without one, the project in the current
                            directory opens, else the most recent project, else
                            the startup chooser.
  -C, --project <dir>       the project directory, for every mode below (use it
                            instead of the positional argument in scripts)

MODES
  --new-project <dir>       scaffold the daimochi sample project in <dir>
  --export <out.glb>        compile and run the project, write the GLB, exit
                            (no window)
      --shader wood|default   surface look in the file (default: default)
      --steps N               animation steps to export
      --fps F                 animation frame rate to export
  --agent-run "<prompt>"    send one prompt to the embedded agent as the Agent
                            tab does, print the transcript, reload the project
                            and exit. [project] and [active-file] follow.
      --new-session           start a fresh conversation first (otherwise the
                            latest one continues)
  --check-motion <file.d>   run the file's animation through the collision
                            calculator and print every pair of parts that
                            overlap (when, how far, how to clear it). Exit
                            status: 0 clean, 1 collisions, 2 could not run.
      --json                  machine-readable output
  --plan-motion <file.d>    find a collision-free take-apart for the file's
                            parts: the exploded offsets of its current motion
                            are the goal, each part gets a route (lift first,
                            then slide out...) checked with the calculator.
                            Prints the order of moves and a motion.d using
                            stagedLoop. Exit status: 0 found, 1 none, 2 error.
      --out <file>            write the generated motion module there
  --glb-motion <file.glb>   cut the animation baked in a .glb (the reference
                            joints of ixday.github.io/carpentry) into
                            translation stages: who moves, along which axis,
                            in which order, in dcad's frame (mm, Z up)
      --source <source.json>  the joint's source, to know which end of the
                            animation is the closed joint
  --fetch-joint <id>        download a github.com/IxDay/carpentry catalogue joint
                            (joints/<id>.glb + joints/sources/<id>.json) and
                            import it as above; --module-prefix makes it an
                            element of an existing project (joints.<id>.*)
  --import-joint <source.json>
                            build a dcad project from a catalogue joint: one
                            file per timber (planar faces -> polyhedron), the
                            assembly, and the take-apart from --glb if given
      --out <dir>             new project directory (required)
      --glb <file.glb>        the reference animation for motion.d

SCRIPTING THE WINDOW (editor mode)
  --open <file[,file...]>   open these project files, one after the other,
                            each once the previous one has finished running
  --collisions              after the files are open, run the collision check
                            of the animation and select the first collision
  --screenshot <out.png>    when everything has loaded and is idle, save the
                            window as a PNG and exit
  --screenshot-delay <s>    idle time before the capture (default 1.5)
  --exit-after <s>          quit after this many seconds (0 = never)

DIAGNOSTICS
  --debug                   write a verbose log (also DCAD_DEBUG=1): every log
                            line, UI stall detection with a process sample,
                            child-process tracing. Logs and crash reports are
                            in ~/Library/Logs/dcad (macOS),
                            $XDG_STATE_HOME/dcad/logs (Linux) or
                            %LOCALAPPDATA%\dcad\logs (Windows).
  --crash-report <file>     print a saved crash report with demangled symbols
                            (used by the crash handler itself)

ENVIRONMENT
  DCAD_DEBUG=1              same as --debug
  DCAD_DEBUG_LOG=<file>     where the verbose log goes
  DCAD_DEBUG_OPEN=a.d,b.d   open files 6 s apart (UI stall reproduction)
  DCAD_DEBUG_PICK=u,v       log which part is under a point of the preview
  DCAD_DEBUG_CLICK_ID=<id>  open a part's source file as if it was clicked
  DCAD_DEBUG_SOURCES=1      log every part's source file after a run
  DCAD_SHELL_TIMEOUT=<s>    default timeout of the agent's shell tool (120)
  DCAD_COMPILE_TIMEOUT=<s>  timeout of the plugin compile (600)
  DCAD_LSP_EXECUTABLE=<f>   serve-d to use for the D language server
  DCAD_LSP_STDERR=1         show serve-d's stderr instead of discarding it
  DCAD_CRASH_NO_SNAPSHOT=1  skip the process snapshot in crash reports
  DCAD_JOB_NO_GCDISABLE=1   keep the GC on while a script runs

FOR AGENTS (anything that can run shell commands)
  Work in a project directory with -C <dir>; every command prints plain text
  and returns a meaningful exit status. Typical loop for a take-apart:
    dcad-gui -C <dir> --check-motion motion.d      # what collides, when, how
    dcad-gui -C <dir> --plan-motion motion.d --out motion.d   # find an order
    dcad-gui -C <dir> --check-motion motion.d      # prove it: exit 0
  Rebuilding a catalogue joint (github.com/IxDay/carpentry, joints/):
    curl -LO .../joints/sources/<id>.json   curl -LO .../joints/<id>.glb
    dcad-gui --import-joint <id>.json --glb <id>.glb --out ./<id>
    dcad-gui -C ./<id> --check-motion motion.d

EXAMPLES
  dcad-gui ~/shed
  dcad-gui -C ~/shed --open floor/corner.d --screenshot /tmp/corner.png
  dcad-gui -C ~/shed --check-motion floor/motion.d
  dcad-gui --agent-run "fix the collisions in joints/a" ~/shed --new-session
HELP";
}

unittest
{
    assert(wantsHelp(["dcad-gui", "-h"]) && wantsHelp(["dcad-gui", "x", "--help"]));
    assert(!wantsHelp(["dcad-gui", "--check-motion", "a.d"]));
    assert(helpText().length > 500);
}

unittest
{
    auto args = ["dcad-gui", "--project", "/p", "--open", "a.d,b.d", "--check-motion", "x.d"];
    auto o = extractGlobalOptions(args);
    assert(o.project == "/p" && o.open == ["a.d", "b.d"]);
    assert(args == ["dcad-gui", "--check-motion", "x.d"]);
}
