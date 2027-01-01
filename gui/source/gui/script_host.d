/**
 * Script execution via hot-loaded D shared libraries.
 *
 * The editor text is D source. On Run it is wrapped in a tiny generated D
 * module, compiled with ldc2 into a shared library, and loaded by the native
 * dynamic loader. The
 * exported entry point returns a raw TopoDS_Shape*; the host wraps it in its
 * own Shape and meshes it. The previous plugin is unloaded first.
 *
 * TRADEOFF: this is approach (a) from the architecture discussion -- the
 * script really is D, so it has the full language and kernel API available.
 * Cost: a ~1-2 s compile on every Run (fine for manual Ctrl+Enter, too slow
 * for per-keystroke auto-run), and ldc2 must be on PATH. The alternative --
 * an embedded interpreter -- would be faster to re-run but would need a
 * custom parser and a restricted subset of the DSL.
 */
module gui.script_host;

import std.stdio : File, stderr;
import std.file : write, remove, exists, readText, dirEntries, SpanMode;
import std.path : buildPath, dirName, baseName;
import std.process : Config, execute, environment;
import std.regex : ctRegex, matchFirst, replaceFirst;
import core.atomic : atomicLoad, atomicStore;
import std.algorithm.sorting : sort;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.path : dirSeparator;
import std.string : replace, toStringz, fromStringz, strip;
import std.conv : to;
import gui.platform : DynamicLibrary, sharedLibraryExtension, pluginLinkArgs;

import dcad.shape : Shape;
import dcad.occt.topology : TopoDS_Shape, dcad_shape_free;

private enum string prelude = q"PRELUDE_END
import dcad.shape : Shape;
import dcad.dsl.workplane : Workplane;
import dcad.dsl.selector : FaceSelector, EdgeSelector;
import dcad.occt.types : TopAbs_ShapeEnum;
import dcad.occt.topology : TopoDS_Shape, dcad_shape_clone, dcad_shape_free;
import core.stdc.stdlib : malloc, free;
import core.stdc.string : memcpy;
import std.math : abs, sqrt, PI, sin, cos, floor, ceil;
import std.array;
import std.algorithm;
import std.range;
import std.conv : to;
import std.string : format;

private __gshared char[64] g_materialBuf;
private void setMaterial(string name) {
    g_materialBuf[] = 0;
    auto n = name.length < g_materialBuf.length - 1 ? name.length : g_materialBuf.length - 1;
    g_materialBuf[0 .. n] = name[0 .. n];
}

private __gshared char[16384] g_errorBuf;
private void setError(string msg) {
    g_errorBuf[] = 0;
    auto s = msg ~ "\0";
    auto n = s.length < g_errorBuf.length ? s.length : g_errorBuf.length;
    g_errorBuf[0 .. n] = s[0 .. n];
}

// A null Shape used to reach OCCT as a null pointer and crash the whole app
// (a part whose builder returned Shape.init). Report it instead.
private Shape toShape(T)(T value) {
    static if (is(T == Shape))
    {
        if (value is null)
            throw new Exception("a part or element has a null shape "
                ~ "(a build function returned no geometry)");
        return value;
    }
    else static if (is(typeof(value.shape) == Shape))
    {
        if (value.shape is null)
            throw new Exception("a part or element has a null shape "
                ~ "(a build function returned no geometry)");
        return value.shape;
    }
    else
        static assert(0, "result must be a Shape or a Workplane");
}

extern(C) int dcad_make_compound(const(void)** shapes, int n, void** out_);

/// The parts of an element as one compound, for modules that only list parts.
private Shape partsShape(Parts)(Parts parts) {
    const(void)*[] ptrs;
    foreach (p; parts) {
        auto s = toShape(p.shape);
        ptrs ~= cast(const(void)*) &s.native();
    }
    void* result;
    if (dcad_make_compound(ptrs.ptr, cast(int) ptrs.length, &result) != 0)
        throw new Exception("could not combine the parts");
    auto shape = new Shape(*cast(TopoDS_Shape*) result);
    dcad_shape_free(result);
    return shape;
}

private string partLabel(T)(ref T part) {
    static if (is(typeof(part.name) == string))
        return part.name;
    else static if (is(typeof(part.id) == string))
        return part.id;
    else
        return "part";
}

private string partId(T)(ref T part) {
    static if (is(typeof(part.id) == string))
        return part.id;
    else static if (is(typeof(part.name) == string))
        return part.name;
    else
        return "part";
}

/* Optional animation protocol. A body-style script defines two locals; a
 * module-style script exposes two functions with the same values:
 *   <array of NamedPart-like values with .id and .shape>;
 *   <array of double[3][string] keyframes>; // t in [0,1]
 * Functions rather than module variables: D tries to evaluate module-level
 * initialisers at compile time, which cannot work for OCCT calls.
 *
 * The data is copied into malloc'd buffers, NOT GC-managed plugin globals:
 * the plugin's static data is not necessarily a GC root for the host's
 * collector, so AA/array globals get collected between frames. C++ shape
 * clones are used for the same reason. Scripts that do not opt in pay
 * nothing. */
private __gshared void** g_animShapePtrs;
private __gshared char** g_animNames;
private __gshared char** g_animIds;
private __gshared char** g_animMaterials;
private __gshared char** g_animSources;
private __gshared size_t g_animShapeCount;
private __gshared double* g_poseData;
private __gshared size_t g_poseFrames;
private __gshared size_t g_poseParts;

private void captureAnimation(Parts, Poses)(Parts parts, Poses poses)
{
    immutable np = parts.length;
    immutable nf = poses.length;
    g_animShapeCount = np;
    g_poseFrames = nf;
    g_poseParts = np;
    if (np > 0)
    {
        g_animShapePtrs = cast(void**) malloc(np * size_t.sizeof);
        g_animNames = cast(char**) malloc(np * size_t.sizeof);
        g_animIds = cast(char**) malloc(np * size_t.sizeof);
        g_animMaterials = cast(char**) malloc(np * size_t.sizeof);
        g_animSources = cast(char**) malloc(np * size_t.sizeof);
    }
    if (nf > 0 && np > 0)
    {
        g_poseData = cast(double*) malloc(nf * np * 3 * double.sizeof);
        if (g_poseData !is null)
            foreach (k; 0 .. nf * np * 3)
                g_poseData[k] = 0.0;
    }
    foreach (i, p; parts)
    {
        static if (is(typeof(p.shape) == Shape))
            if (p.shape is null)
                throw new Exception("part \"" ~ partId(p) ~ "\" has a null "
                    ~ "shape (its build function returned no geometry)");
        auto s = toShape(p.shape);
        if (g_animShapePtrs !is null)
            g_animShapePtrs[i] = dcad_shape_clone(&s.native());
        if (g_animNames !is null)
        {
            auto label = partLabel(p);
            auto name = cast(char*) malloc(label.length + 1);
            if (name !is null)
            {
                memcpy(name, label.ptr, label.length);
                name[label.length] = 0;
            }
            g_animNames[i] = name;
        }
        if (g_animIds !is null)
        {
            auto ident = partId(p);
            auto name = cast(char*) malloc(ident.length + 1);
            if (name !is null)
            {
                memcpy(name, ident.ptr, ident.length);
                name[ident.length] = 0;
            }
            g_animIds[i] = name;
        }
        if (g_animMaterials !is null)
        {
            string material;
            static if (is(typeof(p.material) == string))
                material = p.material;
            auto name = cast(char*) malloc(material.length + 1);
            if (name !is null)
            {
                memcpy(name, material.ptr, material.length);
                name[material.length] = 0;
            }
            g_animMaterials[i] = name;
        }
        if (g_animSources !is null)
        {
            // The project-relative file that builds this piece (optional
            // `source` field of the part), so a click can open it.
            string source;
            static if (is(typeof(p.source) == string))
                source = p.source;
            auto name = cast(char*) malloc(source.length + 1);
            if (name !is null)
            {
                memcpy(name, source.ptr, source.length);
                name[source.length] = 0;
            }
            g_animSources[i] = name;
        }
        if (g_poseData !is null)
            foreach (fi, pose; poses)
                if (auto v = p.id in pose)
                    foreach (k; 0 .. 3)
                        g_poseData[(fi * np + i) * 3 + k] = (*v)[k];
    }
}

extern(C) export void* dcad_script_run()
{
    // Collections during a build have freed live shapes (a crash in
    // captureAnimation / dcadPoses with garbage pointers). Element builds are
    // short and their garbage small, so collection is simply off for the run.
    import core.memory : GC;
    GC.disable();
    scope(exit) GC.enable();
    try
    {
PRELUDE_END";

// Body-style scripts inject their source here; the epilogue captures their
// locals while they are still in scope.
private enum string bodyEnd = q"BODY_END
        static if (is(typeof(animParts)) && is(typeof(animPoses)))
            captureAnimation(animParts, animPoses);

        Shape finalShape = toShape(result);
        return cast(void*) dcad_shape_clone(&finalShape.native());
    }
    catch (Throwable t)
    {
        setError(t.toString());
        return null;
    }
}
BODY_END";

// Module-style scripts are compiled as their own translation unit. The entry
// point is dcadMain(); per-element modules only need build() and are displayed
// directly when opened from the project tree. Both forms share the same ABI.
private string moduleBodyEnd(string modName)
{
    return "        import " ~ modName ~ ";\n" ~ q"MOD_BODY_END
        static if (__traits(compiles, dcadParts()) && __traits(compiles, dcadPoses()))
            captureAnimation(dcadParts(), dcadPoses());
        else static if (__traits(compiles, dcadParts()))
            captureAnimation(dcadParts(), (double[3][string][]).init);

        // Optional: an element file names its own material so it looks the
        // same alone as inside its parent's assembly.
        static if (__traits(compiles, dcadMaterial()))
            setMaterial(dcadMaterial());

        Shape finalShape;
        static if (__traits(compiles, dcadMain()))
            finalShape = toShape(dcadMain());
        else static if (__traits(compiles, build()))
            finalShape = toShape(build());
        else static if (__traits(compiles, dcadParts()))
            finalShape = partsShape(dcadParts());
        else
            static assert(0, "Module script must expose Shape dcadMain(), Shape build() or dcadParts()");
        return cast(void*) dcad_shape_clone(&finalShape.native());
    }
    catch (Throwable t)
    {
        setError(t.toString());
        return null;
    }
}
MOD_BODY_END";
}

private enum string tail = q"TAIL_END

extern(C) export const(char)* dcad_script_error()
{
    return g_errorBuf.ptr;
}

extern(C) export const(char)* dcad_script_material()
{
    return g_materialBuf.ptr;
}

extern(C) export int dcad_anim_part_count()
{
    return cast(int) g_animShapeCount;
}

extern(C) export const(void)* dcad_anim_part_shape(int i)
{
    if (i < 0 || i >= g_animShapeCount || g_animShapePtrs is null) return null;
    return g_animShapePtrs[i];
}

extern(C) export const(char)* dcad_anim_part_name(int i)
{
    if (i < 0 || i >= g_animShapeCount || g_animNames is null) return null;
    return g_animNames[i];
}

extern(C) export const(char)* dcad_anim_part_id(int i)
{
    if (i < 0 || i >= g_animShapeCount || g_animIds is null) return null;
    return g_animIds[i];
}

extern(C) export const(char)* dcad_anim_part_source(int i)
{
    if (i < 0 || i >= g_animShapeCount || g_animSources is null) return null;
    return g_animSources[i];
}

/// Linear interpolation between keyframes, written as dx/dy/dz per part.
extern(C) export const(char)* dcad_anim_part_material(int i)
{
    if (i < 0 || i >= g_animShapeCount || g_animMaterials is null) return null;
    return g_animMaterials[i];
}

/// Number of keyframes of the loaded motion (0 when there is none).
extern(C) export int dcad_anim_pose_frames()
{
    return cast(int) g_poseFrames;
}

extern(C) export void dcad_anim_pose(double t, double* offsets)
{
    if (g_poseData is null || g_poseFrames == 0 || g_poseParts == 0) return;
    immutable last = g_poseFrames - 1;
    immutable x = (t < 0 ? 0 : t > 1 ? 1 : t) * cast(double) last;
    immutable i0 = cast(size_t) x;
    immutable i1 = i0 < last ? i0 + 1 : last;
    immutable f = x - cast(double) i0;
    foreach (p; 0 .. g_poseParts)
        foreach (k; 0 .. 3)
        {
            immutable a = g_poseData[(i0 * g_poseParts + p) * 3 + k];
            immutable b = g_poseData[(i1 * g_poseParts + p) * 3 + k];
            offsets[p * 3 + k] = a + (b - a) * f;
        }
}

/// Release C-owned buffers before dlclose().
extern(C) export void dcad_anim_free()
{
    if (g_animShapePtrs !is null)
    {
        foreach (i; 0 .. g_animShapeCount)
            if (g_animShapePtrs[i] !is null)
                dcad_shape_free(g_animShapePtrs[i]);
        free(g_animShapePtrs);
    }
    if (g_animNames !is null)
    {
        foreach (i; 0 .. g_animShapeCount)
            if (g_animNames[i] !is null) free(g_animNames[i]);
        free(g_animNames);
    }
    if (g_animIds !is null)
    {
        foreach (i; 0 .. g_animShapeCount)
            if (g_animIds[i] !is null) free(g_animIds[i]);
        free(g_animIds);
    }
    if (g_animMaterials !is null)
    {
        foreach (i; 0 .. g_animShapeCount)
            if (g_animMaterials[i] !is null) free(g_animMaterials[i]);
        free(g_animMaterials);
    }
    g_animMaterials = null;
    if (g_animSources !is null)
    {
        foreach (i; 0 .. g_animShapeCount)
            if (g_animSources[i] !is null) free(g_animSources[i]);
        free(g_animSources);
    }
    g_animSources = null;
    if (g_poseData !is null) free(g_poseData);
    g_animShapePtrs = null;
    g_animNames = null;
    g_animIds = null;
    g_poseData = null;
    g_animShapeCount = 0;
    g_poseFrames = 0;
    g_poseParts = 0;
}
TAIL_END";

/// Plugin file names must be unique for the whole process, not per host.
/// dlopen can return a previously loaded image when a path is reused even
/// after dlclose, so a new ScriptHost (created by File > New Project, for
/// example) must never recycle an earlier stem.
private size_t nextScriptGeneration()
{
    static size_t counter;
    return counter++;
}

private enum moduleDecl = ctRegex!`(?m)^\s*module\s+[\w.]+\s*;`;

// Bump this whenever the generated wrapper ABI or compile flags change. It is
// part of the key for plugins precompiled at release-build time.
private enum string pluginCacheVersion = "dcad-plugin-key-v10";

private void hashByte(ref ulong hash, ubyte b)
{
    hash ^= b;
    hash *= 1099511628211UL;
}

private void hashText(ref ulong hash, string text)
{
    foreach (b; text) hashByte(hash, cast(ubyte) b);
    hashByte(hash, 0);
}

private string hexKey(ulong value)
{
    enum digits = "0123456789abcdef";
    char[16] buf = void;
    foreach (i; 0 .. 16)
        buf[15 - i] = digits[(value >> (i * 4)) & 0xf];
    return buf.idup;
}

/// A source with a module declaration is a real D module rather than a body.
private bool isModuleSource(string source)
{
    return !matchFirst(source, moduleDecl).empty;
}

/// Give the editor module a private name so it can be compiled alongside the
/// registered element modules without colliding with their declared names.
private string asModule(string source, string modName)
{
    return replaceFirst(source, moduleDecl, "module " ~ modName ~ ";");
}

/**
 * Compiler used for hot reload.
 *
 * Released Windows binaries and macOS apps carry a private LDC toolchain in
 * their resource root, so editing works on a machine with no system D compiler.
 * Source checkouts continue to use whatever `ldc2` is on PATH.
 */
string compilerExecutable(string repoRoot)
{
    version (Windows)
    {
        immutable bundled = buildPath(repoRoot, "toolchain", "bin", "ldc2.exe");
        if (exists(bundled)) return bundled;
    }
    else version (OSX)
    {
        immutable bundled = buildPath(repoRoot, "toolchain", "bin", "ldc2");
        if (exists(bundled)) return bundled;
    }
    // Apps launched from Finder get a minimal PATH without Homebrew/mise, so
    // probe the usual install locations before trusting PATH.
    version (Posix)
    {
        import std.process : environment;
        string[] dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
                         "/opt/local/bin"];
        immutable home = environment.get("HOME", "");
        if (environment.get("DCAD_NO_COMPILER_PROBE", "").length)
            dirs = null;   // tests simulate a machine without a compiler
        else if (home.length)
            dirs ~= [buildPath(home, ".local", "bin"),
                     buildPath(home, "bin"), buildPath(home, "dlang", "ldc", "bin")];
        foreach (d; dirs)
            if (exists(buildPath(d, "ldc2"))) return buildPath(d, "ldc2");
    }
    return "ldc2";
}

/// Result of a script run: either a shape or an error message.
struct RunResult
{
    Shape shape;
    string error;
    bool ok() const { return error.length == 0 && shape !is null; }
}

/// A compiled plugin that has not been loaded yet. Compilation can run on a
/// worker thread; dlopen and the plugin entry point stay on the GUI thread.
struct PreparedPlugin
{
    string path;
    bool owned;
    string error;
    bool ok() const { return error.length == 0 && path.length != 0; }
}

final class ScriptHost
{
private:
    /// Cached image of the last plugin that ran fine (never deleted by us).
    string lastGoodPlugin;
    string workDir;
    string repoRoot;
    string[] linkArgs;
    string[] importPaths;
    string[] extraSources;
    string projectDir;
    DynamicLibrary lib;
    string loadedDylibPath;
    bool ownsDylib;
    /// Per-project cache (`<project>/.dcad/cache`): compiled plugins keyed by
    /// the hash of every source, plus LDC's own object cache. It lives inside
    /// the project so the project stays self-contained. Null when the project
    /// has no `.dcad` folder (samples, headless tests).
    string cacheDir;
    /// Set while a worker thread is replacing the loaded plugin; the accessors
    /// below then report nothing so the GUI thread never touches a plugin that
    /// is being unloaded.
    shared bool busyFlag;

public:
    /// Mark the host busy (worker running a job) or idle.
    void setBusy(bool value) { atomicStore(busyFlag, value); }
    bool isBusy() { return atomicLoad(busyFlag); }

    this(string workDir, string repoRoot)
    {
        this(workDir, repoRoot, repoRoot);
    }

    /// `projectRoot` is the directory whose `.d` files are compiled with the
    /// editor source. The bare constructor keeps the sample directory available
    /// to headless tests; the GUI always passes the project it opened.
    this(string workDir, string repoRoot, string projectRoot)
    {
        this.workDir = workDir;
        this.repoRoot = repoRoot;
        // LDC does not follow imports, so every module of the project is
        // passed explicitly. Flat directories keep this automatic: the sample
        // uses samples/coffee-table, a new project uses its own directory.
        immutable scriptDir = projectRoot == repoRoot
            ? buildPath(repoRoot, "samples/coffee-table")
            : projectRoot;
        importPaths = [scriptDir];
        projectDir = scriptDir;
        if (projectRoot != repoRoot &&
            exists(buildPath(projectRoot, ".dcad")))
            cacheDir = buildPath(projectRoot, ".dcad", "cache");
        refreshSources();
        buildLinkArgs();
    }

    /// Collect every module of the project again. Files the agent or the user
    /// creates after the project was opened must be compiled and linked too, so
    /// this runs before each build.
    void refreshSources()
    {
        string[] found;
        if (projectDir.length && exists(projectDir))
        {
            // Every module of the project, including subdirectories such as
            // `basement/assembly.d`: LDC links only the files it is handed.
            // Hidden folders (.dcad agent state) and out/ exports are skipped.
            foreach (entry; dirEntries(projectDir, "*.d", SpanMode.depth))
            {
                immutable rel = entry.name[projectDir.length .. $];
                if (rel.canFind(dirSeparator ~ ".") ||
                    rel.startsWith(dirSeparator ~ "out" ~ dirSeparator))
                    continue;
                found ~= entry.name;
            }
            found.sort();
        }
        extraSources = found;
    }

    ~this()
    {
        unload();
    }

    /// Identity of the generated plugin for this editor text plus the project
    /// modules compiled alongside it. Release builds write this beside each
    /// precompiled plugin so startup can verify it before loading.
    string sourceCacheKey(string source)
    {
        ulong hash = 1469598103934665603UL;
        hashText(hash, pluginCacheVersion);
        hashText(hash, source);
        foreach (path; extraSources)
        {
            hashText(hash, baseName(path));
            try
                hashText(hash, readText(path));
            catch (Exception)
                hashText(hash, "missing");
        }
        return hexKey(hash);
    }

    /// Path of the currently loaded image, used by the build-time plugin
    /// emitter to copy a freshly compiled image into the release payload.
    string loadedPath() const { return loadedDylibPath; }

    /// Find or compile a plugin without loading it. This only touches files
    /// and runs ldc2 as a child process, so a worker thread may call it while
    /// the GUI thread draws a loading modal.
    PreparedPlugin prepare(string source, string pluginBase)
    {
        refreshSources();
        if (pluginBase.length)
        {
            try
            {
                immutable key = sourceCacheKey(source);
                immutable plugin = buildPath(repoRoot,
                    pluginBase ~ sharedLibraryExtension());
                immutable keyPath = buildPath(repoRoot, pluginBase ~ ".key");
                immutable debugCache = environment.get(
                    "DCAD_DEBUG_PRECOMPILED", "") == "1";
                if (debugCache)
                    stderr.writeln("script cache: try ", plugin, " key=", key);
                if (exists(plugin) && exists(keyPath) &&
                    readText(keyPath).strip == key)
                {
                    if (debugCache)
                        stderr.writeln("script cache: selected ", plugin);
                    return PreparedPlugin(plugin, false, null);
                }
            }
            catch (Exception e)
            {
                // A bad cache must never prevent a normal compile.
                if (environment.get("DCAD_DEBUG_PRECOMPILED", "") == "1")
                    stderr.writeln("script cache: exception ", e.msg);
            }
        }
        // Project cache: a plugin compiled from exactly these sources before.
        immutable cached = projectCachePath(source);
        if (cached.length && exists(cached))
        {
            try
            {
                // Touch so pruning keeps recently used entries.
                import std.datetime : Clock;
                import std.file : setTimes;
                setTimes(cached, Clock.currTime, Clock.currTime);
            }
            catch (Exception) {}
            return PreparedPlugin(cached, false, null);
        }
        auto built = compile(source);
        if (built.ok() && cached.length)
            return storeInProjectCache(built, cached);
        return built;
    }

    /// Cache location for this source set, or null without a project cache.
    private string projectCachePath(string source)
    {
        if (!cacheDir.length) return null;
        ulong hash = 1469598103934665603UL;
        hashText(hash, sourceCacheKey(source));
        // A moved app or a different compiler must not reuse old images.
        hashText(hash, repoRoot);
        hashText(hash, compilerExecutable(repoRoot));
        return buildPath(cacheDir, "plugins", hexKey(hash) ~ sharedLibraryExtension());
    }

    /// Copy a freshly compiled plugin into the project cache (best effort) and
    /// prune old entries. Returns the cached image, or the original on failure.
    private PreparedPlugin storeInProjectCache(PreparedPlugin built, string target)
    {
        import std.file : copy, mkdirRecurse, rename;
        try
        {
            mkdirRecurse(dirName(target));
            immutable tmp = target ~ ".tmp";
            copy(built.path, tmp);
            rename(tmp, target);
            if (built.owned && exists(built.path)) remove(built.path);
            pruneProjectCache(dirName(target), 24);
            return PreparedPlugin(target, false, null);
        }
        catch (Exception)
            return built;
    }

    private static void pruneProjectCache(string dir, size_t keep)
    {
        import std.file : timeLastModified;
        import std.algorithm.sorting : sort;
        try
        {
            string[] files;
            foreach (e; dirEntries(dir, SpanMode.shallow))
                if (e.isFile && !e.name.endsWith(".tmp")) files ~= e.name;
            if (files.length <= keep) return;
            files.sort!((a, b) => timeLastModified(a) > timeLastModified(b));
            foreach (old; files[keep .. $]) remove(old);
        }
        catch (Exception) {}
    }

    /// Load a prepared plugin and run its entry point. dlopen, OCCT shape
    /// construction and the D plugin ABI all stay on the calling GUI thread.
    /// A shipped plugin that fails to load is rebuilt from `source` as a
    /// fail-soft fallback, matching the old cache behaviour.
    RunResult runPrepared(PreparedPlugin prepared, string source = null)
    {
        // A compile error must not cost the loaded plugin: its model and
        // animation stay usable until code that works replaces them.
        if (!prepared.ok())
            return RunResult(null, prepared.error);
        auto result = runPreparedImpl(prepared, source);
        if (result.ok() && !prepared.owned) lastGoodPlugin = prepared.path;
        if (!result.ok() && lastGoodPlugin.length && lastGoodPlugin != prepared.path
            && exists(lastGoodPlugin))
        {
            // It compiled but failed to load or run: put the previous plugin
            // back (its shape is discarded; its animation is what the preview
            // keeps playing).
            unload();
            loadPlugin(lastGoodPlugin, false);
        }
        return result;
    }

    private RunResult runPreparedImpl(PreparedPlugin prepared, string source)
    {
        unload();
        auto result = loadPlugin(prepared.path, prepared.owned);
        if (!result.ok() && !prepared.owned && source.length)
        {
            // A cached image that no longer loads must not be offered again.
            if (cacheDir.length && prepared.path.startsWith(cacheDir) &&
                exists(prepared.path))
                remove(prepared.path);
            auto fallback = compile(source);
            if (fallback.ok())
            {
                auto retried = loadPlugin(fallback.path, fallback.owned);
                if (!retried.ok() && fallback.owned && exists(fallback.path) &&
                    "DCAD_KEEP_SCRIPTS" !in environment)
                    remove(fallback.path);
                return retried;
            }
            return RunResult(null, fallback.error);
        }
        if (!result.ok() && prepared.owned && exists(prepared.path) &&
            "DCAD_KEEP_SCRIPTS" !in environment)
            remove(prepared.path);
        return result;
    }

    /// Single-call form used by headless tests and ordinary Run actions.
    RunResult runPrecompiled(string source, string pluginBase)
    {
        return runPrepared(prepare(source, pluginBase), source);
    }

    /// Compile and run the given script source. Returns a cloned shape that
    /// stays valid after the plugin is unloaded on the next run.
    RunResult run(string source)
    {
        return runPrecompiled(source, null);
    }

    /// Compile the given source into a shared library. The generated sources
    /// and object are removed; the library is kept until runPrepared() loads
    /// it (or until a failed load deletes it).
    PreparedPlugin compile(string source)
    {
        // The module/symbol names of a plugin must be unique to its content.
        // Template instances and other weak symbols are coalesced by the
        // dynamic loader across every image in the process; with a persistent
        // cache, two different plugins from different sessions both named
        // `script_1` made one plugin call into another's functions and
        // globals (a crash in captureAnimation). A content key cannot clash
        // unless the code is identical.
        immutable stem = "script_" ~ sourceCacheKey(source);
        immutable srcPath = buildPath(workDir, stem ~ ".d");
        immutable dylibPath = buildPath(workDir, stem ~ sharedLibraryExtension());
        immutable objPath = buildPath(workDir, stem ~ ".o");

        // Two script forms share one plugin ABI:
        //  * body form (legacy): editor text is the body of dcad_script_run;
        //  * module form: editor text is a real D module exposing dcadMain()
        //    or build(). It gets its own translation unit plus a generated
        //    wrapper, so an element file can be run directly without a
        //    separate viewer script.
        immutable moduleForm = isModuleSource(source);
        string modSrcPath;
        string modName;
        if (moduleForm)
        {
            modName = stem ~ "_mod";
            modSrcPath = buildPath(workDir, modName ~ ".d");
            write(modSrcPath, asModule(source, modName));
        }
        immutable fullSource = prelude ~ "\n"
            ~ (moduleForm ? moduleBodyEnd(modName) : source ~ "\n" ~ bodyEnd)
            ~ tail ~ "\n";
        write(srcPath, fullSource);
        // Optional debugging aid: keep the last generated wrapper for
        // inspecting compiler errors without changing normal behaviour.
        if ("DCAD_KEEP_SCRIPTS" in environment)
        {
            write(buildPath(workDir, "last-wrapper.d"), fullSource);
            if (modSrcPath.length)
                write(buildPath(workDir, "last-module.d"),
                      asModule(source, modName));
        }
        bool compiledOk;
        scope(exit)
        {
            if (exists(srcPath)) remove(srcPath);
            if (modSrcPath.length && exists(modSrcPath)) remove(modSrcPath);
            if (exists(objPath)) remove(objPath);
            // Keep failed binaries when debugging, as the old single-call
            // flow did. A successful plugin stays for runPrepared() to load.
            if (!compiledOk && "DCAD_KEEP_SCRIPTS" !in environment &&
                exists(dylibPath))
                remove(dylibPath);
        }

        auto compiler = compilerExecutable(repoRoot);
        string[] cmd = [compiler, "-shared", "-relocation-model=pic"];
        string[string] childEnv;
        auto childConfig = Config.none;
        version (Windows)
        {
            // -shared normally implies -link-defaultlib-shared, which expects
            // a DLL copy of druntime/Phobos and leaves D TypeInfo symbols in
            // the core library unresolved. The host and shims use the static
            // MSVC CRT, so build plugins against the static D runtime too.
            cmd ~= "-link-defaultlib-shared=false";
            if (compiler != "ldc2")
            {
                // The bundled compiler finds its config, imports and libraries
                // relative to its own path. A portable lld-link stands in for
                // Visual Studio's link.exe; point ldc2 at it explicitly and
                // pass the import libraries shipped with the toolchain.
                immutable toolBin = dirName(compiler);
                immutable bundledLinker = buildPath(toolBin, "lld-link.exe");
                if (!exists(bundledLinker))
                    return PreparedPlugin(null, false,
                        "bundled ldc2 is missing lld-link.exe");
                cmd ~= "--linker=lld-link";
                immutable toolLib = buildPath(repoRoot, "toolchain", "lib");
                // The shims are built with /MT, so the plugin needs the same
                // static MSVC CRT and Win32 import libraries lld would
                // normally find through Visual Studio's LIB. Those are staged
                // in the payload; search them first so SDK libraries win over
                // LDC's MinGW import libraries with the same names.
                cmd ~= "-L/LIBPATH:" ~ buildPath(toolLib, "msvc");
                cmd ~= "-L/LIBPATH:" ~ toolLib;
                cmd ~= "-L/LIBPATH:" ~ buildPath(toolLib, "mingw");
                // LDC and legacy stdio still request DLL CRT import libraries
                // (vcruntime140/ucrtbase). Those define the same NLG/TLS
                // helpers as the staged static libvcruntime/libucrt and cause
                // duplicate symbols such as __NLG_Return2. The static CRT
                // covers those helpers, while the generated library below
                // imports only the legacy POSIX names (execv, fileno, open,
                // tzset, ...) that Phobos references from ucrtbase.dll.
                cmd ~= "-L/NODEFAULTLIB:vcruntime140";
                cmd ~= "-L/NODEFAULTLIB:vcruntime140d";
                cmd ~= "-L/NODEFAULTLIB:ucrtbase";
                cmd ~= "-L/NODEFAULTLIB:ucrtbased";
                cmd ~= "-L/DEFAULTLIB:dcad-crt-legacy";
                childEnv = environment.toAA();
                // execute() merges a supplied env with the parent's unless
                // Config.newEnv is set; without it these removals do nothing.
                childConfig = Config.newEnv;
                // A developer machine may have Visual Studio's LIB/INCLUDE
                // exported. They would pull a second, static CRT into the
                // plugin and clash with the bundled import libraries.
                childEnv.remove("LIB");
                childEnv.remove("INCLUDE");
                childEnv.remove("LIBPATH");
                childEnv["PATH"] = toolBin ~ ";" ~
                                   childEnv.get("PATH", "");
            }
        }
        else version (OSX)
        {
            // `-shared` otherwise asks macOS LDC to link the shared D runtime,
            // which is not part of the private toolchain. Static
            // druntime/Phobos keeps released plugins self-contained.
            cmd ~= "-link-defaultlib-shared=false";
        }
        version (OSX)
        if (environment.get("DCAD_PLUGIN_SHARED_RUNTIME", "") != "1")
        {
            // Export only the plugin ABI. Left exported, each plugin's static
            // druntime (GC instance, locks, runtime state) was bound by the
            // dynamic loader to the host's, so plugin code allocated from the
            // host's heap under a different lock than the host's own threads
            // and corrupted it (freed or overwritten objects, crashes in
            // captureAnimation). With the exports restricted every plugin
            // keeps a private runtime.
            immutable exportsFile = buildPath(workDir, "dcad-plugin-exports.txt");
            if (!exists(exportsFile))
                write(exportsFile,
                    "_dcad_script_run\n_dcad_script_error\n"
                    ~ "_dcad_script_material\n_dcad_anim_part_count\n"
                    ~ "_dcad_anim_part_shape\n_dcad_anim_part_name\n"
                    ~ "_dcad_anim_part_id\n_dcad_anim_part_material\n"
                    ~ "_dcad_anim_part_source\n"
                    ~ "_dcad_anim_pose\n_dcad_anim_pose_frames\n_dcad_anim_free\n");
            cmd ~= ["-L-exported_symbols_list", "-L" ~ exportsFile];
        }
        // LDC's object cache skips recompiling modules whose source did not
        // change (utils.d, dimensions.d, ...), which is most of a build.
        if (cacheDir.length)
            // Versioned like the plugin key: an object cached from an older
            // wrapper layout must never be linked into a new plugin (a stale
            // one made assemblies lose their parts).
            cmd ~= "-cache=" ~ buildPath(cacheDir, "ldc-" ~ pluginCacheVersion);
        cmd ~= ["-I", buildPath(repoRoot, "source")];
        foreach (p; importPaths)
            cmd ~= ["-I", p];
        cmd ~= linkArgs;
        cmd ~= extraSources;
        if (modSrcPath.length)
            cmd ~= modSrcPath;
        cmd ~= [srcPath, "-of=" ~ dylibPath];

        import std.process : ProcessException;

        // The compiler must not be able to hang the worker for ever (a stuck
        // cache lock, a linker waiting on a network volume): bounded run.
        import gui.proc : ProcSpec, runBounded;
        import std.array : join;
        import std.conv : to;
        ProcSpec ps;
        ps.argv = cmd;
        ps.env = childEnv;
        ps.baseConfig = childConfig;
        ps.maxOutput = 1024 * 1024;
        ps.label = "ldc2 " ~ baseName(srcPath);
        ps.timeoutSeconds = 600;
        {
            immutable t = environment.get("DCAD_COMPILE_TIMEOUT", "");
            if (t.length)
                try ps.timeoutSeconds = t.to!double; catch (Exception) {}
        }
        typeof(runBounded(ps)) compiled;
        try
            compiled = runBounded(ps);
        catch (ProcessException e)
            return PreparedPlugin(null, false, "cannot start ldc2: " ~ e.msg);
        catch (Exception e)
            return PreparedPlugin(null, false,
                                  "script compiler failed: " ~ e.msg);
        if (compiled.timedOut)
            return PreparedPlugin(null, false,
                "ldc2 did not finish within "
                ~ (cast(int) ps.timeoutSeconds).to!string
                ~ " s and was stopped. Run it by hand to see what it waits "
                ~ "for:\n  " ~ cmd.join(" ") ~ "\n(set DCAD_COMPILE_TIMEOUT to "
                ~ "allow longer)\n" ~ compiled.output);
        if (compiled.status != 0)
        {
            string msg = compiled.output.length ? compiled.output : "ldc2 failed";
            return PreparedPlugin(null, false, msg);
        }

        compiledOk = true;
        return PreparedPlugin(dylibPath, true, null);
    }

    /// Material the element file declared with `dcadMaterial()`, or empty.
    string scriptMaterial()
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(char)* function();
        auto fn = cast(Fn) lib.symbol("dcad_script_material");
        if (fn is null) return null;
        auto p = fn();
        return p is null ? null : fromStringz(p).idup;
    }

    /// True when the loaded script exported at least one animation part.
    bool hasAnimation()
    {
        return animPartCount() > 0;
    }

    int animPartCount()
    {
        if (!lib.loaded || isBusy) return 0;
        alias Fn = extern(C) int function();
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_count");
        return fn is null ? 0 : fn();
    }

    /// Raw pointer to a part shape; valid until the next run() unloads the plugin.
    const(void)* animPartShape(int i)
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(void)* function(int);
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_shape");
        return fn is null ? null : fn(i);
    }

    /// Display name for an animation part; valid until the next run().
    string animPartName(int i)
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(char)* function(int);
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_name");
        if (fn is null) return null;
        auto p = fn(i);
        return p is null ? null : fromStringz(p).idup;
    }

    /// Stable id for an animation part, used to find its source module.
    string animPartId(int i)
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(char)* function(int);
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_id");
        if (fn is null) return null;
        auto p = fn(i);
        return p is null ? null : fromStringz(p).idup;
    }

    /// Material name or "#rrggbb" for an animation part; empty when unset.
    string animPartMaterial(int i)
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(char)* function(int);
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_material");
        if (fn is null) return null;
        auto p = fn(i);
        return p is null ? null : fromStringz(p).idup;
    }

    /// Project-relative source file of the piece (module path), or empty.
    string animPartSource(int i)
    {
        if (!lib.loaded || isBusy) return null;
        alias Fn = extern(C) const(char)* function(int);
        auto fn = cast(Fn) lib.symbol("dcad_anim_part_source");
        if (fn is null) return null;
        auto p = fn(i);
        return p is null ? null : fromStringz(p).idup;
    }

    /// Keyframes in the motion (0 without one).
    int animPoseFrames()
    {
        if (!lib.loaded || isBusy) return 0;
        alias Fn = extern(C) int function();
        auto fn = cast(Fn) lib.symbol("dcad_anim_pose_frames");
        return fn is null ? 0 : fn();
    }

    /// 3 doubles (dx,dy,dz) per part at normalised time t.
    double[] animPose(double t, int count)
    {
        if (!lib.loaded || isBusy || count <= 0) return null;
        alias Fn = extern(C) void function(double, double*);
        auto fn = cast(Fn) lib.symbol("dcad_anim_pose");
        if (fn is null) return null;
        auto offsets = new double[count * 3];
        offsets[] = 0.0;
        fn(t, offsets.ptr);
        return offsets;
    }

private:
    /// Open a plugin, run its ABI entry point and clone the resulting shape.
    /// `owned` is false for plugins shipped in the payload, which must never
    /// be deleted by unload().
    RunResult loadPlugin(string path, bool owned)
    {
        string loadError;
        lib = DynamicLibrary.open(path, loadError);
        if (!lib.loaded)
            return RunResult(null, loadError);
        loadedDylibPath = path;
        ownsDylib = owned;

        alias RunFn = extern(C) void* function();
        alias ErrFn = extern(C) const(char)* function();
        auto runFn = cast(RunFn) lib.symbol("dcad_script_run");
        auto errFn = cast(ErrFn) lib.symbol("dcad_script_error");
        if (runFn is null || errFn is null)
        {
            unload();
            return RunResult(null, "plugin missing dcad_script_run/ dcad_script_error");
        }

        auto p = runFn();
        if (p is null)
        {
            auto err = fromStringz(errFn()).idup;
            unload();
            return RunResult(null, err.length ? err : "script returned no shape");
        }

        auto shape = new Shape(*cast(TopoDS_Shape*) p);
        dcad_shape_free(p);
        return RunResult(shape, null);
    }

    void unload()
    {
        if (lib.loaded)
        {
            // Free C-owned animation buffers while the plugin is still loaded.
            alias FreeFn = extern(C) void function();
            auto freeFn = cast(FreeFn) lib.symbol("dcad_anim_free");
            if (freeFn !is null) freeFn();
            lib.close();
        }
        // Close before deleting: Windows keeps a loaded DLL file locked.
        // Payload plugins are not scratch files and must stay in the cache.
        if (loadedDylibPath.length)
        {
            if (ownsDylib && exists(loadedDylibPath)) remove(loadedDylibPath);
            loadedDylibPath = null;
            ownsDylib = false;
        }
    }

    void buildLinkArgs()
    {
        // Mirrors the host's dub.sdl flags so a plugin can instantiate shapes
        // through the same static shim and OCCT libraries.
        linkArgs = pluginLinkArgs(repoRoot);
    }
}

import std.string : fromStringz;
