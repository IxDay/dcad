/**
 * extern(C) declarations for the hand-written ImGui/TextEditor/mesh C++ shim.
 * See gui/shim/dcad_gui_shim.cpp. ImGui uses C++ linkage, so bindbc-imgui
 * (which targets cimgui's ig* API) is not used here.
 */
module gui.imgui;

// --- ImGui flags / enums ---------------------------------------------------
enum int windowFlagsNone = 0;
enum int windowFlagsNoTitleBar = 1 << 0;
enum int windowFlagsNoResize = 1 << 1;
enum int windowFlagsNoMove = 1 << 2;
enum int windowFlagsNoSavedSettings = 1 << 8;
enum int windowFlagsMenuBar = 1 << 10;
enum int windowFlagsNoDocking = 1 << 19;
enum int windowFlagsNoScrollbar = 1 << 3;
enum int windowFlagsNoScrollWithMouse = 1 << 4;

/// Both panes are locked into a fixed left/right split.
enum int fixedPaneFlags = windowFlagsNoTitleBar | windowFlagsNoMove |
                          windowFlagsNoResize | windowFlagsNoDocking |
                          windowFlagsNoSavedSettings;

/// The preview never scrolls: every control and the image fit vertically.
enum int viewportPaneFlags = fixedPaneFlags | windowFlagsNoScrollbar |
                             windowFlagsNoScrollWithMouse;


enum int condNone = 0;
enum int condAlways = 1 << 0;
enum int condOnce = 1 << 1;
enum int condFirstUseEver = 1 << 2;

enum int childFlagsNone = 0;
enum int childFlagsBorders = 1 << 0;

// The two editor tabs are fixed: no reordering, dragging or close buttons.
enum int tabBarFlagsNone = 0;
enum int tabItemFlagsNoReorder = 1 << 5;

// Chat input: Enter sends, Cmd/Ctrl+Enter inserts a newline, long prompts wrap.
enum int inputTextFlagsCtrlEnterForNewLine = 1 << 8;
enum int inputTextFlagsEnterReturnsTrue = 1 << 6;
enum int inputTextFlagsReadOnly = 1 << 9;
enum int inputTextFlagsPassword = 1 << 10;
enum int inputTextFlagsNoHorizontalScroll = 1 << 15;
enum int inputTextFlagsElideLeft = 1 << 17;
enum int inputTextFlagsWordWrap = 1 << 24;

// ImGuiKey values (1.93): named keys start at 512.
enum int keyUpArrow = 515;
enum int keyDownArrow = 516;
enum int keySpace = 524;
enum int keyEnter = 525;
enum int keyEscape = 526;
enum int keyF5 = 568;
enum int keyF = 551;
enum int keyR = 555;
enum int keyO = 560;
enum int keyS = 564;
enum int modCtrl = 1 << 12; // Cmd on macOS
enum int modShift = 1 << 13;

enum int mouseLeft = 0;
enum int mouseRight = 1;
enum int mouseMiddle = 2;

/// Opaque mesh returned by dcad_mesh_shape.
struct DcadMesh
{
    float* vertices; /// 9 floats per triangle
    float* normals;  /// 9 floats per triangle
    int triangles;
}

/// Native menus use plain C callbacks. These aliases deliberately have no
/// nothrow/@nogc attributes: New Project opens dialogs and writes files.
alias ShaderMenuCallback = extern(C) void function(int);
alias NewProjectCallback = extern(C) void function();
alias AgentHistoryCallback = extern(C) int function(int key, char* buf,
                                                    int bufSize, void* userData);

extern(C) nothrow @nogc void dcad_set_export_callback(void function(int) onExport);

extern(C) nothrow @nogc void dcad_install_native_menu(
    void* window, void* display, ShaderMenuCallback onShader,
    NewProjectCallback onNewProject);

extern(C) nothrow @nogc
{
    // lifecycle
    void dcad_gui_set_resource_root(const(char)* root);
    void dcad_gui_enable_dpi_awareness();
    void dcad_gui_set_scale(float scale);
    float dcad_gui_scale();
    void dcad_gui_init(void* window, const(char)* glslVersion);
    void dcad_gui_apply_light_theme();
    void dcad_gui_apply_zed_theme();
    void dcad_gui_shutdown();
    int dcad_gui_font_selftest();
    void dcad_gui_new_frame();
    void dcad_gui_render();
    void dcad_gui_dockspace();

    // Icons rasterised from VS Code's own extension assets to PNG textures.
    void* dcad_gui_icon(const(char)* name);
    void  dcad_gui_icon_image(void* texID, float w, float h);
    int   dcad_gui_icon_button(const(char)* id, void* texID, float size);
    int   dcad_gui_toggle_icon_button(const(char)* id, void* texID,
                                      void* checkTex, float size, int active);

    // windows / widgets
    int  dcad_gui_begin(const(char)* name, int flags);
    void dcad_gui_end();
    void dcad_gui_set_next_window_pos(float x, float y, int cond);
    void dcad_gui_set_next_window_size(float w, float h, int cond);
    void dcad_gui_get_window_pos(float* x, float* y);
    void dcad_gui_get_window_size(float* w, float* h);
    void dcad_gui_get_cursor_screen_pos(float* x, float* y);
    void dcad_gui_set_cursor_screen_pos(float x, float y);
    int  dcad_gui_step_actions(const(char)* id, float y, const(char)* label,
                               const(char)* hint);
    void dcad_gui_get_viewport_size(float* w, float* h);
    int  dcad_gui_is_window_hovered();
    int  dcad_gui_is_window_focused();
    void dcad_gui_text(const(char)* text);
    void dcad_gui_text_wrapped(const(char)* text);
    void dcad_gui_text_colored(const(char)* text, float r, float g, float b, float a);
    void dcad_gui_text_wrapped_colored(const(char)* text, float r, float g, float b,
                                       float a);
    void dcad_gui_text_shimmer(const(char)* text, float r, float g, float b,
                               float peak, float a, float elapsed);
    void dcad_gui_thinking_heading(const(char)* text, float r, float g, float b,
                                   float peak, float a, float elapsed);
    void dcad_gui_text_tail(const(char)* text, int lineCount, float r, float g,
                            float b, float a);
    void dcad_gui_text_selectable(const(char)* id, const(char)* text,
                                  float r, float g, float b, float a);
    void dcad_gui_overlay_text(float x, float y, const(char)* text,
                               float r, float g, float b, float a);
    void dcad_gui_overlay_line(float x0, float y0, float x1, float y1,
                               float r, float g, float b, float a,
                               float thickness);
    int  dcad_gui_button(const(char)* label);
    void dcad_gui_set_item_tooltip(const(char)* text);
    void dcad_gui_same_line();
    void dcad_gui_align_text_to_frame_padding();
    float dcad_gui_content_region_avail_x();
    void dcad_gui_progress_bar(float fraction, float w, float h, const(char)* overlay);
    void dcad_gui_progress_bar_follow(float fraction, float w, float h, const(char)* label);
    void dcad_gui_separator();
    void dcad_gui_vertical_separator();
    void dcad_gui_spacing();
    void dcad_gui_image(void* texID, float w, float h);
    int  dcad_gui_invisible_button(const(char)* id, float w, float h);
    int  dcad_gui_is_item_active();
    int  dcad_gui_is_item_hovered();
    void dcad_gui_set_keyboard_focus_here();
    int  dcad_gui_begin_child(const(char)* id, float w, float h, int flags);
    void dcad_gui_end_child();
    int  dcad_gui_begin_tab_bar(const(char)* id, int flags);
    void dcad_gui_end_tab_bar();
    int  dcad_gui_begin_tab_item(const(char)* label, int flags);
    void dcad_gui_end_tab_item();
    void dcad_gui_set_scroll_here_y(float alignment);

    // Native menu bar: AppKit on macOS, Win32 on Windows, X11 on Linux.
    // GLFW has no menu API, so each platform supplies its own bridge.
    void dcad_install_native_shader_menu(void* window, void* display,
                                         void function(int) onSelect);
    void dcad_native_menu_poll();

    int  dcad_gui_slider_float(const(char)* label, float* v,
                               float vmin, float vmax);
    int  dcad_gui_tree_node(const(char)* label, int* open);
    void dcad_gui_set_next_label_color(float r, float g, float b);
    void dcad_gui_set_next_label_palette(int kind);
    int  dcad_gui_splitter_handle(const(char)* id, float centerX, float h,
                                  float w, float* dx);
    void dcad_set_app_icon(const(char)* pngPath);
    int  dcad_gui_tree_node_icon(const(char)* id, const(char)* label,
                                 int* open, void* texID, float w, float h);
    int  dcad_gui_selectable_icon(const(char)* id, const(char)* label,
                                  int selected, void* texID, float w, float h);
    void dcad_gui_tree_gap();
    void dcad_gui_tree_pop();
    int  dcad_gui_selectable(const(char)* label, int selected);
    int  dcad_gui_begin_item_context(const(char)* id);
    void dcad_gui_end_popup();
    void* dcad_gui_svg_load(const(char)* path, int maxDim, float* docW, float* docH);
    void dcad_gui_svg_free(void* tex);
    void dcad_gui_push_clip(float x0, float y0, float x1, float y1);
    void dcad_gui_pop_clip();
    void dcad_gui_overlay_image(void* tex, float x0, float y0, float x1, float y1);
    float dcad_gui_text_width_sized(const(char)* text, float size);
    void dcad_gui_overlay_text_sized(float x, float y, const(char)* text, float size,
                                     float r, float g, float b, float a);
    void dcad_gui_open_popup(const(char)* id);
    int  dcad_gui_begin_modal(const(char)* id);
    void dcad_gui_close_current_popup();
    int  dcad_gui_input_text_enter(const(char)* label, char* buf, int bufSize, float w);
    void dcad_gui_drag_source(const(char)* payload);
    const(char)* dcad_gui_drop_target();
    void dcad_gui_set_clipboard(const(char)* text);
    int  dcad_gui_checkbox(const(char)* label, int* v);
    int  dcad_gui_input_float(const(char)* label, float* v, float step);
    int  dcad_gui_input_int(const(char)* label, int* v, int step);
    int  dcad_gui_input_text_multiline(const(char)* label, char* buf,
                                       int bufSize, float w, float h, int flags);
    int  dcad_gui_input_text_multiline_plain(const(char)* label, char* buf,
                                             int bufSize, float w, float h,
                                             int flags);
    int  dcad_gui_input_text_multiline_plain_history(
             const(char)* label, char* buf, int bufSize, float w, float h,
             int flags, AgentHistoryCallback callback, void* userData);
    int  dcad_gui_input_text(const(char)* label, char* buf, int bufSize,
                             float w, int flags);
    void dcad_gui_begin_disabled(int disabled);
    void dcad_gui_end_disabled();
    void dcad_gui_set_next_item_width(float w);

    // input
    void  dcad_gui_get_mouse_delta(float* x, float* y);
    void  dcad_gui_get_io_mouse_delta(float* x, float* y);
    void  dcad_gui_get_mouse_pos(float* x, float* y);
    void  dcad_gui_get_item_rect(float* x0, float* y0, float* x1, float* y1);
    float dcad_gui_get_mouse_wheel_y();
    int   dcad_gui_mouse_down(int button);
    int   dcad_gui_mouse_clicked(int button);
    int   dcad_gui_key_chord_pressed(int keyChord);
    int   dcad_gui_is_key_pressed(int key);
    void  dcad_gui_push_borderless_window();
    void  dcad_gui_pop_style_var();

    // TextEditor
    void*       dcad_textedit_new();
    void        dcad_textedit_free(void* ed);
    void        dcad_textedit_set_light_palette(void* ed);
    void        dcad_textedit_set_zed_palette(void* ed);
    void        dcad_textedit_set_text(void* ed, const(char)* text);
    const(char)* dcad_textedit_get_text(void* ed);
    void        dcad_textedit_render(void* ed, const(char)* title, float w, float h);
    int         dcad_textedit_text_changed(void* ed);
    void        dcad_textedit_set_read_only(void* ed, int ro);
    void        dcad_textedit_set_error_markers(void* ed, const(char)* text);
    void        dcad_textedit_cursor(void* ed, int* line, int* column);
    void        dcad_textedit_insert_text(void* ed, const(char)* text);
    int         dcad_textedit_hover(void* ed, int* line, int* index);
    int         dcad_textedit_ctrl_clicked(void* ed);
    void        dcad_textedit_goto(void* ed, int line, int index);
    int         dcad_textedit_cursor_index(void* ed);

    // OCCT meshing
    int  dcad_mesh_shape(const(void)* shape, double deflection, DcadMesh* meshOut);
    void dcad_mesh_free(DcadMesh* mesh);
}
