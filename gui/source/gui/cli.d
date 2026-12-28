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

unittest
{
    auto args = ["dcad-gui", "--project", "/p", "--open", "a.d,b.d", "--check-motion", "x.d"];
    auto o = extractGlobalOptions(args);
    assert(o.project == "/p" && o.open == ["a.d", "b.d"]);
    assert(args == ["dcad-gui", "--check-motion", "x.d"]);
}
