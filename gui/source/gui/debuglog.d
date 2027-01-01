/**
 * Crash reporting always, debug logging on request.
 *
 * Always on (cheap): the app keeps the last 64 KB of its own log lines in
 * memory, a few "state" values (project, open file, phase such as "loading
 * plugin for motion.d", build and OS), and fatal-signal handlers (SIGSEGV,
 * SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP). When the process dies the handler
 *   - writes a crash report to `<log dir>/crash-<time>.txt`: signal, fault
 *     address, which thread, the state values, a native backtrace and the
 *     recent log lines;
 *   - starts a helper (`dcad-gui --crash-report <file>`) that prints the same
 *     report to the terminal with D symbols demangled, ready to paste.
 * The handler itself only uses write(2) on static buffers.
 *
 * `--debug` (or `DCAD_DEBUG=1`, `mise run app --debug`) additionally writes
 * every log line to `dcad-<time>.log`, mirrors it to stderr, and runs a UI
 * stall watchdog (see debugHeartbeat).
 */
module gui.debuglog;

import core.stdc.stdio : stderr, fputs, fflush;
import core.time : MonoTime;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, readText, rename, dirEntries, SpanMode;
import std.format : format;
import std.path : buildPath, baseName;
import std.process : environment;
import std.string : toStringz, splitLines, indexOf;

version (Posix)
{
    import core.sys.posix.fcntl : open, O_WRONLY, O_CREAT, O_APPEND;
    import core.sys.posix.unistd : write, _exit, fork, execv, getpid;
    import core.sys.posix.sys.wait : waitpid;
    import core.sys.posix.pthread : pthread_self, pthread_equal, pthread_t;
    import core.sys.posix.signal;
    import core.stdc.stdlib : malloc;
    import core.stdc.signal : raise;
}

private enum ringSize = 64 * 1024;
private enum stateSlots = 24;

private struct Slot
{
    char[32] key;
    char[512] val;
    size_t keyLen, valLen;
}

private __gshared bool g_on;            // ring + state + crash handler
private __gshared bool g_verbose;       // log file, stderr mirror, watchdog
private __gshared int g_fd = -1;        // verbose log file
private __gshared string g_path;
private __gshared MonoTime g_start;
private __gshared char[ringSize] g_ring;
private __gshared size_t g_ringPos;      // total bytes ever written
private __gshared Slot[stateSlots] g_state;
private __gshared Object g_lock;
private __gshared char[1024] g_crashPath;     // NUL-terminated
private __gshared char[1024] g_exePath;       // NUL-terminated
version (Posix)
{
    private __gshared pthread_t g_mainThread;
    private __gshared char*[5] g_helperArgv;
    private __gshared char[24] g_pidStr;
}
private __gshared char[2048] g_snap;       // periodic GC / thread snapshot
private __gshared size_t g_snapLen;
private __gshared long g_snapMs;

/// True when verbose debug logging is active.
bool debugEnabled() { return g_verbose; }

/// Path of the verbose log file, or null.
string debugLogPath() { return g_path; }

/**
 * Install crash reporting (always) and verbose logging (`--debug` /
 * DCAD_DEBUG). Returns `args` without the flag so positional parsing stays
 * untouched.
 */
string[] initDebug(string[] args)
{
    string[] rest;
    bool want = environment.get("DCAD_DEBUG", "").length != 0
             && environment.get("DCAD_DEBUG", "") != "0";
    foreach (i, a; args)
    {
        if (i > 0 && a == "--debug") want = true;
        else rest ~= a;
    }

    g_lock = new Object;
    g_start = MonoTime.currTime;
    g_verbose = want;
    if (want) g_path = openLog();
    g_on = true;

    prepareCrashFiles();
    version (Posix)
    {
        g_mainThread = pthread_self();
        // A write to a closed pipe or socket (the agent's HTTP connection, a
        // compiler's output, a terminal that went away) must fail with EPIPE
        // and be handled by the caller, not kill the whole program.
        signal(SIGPIPE, SIG_IGN);
        installCrashHandlers();
    }
    installAssertHandler();
    recordEnvironment(args);
    debugSnapshot();

    // A crash report left by the previous run, printed demangled and then
    // marked as reported, so the user always sees what went wrong last time.
    if (rest.length < 2 || rest[1] != "--crash-report")
        reportPreviousCrashes();

    if (want)
    {
        dlog("dcad debug log started: %s", g_path);
        dlog("args: %s", args);
        dlog("cwd: %s", cwdOrEmpty());
        fputsLine("debug mode: logging to " ~ g_path);
    }
    // Self-test of the crash reporter: DCAD_DEBUG_SELFTEST=crash
    if (environment.get("DCAD_DEBUG_SELFTEST", "") == "crash")
    {
        debugState("phase", "selftest");
        int* p;
        *p = 1;
    }
    return rest;
}

/// `dcad-gui --crash-report <file>`: print a crash report with demangled D
/// symbols and exit. Used by the crash handler's helper process. Returns true
/// when the arguments were such a request.
bool handleCrashReportArg(string[] args)
{
    if (args.length < 3 || args[1] != "--crash-report") return false;
    try
    {
        if (args.length >= 4 && environment.get("DCAD_CRASH_NO_SNAPSHOT", "") != "1")
            appendProcessSnapshot(args[2], args[3]);
        fputsLine(prettyReport(terminalPart(readText(args[2]))));
    }
    catch (Exception e)
        fputsLine("cannot read crash report " ~ args[2] ~ ": " ~ e.msg);
    return true;
}

/// Append one formatted line to the log (ring buffer; file + stderr in
/// verbose mode).
void dlog(Args...)(string fmt, Args args)
{
    if (!g_on) return;
    string text;
    try text = format(fmt, args);
    catch (Exception) text = fmt;
    emitLine(text);
}

/// Log a large block (a model prompt) in verbose mode only: it goes to the log
/// file and stderr but not to the crash report's small ring buffer.
void dlogBlock(string title, string text)
{
    if (!g_on || !g_verbose) return;
    immutable ms = (MonoTime.currTime - g_start).total!"msecs";
    immutable block = format("[%8d.%03d] %s\n%s\n[%8d.%03d] ---- end %s ----\n",
                             ms / 1000, ms % 1000, title, text,
                             ms / 1000, ms % 1000, title);
    synchronized (g_lock) rawWrite(block);
    import std.stdio : stderr;
    try stderr.write("[debug] ", block); catch (Exception) {}
}

/// Record a named value that is included in a crash report. Passing an
/// empty value clears the key.
void debugState(string key, string value)
{
    if (!g_on) return;
    synchronized (g_lock)
    {
        Slot* slot;
        foreach (ref s; g_state)
            if (s.keyLen && s.key[0 .. s.keyLen] == key) { slot = &s; break; }
        if (slot is null)
        {
            if (value.length == 0) return;
            foreach (ref s; g_state)
                if (s.keyLen == 0) { slot = &s; break; }
            if (slot is null) return;
            immutable kn = key.length < slot.key.length
                ? key.length : slot.key.length;
            slot.key[0 .. kn] = key[0 .. kn];
            slot.keyLen = kn;
        }
        if (value.length == 0) { slot.keyLen = 0; slot.valLen = 0; return; }
        immutable vn = value.length < slot.val.length
            ? value.length : slot.val.length;
        slot.val[0 .. vn] = value[0 .. vn];
        slot.valLen = vn;
    }
}

// ---------------------------------------------------------------------------
// UI stall watchdog (verbose mode)

private __gshared long g_beatMs;          // last heartbeat, ms since start
private __gshared bool g_watching;

/// Call once per UI frame. In verbose mode a watchdog thread reports any gap
/// longer than 400 ms: how long, in which phase, and (macOS) a `sample` of the
/// process written next to the log so the blocking call is visible.
void debugHeartbeat()
{
    if (!g_on) return;
    immutable nowMs = (MonoTime.currTime - g_start).total!"msecs";
    if (nowMs - g_snapMs > 1000)
    {
        g_snapMs = nowMs;
        debugSnapshot();
    }
    if (!g_verbose) return;
    if (g_watching && g_beatMs > 0 && nowMs - g_beatMs > 400)
        dlog("UI resumed after a %d ms freeze", nowMs - g_beatMs);
    g_beatMs = nowMs;
    if (g_watching) return;
    g_watching = true;
    import core.thread : Thread;
    import core.time : msecs;
    auto t = new Thread({
        long reported = -1;
        int count;
        while (true)
        {
            Thread.sleep(100.msecs);
            immutable now = (MonoTime.currTime - g_start).total!"msecs";
            immutable gap = now - g_beatMs;
            if (gap > 400 && reported != g_beatMs)
            {
                reported = g_beatMs;
                immutable phase = stateValue("phase");
                dlog("UI STALL: no frame for %d ms (phase: %s, file: %s)", gap,
                     phase.length ? phase : "(none)", stateValue("file"));
                version (OSX)
                {
                    import std.process : spawnProcess, Config;
                    try spawnProcess(["sample", getpid().to!string, "1",
                                      "-file", g_path ~ ".stall-" ~
                                      (++count).to!string ~ ".txt"],
                                     null, Config.none);
                    catch (Exception) {}
                }
            }
        }
    });
    t.isDaemon = true;
    t.start();
}

/// Refresh the numbers a crash report prints about the managed heap and the
/// threads. The crash handler cannot ask the collector (it may hold its lock),
/// so it prints the last values stored here: once a second and at every job
/// start and end.
void debugSnapshot()
{
    if (!g_on) return;
    try
    {
        import core.memory : GC;
        import core.thread : Thread;
        import std.array : join;
        auto st = GC.stats();
        auto pr = GC.profileStats();
        string[] names;
        foreach (t; Thread.getAll())
            names ~= t.name.length ? t.name : "(unnamed)";
        immutable text = format(
            "gc used=%d KB free=%d KB collections=%d pause total=%s max=%s\n"
            ~ "gc at %d ms since start\nD threads (%d): %s\n",
            st.usedSize / 1024, st.freeSize / 1024, pr.numCollections,
            pr.totalPauseTime, pr.maxPauseTime,
            (MonoTime.currTime - g_start).total!"msecs",
            names.length, names.join(", "));
        immutable n = text.length < g_snap.length ? text.length : g_snap.length;
        g_snap[0 .. n] = text[0 .. n];
        g_snapLen = n;
    }
    catch (Throwable) {}
}

private string stateValue(string key)
{
    synchronized (g_lock)
        foreach (ref sl; g_state)
            if (sl.keyLen && sl.key[0 .. sl.keyLen] == key)
                return sl.val[0 .. sl.valLen].idup;
    return "";
}

/// Mark the start of a phase that may crash (e.g. running a plugin). Logs it
/// and stores it as state "phase"; `debugPhaseEnd` clears it.
void debugPhase(string what)
{
    if (!g_on) return;
    debugState("phase", what);
    dlog("phase: %s", what);
}

void debugPhaseEnd()
{
    if (!g_on) return;
    debugState("phase", "");
}

// ---------------------------------------------------------------------------

private void fputsLine(string s)
{
    fputs((s ~ "\n").toStringz, stderr);
    fflush(stderr);
}

private string cwdOrEmpty()
{
    import std.file : getcwd;
    try return getcwd(); catch (Exception) return "";
}

private string logDirectory()
{
    immutable home = environment.get("HOME", "");
    version (OSX)
        return home.length ? buildPath(home, "Library", "Logs", "dcad") : ".";
    else version (Windows)
        return buildPath(environment.get("LOCALAPPDATA", "."), "dcad", "logs");
    else
    {
        immutable state = environment.get("XDG_STATE_HOME", "");
        if (state.length) return buildPath(state, "dcad", "logs");
        return home.length ? buildPath(home, ".local", "state", "dcad", "logs")
                           : ".";
    }
}

private string openLog()
{
    string path = environment.get("DCAD_DEBUG_LOG", "");
    if (path.length == 0)
    {
        immutable dir = logDirectory();
        try mkdirRecurse(dir); catch (Exception) {}
        path = buildPath(dir, "dcad-" ~ timestamp() ~ ".log");
    }
    version (Posix)
        g_fd = open(path.toStringz, O_WRONLY | O_CREAT | O_APPEND, 420 /*0644*/);
    return path;
}

private string timestamp()
{
    immutable now = Clock.currTime;
    return format("%04d%02d%02d-%02d%02d%02d", now.year, cast(int) now.month,
                  now.day, now.hour, now.minute, now.second);
}

/// Pre-compute the crash report path and the helper's argv (the signal
/// handler cannot allocate).
private void prepareCrashFiles()
{
    immutable dir = logDirectory();
    try mkdirRecurse(dir); catch (Exception) {}
    immutable crash = buildPath(dir, "crash-" ~ timestamp() ~ ".txt");
    immutable n = crash.length < g_crashPath.length - 1
        ? crash.length : g_crashPath.length - 1;
    g_crashPath[0 .. n] = crash[0 .. n];
    g_crashPath[n] = 0;
    try
    {
        import std.file : thisExePath;
        immutable exe = thisExePath();
        immutable m = exe.length < g_exePath.length - 1
            ? exe.length : g_exePath.length - 1;
        g_exePath[0 .. m] = exe[0 .. m];
        g_exePath[m] = 0;
    }
    catch (Exception) {}
    version (Posix)
    {
        static immutable char[] flag = "--crash-report\0";
        g_helperArgv[0] = g_exePath.ptr;
        g_helperArgv[1] = cast(char*) flag.ptr;
        g_helperArgv[2] = g_crashPath.ptr;
        immutable ps = getpid().to!string;
        g_pidStr[0 .. ps.length] = ps[];
        g_pidStr[ps.length] = 0;
        g_helperArgv[3] = g_pidStr.ptr;
        g_helperArgv[4] = null;
    }
}

/// Facts that make a pasted report self-explanatory.
private void recordEnvironment(string[] args)
{
    debugState("build", "ldc " ~ __VERSION__.to!string ~ ", " ~ __TIMESTAMP__);
    debugState("args", args.length > 1 ? to!string(args[1 .. $]) : "(none)");
    debugState("cwd", cwdOrEmpty());
    version (Posix)
    {
        import core.sys.posix.sys.utsname : utsname, uname;
        import std.string : fromStringz;
        utsname u;
        if (uname(&u) == 0)
            debugState("os", fromStringz(u.sysname.ptr).idup ~ " "
                       ~ fromStringz(u.release.ptr).idup ~ " "
                       ~ fromStringz(u.machine.ptr).idup);
        debugState("pid", getpid().to!string);
    }
}

private void rawWrite(const(char)[] s)
{
    version (Posix)
    {
        if (g_fd >= 0)
        {
            size_t done;
            while (done < s.length)
            {
                immutable n = write(g_fd, s.ptr + done, s.length - done);
                if (n <= 0) break;
                done += n;
            }
        }
    }
}

private void emitLine(string text)
{
    immutable ms = (MonoTime.currTime - g_start).total!"msecs";
    immutable line = format("[%8d.%03d] %s\n", ms / 1000, ms % 1000, text);
    synchronized (g_lock)
    {
        if (g_verbose) rawWrite(line);
        foreach (c; line)
            g_ring[g_ringPos++ % ringSize] = c;
    }
    if (g_verbose)
    {
        import std.stdio : stderr;
        try stderr.write("[debug] ", line); catch (Exception) {}
    }
}

private void installAssertHandler()
{
    import core.exception : assertHandler, AssertError;
    assertHandler = (string file, size_t line, string msg) nothrow
    {
        try dlog("ASSERT FAILED %s(%d): %s", file, line, msg);
        catch (Throwable) {}
        throw new AssertError(msg, file, line);
    };
}

// ---------------------------------------------------------------------------
// Reading reports back (normal context: allocation is fine)

/// Demangle D symbols in a crash report and tidy the backtrace for pasting.
string prettyReport(string text)
{
    import core.demangle : demangle;
    import std.array : join;
    string[] lines;
    foreach (line; text.splitLines)
    {
        immutable at = line.indexOf(" _D");
        if (at >= 0)
        {
            size_t end = at + 1;
            while (end < line.length && line[end] != ' ') ++end;
            line = line[0 .. at + 1] ~ demangle(line[at + 1 .. end]).idup
                 ~ line[end .. $];
        }
        lines ~= line;
    }
    return lines.join("\n");
}


private enum snapshotMarker = "-- process snapshot";

/// What goes to the terminal: the report without the (long) snapshot.
private string terminalPart(string text)
{
    immutable at = text.indexOf(snapshotMarker);
    if (at < 0) return text;
    return text[0 .. at] ~ "(every thread's stack, the memory map and more are "
        ~ "in the report file after the line \"" ~ snapshotMarker ~ "\")\n";
}

/// Run `args`, capturing stdout+stderr, killed after `seconds`.
private string runCapture(string[] args, int seconds, string tmp)
{
    import std.process : spawnProcess, tryWait, kill, Config;
    import std.stdio : File;
    import core.thread : Thread;
    import core.time : msecs;
    import std.file : remove;
    try
    {
        {
            auto f = File(tmp, "wb");
            auto pid = spawnProcess(args, File("/dev/null"), f, f, null, Config.none);
            foreach (i; 0 .. seconds * 10)
            {
                if (tryWait(pid).terminated) break;
                Thread.sleep(100.msecs);
                if (i == seconds * 10 - 1) kill(pid);
            }
        }
        auto t = readText(tmp);
        remove(tmp);
        return t;
    }
    catch (Exception e)
        return "(" ~ args[0] ~ " failed: " ~ e.msg ~ ")\n";
}

private string firstLines(string text, size_t n)
{
    import std.array : join;
    auto lines = text.splitLines;
    return (lines.length > n ? lines[0 .. n] ~ "... (cut)" : lines).join("\n") ~ "\n";
}

/// Helper process, parent still alive in its crash handler: take everything
/// an outside observer can see (all thread stacks, memory map, task state) and
/// append it to the report. Like a core dump summary, minus the gigabytes.
private void appendProcessSnapshot(string report, string pidText)
{
    import std.file : append;
    import std.string : strip;
    version (Posix)
    {
        import core.sys.posix.signal : kill;
        immutable pid = pidText.strip.to!int;
        if (kill(pid, 0) != 0) return;
        string o = "\n" ~ snapshotMarker ~ " of pid " ~ pidText ~ " --\n";
        immutable tmp = report ~ ".snap";
        version (OSX)
        {
            o ~= "\n-- all thread stacks (sample) --\n";
            immutable sampled = runCapture(["sample", pidText, "1", "-mayDie"], 20, tmp);
            o ~= firstLines(sampled, 600);
            o ~= "\n-- memory regions (vmmap -summary) --\n";
            o ~= firstLines(runCapture(["vmmap", "-summary", pidText], 15, tmp), 80);
            o ~= "\n-- open files (lsof) --\n";
            o ~= firstLines(runCapture(["lsof", "-p", pidText], 10, tmp), 60);
        }
        else
        {
            foreach (name; ["status", "limits", "smaps_rollup"])
            {
                o ~= "\n-- /proc/" ~ pidText ~ "/" ~ name ~ " --\n";
                try o ~= readText("/proc/" ~ pidText ~ "/" ~ name);
                catch (Exception) o ~= "(unavailable)\n";
            }
            o ~= "\n-- threads (/proc/<pid>/task/*/comm) --\n";
            try
                foreach (e; dirEntries("/proc/" ~ pidText ~ "/task", SpanMode.shallow))
                    o ~= e.name.baseName ~ " "
                       ~ readText(buildPath(e.name, "comm"));
            catch (Exception) {}
            o ~= "\n-- memory map (/proc/<pid>/maps) --\n";
            try o ~= firstLines(readText("/proc/" ~ pidText ~ "/maps"), 400);
            catch (Exception) o ~= "(unavailable)\n";
            o ~= "\n-- all thread stacks (gdb, if installed) --\n";
            o ~= firstLines(runCapture(["gdb", "-p", pidText, "-batch", "-ex",
                "thread apply all bt full"], 30, tmp), 800);
        }
        append(report, o);
    }
}

/// Write a report for an exception that reaches a thread's top level (an
/// `Error` such as a range violation or a failed assert, or anything that
/// would end the program). `fatal` reports are named `crash-*` so the next
/// launch prints them; others are `error-*`. Returns the file written.
string dumpException(Throwable t, string where, bool fatal)
{
    if (!g_on) return null;
    try
    {
        import core.thread : Thread;
        debugSnapshot();
        string o = "\n==================== DCAD " ~ (fatal ? "CRASH" : "ERROR")
            ~ " ====================\n";
        o ~= "uncaught " ~ typeid(t).name ~ " in " ~ where ~ "\n";
        o ~= "thread: " ~ (Thread.getThis.name.length
                           ? Thread.getThis.name : "(unnamed)") ~ "\n\n";
        o ~= "-- exception (with D stack trace) --\n" ~ t.toString() ~ "\n";
        o ~= "\n-- state --\n";
        synchronized (g_lock)
            foreach (ref sl; g_state)
                if (sl.keyLen)
                    o ~= sl.key[0 .. sl.keyLen].idup ~ " = "
                       ~ sl.val[0 .. sl.valLen].idup ~ "\n";
        o ~= "\n-- heap and threads (last snapshot) --\n"
           ~ g_snap[0 .. g_snapLen].idup;
        o ~= "\n-- last log lines --\n";
        synchronized (g_lock)
        {
            immutable total = g_ringPos;
            if (total <= ringSize) o ~= g_ring[0 .. total].idup;
            else
            {
                immutable start = total % ringSize;
                o ~= g_ring[start .. $].idup ~ g_ring[0 .. start].idup;
            }
        }
        o ~= "\n==================== END ====================\n";
        immutable dir = logDirectory();
        mkdirRecurse(dir);
        immutable path = buildPath(dir, (fatal ? "crash-" : "error-")
                                   ~ timestamp() ~ "-exception.txt");
        import std.file : write;
        write(path, o);
        fputsLine(prettyReport(o) ~ "\n(report saved to " ~ path ~ ")");
        return path;
    }
    catch (Throwable) { return null; }
}

private void reportPreviousCrashes()
{
    try
    {
        immutable dir = logDirectory();
        if (!exists(dir)) return;
        string[] reports;
        foreach (e; dirEntries(dir, "crash-*.txt", SpanMode.shallow))
            if (e.name.baseName.indexOf(".reported") < 0)
                reports ~= e.name;
        foreach (report; reports)
        {
            fputsLine("\n=== dcad crashed last time (" ~ report ~ ") ===");
            fputsLine(prettyReport(terminalPart(readText(report))));
            rename(report, report[0 .. $ - 4] ~ ".reported.txt");
        }
    }
    catch (Exception) {}
}

private size_t cStringLength(const(char)[] buf) nothrow @nogc
{
    size_t n;
    while (n < buf.length && buf[n] != 0) ++n;
    return n;
}

// ---------------------------------------------------------------------------
// Crash handling (POSIX)

version (Posix)
{
    extern (C) private nothrow @nogc
    {
        int backtrace(void** buffer, int size);
        void backtrace_symbols_fd(void** buffer, int size, int fd);
        int pthread_getname_np(pthread_t, char*, size_t);
    }

    private void w(int fd, const(char)[] s) nothrow @nogc
    {
        size_t done;
        while (done < s.length)
        {
            immutable n = write(fd, s.ptr + done, s.length - done);
            if (n <= 0) break;
            done += n;
        }
    }

    private void wnum(int fd, long v) nothrow @nogc
    {
        char[24] buf;
        size_t i = buf.length;
        bool neg = v < 0;
        ulong u = neg ? -v : v;
        do { buf[--i] = cast(char)('0' + u % 10); u /= 10; } while (u);
        if (neg) buf[--i] = '-';
        w(fd, buf[i .. $]);
    }

    private void whex(int fd, ulong v) nothrow @nogc
    {
        char[18] buf;
        size_t i = buf.length;
        do
        {
            immutable d = v & 15;
            buf[--i] = cast(char)(d < 10 ? '0' + d : 'a' + d - 10);
            v >>= 4;
        } while (v);
        buf[--i] = 'x'; buf[--i] = '0';
        w(fd, buf[i .. $]);
    }

    private const(char)[] signalName(int sig) nothrow @nogc
    {
        switch (sig)
        {
            case SIGSEGV: return "SIGSEGV (invalid memory access)";
            case SIGBUS:  return "SIGBUS (bus error)";
            case SIGABRT: return "SIGABRT (abort / failed runtime check)";
            case SIGILL:  return "SIGILL (illegal instruction / trap)";
            case SIGFPE:  return "SIGFPE (arithmetic error)";
            case SIGTRAP: return "SIGTRAP (trap)";
            default: return "signal";
        }
    }


    version (OSX)
    {
        extern (C) private nothrow @nogc
        {
            uint _dyld_image_count();
            const(char)* _dyld_get_image_name(uint);
            ptrdiff_t _dyld_get_image_vmaddr_slide(uint);
        }
    }

    private bool cStartsWith(const(char)* s, string prefix) nothrow @nogc
    {
        foreach (i, c; prefix)
            if (s[i] != c) return false;
        return true;
    }

    /// When the faulting address is made of printable bytes, the crash is
    /// almost always text written over a pointer: show the text.
    private void faultAddressText(int fd, ulong addr) nothrow @nogc
    {
        if (addr == 0) return;
        char[8] t;
        size_t printable;
        foreach (i; 0 .. 8)
        {
            immutable b = cast(ubyte)(addr >> (8 * i));
            t[i] = b >= 0x20 && b < 0x7f ? cast(char) b : '.';
            if (b >= 0x20 && b < 0x7f) ++printable;
        }
        if (printable < 6) return;
        w(fd, "\nfault address as text (bytes, low first): \"");
        w(fd, t[]);
        w(fd, "\"  <- text was written over a pointer: memory corruption");
    }

    private void resourceUsage(int fd) nothrow @nogc
    {
        import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
        rusage ru;
        if (getrusage(RUSAGE_SELF, &ru) != 0) return;
        w(fd, "cpu user: "); wnum(fd, ru.ru_utime.tv_sec);
        w(fd, " s, system: "); wnum(fd, ru.ru_stime.tv_sec); w(fd, " s\n");
    }

    private void regLine(int fd, const(char)[] name, ulong v) nothrow @nogc
    {
        w(fd, name); w(fd, " = "); whex(fd, v); w(fd, "\n");
    }

    /// Registers from the signal context (macOS arm64 and x86-64). Returns
    /// false on other platforms.
    private bool dumpRegisters(int fd, void* ctx, out ulong pc, out ulong sp,
                               out ulong fp) nothrow @nogc
    {
        version (OSX)
        {
            if (ctx is null) return false;
            // ucontext: mcontext pointer at offset 48 on Darwin.
            auto mc = *cast(ubyte**)(cast(ubyte*) ctx + 48);
            if (mc is null) return false;
            version (AArch64)
            {
                auto es = cast(ulong*) mc;
                regLine(fd, "far", es[0]);
                regLine(fd, "esr", cast(uint) es[1]);
                auto r = cast(ulong*)(mc + 16);
                static immutable string[29] xn = [
                    "x0","x1","x2","x3","x4","x5","x6","x7","x8","x9","x10",
                    "x11","x12","x13","x14","x15","x16","x17","x18","x19",
                    "x20","x21","x22","x23","x24","x25","x26","x27","x28"];
                foreach (i; 0 .. 29) regLine(fd, xn[i], r[i]);
                regLine(fd, "fp", r[29]); regLine(fd, "lr", r[30]);
                regLine(fd, "sp", r[31]); regLine(fd, "pc", r[32]);
                fp = r[29]; sp = r[31]; pc = r[32];
                return true;
            }
            else version (X86_64)
            {
                auto r = cast(ulong*)(mc + 16);
                static immutable string[21] xn = [
                    "rax","rbx","rcx","rdx","rdi","rsi","rbp","rsp","r8","r9",
                    "r10","r11","r12","r13","r14","r15","rip","rflags","cs",
                    "fs","gs"];
                foreach (i; 0 .. 21) regLine(fd, xn[i], r[i]);
                fp = r[6]; sp = r[7]; pc = r[16];
                return true;
            }
            else return false;
        }
        else return false;
    }

    /// Walk the frame-pointer chain starting at the fault, so the report shows
    /// the faulting code and its callers instead of the handler's own frames.
    private void faultBacktrace(int fd, ulong pc, ulong sp, ulong fp) nothrow @nogc
    {
        void*[48] fr;
        int n;
        fr[n++] = cast(void*) pc;
        ulong f = fp;
        while (n < fr.length && f >= sp && f < sp + 0x1000000 && (f & 7) == 0)
        {
            auto p = cast(ulong*) f;
            immutable ret = p[1];
            if (ret == 0) break;
            fr[n++] = cast(void*) ret;
            immutable next = p[0];
            if (next <= f) break;
            f = next;
        }
        backtrace_symbols_fd(fr.ptr, n, fd);
    }

    private void dumpStackWords(int fd, ulong sp) nothrow @nogc
    {
        if (sp == 0 || (sp & 7) != 0) return;
        auto p = cast(ulong*) sp;
        foreach (i; 0 .. 32)
        {
            w(fd, "+"); wnum(fd, i * 8); w(fd, ": "); whex(fd, p[i]); w(fd, "  ");
            char[8] t;
            foreach (j; 0 .. 8)
            {
                immutable b = cast(ubyte)(p[i] >> (8 * j));
                t[j] = b >= 0x20 && b < 0x7f ? cast(char) b : '.';
            }
            w(fd, t[]); w(fd, "\n");
        }
    }

    private void dumpImages(int fd) nothrow @nogc
    {
        version (OSX)
        {
            foreach (i; 0 .. _dyld_image_count())
            {
                auto name = _dyld_get_image_name(i);
                if (name is null || cStartsWith(name, "/usr/lib/")
                    || cStartsWith(name, "/System/")) continue;
                size_t len;
                while (name[len]) ++len;
                w(fd, name[0 .. len]); w(fd, "  slide ");
                whex(fd, cast(ulong) _dyld_get_image_vmaddr_slide(i));
                w(fd, "\n");
            }
        }
        else w(fd, "(see the process snapshot: /proc/<pid>/maps)\n");
    }

    /// The whole report, written to `fd`.
    private void dumpReport(int fd, int sig, siginfo_t* info,
                            void* ctx = null) nothrow @nogc
    {
        w(fd, "\n==================== DCAD CRASH ====================\n");
        w(fd, "signal: "); wnum(fd, sig); w(fd, " "); w(fd, signalName(sig));
        w(fd, "\nfault address: "); whex(fd, cast(ulong) info.si_addr);
        w(fd, "\nthread: ");
        if (pthread_equal(pthread_self(), g_mainThread))
            w(fd, "main (UI) thread");
        else
        {
            char[64] name = 0;
            pthread_getname_np(pthread_self(), name.ptr, name.length);
            immutable n = cStringLength(name);
            w(fd, "worker thread ");
            w(fd, n ? name[0 .. n] : "(unnamed)");
        }
        faultAddressText(fd, cast(ulong) info.si_addr);
        w(fd, "\n\n-- state --\n");
        foreach (ref s; g_state)
            if (s.keyLen)
            {
                w(fd, s.key[0 .. s.keyLen]); w(fd, " = ");
                w(fd, s.val[0 .. s.valLen]); w(fd, "\n");
            }
        w(fd, "\n-- heap and threads (last snapshot) --\n");
        w(fd, g_snap[0 .. g_snapLen]);
        resourceUsage(fd);
        w(fd, "\n-- registers --\n");
        ulong pc, sp, fp;
        immutable haveRegs = dumpRegisters(fd, ctx, pc, sp, fp);
        if (haveRegs)
        {
            w(fd, "\n-- backtrace of the faulting thread (from the fault) --\n");
            faultBacktrace(fd, pc, sp, fp);
            w(fd, "\n-- stack words at sp --\n");
            dumpStackWords(fd, sp);
        }
        w(fd, "\n-- loaded images (non-system, with load slide) --\n");
        dumpImages(fd);
        w(fd, "\n-- native backtrace (from the handler) --\n");
        void*[64] frames;
        immutable n = backtrace(frames.ptr, cast(int) frames.length);
        backtrace_symbols_fd(frames.ptr, n, fd);
        w(fd, "\n-- last log lines --\n");
        immutable total = g_ringPos;
        if (total <= ringSize)
            w(fd, g_ring[0 .. total]);
        else
        {
            immutable start = total % ringSize;
            w(fd, g_ring[start .. $]);
            w(fd, g_ring[0 .. start]);
        }
        w(fd, "\n==================== END CRASH ====================\n");
    }

    extern (C) private void crashHandler(int sig, siginfo_t* info, void* ctx) nothrow @nogc
    {
        int fd = open(g_crashPath.ptr, O_WRONLY | O_CREAT | O_APPEND, 420);
        immutable haveFile = fd >= 0;
        if (haveFile) dumpReport(fd, sig, info, ctx);

        // Print it to the terminal, demangled, through a helper process.
        // If that cannot start, fall back to the raw report on stderr.
        bool printed;
        if (haveFile && g_exePath[0] != 0)
        {
            immutable pid = fork();
            if (pid == 0)
            {
                execv(g_exePath.ptr, g_helperArgv.ptr);
                _exit(127);
            }
            if (pid > 0)
            {
                int status;
                waitpid(pid, &status, 0);
                printed = status == 0;
            }
        }
        if (!printed) dumpReport(2, sig, info, ctx);
        if (haveFile)
        {
            w(2, "(report saved to ");
            w(2, g_crashPath[0 .. cStringLength(g_crashPath)]);
            w(2, ")\n");
        }
        // SA_RESETHAND restored the default action; re-raise so the OS still
        // produces its own crash report and the exit status is the signal.
        raise(sig);
    }

    private void installCrashHandlers()
    {
        // Own stack so a stack overflow can still be reported.
        enum altSize = 128 * 1024;
        stack_t ss;
        ss.ss_sp = malloc(altSize);
        ss.ss_size = altSize;
        ss.ss_flags = 0;
        sigaltstack(&ss, null);

        sigaction_t sa;
        sa.sa_sigaction = &crashHandler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND;
        foreach (sig; [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP])
            sigaction(sig, &sa, null);
    }
}
