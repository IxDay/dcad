/**
 * Git status of the project tree, for the Explorer's file colours.
 *
 * `git status --porcelain=v1 -z --untracked-files=all --ignored` is parsed
 * into per-file states plus per-folder roll-ups (a folder takes the strongest
 * state of its contents, like VS Code). Paths are made relative to the
 * project root even when the project is a subfolder of a larger repository.
 * The query runs on a worker thread so a slow repository never stalls the UI.
 */
module gui.git_status;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.algorithm.searching : canFind, startsWith;
import std.process : execute, Config;
import std.string : strip, split;

/// Ordered by how strongly a folder should show it.
enum GitState
{
    clean,
    ignored,
    untracked,
    added,
    modified,
    deleted,
    conflicted,
}

struct GitStatusMap
{
    bool isRepo;
    GitState[string] files;      /// project-relative file path -> state
    GitState[string] dirs;       /// project-relative folder -> strongest child
    string[] ignoredDirs;        /// whole folders git ignores

    /// State of a project-relative path (`isDir` for folders).
    GitState stateOf(string rel, bool isDir) const
    {
        if (!isRepo) return GitState.clean;
        if (isDir)
        {
            if (auto d = rel in dirs) return *d;
        }
        else if (auto f = rel in files)
            return *f;
        foreach (ignored; ignoredDirs)
            if (rel == ignored || rel.startsWith(ignored ~ "/"))
                return GitState.ignored;
        return GitState.clean;
    }
}

private GitState classify(char x, char y)
{
    if (x == '!' && y == '!') return GitState.ignored;
    if (x == '?' && y == '?') return GitState.untracked;
    if (x == 'U' || y == 'U' || (x == 'A' && y == 'A') || (x == 'D' && y == 'D'))
        return GitState.conflicted;
    if (x == 'D' || y == 'D') return GitState.deleted;
    if (x == 'A' || x == 'R' || x == 'C') return y == 'M' ? GitState.modified
                                                           : GitState.added;
    if (x == 'M' || y == 'M' || x == 'T' || y == 'T') return GitState.modified;
    return GitState.clean;
}

/**
 * Parse `git status --porcelain=v1 -z` output. `prefix` is the project's path
 * inside the repository ("" or "sub/dir/"): entries outside it are dropped and
 * the rest are made relative to it.
 */
GitStatusMap parseGitStatus(string output, string prefix = "")
{
    GitStatusMap map;
    map.isRepo = true;
    auto items = output.split('\0');
    for (size_t i = 0; i < items.length; ++i)
    {
        auto e = items[i];
        if (e.length < 4) continue;
        immutable x = e[0];
        immutable y = e[1];
        string path = e[3 .. $];
        if (x == 'R' || x == 'C') ++i;           // the original name follows
        if (prefix.length)
        {
            if (!path.startsWith(prefix)) continue;
            path = path[prefix.length .. $];
        }
        immutable state = classify(x, y);
        if (state == GitState.clean || !path.length) continue;
        immutable isDirEntry = path[$ - 1] == '/';
        if (isDirEntry) path = path[0 .. $ - 1];
        if (state == GitState.ignored)
        {
            if (isDirEntry) map.ignoredDirs ~= path;
            else map.files[path] = state;
            continue;
        }
        map.files[path] = state;
        // Roll the state up through every parent folder.
        string dir = path;
        while (true)
        {
            immutable slash = lastSlash(dir);
            if (slash < 0) break;
            dir = dir[0 .. slash];
            auto have = dir in map.dirs;
            if (have is null || *have < state) map.dirs[dir] = state;
        }
    }
    return map;
}

private ptrdiff_t lastSlash(string s)
{
    foreach_reverse (i, c; s)
        if (c == '/') return cast(ptrdiff_t) i;
    return -1;
}

/// Run git in `root`. Not a repository, or git missing: `isRepo` is false.
GitStatusMap queryGitStatus(string root)
{
    try
    {
        auto top = execute(["git", "rev-parse", "--show-prefix"], null,
                           Config.none, size_t.max, root);
        if (top.status != 0) return GitStatusMap.init;
        auto status = execute(["git", "status", "--porcelain=v1", "-z",
                               "--untracked-files=all", "--ignored", "--", "."],
                              null, Config.none, size_t.max, root);
        if (status.status != 0) return GitStatusMap.init;
        return parseGitStatus(status.output, strip(top.output));
    }
    catch (Exception)
        return GitStatusMap.init;
}

/// Background refresher: `request` starts a query when none is running and
/// `current` returns the newest finished result (never blocks on git).
final class GitStatusWatcher
{
    private Mutex lock;
    private GitStatusMap latest;
    private bool running;
    private string latestRoot;

    this() { lock = new Mutex; }

    void request(string root)
    {
        synchronized (lock)
        {
            if (running) return;
            running = true;
        }
        auto worker = new Thread({
            auto result = queryGitStatus(root);
            synchronized (lock)
            {
                latest = result;
                latestRoot = root;
                running = false;
            }
        });
        worker.isDaemon = true;
        worker.start();
    }

    GitStatusMap current(string root)
    {
        synchronized (lock)
            return latestRoot == root ? latest : GitStatusMap.init;
    }
}

unittest
{
    // Project lives in "cad/" inside the repository.
    immutable out_ = " M cad/a.d\0?? cad/new/b.d\0A  cad/c.d\0"
                   ~ "!! cad/out/\0 D cad/gone.d\0UU cad/clash.d\0"
                   ~ " M other/x.d\0R  cad/r2.d\0cad/r1.d\0";
    auto m = parseGitStatus(out_, "cad/");
    assert(m.isRepo);
    assert(m.stateOf("a.d", false) == GitState.modified);
    assert(m.stateOf("new/b.d", false) == GitState.untracked);
    assert(m.stateOf("new", true) == GitState.untracked);
    assert(m.stateOf("c.d", false) == GitState.added);
    assert(m.stateOf("gone.d", false) == GitState.deleted);
    assert(m.stateOf("clash.d", false) == GitState.conflicted);
    assert(m.stateOf("r2.d", false) == GitState.added);
    assert(m.stateOf("out", true) == GitState.ignored);
    assert(m.stateOf("out/deep/file.d", false) == GitState.ignored);
    assert(m.stateOf("x.d", false) == GitState.clean);       // outside project
    assert(m.stateOf("untouched.d", false) == GitState.clean);
    // Folder roll-up takes the strongest child.
    auto n = parseGitStatus(" M d/a.d\0?? d/b.d\0 D d/e/c.d\0");
    assert(n.stateOf("d", true) == GitState.deleted);
    assert(n.stateOf("d/e", true) == GitState.deleted);
    assert(!GitStatusMap.init.isRepo);
}
