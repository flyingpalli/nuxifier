---Isolated `nvim -l` subprocess worker that renders PNG formula previews onto an X11 child
---subwindow parented to Alacritty (or any X11 terminal) using LuaJIT FFI (`libX11` + `libcairo`).
---Reads newline-delimited JSON commands on stdin (`show`, `hide`, `quit`).

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef([[
  typedef unsigned long XID;
  typedef XID Window;
  typedef XID Drawable;
  typedef XID Pixmap;
  typedef XID Colormap;
  typedef XID Cursor;
  typedef XID Atom;
  typedef unsigned long VisualID;
  typedef int Bool;
  typedef int Status;
  typedef struct _XDisplay Display;
  typedef struct _XScreen Screen;

  typedef struct {
    void *ext_data;
    VisualID visualid;
    int c_class;
    unsigned long red_mask, green_mask, blue_mask;
    int bits_per_rgb;
    int map_entries;
  } Visual;

  typedef struct {
    Pixmap background_pixmap;
    unsigned long background_pixel;
    Pixmap border_pixmap;
    unsigned long border_pixel;
    int bit_gravity;
    int win_gravity;
    int backing_store;
    unsigned long backing_planes;
    unsigned long backing_pixel;
    Bool save_under;
    long event_mask;
    long do_not_propagate_mask;
    Bool override_redirect;
    Colormap colormap;
    Cursor cursor;
  } XSetWindowAttributes;

  typedef struct {
    int x, y;
    int width, height;
    int border_width;
    int depth;
    Visual *visual;
    Window root;
    int c_class;
    int bit_gravity;
    int win_gravity;
    int backing_store;
    unsigned long backing_planes;
    unsigned long backing_pixel;
    Bool save_under;
    Colormap colormap;
    Bool map_installed;
    int map_state;
    long all_event_masks;
    long your_event_mask;
    long do_not_propagate_mask;
    Bool override_redirect;
    Screen *screen;
  } XWindowAttributes;

  typedef struct {
    int type;
    Display *display;
    XID resourceid;
    unsigned long serial;
    unsigned char error_code;
    unsigned char request_code;
    unsigned char minor_code;
  } XErrorEvent;

  typedef union _XEvent {
    int type;
    long pad[24];
  } XEvent;

  typedef int (*XErrorHandler)(Display *, XErrorEvent *);

  Display *XOpenDisplay(const char *display_name);
  int XCloseDisplay(Display *display);
  int XConnectionNumber(Display *display);
  Window XDefaultRootWindow(Display *display);
  char *XResourceManagerString(Display *display);
  XErrorHandler XSetErrorHandler(XErrorHandler handler);
  Status XGetWindowAttributes(Display *display, Window w, XWindowAttributes *window_attributes_return);
  Window XCreateWindow(
    Display *display,
    Window parent,
    int x,
    int y,
    unsigned int width,
    unsigned int height,
    unsigned int border_width,
    int depth,
    unsigned int c_class,
    Visual *visual,
    unsigned long valuemask,
    XSetWindowAttributes *attributes
  );
  int XDestroyWindow(Display *display, Window w);
  int XMapRaised(Display *display, Window w);
  int XUnmapWindow(Display *display, Window w);
  int XMoveResizeWindow(Display *display, Window w, int x, int y, unsigned int width, unsigned int height);
  Pixmap XCreatePixmap(Display *display, Drawable d, unsigned int width, unsigned int height, unsigned int depth);
  int XFreePixmap(Display *display, Pixmap pixmap);
  int XSetWindowBackgroundPixmap(Display *display, Window w, Pixmap background_pixmap);
  int XClearWindow(Display *display, Window w);
  int XFlush(Display *display);
  int XSync(Display *display, Bool discard);
  int XPending(Display *display);
  int XNextEvent(Display *display, XEvent *event_return);
  Atom XInternAtom(Display *display, const char *atom_name, Bool only_if_exists);
  int XGetWindowProperty(
    Display *display,
    Window w,
    Atom property,
    long long_offset,
    long long_length,
    Bool delete,
    Atom req_type,
    Atom *actual_type_return,
    int *actual_format_return,
    unsigned long *nitems_return,
    unsigned long *bytes_after_return,
    unsigned char **prop_return
  );
  int XFree(void *data);

  void XShapeCombineRectangles(
    Display *display,
    Window dest,
    int dest_kind,
    int x_off,
    int y_off,
    void *rectangles,
    int n_rects,
    int op,
    int ordering
  );

  typedef struct _cairo cairo_t;
  typedef struct _cairo_surface cairo_surface_t;

  cairo_surface_t *cairo_xlib_surface_create(
    Display *dpy,
    Drawable drawable,
    Visual *visual,
    int width,
    int height
  );
  cairo_surface_t *cairo_image_surface_create_from_png(const char *filename);
  int cairo_surface_status(cairo_surface_t *surface);
  int cairo_image_surface_get_width(cairo_surface_t *surface);
  int cairo_image_surface_get_height(cairo_surface_t *surface);
  void cairo_surface_flush(cairo_surface_t *surface);
  void cairo_surface_destroy(cairo_surface_t *surface);

  cairo_t *cairo_create(cairo_surface_t *target);
  void cairo_destroy(cairo_t *cr);
  void cairo_set_operator(cairo_t *cr, int op);
  void cairo_set_source_rgba(cairo_t *cr, double red, double green, double blue, double alpha);
  void cairo_paint(cairo_t *cr);
  void cairo_save(cairo_t *cr);
  void cairo_restore(cairo_t *cr);
  void cairo_translate(cairo_t *cr, double tx, double ty);
  void cairo_scale(cairo_t *cr, double sx, double sy);
  void cairo_set_source_surface(cairo_t *cr, cairo_surface_t *surface, double x, double y);
]])

---Compute exact pixel `(x_px, y_px, box_w, box_h)` inside `parent_win` from cell metrics and padding.
---@param cmd table
---@param attr { width: integer, height: integer }
---@param scale_resolver fun(cmd: table): number
---@return integer x_px
---@return integer y_px
---@return integer box_w
---@return integer box_h
local function compute_pixel_rect_pure(cmd, attr, scale_resolver)
  local cell_w = tonumber(cmd.cell_w) or 0
  local cell_h = tonumber(cmd.cell_h) or 0
  local has_px = cmd.has_pixel_size == true
  local term_cols = tonumber(cmd.term_cols) or 0
  local term_rows = tonumber(cmd.term_rows) or 0

  if (not has_px or cell_w <= 0 or cell_h <= 0) and term_cols > 0 and term_rows > 0 and attr.width > 0 and attr.height > 0 then
    cell_w = attr.width / term_cols
    cell_h = attr.height / term_rows
  end
  cell_w = math.max(4.0, (cell_w > 0) and cell_w or 10.0)
  cell_h = math.max(8.0, (cell_h > 0) and cell_h or 20.0)

  local row1 = math.max(1, tonumber(cmd.row) or 1)
  local col1 = math.max(1, tonumber(cmd.col) or 1)
  local cols = math.max(2, tonumber(cmd.cols) or 10)
  local rows = math.max(1, tonumber(cmd.rows) or 2)
  local grid_w = tonumber(cmd.grid_w) or 0
  local grid_h = tonumber(cmd.grid_h) or 0
  local rem_x = (grid_w > 0 and attr.width > grid_w) and (attr.width - grid_w) or 0
  local rem_y = (grid_h > 0 and attr.height > grid_h) and (attr.height - grid_h) or 0

  local pad_x = 0
  local pad_y = 0
  if type(cmd.x11_padding) == "table" then
    pad_x = math.max(0, math.floor(tonumber(cmd.x11_padding[1] or cmd.x11_padding.x) or 0))
    pad_y = math.max(0, math.floor(tonumber(cmd.x11_padding[2] or cmd.x11_padding.y) or 0))
  elseif type(cmd.alacritty_padding) == "table" then
    if cmd.alacritty_padding.dynamic == true then
      pad_x = math.floor(rem_x / 2)
      pad_y = math.floor(rem_y / 2)
    else
      local sf = scale_resolver(cmd)
      pad_x = math.floor((tonumber(cmd.alacritty_padding.x) or 0) * sf)
      pad_y = math.floor((tonumber(cmd.alacritty_padding.y) or 0) * sf)
      if grid_w > 0 then
        pad_x = math.min(pad_x, rem_x)
      end
      if grid_h > 0 then
        pad_y = math.min(pad_y, rem_y)
      end
    end
  else
    pad_x = math.floor(rem_x / 2)
    pad_y = math.floor(rem_y / 2)
  end

  local x_px = math.max(0, math.floor(pad_x + (col1 - 1) * cell_w + 0.5))
  local y_px = math.max(0, math.floor(pad_y + (row1 - 1) * cell_h + 0.5))
  local box_w = math.max(8, math.floor(cols * cell_w + 0.5))
  local box_h = math.max(8, math.floor(rows * cell_h + 0.5))

  if x_px + box_w > attr.width then
    box_w = math.max(8, attr.width - x_px)
  end
  if y_px + box_h > attr.height then
    box_h = math.max(8, attr.height - y_px)
  end

  return x_px, y_px, box_w, box_h
end

-- Pure geometry CLI test entrypoint (does not open an X11 display or map any window).
if type(_G.arg) == "table" and _G.arg[1] == "--compute-rect" and type(_G.arg[2]) == "string" then
  local payload = vim.json.decode(_G.arg[2])
  local x, y, w, h = compute_pixel_rect_pure(payload.cmd, payload.attr, function(c)
    return tonumber(c.scale_factor) or 1.0
  end)
  io.stdout:write(vim.json.encode({ x = x, y = y, width = w, height = h }) .. "\n")
  os.exit(0)
end

local ok_x11, x11 = pcall(ffi.load, "X11")
local ok_cairo, cairo = pcall(ffi.load, "cairo")
local ok_xext, xext = pcall(ffi.load, "Xext")

if not ok_x11 or not ok_cairo then
  os.exit(1)
end

local INPUT_OUTPUT = 1
local CW_BACK_PIXEL = bit.lshift(1, 1)
local CW_BORDER_PIXEL = bit.lshift(1, 3)
local CW_COLORMAP = bit.lshift(1, 13)
local SHAPE_SET = 0
local SHAPE_INPUT = 2
local CAIRO_OPERATOR_SOURCE = 1
local CAIRO_OPERATOR_OVER = 2
local IS_VIEWABLE = 2

local had_x_error = false
local err_cb = ffi.cast("XErrorHandler", function()
  had_x_error = true
  return 0
end)
x11.XSetErrorHandler(err_cb)

local dpy = x11.XOpenDisplay(nil)
if dpy == nil then
  os.exit(1)
end

local child_win = 0
local current_parent = 0
local mapped = false
local cached_xft_scale = nil

---Read `Xft.dpi` from the X11 resource manager string and convert to a scale factor (`dpi / 96`).
---@param cmd table
---@return number
local function resolve_scale_factor(cmd)
  local env_scale = tonumber(cmd.scale_factor)
  if env_scale and env_scale > 0 then
    return env_scale
  end
  if cached_xft_scale == nil then
    local scale = 1.0
    local res_ptr = x11.XResourceManagerString(dpy)
    if res_ptr ~= nil then
      local res_str = ffi.string(res_ptr)
      local dpi_str = res_str:match("Xft%.dpi:%s*([%d%.]+)")
      local dpi = tonumber(dpi_str)
      if dpi and dpi >= 48 and dpi <= 960 then
        scale = dpi / 96.0
      end
    end
    cached_xft_scale = scale
  end
  return cached_xft_scale
end

---Compute exact pixel `(x_px, y_px, box_w, box_h)` inside `parent_win` from cell metrics and padding.
---@param cmd table
---@param attr any
---@return integer x_px
---@return integer y_px
---@return integer box_w
---@return integer box_h
local function compute_pixel_rect(cmd, attr)
  return compute_pixel_rect_pure(cmd, attr, resolve_scale_factor)
end

---Query `_NET_ACTIVE_WINDOW` on the root X11 window as a fallback when `WINDOWID` is unset.
---@return number
local function get_active_x11_window()
  local root_win = x11.XDefaultRootWindow(dpy)
  local atom = x11.XInternAtom(dpy, "_NET_ACTIVE_WINDOW", 1)
  if atom == 0 then
    return 0
  end
  local actual_type = ffi.new("Atom[1]")
  local actual_format = ffi.new("int[1]")
  local nitems = ffi.new("unsigned long[1]")
  local bytes_after = ffi.new("unsigned long[1]")
  local prop = ffi.new("unsigned char *[1]")

  local status = x11.XGetWindowProperty(
    dpy,
    root_win,
    atom,
    0,
    1,
    0,
    0,
    actual_type,
    actual_format,
    nitems,
    bytes_after,
    prop
  )
  if status ~= 0 or prop[0] == nil then
    return 0
  end
  local win_id = 0
  if nitems[0] >= 1 and actual_format[0] == 32 then
    local ptr = ffi.cast("unsigned long *", prop[0])
    win_id = tonumber(ptr[0]) or 0
  end
  x11.XFree(prop[0])
  return win_id
end

---Resolve a viewable parent X11 window and fetch its `XWindowAttributes`.
---@param preferred_id number | nil
---@return number parent_id
---@return any attr
local function resolve_parent_window(preferred_id)
  local attr = ffi.new("XWindowAttributes")
  local cand = tonumber(preferred_id) or 0
  if cand > 0 then
    had_x_error = false
    if x11.XGetWindowAttributes(dpy, cand, attr) ~= 0 and not had_x_error and attr.map_state == IS_VIEWABLE then
      return cand, attr
    end
  end

  local active = get_active_x11_window()
  if active > 0 then
    had_x_error = false
    if x11.XGetWindowAttributes(dpy, active, attr) ~= 0 and not had_x_error and attr.map_state == IS_VIEWABLE then
      return active, attr
    end
  end
  return 0, nil
end

---Parse a 6-digit hex color string into `(r, g, b)` floats in `[0..1]`.
---@param hex string | nil
---@return number r
---@return number g
---@return number b
local function parse_hex_rgb(hex)
  local clean = tostring(hex or "1e1e2e"):gsub("^#", "")
  if not clean:match("^%x%x%x%x%x%x$") then
    clean = "1e1e2e"
  end
  return tonumber(clean:sub(1, 2), 16) / 255.0,
    tonumber(clean:sub(3, 4), 16) / 255.0,
    tonumber(clean:sub(5, 6), 16) / 255.0
end

local function destroy_child()
  if child_win ~= 0 then
    x11.XDestroyWindow(dpy, child_win)
    x11.XFlush(dpy)
    child_win = 0
    current_parent = 0
    mapped = false
  end
end

local function hide_child()
  if child_win ~= 0 and mapped then
    x11.XUnmapWindow(dpy, child_win)
    x11.XFlush(dpy)
    mapped = false
  end
end

---@param cmd table
local function show_image(cmd)
  local png_path = cmd.png_path
  if type(png_path) ~= "string" or png_path == "" then
    return
  end

  local parent_id, attr = resolve_parent_window(cmd.window_id)
  if parent_id == 0 or not attr then
    return
  end

  local x_px, y_px, box_w, box_h = compute_pixel_rect(cmd, attr)

  if child_win ~= 0 and current_parent ~= parent_id then
    destroy_child()
  end

  if child_win == 0 then
    local swa = ffi.new("XSetWindowAttributes")
    swa.background_pixel = 0
    swa.border_pixel = 0
    swa.colormap = attr.colormap
    local mask = bit.bor(CW_BACK_PIXEL, CW_BORDER_PIXEL, CW_COLORMAP)
    had_x_error = false
    child_win = x11.XCreateWindow(
      dpy,
      parent_id,
      x_px,
      y_px,
      box_w,
      box_h,
      0,
      attr.depth,
      INPUT_OUTPUT,
      attr.visual,
      mask,
      swa
    )
    x11.XSync(dpy, 0)
    if child_win == 0 or had_x_error then
      child_win = 0
      return
    end
    current_parent = parent_id

    -- Pass all mouse clicks and scroll events straight through to Alacritty.
    if ok_xext then
      pcall(function()
        xext.XShapeCombineRectangles(dpy, child_win, SHAPE_INPUT, 0, 0, nil, 0, SHAPE_SET, 0)
      end)
    end
  else
    x11.XMoveResizeWindow(dpy, child_win, x_px, y_px, box_w, box_h)
  end

  local img_surf = cairo.cairo_image_surface_create_from_png(png_path)
  if img_surf == nil or cairo.cairo_surface_status(img_surf) ~= 0 then
    if img_surf ~= nil then
      cairo.cairo_surface_destroy(img_surf)
    end
    return
  end

  local img_w = cairo.cairo_image_surface_get_width(img_surf)
  local img_h = cairo.cairo_image_surface_get_height(img_surf)
  if img_w <= 0 or img_h <= 0 then
    cairo.cairo_surface_destroy(img_surf)
    return
  end

  local pixmap = x11.XCreatePixmap(dpy, child_win, box_w, box_h, attr.depth)
  if pixmap == 0 then
    cairo.cairo_surface_destroy(img_surf)
    return
  end

  local xlib_surf = cairo.cairo_xlib_surface_create(dpy, pixmap, attr.visual, box_w, box_h)
  local cr = cairo.cairo_create(xlib_surf)

  local bg_r, bg_g, bg_b = parse_hex_rgb(cmd.bg_hex)
  local bg_alpha = tonumber(cmd.bg_alpha) or 1.0
  cairo.cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE)
  cairo.cairo_set_source_rgba(cr, bg_r, bg_g, bg_b, bg_alpha)
  cairo.cairo_paint(cr)

  local avail_w = math.max(4, box_w - 6)
  local avail_h = math.max(4, box_h - 4)
  local scale = math.min(1.0, avail_w / img_w, avail_h / img_h)
  local draw_w = img_w * scale
  local draw_h = img_h * scale
  local off_x = math.floor((box_w - draw_w) / 2)
  local off_y = math.floor((box_h - draw_h) / 2)

  cairo.cairo_save(cr)
  cairo.cairo_set_operator(cr, CAIRO_OPERATOR_OVER)
  cairo.cairo_translate(cr, off_x, off_y)
  cairo.cairo_scale(cr, scale, scale)
  cairo.cairo_set_source_surface(cr, img_surf, 0, 0)
  cairo.cairo_paint(cr)
  cairo.cairo_restore(cr)

  cairo.cairo_surface_flush(xlib_surf)
  cairo.cairo_destroy(cr)
  cairo.cairo_surface_destroy(xlib_surf)
  cairo.cairo_surface_destroy(img_surf)

  x11.XSetWindowBackgroundPixmap(dpy, child_win, pixmap)
  x11.XFreePixmap(dpy, pixmap)
  if not mapped then
    x11.XMapRaised(dpy, child_win)
    mapped = true
  end
  x11.XClearWindow(dpy, child_win)
  x11.XFlush(dpy)
end

---@param cmd table
local function move_image(cmd)
  if child_win == 0 or not mapped then
    return
  end
  local parent_id, attr = resolve_parent_window(cmd.window_id)
  if parent_id == 0 or not attr or parent_id ~= current_parent then
    return
  end
  local x_px, y_px, box_w, box_h = compute_pixel_rect(cmd, attr)
  x11.XMoveResizeWindow(dpy, child_win, x_px, y_px, box_w, box_h)
  x11.XFlush(dpy)
end

-- Drain any incoming X11 replies/events on the display fd so the socket never stalls.
local xfd = x11.XConnectionNumber(dpy)
local xpoll = vim.uv.new_poll(xfd)
local xev = ffi.new("XEvent")
if xpoll then
  xpoll:start("r", function()
    while x11.XPending(dpy) > 0 do
      x11.XNextEvent(dpy, xev)
    end
  end)
end

-- Read newline-delimited JSON commands on stdin fd 0 via libuv pipe.
local stdin_pipe = vim.uv.new_pipe(false)
stdin_pipe:open(0)
local line_buf = ""
local should_quit = false

local function shutdown_and_exit()
  should_quit = true
  if xpoll and not xpoll:is_closing() then
    xpoll:stop()
    xpoll:close()
  end
  if stdin_pipe and not stdin_pipe:is_closing() then
    stdin_pipe:read_stop()
    stdin_pipe:close()
  end
  destroy_child()
  x11.XCloseDisplay(dpy)
  os.exit(0)
end

stdin_pipe:read_start(function(err, chunk)
  if err or not chunk then
    vim.schedule(shutdown_and_exit)
    return
  end
  line_buf = line_buf .. chunk
  local batch = {}
  while true do
    local nl = line_buf:find("\n", 1, true)
    if not nl then
      break
    end
    local line = line_buf:sub(1, nl - 1)
    line_buf = line_buf:sub(nl + 1)
    if vim.trim(line) ~= "" then
      local ok, cmd = pcall(vim.json.decode, line)
      if ok and type(cmd) == "table" then
        if cmd.action == "quit" then
          vim.schedule(shutdown_and_exit)
          return
        end
        table.insert(batch, cmd)
      end
    end
  end

  if #batch == 0 then
    return
  end

  -- Coalesce rapid updates inside one read chunk so only the latest visual state paints.
  local pending_show = nil
  local pending_move = nil
  local final_hide = false
  for _, cmd in ipairs(batch) do
    if cmd.action == "show" then
      pending_show = cmd
      pending_move = nil
      final_hide = false
    elseif cmd.action == "move" then
      if pending_show then
        for _, k in ipairs({
          "row",
          "col",
          "cols",
          "rows",
          "cell_w",
          "cell_h",
          "has_pixel_size",
          "grid_w",
          "grid_h",
          "term_cols",
          "term_rows",
          "x11_padding",
          "alacritty_padding",
          "scale_factor",
          "window_id",
        }) do
          if cmd[k] ~= nil then
            pending_show[k] = cmd[k]
          end
        end
      else
        pending_move = cmd
      end
      final_hide = false
    elseif cmd.action == "hide" then
      pending_show = nil
      pending_move = nil
      final_hide = true
    end
  end

  if final_hide then
    hide_child()
  elseif pending_show then
    show_image(pending_show)
  elseif pending_move then
    move_image(pending_move)
  end
end)

-- Keep the `nvim -l` libuv event loop running until stdin closes or `quit` arrives.
while not should_quit do
  vim.uv.run("once")
end
