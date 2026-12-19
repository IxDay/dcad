/**
 * Named surface materials for parts.
 *
 * A part may carry a `material` string (NamedPart.material in a project).
 * It is either a preset name or a "#rrggbb" colour. The viewport and the GLB
 * export both resolve it here, so what you see is what is exported.
 */
module gui.materials;

import std.string : strip, toLower;
import std.conv : to;

/// sRGB colour of a material, or false when `name` is empty or unknown.
bool materialColor(string name, out double[3] rgb)
{
    name = name.strip.toLower;
    if (name.length == 0) return false;
    if (name[0] == '#' && name.length == 7)
    {
        try
        {
            foreach (k; 0 .. 3)
                rgb[k] = name[1 + 2 * k .. 3 + 2 * k].to!int(16) / 255.0;
            return true;
        }
        catch (Exception)
            return false;
    }
    switch (name)
    {
        case "concrete":
            rgb = [0.62, 0.62, 0.60]; return true;
        case "bitumen": case "damp-proof": case "dpc": case "membrane":
            rgb = [0.12, 0.12, 0.13]; return true;
        case "wood": case "timber": case "douglas":
            // Same colour as the viewport's default surface (viewport.d
            // defaultBase), so unspecified and "wood" parts look alike.
            rgb = [0.972, 0.812, 0.580]; return true;
        case "pine": case "light-wood":
            rgb = [0.91, 0.76, 0.55]; return true;
        case "steel": case "metal":
            rgb = [0.60, 0.64, 0.68]; return true;
        case "brick":
            rgb = [0.65, 0.30, 0.22]; return true;
        case "glass":
            rgb = [0.70, 0.85, 0.90]; return true;
        case "insulation":
            rgb = [0.95, 0.85, 0.35]; return true;
        case "plaster": case "white":
            rgb = [0.93, 0.93, 0.91]; return true;
        default:
            return false;
    }
}

unittest
{
    double[3] c;
    assert(materialColor("Concrete", c));
    assert(materialColor("#ff0000", c) && c[0] == 1.0 && c[1] == 0.0);
    assert(!materialColor("", c));
    assert(!materialColor("nonsense", c));
}
