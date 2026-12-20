/**
 * Runs scripts off the UI thread.
 *
 * One long-lived worker thread owns every plugin operation: compiling with
 * ldc2 (or finding the cached image), dlopen, executing the plugin's build
 * code (OCCT booleans can take seconds) and unloading the previous plugin.
 * The GUI thread only submits jobs and polls for the finished result once a
 * frame, so clicking a file or pressing Play never freezes the window.
 *
 * A single worker keeps the plugin's runtime on one thread for its whole life.
 * While a job runs the ScriptHost is marked busy, so the GUI cannot call into a
 * plugin that is being replaced. A new submission supersedes a queued one: only
 * the newest request matters, and results of superseded jobs are dropped.
 */
module gui.script_job;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime;
import std.conv : to;

import gui.debuglog : debugSnapshot, debugState, dumpException;
import gui.script_host : RunResult, ScriptHost;

/// A finished job, handed to the GUI thread by `poll`.
struct JobDone
{
    ulong id;
    string file;        /// project-relative file the job ran
    string key;         /// source key (changes when any project source changes)
    RunResult result;
    double seconds;     /// wall time of the whole job
}

private struct Request
{
    ulong id;
    string source;
    string pluginBase;
    string file;
}

final class ScriptJobRunner
{
private:
    ScriptHost host;
    Thread worker;
    Mutex lock;
    Condition wake;

    bool hasPending;
    Request pending;
    bool running;
    bool quit;
    ulong lastSubmitted;
    bool hasDone;
    JobDone doneItem;

    string stageText;
    string runningFile;
    MonoTime startedAt;

public:
    this(ScriptHost host)
    {
        this.host = host;
        lock = new Mutex;
        wake = new Condition(lock);
        worker = new Thread(&workerMain);
        worker.isDaemon = true;
        worker.start();
    }

    /// Point the runner at a different host (project switch). Only valid
    /// while no job is queued or running.
    void setHost(ScriptHost h)
    {
        synchronized (lock)
            host = h;
    }

    /// Queue a run. Supersedes a job that has not started yet; a running job
    /// finishes first (its result is then dropped). Returns the job id.
    ulong submit(string source, string pluginBase, string file)
    {
        synchronized (lock)
        {
            ++lastSubmitted;
            pending = Request(lastSubmitted, source.idup, pluginBase.idup,
                              file.idup);
            hasPending = true;
            hasDone = false;           // an unread older result is stale now
            runningFile = file;
            if (!running)
            {
                startedAt = MonoTime.currTime;
                stageText = "Starting";
            }
            wake.notify();
            return lastSubmitted;
        }
    }

    /// True while a job is queued or running.
    bool busy()
    {
        synchronized (lock)
            return running || hasPending;
    }

    /// Seconds since the current job was submitted (0 when idle).
    double elapsed()
    {
        synchronized (lock)
            return (running || hasPending)
                ? (MonoTime.currTime - startedAt).total!"usecs" / 1e6 : 0.0;
    }

    string stage()
    {
        synchronized (lock)
            return stageText;
    }

    string file()
    {
        synchronized (lock)
            return runningFile;
    }

    /// GUI thread, once per frame: take the newest finished result.
    bool poll(ref JobDone done)
    {
        synchronized (lock)
        {
            if (!hasDone) return false;
            done = doneItem;
            hasDone = false;
            return true;
        }
    }

private:
    void workerMain()
    {
        Thread.getThis.name = "script-worker";
        while (true)
        {
            Request req;
            ScriptHost h;
            synchronized (lock)
            {
                while (!hasPending && !quit)
                    wake.wait();
                if (quit) return;
                req = pending;
                hasPending = false;
                running = true;
                runningFile = req.file;
                startedAt = MonoTime.currTime;
                stageText = "Compiling";
                h = host;
            }

            immutable began = MonoTime.currTime;
            h.setBusy(true);
            debugState("job", "#" ~ req.id.to!string ~ " " ~ req.file);
            debugSnapshot();
            // The plugin builds its geometry out of D objects that this
            // process's collector can otherwise free while the build is still
            // using them (another thread's allocations trigger a collection
            // that does not see the plugin's roots). No collections in this
            // process until the job is over; a build allocates little.
            import core.memory : GC;
            import std.process : environment;
            immutable gcOff = environment.get("DCAD_JOB_NO_GCDISABLE", "") != "1";
            if (gcOff) GC.disable();
            scope(exit) if (gcOff) GC.enable();
            RunResult result;
            string key;
            try
            {
                key = h.sourceCacheKey(req.source);
                auto prepared = h.prepare(req.source, req.pluginBase);
                synchronized (lock)
                    stageText = "Building geometry";
                result = h.runPrepared(prepared, req.source);
            }
            catch (Throwable e)
            {
                if (cast(Exception) e is null)
                    dumpException(e, "script worker, " ~ req.file, false);
                result = RunResult(null, "script host failed: " ~ e.msg.idup);
            }
            debugState("job", "");
            debugSnapshot();
            immutable seconds =
                (MonoTime.currTime - began).total!"usecs" / 1e6;

            synchronized (lock)
            {
                running = false;
                if (hasPending)
                {
                    // Superseded while running: drop this result and go on
                    // with the newest request (the host stays busy).
                    continue;
                }
                h.setBusy(false);
                doneItem = JobDone(req.id, req.file, key, result, seconds);
                hasDone = true;
            }
        }
    }
}
