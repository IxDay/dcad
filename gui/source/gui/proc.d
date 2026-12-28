/**
 * Child processes that can never hang the caller.
 *
 * `runBounded` runs a command with
 *   - stdin closed (nothing can wait for keyboard input; a debugger or REPL
 *     started by mistake sees EOF and quits),
 *   - stdout and stderr merged and captured (capped),
 *   - a wall-clock timeout,
 *   - cancellation (polled every 100 ms),
 *   - its own process group, so a timeout or cancel takes the whole tree down
 *     (the shell, the debugger and the program it started), not just the shell,
 *   - a bounded wait for the output pipe after the process exits (a background
 *     job that inherited the pipe used to keep the reader blocked forever).
 * Every start, periodic heartbeat, kill and exit goes to the debug log, and
 * the command is recorded as crash-report state while it runs, so a stuck
 * command is visible instead of silent.
 *
 * This exists because an agent `shell` call to `lldb -b -o run ./test | tail`
 * once blocked the whole agent for days: the debugger sat on a stopped test
 * program, and nothing in dcad ever gave up on it.
 */
module gui.proc;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, msecs;

import std.algorithm : min;
import std.conv : to;
import std.process : Config, Pid, Redirect, kill, pipeProcess, pipeShell,
                    tryWait, wait;

import gui.debuglog : dlog, debugState;

struct ProcResult
{
    int status;            /// exit code; negative = killed by that signal
    string output;         /// merged stdout + stderr (may be truncated)
    bool timedOut;
    bool cancelled;
    bool pipeHeld;         /// exited, but a background child kept the pipe open
    bool truncated;        /// output exceeded `maxOutput`
    double seconds;
    int pid;
}

/// What a caller passes to `runBounded`.
struct ProcSpec
{
    string[] argv;                 /// program and arguments (if `shell` is empty)
    string shell;                  /// a shell command line instead of argv
    string[string] env;
    string workDir;
    Config baseConfig = Config.none;   /// e.g. suppressConsole on Windows
    double timeoutSeconds = 120;   /// <= 0 means no timeout (do not use)
    size_t maxOutput = 256 * 1024;
    /// Short label for logs and crash reports.
    string label;
}

private final class Capture
{
    Mutex lock;
    ubyte[] stored;
    string tail;          // most recent output lines, for progress
    bool done;
    bool truncated;
    this() { lock = new Mutex; }
}

private string lastLines(string text, size_t count = 12)
{
    import std.string : splitLines;
    import std.array : join;
    auto lines = text.splitLines;
    if (lines.length > count) lines = lines[$ - count .. $];
    return lines.join("\n");
}

/// Everything below `root`, from `pgrep -P` (POSIX), so a kill also reaches
/// processes that left the original process group.
private int[] descendants(int root)
{
    int[] found;
    version (Posix)
    {
        import std.process : execute;
        import std.string : splitLines, strip;
        int[] queue = [root];
        foreach (_; 0 .. 64)
        {
            if (queue.length == 0) break;
            immutable parent = queue[0];
            queue = queue[1 .. $];
            try
            {
                auto r = execute(["pgrep", "-P", parent.to!string]);
                foreach (line; r.output.splitLines)
                    if (line.strip.length)
                    {
                        immutable child = line.strip.to!int;
                        found ~= child;
                        queue ~= child;
                    }
            }
            catch (Exception) { break; }
        }
    }
    return found;
}

/// Kill a process and everything it started.
void killTree(Pid pid, int osPid)
{
    version (Posix)
    {
        import core.sys.posix.signal : posixKill = kill, SIGKILL, SIGCONT;
        auto kids = descendants(osPid);
        // The group first (the shell and its pipeline), then each descendant
        // by pid (a debugger's target lives in another group). SIGKILL works
        // on stopped (traced) processes where SIGTERM would stay queued.
        posixKill(-osPid, SIGKILL);
        foreach (k; kids)
        {
            posixKill(k, SIGCONT);
            posixKill(k, SIGKILL);
        }
        posixKill(osPid, SIGKILL);
    }
    else
    {
        import std.process : spawnProcess, wait;
        try wait(spawnProcess(["taskkill", "/F", "/T", "/PID", osPid.to!string]));
        catch (Exception) {}
        try kill(pid); catch (Exception) {}
    }
}

/**
 * Run `spec` to completion, timeout or cancellation. `progress` (optional) is
 * called about every 2 seconds and whenever output arrives with the recent
 * output lines and the seconds elapsed.
 */
ProcResult runBounded(ProcSpec spec, scope bool delegate() cancelled = null,
                      scope void delegate(string tail, double seconds) progress = null)
{
    ProcResult result;
    immutable began = MonoTime.currTime;
    immutable label = spec.label.length ? spec.label
        : (spec.shell.length ? spec.shell : (spec.argv.length ? spec.argv[0] : "?"));

    Config config = spec.baseConfig;
    version (Posix)
        config.preExecFunction = function bool() nothrow @nogc @trusted {
            // Own process group: one kill reaches the whole pipeline.
            import core.sys.posix.unistd : setpgid;
            return setpgid(0, 0) == 0;
        };
    immutable redirects = Redirect.stdin | Redirect.stdout | Redirect.stderrToStdout;
    auto pipes = spec.shell.length
        ? pipeShell(spec.shell, redirects, spec.env, config, spec.workDir)
        : pipeProcess(spec.argv, redirects, spec.env, config, spec.workDir);
    pipes.stdin.close();                // EOF now: nothing may wait for input
    immutable osPid = pipes.pid.processID;
    result.pid = osPid;
    dlog("proc: start pid %d (timeout %.0f s): %s", osPid, spec.timeoutSeconds, label);
    debugState("proc", "pid " ~ osPid.to!string ~ ": " ~ label);
    scope(exit) debugState("proc", "");

    auto cap = new Capture;
    void append(const(ubyte)[] chunk)
    {
        synchronized (cap.lock)
        {
            if (cap.stored.length < spec.maxOutput)
                cap.stored ~= chunk[0 .. min(chunk.length,
                                             spec.maxOutput - cap.stored.length)];
            else cap.truncated = true;
            cap.tail = lastLines(cap.tail ~ "\n" ~ cast(string) chunk.idup);
        }
    }
    auto reader = new Thread({
        version (Posix)
        {
            // read(2) returns what is available; fread would wait for a full
            // buffer and hold back short output until the process exits.
            import core.sys.posix.unistd : read;
            import core.stdc.errno : errno, EINTR;
            ubyte[4096] buf;
            immutable fd = pipes.stdout.fileno;
            while (true)
            {
                immutable n = read(fd, buf.ptr, buf.length);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                append(buf[0 .. n]);
            }
        }
        else
        {
            foreach (ubyte[] chunk; pipes.stdout.byChunk(256))
                append(chunk);
        }
        synchronized (cap.lock) cap.done = true;
    });
    reader.isDaemon = true;
    reader.start();

    long lastBeatMs = -1;
    long lastProgressMs = -1000;
    string lastTail;
    bool exited;
    while (true)
    {
        auto r = tryWait(pipes.pid);
        if (r.terminated) { result.status = r.status; exited = true; break; }

        immutable ms = (MonoTime.currTime - began).total!"msecs";
        if (cancelled !is null && cancelled())
        {
            result.cancelled = true;
            dlog("proc: cancelled pid %d after %d ms: %s", osPid, ms, label);
            break;
        }
        if (spec.timeoutSeconds > 0 && ms > cast(long)(spec.timeoutSeconds * 1000))
        {
            result.timedOut = true;
            dlog("proc: TIMEOUT pid %d after %d ms, killing the process tree: %s",
                 osPid, ms, label);
            break;
        }
        if (progress !is null)
        {
            string tail;
            synchronized (cap.lock) tail = cap.tail;
            // New output at once (rate limited), otherwise a heartbeat every
            // 2 seconds so a silent command still shows it is alive.
            if ((tail != lastTail && ms - lastProgressMs >= 150)
                || ms - lastProgressMs >= 2000)
            {
                lastProgressMs = ms;
                lastTail = tail;
                progress(tail, ms / 1000.0);
            }
        }
        if (ms / 10_000 != lastBeatMs)
        {
            lastBeatMs = ms / 10_000;
            if (ms >= 10_000)
                dlog("proc: pid %d still running after %d s: %s",
                     osPid, ms / 1000, label);
        }
        Thread.sleep(100.msecs);
    }

    if (!exited)
    {
        killTree(pipes.pid, osPid);
        result.status = wait(pipes.pid);
    }

    // Normally the pipe closes with the process. A background child that
    // inherited it keeps it open: give the reader a moment, then move on.
    foreach (_; 0 .. 15)
    {
        bool done;
        synchronized (cap.lock) done = cap.done;
        if (done) break;
        Thread.sleep(100.msecs);
    }
    bool done;
    synchronized (cap.lock)
    {
        done = cap.done;
        result.output = cast(string) cap.stored.idup;
        result.truncated = cap.truncated;
    }
    if (!done)
    {
        result.pipeHeld = true;
        dlog("proc: pid %d exited but a background process still holds its "
             ~ "output pipe; returning what was captured", osPid);
    }
    result.seconds = (MonoTime.currTime - began).total!"msecs" / 1000.0;
    if (progress !is null)
    {
        string tail;
        synchronized (cap.lock) tail = cap.tail;
        if (tail != lastTail) progress(tail, result.seconds);   // final output
    }
    dlog("proc: pid %d finished status %d in %.1f s, %d bytes%s%s%s", osPid,
         result.status, result.seconds, result.output.length,
         result.timedOut ? " (timed out)" : "",
         result.cancelled ? " (cancelled)" : "",
         result.pipeHeld ? " (pipe held)" : "");
    return result;
}
