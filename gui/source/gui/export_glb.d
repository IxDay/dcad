/**
 * GLB export: the same OCCT geometry the viewport shows, written as binary
 * glTF. Used by File > Export > GLB and by `dcad-gui --export <file.glb>`.
 */
module gui.export_glb;

import gui.materials : materialColor;
import std.file : mkdirRecurse, read, write;
import std.json : JSONValue, JSONType, parseJSON;
import std.bitmanip : nativeToLittleEndian, littleEndianToNative;
import std.algorithm.comparison : max, min;
import std.path : absolutePath, baseName, dirName, buildPath, setExtension;
import std.process : execute;
import std.conv : to;
import std.string : fromStringz, strip, toStringz;
import dcad.shape : Shape;
import gui.script_host : ScriptHost;

extern(C) nothrow @nogc
{
    int dcad_guarded_glb_write(const(void)** shapes, const(char)** names,
                               const(double)* rgb, int n, const(char)* path);
    const(char)* dcad_last_error();
}

/// What the viewport shows, carried into the file: the shader's surface colour
/// and the animation timing (one cycle is `steps / fps` seconds).
struct GlbOptions
{
    bool wood;          /// Wood shader colour instead of the default yellow
    int steps = 100;
    float fps = 10.0f;
}

/// Face colours (sRGB) of the two viewport shaders.
private immutable double[3] yellowColor = [0.969, 0.792, 0.533];
private immutable double[3] woodColor = [0.9137, 0.7608, 0.5490];

/// Write the model held by `host` (after a successful run) to `path`. When the
/// script declared named parts each becomes a glTF node, coloured like the
/// active shader, and the take-apart animation is written as glTF animation
/// tracks on those nodes. Otherwise the whole result is one node. Returns an
/// empty string on success, else the reason. The parent directory is created.
string exportGlb(ScriptHost host, Shape whole, string path,
                 GlbOptions options = GlbOptions.init)
{
    path = absolutePath(path);
    try
        mkdirRecurse(dirName(path));
    catch (Exception e)
        return "cannot create " ~ dirName(path) ~ ": " ~ e.msg;

    const(void)*[] shapes;
    const(char)*[] names;
    string[] partNames;
    int[] partIndex;
    immutable parts = host.animPartCount();
    foreach (i; 0 .. parts)
    {
        auto shape = host.animPartShape(i);
        if (shape is null) continue;
        shapes ~= shape;
        auto label = host.animPartName(i);
        if (!label.length) label = host.animPartId(i);
        partNames ~= label;
        partIndex ~= i;
        names ~= label.toStringz;
    }
    if (shapes.length == 0)
    {
        if (whole is null) return "nothing to export: run the project first";
        shapes ~= cast(const(void)*) &whole.native();
        names ~= baseName(path).toStringz;
    }
    auto color = options.wood ? woodColor : yellowColor;
    double[] rgb;
    foreach (k; 0 .. shapes.length)
    {
        double[3] own;
        immutable has = partIndex.length > k
            && materialColor(host.animPartMaterial(partIndex[k]), own);
        rgb ~= has ? own[] : color[];
    }
    if (dcad_guarded_glb_write(shapes.ptr, names.ptr, rgb.ptr,
                               cast(int) shapes.length, path.toStringz) != 0)
        return fromStringz(dcad_last_error()).idup;

    try
        addAnimation(host, path, partNames, partIndex, parts, options);
    catch (Exception e)
        return "model written but animation failed: " ~ e.msg;
    return null;
}

private void put(ref ubyte[] bin, float v)
{
    bin ~= nativeToLittleEndian(v)[];
}

/// Append glTF animation tracks to a GLB: one translation channel per part,
/// sampled at `steps + 1` instants across the loop. Also makes the material
/// non-metallic so the colour reads the way the viewport draws it.
private void addAnimation(ScriptHost host, string path, string[] partNames,
                          int[] partIndex, int totalParts, GlbOptions options)
{
    auto data = cast(ubyte[]) read(path);
    if (data.length < 28) return;
    immutable jsonLen = littleEndianToNative!uint(data[12 .. 16][0 .. 4]);
    auto json = parseJSON(cast(string) data[20 .. 20 + jsonLen]);
    immutable binStart = 20 + jsonLen + 8;
    auto bin = data[binStart .. $].dup;

    if ("materials" in json)
        foreach (ref m; json["materials"].array)
        {
            auto pbr = "pbrMetallicRoughness" in m;
            if (pbr is null) continue;
            (*pbr)["metallicFactor"] = JSONValue(0.0);
            (*pbr)["roughnessFactor"] = JSONValue(0.9);
        }

    if (partIndex.length && host.hasAnimation() && options.steps > 0)
    {
        immutable steps = options.steps;
        immutable cycle = cast(float) steps / (options.fps > 0 ? options.fps : 1);
        // node index by name
        int[string] nodeOf;
        foreach (i, node; json["nodes"].array)
            if (auto n = "name" in node)
                nodeOf[n.str] = cast(int) i;

        while (bin.length % 4) bin ~= 0;
        immutable timeOffset = bin.length;
        foreach (i; 0 .. steps + 1)
            put(bin, cycle * i / steps);

        auto bufferViews = json["bufferViews"].array;
        auto accessors = json["accessors"].array;
        JSONValue view(size_t offset, size_t length)
        {
            JSONValue v = parseJSON("{}");
            v["buffer"] = JSONValue(0);
            v["byteOffset"] = JSONValue(offset);
            v["byteLength"] = JSONValue(length);
            return v;
        }
        JSONValue accessor(size_t viewIndex, string type, size_t count)
        {
            JSONValue a = parseJSON("{}");
            a["bufferView"] = JSONValue(viewIndex);
            a["componentType"] = JSONValue(5126);
            a["count"] = JSONValue(count);
            a["type"] = JSONValue(type);
            return a;
        }
        immutable timeView = bufferViews.length;
        bufferViews ~= view(timeOffset, (steps + 1) * 4);
        immutable timeAccessor = accessors.length;
        auto timeAcc = accessor(timeView, "SCALAR", steps + 1);
        timeAcc["min"] = JSONValue([JSONValue(0.0f)]);
        timeAcc["max"] = JSONValue([JSONValue(cycle)]);
        accessors ~= timeAcc;

        // Pose offsets are millimetres in the CAD frame (Z up); glTF is
        // metres, Y up: (x, y, z) mm -> (x, z, -y) / 1000.
        double[][] poses;
        foreach (i; 0 .. steps + 1)
            poses ~= host.animPose(cast(double) i / steps, totalParts);

        JSONValue[] samplers, channels;
        foreach (k, name; partNames)
        {
            auto node = name in nodeOf;
            if (node is null) continue;
            immutable offset = bin.length;
            foreach (pose; poses)
            {
                immutable b = partIndex[k] * 3;
                put(bin, cast(float)(pose[b] * 0.001));
                put(bin, cast(float)(pose[b + 2] * 0.001));
                put(bin, cast(float)(-pose[b + 1] * 0.001));
            }
            immutable v = bufferViews.length;
            bufferViews ~= view(offset, (steps + 1) * 12);
            immutable acc = accessors.length;
            accessors ~= accessor(v, "VEC3", steps + 1);
            JSONValue sampler = parseJSON("{}");
            sampler["input"] = JSONValue(timeAccessor);
            sampler["output"] = JSONValue(acc);
            sampler["interpolation"] = JSONValue("LINEAR");
            JSONValue channel = parseJSON("{}");
            channel["sampler"] = JSONValue(samplers.length);
            JSONValue target = parseJSON("{}");
            target["node"] = JSONValue(*node);
            target["path"] = JSONValue("translation");
            channel["target"] = target;
            samplers ~= sampler;
            channels ~= channel;
        }
        if (channels.length)
        {
            JSONValue animation = parseJSON("{}");
            animation["name"] = JSONValue("take-apart");
            animation["samplers"] = JSONValue(samplers);
            animation["channels"] = JSONValue(channels);
            json["animations"] = JSONValue([animation]);
        }
        json["bufferViews"] = JSONValue(bufferViews);
        json["accessors"] = JSONValue(accessors);
    }
    while (bin.length % 4) bin ~= 0;
    json["buffers"] = parseJSON(`[{"byteLength": ` ~ bin.length.to!string ~ `}]`);

    auto text = cast(ubyte[]) json.toString().dup;
    while (text.length % 4) text ~= ' ';
    ubyte[] out_;
    out_ ~= cast(ubyte[]) "glTF";
    out_ ~= nativeToLittleEndian(cast(uint) 2)[];
    out_ ~= nativeToLittleEndian(cast(uint)(12 + 8 + text.length + 8 + bin.length))[];
    out_ ~= nativeToLittleEndian(cast(uint) text.length)[];
    out_ ~= cast(ubyte[]) "JSON";
    out_ ~= text;
    out_ ~= nativeToLittleEndian(cast(uint) bin.length)[];
    out_ ~= cast(ubyte[]) "BIN\0";
    out_ ~= bin;
    write(path, out_);
}

/// Native "save as" dialog defaulting to `dir`/`name` with extension `ext`
/// (including the dot). Returns null on cancel or when no dialog exists.
string chooseSaveFile(string dir, string name, string ext, string title)
{
    name = setExtension(name, ext);
    string result;
    version (OSX)
    {
        auto r = execute([
            "osascript", "-e", `tell application "System Events" to activate`,
            "-e", `set f to choose file name with prompt "` ~ title
                  ~ `" default name "` ~ name
                  ~ `" default location (POSIX file "` ~ dir ~ `")`,
            "-e", `return POSIX path of f`]);
        if (r.status == 0) result = strip(r.output);
    }
    else version (Windows)
    {
        auto r = execute(["powershell.exe", "-NoProfile", "-STA", "-Command",
            `Add-Type -AssemblyName System.Windows.Forms; ` ~
            `$d = New-Object System.Windows.Forms.SaveFileDialog; ` ~
            `$d.Filter = '*` ~ ext ~ `|*` ~ ext ~ `'; $d.InitialDirectory = '` ~ dir ~
            `'; $d.FileName = '` ~ name ~ `'; ` ~
            `if ($d.ShowDialog() -eq 'OK') { Write-Output $d.FileName }`]);
        if (r.status == 0) result = strip(r.output);
    }
    else
    {
        auto r = execute(["zenity", "--file-selection", "--save",
                          "--confirm-overwrite", "--title=" ~ title,
                          "--filename=" ~ buildPath(dir, name)]);
        if (r.status == 0) result = strip(r.output);
    }
    if (!result.length) return null;
    return result.length >= ext.length && result[$ - ext.length .. $] == ext
        ? result : setExtension(result, ext);
}

string chooseSaveGlb(string dir, string name)
{
    return chooseSaveFile(dir, name, ".glb", "Export GLB");
}
