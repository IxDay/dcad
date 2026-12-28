/**
 * Minimal PNG writer (8-bit RGB, no interlace) for `--screenshot`.
 */
module gui.png;

import std.bitmanip : nativeToBigEndian;
import std.digest.crc : crc32Of;
import std.file : write;
import std.zlib : compress;

private ubyte[] chunk(string type, const(ubyte)[] data)
{
    ubyte[] body_ = cast(ubyte[]) type.dup ~ data.dup;
    ubyte[] out_ = nativeToBigEndian(cast(uint) data.length).dup;
    out_ ~= body_;
    auto crc = crc32Of(body_);
    out_ ~= cast(ubyte)(crc[3]);
    out_ ~= cast(ubyte)(crc[2]);
    out_ ~= cast(ubyte)(crc[1]);
    out_ ~= cast(ubyte)(crc[0]);
    return out_;
}

/// `rgba` is width*height*4 bytes, first row at the TOP.
void writePng(string path, const(ubyte)[] rgba, uint width, uint height)
{
    ubyte[] raw;
    raw.reserve((width * 3 + 1) * height);
    foreach (y; 0 .. height)
    {
        raw ~= 0;                                   // filter: none
        foreach (x; 0 .. width)
        {
            immutable i = (y * width + x) * 4;
            raw ~= rgba[i];
            raw ~= rgba[i + 1];
            raw ~= rgba[i + 2];
        }
    }
    ubyte[] header = nativeToBigEndian(width).dup;
    header ~= nativeToBigEndian(height).dup;
    header ~= [cast(ubyte) 8, 2, 0, 0, 0];          // 8 bit, RGB
    ubyte[] png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    png ~= chunk("IHDR", header);
    png ~= chunk("IDAT", cast(const(ubyte)[]) compress(raw, 6));
    png ~= chunk("IEND", null);
    write(path, png);
}
