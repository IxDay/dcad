/**
 * Text extraction for the SVG preview.
 *
 * The rasteriser draws shapes only, so `<text>` elements are read here and
 * painted by the GUI on top of the image. Only presentation attributes are
 * understood (font-size, fill, x, y, text-anchor, stroke): that is what the
 * SVG report writes.
 */
module gui.svg_preview;

import std.array : replace;
import std.conv : to;
import std.regex : ctRegex, matchAll, regex;
import std.string : strip;

struct SvgText
{
    double x = 0;
    double y = 0;
    double size = 16;
    float[3] color = [0, 0, 0];
    int anchor;          // 0 start, 1 middle, 2 end
    bool halo;           // white outline behind the text
    string text;
}

private string unescape(string s)
{
    return s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"")
            .replace("&apos;", "'").replace("&amp;", "&");
}

private float[3] parseColor(string value)
{
    value = value.strip;
    if (value.length == 7 && value[0] == '#')
        return [to!int(value[1 .. 3], 16) / 255.0f,
                to!int(value[3 .. 5], 16) / 255.0f,
                to!int(value[5 .. 7], 16) / 255.0f];
    if (value.length == 4 && value[0] == '#')
        return [to!int(value[1 .. 2], 16) / 15.0f,
                to!int(value[2 .. 3], 16) / 15.0f,
                to!int(value[3 .. 4], 16) / 15.0f];
    return [0, 0, 0];
}

SvgText[] parseSvgTexts(string svg)
{
    SvgText[] result;
    auto element = regex(`<text\b([^>]*)>(.*?)</text>`, "s");
    auto attribute = regex(`([A-Za-z][A-Za-z0-9_:-]*)\s*=\s*"([^"]*)"`);
    foreach (m; matchAll(svg, element))
    {
        SvgText t;
        t.text = unescape(m[2].strip);
        if (t.text.length == 0) continue;
        foreach (a; matchAll(m[1], attribute))
        {
            try
            {
                switch (a[1])
                {
                    case "x": t.x = to!double(a[2]); break;
                    case "y": t.y = to!double(a[2]); break;
                    case "font-size": t.size = to!double(a[2]); break;
                    case "fill": t.color = parseColor(a[2]); break;
                    case "text-anchor":
                        t.anchor = a[2] == "middle" ? 1 : a[2] == "end" ? 2 : 0;
                        break;
                    case "stroke": t.halo = a[2] == "#fff" || a[2] == "#ffffff"; break;
                    default: break;
                }
            }
            catch (Exception) {}
        }
        result ~= t;
    }
    return result;
}

unittest
{
    auto texts = parseSvgTexts(
        `<svg><text x="10" y="20.5" font-size="30" fill="#ff0000" `
        ~ `text-anchor="middle">A &amp; B</text><text x="1" y="2"></text></svg>`);
    assert(texts.length == 1);
    assert(texts[0].x == 10 && texts[0].y == 20.5 && texts[0].size == 30);
    assert(texts[0].color[0] == 1.0f && texts[0].anchor == 1);
    assert(texts[0].text == "A & B");
}
