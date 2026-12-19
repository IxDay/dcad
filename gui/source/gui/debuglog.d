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
    private __gshared char*[4] g_helperArgv;
}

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
        installCrashHandlers();
    }
    installAssertHandler();
    recordEnvironment(args);

    // A crash report left by the previous run, printed demangled and then
    // marked as reported, so the user always sees what went wrong last time.
    if (rest.length < 2 || rest[1] != "--crash-report")
        reportPreviousCrashes();

    if (want)
    {
        dlog("dcad debug log started: %s", g_path);
        dlog("args: %s", args);
        dlog("cwd: %s", cwdOrEmpty());
        stderr.fputsLine("debug mode: logging to " ~ g_path);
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
        stderr.fputsLine(prettyReport(readText(args[2])));
    catch (Exception e)
        stderr.fputsLine("cannot read crash report " ~ args[2] ~ ": " ~ e.msg);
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
    if (!g_verbose) return;
    immutable nowMs = (MonoTime.currTime - g_start).total!"msecs";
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

private void fputsLine(typeof(stderr) f, string s)
{
    fputs((s ~ "\n").toStringz, f);
    fflush(f);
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
        g_helperArgv[3] = null;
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
            stderr.fputsLine("\n=== dcad crashed last time (" ~ report ~ ") ===");
            stderr.fputsLine(prettyReport(readText(report)));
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

    /// The whole report, written to `fd`.
    private void dumpReport(int fd, int sig, siginfo_t* info) nothrow @nogc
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
        w(fd, "\n\n-- state --\n");
        foreach (ref s; g_state)
            if (s.keyLen)
            {
                w(fd, s.key[0 .. s.keyLen]); w(fd, " = ");
                w(fd, s.val[0 .. s.valLen]); w(fd, "\n");
            }
        w(fd, "\n-- native backtrace --\n");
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

    extern (C) private void crashHandler(int sig, siginfo_t* info, void*) nothrow @nogc
    {
        int fd = open(g_crashPath.ptr, O_WRONLY | O_CREAT | O_APPEND, 420);
        immutable haveFile = fd >= 0;
        if (haveFile) dumpReport(fd, sig, info);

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
        if (!printed) dumpReport(2, sig, info);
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
