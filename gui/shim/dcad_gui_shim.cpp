/*
 * dcad GUI shim -- extern "C" wrappers around Dear ImGui (docking branch),
 * its GLFW/OpenGL3 backends, ImGuiColorTextEdit, and OCCT mesh extraction.
 *
 * Dear ImGui and TextEditor are C++ APIs, so -- exactly as with OCCT in the
 * core library -- D cannot call them directly. Every function here has a
 * plain C signature; all C++ types stay inside this translation unit.
 */
#include <cstdint>
#include <cmath>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <sstream>
#include <string>
#include <vector>
#include <unordered_map>
#include <algorithm>

#ifdef _WIN32
// The Windows SDK's GL/gl.h relies on WINGDIAPI/APIENTRY from windows.h.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif
#ifdef __APPLE__
#define GL_SILENCE_DEPRECATION
#include <OpenGL/gl.h>
#else
#include <GL/gl.h>
#endif
#ifdef _WIN32
// The Windows SDK ships OpenGL 1.1 headers; ImGui's embedded loader provides
// the rest, but GL_CLAMP_TO_EDGE is needed by the icon texture code here.
#ifndef GL_CLAMP_TO_EDGE
#define GL_CLAMP_TO_EDGE 0x812F
#endif
#endif
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"
#define NANOSVG_IMPLEMENTATION
#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvg.h"
#include "nanosvgrast.h"

#include "imgui.h"
#include "imgui_internal.h"
#include "backends/imgui_impl_glfw.h"
#include "backends/imgui_impl_opengl3.h"
#include "TextEditor.h"

struct GLFWwindow;

/* --------------------------------------------------------------------------
 * ImGui lifecycle
 * -------------------------------------------------------------------------- */

// Set by the D host before dcad_gui_init(). Release archives keep the GUI
// assets beside the binary; source checkouts keep them under gui/assets.
static std::string g_resourceRoot;

// GLFW reports window sizes in screen points but ImGui works in framebuffer
// pixels. On HiDPI displays the D host multiplies every fixed layout value by
// this factor; the shim scales fonts, style metrics and icon buttons to match.
static float g_uiScale = 1.0f;
static bool g_forceDefaultFont = false;

static void loadGuiFont(ImGuiIO& io);

extern "C" void dcad_gui_set_resource_root(const char* root)
{
    g_resourceRoot = root ? root : "";
}

/// Windows lies about window sizes until the process declares DPI awareness.
/// GLFW does this itself on recent versions, but doing it before glfwInit()
/// makes the framebuffer/window ratio reliable on every supported Windows
/// build. The loader is dynamic so no extra import library is needed.
extern "C" void dcad_gui_enable_dpi_awareness(void)
{
#ifdef _WIN32
    HMODULE user32 = ::LoadLibraryA("user32.dll");
    if (!user32) return;
    using SetContextFn = BOOL(WINAPI*)(void*);
    auto setContext = reinterpret_cast<SetContextFn>(
        ::GetProcAddress(user32, "SetProcessDpiAwarenessContext"));
    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == -4.
    if (setContext)
        setContext(reinterpret_cast<void*>(static_cast<intptr_t>(-4)));
    ::FreeLibrary(user32);
#endif
}

extern "C" void dcad_gui_set_scale(float scale)
{
    float clamped = scale > 0.25f ? (scale < 4.0f ? scale : 4.0f) : 0.25f;
    if (std::fabs(clamped - g_uiScale) < 0.001f) return;
    g_uiScale = clamped;

    // A scale change after startup (dragging the window to another monitor)
    // needs a font atlas at the new pixel size. The OpenGL backend rebuilds
    // its texture on the next frame; D reapplies the scaled style separately.
    if (ImGui::GetCurrentContext() != nullptr)
    {
        ImGuiIO& io = ImGui::GetIO();
        io.Fonts->Clear();
        loadGuiFont(io);
        // This backend has ImGuiBackendFlags_RendererHasTextures, so it
        // recreates font textures from the rebuilt atlas on the next frame.
    }
}

extern "C" float dcad_gui_scale(void)
{
    return g_uiScale;
}

/// Headless regression check: build the fallback font at a non-default scale
/// and pump enough frames to trigger ImGui's frame-2 font heuristic check.
/// No GLFW window or renderer is needed, so the acceptance suite can call it.
extern "C" int dcad_gui_font_selftest(void)
{
    std::string savedRoot = g_resourceRoot;
    float savedScale = g_uiScale;
    bool savedForce = g_forceDefaultFont;
    g_resourceRoot = "dcad-missing-assets";
    g_forceDefaultFont = true;
    g_uiScale = 1.5f;
    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize = ImVec2(800.0f, 600.0f);
    io.DisplayFramebufferScale = ImVec2(1.0f, 1.0f);
    io.DeltaTime = 1.0f / 60.0f;
    // As in the OpenGL backend, let ImGui build the atlas lazily on frame 1.
    io.BackendFlags |= ImGuiBackendFlags_RendererHasTextures;
    loadGuiFont(io);
    // GLFW updates the framebuffer scale on the first backend frame. On a
    // high-DPI display that changes the heuristic that used to assert.
    io.DisplayFramebufferScale = ImVec2(1.5f, 1.5f);
    for (int frame = 0; frame < 6; frame++)
    {
        ImGui::NewFrame();
        ImGui::Begin("font selftest");
        ImGui::Text("Aa");
        ImGui::End();
        ImGui::EndFrame();
    }
    ImGui::DestroyContext();
    g_resourceRoot = savedRoot;
    g_forceDefaultFont = savedForce;
    g_uiScale = savedScale;
    return 1;
}

static bool fileExists(const std::string& path)
{
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    std::fclose(f);
    return true;
}

/// Resolve a path relative to the resource root, with legacy cwd fallbacks.
static std::string findAsset(const std::string& relative)
{
    std::vector<std::string> candidates;
    if (!g_resourceRoot.empty())
    {
        candidates.push_back(g_resourceRoot + "/" + relative);
        candidates.push_back(g_resourceRoot + "/gui/" + relative);
    }
    candidates.push_back(relative);
    candidates.push_back("gui/" + relative);
    for (const auto& candidate : candidates)
        if (fileExists(candidate)) return candidate;
    return candidates.empty() ? std::string() : candidates.front();
}

static ImFont* addFontFromAsset(ImGuiIO& io, const char* path, float size,
                                const ImWchar* ranges)
{
    FILE* f = std::fopen(path, "rb");
    if (!f) return nullptr;
    std::fclose(f);
    return io.Fonts->AddFontFromFileTTF(path, size, nullptr, ranges);
}

static void loadGuiFont(ImGuiIO& io)
{
    // Text uses the monospace UI font; icons are PNG textures.
    static ImWchar textRange[] = {0x0020, 0x00FF, 0};

    char homeFont[1024] = {0};
    if (const char* home = std::getenv("HOME"))
        std::snprintf(homeFont, sizeof(homeFont),
                      "%s/Library/Fonts/mesloLGS_NF_regular.ttf", home);

    std::string bundledFont = findAsset("assets/MesloLGS_NF_Regular.ttf");
    bool haveTextFont = false;
    const char* textCandidates[] = {
        bundledFont.c_str(),
        homeFont,
    };
    if (!g_forceDefaultFont)
        for (const char* path : textCandidates)
        {
            if (!path || !*path) continue;
            if (addFontFromAsset(io, path, 15.0f * g_uiScale, textRange))
            {
                haveTextFont = true;
                break;
            }
        }
    if (!haveTextFont)
    {
        // Do not use AddFontDefault(): its bitmap/vector heuristic compares
        // state at load time with state on frame 2 and asserts if the scale is
        // set before init. Choose the scalable fallback explicitly instead.
        std::fprintf(stderr,
                     "gui font not found: assets/MesloLGS_NF_Regular.ttf\n");
        ImFontConfig config;
        config.SizePixels = 15.0f * g_uiScale;
        io.Fonts->AddFontDefaultVector(&config);
    }
}

/* --------------------------------------------------------------------------
 * Icon textures. These PNGs are rasterised from VS Code's own assets (the
 * theme-seti light file icons and codicons) by
 * gui/assets/extract-vscode-icons.swift. Keeping them as textures instead of
 * private-use font glyphs means the sidebar and toolbar look exactly like
 * VS Code, without depending on any locally installed font.
 * -------------------------------------------------------------------------- */

static std::unordered_map<std::string, ImTextureID> g_iconTextures;

extern "C" void* dcad_gui_icon(const char* name)
{
    if (!name || !*name) return nullptr;

    auto found = g_iconTextures.find(name);
    if (found != g_iconTextures.end())
        return reinterpret_cast<void*>(found->second);

    std::string path = findAsset(std::string("assets/icons/") + name + ".png");

    int width = 0, height = 0, channels = 0;
    unsigned char* pixels = stbi_load(path.c_str(), &width, &height, &channels, 4);
    if (!pixels)
    {
        std::fprintf(stderr, "gui icon not found: %s\n", path.c_str());
        g_iconTextures[name] = 0;
        return nullptr;
    }

    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0,
                 GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    glBindTexture(GL_TEXTURE_2D, 0);
    stbi_image_free(pixels);

    ImTextureID id = static_cast<ImTextureID>(texture);
    g_iconTextures[name] = id;
    return reinterpret_cast<void*>(id);
}

static void releaseIcons()
{
    for (const auto& entry : g_iconTextures)
    {
        GLuint texture = static_cast<GLuint>(entry.second);
        if (texture) glDeleteTextures(1, &texture);
    }
    g_iconTextures.clear();
}

extern "C" void dcad_gui_init(void* window, const char* glslVersion)
{
    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
    io.ConfigFlags |= ImGuiConfigFlags_DockingEnable;
    // dcad positions every pane explicitly each frame, so ImGui's layout cache
    // is unnecessary. Disabling it also stops ImGui from writing imgui.ini into
    // the working directory, which may be the signed .app bundle and would
    // invalidate its code signature after the first launch.
    io.IniFilename = nullptr;
    loadGuiFont(io);

    ImGui_ImplGlfw_InitForOpenGL(static_cast<GLFWwindow*>(window), true);
    ImGui_ImplOpenGL3_Init(glslVersion ? glslVersion : "#version 150");
}

/* --------------------------------------------------------------------------
 * The user's Visual Studio Code theme: Base16 Default Light, translated to
 * ImGui. Sidebar background uses the user's #f9f9f9 override.
 * -------------------------------------------------------------------------- */

static ImVec4 broc(unsigned int rgb, float a = 1.0f)
{
    return ImVec4(static_cast<float>((rgb >> 16) & 0xFF) / 255.0f,
                  static_cast<float>((rgb >> 8) & 0xFF) / 255.0f,
                  static_cast<float>(rgb & 0xFF) / 255.0f, a);
}

// "More pastel": move a colourful colour `amount` of the way to white. Greys
// (text, borders, backgrounds) are left alone so contrast does not drop.
static void pastelize(float& r, float& g, float& b, float amount)
{
    const float hi = r > g ? (r > b ? r : b) : (g > b ? g : b);
    const float lo = r < g ? (r < b ? r : b) : (g < b ? g : b);
    if (hi - lo < 0.10f) return;
    r += (1.0f - r) * amount;
    g += (1.0f - g) * amount;
    b += (1.0f - b) * amount;
}

extern "C" void dcad_gui_apply_light_theme(void)
{
    ImGui::StyleColorsLight();
    ImGuiStyle& s = ImGui::GetStyle();

    // VS Code / Base16: small radii, thin borders, compact controls.
    s.WindowRounding = 2.0f;
    s.ChildRounding = 2.0f;
    s.PopupRounding = 3.0f;
    s.FrameRounding = 2.0f;
    s.ScrollbarRounding = 2.0f;
    s.GrabRounding = 2.0f;
    s.TabRounding = 2.0f;
    s.TabBarOverlineSize = 3.0f;

    s.WindowPadding = ImVec2(10, 8);
    s.FramePadding = ImVec2(8, 4);
    s.ItemSpacing = ImVec2(6, 4);
    s.ItemInnerSpacing = ImVec2(6, 4);
    s.IndentSpacing = 16.0f;
    s.ScrollbarSize = 12.0f;
    s.GrabMinSize = 10.0f;
    s.WindowBorderSize = 1.0f;
    s.FrameBorderSize = 1.0f;
    s.PopupBorderSize = 1.0f;

    // Base16 Default Light, with the user's sideBar.background override.
    ImVec4* c = s.Colors;
    c[ImGuiCol_Text]                   = broc(0x383838);
    c[ImGuiCol_TextDisabled]           = broc(0xb8b8b8);
    c[ImGuiCol_WindowBg]               = broc(0xf8f8f8);
    c[ImGuiCol_ChildBg]                = broc(0xf9f9f9);
    c[ImGuiCol_PopupBg]                = broc(0xf8f8f8);
    c[ImGuiCol_Border]                 = broc(0xe8e8e8);
    c[ImGuiCol_BorderShadow]           = broc(0x000000, 0.04f);
    c[ImGuiCol_FrameBg]                = broc(0xf8f8f8);
    c[ImGuiCol_FrameBgHovered]         = broc(0xe8e8e8);
    c[ImGuiCol_FrameBgActive]          = broc(0xd8d8d8);
    c[ImGuiCol_TitleBg]                = broc(0xe8e8e8);
    c[ImGuiCol_TitleBgActive]          = broc(0xd8d8d8);
    c[ImGuiCol_TitleBgCollapsed]       = broc(0xe8e8e8);
    c[ImGuiCol_MenuBarBg]              = broc(0xf8f8f8);
    c[ImGuiCol_ScrollbarBg]            = broc(0xf8f8f8);
    c[ImGuiCol_ScrollbarGrab]          = broc(0xd8d8d8);
    c[ImGuiCol_ScrollbarGrabHovered]   = broc(0xb8b8b8);
    c[ImGuiCol_ScrollbarGrabActive]    = broc(0x585858);
    c[ImGuiCol_CheckMark]              = broc(0x7cafc2);
    c[ImGuiCol_SliderGrab]             = broc(0x7cafc2);
    c[ImGuiCol_SliderGrabActive]       = broc(0x585858);
    c[ImGuiCol_Button]                 = broc(0x7cafc2);
    c[ImGuiCol_ButtonHovered]          = broc(0xd8d8d8);
    c[ImGuiCol_ButtonActive]           = broc(0xb8b8b8);
    c[ImGuiCol_Header]                 = broc(0xe8e8e8);
    c[ImGuiCol_HeaderHovered]          = broc(0xd8d8d8);
    c[ImGuiCol_HeaderActive]           = broc(0x7cafc2, 0.45f);
    c[ImGuiCol_Separator]              = broc(0xe8e8e8);
    c[ImGuiCol_SeparatorHovered]       = broc(0x7cafc2);
    c[ImGuiCol_SeparatorActive]        = broc(0x585858);
    c[ImGuiCol_ResizeGrip]             = broc(0xd8d8d8);
    c[ImGuiCol_ResizeGripHovered]      = broc(0x7cafc2);
    c[ImGuiCol_ResizeGripActive]       = broc(0x585858);
    c[ImGuiCol_Tab]                    = broc(0xe8e8e8);
    c[ImGuiCol_TabHovered]             = broc(0xd8d8d8);
    c[ImGuiCol_TabSelected]            = broc(0x7cafc2, 0.75f);
    c[ImGuiCol_TabSelectedOverline]    = broc(0x7cafc2);
    c[ImGuiCol_TabDimmed]              = broc(0xf0f0f0);
    c[ImGuiCol_TabDimmedSelected]      = broc(0x7cafc2, 0.45f);
    c[ImGuiCol_DockingPreview]         = broc(0x7cafc2, 0.4f);
    c[ImGuiCol_DockingEmptyBg]         = broc(0xf8f8f8);
    c[ImGuiCol_TableHeaderBg]          = broc(0xe8e8e8);
    c[ImGuiCol_TableBorderStrong]      = broc(0xd8d8d8);
    c[ImGuiCol_TableBorderLight]       = broc(0xe8e8e8);
    c[ImGuiCol_TableRowBg]             = broc(0xf8f8f8);
    c[ImGuiCol_TableRowBgAlt]          = broc(0xf0f0f0);
    c[ImGuiCol_TextSelectedBg]         = broc(0xd8d8d8);
    c[ImGuiCol_DragDropTarget]         = broc(0x7cafc2);
    c[ImGuiCol_NavCursor]              = broc(0x7cafc2);
    c[ImGuiCol_TextLink]               = broc(0x7cafc2);
    c[ImGuiCol_TreeLines]              = broc(0xd8d8d8);
    c[ImGuiCol_NavWindowingHighlight]  = broc(0x7cafc2, 0.6f);
    c[ImGuiCol_NavWindowingDimBg]      = broc(0x000000, 0.1f);
    c[ImGuiCol_ModalWindowDimBg]       = broc(0x000000, 0.25f);

    // Slightly more pastel palette (10 %): accents and tints only.
    for (int i = 0; i < ImGuiCol_COUNT; ++i)
        pastelize(c[i].x, c[i].y, c[i].z, 0.10f);

    // Keep ImGui's own text metrics in sync with the font loaded above. The
    // default is derived from the font's legacy size on the first frame, but
    // setting it explicitly avoids any heuristic depending on init order.
    s.FontSizeBase = 15.0f * g_uiScale;
    if (g_uiScale != 1.0f) s.ScaleAllSizes(g_uiScale);
}

/* --------------------------------------------------------------------------
 * Zed-like dark theme: near-black panes, cool grey chrome, blue-violet accent,
 * small radii and tight spacing.
 * -------------------------------------------------------------------------- */

extern "C" void dcad_gui_apply_zed_theme(void)
{
    ImGui::StyleColorsDark();
    ImGuiStyle& s = ImGui::GetStyle();

    s.WindowRounding = 8.0f;
    s.ChildRounding = 6.0f;
    s.PopupRounding = 6.0f;
    s.FrameRounding = 5.0f;
    s.ScrollbarRounding = 5.0f;
    s.GrabRounding = 4.0f;
    s.TabRounding = 5.0f;
    s.TabBarOverlineSize = 3.0f;

    s.WindowPadding = ImVec2(10, 8);
    s.FramePadding = ImVec2(8, 5);
    s.ItemSpacing = ImVec2(6, 4);
    s.ItemInnerSpacing = ImVec2(5, 3);
    s.IndentSpacing = 14.0f;
    s.ScrollbarSize = 10.0f;
    s.GrabMinSize = 10.0f;
    s.WindowBorderSize = 1.0f;
    s.FrameBorderSize = 0.0f;
    s.PopupBorderSize = 1.0f;

    ImVec4* c = s.Colors;
    c[ImGuiCol_Text]                   = broc(0xd6dade);
    c[ImGuiCol_TextDisabled]           = broc(0x7d858d);
    c[ImGuiCol_WindowBg]               = broc(0x1b1d1f);
    c[ImGuiCol_ChildBg]                = broc(0x202325);
    c[ImGuiCol_PopupBg]                = broc(0x25292d);
    c[ImGuiCol_Border]                 = broc(0x30363c);
    c[ImGuiCol_BorderShadow]           = broc(0x000000, 0.2f);
    c[ImGuiCol_FrameBg]                = broc(0x25292d);
    c[ImGuiCol_FrameBgHovered]         = broc(0x30363c);
    c[ImGuiCol_FrameBgActive]          = broc(0x3a424a);
    c[ImGuiCol_TitleBg]                = broc(0x202325);
    c[ImGuiCol_TitleBgActive]          = broc(0x25292d);
    c[ImGuiCol_TitleBgCollapsed]       = broc(0x202325);
    c[ImGuiCol_MenuBarBg]              = broc(0x202325);
    c[ImGuiCol_ScrollbarBg]            = broc(0x202325);
    c[ImGuiCol_ScrollbarGrab]          = broc(0x3a424a);
    c[ImGuiCol_ScrollbarGrabHovered]   = broc(0x4a5560);
    c[ImGuiCol_ScrollbarGrabActive]    = broc(0x5c6bc0);
    c[ImGuiCol_CheckMark]              = broc(0x8b9bff);
    c[ImGuiCol_SliderGrab]             = broc(0x8b9bff);
    c[ImGuiCol_SliderGrabActive]       = broc(0xa5b2ff);
    c[ImGuiCol_Button]                 = broc(0x262b30);
    c[ImGuiCol_ButtonHovered]          = broc(0x333b43);
    c[ImGuiCol_ButtonActive]           = broc(0x3d4752);
    c[ImGuiCol_Header]                 = broc(0x2b3137);
    c[ImGuiCol_HeaderHovered]          = broc(0x353d45);
    c[ImGuiCol_HeaderActive]           = broc(0x465263);
    c[ImGuiCol_Separator]              = broc(0x30363c);
    c[ImGuiCol_SeparatorHovered]       = broc(0x8b9bff);
    c[ImGuiCol_SeparatorActive]        = broc(0xa5b2ff);
    c[ImGuiCol_ResizeGrip]             = broc(0x3a424a);
    c[ImGuiCol_ResizeGripHovered]      = broc(0x8b9bff);
    c[ImGuiCol_ResizeGripActive]       = broc(0xa5b2ff);
    c[ImGuiCol_Tab]                    = broc(0x25292d);
    c[ImGuiCol_TabHovered]             = broc(0x353d45);
    c[ImGuiCol_TabSelected]            = broc(0x8b9bff, 0.45f);
    c[ImGuiCol_TabSelectedOverline]    = broc(0x8b9bff);
    c[ImGuiCol_TabDimmed]              = broc(0x202325);
    c[ImGuiCol_TabDimmedSelected]      = broc(0x8b9bff, 0.25f);
    c[ImGuiCol_DockingPreview]         = broc(0x8b9bff, 0.5f);
    c[ImGuiCol_DockingEmptyBg]         = broc(0x1b1d1f);
    c[ImGuiCol_TableHeaderBg]          = broc(0x25292d);
    c[ImGuiCol_TableBorderStrong]      = broc(0x30363c);
    c[ImGuiCol_TableBorderLight]       = broc(0x272c30);
    c[ImGuiCol_TableRowBg]             = broc(0x1b1d1f);
    c[ImGuiCol_TableRowBgAlt]          = broc(0x202325);
    c[ImGuiCol_TextSelectedBg]         = broc(0x4c6ef5, 0.35f);
    c[ImGuiCol_DragDropTarget]         = broc(0x8b9bff);
    c[ImGuiCol_NavCursor]              = broc(0x8b9bff);
    c[ImGuiCol_TextLink]               = broc(0x8b9bff);
    c[ImGuiCol_TreeLines]              = broc(0x30363c);
    c[ImGuiCol_NavWindowingHighlight]  = broc(0x8b9bff, 0.7f);
    c[ImGuiCol_NavWindowingDimBg]      = broc(0x000000, 0.4f);
    c[ImGuiCol_ModalWindowDimBg]       = broc(0x000000, 0.5f);

    if (g_uiScale != 1.0f) s.ScaleAllSizes(g_uiScale);
}

extern "C" void dcad_gui_shutdown(void)
{
    releaseIcons();
    ImGui_ImplOpenGL3_Shutdown();
    ImGui_ImplGlfw_Shutdown();
    ImGui::DestroyContext();
}

extern "C" void dcad_gui_new_frame(void)
{
    ImGui_ImplOpenGL3_NewFrame();
    ImGui_ImplGlfw_NewFrame();
    ImGui::NewFrame();
}

extern "C" void dcad_gui_render(void)
{
    ImGui::Render();
    ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
}

extern "C" void dcad_gui_dockspace(void)
{
    ImGui::DockSpaceOverViewport(0, ImGui::GetMainViewport(),
                                 ImGuiDockNodeFlags_PassthruCentralNode);
}

/* --------------------------------------------------------------------------
 * Windows and widgets
 * -------------------------------------------------------------------------- */

extern "C" int dcad_gui_begin(const char* name, int flags)
{
    return ImGui::Begin(name, nullptr, static_cast<ImGuiWindowFlags>(flags)) ? 1 : 0;
}

extern "C" void dcad_gui_end(void) { ImGui::End(); }

extern "C" void dcad_gui_set_next_window_pos(float x, float y, int cond)
{
    ImGui::SetNextWindowPos(ImVec2(x, y), static_cast<ImGuiCond>(cond));
}
extern "C" void dcad_gui_set_next_window_size(float w, float h, int cond)
{
    ImGui::SetNextWindowSize(ImVec2(w, h), static_cast<ImGuiCond>(cond));
}
extern "C" void dcad_gui_get_window_pos(float* x, float* y)
{
    ImVec2 p = ImGui::GetWindowPos(); *x = p.x; *y = p.y;
}
extern "C" void dcad_gui_get_window_size(float* w, float* h)
{
    ImVec2 s = ImGui::GetWindowSize(); *w = s.x; *h = s.y;
}
extern "C" void dcad_gui_get_cursor_screen_pos(float* x, float* y)
{
    ImVec2 p = ImGui::GetCursorScreenPos(); *x = p.x; *y = p.y;
}
extern "C" void dcad_gui_get_viewport_size(float* w, float* h)
{
    ImVec2 s = ImGui::GetMainViewport()->Size; *w = s.x; *h = s.y;
}
extern "C" int dcad_gui_is_window_hovered(void)
{
    return ImGui::IsWindowHovered() ? 1 : 0;
}
extern "C" int dcad_gui_is_window_focused(void)
{
    return ImGui::IsWindowFocused() ? 1 : 0;
}

extern "C" void dcad_gui_text(const char* text) { ImGui::TextUnformatted(text); }
extern "C" void dcad_gui_text_wrapped(const char* text) { ImGui::TextWrapped("%s", text); }
extern "C" void dcad_gui_text_colored(const char* text, float r, float g, float b, float a)
{
    ImGui::TextColored(ImVec4(r, g, b, a), "%s", text);
}
extern "C" void dcad_gui_text_wrapped_colored(const char* text, float r, float g, float b, float a)
{
    ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(r, g, b, a));
    ImGui::PushTextWrapPos(0.0f);
    ImGui::TextUnformatted(text ? text : "");
    ImGui::PopTextWrapPos();
    ImGui::PopStyleColor();
}

// A soft highlight that sweeps across the text and loops, the same shape as
// opencode's thinking shimmer: the head runs just ahead of the trailing band.
// The text itself stays put while a darker band travels over the glyphs. Used
// for the live "Thinking" heading, so each character is painted with the
// colour the sweep reaches at its column.
static float smoothStep01(float value)
{
    float v = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value);
    return v * v * v * (v * (v * 6.0f - 15.0f) + 10.0f);
}
static float shimmerCoast(float value)
{
    const float ramp = 0.2f;
    if (value < ramp) return (value * value) / (2.0f * ramp * (1.0f - ramp));
    if (value > 1.0f - ramp) return 1.0f - ((1.0f - value) * (1.0f - value)) / (2.0f * ramp * (1.0f - ramp));
    return (value - ramp * 0.5f) / (1.0f - ramp);
}
static float shimmerIntensity(float column, float front, float head, float tail)
{
    const float distance = front - column;
    return distance < 0.0f
        ? smoothStep01(1.0f + distance / head)
        : smoothStep01(1.0f - distance / tail);
}
static void drawShimmerText(ImFont* font, float size, const ImVec2& origin,
                            const char* text, float width, float r, float g,
                            float b, float peak, float a, float elapsed)
{
    float cell = font->CalcTextSizeA(size, FLT_MAX, 0.0f, "M").x;
    if (cell <= 0.0f) cell = size * 0.6f;
    const float columns = width / cell;

    // One loop every 1.2 s, matching opencode's text shimmer.
    float phase = elapsed / 1.2f;
    phase -= std::floor(phase);
    const float front = -4.0f + shimmerCoast(phase) * (columns + 22.0f);

    ImDrawList* draw = ImGui::GetWindowDrawList();
    const char* cursor = text;
    float x = origin.x;
    while (*cursor)
    {
        unsigned int codepoint = 0;
        const int length = ImTextCharFromUtf8(&codepoint, cursor, NULL);
        if (length <= 0) break;
        const char* next = cursor + length;
        const float advance = font->CalcTextSizeA(size, FLT_MAX, 0.0f, cursor, next).x;
        const float level = shimmerIntensity((x - origin.x) / cell, front, 4.0f, 18.0f);
        const ImU32 color = ImGui::GetColorU32(ImVec4(
            r + (peak - r) * level,
            g + (peak - g) * level,
            b + (peak - b) * level,
            a));
        draw->AddText(font, size, ImVec2(x, origin.y), color, cursor, next);
        x += advance;
        cursor = next;
    }
}
extern "C" void dcad_gui_text_shimmer(const char* text, float r, float g, float b,
                                      float peak, float a, float elapsed)
{
    if (text == NULL) text = "";

    ImFont* font = ImGui::GetFont();
    const float size = ImGui::GetFontSize();
    const ImVec2 start = ImGui::GetCursorScreenPos();
    const ImVec2 extent = font->CalcTextSizeA(size, FLT_MAX, 0.0f, text);
    const float width = extent.x > 1.0f ? extent.x : 1.0f;

    // Reserve the line so the transcript layout advances exactly as for
    // ordinary text, then paint the glyphs ourselves.
    ImGui::Dummy(ImVec2(width, extent.y > 0.0f ? extent.y : size));
    drawShimmerText(font, size, start, text, width, r, g, b, peak, a, elapsed);
}

// OpenCode's Soft Radar: a 5x5 grid whose lit head sweeps clockwise around
// each square ring with a fading trail, while the centre dot stays lit. Drawn
// in the warning amber the TUI uses for its thinking spinner.
extern "C" void dcad_gui_thinking_heading(const char* text, float r, float g,
                                          float b, float peak, float a,
                                          float elapsed)
{
    if (text == NULL) text = "";

    ImFont* font = ImGui::GetFont();
    const float size = ImGui::GetFontSize();
    const ImVec2 start = ImGui::GetCursorScreenPos();
    const ImVec2 extent = font->CalcTextSizeA(size, FLT_MAX, 0.0f, text);
    const float textWidth = extent.x > 0.0f ? extent.x : 0.0f;
    const float spinner = size;
    const float gap = size * 0.5f;
    const float height = extent.y > 0.0f ? extent.y : size;

    // Reserve the spinner and the label as one item so the transcript lays
    // out exactly like a normal line.
    ImGui::Dummy(ImVec2(spinner + gap + textWidth, height));

    ImDrawList* draw = ImGui::GetWindowDrawList();
    const ImVec2 center(start.x + spinner * 0.5f,
                        start.y + height * 0.5f);
    // 5 dots over the 16-unit viewBox: 3-unit pitch, 2-unit dots.
    const float pitch = spinner * 3.0f / 16.0f;
    const float half = spinner / 16.0f;
    const float rounding = half * 0.48f;

    // One loop every 1.8 s, like the radar's baked frames.
    float phase = elapsed / 1.8f;
    phase -= std::floor(phase);

    const float dim = 0.2f;
    for (int gy = -2; gy <= 2; ++gy)
    {
        for (int gx = -2; gx <= 2; ++gx)
        {
            float level;
            if (gx == 0 && gy == 0)
            {
                level = 0.55f; // the centre dot never animates
            }
            else
            {
                // Clockwise from 12 o'clock.
                float at = std::atan2((float) gx, -(float) gy) / 6.2831853f;
                at -= std::floor(at);
                float behind = phase - at;
                behind -= std::floor(behind);
                const float trail = 0.48f;
                if (behind < 0.035f)
                    level = 1.0f;
                else if (behind < trail)
                    level = 0.55f * smoothStep01(1.0f - (behind - 0.035f) / (trail - 0.035f));
                else
                    level = 0.0f;
            }

            const float opacity = a * (dim + (1.0f - dim) * level);
            const ImU32 color = ImGui::GetColorU32(
                ImVec4(0.96f, 0.62f, 0.04f, opacity));
            const ImVec2 pos(center.x + gx * pitch, center.y + gy * pitch);
            draw->AddRectFilled(ImVec2(pos.x - half, pos.y - half),
                                ImVec2(pos.x + half, pos.y + half),
                                color, rounding);
        }
    }

    drawShimmerText(font, size,
                    ImVec2(start.x + spinner + gap, start.y),
                    text, textWidth, r, g, b, peak, a, elapsed);
}

// Trim a single tail line to the available width, marking the cut with dots.
static std::string fitTailLine(ImFont* font, float size, float maxWidth,
                               const std::string& text)
{
    if (font->CalcTextSizeA(size, FLT_MAX, 0.0f, text.c_str()).x <= maxWidth)
        return text;

    const float suffixWidth =
        font->CalcTextSizeA(size, FLT_MAX, 0.0f, "...").x;
    std::string result = text;
    while (!result.empty())
    {
        result.pop_back();
        // Never leave half of a UTF-8 sequence behind.
        while (!result.empty() &&
               (static_cast<unsigned char>(result.back()) & 0xC0) == 0x80)
            result.pop_back();
        if (font->CalcTextSizeA(size, FLT_MAX, 0.0f, result.c_str()).x +
                suffixWidth <= maxWidth)
            break;
    }
    return result + "...";
}

// A fixed-height tail of the live thought: exactly `lineCount` text lines,
// newest at the bottom, each trimmed to one line. The reserved height never
// changes, so the transcript does not jump while the model streams.
extern "C" void dcad_gui_text_tail(const char* text, int lineCount, float r,
                                   float g, float b, float a)
{
    if (text == NULL) text = "";
    if (lineCount < 1) lineCount = 1;

    ImFont* font = ImGui::GetFont();
    const float size = ImGui::GetFontSize();
    const float lineHeight = ImGui::GetTextLineHeight();
    const float width = ImMax(1.0f, ImGui::GetContentRegionAvail().x);
    const ImVec2 start = ImGui::GetCursorScreenPos();

    ImGui::Dummy(ImVec2(width, lineHeight * lineCount));

    // Keep at most the newest `lineCount` non-empty lines.
    std::vector<std::string> lines;
    const char* cursor = text;
    while (*cursor)
    {
        const char* end = std::strchr(cursor, '\n');
        std::string line = end ? std::string(cursor, end) : std::string(cursor);
        if (!line.empty())
        {
            lines.push_back(line);
            if ((int) lines.size() > lineCount) lines.erase(lines.begin());
        }
        if (!end) break;
        cursor = end + 1;
    }

    ImDrawList* draw = ImGui::GetWindowDrawList();
    const float firstY = start.y + lineHeight * (lineCount - (int) lines.size());
    for (int index = 0; index < (int) lines.size(); ++index)
    {
        const std::string fitted =
            fitTailLine(font, size, width, lines[(size_t) index]);
        draw->AddText(font, size,
                      ImVec2(start.x, firstY + lineHeight * (float) index),
                      ImGui::GetColorU32(ImVec4(r, g, b, a)),
                      fitted.c_str());
    }
}

// Read-only, word-wrapped text that behaves like a real text field: drag to
// select, Ctrl/Cmd+C to copy, Ctrl/Cmd+A to select all. The height is derived
// from the wrapped layout, and the input's own scrollbar is collapsed to zero
// width so a message never shows a second scrollbar inside the transcript.
extern "C" void dcad_gui_text_selectable(const char* id, const char* text,
                                         float r, float g, float b, float a)
{
    if (text == NULL)
        text = "";

    ImGuiStyle& style = ImGui::GetStyle();
    ImGuiContext& ctx = *GImGui;

    // Keep the transcript's flat look: no frame or child border, no horizontal
    // padding, and the message's own role colour.
    ImGui::PushStyleColor(ImGuiCol_FrameBg, ImVec4(0, 0, 0, 0));
    ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0, 0, 0, 0));
    ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(r, g, b, a));
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(0.0f, 0.0f));
    ImGui::PushStyleVar(ImGuiStyleVar_FrameBorderSize, 0.0f);
    ImGui::PushStyleVar(ImGuiStyleVar_ChildBorderSize, 0.0f);
    // InputTextMultiline hosts its text in a child window. A zero scrollbar
    // width removes that child's scrollbar without disabling wheel scrolling,
    // and keeps the wrap width used below identical to the widget's own.
    ImGui::PushStyleVar(ImGuiStyleVar_ScrollbarSize, 0.0f);

    const float wrap_width = ImMax(1.0f, ImGui::GetContentRegionAvail().x);
    // Match InputText's own word-wrap mode (it keeps blanks) so the derived
    // height produces exactly the same number of visual lines.
    const ImVec2 text_size = ImFontCalcTextSizeEx(ctx.Font, ctx.FontSize, FLT_MAX,
        wrap_width, text, NULL, NULL, NULL, NULL,
        ImDrawTextFlags_WrapKeepBlanks);
    // InputTextLineIndexBuild() counts the empty line after a trailing '\n'
    // (transcript messages end with one), while CalcTextSize() does not.
    const size_t text_len = strlen(text);
    float text_height = text_size.y;
    if (text_len > 0 && text[text_len - 1] == '\n')
        text_height += ctx.FontSize;
    const ImVec2 size(0.0f, text_height + style.FramePadding.y * 2.0f + 2.0f);

    ImGui::InputTextMultiline(id, const_cast<char*>(text), text_len + 1,
                              size, ImGuiInputTextFlags_ReadOnly |
                                    ImGuiInputTextFlags_WordWrap |
                                    ImGuiInputTextFlags_NoHorizontalScroll);
    ImGui::PopStyleVar(4);
    ImGui::PopStyleColor(3);
}
// Right-aligned action on a transcript step's line: a clickable label and a
// small dim hint, drawn at height `y` (the top of the step's text) so they sit
// on the same line as the step. The layout cursor is left where it was.
extern "C" int dcad_gui_step_actions(const char* id, float y, const char* label,
                                     const char* hint)
{
    const ImVec2 restore = ImGui::GetCursorScreenPos();
    const float lineH = ImGui::GetTextLineHeight();
    const ImVec2 labelSize = ImGui::CalcTextSize(label);
    const float hintFont = ImGui::GetFontSize() * 0.78f;
    ImGui::PushFont(nullptr, hintFont);
    const ImVec2 hintSize = ImGui::CalcTextSize(hint);
    const float hintH = ImGui::GetTextLineHeight();
    ImGui::PopFont();
    const float gap = 10.0f * g_uiScale;
    const float right = restore.x + ImGui::GetContentRegionAvail().x;
    const float x0 = right - (labelSize.x + gap + hintSize.x);

    // Hit-test a rectangle without moving the layout cursor: moving it with
    // SetCursorScreenPos trips ImGui's "cursor used to extend boundaries"
    // assertion when the window ends right after a step.
    ImGuiWindow* window = ImGui::GetCurrentWindow();
    const ImGuiID buttonId = window->GetID(id);
    const ImRect bb(ImVec2(x0, y), ImVec2(x0 + labelSize.x, y + lineH));
    bool hovered = false, held = false, clicked = false;
    if (ImGui::ItemAdd(bb, buttonId))
        clicked = ImGui::ButtonBehavior(bb, buttonId, &hovered, &held);
    ImDrawList* draw = ImGui::GetWindowDrawList();
    draw->AddText(ImVec2(x0, y),
                  ImGui::GetColorU32(hovered ? ImVec4(0.18f, 0.18f, 0.18f, 1.0f)
                                             : ImVec4(0.45f, 0.45f, 0.45f, 1.0f)),
                  label);
    ImGui::PushFont(nullptr, hintFont);
    draw->AddText(ImVec2(x0 + labelSize.x + gap, y + (lineH - hintH) * 0.5f),
                  ImGui::GetColorU32(ImVec4(0.70f, 0.70f, 0.70f, 1.0f)), hint);
    ImGui::PopFont();
    return clicked ? 1 : 0;
}
extern "C" void dcad_gui_overlay_text(float x, float y, const char* text,
                                       float r, float g, float b, float a)
{
    ImDrawList* draw = ImGui::GetWindowDrawList();
    const ImVec2 pos(x, y);
    const ImVec2 size = ImGui::CalcTextSize(text);
    draw->AddRectFilled(ImVec2(pos.x - 2.0f, pos.y - 1.0f),
                        ImVec2(pos.x + size.x + 2.0f, pos.y + size.y + 1.0f),
                        ImGui::GetColorU32(ImVec4(0.98f, 0.98f, 0.98f, 0.78f)),
                        2.0f);
    draw->AddText(pos, ImGui::GetColorU32(ImVec4(r, g, b, a)), text);
}
extern "C" void dcad_gui_overlay_line(float x0, float y0, float x1, float y1,
                                      float r, float g, float b, float a,
                                      float thickness)
{
    ImGui::GetWindowDrawList()->AddLine(
        ImVec2(x0, y0), ImVec2(x1, y1),
        ImGui::GetColorU32(ImVec4(r, g, b, a)), thickness);
}
extern "C" int dcad_gui_button(const char* label)
{
    // Base16 Light button.foreground is #181818 on the blue button background.
    ImGui::PushStyleColor(ImGuiCol_Text, broc(0x181818));
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding,
                        ImVec2(8 * g_uiScale, 4 * g_uiScale));
    ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 2.0f);
    bool pressed = ImGui::Button(label);
    ImGui::PopStyleVar(2);
    ImGui::PopStyleColor();
    return pressed ? 1 : 0;
}
extern "C" void dcad_gui_set_item_tooltip(const char* text)
{
    if (text && ImGui::IsItemHovered())
        ImGui::SetTooltip("%s", text);
}
extern "C" void dcad_gui_same_line(void) { ImGui::SameLine(); }
extern "C" void dcad_gui_align_text_to_frame_padding(void)
{
    ImGui::AlignTextToFramePadding();
}
extern "C" float dcad_gui_content_region_avail_x(void)
{
    return ImGui::GetContentRegionAvail().x;
}
extern "C" void dcad_gui_progress_bar(float fraction, float w, float h,
                                      const char* overlay)
{
    ImGui::ProgressBar(fraction < 0.0f ? 0.0f : fraction > 1.0f ? 1.0f : fraction,
                       ImVec2(w, h), overlay);
}
// Progress bar with its label centred on the whole bar (not on the fill).
extern "C" void dcad_gui_progress_bar_follow(float fraction, float w, float h,
                                             const char* label)
{
    fraction = fraction < 0.0f ? 0.0f : fraction > 1.0f ? 1.0f : fraction;
    ImGui::ProgressBar(fraction, ImVec2(w, h), "");
    if (!label || !*label) return;
    const ImVec2 mn = ImGui::GetItemRectMin();
    const ImVec2 mx = ImGui::GetItemRectMax();
    const ImVec2 ts = ImGui::CalcTextSize(label);
    const float x = mn.x + ((mx.x - mn.x) - ts.x) * 0.5f;
    const float y = mn.y + ((mx.y - mn.y) - ts.y) * 0.5f;
    ImGui::GetWindowDrawList()->AddText(ImVec2(x, y),
        ImGui::GetColorU32(ImGuiCol_Text), label);
}
// Draggable divider between two side-by-side panes. A tiny borderless window
// sits in the gap between them (nothing else underneath, so the panes never
// see the drag). Returns 1 while dragging; `*dx` is the mouse movement.
extern "C" int dcad_gui_splitter_handle(const char* id, float centerX,
                                        float h, float w, float* dx)
{
    ImGui::SetNextWindowPos(ImVec2(centerX - w * 0.5f, 0.0f), ImGuiCond_Always);
    ImGui::SetNextWindowSize(ImVec2(w, h), ImGuiCond_Always);
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0, 0));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0f);
    ImGui::Begin(id, nullptr,
        ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
        ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoScrollbar |
        ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoBackground |
        ImGuiWindowFlags_NoDocking | ImGuiWindowFlags_NoNav);
    ImGui::InvisibleButton("##grip", ImVec2(w, h));
    const bool hovered = ImGui::IsItemHovered();
    const bool active = ImGui::IsItemActive();
    if (hovered || active) ImGui::SetMouseCursor(ImGuiMouseCursor_ResizeEW);
    *dx = active ? ImGui::GetIO().MouseDelta.x : 0.0f;
    if (hovered || active)
    {
        // A thin accent line shows what can be dragged.
        const float x = centerX;
        ImGui::GetForegroundDrawList()->AddLine(
            ImVec2(x, 0.0f), ImVec2(x, h),
            ImGui::GetColorU32(active ? ImGuiCol_SeparatorActive
                                      : ImGuiCol_SeparatorHovered), 1.0f);
    }
    ImGui::End();
    ImGui::PopStyleVar(2);
    return active ? 1 : 0;
}

extern "C" void dcad_gui_separator(void) { ImGui::Separator(); }
extern "C" void dcad_gui_vertical_separator(void)
{
    ImGui::SeparatorEx(ImGuiSeparatorFlags_Vertical);
}
extern "C" void dcad_gui_spacing(void) { ImGui::Spacing(); }

extern "C" void dcad_gui_image(void* texID, float w, float h)
{
    // OpenGL FBO textures are bottom-up, ImGui's image UVs are top-down.
    // Flip V so the model is not displayed upside down.
    ImGui::Image(ImTextureRef(static_cast<ImTextureID>(reinterpret_cast<uintptr_t>(texID))),
                 ImVec2(w, h), ImVec2(0, 1), ImVec2(1, 0));
}

static ImTextureID iconTexture(void* texID)
{
    return static_cast<ImTextureID>(reinterpret_cast<uintptr_t>(texID));
}

extern "C" void dcad_gui_icon_image(void* texID, float w, float h)
{
    if (!texID) return;
    ImGui::Image(ImTextureRef(iconTexture(texID)), ImVec2(w, h));
}

extern "C" int dcad_gui_icon_button(const char* id, void* texID, float size)
{
    if (!texID) return dcad_gui_button(id);

    // VS Code toolbar buttons have no background at rest, only on hover.
    ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0, 0, 0, 0));
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, broc(0xd8d8d8));
    ImGui::PushStyleColor(ImGuiCol_ButtonActive, broc(0x7cafc2, 0.45f));
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding,
                        ImVec2(2 * g_uiScale, 2 * g_uiScale));
    bool pressed = ImGui::ImageButton(id, ImTextureRef(iconTexture(texID)),
                                      ImVec2(size, size));
    ImGui::PopStyleVar();
    ImGui::PopStyleColor(3);
    return pressed ? 1 : 0;
}

extern "C" int dcad_gui_toggle_icon_button(const char* id, void* texID,
                                            void* checkTex, float size, int active)
{
    bool pressed = dcad_gui_icon_button(id, texID, size) != 0;
    if (active && checkTex)
    {
        ImVec2 hi = ImGui::GetItemRectMax();
        float s = size * 0.42f;
        ImGui::GetWindowDrawList()->AddImage(
            ImTextureRef(iconTexture(checkTex)),
            ImVec2(hi.x - s - 1.0f, hi.y - s - 1.0f),
            ImVec2(hi.x - 1.0f, hi.y - 1.0f));
    }
    return pressed ? 1 : 0;
}

extern "C" void dcad_gui_set_cursor_screen_pos(float x, float y)
{
    ImGui::SetCursorScreenPos(ImVec2(x, y));
}

extern "C" int dcad_gui_invisible_button(const char* id, float w, float h)
{
    return ImGui::InvisibleButton(id, ImVec2(w, h)) ? 1 : 0;
}
extern "C" int dcad_gui_is_item_active(void) { return ImGui::IsItemActive() ? 1 : 0; }
extern "C" int dcad_gui_is_item_hovered(void) { return ImGui::IsItemHovered() ? 1 : 0; }
extern "C" void dcad_gui_set_keyboard_focus_here(void)
{
    ImGui::SetKeyboardFocusHere();
}

extern "C" int dcad_gui_begin_child(const char* id, float w, float h, int flags)
{
    return ImGui::BeginChild(id, ImVec2(w, h), static_cast<ImGuiChildFlags>(flags)) ? 1 : 0;
}
extern "C" void dcad_gui_end_child(void) { ImGui::EndChild(); }

extern "C" int dcad_gui_begin_tab_bar(const char* id, int flags)
{
    return ImGui::BeginTabBar(id, static_cast<ImGuiTabBarFlags>(flags)) ? 1 : 0;
}
extern "C" void dcad_gui_end_tab_bar(void) { ImGui::EndTabBar(); }
extern "C" int dcad_gui_begin_tab_item(const char* label, int flags)
{
    // No p_open: tabs are fixed Code/Agent views and cannot be closed.
    return ImGui::BeginTabItem(label, nullptr,
                               static_cast<ImGuiTabItemFlags>(flags)) ? 1 : 0;
}
extern "C" void dcad_gui_end_tab_item(void) { ImGui::EndTabItem(); }
extern "C" void dcad_gui_set_scroll_here_y(float alignment)
{
    ImGui::SetScrollHereY(alignment);
}

extern "C" int dcad_gui_tree_node(const char* label, int* open)
{
    ImGui::SetNextItemOpen(*open != 0, ImGuiCond_Always);
    bool isOpen = ImGui::TreeNodeEx(label,
        ImGuiTreeNodeFlags_OpenOnArrow | ImGuiTreeNodeFlags_SpanAvailWidth,
        "%s", label);
    *open = isOpen ? 1 : 0;
    return isOpen ? 1 : 0;
}
extern "C" void dcad_gui_tree_pop(void) { ImGui::TreePop(); }

// VS Code-style rows: the accordion arrow is drawn by TreeNodeEx, then the
// file icon and name are placed at the label position. The whole row remains
// clickable, so folders behave like real accordions.
// The row widgets draw an icon and a label after the clickable item. Those
// extra items would become "the last item", so context menus and drag and drop
// would only react over the text. Remember the row item and restore it.
struct LastItem
{
    ImGuiID id;
    ImGuiItemFlags flags;
    ImGuiItemStatusFlags status;
    ImRect rect;
};
static LastItem rememberLastItem()
{
    const ImGuiLastItemData& d = ImGui::GetCurrentContext()->LastItemData;
    return {d.ID, d.ItemFlags, d.StatusFlags, d.Rect};
}
static void restoreLastItem(const LastItem& r)
{
    ImGui::SetLastItemData(r.id, r.flags, r.status, r.rect);
}

// One-shot text colour for the label of the next tree/selectable icon row
// (Explorer git status colours). Cleared after use.
static bool g_nextLabelColorSet = false;
static ImVec4 g_nextLabelColor;
extern "C" void dcad_gui_set_next_label_color(float r, float g, float b)
{
    g_nextLabelColor = ImVec4(r, g, b, 1.0f);
    g_nextLabelColorSet = true;
}
// Explorer git colours come from the same Base16 palette as the editor's
// syntax colours (and the same pastel step): comment grey for ignored, string
// green for new files, number orange for modified, red for deleted/conflicts.
extern "C" void dcad_gui_set_next_label_palette(int kind)
{
    unsigned int rgb = 0;
    switch (kind)
    {
        case 1: rgb = 0xb8b8b8; break;   // ignored  (comment)
        case 2: rgb = 0xa1b56c; break;   // untracked / added (string)
        case 3: rgb = 0xdc9656; break;   // modified (number)
        case 4: rgb = 0xab4642; break;   // deleted / conflict (error)
        default: return;
    }
    float r = ((rgb >> 16) & 0xff) / 255.0f;
    float g = ((rgb >> 8) & 0xff) / 255.0f;
    float b = (rgb & 0xff) / 255.0f;
    pastelize(r, g, b, 0.10f);
    g_nextLabelColor = ImVec4(r, g, b, 1.0f);
    g_nextLabelColorSet = true;
}
static void labelText(const char* label)
{
    if (g_nextLabelColorSet)
    {
        ImGui::PushStyleColor(ImGuiCol_Text, g_nextLabelColor);
        ImGui::TextUnformatted(label);
        ImGui::PopStyleColor();
        g_nextLabelColorSet = false;
    }
    else
        ImGui::TextUnformatted(label);
}

extern "C" int dcad_gui_tree_node_icon(const char* id, const char* label,
                                       int* open, void* texID, float w, float h)
{
    ImGui::SetNextItemOpen(*open != 0, ImGuiCond_Always);
    bool isOpen = ImGui::TreeNodeEx(id,
        ImGuiTreeNodeFlags_OpenOnArrow | ImGuiTreeNodeFlags_SpanAvailWidth,
        "%s", "");
    *open = isOpen ? 1 : 0;
    const LastItem row = rememberLastItem();
    ImGui::SameLine(0, 2.0f * g_uiScale);
    ImGui::Image(texID, ImVec2(w, h));
    ImGui::SameLine(0, 4.0f * g_uiScale);
    labelText(label);
    // Later calls (context menu, drag and drop) address the whole row.
    restoreLastItem(row);
    return isOpen ? 1 : 0;
}

extern "C" int dcad_gui_selectable_icon(const char* id, const char* label,
                                        int selected, void* texID,
                                        float w, float h)
{
    bool clicked = ImGui::Selectable(id, selected != 0,
                                     ImGuiSelectableFlags_SpanAvailWidth);
    const LastItem row = rememberLastItem();
    // Selectable advances the cursor to the next line, but its hit box stays on
    // the row it consumed. SameLine restores both Y and the line metrics so
    // the icon and filename are drawn inside that same clickable row.
    ImGui::SameLine(0, ImGui::GetTreeNodeToLabelSpacing());
    ImGui::Image(texID, ImVec2(w, h));
    ImGui::SameLine(0, 4.0f * g_uiScale);
    labelText(label);
    restoreLastItem(row);
    return clicked ? 1 : 0;
}

extern "C" void dcad_gui_tree_gap(void)
{
    ImGui::Dummy(ImVec2(0.0f, 2.0f * g_uiScale));
}

// Right-click menu on the item just submitted: begin/end bracket the entries.
extern "C" int dcad_gui_begin_item_context(const char* id)
{
    return ImGui::BeginPopupContextItem(id) ? 1 : 0;
}
extern "C" void dcad_gui_end_popup(void) { ImGui::EndPopup(); }
extern "C" void dcad_gui_set_clipboard(const char* text)
{
    ImGui::SetClipboardText(text);
}

extern "C" int dcad_gui_selectable(const char* label, int selected)
{
    return ImGui::Selectable(label, selected != 0) ? 1 : 0;
}

extern "C" int dcad_gui_slider_float(const char* label, float* v, float vmin, float vmax)
{
    return ImGui::SliderFloat(label, v, vmin, vmax) ? 1 : 0;
}
extern "C" int dcad_gui_checkbox(const char* label, int* v)
{
    bool value = *v != 0;
    bool changed = ImGui::Checkbox(label, &value);
    *v = value ? 1 : 0;
    return changed ? 1 : 0;
}
extern "C" int dcad_gui_input_float(const char* label, float* v, float step)
{
    return ImGui::InputFloat(label, v, step, 0.0f, "%.2f") ? 1 : 0;
}
extern "C" int dcad_gui_input_int(const char* label, int* v, int step)
{
    return ImGui::InputInt(label, v, step) ? 1 : 0;
}
extern "C" int dcad_gui_input_text_multiline(const char* label, char* buf,
                                             int bufSize, float w, float h,
                                             int flags)
{
    return ImGui::InputTextMultiline(label, buf, static_cast<size_t>(bufSize),
                                     ImVec2(w, h),
                                     static_cast<ImGuiInputTextFlags>(flags)) ? 1 : 0;
}
extern "C" int dcad_gui_input_text_multiline_plain(const char* label, char* buf,
                                                    int bufSize, float w, float h,
                                                    int flags)
{
    // The Agent prompt is an OpenCode-style editor: no frame, no border, just
    // text and the caret. Keep the theme's selection/cursor colours so editing
    // still reads clearly against the pane background.
    ImGui::PushStyleVar(ImGuiStyleVar_FrameBorderSize, 0.0f);
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding,
                        ImVec2(4.0f * g_uiScale, 4.0f * g_uiScale));
    ImGui::PushStyleColor(ImGuiCol_FrameBg, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    ImGui::PushStyleColor(ImGuiCol_FrameBgHovered, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    ImGui::PushStyleColor(ImGuiCol_FrameBgActive, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    bool edited = ImGui::InputTextMultiline(label, buf,
                                            static_cast<size_t>(bufSize),
                                            ImVec2(w, h),
                                            static_cast<ImGuiInputTextFlags>(flags));
    ImGui::PopStyleColor(3);
    ImGui::PopStyleVar(2);
    return edited ? 1 : 0;
}

typedef int (*dcad_history_callback)(int key, char* buf, int bufSize,
                                     void* userData);
static dcad_history_callback g_dcad_history_callback = nullptr;
static void* g_dcad_history_user_data = nullptr;

// Multiline InputText cannot use ImGuiInputTextFlags_CallbackHistory (Dear
// ImGui asserts), so history navigation is driven from CallbackAlways. The
// callback runs before the edited text is committed, which lets it replace the
// buffer even while the widget owns the active text state.
static int dcad_history_trampoline(ImGuiInputTextCallbackData* data)
{
    if (g_dcad_history_callback == nullptr)
        return 0;
    ImGuiIO& io = ImGui::GetIO();
    // Ctrl+U (physical Ctrl, or Cmd on macOS) clears the whole prompt, like a
    // shell's kill-line. DeleteChars edits the live text state directly.
    if ((io.KeyCtrl || io.KeySuper) && !io.KeyAlt && !io.KeyShift &&
        ImGui::IsKeyPressed(ImGuiKey_U, false))
    {
        if (data->BufTextLen > 0)
            data->DeleteChars(0, data->BufTextLen);
        return 0;
    }
    if (io.KeyCtrl || io.KeyAlt || io.KeySuper || io.KeyShift)
        return 0;
    int key = 0;
    if (ImGui::IsKeyPressed(ImGuiKey_UpArrow, false))
        key = ImGuiKey_UpArrow;
    else if (ImGui::IsKeyPressed(ImGuiKey_DownArrow, false))
        key = ImGuiKey_DownArrow;
    if (key == 0)
        return 0;
    if (g_dcad_history_callback(key, data->Buf, data->BufSize,
                                g_dcad_history_user_data) == 0)
        return 0;
    data->BufDirty = true;
    data->BufTextLen = static_cast<int>(std::strlen(data->Buf));
    data->CursorPos = data->BufTextLen;
    data->SelectionStart = data->CursorPos;
    data->SelectionEnd = data->CursorPos;
    return 0;
}

extern "C" int dcad_gui_input_text_multiline_plain_history(
    const char* label, char* buf, int bufSize, float w, float h, int flags,
    dcad_history_callback callback, void* userData)
{
    if (callback == nullptr)
        return dcad_gui_input_text_multiline_plain(label, buf, bufSize, w, h,
                                                   flags);
    g_dcad_history_callback = callback;
    g_dcad_history_user_data = userData;
    ImGui::PushStyleVar(ImGuiStyleVar_FrameBorderSize, 0.0f);
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding,
                        ImVec2(4.0f * g_uiScale, 4.0f * g_uiScale));
    ImGui::PushStyleColor(ImGuiCol_FrameBg, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    ImGui::PushStyleColor(ImGuiCol_FrameBgHovered, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    ImGui::PushStyleColor(ImGuiCol_FrameBgActive, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
    bool edited = ImGui::InputTextMultiline(
        label, buf, static_cast<size_t>(bufSize), ImVec2(w, h),
        static_cast<ImGuiInputTextFlags>(flags |
                                         ImGuiInputTextFlags_CallbackAlways),
        dcad_history_trampoline, nullptr);
    ImGui::PopStyleColor(3);
    ImGui::PopStyleVar(2);
    g_dcad_history_callback = nullptr;
    g_dcad_history_user_data = nullptr;
    return edited ? 1 : 0;
}

extern "C" int dcad_gui_input_text(const char* label, char* buf, int bufSize,
                                   float w, int flags)
{
    ImGui::SetNextItemWidth(w);
    return ImGui::InputText(label, buf, static_cast<size_t>(bufSize),
                            static_cast<ImGuiInputTextFlags>(flags)) ? 1 : 0;
}
extern "C" void dcad_gui_begin_disabled(int disabled)
{
    ImGui::BeginDisabled(disabled != 0);
}
extern "C" void dcad_gui_end_disabled() { ImGui::EndDisabled(); }
extern "C" void dcad_gui_set_next_item_width(float w) { ImGui::SetNextItemWidth(w); }

/* --------------------------------------------------------------------------
 * Input state
 * -------------------------------------------------------------------------- */

extern "C" void dcad_gui_get_mouse_delta(float* x, float* y)
{
    ImVec2 d = ImGui::GetMouseDragDelta(0, 0.0f);
    *x = d.x; *y = d.y;
}
extern "C" void dcad_gui_get_io_mouse_delta(float* x, float* y)
{
    ImVec2 d = ImGui::GetIO().MouseDelta; *x = d.x; *y = d.y;
}
extern "C" void dcad_gui_get_mouse_pos(float* x, float* y)
{
    ImVec2 p = ImGui::GetMousePos(); *x = p.x; *y = p.y;
}
extern "C" void dcad_gui_get_item_rect(float* x0, float* y0, float* x1, float* y1)
{
    ImVec2 lo = ImGui::GetItemRectMin(), hi = ImGui::GetItemRectMax();
    *x0 = lo.x; *y0 = lo.y; *x1 = hi.x; *y1 = hi.y;
}
extern "C" float dcad_gui_get_mouse_wheel_y(void) { return ImGui::GetIO().MouseWheel; }
extern "C" int dcad_gui_mouse_down(int button)
{
    return ImGui::IsMouseDown(button) ? 1 : 0;
}
extern "C" int dcad_gui_key_chord_pressed(int keyChord)
{
    return ImGui::IsKeyChordPressed(static_cast<ImGuiKeyChord>(keyChord)) ? 1 : 0;
}
extern "C" void dcad_gui_push_borderless_window()
{
    ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0f);
}
extern "C" void dcad_gui_pop_style_var(void)
{
    ImGui::PopStyleVar();
}
extern "C" int dcad_gui_is_key_pressed(int key)
{
    return ImGui::IsKeyPressed(static_cast<ImGuiKey>(key), false) ? 1 : 0;
}
extern "C" int dcad_gui_mouse_clicked(int button)
{
    return ImGui::IsMouseClicked(button) ? 1 : 0;
}

/* --------------------------------------------------------------------------
 * ImGuiColorTextEdit
 * -------------------------------------------------------------------------- */

static TextEditor::LanguageDefinition dLanguageDefinition()
{
    // ImGuiColorTextEdit has no D grammar; C++ is the closest built-in, so
    // extend it with D keywords, built-in types and @attribute highlighting.
    auto lang = TextEditor::LanguageDefinition::CPlusPlus();
    lang.mName = "D";
    const char* keywords[] = {
        "abstract", "alias", "align", "asm", "auto", "body", "cast", "class",
        "const", "continue", "debug", "delegate", "deprecated", "do", "else",
        "enum", "export", "extern", "final", "finally", "foreach", "foreach_reverse",
        "for", "function", "goto", "if", "immutable", "import", "in", "inout",
        "interface", "invariant", "is", "lazy", "mixin", "module", "new", "nothrow",
        "out", "override", "package", "pragma", "private", "protected", "public",
        "pure", "ref", "return", "scope", "shared", "static", "struct", "super",
        "switch", "synchronized", "template", "this", "throw", "try", "typedef",
        "typeof", "union", "unittest", "version", "while", "with",
        "bool", "byte", "cdouble", "cent", "cfloat", "char", "creal", "dchar",
        "double", "float", "idouble", "ifloat", "int", "ireal", "long", "real",
        "short", "size_t", "string", "ubyte", "ucent", "uint", "ulong", "ushort",
        "void", "wchar"
    };
    for (const char* keyword : keywords)
        lang.mKeywords.insert(keyword);
    lang.mTokenRegexStrings.push_back(
        {std::string("@[A-Za-z_][A-Za-z0-9_]*"),
         TextEditor::PaletteIndex::Preprocessor});
    return lang;
}

extern "C" void* dcad_textedit_new(void)
{
    TextEditor* ed = new TextEditor();
    ed->SetLanguageDefinition(dLanguageDefinition());
    return ed;
}
extern "C" void dcad_textedit_free(void* ed) { delete static_cast<TextEditor*>(ed); }
extern "C" void dcad_textedit_set_light_palette(void* ed)
{
    using PI = TextEditor::PaletteIndex;
    auto p = TextEditor::GetLightPalette();
    auto set = [&p](PI i, unsigned int rgb, unsigned int a = 0xff) {
        // Same pastel step as the UI theme, so editor and chrome agree.
        float r = ((rgb >> 16) & 0xff) / 255.0f;
        float g = ((rgb >> 8) & 0xff) / 255.0f;
        float b = (rgb & 0xff) / 255.0f;
        pastelize(r, g, b, 0.10f);
        p[static_cast<size_t>(i)] =
            IM_COL32(int(r * 255 + 0.5f), int(g * 255 + 0.5f),
                     int(b * 255 + 0.5f), a);
    };
    // Base16 Default Light token colours, mapped to ImGuiColorTextEdit.
    set(PI::Default,           0x383838);
    set(PI::Keyword,           0xba8baf);
    set(PI::Number,            0xdc9656);
    set(PI::String,            0xa1b56c);
    set(PI::CharLiteral,       0xdc9656);
    set(PI::Punctuation,       0x383838);
    set(PI::Preprocessor,      0x7cafc2);
    set(PI::Identifier,        0x383838);
    set(PI::KnownIdentifier,   0x7cafc2);
    set(PI::PreprocIdentifier, 0xba8baf);
    set(PI::Comment,           0xb8b8b8);
    set(PI::MultiLineComment,  0xb8b8b8);
    set(PI::Background,        0xf8f8f8);
    set(PI::Cursor,            0x383838);
    set(PI::Selection,         0xd8d8d8);
    set(PI::ErrorMarker,       0xab4642, 0xa0);
    set(PI::Breakpoint,        0xf7ca88, 0x80);
    set(PI::LineNumber,        0xb8b8b8);
    set(PI::CurrentLineFill,   0xe8e8e8, 0x80);
    set(PI::CurrentLineFillInactive, 0xf8f8f8, 0x60);
    set(PI::CurrentLineEdge,   0xe8e8e8, 0x80);
    static_cast<TextEditor*>(ed)->SetPalette(p);
}

extern "C" void dcad_textedit_set_zed_palette(void* ed)
{
    using PI = TextEditor::PaletteIndex;
    auto p = TextEditor::GetDarkPalette();
    auto set = [&p](PI i, unsigned int rgb, unsigned int a = 0xff) {
        p[static_cast<size_t>(i)] =
            IM_COL32((rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff, a);
    };
    set(PI::Default,           0xd6dade);
    set(PI::Keyword,           0x82aaff);
    set(PI::Number,            0xf78c6b);
    set(PI::String,            0xc3e88d);
    set(PI::CharLiteral,       0xc3e88d);
    set(PI::Punctuation,       0x9aa3ab);
    set(PI::Preprocessor,      0x82aaff);
    set(PI::Identifier,        0xd6dade);
    set(PI::KnownIdentifier,   0x8b9bff);
    set(PI::PreprocIdentifier, 0xc792ea);
    set(PI::Comment,           0x6c7680);
    set(PI::MultiLineComment,  0x6c7680);
    set(PI::Background,        0x1b1d1f);
    set(PI::Cursor,            0x8b9bff);
    set(PI::Selection,         0x4c6ef5, 0x45);
    set(PI::ErrorMarker,       0xff6b6b, 0xa0);
    set(PI::Breakpoint,        0xf5b97a, 0x80);
    set(PI::LineNumber,        0x5f6973);
    set(PI::CurrentLineFill,   0x25292d, 0x80);
    set(PI::CurrentLineFillInactive, 0x25292d, 0x40);
    set(PI::CurrentLineEdge,   0x343b42, 0x80);
    static_cast<TextEditor*>(ed)->SetPalette(p);
}

extern "C" void dcad_textedit_set_text(void* ed, const char* text)
{
    static_cast<TextEditor*>(ed)->SetText(text ? text : "");
}
extern "C" const char* dcad_textedit_get_text(void* ed)
{
    static thread_local std::string buffer;
    buffer = static_cast<TextEditor*>(ed)->GetText();
    return buffer.c_str();
}
extern "C" void dcad_textedit_render(void* ed, const char* title, float w, float h)
{
    static_cast<TextEditor*>(ed)->Render(title, ImVec2(w, h), false);
}
extern "C" int dcad_textedit_text_changed(void* ed)
{
    return static_cast<TextEditor*>(ed)->IsTextChanged() ? 1 : 0;
}
extern "C" void dcad_textedit_set_read_only(void* ed, int ro)
{
    static_cast<TextEditor*>(ed)->SetReadOnly(ro != 0);
}
extern "C" void dcad_textedit_set_error_markers(void* ed, const char* text)
{
    TextEditor::ErrorMarkers markers;
    if (text != nullptr) {
        std::istringstream stream(text);
        std::string line;
        while (std::getline(stream, line)) {
            if (line.empty()) continue;
            const size_t tab = line.find('\t');
            if (tab == std::string::npos) continue;
            const int number = std::atoi(line.substr(0, tab).c_str());
            if (number > 0) markers[number] = line.substr(tab + 1);
        }
    }
    static_cast<TextEditor*>(ed)->SetErrorMarkers(markers);
}
extern "C" void dcad_textedit_cursor(void* ed, int* line, int* column)
{
    const auto position = static_cast<TextEditor*>(ed)->GetCursorPosition();
    if (line != nullptr) *line = position.mLine;
    if (column != nullptr) *column = position.mColumn;
}
extern "C" int dcad_textedit_hover(void* ed, int* line, int* index)
{
    return static_cast<TextEditor*>(ed)->HoverCharacter(line, index) ? 1 : 0;
}
extern "C" int dcad_textedit_ctrl_clicked(void* ed)
{
    return static_cast<TextEditor*>(ed)->ConsumeCtrlClick() ? 1 : 0;
}
extern "C" void dcad_textedit_goto(void* ed, int line, int index)
{
    static_cast<TextEditor*>(ed)->GotoCharacter(line, index);
}
extern "C" int dcad_textedit_cursor_index(void* ed)
{
    return static_cast<TextEditor*>(ed)->CursorCharacterIndex();
}
extern "C" void dcad_textedit_insert_text(void* ed, const char* text)
{
    if (text != nullptr) static_cast<TextEditor*>(ed)->InsertText(text);
}

/* --------------------------------------------------------------------------
 * OCCT mesh extraction
 * -------------------------------------------------------------------------- */

#include <BRepMesh_IncrementalMesh.hxx>
#include <BRep_Tool.hxx>
#include <TopExp_Explorer.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Face.hxx>
#include <Poly_Triangulation.hxx>
#include <Poly_Triangle.hxx>
#include <gp_Pnt.hxx>
#include <gp_Vec.hxx>
#include <TopAbs_ShapeEnum.hxx>

struct DcadMesh
{
    float* vertices;  // 9 floats per triangle (x,y,z x3)
    float* normals;   // 9 floats per triangle (nx,ny,nz x3)
    int triangles;
};

extern "C" int dcad_mesh_shape(const void* shapePtr, double deflection, DcadMesh* out)
{
    out->vertices = nullptr;
    out->normals = nullptr;
    out->triangles = 0;
    if (!shapePtr || !out) return -1;

    const TopoDS_Shape& shape = *static_cast<const TopoDS_Shape*>(shapePtr);
    if (shape.IsNull()) return -1;

    try {
        BRepMesh_IncrementalMesh mesher(shape, deflection, Standard_True);

        std::vector<float> verts;
        std::vector<float> norms;
        TopExp_Explorer exp(shape, TopAbs_FACE);
        for (; exp.More(); exp.Next())
        {
            TopoDS_Face face = TopoDS::Face(exp.Current());
            TopLoc_Location loc;
            Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
            if (tri.IsNull()) continue;

            for (int i = 1; i <= tri->NbTriangles(); ++i)
            {
                int n1, n2, n3;
                tri->Triangle(i).Get(n1, n2, n3);
                gp_Pnt p1 = tri->Node(n1).Transformed(loc);
                gp_Pnt p2 = tri->Node(n2).Transformed(loc);
                gp_Pnt p3 = tri->Node(n3).Transformed(loc);
                if (face.Orientation() == TopAbs_REVERSED)
                    std::swap(p2, p3);

                gp_Vec e1(p1, p2), e2(p1, p3);
                gp_Vec n = e1.Crossed(e2);
                if (n.SquareMagnitude() < 1e-16) continue;
                n.Normalize();

                const gp_Pnt ps[3] = {p1, p2, p3};
                for (int k = 0; k < 3; ++k)
                {
                    verts.push_back(static_cast<float>(ps[k].X()));
                    verts.push_back(static_cast<float>(ps[k].Y()));
                    verts.push_back(static_cast<float>(ps[k].Z()));
                    norms.push_back(static_cast<float>(n.X()));
                    norms.push_back(static_cast<float>(n.Y()));
                    norms.push_back(static_cast<float>(n.Z()));
                }
            }
        }

        out->triangles = static_cast<int>(verts.size() / 9);
        if (out->triangles > 0)
        {
            out->vertices = static_cast<float*>(malloc(verts.size() * sizeof(float)));
            out->normals = static_cast<float*>(malloc(norms.size() * sizeof(float)));
            if (!out->vertices || !out->normals)
            {
                free(out->vertices); free(out->normals);
                out->vertices = out->normals = nullptr;
                out->triangles = 0;
                return -1;
            }
            memcpy(out->vertices, verts.data(), verts.size() * sizeof(float));
            memcpy(out->normals, norms.data(), norms.size() * sizeof(float));
        }
        return 0;
    }
    catch (...)
    {
        return -1;
    }
}

extern "C" void dcad_mesh_free(DcadMesh* mesh)
{
    if (!mesh) return;
    free(mesh->vertices);
    free(mesh->normals);
    mesh->vertices = nullptr;
    mesh->normals = nullptr;
    mesh->triangles = 0;
}


// --- Explorer: dialogs and drag and drop ------------------------------------
extern "C" void dcad_gui_open_popup(const char* id) { ImGui::OpenPopup(id); }
extern "C" int dcad_gui_begin_modal(const char* id)
{
    ImVec2 centre = ImGui::GetMainViewport()->GetCenter();
    ImGui::SetNextWindowPos(centre, ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));
    return ImGui::BeginPopupModal(id, nullptr,
        ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoSavedSettings) ? 1 : 0;
}
extern "C" void dcad_gui_close_current_popup(void) { ImGui::CloseCurrentPopup(); }
// Text field that returns 1 when Enter is pressed; selects all on first focus.
extern "C" int dcad_gui_input_text_enter(const char* label, char* buf,
                                          int bufSize, float w)
{
    ImGui::SetNextItemWidth(w);
    return ImGui::InputText(label, buf, static_cast<size_t>(bufSize),
        ImGuiInputTextFlags_EnterReturnsTrue | ImGuiInputTextFlags_AutoSelectAll)
        ? 1 : 0;
}
extern "C" void dcad_gui_drag_source(const char* payload)
{
    if (ImGui::BeginDragDropSource())
    {
        ImGui::SetDragDropPayload("DCAD_PATH", payload, strlen(payload) + 1);
        ImGui::TextUnformatted(payload);
        ImGui::EndDragDropSource();
    }
}
// The payload dropped on the last item, or null.
extern "C" const char* dcad_gui_drop_target(void)
{
    static thread_local std::string dropped;
    const char* result = nullptr;
    if (ImGui::BeginDragDropTarget())
    {
        if (const ImGuiPayload* p = ImGui::AcceptDragDropPayload("DCAD_PATH"))
        {
            dropped = static_cast<const char*>(p->Data);
            result = dropped.c_str();
        }
        ImGui::EndDragDropTarget();
    }
    return result;
}


// --- SVG preview ---------------------------------------------------------
// nanosvg rasterises shapes only; text elements are drawn by the caller with
// dcad_gui_overlay_text_sized so the preview stays crisp when zoomed.
extern "C" void* dcad_gui_svg_load(const char* path, int maxDim,
                                    float* docW, float* docH)
{
    NSVGimage* image = nsvgParseFromFile(path, "px", 96.0f);
    if (!image) return nullptr;
    const float w = image->width, h = image->height;
    if (w <= 0.0f || h <= 0.0f) { nsvgDelete(image); return nullptr; }
    *docW = w;
    *docH = h;
    const float scale = static_cast<float>(maxDim) / (w > h ? w : h);
    const int pw = static_cast<int>(std::ceil(w * scale));
    const int ph = static_cast<int>(std::ceil(h * scale));
    std::vector<unsigned char> pixels(static_cast<size_t>(pw) * ph * 4, 255);
    NSVGrasterizer* raster = nsvgCreateRasterizer();
    nsvgRasterize(raster, image, 0, 0, scale, pixels.data(), pw, ph, pw * 4);
    nsvgDeleteRasterizer(raster);
    nsvgDelete(image);

    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
#ifdef GL_GENERATE_MIPMAP
    glTexParameteri(GL_TEXTURE_2D, GL_GENERATE_MIPMAP, GL_TRUE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
#else
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
#endif
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, pw, ph, 0, GL_RGBA,
                 GL_UNSIGNED_BYTE, pixels.data());
    return reinterpret_cast<void*>(static_cast<uintptr_t>(texture));
}
extern "C" void dcad_gui_svg_free(void* tex)
{
    GLuint texture = static_cast<GLuint>(reinterpret_cast<uintptr_t>(tex));
    if (texture) glDeleteTextures(1, &texture);
}
extern "C" void dcad_gui_push_clip(float x0, float y0, float x1, float y1)
{
    ImGui::GetWindowDrawList()->PushClipRect(ImVec2(x0, y0), ImVec2(x1, y1), true);
}
extern "C" void dcad_gui_pop_clip(void)
{
    ImGui::GetWindowDrawList()->PopClipRect();
}
extern "C" void dcad_gui_overlay_image(void* tex, float x0, float y0,
                                        float x1, float y1)
{
    ImGui::GetWindowDrawList()->AddImage(
        ImTextureRef(static_cast<ImTextureID>(reinterpret_cast<uintptr_t>(tex))),
        ImVec2(x0, y0), ImVec2(x1, y1));
}
extern "C" float dcad_gui_text_width_sized(const char* text, float size)
{
    return ImGui::GetFont()->CalcTextSizeA(size, 1e9f, 0.0f, text).x;
}
extern "C" void dcad_gui_overlay_text_sized(float x, float y, const char* text,
                                             float size, float r, float g,
                                             float b, float a)
{
    ImGui::GetWindowDrawList()->AddText(ImGui::GetFont(), size, ImVec2(x, y),
        ImGui::GetColorU32(ImVec4(r, g, b, a)), text);
}
