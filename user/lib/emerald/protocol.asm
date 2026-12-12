// user/lib/emerald/protocol.asm — Emerald Desktop Protocol v1 (0 bytes emitted on import)
// Normative Spec: docs/spec/14-emerald-architecture.md §5–§6
// Pure-CSD shared-memory RO-VMO surface protocol + Layer-Shell + Popovers + Drag-and-Drop + Shell Control.
// Zero retained draw-list opcodes and zero server-side widget drawing.

// ---- Protocol Version & Hard Limits ----
VERSION                = 1
MAX_TITLE_BYTES        = 48
MAX_APP_ID_BYTES       = 48
MAX_DAMAGE_RECTS       = 16
MAX_SURFACES           = 32
MAX_WORKSPACES         = 8
MAX_WINDOW_LIST        = 24

// ---- Standard Graphical App Handle Slots (Spec 14 §5) ----
HANDLE_SELF_PROC       = (1 << 16) | 0
HANDLE_SELF_SPACE      = (1 << 16) | 1
HANDLE_SELF_JOB        = (1 << 16) | 2
HANDLE_WINDOW          = (1 << 16) | 3          // Private ChannelEnd to porygon.exe
HANDLE_FONTS           = (1 << 16) | 4          // Read-only VmObj of fonts.glyf
HANDLE_ICONS           = (1 << 16) | 5          // Read-only VmObj of icons.vpk
HANDLE_BUNDLE          = (1 << 16) | 6          // Derived Storage Protocol ChannelEnd or RO VmObj of own .app bundle

// ---- Surface Roles ----
ROLE_WINDOW            = 1                      // Toplevel CSD application window
ROLE_PANEL             = 2                      // Desktop layer surface (Wingull top, Pelipper bottom, overlay)
ROLE_POPOVER           = 3                      // Anchored transient popover / menu / tooltip
ROLE_DIALOG            = 4                      // Transient modal dialog sheet

// ---- Panel Anchor Edges (for ROLE_PANEL OpenRequest.anchor) ----
ANCHOR_NONE            = 0
ANCHOR_TOP             = 1
ANCHOR_BOTTOM          = 2
ANCHOR_OVERLAY         = 3

// ---- Surface Capability / Visual Flags ----
FLAG_RESIZABLE         = 0x0001
FLAG_CLOSABLE          = 0x0002
FLAG_MAXIMIZABLE       = 0x0004
FLAG_PREMUL_ALPHA      = 0x0008                 // Pixel buffer carries premultiplied ARGB8888 alpha
FLAG_ROUNDED_CLIP      = 0x0010                 // Porygon applies AA rounded-corner clip
FLAG_NO_SHADOW         = 0x0020                 // Suppress Porygon outer elevation drop shadow
FLAG_BACKDROP_BLUR     = 0x0040                 // Frosted backdrop blur behind translucent surface
FLAG_KEY_GRAB          = 0x0080                 // Panel/popover requests active keyboard focus

// ---- Authoritative Surface States (ConfigureEvent.states) ----
STATE_FOCUSED          = 0x0001
STATE_MAXIMIZED        = 0x0002
STATE_MINIMIZED        = 0x0004
STATE_TILED_LEFT       = 0x0008
STATE_TILED_RIGHT      = 0x0010
STATE_RESIZING         = 0x0020
STATE_OVERVIEW         = 0x0040

// ---- ConfigureEvent Flags (ConfigureEvent.flags) ----
CFG_FLAG_REDUCE_MOTION = 1

// ---- Pixel Formats ----
PIXEL_XRGB8888         = 0
PIXEL_ARGB8888_PREMUL  = 1

// ---- Resize Edge Bitmask (MSG_BEGIN_RESIZE header.aux) ----
EDGE_TOP               = 0x01
EDGE_BOTTOM            = 0x02
EDGE_LEFT              = 0x04
EDGE_RIGHT             = 0x08

// ---- Window State Requests (MSG_REQUEST_STATE header.aux) ----
REQUEST_MINIMIZE       = 1
REQUEST_MAXIMIZE       = 2
REQUEST_RESTORE        = 3
REQUEST_TOGGLE_MAX     = 4

// ---- Pointer Event Kinds (PointerEvent.kind) ----
POINTER_ENTER          = 1
POINTER_MOVE           = 2
POINTER_LEAVE          = 3
POINTER_DOWN           = 4
POINTER_UP             = 5
POINTER_SCROLL         = 6
POINTER_CANCEL         = 7

// ---- Client -> Porygon Message Kinds ----
MSG_OPEN               = 1                      // OpenRequest
MSG_ATTACH_BUFFERS     = 2                      // AttachBuffersRequest + RO VmObj handle (GRANT_MOVE)
MSG_PRESENT            = 3                      // PresentRequest + DamageRect[0..16]
MSG_SET_TITLE          = 4                      // TitleRequest
MSG_BEGIN_MOVE         = 5                      // Header (serial = live press_serial)
MSG_BEGIN_RESIZE       = 6                      // Header (serial = live press_serial, aux = EDGE_*)
MSG_REQUEST_STATE      = 7                      // Header (aux = REQUEST_*)
MSG_ACK_CONFIGURE      = 8                      // Header (serial = config_serial)
MSG_BEGIN_DRAG         = 9                      // DragRequest (serial = live press_serial) + optional handle
MSG_CLOSE              = 10                     // Header (voluntary close)
MSG_SET_PANEL_ZONE     = 11                     // Header (aux = exclusive_zone_pt | (visible << 16))
MSG_SET_CURSOR         = 12                     // Header (aux = CURSOR_*)
MSG_CLIPBOARD_SET      = 13                     // Header + UTF-8 bytes (focused surface ONLY)
MSG_CLIPBOARD_GET      = 14                     // Header (focused surface ONLY -> EVENT_CLIPBOARD_DATA)
MSG_SET_SIZE           = 15                     // Header (aux = (w_pt << 16) | h_pt; ROLE_WINDOW programmatic resize)

// ---- Dynamic VEX Cursor Kinds (MSG_SET_CURSOR header.aux) ----
CURSOR_DEFAULT         = 0
CURSOR_POINTER         = 1
CURSOR_TEXT            = 2
CURSOR_MOVE            = 3
CURSOR_EW_RESIZE       = 4
CURSOR_NS_RESIZE       = 5
CURSOR_NWSE_RESIZE     = 6
CURSOR_NESW_RESIZE     = 7
CURSOR_GRAB            = 8
CURSOR_GRABBING        = 9
CURSOR_CROSSHAIR       = 10
CURSOR_COPY            = 11
CURSOR_NOT_ALLOWED     = 12
CURSOR_WAIT            = 13
CURSOR_PROGRESS        = 14
CURSOR_HELP            = 15
CURSOR_ALIAS           = 16
CURSOR_CELL            = 17
CURSOR_CONTEXT_MENU    = 18
CURSOR_NO_DROP         = 19
CURSOR_ALL_SCROLL      = 20
CURSOR_VERTICAL_TEXT   = 21
CURSOR_ZOOM_IN         = 22
CURSOR_ZOOM_OUT        = 23

// ---- Porygon -> Client Event Kinds ----
EVENT_CONFIGURED       = 101                    // ConfigureEvent (size, scale, theme, accent, states)
EVENT_FOCUS            = 102                    // Header (aux = 1 focused, 0 unfocused)
EVENT_POINTER          = 103                    // PointerEvent (Q24.8 local coords + press_serial)
EVENT_KEY              = 104                    // KeyEvent (HID usage + UTF-32 + mods + flags)
EVENT_DROP             = 105                    // DropEvent + optional attenuated file/bundle handle
EVENT_FRAME_SHOWN      = 106                    // FrameEvent (frame presented on scanout)
EVENT_BUFFER_RELEASED  = 107                    // FrameEvent (buffer slot safe to reuse)
EVENT_CLOSE_REQUESTED  = 108                    // Header (compositor/shell requests clean close)
EVENT_CLIPBOARD_DATA   = 109                    // Header + UTF-8 clipboard bytes (focused surface ONLY)
EVENT_FONT_CHANGED     = 110                    // Porygon -> Client: Header + duplicated RO GLYF VmObj handle

// ---- Privileged Shell-Control Messages (Emerald / Wingull / Pelipper / Klink ONLY) ----
SHELL_ADD_CLIENT       = 201                    // Emerald -> Porygon: Header + ChannelEnd handle (aux = flags)
SHELL_WINDOW_LIST      = 202                    // Porygon -> Shell: WindowListHeader + WindowSummary[N]
SHELL_ACTIVATE_WINDOW  = 203                    // Shell -> Porygon: Header (aux = surface_id)
SHELL_MINIMIZE_WINDOW  = 204                    // Shell -> Porygon: Header (aux = surface_id)
SHELL_CLOSE_WINDOW     = 205                    // Shell -> Porygon: Header (aux = surface_id)
SHELL_SWITCH_WORKSPACE = 206                    // Shell -> Porygon: Header (aux = workspace_index)
SHELL_TOGGLE_OVERVIEW  = 207                    // Shell -> Porygon: Header (Multitasking View toggle)
SHELL_SET_APPEARANCE   = 208                    // Shell -> Porygon: AppearanceRequest (theme, accent, scale)
SHELL_LAUNCH_APP       = 209                    // Wingull/Pelipper -> Emerald: LaunchRequest
SHELL_POWER_OFF        = 210                    // Wingull -> Emerald -> Overseer: clean shutdown
SHELL_SET_WALLPAPER    = 211                    // Shell -> Porygon: Header + RO PNG VmObj handle
SHELL_NOTIFY           = 212                    // Any approved app -> Emerald -> Wingull: NotifyMessage
SHELL_APP_CATALOG      = 213                    // Emerald -> Wingull/Pelipper: AppCatalogHeader + AppCatalogEntry[N]
SHELL_SET_PREFS        = 214                    // Klink/Onboarding -> Emerald -> Porygon: PrefsRequest (night_light, hot_corners, onboarding_done, dock_mode)
SHELL_DESKTOP_MENU     = 215                    // Porygon -> Wingull: Header (aux = (x << 16) | y on right-click empty desktop)
SHELL_DOCK_SHORTCUT    = 216                    // Porygon -> Pelipper: Header (aux = 0..8 for Super+1..9)
SHELL_TOGGLE_LAUNCHER  = 217                    // Porygon -> Emerald -> Wingull: Header (toggles Applications menu on bare Super / Super+Space)
SHELL_REBOOT           = 218                    // Wingull -> Emerald -> Overseer: clean reboot via SYS_POWER_CONTROL
SHELL_PIN_APP          = 219                    // Wingull -> Emerald -> Pelipper: LaunchRequest (pins app bundle path to dock)
SHELL_SET_FONT         = 220                    // Klink -> Emerald: FontRequest (GeodeFS path); Emerald -> Porygon: Header + RO GLYF VmObj handle
SHELL_DISPLAY_INFO     = 221                    // Porygon -> Emerald -> Settings: DisplayInfoMsg (live hardware EDID monitor telemetry)

// ---- Display Info Flags (DisplayInfoMsg.flags) ----
DISPLAY_FLAG_HAS_EDID  = 0x0001

// ---- Frozen Wire Structs ----

struct Header, layout=c
    kind:              u16                      // +0x00 MSG_* / EVENT_* / SHELL_*
    flags:             u16                      // +0x02
    size:              u32                      // +0x04 total message byte length
    serial:            u32                      // +0x08 monotonic event / frame / config serial
    aux:               u32                      // +0x0C extra small argument
end
assert Header.SIZE == 16

struct DamageRect, layout=c
    x:                 u32                      // +0x00 damage left (surface physical px)
    y:                 u32                      // +0x04 damage top (surface physical px)
    width:             u32                      // +0x08 damage width (px)
    height:            u32                      // +0x0C damage height (px)
end
assert DamageRect.SIZE == 16

struct OpenRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    role:              u32                      // +0x10 ROLE_*
    anchor:            u32                      // +0x14 ANCHOR_* (for ROLE_PANEL) or anchor_x (ROLE_POPOVER)
    exclusive_zone:    u32                      // +0x18 reserved height pt (ROLE_PANEL) or anchor_y (ROLE_POPOVER)
    corner_radius:     u32                      // +0x1C logical corner radius pt (default 6 for windows)
    width:             u32                      // +0x20 requested logical width (pt)
    height:            u32                      // +0x24 requested logical height (pt)
    min_width:         u32                      // +0x28 minimum logical width (pt)
    min_height:        u32                      // +0x2C minimum logical height (pt)
    surface_flags:     u32                      // +0x30 FLAG_*
    title_len:         u32                      // +0x34 bytes in title (0..47)
    app_id_len:        u32                      // +0x38 bytes in app_id (0..47)
    parent_id:         u32                      // +0x3C parent surface id (for ROLE_POPOVER / ROLE_DIALOG)
    title:             u8[48]                   // +0x40 UTF-8 title
    app_id:            u8[48]                   // +0x70 UTF-8 app identifier (e.g. "ruby.showcase")
end
assert OpenRequest.SIZE == 160

struct AttachBuffersRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    width:             u32                      // +0x10 backing physical pixel width
    height:            u32                      // +0x14 backing physical pixel height
    stride_bytes:      u32                      // +0x18 bytes per row (>= width * 4)
    buffer_count:      u32                      // +0x1C 1 or 2 slots inside attached VmObj
    slot_stride:       u64                      // +0x20 byte stride between slot 0 and slot 1
    pixel_format:      u32                      // +0x28 PIXEL_*
    pool_generation:   u32                      // +0x2C monotonic client pool generation
end
assert AttachBuffersRequest.SIZE == 48

struct PresentRequest, layout=c
    header:            Header                   // +0x00 (16 B; serial=frame_id, aux=config_serial)
    slot:              u32                      // +0x10 buffer slot (0 or 1)
    damage_count:      u32                      // +0x14 0..16 inline DamageRect entries following struct
end
assert PresentRequest.SIZE == 24

struct TitleRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    title_len:         u32                      // +0x10 0..47
    title:             u8[48]                   // +0x14 UTF-8 title
end
assert TitleRequest.SIZE == 68

struct ConfigureEvent, layout=c
    header:            Header                   // +0x00 (16 B; serial = config_serial, aux = surface_id)
    width:             u32                      // +0x10 authoritative logical width (pt)
    height:            u32                      // +0x14 authoritative logical height (pt)
    scale_q16:         u32                      // +0x18 Q16.16 display scale (65536 = 1.0x, 131072 = 2.0x)
    native_width:      u32                      // +0x1C exact physical backing width (px)
    native_height:     u32                      // +0x20 exact physical backing height (px)
    theme:             u32                      // +0x24 THEME_LIGHT / THEME_DARK
    accent:            u32                      // +0x28 ACCENT_BLUE..ACCENT_GRAPHITE
    states:            u32                      // +0x2C STATE_* bitmask
    workspace:         u32                      // +0x30 active workspace index
    flags:             u32                      // +0x34 bit 0 = CFG_FLAG_REDUCE_MOTION
end
assert ConfigureEvent.SIZE == 56

struct PointerEvent, layout=c
    header:            Header                   // +0x00 (16 B)
    kind:              u32                      // +0x10 POINTER_*
    x_q8:              i32                      // +0x14 surface-local logical X in Q24.8 points
    y_q8:              i32                      // +0x18 surface-local logical Y in Q24.8 points
    button:            u32                      // +0x1C 1 = left, 2 = right, 3 = middle
    modifiers:         u32                      // +0x20 keyboard modifier bitmask
    press_serial:      u32                      // +0x24 authoritative press serial for move/resize/drag
    scroll_y:          i32                      // +0x28 vertical wheel delta (for POINTER_SCROLL)
end
assert PointerEvent.SIZE == 44

struct KeyEvent, layout=c
    header:            Header                   // +0x00 (16 B)
    hid_code:          u32                      // +0x10 USB HID usage code
    utf32:             u32                      // +0x14 translated Unicode scalar (0 if non-printable)
    modifiers:         u32                      // +0x18 modifier bitmask (devt.MOD_*)
    key_flags:         u32                      // +0x1C devt.KEY_DOWN / KEY_REPEAT / 0=up
    timestamp_ns:      u64                      // +0x20 monotonic timestamp
end
assert KeyEvent.SIZE == 40

struct DropEvent, layout=c
    header:            Header                   // +0x00 (16 B)
    x_q8:              i32                      // +0x10 surface-local drop X (Q24.8)
    y_q8:              i32                      // +0x14 surface-local drop Y (Q24.8)
    kind:              u32                      // +0x18 1 = app bundle, 2 = file, 3 = text
    payload_len:       u32                      // +0x1C bytes following struct (or 0)
    _reserved:         u64                      // +0x20 0
end
assert DropEvent.SIZE == 40

struct FrameEvent, layout=c
    header:            Header                   // +0x00 (16 B; serial = frame_id, aux = slot)
    timestamp_ns:      u64                      // +0x10 monotonic scanout / release timestamp
end
assert FrameEvent.SIZE == 24

struct AppearanceRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    theme:             u32                      // +0x10 THEME_LIGHT / THEME_DARK (0xFFFFFFFF = unchanged)
    accent:            u32                      // +0x14 ACCENT_* (0xFFFFFFFF = unchanged)
    scale_q16:         u32                      // +0x18 Q16.16 scale (0 = unchanged)
end
assert AppearanceRequest.SIZE == 28

struct WindowListHeader, layout=c
    header:            Header                   // +0x00 (16 B)
    window_count:      u32                      // +0x10 number of WindowSummary entries following
    active_workspace:  u32                      // +0x14 current workspace index (0..MAX_WORKSPACES-1)
    workspace_count:   u32                      // +0x18 total active workspaces
    has_maximized:     u32                      // +0x1C 1 if any visible window on active workspace is maximized
    overview_active:   u32                      // +0x20 1 if Multitasking View is open
    theme:             u32                      // +0x24 current THEME_*
    accent:            u32                      // +0x28 current ACCENT_*
    scale_q16:         u32                      // +0x2C current Q16.16 display scale
end
assert WindowListHeader.SIZE == 48

struct WindowSummary, layout=c
    surface_id:        u32                      // +0x00 unique surface id
    workspace:         u32                      // +0x04 workspace index
    states:            u32                      // +0x08 STATE_* bitmask
    title_len:         u16                      // +0x0C bytes in title
    app_id_len:        u16                      // +0x0E bytes in app_id
    title:             u8[32]                   // +0x10 short UTF-8 title
    app_id:            u8[32]                   // +0x30 short UTF-8 app_id
end
assert WindowSummary.SIZE == 80

struct LaunchRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    path_len:          u32                      // +0x10 bytes in path (0..63)
    _pad:              u32                      // +0x14 0
    path:              u8[64]                   // +0x18 e.g. "/Applications/Showcase.app"
end
assert LaunchRequest.SIZE == 88

struct DragRequest, layout=c
    header:            Header                   // +0x00 (16 B; serial = live press_serial)
    kind:              u32                      // +0x10 1=app_bundle, 2=file, 3=text
    payload_len:       u32                      // +0x14 0..63
    payload:           u8[64]                   // +0x18 e.g. "/Applications/Showcase.app"
end
assert DragRequest.SIZE == 88

struct NotifyMessage, layout=c
    header:            Header                   // +0x00 (16 B)
    urgency:           u32                      // +0x10 0=low, 1=normal, 2=critical
    title_len:         u16                      // +0x14 0..47
    body_len:          u16                      // +0x16 0..95
    icon_len:          u16                      // +0x18 0..47
    _pad:              u16                      // +0x1A 0
    title:             u8[48]                   // +0x1C UTF-8 title
    body:              u8[96]                   // +0x4C UTF-8 body
    icon:              u8[48]                   // +0xAC icon name in icons.vpk
end
assert NotifyMessage.SIZE == 220

struct PrefsRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    night_light:       u32                      // +0x10 0..100 (0xFFFFFFFF = unchanged)
    hot_corners:       u32                      // +0x14 packed 4x u8 (TL|TR<<8|BL<<16|BR<<24; 0xFFFFFFFF = unchanged)
    dock_intellihide:  u32                      // +0x18 0/1 (0xFFFFFFFF = unchanged)
    onboarding_done:   u32                      // +0x1C 0/1 (0xFFFFFFFF = unchanged)
    clock_24h:         u32                      // +0x20 0/1 (0xFFFFFFFF = unchanged)
    dnd_enabled:       u32                      // +0x24 0/1 (0xFFFFFFFF = unchanged)
    dock_icon_size:    u32                      // +0x28 36..64 pt (default 48; 0xFFFFFFFF = unchanged)
    text_scale:        u32                      // +0x2C 0=Default, 1=Large, 2=Larger (0xFFFFFFFF = unchanged)
    natural_scroll:    u32                      // +0x30 0=classic, 1=natural [default] (0xFFFFFFFF = unchanged)
    reduce_motion:     u32                      // +0x34 0=smooth [default], 1=reduce motion (0xFFFFFFFF = unchanged)
end
assert PrefsRequest.SIZE == 56

struct FontRequest, layout=c
    header:            Header                   // +0x00 (16 B)
    path_len:          u32                      // +0x10 0..127 (0 = restore bundled default system font)
    role_hint:         u32                      // +0x14 0xFF = auto-detect, 0 = sans, 2 = mono
    path:              u8[128]                  // +0x18 UTF-8 GeodeFS path (e.g. "Home/Fonts/Custom.ttf" or "Settings/Fonts/custom.glyf")
end
assert FontRequest.SIZE == 152

struct AppCatalogHeader, layout=c
    header:            Header                   // +0x00 (16 B)
    entry_count:       u32                      // +0x10 number of AppCatalogEntry records following (0..24)
    _pad:              u32                      // +0x14 0
end
assert AppCatalogHeader.SIZE == 24

struct AppCatalogEntry, layout=c
    name_len:          u16                      // +0x00 0..31
    category_len:      u16                      // +0x02 0..23
    path_len:          u16                      // +0x04 0..47
    icon_len:          u16                      // +0x06 0..39
    name:              u8[32]                   // +0x08 e.g. "Showcase"
    category:          u8[24]                   // +0x28 e.g. "Development"
    path:              u8[48]                   // +0x40 e.g. "Applications/Showcase.app"
    icon:              u8[40]                   // +0x70 e.g. "applications-development"
end
assert AppCatalogEntry.SIZE == 152

struct DisplayInfoMsg, layout=c
    header:            Header                   // +0x00 (16 B)
    width_px:          u32                      // +0x10 physical width (px)
    height_px:         u32                      // +0x14 physical height (px)
    refresh_mhz:       u32                      // +0x18 refresh rate in millihertz (e.g. 60000 = 60 Hz; 0 if unknown)
    phys_w_mm:         u32                      // +0x1C physical width in mm (0 if unknown)
    phys_h_mm:         u32                      // +0x20 physical height in mm (0 if unknown)
    ppi:               u32                      // +0x24 computed pixels per inch (0 if unknown)
    flags:             u32                      // +0x28 bit0 = DISPLAY_FLAG_HAS_EDID
    model_len:         u32                      // +0x2C bytes in model (0..31)
    model:             u8[32]                   // +0x30 NUL-terminated EDID model / manufacturer string
end
assert DisplayInfoMsg.SIZE == 80
