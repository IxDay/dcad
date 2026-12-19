/**
 * Debug mode: `dcad-gui --debug` (or `DCAD_DEBUG=1`, or `mise run debug`).
 *
 * When on, the app
 *   - writes a timestamped log of what it is doing to a file (path printed at
 *     start, also mirrored to stderr);
 *   - tracks a few "state" values (open project, current file, phase such as
 *     "running plugin motion.d");
 *   - installs fatal-signal handlers (SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE,
 *     SIGTRAP) that append a crash report to the same file before the process
 *     dies: signal and fault address, the state values, a native backtrace
 *     and the last 64 KB of log lines;
 *   - logs failed assertions with their location.
 *
 * Everything is off (and costs one boolean test) without the flag. The crash
 * handler only uses write(2) on pre-opened descriptors and static buffers.
 */
module gui.debuglog;

import core.stdc.stdio : stderr, fputs, fflush;
import core.stdc.string : memcpy, strlen;
import core.time : MonoTime;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.path : buildPath;
import std.process : environment;

version (Posix)
{
    import core.sys.posix.fcntl : open, O_WRONLY, O_CREAT, O_APPEND;
    import core.sys.posix.unistd : write, _exit;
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

private __gshared bool g_on;
private __gshared int g_fd = -1;
private __gshared string g_path;
private __gshared MonoTime g_start;
private __gshared char[ringSize] g_ring;
private __gshared size_t g_ringPos;      // total bytes ever written
private __gshared Slot[stateSlots] g_state;
private __gshared Object g_lock;

/// True when debug mode is active.
bool debugEnabled() { return g_on; }

/// Path of the log file, or null when debug mode is off.
string debugLogPath() { return g_path; }

/**
 * Enable debug mode if `--debug` is in `args` or DCAD_DEBUG is set. Returns
 * `args` without the flag so positional parsing stays untouched.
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
    if (!want) return rest;

    g_lock = new Object;
    g_start = MonoTime.currTime;
    g_path = openLog();
    g_on = true;

    version (Posix) installCrashHandlers();
    installAssertHandler();

    dlog("dcad debug log started: %s", g_path);
    dlog("args: %s", args);
    dlog("cwd: %s", cwdOrEmpty());
    version (Posix)
        dlog("pid: %d", getpidSafe());
    stderr.fputsLine("debug mode: logging to " ~ g_path);
    // Self-test of the crash reporter: DCAD_DEBUG_SELFTEST=crash
    if (environment.get("DCAD_DEBUG_SELFTEST", "") == "crash")
    {
        debugState("phase", "selftest");
        int* p;
        *p = 1;
    }
    return rest;
}

/// Append one formatted line to the log.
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
// UI stall watchdog

private __gshared long g_beatMs;          // last heartbeat, ms since start
private __gshared bool g_watching;

/// Call once per UI frame. In debug mode a watchdog thread reports any gap
/// longer than 400 ms: how long, in which phase, and (macOS) a `sample` of the
/// process written next to the log so the blocking call is visible.
void debugHeartbeat()
{
    if (!g_on) return;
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
                string phase;
                synchronized (g_lock)
                    foreach (ref sl; g_state)
                        if (sl.keyLen && sl.key[0 .. sl.keyLen] == "phase")
                            phase = sl.val[0 .. sl.valLen].idup;
                dlog("UI STALL: no frame for %d ms (phase: %s, file: %s)", gap,
                     phase.length ? phase : "(none)", stateValue("file"));
                version (OSX)
                {
                    import std.process : spawnProcess, Config;
                    import std.conv : to;
                    import core.sys.posix.unistd : getpid;
                    try spawnProcess(["sample", getpid().to!string, "1",
                                      "-file", g_path ~ ".stall-" ~ (++count).to!string ~ ".txt"],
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
    import std.string : toStringz;
    fputs((s ~ "\n").toStringz, f);
    fflush(f);
}

private string cwdOrEmpty()
{
    import std.file : getcwd;
    try return getcwd(); catch (Exception) return "";
}

version (Posix)
{
    private int getpidSafe()
    {
        import core.sys.posix.unistd : getpid;
        return getpid();
    }
}

private string logDirectory()
{
    immutable override_ = environment.get("DCAD_DEBUG_LOG", "");
    if (override_.length) return null;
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
        immutable now = Clock.currTime;
        path = buildPath(dir, format("dcad-%04d%02d%02d-%02d%02d%02d.log",
            now.year, cast(int) now.month, now.day,
            now.hour, now.minute, now.second));
    }
    version (Posix)
    {
        import std.string : toStringz;
        g_fd = open(path.toStringz, O_WRONLY | O_CREAT | O_APPEND, 420 /*0644*/);
    }
    else
    {
        import std.stdio : File;
        // Windows: plain append through a shared File; no crash handler.
    }
    return path;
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
    else
    {
        import std.stdio : File;
        try { auto f = File(g_path, "ab"); f.write(s); } catch (Exception) {}
    }
}

private void emitLine(string text)
{
    immutable ms = (MonoTime.currTime - g_start).total!"msecs";
    immutable line = format("[%8d.%03d] %s\n", ms / 1000, ms % 1000, text);
    synchronized (g_lock)
    {
        rawWrite(line);
        foreach (c; line)
            g_ring[g_ringPos++ % ringSize] = c;
    }
    import std.stdio : stderr;
    try stderr.write("[debug] ", line); catch (Exception) {}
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
// Crash handling (POSIX)

version (Posix)
{
    extern (C) private nothrow @nogc
    {
        int backtrace(void** buffer, int size);
        void backtrace_symbols_fd(void** buffer, int size, int fd);
    }

    private void w(const(char)[] s) nothrow @nogc
    {
        size_t done;
        while (done < s.length)
        {
            immutable n = write(g_fd, s.ptr + done, s.length - done);
            if (n <= 0) break;
            done += n;
        }
    }

    private void wnum(long v) nothrow @nogc
    {
        char[24] buf;
        size_t i = buf.length;
        bool neg = v < 0;
        ulong u = neg ? -v : v;
        do { buf[--i] = cast(char)('0' + u % 10); u /= 10; } while (u);
        if (neg) buf[--i] = '-';
        w(buf[i .. $]);
    }

    private void whex(ulong v) nothrow @nogc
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
        w(buf[i .. $]);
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

    extern (C) private void crashHandler(int sig, siginfo_t* info, void*) nothrow @nogc
    {
        w("\n==================== CRASH ====================\n");
        w("signal: "); wnum(sig); w(" "); w(signalName(sig)); w("\n");
        w("fault address: "); whex(cast(ulong) info.si_addr); w("\n");
        w("\n-- state --\n");
        foreach (ref s; g_state)
            if (s.keyLen)
            {
                w(s.key[0 .. s.keyLen]); w(" = "); w(s.val[0 .. s.valLen]);
                w("\n");
            }
        w("\n-- native backtrace (mangled D names; demangle with ddemangle) --\n");
        void*[64] frames;
        immutable n = backtrace(frames.ptr, cast(int) frames.length);
        backtrace_symbols_fd(frames.ptr, n, g_fd);
        w("\n-- last log lines --\n");
        immutable total = g_ringPos;
        if (total <= ringSize)
            w(g_ring[0 .. total]);
        else
        {
            immutable start = total % ringSize;
            w(g_ring[start .. $]);
            w(g_ring[0 .. start]);
        }
        w("\n==================== END CRASH ====================\n");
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
