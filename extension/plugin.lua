----------------------------------------------------------------------
-- Aseprite MCP Pro - Plugin (Single-File Merged Build)
-- WebSocket client that connects to the MCP server and dispatches
-- JSON-RPC commands to Lua command handlers.
-- All command modules, utilities, and base helpers are inlined here
-- to avoid multiple security permission dialogs.
----------------------------------------------------------------------

-- Base64 encoder/decoder (global, used by command handlers at runtime)
local _base64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
_G.MCP_BASE64 = {
  encode = function(data)
    return ((data:gsub(".", function(x)
      local r, b2 = "", x:byte()
      for i = 8, 1, -1 do
        r = r .. (b2 % 2 ^ i - b2 % 2 ^ (i - 1) > 0 and "1" or "0")
      end
      return r
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
      if #x < 6 then return "" end
      local c = 0
      for i = 1, 6 do
        c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0)
      end
      return _base64_chars:sub(c + 1, c + 1)
    end) .. ({ "", "==", "=" })[#data % 3 + 1])
  end,
  decode = function(data)
    data = string.gsub(data, "[^" .. _base64_chars .. "=]", "")
    return (data:gsub(".", function(x)
      if x == "=" then return "" end
      local r, f = "", (_base64_chars:find(x) - 1)
      for i = 6, 1, -1 do
        r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0")
      end
      return r
    end):gsub("%d%d%d?%d?%d?%d?%d?%d?", function(x)
      if #x ~= 8 then return "" end
      local c = 0
      for i = 1, 8 do
        c = c + (x:sub(i, i) == "1" and 2 ^ (8 - i) or 0)
      end
      return string.char(c)
    end))
  end,
}

-- Configuration
local DEFAULT_PORT = 6515
local PORT_MIN = 6515
local PORT_MAX = 6519
local CHECK_INTERVAL_SECONDS = 0.5
-- If no message (incl. server pings) arrives within this window, treat the
-- connection as dead and force a reconnect even if no CLOSE/ERROR event fired.
local STALE_SECONDS = 20
local VERSION = "1.3.6"

-- State
local ws = nil
local connected = false
local handlers = {}
local reconnect_timer = nil
local port = DEFAULT_PORT
local quiet_seconds = 0 -- since the last message, see start_health_check
local plugin_ref = nil
-- Connection diagnostics for get_server_info (defined with the connection code).
local connection_info = nil

----------------------------------------------------------------------
-- Logging
-- print() opens Aseprite's Console window over the canvas, so routine
-- messages (connect/reconnect/stale cycles) must never go through it by
-- default. Every message lands in a small ring buffer (exposed through
-- get_server_info.recent_log and the Status dialog); it is echoed to the
-- console only when the user opts into "verbose logging" in MCP Pro: Settings.
----------------------------------------------------------------------
local LOG_MAX_LINES = 50
local log_lines = {}
local verbose_logging = false

local function log(msg)
  local line = os.date("%H:%M:%S") .. " " .. tostring(msg)
  log_lines[#log_lines + 1] = line
  while #log_lines > LOG_MAX_LINES do
    table.remove(log_lines, 1)
  end
  if verbose_logging then
    print("[MCP] " .. tostring(msg))
  end
end

local function recent_log()
  local copy = {}
  for i, l in ipairs(log_lines) do copy[i] = l end
  return copy
end

-- Godot auto-sync state (functions defined further below; declared here so
-- save_sprite can notify it).
local autosync = {}

----------------------------------------------------------------------
-- JSON (Aseprite built-in)
----------------------------------------------------------------------
local json = json

----------------------------------------------------------------------
-- Utility: Color
----------------------------------------------------------------------
local color_util = {}

function color_util.from_hex(hex)
  if not hex then return Color(0, 0, 0, 255) end
  hex = hex:gsub("^#", "")
  local r, g, b, a
  if #hex == 3 then
    r = tonumber(hex:sub(1, 1) .. hex:sub(1, 1), 16)
    g = tonumber(hex:sub(2, 2) .. hex:sub(2, 2), 16)
    b = tonumber(hex:sub(3, 3) .. hex:sub(3, 3), 16)
    a = 255
  elseif #hex == 6 then
    r = tonumber(hex:sub(1, 2), 16)
    g = tonumber(hex:sub(3, 4), 16)
    b = tonumber(hex:sub(5, 6), 16)
    a = 255
  elseif #hex == 8 then
    r = tonumber(hex:sub(1, 2), 16)
    g = tonumber(hex:sub(3, 4), 16)
    b = tonumber(hex:sub(5, 6), 16)
    a = tonumber(hex:sub(7, 8), 16)
  else
    return Color(0, 0, 0, 255)
  end
  return Color(r or 0, g or 0, b or 0, a or 255)
end

-- Strict reading of a colour: #RGB, #RGBA, #RRGGBB or #RRGGBBAA (the # is
-- optional). nil for everything else, so a typo is reported and not drawn black.
function color_util.parse(hex)
  if type(hex) ~= "string" then return nil end
  local h = hex:gsub("^#", "")
  if h == "" or h:find("%X") then return nil end
  if #h == 3 or #h == 4 then h = h:gsub(".", "%0%0") end
  if #h ~= 6 and #h ~= 8 then return nil end
  local n = {}
  for i = 1, #h, 2 do n[#n + 1] = tonumber(h:sub(i, i + 1), 16) end
  return Color { r = n[1], g = n[2], b = n[3], a = n[4] or 255 }
end

-- The index an indexed sprite never shows (its "transparent colour"); nil when
-- there is none: other colour modes, and the Background layer, which has no
-- transparent pixels.
function color_util.clear_index(sprite, layer)
  if sprite.colorMode ~= ColorMode.INDEXED or (layer and layer.isBackground) then return nil end
  return sprite.transparentColor
end

-- What a stored pixel looks like on the canvas.
-- The palette that counts on a frame. Most sprites have only one; without a
-- frame it is the one the current command works on (base.frame sets it).
function color_util.palette(sprite, frame_number)
  local found = sprite.palettes[1]
  frame_number = frame_number or color_util.frame
  if frame_number and #sprite.palettes > 1 then
    for i = 1, #sprite.palettes do -- (ipairs runs past the end here)
      local p = sprite.palettes[i]
      if p.frameNumber <= frame_number then found = p end
    end
  end
  return found
end

-- What a palette entry looks like on the background of an indexed sprite:
-- Aseprite draws it over the color of the transparent entry.
function color_util.on_background(palette, c, clear)
  local under = clear < #palette and palette:getColor(clear) or Color { r = 0, g = 0, b = 0 }
  local function part(a, b) return (a * c.alpha + b * (255 - c.alpha) + 127) // 255 end
  return Color { r = part(c.red, under.red), g = part(c.green, under.green), b = part(c.blue, under.blue), a = 255 }
end

function color_util.of_pixel(sprite, value, layer, frame_number)
  if value == color_util.clear_index(sprite, layer) then return Color { r = 0, g = 0, b = 0, a = 0 } end
  local c = color_util.pixel_to_color(value, sprite.colorMode, sprite.colorMode == ColorMode.INDEXED and color_util.palette(sprite, frame_number) or nil)
  if layer and layer.isBackground then
    if sprite.colorMode == ColorMode.INDEXED then return color_util.on_background(color_util.palette(sprite, frame_number), c, sprite.transparentColor) end
    c = Color { r = c.red, g = c.green, b = c.blue, a = 255 }
  end
  return c
end

-- The pixel value that looks most like a colour. In an indexed sprite the
-- transparent index is never used for a visible colour, and a transparent
-- colour always becomes that index.
function color_util.to_pixel(sprite, color, layer, frame_number)
  if sprite.colorMode ~= ColorMode.INDEXED then
    return color_util.color_to_pixel(color, sprite.colorMode)
  end
  local clear = color_util.clear_index(sprite, layer)
  if color.alpha == 0 and clear then return clear end
  local pal = color_util.palette(sprite, frame_number)
  local best, best_dist = clear or 0, math.huge
  for i = 0, #pal - 1 do
    if i ~= clear then
      local pc = pal:getColor(i)
      if layer and layer.isBackground then pc = color_util.on_background(pal, pc, sprite.transparentColor) end
      local dr, dg, db, da = pc.red - color.red, pc.green - color.green, pc.blue - color.blue, pc.alpha - color.alpha
      local dist = dr * dr + dg * dg + db * db + da * da
      if dist < best_dist then best, best_dist = i, dist end
    end
  end
  return best
end

-- The colour a drawing tool really leaves when it differs from the one asked
-- for (palette or grayscale sprites); nil when it is the same.
function color_util.drawn_as(sprite, color, layer, frame_number)
  local got = color_util.of_pixel(sprite, color_util.to_pixel(sprite, color, layer, frame_number), layer, frame_number)
  if got.alpha == 0 and color.alpha == 0 then return nil end
  local a, b = color_util.to_hex(got, true), color_util.to_hex(color, true)
  if a ~= b then return a end
  return nil
end

function color_util.to_hex(color, include_alpha)
  if include_alpha and color.alpha < 255 then
    return string.format("#%02X%02X%02X%02X",
      color.red, color.green, color.blue, color.alpha)
  end
  return string.format("#%02X%02X%02X",
    color.red, color.green, color.blue)
end

-- Always 8 digits (#RRGGBBAA), so a get_image_data(hex_array) -> set_image_data
-- round-trip is byte-identical regardless of opacity.
function color_util.to_hex8(color)
  return string.format("#%02X%02X%02X%02X",
    color.red, color.green, color.blue, color.alpha)
end

function color_util.pixel_to_color(pixel_value, color_mode, palette)
  if color_mode == ColorMode.RGB then
    local r = app.pixelColor.rgbaR(pixel_value)
    local g = app.pixelColor.rgbaG(pixel_value)
    local b = app.pixelColor.rgbaB(pixel_value)
    local a = app.pixelColor.rgbaA(pixel_value)
    return Color(r, g, b, a)
  elseif color_mode == ColorMode.GRAYSCALE then
    local v = app.pixelColor.grayaV(pixel_value)
    local a = app.pixelColor.grayaA(pixel_value)
    return Color(v, v, v, a)
  elseif color_mode == ColorMode.INDEXED then
    if palette and pixel_value >= 0 and pixel_value < #palette then
      return palette:getColor(pixel_value)
    end
    return Color(0, 0, 0, 0)
  end
  return Color(0, 0, 0, 255)
end

function color_util.color_to_pixel(color, color_mode, palette)
  if color_mode == ColorMode.RGB then
    return app.pixelColor.rgba(color.red, color.green, color.blue, color.alpha)
  elseif color_mode == ColorMode.GRAYSCALE then
    -- The small part more: grey 128 adds up to 127.99999999999999.
    local v = math.floor(0.299 * color.red + 0.587 * color.green + 0.114 * color.blue + 1e-6)
    return app.pixelColor.graya(v, color.alpha)
  elseif color_mode == ColorMode.INDEXED then
    if palette then
      local best_idx = 0
      local best_dist = math.huge
      for i = 0, #palette - 1 do
        local pc = palette:getColor(i)
        local dr = pc.red - color.red
        local dg = pc.green - color.green
        local db = pc.blue - color.blue
        local da = pc.alpha - color.alpha
        local dist = dr * dr + dg * dg + db * db + da * da
        if dist < best_dist then
          best_dist = dist
          best_idx = i
        end
      end
      return best_idx
    end
    return 0
  end
  return 0
end

----------------------------------------------------------------------
-- Utility: Enum name mapping (tostring(enum) yields the raw integer, which
-- cannot be fed back to setters that expect names — return the names instead).
----------------------------------------------------------------------
local enum_util = {}

function enum_util.color_mode_name(mode)
  if mode == ColorMode.RGB then return "rgba" end
  if mode == ColorMode.GRAYSCALE then return "grayscale" end
  if mode == ColorMode.INDEXED then return "indexed" end
  if mode == ColorMode.TILEMAP then return "tilemap" end
  return "rgba"
end

function enum_util.blend_mode_name(mode)
  if mode == nil then return "normal" end
  local names = {
    [BlendMode.NORMAL] = "normal",
    [BlendMode.MULTIPLY] = "multiply",
    [BlendMode.SCREEN] = "screen",
    [BlendMode.OVERLAY] = "overlay",
    [BlendMode.DARKEN] = "darken",
    [BlendMode.LIGHTEN] = "lighten",
    [BlendMode.COLOR_DODGE] = "color_dodge",
    [BlendMode.COLOR_BURN] = "color_burn",
    [BlendMode.HARD_LIGHT] = "hard_light",
    [BlendMode.SOFT_LIGHT] = "soft_light",
    [BlendMode.DIFFERENCE] = "difference",
    [BlendMode.EXCLUSION] = "exclusion",
    [BlendMode.HSL_HUE] = "hsl_hue",
    [BlendMode.HSL_SATURATION] = "hsl_saturation",
    [BlendMode.HSL_COLOR] = "hsl_color",
    [BlendMode.HSL_LUMINOSITY] = "hsl_luminosity",
    [BlendMode.ADDITION] = "addition",
    [BlendMode.SUBTRACT] = "subtract",
    [BlendMode.DIVIDE] = "divide",
  }
  return names[mode] or "normal"
end

function enum_util.ani_dir_name(dir)
  if dir == AniDir.FORWARD then return "forward" end
  if dir == AniDir.REVERSE then return "reverse" end
  if dir == AniDir.PING_PONG then return "ping_pong" end
  if dir == AniDir.PING_PONG_REVERSE then return "ping_pong_reverse" end
  return "forward"
end

----------------------------------------------------------------------
-- Utility: Geometry
----------------------------------------------------------------------
local geometry = {}

function geometry.rect_from_params(params)
  return Rectangle(
    params.x or 0,
    params.y or 0,
    params.width or 0,
    params.height or 0
  )
end

function geometry.point_from_params(params)
  return Point(params.x or 0, params.y or 0)
end

function geometry.in_bounds(x, y, sprite)
  return x >= 0 and y >= 0 and x < sprite.width and y < sprite.height
end

function geometry.clamp_rect(rect, sprite)
  local x = math.max(0, rect.x)
  local y = math.max(0, rect.y)
  local x2 = math.min(sprite.width, rect.x + rect.width)
  local y2 = math.min(sprite.height, rect.y + rect.height)
  return Rectangle(x, y, math.max(0, x2 - x), math.max(0, y2 - y))
end

----------------------------------------------------------------------
-- Base command helpers
----------------------------------------------------------------------
local base = {}

function base.success(data)
  return { result = data or {} }
end

function base.error(code, message, data)
  local err = { code = code, message = message }
  if data then err.data = data end
  return { error = err }
end

function base.error_no_sprite()
  return base.error(-32000, "No sprite is open", {
    suggestion = "Use create_sprite or open_sprite first"
  })
end

function base.error_invalid_params(message)
  return base.error(-32602, message)
end

function base.error_layer_not_found(name)
  return base.error(-32001, "Layer not found: " .. tostring(name))
end

function base.error_tag_not_found(name)
  return base.error(-32002, "Tag not found: " .. tostring(name))
end

function base.require_string(params, key)
  local val = params[key]
  if val == nil or type(val) ~= "string" or val == "" then
    return nil, base.error_invalid_params("Missing required string parameter: " .. key)
  end
  return val, nil
end

function base.require_number(params, key)
  local val = params[key]
  if val == nil or type(val) ~= "number" then
    return nil, base.error_invalid_params("Missing required number parameter: " .. key)
  end
  return val, nil
end

function base.optional_string(params, key, default_val)
  local val = params[key]
  if val ~= nil and type(val) == "string" then return val end
  return default_val
end

function base.optional_number(params, key, default_val)
  local val = params[key]
  if val ~= nil and type(val) == "number" then return val end
  return default_val
end

function base.optional_bool(params, key, default_val)
  local val = params[key]
  if val ~= nil and type(val) == "boolean" then return val end
  return default_val
end

-- A value for an error message.
function base.show(v)
  if type(v) == "number" then return (string.format("%.10g", v)) end
  if type(v) == "string" then return "'" .. v .. "'" end
  return tostring(v)
end

-- The value as an integer, or nil. (Aseprite's Lua turns 8.5 into 8 in
-- math.tointeger, so that alone does not tell.)
function base.whole(v)
  if type(v) ~= "number" or v ~= v or v < -2147483648 or v > 4294967295 or v % 1 ~= 0 then return nil end
  return math.tointeger(v)
end

-- A whole number from params[key]. opts: min, max, default (used when the
-- parameter is missing), optional (missing is fine and gives nil), hint.
-- Returns value, err.
function base.int(params, key, opts)
  opts = opts or {}
  local v = params[key]
  if v == nil then
    if opts.default ~= nil or opts.optional then return opts.default, nil end
    return nil, base.error_invalid_params("Missing required number parameter: " .. key)
  end
  local n = base.whole(v)
  if not n or (opts.min and n < opts.min) or (opts.max and n > opts.max) then
    local range = ""
    if opts.min and opts.max then range = string.format(" from %d to %d", opts.min, opts.max)
    elseif opts.min then range = string.format(" of at least %d", opts.min)
    elseif opts.max then range = string.format(" of at most %d", opts.max) end
    return nil, base.error_invalid_params(string.format("%s must be a whole number%s, got %s%s",
      key, range, base.show(v), opts.hint and (". " .. opts.hint) or ""))
  end
  return n, nil
end

-- A canvas position. Fractions are rounded to the pixel they fall on; the tools
-- answer with the position they really used.
function base.coord(params, key, default)
  local v = params[key]
  if v == nil then
    if default ~= nil then return default, nil end
    return nil, base.error_invalid_params("Missing required number parameter: " .. key)
  end
  if type(v) ~= "number" or v ~= v or v < -65535 or v > 65535 then
    return nil, base.error_invalid_params(key .. " must be a number from -65535 to 65535, got " .. base.show(v))
  end
  return math.floor(v + 0.5), nil
end

-- Several parameters at once: { {"x", coord = true}, {"width", {min = 1}} }.
-- Returns a table by key, or nil and the error.
function base.ints(params, list)
  local out = {}
  for _, e in ipairs(list) do
    local v, err
    if e.coord then
      v, err = base.coord(params, e[1], e.default)
      if not err and e.cel and (v < base.CEL_RANGE.min or v > base.CEL_RANGE.max) then
        err = base.error_invalid_params(string.format("%s must be from %d to %d (the positions an .aseprite file can hold), got %s",
          e[1], base.CEL_RANGE.min, base.CEL_RANGE.max, base.show(params[e[1]])))
      end
    else v, err = base.int(params, e[1], e[2]) end
    if err then return nil, err end
    out[e[1]] = v
  end
  return out, nil
end

-- A colour parameter. optional: missing gives nil without an error.
function base.color(params, key, optional)
  local v = params[key]
  if v == nil and optional then return nil, nil end
  if v == nil or v == "" then
    return nil, base.error_invalid_params("Missing required string parameter: " .. key)
  end
  local c = color_util.parse(v)
  if not c then
    return nil, base.error_invalid_params(string.format("%s: %s is not a color. Use #RRGGBB or #RRGGBBAA", key, base.show(v)))
  end
  return c, nil
end

-- A frame number parameter; missing gives the active frame.
function base.frame(sprite, params, key)
  key = key or "frame"
  local v = params[key]
  if v == nil then
    local f = app.frame
    local n = f and f.frameNumber or 1
    if n < 1 or n > #sprite.frames then n = 1 end
    color_util.frame = n
    return sprite.frames[n], nil
  end
  local n = base.whole(v)
  if not n then
    return nil, base.error_invalid_params(string.format("%s must be a whole frame number from 1 to %d, got %s", key, #sprite.frames, base.show(v)))
  end
  if n < 1 or n > #sprite.frames then
    return nil, base.error_invalid_params(string.format("%s %d out of range (1-%d)",
      key == "frame" and "Frame" or key, n, #sprite.frames))
  end
  color_util.frame = n
  return sprite.frames[n], nil
end

-- Largest canvas the tools will make: no more than 1 GB for one picture.
function base.check_canvas(width, height)
  if width * height > 16384 * 16384 then
    return base.error_invalid_params(string.format("A canvas of %dx%d pixels is too large", width, height))
  end
  return nil
end

-- Every layer of the sprite, also inside groups. With visible_only, layers that
-- are hidden (themselves or through a group) are left out.
function base.all_layers(sprite, visible_only)
  local out = {}
  local function walk(list)
    for _, l in ipairs(list) do
      if not visible_only or l.isVisible then
        out[#out + 1] = l
        if l.isGroup then walk(l.layers) end
      end
    end
  end
  walk(sprite.layers)
  return out
end

function base.count_layers_named(sprite, name)
  local n = 0
  for _, l in ipairs(base.all_layers(sprite)) do if l.name == name then n = n + 1 end end
  return n
end

-- Additive remark for answers when a name stands for more than one layer.
function base.same_name_note(sprite, name)
  local n = base.count_layers_named(sprite, name)
  if n > 1 then
    return string.format("%d layers are named '%s'; tools that take a layer name use the lowest one", n, name)
  end
  return nil
end

-- For tools that remove a layer: the name must stand for exactly one.
function base.one_layer(sprite, name)
  local layer = base.find_layer(sprite, name)
  if not layer then return nil, base.error_layer_not_found(name) end
  local n = base.count_layers_named(sprite, name)
  if n > 1 then
    return nil, base.error_invalid_params(string.format(
      "%d layers are named '%s'. Give the lowest one another name with rename_layer first, so that it is clear which one is meant", n, name))
  end
  return layer, nil
end

-- A frame's duration in whole milliseconds.
function base.ms(frame)
  return math.floor(frame.duration * 1000 + 0.5)
end

-- A duration Aseprite can store: 1 to 65535 ms (rounded to whole milliseconds).
function base.duration(params, key)
  local v, err = base.require_number(params, key)
  if err then return nil, err end
  local ms = (v == v and v > 0 and v < 100000) and math.floor(v + 0.5) or 0
  if ms < 1 or ms > 65535 then
    return nil, base.error_invalid_params(string.format("%s must be from 1 to 65535 milliseconds, got %s", key, base.show(v)))
  end
  return ms, nil
end

-- from_frame and to_frame (both must be there). Returns from, to, err.
function base.frame_range(sprite, params, min_count)
  local n, err = base.ints(params, { { "from_frame", { min = 1, max = #sprite.frames } }, { "to_frame", { min = 1, max = #sprite.frames } } })
  if err then return nil, nil, err end
  if n.to_frame - n.from_frame + 1 < (min_count or 1) then
    return nil, nil, base.error_invalid_params(string.format("from_frame %d to to_frame %d: need %s", n.from_frame, n.to_frame,
      (min_count or 1) > 1 and "at least " .. min_count .. " frames, the first one first" or "the first frame first"))
  end
  return n.from_frame, n.to_frame, nil
end

-- The layer and frame a cel tool works on. Returns layer, frame number, cel
-- (nil when the layer is empty there), err.
function base.cel_target(sprite, params)
  local name, err = base.require_string(params, "layer")
  if err then return nil, nil, nil, err end
  if params.frame == nil then return nil, nil, nil, base.error_invalid_params("Missing required number parameter: frame") end
  local layer = base.find_layer(sprite, name)
  if not layer then return nil, nil, nil, base.error_layer_not_found(name) end
  if layer.isGroup then
    return nil, nil, nil, base.error_invalid_params("'" .. name .. "' is a group, which has no cels of its own. Name a layer inside it")
  end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return nil, nil, nil, err2 end
  return layer, frame.frameNumber, layer:cel(frame.frameNumber), nil
end

-- The first tag or slice with a name, and how many there are.
function base.find_named(list, name)
  local first, n = nil, 0
  for _, it in ipairs(list) do
    if it.name == name then first = first or it; n = n + 1 end
  end
  return first, n
end

function base.named_note(list, kind, name)
  local _, n = base.find_named(list, name)
  if n > 1 then return string.format("There are already other %ss: %d %ss are named '%s' now, and tools that take the name use the first one", kind, n, kind, name) end
  return nil
end

----------------------------------------------------------------------
-- Pictures of cels. Image:putPixel() on a cel's own image leaves no undo step
-- (the next "undo" would take back something else), so every change is made in
-- a new image that then replaces the old one.
----------------------------------------------------------------------

-- The layer a pixel tool works on: an ordinary layer. Returns layer, frame, err.
function base.pixel_target(sprite, params)
  local layer, err = base.get_target_layer(sprite, params)
  if err then return nil, nil, err end
  err = base.check_pixel_layer(layer)
  if err then return nil, nil, err end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return nil, nil, err2 end
  return layer, frame, nil
end

function base.check_pixel_layer(layer)
  if not layer then return base.error_invalid_params("No layer is active. Name one with 'layer'") end
  if layer.isGroup then
    return base.error_invalid_params("'" .. layer.name .. "' is a group, which has no pixels of its own. Name a layer inside it")
  end
  if layer.isTilemap then
    return base.error_invalid_params("'" .. layer.name .. "' is a tilemap layer, which holds tile numbers and no pixels. Use set_tile or fill_tiles")
  end
  return nil
end

function base.new_image(sprite, width, height)
  local img = Image(ImageSpec { width = width, height = height, colorMode = sprite.colorMode, transparentColor = sprite.transparentColor })
  img:clear()
  return img
end

-- What is drawn on a layer in one frame, as an image and its position. Tilemap
-- cels are put together from their tiles. nil when there is no cel.
function base.cel_pixels(sprite, layer, cel, clip)
  if not cel then return nil, nil end
  if not layer.isTilemap then return cel.image, cel.position end
  local map, set = cel.image, layer.tileset
  local tw, th = set.grid.tileSize.width, set.grid.tileSize.height
  local col1, row1, col2, row2 = 0, 0, map.width - 1, map.height - 1
  if clip then
    -- Only the cells that touch this part of the canvas.
    col1 = math.max(col1, (clip.x - cel.position.x) // tw)
    row1 = math.max(row1, (clip.y - cel.position.y) // th)
    col2 = math.min(col2, (clip.x + clip.width - 1 - cel.position.x) // tw)
    row2 = math.min(row2, (clip.y + clip.height - 1 - cel.position.y) // th)
    if col2 < col1 or row2 < row1 then return nil, nil end
  end
  local cols, rows = col2 - col1 + 1, row2 - row1 + 1
  if cols * tw * rows * th > base.MAX_PIXELS and cols * tw * rows * th > 4 * sprite.width * sprite.height then
    error({ answer = base.error_invalid_params(string.format("The tilemap '%s' has %dx%d cells, a picture of %dx%d pixels, which is too large for this tool",
      layer.name, map.width, map.height, cols * tw, rows * th)) })
  end
  local img = base.new_image(sprite, cols * tw, rows * th)
  local pc = app.pixelColor
  for row = row1, row2 do
    for col = col1, col2 do
      local v = map:getPixel(col, row)
      local index, flags = pc.tileI(v), pc.tileF(v)
      if index > 0 and index < #set then
        local tile = set:getTile(index)
        local fx, fy, fd = flags & 0x80000000 ~= 0, flags & 0x40000000 ~= 0, flags & 0x20000000 ~= 0
        for y = 0, th - 1 do
          for x = 0, tw - 1 do
            local sx, sy = fx and tw - 1 - x or x, fy and th - 1 - y or y
            if fd then sx, sy = sy, sx end
            if sx < tw and sy < th then img:putPixel((col - col1) * tw + x, (row - row1) * th + y, tile:getPixel(sx, sy)) end
          end
        end
      end
    end
  end
  return img, Point(cel.position.x + col1 * tw, cel.position.y + row1 * th)
end

-- A copy of an image as RGB, with the sprite's palette (the transparent index
-- becomes transparent).
function base.to_rgb(sprite, img, layer, frame_number)
  if img.colorMode == ColorMode.RGB then return img end
  local out = Image(ImageSpec { width = img.width, height = img.height, colorMode = ColorMode.RGB, transparentColor = 0 })
  local known = {}
  for y = 0, img.height - 1 do
    for x = 0, img.width - 1 do
      local v = img:getPixel(x, y)
      local p = known[v]
      if not p then
        local c = color_util.of_pixel(sprite, v, layer, frame_number)
        p = app.pixelColor.rgba(c.red, c.green, c.blue, c.alpha)
        known[v] = p
      end
      out:putPixel(x, y, p)
    end
  end
  return out
end

-- The other way: an RGB image in the sprite's own colour mode.
function base.from_rgb(sprite, img, layer, frame_number)
  if sprite.colorMode == ColorMode.RGB then return img end
  local out = base.new_image(sprite, img.width, img.height)
  local known, pc = {}, app.pixelColor
  for y = 0, img.height - 1 do
    for x = 0, img.width - 1 do
      local v = img:getPixel(x, y)
      local p = known[v]
      if not p then
        p = color_util.to_pixel(sprite, Color { r = pc.rgbaR(v), g = pc.rgbaG(v), b = pc.rgbaB(v), a = pc.rgbaA(v) }, layer, frame_number)
        known[v] = p
      end
      out:putPixel(x, y, p)
    end
  end
  return out
end

-- Changes one cel as one undo step. area: canvas rectangle the change needs
-- (clipped to the canvas; nil = only what the cel covers). fn(image, ox, oy)
-- draws into the new image, whose corner lies at ox, oy; when it returns false
-- nothing is changed. Returns the cel.
function base.edit_cel(sprite, layer, frame_number, area, label, fn)
  local cel = layer:cel(frame_number)
  local r = cel and Rectangle(cel.position.x, cel.position.y, cel.image.width, cel.image.height) or nil
  if area then
    area = geometry.clamp_rect(area, sprite)
    if area.width > 0 and area.height > 0 then r = r and r:union(area) or area end
  end
  if not r then return cel end
  -- An .aseprite file cannot hold a position above 32767: start further left.
  if r.x > 32767 or r.y > 32767 then
    r = r:union(Rectangle(math.min(r.x, 32767), math.min(r.y, 32767), 1, 1))
  end
  if (r.width * r.height > base.MAX_PIXELS and r.width * r.height > 4 * sprite.width * sprite.height) or r.width > 65535 or r.height > 65535 then
    error({ answer = base.error_invalid_params(string.format(
      "Nothing was drawn: the cel of '%s' lies far outside the canvas (at %d,%d), and one over it and the drawing would have %dx%d pixels. Move it nearer with set_cel_position",
      layer.name, cel.position.x, cel.position.y, r.width, r.height)) })
  end
  local img = base.new_image(sprite, r.width, r.height)
  if cel then img:drawImage(cel.image, Point(cel.position.x - r.x, cel.position.y - r.y), 255, BlendMode.SRC) end
  if fn(img, r.x, r.y) == false then return cel end
  app.transaction(label, function()
    if not cel then
      cel = sprite:newCel(layer, frame_number, img, Point(r.x, r.y))
    else
      cel.image = img
      if cel.position.x ~= r.x or cel.position.y ~= r.y then cel.position = Point(r.x, r.y) end
    end
  end)
  base.touch(cel)
  base.look(sprite, layer)
  return cel
end

-- Cels that share their picture with an earlier one (linked cels) come once.
-- The cels that share this one's picture (itself among them).
function base.linked_cels(cel)
  local out, id = {}, cel.image.id
  for _, c in ipairs(cel.layer.cels) do
    if c.image.id == id then out[#out + 1] = c end
  end
  return out
end

-- Tools that change one cel call this: linked cels change with it, and
-- dispatch() names their frames in the answer.
function base.touch(cel)
  if not cel then return end
  local cels = base.linked_cels(cel)
  if #cels < 2 then return end
  base.touched = base.touched or {}
  for _, c in ipairs(cels) do base.touched[c.frameNumber] = true end
end

-- For tools that also draw on hidden and locked layers.
function base.look(sprite, layer)
  local l = layer
  while l ~= sprite and l.isVisible do l = l.parent end
  if l ~= sprite then base.unseen = "'" .. l.name .. "' is hidden, so the change does not show"
  elseif not layer.isEditable then base.unseen = "'" .. layer.name .. "' is locked in Aseprite, and was changed anyway. Undo if it should stay as it was" end
end

function base.add_note(answer, text)
  answer.note = answer.note and answer.note .. ". " .. text or text
end

function base.unique_cels(layer)
  local out, seen = {}, {}
  for _, cel in ipairs(layer.cels) do
    local id = cel.image.id
    if not seen[id] then seen[id] = true; out[#out + 1] = cel end
  end
  return out
end

-- Draws with one of Aseprite's own tools and looks whether anything changed.
-- area: the canvas rectangle the drawing covers. Returns the answer's extra
-- fields, or nil and the error.
function base.use_tool(sprite, layer, frame, label, area, color, opts)
  if area.x >= sprite.width or area.y >= sprite.height or area.x + area.width <= 0 or area.y + area.height <= 0 then
    return nil, base.error_invalid_params(string.format("Nothing was drawn: this is completely outside the canvas (%dx%d)", sprite.width, sprite.height))
  end
  if layer.isGroup then return nil, base.check_pixel_layer(layer) end
  local n = frame.frameNumber
  local before = layer:cel(n)
  base.touch(before) -- now: a cel that is erased is gone afterwards, in every linked frame
  local canvas = Rectangle(0, 0, sprite.width, sprite.height)
  local old, old_pos = base.cel_pixels(sprite, layer, before, canvas)
  if old then old = old:clone() end
  opts.layer, opts.frame, opts.opacity = layer, frame, 255
  opts.color = base.tool_color(sprite, color, layer)
  -- The ink the user last chose (lock alpha, shading, ...) must not decide
  -- here. A transparent colour erases.
  opts.ink = color.alpha == 0 and Ink.COPY_COLOR or Ink.SIMPLE
  -- In "tiles" mode the color would be taken for a tile number.
  if TilemapMode then opts.tilemapMode = TilemapMode.PIXELS end
  local shared = layer.isTilemap and base.tiles_used_twice(sprite, layer, before)
  -- What the user has switched on for drawing by hand (mirror drawing, snap to
  -- grid, tiled mode, bucket settings) must not move or add pixels here.
  local prefs = app.preferences
  local function bucket() return prefs.tool("paint_bucket").floodfill end
  local ok, msg = pcall(base.with_settings, {
    { function() return prefs.symmetry_mode end, "enabled", false },
    { function() return prefs.document(sprite).grid end, "snap", false },
    { function() return prefs.document(sprite).tiled end, "mode", 0 },
    { bucket, "refer_to", 0 }, { bucket, "stop_at_grid", 0 }, { bucket, "pixel_connectivity", 0 },
  }, function() app.transaction(label, function() app.useTool(opts) end) end)
  if not ok then
    local why = ""
    if not layer.isEditable then why = " (the layer is locked)" elseif not layer.isVisible then why = " (the layer is hidden)" end
    return nil, base.error(-32603, "Nothing was drawn on '" .. layer.name .. "'" .. why .. ": " .. tostring(msg))
  end
  local new, new_pos = base.cel_pixels(sprite, layer, layer:cel(n), canvas)
  local changed
  if old and new then changed = old_pos ~= new_pos or not old:isEqual(new)
  elseif new then changed = not new:isEmpty()
  else changed = old ~= nil end
  local extra = { drawn_color = color_util.drawn_as(sprite, color, layer) }
  if not changed then
    extra.changed = false
    base.touched = nil
    if not layer.isEditable then
      return nil, base.error_invalid_params("Nothing was drawn: the layer '" .. layer.name .. "' is locked")
    elseif not layer.isVisible then
      return nil, base.error_invalid_params("Nothing was drawn: the layer '" .. layer.name .. "' is hidden")
    elseif not sprite.selection.isEmpty then
      extra.note = "No pixel changed. A selection is active and Aseprite only draws inside it; use deselect to draw everywhere"
    else
      extra.note = "No pixel changed: they already had this color, or the drawing does not reach the canvas"
    end
  else
    if not sprite.selection.isEmpty then
      local cut
      if opts.tool == "paint_bucket" then
        cut = base.fill_was_cut(sprite, old, old_pos, opts)
      else
        local outside = Selection(geometry.clamp_rect(area, sprite))
        outside:subtract(sprite.selection)
        cut = not outside.isEmpty
      end
      if cut then
        extra.only_selection = true
        extra.note = "A selection is active, so only the part inside it was drawn. Use deselect to draw everywhere"
      elseif cut == nil then
        extra.note = "A selection is active, and nothing is drawn outside of it. Use deselect to draw everywhere"
      end
    end
    local cells = 0
    for _, t in ipairs(shared or {}) do
      local now = layer.tileset:getTile(t.index)
      if now and not now:isEqual(t.image) then cells = cells + t.cells end
    end
    if cells > 0 then
      extra.shared_tile_cells = cells
      base.add_note(extra, string.format("The tiles drawn on are used in %d cells, and the drawing now shows in all of them. To change one cell only, undo and give it a tile of its own first with set_tile", cells))
    end
  end
  return extra, nil
end

-- Whether a fill would have gone on outside the selection: a pixel there has
-- the color that was filled, and touches a filled one (or need not touch it).
-- nil when the area is too large to tell.
function base.fill_was_cut(sprite, old, old_pos, opts)
  local clear = sprite.colorMode == ColorMode.INDEXED and sprite.transparentColor or 0
  local function at(img, pos, x, y)
    if not img then return clear end
    x, y = x - pos.x, y - pos.y
    if x < 0 or y < 0 or x >= img.width or y >= img.height then return clear end
    return img:getPixel(x, y)
  end
  local rest = Selection(Rectangle(0, 0, sprite.width, sprite.height))
  rest:subtract(sprite.selection)
  if rest.isEmpty then return false end
  local pc, seed = app.pixelColor, at(old, old_pos, opts.points[1].x, opts.points[1].y)
  local tolerance = opts.tolerance or 0
  local function same(v)
    if v == seed then return true end
    if tolerance == 0 then return false end
    if sprite.colorMode == ColorMode.RGB then
      if pc.rgbaA(v) == 0 and pc.rgbaA(seed) == 0 then return true end
      return math.abs(pc.rgbaR(v) - pc.rgbaR(seed)) <= tolerance and math.abs(pc.rgbaG(v) - pc.rgbaG(seed)) <= tolerance
        and math.abs(pc.rgbaB(v) - pc.rgbaB(seed)) <= tolerance and math.abs(pc.rgbaA(v) - pc.rgbaA(seed)) <= tolerance
    elseif sprite.colorMode == ColorMode.GRAY then
      return math.abs(pc.grayaV(v) - pc.grayaV(seed)) <= tolerance and math.abs(pc.grayaA(v) - pc.grayaA(seed)) <= tolerance
    end
    return math.abs(v - seed) <= tolerance
  end
  local sel = sprite.selection
  local function left_out(x, y)
    return x >= 0 and y >= 0 and x < sprite.width and y < sprite.height and not sel:contains(x, y) and same(at(old, old_pos, x, y))
  end
  if not opts.contiguous then
    for y = 0, sprite.height - 1 do
      for x = 0, sprite.width - 1 do if left_out(x, y) then return true end end
    end
    return false
  end
  -- The filled area again, row by row from the start; also over pixels that
  -- had the new color before. known: 1 filled, 2 not.
  local w, h, stop = sprite.width, sprite.height, os.clock() + 3
  local known, todo, cut = {}, { opts.points[1].y * w + opts.points[1].x }, false
  local function filled(x, y)
    if x < 0 or y < 0 or x >= w or y >= h then return false end
    local i = y * w + x
    local k = known[i]
    if not k then
      k = 2
      if same(at(old, old_pos, x, y)) then
        if sel:contains(x, y) then k = 1 else cut = true end
      end
      known[i] = k
    end
    return k == 1
  end
  while #todo > 0 and not cut do
    local i = table.remove(todo)
    local x, y = i % w, i // w
    if known[i] ~= 3 then
      while filled(x - 1, y) do x = x - 1 end
      local up, down = false, false
      while filled(x, y) do
        known[y * w + x] = 3
        local u, d = filled(x, y - 1), filled(x, y + 1)
        if u and not up then todo[#todo + 1] = (y - 1) * w + x end
        if d and not down then todo[#todo + 1] = (y + 1) * w + x end
        up, down, x = u, d, x + 1
      end
      if os.clock() > stop then return nil end
    end
  end
  return cut
end

-- The tiles of this cel that are used in more than one cell, also of other
-- layers with the same tileset, with a copy of their picture.
function base.tiles_used_twice(sprite, layer, cel)
  local out, count, here = {}, {}, {}
  if not cel then return out end
  local pc = app.pixelColor
  for _, l in ipairs(base.all_layers(sprite)) do
    for _, c in ipairs(l.isTilemap and l.tileset == layer.tileset and base.unique_cels(l) or {}) do
      for it in c.image:pixels() do
        local i = pc.tileI(it())
        count[i] = (count[i] or 0) + 1
        if c.image.id == cel.image.id then here[i] = true end
      end
    end
  end
  for i in pairs(here) do
    local tile = i > 0 and count[i] > 1 and layer.tileset:getTile(i)
    if tile then out[#out + 1] = { index = i, cells = count[i], image = tile:clone() } end
  end
  return out
end

function base.tool_color(sprite, color, layer)
  if sprite.colorMode == ColorMode.INDEXED then return Color { index = color_util.to_pixel(sprite, color, layer) } end
  return color
end

-- Puts the fields of extra into an answer.
function base.merge(answer, extra)
  for k, v in pairs(extra or {}) do answer[k] = v end
  return answer
end

-- Replaces the sprite's palette (one undo step). colors: list of Color.
function base.set_palette(sprite, colors, label)
  local pal = Palette(#colors)
  for i, c in ipairs(colors) do pal:setColor(i - 1, c) end
  app.transaction(label or "Set Palette", function() sprite:setPalette(pal) end)
end

-- Indexed sprites: gives every pixel (cels and tiles) the index map[old].
-- To be called inside a transaction, together with the new palette.
function base.remap_indices(sprite, map, map_background)
  local function turned(img, map)
    local out, same = img:clone(), true
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        local v = img:getPixel(x, y)
        local n = map[v]
        if n and n ~= v then out:putPixel(x, y, n); same = false end
      end
    end
    return not same and out or nil
  end
  for _, layer in ipairs(base.all_layers(sprite)) do
    if not layer.isGroup and not layer.isTilemap then
      for _, cel in ipairs(base.unique_cels(layer)) do
        local img = turned(cel.image, layer.isBackground and map_background or map)
        if img then cel.image = img end
      end
    end
  end
  for _, tileset in ipairs(sprite.tilesets) do
    for i = 1, #tileset - 1 do
      local img = turned(tileset:getTile(i), map)
      if img then tileset:tile(i).image = img end
    end
  end
end

-- list: { hex, count } in the order the colours were found -> most used first.
function base.by_use(list)
  for i, e in ipairs(list) do e.order = i end
  table.sort(list, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.order < b.order
  end)
  return list
end

function base.layer_names(sprite)
  local names = {}
  for i, l in ipairs(sprite.layers) do names[i] = l.name end
  return names
end

-- For tools that change the palette of an indexed sprite without converting it.
function base.index_note(sprite)
  if sprite.colorMode ~= ColorMode.INDEXED then return nil end
  return "This sprite is indexed: its pixels keep their palette index, so the picture may show other colors now"
end

-- A picture file (first frame) as RGB. Returns image, err.
function base.load_rgb(path)
  if not app.fs.isFile(path) then return nil, base.error(-32001, "File not found: " .. path) end
  local img
  local ok = pcall(function() img = Image { fromFile = path } end)
  if ok and img and img.colorMode ~= ColorMode.RGB then
    -- The colours of an indexed file are in its palette, which Image does not
    -- keep: read it as a sprite.
    local active = app.sprite
    ok = pcall(function()
      local s = Sprite { fromFile = path, oneFrame = true }
      img = base.render(s, 1)
      base.shown[s.id] = nil
      s:close()
    end)
    if active then app.sprite = active end
  end
  if not ok or not img then return nil, base.error(-32603, "Aseprite cannot read this picture: " .. path) end
  return img, nil
end

-- The canvas mirrored into a cel: picture turned round, cel moved to the other
-- side (in_place: the cel stays where it is). Returns false for a tilemap cel
-- that does not fit the tile grid on the other side.
function base.flip_cel(sprite, cel, direction, in_place)
  local layer = cel.layer
  local across = direction == "horizontal"
  local w, h = cel.image.width, cel.image.height
  local img = cel.image:clone()
  if layer.isTilemap then
    local tw, th = layer.tileset.grid.tileSize.width, layer.tileset.grid.tileSize.height
    local pc, bit = app.pixelColor, across and 0x80000000 or 0x40000000
    for y = 0, h - 1 do
      for x = 0, w - 1 do
        local v = cel.image:getPixel(across and w - 1 - x or x, across and y or h - 1 - y)
        if pc.tileI(v) ~= 0 then v = pc.tile(pc.tileI(v), pc.tileF(v) ~ bit) end
        img:putPixel(x, y, v)
      end
    end
    w, h = w * tw, h * th
    local moved = across and sprite.width - 2 * cel.position.x - w or sprite.height - 2 * cel.position.y - h
    if not in_place and moved % (across and tw or th) ~= 0 then return false end
  else
    img:flip(across and FlipType.HORIZONTAL or FlipType.VERTICAL)
  end
  local pos = cel.position
  cel.image = img
  if not in_place and not layer.isBackground then
    cel.position = across and Point(sprite.width - pos.x - w, pos.y) or Point(pos.x, sprite.height - pos.y - h)
  end
  return true
end

function base.set_tag_frames(sprite, tag, from, to)
  -- Each setter keeps from <= to by moving the other end, so start at frame 1.
  tag.fromFrame = sprite.frames[1]
  tag.toFrame = sprite.frames[to]
  tag.fromFrame = sprite.frames[from]
end

-- The flattened frame as an RGB image, whatever the sprite's colour mode is.
base.shown = {}

function base.render(sprite, frame_number)
  base.mark_shown(sprite, frame_number)
  local img = Image(ImageSpec { width = sprite.width, height = sprite.height, colorMode = ColorMode.RGB, transparentColor = 0 })
  img:clear()
  img:drawSprite(sprite, frame_number)
  return img
end

-- An image as the bytes of a PNG file.
function base.png_bytes(img)
  -- Always the same name: newer Aseprite versions ask for access file by file.
  local tmp = app.fs.joinPath(app.fs.tempPath, "mcp_screenshot.png")
  local ok = img:saveAs(tmp)
  local f = ok and io.open(tmp, "rb")
  local data = f and f:read("*a")
  if f then f:close() end
  os.remove(tmp)
  if not data or #data == 0 then return nil, base.error(-32603, "Could not write the temporary picture " .. tmp) end
  -- The connection takes 100 MiB in one message, and base64 adds a third.
  if #data > 72 * 1024 * 1024 then
    return nil, base.error(-32603, string.format("The picture (%dx%d) is %.0f MB as a PNG, too much to send. Export it to a file instead", img.width, img.height, #data / 1e6))
  end
  return data, nil
end

function base.get_sprite()
  local sprite = app.sprite
  if not sprite then
    return nil, base.error_no_sprite()
  end
  return sprite, nil
end

function base.find_layer(sprite, name)
  for _, layer in ipairs(sprite.layers) do
    if layer.name == name then return layer end
    if layer.isGroup then
      local found = base._find_layer_in_group(layer, name)
      if found then return found end
    end
  end
  return nil
end

function base._find_layer_in_group(group, name)
  for _, layer in ipairs(group.layers) do
    if layer.name == name then return layer end
    if layer.isGroup then
      local found = base._find_layer_in_group(layer, name)
      if found then return found end
    end
  end
  return nil
end

function base.find_tag(sprite, name)
  for _, tag in ipairs(sprite.tags) do
    if tag.name == name then return tag end
  end
  return nil
end

function base.get_target_layer(sprite, params)
  local layer_name = params.layer
  if layer_name then
    local layer = base.find_layer(sprite, layer_name)
    if not layer then
      return nil, base.error_layer_not_found(layer_name)
    end
    return layer, nil
  end
  return app.layer, nil
end

function base.get_target_frame(sprite, params)
  return base.frame(sprite, params, "frame")
end

function base.transaction(name, fn)
  app.transaction(name, fn)
end

-- Aseprite's json.decode returns userdata (JsonObj/JsonArr), NOT Lua tables.
-- A `type(x) ~= "table"` guard therefore rejects every valid decoded array.
-- Accept both tables and array-like userdata.
-- Normalize a save/export path to what Aseprite actually uses on this platform
-- and confirm the file exists. On Windows a POSIX path like /tmp/x.png is
-- silently rewritten to a drive-relative C:\tmp\x.png, so echoing the input
-- string hides where the file really went.
function base.resolve_saved_path(path)
  local norm = app.fs.normalizePath(path)
  -- Detect a meaning-changing rewrite: on Windows a POSIX-style absolute path
  -- ("/tmp/x") that is not a UNC path ("//host/share") gets rewritten to a
  -- drive-relative path — the file lands on C:\, not where the caller meant.
  local rewritten = false
  if app.fs.pathSeparator == "\\" then
    local is_posix_abs = path:sub(1, 1) == "/" and path:sub(1, 2) ~= "//"
    if is_posix_abs then rewritten = true end
  end
  return norm, app.fs.isFile(norm), rewritten
end

function base.is_array(v)
  if v == nil then return false end
  local t = type(v)
  if t ~= "table" and t ~= "userdata" then return false end
  local ok, n = pcall(function() return #v end)
  return ok and n ~= nil
end

-- JSON numbers decode as floats (1.0). Coerce to an integer for APIs that
-- require one (frame indices, tile indices, pixel coords, palette indices).
function base.to_int(v, default_val)
  if v == nil then return default_val end
  if type(v) == "number" then return math.floor(v + 0.5) end
  local n = tonumber(v)
  if n == nil then return default_val end
  return math.floor(n + 0.5)
end

----------------------------------------------------------------------
-- Saving files: Sprite:saveAs()/saveCopyAs() give no sign of a failure (and
-- saveAs() renames the sprite and takes away its unsaved mark all the same),
-- so every tool asks first whether the file can be written and looks
-- afterwards whether it is there.
----------------------------------------------------------------------
base.CEL_RANGE = { min = -32768, max = 32767 } -- the cel positions an .aseprite file can hold
base.MAX_PIXELS = 8192 * 8192
base.MAX_MESSAGE = 100 * 1024 * 1024 -- what the server takes in one message -- the largest picture a tool builds in memory on its own account

base.SAVE_TYPES = {
  ase = "animation", aseprite = "animation", gif = "animation", webp = "animation", fli = "animation", flc = "animation",
  png = "still", jpg = "still", jpeg = "still", bmp = "still", pcx = "still", pcc = "still", tga = "still", qoi = "still",
  svg = "still", css = "still", ico = "still",
}

base.SAVES_ALL = { ase = true, aseprite = true, png = true, gif = true } -- every sprite can be saved as these

-- Layers that only help while drawing (a reference picture, guide lines) are
-- marked, so that exports can say when they are in the picture.
function base.mark_helper(layer)
  pcall(function() layer.properties("aseprite-mcp-pro").helper = true end) -- older versions have none
end

-- The frames a command has rendered, for each sprite.
function base.mark_shown(sprite, frame_number)
  local s = base.shown[sprite.id] or { sprite = sprite, frames = {} }
  base.shown[sprite.id] = s
  s.frames[frame_number] = true
end

-- Those that are in a frame that was rendered.
function base.visible_helpers()
  local names = {}
  for _, s in pairs(base.shown) do
    local sprite = s.sprite
    for _, layer in ipairs(base.all_layers(sprite)) do
      local ok, helper = pcall(function() return layer.properties("aseprite-mcp-pro").helper end)
      local shown, l = ok and helper == true and layer.opacity > 0, layer
      while shown and l ~= sprite do shown, l = l.isVisible and (l.opacity or 255) > 0, l.parent end
      if shown then
        shown = false
        for _, cel in ipairs(layer.cels) do shown = shown or (s.frames[cel.frameNumber] and cel.opacity > 0) end
      end
      if shown then names[#names + 1] = "'" .. layer.name .. "'" end
    end
  end
  return names
end

-- Aseprite asks the user for access to files, and takes the function that calls
-- io.open, app.open ... for the script that wants it. So they must never be
-- handed to pcall themselves (pcall(io.open, path)), only inside a function.
--
-- nil when the folder of this path is there or could be created, else an error.
function base.check_folder(path)
  local dir = app.fs.filePath(path)
  if dir and dir ~= "" and not app.fs.isDirectory(dir) then
    pcall(function() app.fs.makeAllDirectories(dir) end)
    if not app.fs.isDirectory(dir) then
      return base.error(-32603, "Nothing was saved: the folder cannot be created: " .. dir, { path = path })
    end
  end
  return nil
end

-- For the ways of saving that give no sign of a failure: nil when a file can be
-- written at this path, else an error. Only a file that is there already needs
-- the test; whether a new one was written can be seen afterwards.
function base.check_writable(path)
  local err = base.check_folder(path)
  if err then return err end
  if app.fs.isDirectory(path) then
    return base.error(-32603, "Nothing was saved: " .. path .. " is a folder", { path = path })
  end
  if not app.fs.isFile(path) then return nil end
  local f
  local allowed = pcall(function() f = io.open(path, "ab") end)
  -- Not allowed to look: then the save itself has to show it.
  if not allowed then return nil end
  if not f then
    return base.error(-32603, "Nothing was saved: cannot write to " .. path .. " (read-only, in use or not a valid name)", { path = path })
  end
  f:close()
  return nil
end

-- The same without asking the user a second question. check_writable() needs the
-- access to read, saving the access to write, and Aseprite asks for each. The
-- size of a file can be seen without: when it is another one after saving, the
-- file was written, and only when it is the same there is something to look up.
-- A sprite that lost its unsaved mark was written too. For one file at a time:
-- with several, some could be written before the one that cannot be.
-- Returns check_after, err.
function base.watch_file(path, sprite)
  local err = base.check_folder(path)
  if err then return nil, err end
  if app.fs.isDirectory(path) then return nil, base.check_writable(path) end
  local before = app.fs.isFile(path) and app.fs.fileSize(path)
  local function unsaved()
    local known, modified = pcall(function() return sprite.isModified end)
    if known then return modified end
    return nil
  end
  local was_unsaved = unsaved()
  return function()
    if not before or not app.fs.isFile(path) or app.fs.fileSize(path) ~= before then return nil end
    if was_unsaved == true and unsaved() == false then return nil end
    return base.check_writable(path)
  end, nil
end

-- Color modes a type cannot hold. Aseprite does not convert the picture then: it
-- opens an error window that cannot be switched off and waits for the user.
base.CANNOT_HOLD = {
  jpg = { indexed = true }, jpeg = { indexed = true },
  webp = { indexed = true, grayscale = true }, qoi = { indexed = true, grayscale = true },
  fli = { rgba = true, grayscale = true }, flc = { rgba = true, grayscale = true },
}

-- nil when Aseprite can save pictures (of this color mode) under this name, else
-- an error.
function base.check_picture_type(path, color_mode)
  local ext = (app.fs.fileExtension(path) or ""):lower()
  if base.SAVE_TYPES[ext] then
    local name = color_mode and enum_util.color_mode_name(color_mode)
    if name and base.CANNOT_HOLD[ext] and base.CANNOT_HOLD[ext][name] then
      return base.error_invalid_params(string.format("Nothing was saved: a .%s file cannot hold a picture in %s color mode. Use .png, .gif or .aseprite, or change the color mode first: %s", ext, name, path))
    end
    return nil
  end
  return base.error_invalid_params(string.format("Nothing was saved: %s. Use .aseprite, .png, .gif, .webp, .jpg, .bmp or another type Aseprite can write: %s",
    ext == "" and "the file name has no type" or "Aseprite cannot write '." .. ext .. "' files", path))
end

function base.check_saved(path)
  if app.fs.isFile(path) and app.fs.fileSize(path) > 0 then return nil end
  return base.error(-32603, "Aseprite did not write " .. path, { path = path })
end

-- The files Aseprite makes for a sprite: one, or for still formats and several
-- frames a numbered sequence (walk.png -> walk1.png, walk2.png; walk01.png ->
-- walk01.png, walk02.png; {frame} and {frame001} are replaced).
function base.files_of_save(sprite, path)
  local ext = app.fs.fileExtension(path)
  if #sprite.frames < 2 or ext:lower() == "ico" or base.SAVE_TYPES[ext:lower()] ~= "still" then return { path } end
  local files = {}
  local s, e, digits = path:find("{frame(%d*)}")
  local head, tail, width, first
  if s then
    head, tail, width, first = path:sub(1, s - 1), path:sub(e + 1), math.max(1, #digits), tonumber(digits) or 0
  else
    local stem = path:sub(1, #path - #ext - 1)
    digits = stem:match("(%d+)$") or ""
    head, tail, width, first = stem:sub(1, #stem - #digits), "." .. ext, math.max(1, #digits), tonumber(digits) or 1
  end
  for i = 0, #sprite.frames - 1 do
    files[#files + 1] = head .. string.format("%0" .. width .. "d", first + i) .. tail
  end
  return files
end

-- What a GIF changes: whether the sprite has half-transparent pixels, and
-- whether colors change (more than 256 in a frame, or some that differ by one
-- step only, which Aseprite merges). nil when there are too many pixels to look
-- at them all.
function base.gif_loss(sprite)
  local indexed = sprite.colorMode == ColorMode.INDEXED
  if indexed then
    -- Most opened GIFs: nothing in them can be half-transparent.
    local solid = true
    for i = 1, #sprite.palettes do -- (ipairs runs past the end here)
      local pal = sprite.palettes[i]
      for k = 0, #pal - 1 do local a = pal:getColor(k).alpha; solid = solid and (a == 0 or a == 255) end
    end
    for _, l in ipairs(base.all_layers(sprite)) do
      solid = solid and (l.opacity or 255) == 255
      for _, cel in ipairs(l.cels or {}) do solid = solid and cel.opacity == 255 end
    end
    if solid then return false, false end
  end
  local pc, stop, n, half, merged = app.pixelColor, os.clock() + 4, 0, false, false
  for i = 1, #sprite.frames do
    local seen, near, count = {}, {}, 0
    for it in base.render(sprite, i):pixels() do
      local v = it()
      if not seen[v] then
        seen[v] = true
        local a = pc.rgbaA(v)
        half = half or (a > 0 and a < 255)
        if a > 0 and not indexed then
          local key = v & 0x00fefefe
          count = count + 1
          merged = merged or near[key] or count > 255
          near[key] = true
        end
        if half and (merged or indexed) then return half, merged end
      end
      n = n + 1
      if n % 65536 == 0 and os.clock() > stop then return half or nil, merged or nil end
    end
  end
  return half, merged
end

-- The colors that are other ones in the file just written; nil when they are
-- the same (or the type cannot be read here).
function base.inexact_colors(sprite, path)
  local ext = (app.fs.fileExtension(path) or ""):lower()
  if ext == "gif" then
    local _, merged = base.gif_loss(sprite)
    if merged == false then return nil end
    return merged and "some exact colors" or "some exact colors, if there are too many"
  end
  if not base.SAVE_TYPES[ext] or ext == "png" or ext == "ase" or ext == "aseprite" then return nil end
  local files, stop = base.files_of_save(sprite, path), os.clock() + 4
  for i, file in ipairs(files) do
    local there = base.load_rgb(file)
    if not there then return "maybe the exact colors or the transparency (the file could not be read again to compare)" end
    if not there:isEqual(base.render(sprite, i)) then return "the exact colors or the transparency" end
    if i < #files and os.clock() > stop then return "maybe the exact colors or the transparency (too many frames to compare them all)" end
  end
  if #files > 1 or #sprite.frames == 1 or ext == "ico" then return nil end
  -- All frames are in the one file. Aseprite can write fewer of them, when some
  -- are the same, so each has to be found in its order.
  local active, same, whole = app.sprite, true, false
  pcall(function()
    local s = Sprite { fromFile = files[1] }
    local ok = pcall(function()
      local k = 1
      for i = 1, #sprite.frames do
        local want = base.render(sprite, i)
        while k <= #s.frames and not base.render(s, k):isEqual(want) do k = k + 1 end
        same = k <= #s.frames
        whole = same and i == #sprite.frames
        if not same or os.clock() > stop then break end
      end
    end)
    whole = whole and ok
    base.shown[s.id] = nil
    s:close()
  end)
  if active then app.sprite = active end
  if not same then return "the exact colors or the transparency" end
  return not whole and "maybe the exact colors or the transparency (not all frames could be compared)" or nil
end

base.inexact = {} -- id of a sprite -> the file it was saved as, and what that changed

-- What a file of this type cannot keep of the sprite; nil when it keeps all.
function base.not_in_file(sprite, path)
  local ext = (app.fs.fileExtension(path) or ""):lower()
  local kind = base.SAVE_TYPES[ext]
  if not kind or ext == "ase" or ext == "aseprite" then return nil end
  local lost, layers, tilemaps, hidden = {}, 0, 0, {}
  for _, layer in ipairs(base.all_layers(sprite)) do
    if not layer.isGroup then layers = layers + 1 end
    if layer.isTilemap then tilemaps = tilemaps + 1 end
    if not layer.isVisible then hidden[#hidden + 1] = "'" .. layer.name .. "'" end
  end
  local function add(n, what) if n > 0 then lost[#lost + 1] = string.format("%d %s%s", n, what, n > 1 and "s" or "") end end
  if layers > 1 then add(layers, "separate layer") end
  if #hidden > 0 then lost[#lost + 1] = "hidden: " .. table.concat(hidden, ", ") end
  add(tilemaps, "tilemap")
  add(#sprite.tags, "tag")
  add(#sprite.slices, "slice")
  if ext == "gif" then
    local half = base.gif_loss(sprite)
    if half ~= false then lost[#lost + 1] = half and "half-transparent pixels" or "half-transparent pixels, if there are any" end
    local exact = true
    for _, frame in ipairs(sprite.frames) do exact = exact and base.ms(frame) % 10 == 0 end
    if not exact then lost[#lost + 1] = "the exact times of the frames" end
  elseif ext ~= "webp" and #sprite.frames > 1 then
    -- Pictures without times are opened with 100 ms; fli and flc hold one time.
    local own, one = ext ~= "fli" and ext ~= "flc" and 100 or base.ms(sprite.frames[1]), true
    for _, frame in ipairs(sprite.frames) do one = one and base.ms(frame) == own end
    if not one then lost[#lost + 1] = "the times of the frames" end
  end
  local inexact = base.inexact[sprite.id]
  if inexact and inexact.file == path then lost[#lost + 1] = inexact.what end
  return #lost > 0 and lost or nil
end

-- What a GIF shows differently: times in 1/100 s, pixels only clear or solid.
function base.gif_note(sprite)
  local notes, times = {}, {}
  for i, frame in ipairs(sprite.frames) do
    local ms = base.ms(frame)
    if ms % 10 ~= 0 then times[#times + 1] = string.format("frame %d: %d -> %d ms", i, ms, ms // 10 * 10) end
  end
  if #times > 0 then
    local shown = table.concat(times, ", ", 1, math.min(3, #times))
    notes[1] = "A GIF only holds times in steps of 10 ms (" .. shown .. (#times > 3 and string.format(" and %d more", #times - 3) or "") .. ")"
  end
  local half, merged = base.gif_loss(sprite)
  if merged then notes[#notes + 1] = "A GIF has at most 256 colors in a frame, and Aseprite merges colors that are nearly the same: some are a little different in the file" end
  if half then notes[#notes + 1] = "A GIF has no half-transparent pixels: they are solid or clear in the file" end
  if half == nil or merged == nil then
    notes[#notes + 1] = "This sprite has too many pixels to look at them all"
    if half == nil then notes[#notes + 1] = "A GIF has no half-transparent ones: if there are any, they are solid or clear in the file" end
    if merged == nil then notes[#notes + 1] = "A GIF has at most 256 colors in a frame: if there are more, some are a little different in the file" end
  end
  return #notes > 0 and table.concat(notes, ". ") or nil
end

-- Saves a sprite. how: "copy" (keeps the sprite's own name) or "as".
-- Returns the list of files, or nil and the error.
function base.save_sprite_file(sprite, path, how)
  local ext = (app.fs.fileExtension(path) or ""):lower()
  -- Since API 40 other extensions can add file formats, and nothing tells which.
  local unknown = base.SAVE_TYPES[ext] == nil and ext ~= "" and (app.apiVersion or 0) >= 40
  local err = not unknown and base.check_picture_type(path, sprite.colorMode)
  if err then return nil, err end
  local files = base.files_of_save(sprite, path)
  if #files > 1 then
    -- Aseprite adds the numbers, so the caller did not name these files.
    -- Only with {frame} or the name this sprite has already are its own files
    -- what the caller means.
    local own = path:find("{frame%d*}") or base.fold(app.fs.normalizePath(path)) == base.fold(app.fs.normalizePath(sprite.filename))
    err = base.check_sources(files, own and sprite or nil)
    if err then return nil, err end
  end
  local all_there, check_after = true, nil
  for _, f in ipairs(files) do
    if #files == 1 then check_after, err = base.watch_file(f, sprite) else err = base.check_writable(f) end
    if err then return nil, err end
    if not app.fs.isFile(f) then all_there = false end
  end
  local full = app.fs.normalizePath(path)
  local whole = full:match("^%a:[/\\]") or full:match("^[/\\][/\\]") or full:match("^/")
  local function write(target, targets, as)
    local ok, msg = pcall(base.without_format_alert, function()
      if as and whole then
        app.sprite = sprite
        app.command.SaveFileAs { ui = false, filename = full }
      elseif as then
        -- Only saveAs() makes the whole path of a relative one.
        sprite:saveAs(target)
      else
        sprite:saveCopyAs(target)
      end
    end)
    if not ok then return base.error(-32603, "Save failed: " .. tostring(msg)) end
    for _, f in ipairs(targets) do
      local e = base.check_saved(f)
      if e then return unknown and base.check_picture_type(path) or base.error(-32603, "Aseprite did not write " .. path, { path = path }) end
    end
    return nil
  end
  if all_there and not base.SAVES_ALL[ext] then
    -- A file that is there already does not show whether Aseprite could write
    -- this picture (it may not know the type, or the type not these colors).
    -- A new one does.
    local probe, probes
    for n = 1, 1000 do
      probe = app.fs.joinPath(app.fs.tempPath, string.format("mcp_save_test_%d_%d_x.%s", os.time(), n, ext))
      probes = base.files_of_save(sprite, probe)
      local free = true
      for _, f in ipairs(probes) do free = free and not app.fs.isFile(f) end
      if free then break end
      probes = {}
    end
    if #probes > 0 then
      err = write(probe, probes, false)
      for _, f in ipairs(probes) do if app.fs.isFile(f) then os.remove(f) end end
      if err then return nil, err end
    end
  end
  -- saveAs() gives the sprite the new name and takes away its unsaved mark even
  -- when it could not write. So the file is always written as a copy first,
  -- which leaves the sprite alone. That also asks the user for access to the
  -- file. The command after it does not ask for the same file a second time, and
  -- gives the new name and takes the mark away only when it could write.
  local function check() return check_after and check_after() end
  err = write(path, files, false)
  if how == "as" and whole then
    err = err or write(path, files, true) or check()
    -- Another extension can stop a command.
    if not err and not base.same_path(sprite.filename, full) then
      err = base.error(-32603, "The picture was saved as " .. table.concat(files, ", ") .. ", but the sprite kept its name: Aseprite did not carry out Save As")
    end
  else
    err = err or check()
    if not err and how == "as" then err = write(path, files, true) end
  end
  if err then return nil, err end
  return files, nil
end

-- The upper case of every letter as Windows compares file names (the table of
-- RtlUpcaseUnicodeChar): first, last, step, what to add. string.upper only
-- knows A to Z, and with some languages of Windows it breaks other letters.
base.UPPER = [[
E0,F6,1,-32 F8,FE,1,-32 FF,FF,1,121 101,12F,2,-1 133,137,2,-1 13A,148,2,-1 14B,177,2,-1 17A,17E,2,-1 180,180,1,195
183,185,2,-1 188,188,1,-1 18C,18C,1,-1 192,192,1,-1 195,195,1,97 199,199,1,-1 19A,19A,1,163 19E,19E,1,130 1A1,1A5,2,-1
1A8,1A8,1,-1 1AD,1AD,1,-1 1B0,1B0,1,-1 1B4,1B6,2,-1 1B9,1B9,1,-1 1BD,1BD,1,-1 1BF,1BF,1,56 1C6,1C6,1,-2 1C9,1C9,1,-2
1CC,1CC,1,-2 1CE,1DC,2,-1 1DD,1DD,1,-79 1DF,1EF,2,-1 1F3,1F3,1,-2 1F5,1F5,1,-1 1F9,21F,2,-1 223,233,2,-1 23C,23C,1,-1
242,242,1,-1 247,24F,2,-1 250,250,1,10783 251,251,1,10780 253,253,1,-210 254,254,1,-206 256,257,1,-205 259,259,1,-202
25B,25B,1,-203 260,260,1,-205 263,263,1,-207 268,268,1,-209 269,269,1,-211 26B,26B,1,10743 26F,26F,1,-211
271,271,1,10749 272,272,1,-213 275,275,1,-214 27D,27D,1,10727 280,280,1,-218 283,283,1,-218 288,288,1,-218
289,289,1,-69 28A,28B,1,-217 28C,28C,1,-71 292,292,1,-219 371,373,2,-1 377,377,1,-1 37B,37D,1,130 3AC,3AC,1,-38
3AD,3AF,1,-37 3B1,3C1,1,-32 3C3,3CB,1,-32 3CC,3CC,1,-64 3CD,3CE,1,-63 3D7,3D7,1,-8 3D9,3EF,2,-1 3F2,3F2,1,7
3F8,3F8,1,-1 3FB,3FB,1,-1 430,44F,1,-32 450,45F,1,-80 461,481,2,-1 48B,4BF,2,-1 4C2,4CE,2,-1 4CF,4CF,1,-15
4D1,523,2,-1 561,586,1,-48 1D79,1D79,1,35332 1D7D,1D7D,1,3814 1E01,1E95,2,-1 1EA1,1EFF,2,-1 1F00,1F07,1,8
1F10,1F15,1,8 1F20,1F27,1,8 1F30,1F37,1,8 1F40,1F45,1,8 1F51,1F57,2,8 1F60,1F67,1,8 1F70,1F71,1,74 1F72,1F75,1,86
1F76,1F77,1,100 1F78,1F79,1,128 1F7A,1F7B,1,112 1F7C,1F7D,1,126 1F80,1F87,1,8 1F90,1F97,1,8 1FA0,1FA7,1,8
1FB0,1FB1,1,8 1FB3,1FB3,1,9 1FC3,1FC3,1,9 1FD0,1FD1,1,8 1FE0,1FE1,1,8 1FE5,1FE5,1,7 1FF3,1FF3,1,9 214E,214E,1,-28
2170,217F,1,-16 2184,2184,1,-1 24D0,24E9,1,-26 2C30,2C5E,1,-48 2C61,2C61,1,-1 2C65,2C65,1,-10795 2C66,2C66,1,-10792
2C68,2C6C,2,-1 2C73,2C73,1,-1 2C76,2C76,1,-1 2C81,2CE3,2,-1 2D00,2D25,1,-7264 A641,A65F,2,-1 A663,A66D,2,-1
A681,A697,2,-1 A723,A72F,2,-1 A733,A76F,2,-1 A77A,A77C,2,-1 A77F,A787,2,-1 A78C,A78C,1,-1 FF41,FF5A,1,-32
]]

-- The disk of a Mac also takes "ß" and "ss" for the same name, and a letter
-- with an accent in one or in two characters: what base.UPPER does not know
-- about that. First character, then what each one from there on stands for.
-- Written by server/test/mac-names.py, which also compares it with a real disk.
base.MAC_NAMES = [[
B5:39C C0:41+300,41+301,41+302,41+303,41+308,41+30A C7:43+327,45+300,45+301,45+302,45+308,49+300,49+301,49+302,49+308
D1:4E+303,4F+300,4F+301,4F+302,4F+303,4F+308 D9:55+300,55+301,55+302,55+308,59+301
DF:53+53,41+300,41+301,41+302,41+303,41+308,41+30A E7:43+327,45+300,45+301,45+302,45+308,49+300,49+301,49+302,49+308
F1:4E+303,4F+300,4F+301,4F+302,4F+303,4F+308 F9:55+300,55+301,55+302,55+308,59+301
FF:59+308,41+304,41+304,41+306,41+306,41+328,41+328,43+301,43+301,43+302,43+302,43+307,43+307,43+30C,43+30C,44+30C,
44+30C
112:45+304,45+304,45+306,45+306,45+307,45+307,45+328,45+328,45+30C,45+30C,47+302,47+302,47+306,47+306,47+307,47+307,
47+327,47+327,48+302,48+302 128:49+303,49+303,49+304,49+304,49+306,49+306,49+328,49+328,49+307
134:4A+302,4A+302,4B+327,4B+327 139:4C+301,4C+301,4C+327,4C+327,4C+30C,4C+30C
143:4E+301,4E+301,4E+327,4E+327,4E+30C,4E+30C,2BC+4E 14C:4F+304,4F+304,4F+306,4F+306,4F+30B,4F+30B
154:52+301,52+301,52+327,52+327,52+30C,52+30C,53+301,53+301,53+302,53+302,53+327,53+327,53+30C,53+30C,54+327,54+327,
54+30C,54+30C
168:55+303,55+303,55+304,55+304,55+306,55+306,55+30A,55+30A,55+30B,55+30B,55+328,55+328,57+302,57+302,59+302,59+302,
59+308,5A+301,5A+301,5A+307,5A+307,5A+30C,5A+30C,53 1A0:4F+31B,4F+31B 1AF:55+31B,55+31B 1C5:1C4 1C8:1C7 1CB:1CA
1CD:41+30C,41+30C,49+30C,49+30C,4F+30C,4F+30C,55+30C,55+30C,55+308+304,55+308+304,55+308+301,55+308+301,55+308+30C,
55+308+30C,55+308+300,55+308+300 1DE:41+308+304,41+308+304,41+307+304,41+307+304,C6+304,C6+304
1E6:47+30C,47+30C,4B+30C,4B+30C,4F+328,4F+328,4F+328+304,4F+328+304,1B7+30C,1B7+30C,4A+30C 1F2:1F1 1F4:47+301,47+301
1F8:4E+300,4E+300,41+30A+301,41+30A+301,C6+301,C6+301,D8+301,D8+301,41+30F,41+30F,41+311,41+311,45+30F,45+30F,45+311,
45+311,49+30F,49+30F,49+311,49+311,4F+30F,4F+30F,4F+311,4F+311,52+30F,52+30F,52+311,52+311,55+30F,55+30F,55+311,55+311,
53+326,53+326,54+326,54+326 21E:48+30C,48+30C
226:41+307,41+307,45+327,45+327,4F+308+304,4F+308+304,4F+303+304,4F+303+304,4F+307,4F+307,4F+307+304,4F+307+304,59+304,
59+304 340:300,301 343:313,308+301,399 374:2B9 37E:3B,3F3 385:A8+301,391+301,B7,395+301,397+301,399+301 38C:39F+301
38E:3A5+301,3A9+301,399+308+301 3AA:399+308,3A5+308,391+301,395+301,397+301,399+301,3A5+308+301 3C2:3A3
3CA:399+308,3A5+308,39F+301,3A5+301,3A9+301 3D0:392,398 3D3:3D2+301,3D2+308,3A6,3A0 3F0:39A,3A1 3F4:398,395
400:415+300,415+308 403:413+301 407:406+308 40C:41A+301,418+300,423+306 419:418+306 439:418+306 450:415+300,415+308
453:413+301 457:406+308 45C:41A+301,418+300,423+306 476:474+30F,474+30F 4C1:416+306,416+306
4D0:410+306,410+306,410+308,410+308 4D6:415+306,415+306 4DA:4D8+308,4D8+308,416+308,416+308,417+308,417+308
4E2:418+304,418+304,418+308,418+308,41E+308,41E+308
4EA:4E8+308,4E8+308,42D+308,42D+308,423+304,423+304,423+308,423+308,423+30B,423+30B,427+308,427+308
4F8:42B+308,42B+308 524:525 526:527 528:529 52A:52B 52C:52D 52E:52F 587:535+552
622:627+653,627+654,648+654,627+655,64A+654 6C0:6D5+654 6C2:6C1+654 6D3:6D2+654 929:928+93C 931:930+93C 934:933+93C
958:915+93C,916+93C,917+93C,91C+93C,921+93C,922+93C,92B+93C,92F+93C 9CB:9C7+9BE,9C7+9D7 9DC:9A1+9BC,9A2+9BC
9DF:9AF+9BC A33:A32+A3C A36:A38+A3C A59:A16+A3C,A17+A3C,A1C+A3C A5E:A2B+A3C B48:B47+B56 B4B:B47+B3E,B47+B57
B5C:B21+B3C,B22+B3C B94:B92+BD7 BCA:BC6+BBE,BC7+BBE,BC6+BD7 C48:C46+C56 CC0:CBF+CD5 CC7:CC6+CD5,CC6+CD6
CCA:CC6+CC2,CC6+CC2+CD5 D4A:D46+D3E,D47+D3E,D46+D57 DDA:DD9+DCA DDC:DD9+DCF,DD9+DCF+DCA,DD9+DDF F43:F42+FB7
F4D:F4C+FB7 F52:F51+FB7 F57:F56+FB7 F5C:F5B+FB7 F69:F40+FB5 F73:F71+F72 F75:F71+F74,FB2+F80 F78:FB3+F80 F81:F71+F80
F93:F92+FB7 F9D:F9C+FB7 FA2:FA1+FB7 FA7:FA6+FB7 FAC:FAB+FB7 FB9:F90+FB5 1026:1025+102E 10C7:2D27 10CD:2D2D
13F8:13F0,13F1,13F2,13F3,13F4,13F5 1B06:1B05+1B35 1B08:1B07+1B35 1B0A:1B09+1B35 1B0C:1B0B+1B35 1B0E:1B0D+1B35
1B12:1B11+1B35 1B3B:1B3A+1B35 1B3D:1B3C+1B35 1B40:1B3E+1B35,1B3F+1B35 1B43:1B42+1B35
1C80:412,414,41E,421,422,422,42A,462,A64A,1C8A
1C90:10D0,10D1,10D2,10D3,10D4,10D5,10D6,10D7,10D8,10D9,10DA,10DB,10DC,10DD,10DE,10DF,10E0,10E1,10E2,10E3,10E4,10E5,
10E6,10E7,10E8,10E9,10EA,10EB,10EC,10ED,10EE,10EF,10F0,10F1,10F2,10F3,10F4,10F5,10F6,10F7,10F8,10F9,10FA
1CBD:10FD,10FE,10FF
1E00:41+325,41+325,42+307,42+307,42+323,42+323,42+331,42+331,43+327+301,43+327+301,44+307,44+307,44+323,44+323,44+331,
44+331,44+327,44+327,44+32D,44+32D,45+304+300,45+304+300,45+304+301,45+304+301,45+32D,45+32D,45+330,45+330,45+327+306,
45+327+306,46+307,46+307,47+304,47+304,48+307,48+307,48+323,48+323,48+308,48+308,48+327,48+327,48+32E,48+32E,49+330,
49+330,49+308+301,49+308+301,4B+301,4B+301,4B+323,4B+323,4B+331,4B+331,4C+323,4C+323,4C+323+304,4C+323+304,4C+331,
4C+331,4C+32D,4C+32D,4D+301,4D+301,4D+307,4D+307,4D+323,4D+323,4E+307,4E+307,4E+323,4E+323,4E+331,4E+331,4E+32D,4E+32D,
4F+303+301,4F+303+301,4F+303+308,4F+303+308,4F+304+300,4F+304+300,4F+304+301,4F+304+301,50+301,50+301,50+307,50+307,
52+307,52+307,52+323,52+323,52+323+304,52+323+304,52+331,52+331,53+307,53+307,53+323,53+323,53+301+307,53+301+307,
53+30C+307,53+30C+307,53+323+307,53+323+307,54+307,54+307,54+323,54+323,54+331,54+331,54+32D,54+32D,55+324,55+324,
55+330,55+330,55+32D,55+32D,55+303+301,55+303+301,55+304+308,55+304+308,56+303,56+303,56+323,56+323,57+300,57+300,
57+301,57+301,57+308,57+308,57+307,57+307,57+323,57+323,58+307,58+307,58+308,58+308,59+307,59+307,5A+302,5A+302,5A+323,
5A+323,5A+331,5A+331,48+331,54+308,57+30A,59+30A,41+2BE,53+307 1E9E:53+53
1EA0:41+323,41+323,41+309,41+309,41+302+301,41+302+301,41+302+300,41+302+300,41+302+309,41+302+309,41+302+303,
41+302+303,41+323+302,41+323+302,41+306+301,41+306+301,41+306+300,41+306+300,41+306+309,41+306+309,41+306+303,
41+306+303,41+323+306,41+323+306,45+323,45+323,45+309,45+309,45+303,45+303,45+302+301,45+302+301,45+302+300,45+302+300,
45+302+309,45+302+309,45+302+303,45+302+303,45+323+302,45+323+302,49+309,49+309,49+323,49+323,4F+323,4F+323,4F+309,
4F+309,4F+302+301,4F+302+301,4F+302+300,4F+302+300,4F+302+309,4F+302+309,4F+302+303,4F+302+303,4F+323+302,4F+323+302,
4F+31B+301,4F+31B+301,4F+31B+300,4F+31B+300,4F+31B+309,4F+31B+309,4F+31B+303,4F+31B+303,4F+31B+323,4F+31B+323,55+323,
55+323,55+309,55+309,55+31B+301,55+31B+301,55+31B+300,55+31B+300,55+31B+309,55+31B+309,55+31B+303,55+31B+303,
55+31B+323,55+31B+323,59+300,59+300,59+323,59+323,59+309,59+309,59+303,59+303
1F00:391+313,391+314,391+313+300,391+314+300,391+313+301,391+314+301,391+313+342,391+314+342,391+313,391+314,
391+313+300,391+314+300,391+313+301,391+314+301,391+313+342,391+314+342,395+313,395+314,395+313+300,395+314+300,
395+313+301,395+314+301 1F18:395+313,395+314,395+313+300,395+314+300,395+313+301,395+314+301
1F20:397+313,397+314,397+313+300,397+314+300,397+313+301,397+314+301,397+313+342,397+314+342,397+313,397+314,
397+313+300,397+314+300,397+313+301,397+314+301,397+313+342,397+314+342,399+313,399+314,399+313+300,399+314+300,
399+313+301,399+314+301,399+313+342,399+314+342,399+313,399+314,399+313+300,399+314+300,399+313+301,399+314+301,
399+313+342,399+314+342,39F+313,39F+314,39F+313+300,39F+314+300,39F+313+301,39F+314+301
1F48:39F+313,39F+314,39F+313+300,39F+314+300,39F+313+301,39F+314+301
1F50:3A5+313,3A5+314,3A5+313+300,3A5+314+300,3A5+313+301,3A5+314+301,3A5+313+342,3A5+314+342 1F59:3A5+314
1F5B:3A5+314+300 1F5D:3A5+314+301
1F5F:3A5+314+342,3A9+313,3A9+314,3A9+313+300,3A9+314+300,3A9+313+301,3A9+314+301,3A9+313+342,3A9+314+342,3A9+313,
3A9+314,3A9+313+300,3A9+314+300,3A9+313+301,3A9+314+301,3A9+313+342,3A9+314+342,391+300,391+301,395+300,395+301,
397+300,397+301,399+300,399+301,39F+300,39F+301,3A5+300,3A5+301,3A9+300,3A9+301
1F80:391+313+399,391+314+399,391+313+300+399,391+314+300+399,391+313+301+399,391+314+301+399,391+313+342+399,
391+314+342+399,391+313+399,391+314+399,391+313+300+399,391+314+300+399,391+313+301+399,391+314+301+399,
391+313+342+399,391+314+342+399,397+313+399,397+314+399,397+313+300+399,397+314+300+399,397+313+301+399,
397+314+301+399,397+313+342+399,397+314+342+399,397+313+399,397+314+399,397+313+300+399,397+314+300+399,
397+313+301+399,397+314+301+399,397+313+342+399,397+314+342+399,3A9+313+399,3A9+314+399,3A9+313+300+399,
3A9+314+300+399,3A9+313+301+399,3A9+314+301+399,3A9+313+342+399,3A9+314+342+399,3A9+313+399,3A9+314+399,
3A9+313+300+399,3A9+314+300+399,3A9+313+301+399,3A9+314+301+399,3A9+313+342+399,3A9+314+342+399,391+306,391+304,
391+300+399,391+399,391+301+399 1FB6:391+342,391+342+399,391+306,391+304,391+300,391+301,391+399 1FBE:399
1FC1:A8+342,397+300+399,397+399,397+301+399
1FC6:397+342,397+342+399,395+300,395+301,397+300,397+301,397+399,1FBF+300,1FBF+301,1FBF+342,399+306,399+304,
399+308+300,399+308+301 1FD6:399+342,399+308+342,399+306,399+304,399+300,399+301
1FDD:1FFE+300,1FFE+301,1FFE+342,3A5+306,3A5+304,3A5+308+300,3A5+308+301,3A1+313,3A1+314,3A5+342,3A5+308+342,3A5+306,
3A5+304,3A5+300,3A5+301,3A1+314,A8+300,A8+301,60 1FF2:3A9+300+399,3A9+399,3A9+301+399
1FF6:3A9+342,3A9+342+399,39F+300,39F+301,3A9+300,3A9+301,3A9+399,B4 2000:2002,2003 2126:3A9 212A:4B,41+30A
219A:2190+338,2192+338 21AE:2194+338 21CD:21D0+338,21D4+338,21D2+338 2204:2203+338 2209:2208+338 220C:220B+338
2224:2223+338 2226:2225+338 2241:223C+338 2244:2243+338 2247:2245+338 2249:2248+338 2260:3D+338 2262:2261+338
226D:224D+338,3C+338,3E+338,2264+338,2265+338 2274:2272+338,2273+338 2278:2276+338,2277+338 2280:227A+338,227B+338
2284:2282+338,2283+338 2288:2286+338,2287+338 22AC:22A2+338,22A8+338,22A9+338,22AB+338
22E0:227C+338,227D+338,2291+338,2292+338 22EA:22B2+338,22B3+338,22B4+338,22B5+338 2329:3008,3009 2ADC:2ADD+338
2C2F:2C5F 2C70:252 2C7E:23F,240 2CEB:2CEC 2CED:2CEE 2CF2:2CF3 304C:304B+3099 304E:304D+3099 3050:304F+3099
3052:3051+3099 3054:3053+3099 3056:3055+3099 3058:3057+3099 305A:3059+3099 305C:305B+3099 305E:305D+3099
3060:305F+3099 3062:3061+3099 3065:3064+3099 3067:3066+3099 3069:3068+3099 3070:306F+3099,306F+309A
3073:3072+3099,3072+309A 3076:3075+3099,3075+309A 3079:3078+3099,3078+309A 307C:307B+3099,307B+309A 3094:3046+3099
309E:309D+3099 30AC:30AB+3099 30AE:30AD+3099 30B0:30AF+3099 30B2:30B1+3099 30B4:30B3+3099 30B6:30B5+3099
30B8:30B7+3099 30BA:30B9+3099 30BC:30BB+3099 30BE:30BD+3099 30C0:30BF+3099 30C2:30C1+3099 30C5:30C4+3099
30C7:30C6+3099 30C9:30C8+3099 30D0:30CF+3099,30CF+309A 30D3:30D2+3099,30D2+309A 30D6:30D5+3099,30D5+309A
30D9:30D8+3099,30D8+309A 30DC:30DB+3099,30DB+309A 30F4:30A6+3099 30F7:30EF+3099,30F0+3099,30F1+3099,30F2+3099
30FE:30FD+3099 A660:A661 A698:A699 A69A:A69B A78D:265 A790:A791 A792:A793 A796:A797 A798:A799 A79A:A79B A79C:A79D
A79E:A79F A7A0:A7A1 A7A2:A7A3 A7A4:A7A5 A7A6:A7A7 A7A8:A7A9 A7AA:266,25C,261,26C,26A A7B0:29E,287,29D,AB53,A7B5
A7B6:A7B7 A7B8:A7B9 A7BA:A7BB A7BC:A7BD A7BE:A7BF A7C0:A7C1 A7C2:A7C3 A7C4:A794,282,1D8E,A7C8 A7C9:A7CA A7CB:264,A7CD
A7D0:A7D1 A7D6:A7D7 A7D8:A7D9 A7DA:A7DB A7DC:19B A7F5:A7F6
AB70:13A0,13A1,13A2,13A3,13A4,13A5,13A6,13A7,13A8,13A9,13AA,13AB,13AC,13AD,13AE,13AF,13B0,13B1,13B2,13B3,13B4,13B5,
13B6,13B7,13B8,13B9,13BA,13BB,13BC,13BD,13BE,13BF,13C0,13C1,13C2,13C3,13C4,13C5,13C6,13C7,13C8,13C9,13CA,13CB,13CC,
13CD,13CE,13CF,13D0,13D1,13D2,13D3,13D4,13D5,13D6,13D7,13D8,13D9,13DA,13DB,13DC,13DD,13DE,13DF,13E0,13E1,13E2,13E3,
13E4,13E5,13E6,13E7,13E8,13E9,13EA,13EB,13EC,13ED,13EE,13EF
F900:8C48,66F4,8ECA,8CC8,6ED1,4E32,53E5,9F9C,9F9C,5951,91D1,5587,5948,61F6,7669,7F85,863F,87BA,88F8,908F,6A02,6D1B,
70D9,73DE,843D,916A,99F1,4E82,5375,6B04,721B,862D,9E1E,5D50,6FEB,85CD,8964,62C9,81D8,881F,5ECA,6717,6D6A,72FC,90CE,
4F86,51B7,52DE,64C4,6AD3,7210,76E7,8001,8606,865C,8DEF,9732,9B6F,9DFA,788C,797F,7DA0,83C9,9304,9E7F,8AD6,58DF,5F04,
7C60,807E,7262,78CA,8CC2,96F7,58D8,5C62,6A13,6DDA,6F0F,7D2F,7E37,964B,52D2,808B,51DC,51CC,7A1C,7DBE,83F1,9675,8B80,
62CF,6A02,8AFE,4E39,5BE7,6012,7387,7570,5317,78FB,4FBF,5FA9,4E0D,6CCC,6578,7D22,53C3,585E,7701,8449,8AAA,6BBA,8FB0,
6C88,62FE,82E5,63A0,7565,4EAE,5169,51C9,6881,7CE7,826F,8AD2,91CF,52F5,5442,5973,5EEC,65C5,6FFE,792A,95AD,9A6A,9E97,
9ECE,529B,66C6,6B77,8F62,5E74,6190,6200,649A,6F23,7149,7489,79CA,7DF4,806F,8F26,84EE,9023,934A,5217,52A3,54BD,70C8,
88C2,8AAA,5EC9,5FF5,637B,6BAE,7C3E,7375,4EE4,56F9,5BE7,5DBA,601C,73B2,7469,7F9A,8046,9234,96F6,9748,9818,4F8B,79AE,
91B4,96B8,60E1,4E86,50DA,5BEE,5C3F,6599,6A02,71CE,7642,84FC,907C,9F8D,6688,962E,5289,677B,67F3,6D41,6E9C,7409,7559,
786B,7D10,985E,516D,622E,9678,502B,5D19,6DEA,8F2A,5F8B,6144,6817,7387,9686,5229,540F,5C65,6613,674E,68A8,6CE5,7406,
75E2,7F79,88CF,88E1,91CC,96E2,533F,6EBA,541D,71D0,7498,85FA,96A3,9C57,9E9F,6797,6DCB,81E8,7ACB,7B20,7C92,72C0,7099,
8B58,4EC0,8336,523A,5207,5EA6,62D3,7CD6,5B85,6D1E,66B4,8F3B,884C,964D,898B,5ED3,5140,55C0 FA10:585A FA12:6674
FA15:51DE,732A,76CA,793C,795E,7965,798F,9756,7CBE,7FBD FA20:8612 FA22:8AF8 FA25:9038,90FD
FA2A:98EF,98FC,9928,9DB4,90DE,96B7,4FAE,50E7,514D,52C9,52E4,5351,559D,5606,5668,5840,58A8,5C64,5C6E,6094,6168,618E,
61F2,654F,65E2,6691,6885,6D77,6E1A,6F22,716E,722B,7422,7891,793E,7949,7948,7950,7956,795D,798D,798E,7A40,7A81,7BC0,
7DF4,7E09,7E41,7F72,8005,81ED,8279,8279,8457,8910,8996,8B01,8B39,8CD3,8D08,8FB6,9038,96E3,97FF,983B,6075,242EE,8218
FA70:4E26,51B5,5168,4F80,5145,5180,52C7,52FA,559D,5555,5599,55E2,585A,58B3,5944,5954,5A62,5B28,5ED2,5ED9,5F69,5FAD,
60D8,614E,6108,618E,6160,61F2,6234,63C4,641C,6452,6556,6674,6717,671B,6756,6B79,6BBA,6D41,6EDB,6ECB,6F22,701E,716E,
77A7,7235,72AF,732A,7471,7506,753B,761D,761F,76CA,76DB,76F4,774A,7740,78CC,7AB1,7BC0,7C7B,7D5B,7DF4,7F3E,8005,8352,
83EF,8779,8941,8986,8996,8ABF,8AF8,8ACB,8B01,8AFE,8AED,8B39,8B8A,8D08,8F38,9072,9199,9276,967C,96E3,9756,97DB,97FF,
980B,983B,9B12,9F9C,2284A,22844,233D5,3B9D,4018,4039,25249,25CD0,27ED3,9F43,9F8E
FB00:46+46,46+49,46+4C,46+46+49,46+46+4C,53+54,53+54 FB13:544+546,544+535,544+53B,54E+546,544+53D FB1D:5D9+5B4
FB1F:5F2+5B7
FB2A:5E9+5C1,5E9+5C2,5E9+5BC+5C1,5E9+5BC+5C2,5D0+5B7,5D0+5B8,5D0+5BC,5D1+5BC,5D2+5BC,5D3+5BC,5D4+5BC,5D5+5BC,5D6+5BC
FB38:5D8+5BC,5D9+5BC,5DA+5BC,5DB+5BC,5DC+5BC FB3E:5DE+5BC FB40:5E0+5BC,5E1+5BC FB43:5E3+5BC,5E4+5BC
FB46:5E6+5BC,5E7+5BC,5E8+5BC,5E9+5BC,5EA+5BC,5D5+5B9,5D1+5BF,5DB+5BF,5E4+5BF
10400:10428,10429,1042A,1042B,1042C,1042D,1042E,1042F,10430,10431,10432,10433,10434,10435,10436,10437,10438,10439,
1043A,1043B,1043C,1043D,1043E,1043F,10440,10441,10442,10443,10444,10445,10446,10447,10448,10449,1044A,1044B,1044C,
1044D,1044E,1044F
104B0:104D8,104D9,104DA,104DB,104DC,104DD,104DE,104DF,104E0,104E1,104E2,104E3,104E4,104E5,104E6,104E7,104E8,104E9,
104EA,104EB,104EC,104ED,104EE,104EF,104F0,104F1,104F2,104F3,104F4,104F5,104F6,104F7,104F8,104F9,104FA,104FB
10570:10597,10598,10599,1059A,1059B,1059C,1059D,1059E,1059F,105A0,105A1
1057C:105A3,105A4,105A5,105A6,105A7,105A8,105A9,105AA,105AB,105AC,105AD,105AE,105AF,105B0,105B1
1058C:105B3,105B4,105B5,105B6,105B7,105B8,105B9 10594:105BB,105BC 105C9:105D2+307 105E4:105DA+307
10C80:10CC0,10CC1,10CC2,10CC3,10CC4,10CC5,10CC6,10CC7,10CC8,10CC9,10CCA,10CCB,10CCC,10CCD,10CCE,10CCF,10CD0,10CD1,
10CD2,10CD3,10CD4,10CD5,10CD6,10CD7,10CD8,10CD9,10CDA,10CDB,10CDC,10CDD,10CDE,10CDF,10CE0,10CE1,10CE2,10CE3,10CE4,
10CE5,10CE6,10CE7,10CE8,10CE9,10CEA,10CEB,10CEC,10CED,10CEE,10CEF,10CF0,10CF1,10CF2
10D50:10D70,10D71,10D72,10D73,10D74,10D75,10D76,10D77,10D78,10D79,10D7A,10D7B,10D7C,10D7D,10D7E,10D7F,10D80,10D81,
10D82,10D83,10D84,10D85 1109A:11099+110BA 1109C:1109B+110BA 110AB:110A5+110BA 1112E:11131+11127,11132+11127
1134B:11347+1133E,11347+11357 11383:11382+113C9 11385:11384+113BB 1138E:1138B+113C2 11391:11390+113C9
113C5:113C2+113C2 113C7:113C2+113B8,113C2+113C9 114BB:114B9+114BA,114B9+114B0 114BE:114B9+114BD
115BA:115B8+115AF,115B9+115AF
118A0:118C0,118C1,118C2,118C3,118C4,118C5,118C6,118C7,118C8,118C9,118CA,118CB,118CC,118CD,118CE,118CF,118D0,118D1,
118D2,118D3,118D4,118D5,118D6,118D7,118D8,118D9,118DA,118DB,118DC,118DD,118DE,118DF 11938:11935+11930
16121:1611E+1611E,1611E+16129,1611E+1611F,16129+1611F,1611E+16120,1611E+1611E+1611F,1611E+16129+1611F,
1611E+1611E+16120 16D68:16D67+16D67,16D63+16D67,16D63+16D67+16D67
16E40:16E60,16E61,16E62,16E63,16E64,16E65,16E66,16E67,16E68,16E69,16E6A,16E6B,16E6C,16E6D,16E6E,16E6F,16E70,16E71,
16E72,16E73,16E74,16E75,16E76,16E77,16E78,16E79,16E7A,16E7B,16E7C,16E7D,16E7E,16E7F
1D15E:1D157+1D165,1D158+1D165,1D158+1D165+1D16E,1D158+1D165+1D16F,1D158+1D165+1D170,1D158+1D165+1D171,
1D158+1D165+1D172
1D1BB:1D1B9+1D165,1D1BA+1D165,1D1B9+1D165+1D16E,1D1BA+1D165+1D16E,1D1B9+1D165+1D16F,1D1BA+1D165+1D16F
1E900:1E922,1E923,1E924,1E925,1E926,1E927,1E928,1E929,1E92A,1E92B,1E92C,1E92D,1E92E,1E92F,1E930,1E931,1E932,1E933,
1E934,1E935,1E936,1E937,1E938,1E939,1E93A,1E93B,1E93C,1E93D,1E93E,1E93F,1E940,1E941,1E942,1E943
2F800:4E3D,4E38,4E41,20122,4F60,4FAE,4FBB,5002,507A,5099,50E7,50CF,349E,2063A,514D,5154,5164,5177,2051C,34B9,5167,518D,
2054B,5197,51A4,4ECC,51AC,51B5,291DF,51F5,5203,34DF,523B,5246,5272,5277,3515,52C7,52C9,52E4,52FA,5305,5306,5317,5349,
5351,535A,5373,537D,537F,537F,537F,20A2C,7070,53CA,53DF,20B63,53EB,53F1,5406,549E,5438,5448,5468,54A2,54F6,5510,5553,
5563,5584,5584,5599,55AB,55B3,55C2,5716,5606,5717,5651,5674,5207,58EE,57CE,57F4,580D,578B,5832,5831,58AC,214E4,58F2,
58F7,5906,591A,5922,5962,216A8,216EA,59EC,5A1B,5A27,59D8,5A66,36EE,36FC,5B08,5B3E,5B3E,219C8,5BC3,5BD8,5BE7,5BF3,21B18,
5BFF,5C06,5F53,5C22,3781,5C60,5C6E,5CC0,5C8D,21DE4,5D43,21DE6,5D6E,5D6B,5D7C,5DE1,5DE2,382F,5DFD,5E28,5E3D,5E69,3862,
22183,387C,5EB0,5EB3,5EB6,5ECA,2A392,5EFE,22331,22331,8201,5F22,5F22,38C7,232B8,261DA,5F62,5F6B,38E3,5F9A,5FCD,5FD7,
5FF9,6081,393A,391C,6094,226D4,60C7,6148,614C,614E,614C,617A,618E,61B2,61A4,61AF,61DE,61F2,61F6,6210,621B,625D,62B1,
62D4,6350,22B0C,633D,62FC,6368,6383,63E4,22BF1,6422,63C5,63A9,3A2E,6469,647E,649D,6477,3A6C,654F,656C,2300A,65E3,66F8,
6649,3B19,6691,3B08,3AE4,5192,5195,6700,669C,80AD,43D9,6717,671B,6721,675E,6753,233C3,3B49,67FA,6785,6852,6885,2346D,
688E,681F,6914,3B9D,6942,69A3,69EA,6AA8,236A3,6ADB,3C18,6B21,238A7,6B54,3C4E,6B72,6B9F,6BBA,6BBB,23A8D,21D0B,23AFA,
6C4E,23CBC,6CBF,6CCD,6C67,6D16,6D3E,6D77,6D41,6D69,6D78,6D85,23D1E,6D34,6E2F,6E6E,3D33,6ECB,6EC7,23ED1,6DF9,6F6E,23F5E,
23F8E,6FC6,7039,701E,701B,3D96,704A,707D,7077,70AD,20525,7145,24263,719C,243AB,7228,7235,7250,24608,7280,7295,24735,
24814,737A,738B,3EAC,73A5,3EB8,3EB8,7447,745C,7471,7485,74CA,3F1B,7524,24C36,753E,24C92,7570,2219F,7610,24FA1,24FB8,
25044,3FFC,4008,76F4,250F3,250F2,25119,25133,771E,771F,771F,774A,4039,778B,4046,4096,2541D,784E,788C,78CC,40E3,25626,
7956,2569A,256C5,798F,79EB,412F,7A40,7A4A,7A4F,2597C,25AA7,25AA7,7AEE,4202,25BAB,7BC6,7BC9,4227,25C80,7CD2,42A0,7CE8,
7CE3,7D00,25F86,7D63,4301,7DC7,7E02,7E45,4334,26228,26247,4359,262D9,7F7A,2633E,7F95,7FFA,8005,264DA,26523,8060,265A8,
8070,2335F,43D5,80B2,8103,440B,813E,5AB5,267A7,267B5,23393,2339C,8201,8204,8F9E,446B,8291,828B,829D,52B3,82B1,82B3,
82BD,82E6,26B3C,82E5,831D,8363,83AD,8323,83BD,83E7,8457,8353,83CA,83CC,83DC,26C36,26D6B,26CD5,452B,84F1,84F3,8516,
273CA,8564,26F2C,455D,4561,26FB1,270D2,456B,8650,865C,8667,8669,86A9,8688,870E,86E2,8779,8728,876B,8786,45D7,87E1,8801,
45F9,8860,8863,27667,88D7,88DE,4635,88FA,34BB,278AE,27966,46BE,46C7,8AA0,8AED,8B8A,8C55,27CA8,8CAB,8CC1,8D1B,8D77,
27F2F,20804,8DCB,8DBC,8DF0,208DE,8ED4,8F38,285D2,285ED,9094,90F1,9111,2872E,911B,9238,92D7,92D8,927C,93F9,9415,28BFA,
958B,4995,95B7,28D77,49E6,96C3,5DB2,9723,29145,2921A,4A6E,4A76,97E0,2940A,4AB2,29496,980B,980B,9829,295B6,98E2,4B33,
9929,99A7,99C2,99FE,4BCE,29B30,9B12,9C40,9CFD,4CCE,4CED,9D67,2A0CE,4CF8,2A105,2A20E,2A291,9EBB,4D56,9EF9,9EFE,9F05,
9F0F,9F16,9F3B,2A600
]]

-- The marks that follow a letter: first, how many more, combining class.
base.MAC_MARKS = [[
300,20,230 315,0,232 316,3,220 31A,0,232 31B,0,216 31C,4,220 321,1,202 323,3,220 327,1,202 329,10,220 334,4,1
339,3,220 33D,7,230 345,0,240 346,0,230 347,2,220 34A,2,230 34D,1,220 350,2,230 353,3,220 357,0,230 358,0,232
359,1,220 35B,0,230 35C,0,233 35D,1,234 35F,0,233 360,1,234 362,0,233 363,12,230 483,4,230 591,0,220 592,3,230
596,0,220 597,2,230 59A,0,222 59B,0,220 59C,5,230 5A2,5,220 5A8,1,230 5AA,0,220 5AB,1,230 5AD,0,222 5AE,0,228
5AF,0,230 5B0,0,10 5B1,0,11 5B2,0,12 5B3,0,13 5B4,0,14 5B5,0,15 5B6,0,16 5B7,0,17 5B8,0,18 5B9,1,19 5BB,0,20 5BC,0,21
5BD,0,22 5BF,0,23 5C1,0,24 5C2,0,25 5C4,0,230 5C5,0,220 5C7,0,18 610,7,230 618,0,30 619,0,31 61A,0,32 64B,0,27
64C,0,28 64D,0,29 64E,0,30 64F,0,31 650,0,32 651,0,33 652,0,34 653,1,230 655,1,220 657,4,230 65C,0,220 65D,1,230
65F,0,220 670,0,35 6D6,6,230 6DF,3,230 6E3,0,220 6E4,0,230 6E7,1,230 6EA,0,220 6EB,1,230 6ED,0,220 711,0,36 730,0,230
731,0,220 732,1,230 734,0,220 735,1,230 737,2,220 73A,0,230 73B,1,220 73D,0,230 73E,0,220 73F,2,230 742,0,220
743,0,230 744,0,220 745,0,230 746,0,220 747,0,230 748,0,220 749,1,230 7EB,6,230 7F2,0,220 7F3,0,230 7FD,0,220
816,3,230 81B,8,230 825,2,230 829,4,230 859,2,220 897,1,230 899,2,220 89C,3,230 8CA,4,230 8CF,4,220 8D4,13,230
8E3,0,220 8E4,1,230 8E6,0,220 8E7,1,230 8E9,0,220 8EA,2,230 8ED,2,220 8F0,0,27 8F1,0,28 8F2,0,29 8F3,2,230 8F6,0,220
8F7,1,230 8F9,1,220 8FB,4,230 93C,0,7 94D,0,9 951,0,230 952,0,220 953,1,230 9BC,0,7 9CD,0,9 9FE,0,230 A3C,0,7 A4D,0,9
ABC,0,7 ACD,0,9 B3C,0,7 B4D,0,9 BCD,0,9 C3C,0,7 C4D,0,9 C55,0,84 C56,0,91 CBC,0,7 CCD,0,9 D3B,1,9 D4D,0,9 DCA,0,9
E38,1,103 E3A,0,9 E48,3,107 EB8,1,118 EBA,0,9 EC8,3,122 F18,1,220 F35,0,220 F37,0,220 F39,0,216 F71,0,129 F72,0,130
F74,0,132 F7A,3,130 F80,0,130 F82,1,230 F84,0,9 F86,1,230 FC6,0,220 1037,0,7 1039,1,9 108D,0,220 135D,2,230 1714,1,9
1734,0,9 17D2,0,9 17DD,0,230 18A9,0,228 1939,0,222 193A,0,230 193B,0,220 1A17,0,230 1A18,0,220 1A60,0,9 1A75,7,230
1A7F,0,220 1AB0,4,230 1AB5,5,220 1ABB,1,230 1ABD,0,220 1ABF,1,220 1AC1,1,230 1AC3,1,220 1AC5,4,230 1ACA,0,220
1ACB,3,230 1B34,0,7 1B44,0,9 1B6B,0,230 1B6C,0,220 1B6D,6,230 1BAA,1,9 1BE6,0,7 1BF2,1,9 1C37,0,7 1CD0,2,230 1CD4,0,1
1CD5,4,220 1CDA,1,230 1CDC,3,220 1CE0,0,230 1CE2,6,1 1CED,0,220 1CF4,0,230 1CF8,1,230 1DC0,1,230 1DC2,0,220 1DC3,6,230
1DCA,0,220 1DCB,1,230 1DCD,0,234 1DCE,0,214 1DCF,0,220 1DD0,0,202 1DD1,36,230 1DF6,0,232 1DF7,1,228 1DF9,0,220
1DFA,0,218 1DFB,0,230 1DFC,0,233 1DFD,0,220 1DFE,0,230 1DFF,0,220 20D0,1,230 20D2,1,1 20D4,3,230 20D8,2,1 20DB,1,230
20E1,0,230 20E5,1,1 20E7,0,230 20E8,0,220 20E9,0,230 20EA,1,1 20EC,3,220 20F0,0,230 2CEF,2,230 2D7F,0,9 2DE0,31,230
302A,0,218 302B,0,228 302C,0,232 302D,0,222 302E,1,224 3099,1,8 A66F,0,230 A674,9,230 A69E,1,230 A6F0,1,230 A806,0,9
A82C,0,9 A8C4,0,9 A8E0,17,230 A92B,2,220 A953,0,9 A9B3,0,7 A9C0,0,9 AAB0,0,230 AAB2,1,230 AAB4,0,220 AAB7,1,230
AABE,1,230 AAC1,0,230 AAF6,0,9 ABED,0,9 FB1E,0,26 FE20,6,230 FE27,6,220 FE2E,1,230 101FD,0,220 102E0,0,220 10376,4,230
10A0D,0,220 10A0F,0,230 10A38,0,230 10A39,0,1 10A3A,0,220 10A3F,0,9 10AE5,0,230 10AE6,0,220 10D24,3,230 10D69,4,230
10EAB,1,230 10EFD,2,220 10F46,1,220 10F48,2,230 10F4B,0,220 10F4C,0,230 10F4D,3,220 10F82,0,230 10F83,0,220
10F84,0,230 10F85,0,220 11046,0,9 11070,0,9 1107F,0,9 110B9,0,9 110BA,0,7 11100,2,230 11133,1,9 11173,0,7 111C0,0,9
111CA,0,7 11235,0,9 11236,0,7 112E9,0,7 112EA,0,9 1133B,1,7 1134D,0,9 11366,6,230 11370,4,230 113CE,2,9 11442,0,9
11446,0,7 1145E,0,230 114C2,0,9 114C3,0,7 115BF,0,9 115C0,0,7 1163F,0,9 116B6,0,9 116B7,0,7 1172B,0,9 11839,0,9
1183A,0,7 1193D,1,9 11943,0,7 119E0,0,9 11A34,0,9 11A47,0,9 11A99,0,9 11C3F,0,9 11D42,0,7 11D44,1,9 11D97,0,9
11F41,1,9 1612F,0,9 16AF0,4,1 16B30,6,230 16FF0,1,6 1BC9E,0,1 1D165,1,216 1D167,2,1 1D16D,0,226 1D16E,4,216
1D17B,7,220 1D185,4,230 1D18A,1,220 1D1AA,3,230 1D242,2,230 1E000,6,230 1E008,16,230 1E01B,6,230 1E023,1,230
1E026,4,230 1E08F,0,230 1E130,6,230 1E2AE,0,230 1E2EC,3,230 1E4EC,1,232 1E4EE,0,220 1E4EF,0,230 1E5EE,0,230
1E5EF,0,220 1E8D0,6,220 1E944,5,230 1E94A,0,7
]]

base.is_mac = select(2, pcall(function() return app.os.macos end)) == true

function base.fold_mac(name)
  if not base.mac_names then
    local names = {}
    for first, list in base.MAC_NAMES:gsub(",%s+", ","):gmatch("(%x+):([%x%+,]+)") do
      local c = tonumber(first, 16)
      for codes in list:gmatch("[^,]+") do
        names[utf8.char(c)] = codes:gsub("%x+", function(h) return utf8.char(tonumber(h, 16)) end):gsub("%+", "")
        c = c + 1
      end
    end
    base.mac_names, base.mac_marks = names, {}
    for first, more, class in base.MAC_MARKS:gmatch("(%x+),(%d+),(%d+)") do
      first = tonumber(first, 16)
      for c = first, first + tonumber(more) do base.mac_marks[utf8.char(c)] = tonumber(class) end
    end
  end
  name = name:gsub("[\194-\244][\128-\191]+", function(ch)
    if ch >= "\u{AC00}" and ch <= "\u{D7A3}" then -- Hangul: the parts of the syllable
      local n = utf8.codepoint(ch) - 0xAC00
      return utf8.char(0x1100 + n // 588, 0x1161 + n % 588 // 28) .. (n % 28 > 0 and utf8.char(0x11A7 + n % 28) or "")
    end
    return base.mac_names[ch]
  end)
  -- Marks of different classes on one letter (an accent above, a dot below)
  -- mean the same in any order.
  local out, classes = {}, {}
  for ch in name:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    local class, i = base.mac_marks[ch] or 0, #out + 1
    while class > 0 and i > 1 and classes[i - 1] > class do
      out[i], classes[i] = out[i - 1], classes[i - 1]
      i = i - 1
    end
    out[i], classes[i] = ch, class
  end
  return table.concat(out)
end

-- A file name for comparing: most disks take "Étoile" and "étoile" for the same
-- file.
function base.fold(name)
  if base.is_mac then name = base.fold_mac(name) end
  if not base.upper then
    base.upper = {}
    for a, b, step, add in base.UPPER:gmatch("(%x+),(%x+),(%d),(-?%d+)") do
      for c = tonumber(a, 16), tonumber(b, 16), tonumber(step) do base.upper[utf8.char(c)] = utf8.char(c + tonumber(add)) end
    end
  end
  name = name:gsub("[a-z]", function(ch) return string.char(ch:byte() - 32) end)
  return (name:gsub("[\194-\244][\128-\191]+", base.upper))
end

-- For names a tool makes up itself: an error when one of them is the file that
-- an open sprite was opened from. (A path the caller names is theirs to choose,
-- for example to export again over a sheet that is open for a look.)
-- except: a sprite whose own file may be overwritten.
function base.check_sources(paths, except)
  -- Upper case is ignored on every system: the disk of a Mac does so too.
  local function key(p) return base.fold(app.fs.normalizePath(p)) end
  local sources = {}
  for _, s in ipairs(app.sprites) do
    if s.filename ~= "" and not (except and s.id == except.id) then
      sources[key(s.filename)] = true
      -- walk001.png, walk002.png ... opened as one animation
      for _, f in ipairs(base.files_of_save(s, s.filename)) do sources[key(f)] = true end
    end
  end
  for _, path in ipairs(paths) do
    if sources[key(path)] then
      return base.error_invalid_params("Nothing was exported: " .. path .. " is the file an open sprite was opened from, and would be overwritten. Choose another name or folder")
    end
  end
  return nil
end

-- Saves one image. Pictures of indexed sprites need the sprite's palette (an
-- image that is in no cel has none, and Aseprite then writes all colours black).
-- Returns nil, or the error.
function base.save_image(sprite, img, path)
  local err = base.check_picture_type(path, img.colorMode) or base.check_folder(path)
  if err then return err end
  local ok, res = pcall(base.without_format_alert, function()
    if img.colorMode == ColorMode.INDEXED and sprite then
      return { img:saveAs { filename = path, palette = sprite.palettes[1] } }
    end
    return { img:saveAs(path) }
  end)
  if not ok then return base.error(-32603, "Save failed: " .. tostring(res)) end
  if res[1] == false then return base.error(-32603, "Nothing was saved: cannot write to " .. path .. " (read-only, in use or not a valid name)", { path = path }) end
  return base.check_saved(path)
end

-- Write a text file, creating the parent directory first. io.open returns nil
-- when the directory is missing, so the naive `if f then ... end` pattern
-- reports success for files that were never created. Returns ok, err.
function base.write_text_file(path, content)
  local err = base.check_folder(path)
  if err then return false, err end
  local f = io.open(path, "w")
  if not f then
    return false, base.error(-32603,
      "Failed to write file (could not open for writing): " .. tostring(path),
      { path = path })
  end
  local ok, msg = f:write(content)
  -- What the system buffers can still fail here, for example on a full disk.
  local closed, msg2 = f:close()
  if ok and not closed then ok, msg = closed, msg2 end
  if not ok then return false, base.error(-32603, "Failed to write " .. tostring(path) .. ": " .. tostring(msg)) end
  return true, nil
end

----------------------------------------------------------------------
-- Shared by all exporters. Exported pictures are always RGBA: an Image of an
-- indexed sprite saved on its own has no palette and comes out black.
----------------------------------------------------------------------
-- A scale factor, checked against the size of the result. Returns scale, err.
function base.scale(sprite, params)
  local scale = params.scale
  if scale == nil then return 1, nil end
  if type(scale) ~= "number" or not (scale > 0 and scale <= 256) then
    return nil, base.error_invalid_params("scale must be a number above 0 and at most 256, got " .. base.show(scale))
  end
  local w, h = sprite.width * scale, sprite.height * scale
  if w > 65535 or h > 65535 then
    return nil, base.error_invalid_params(string.format("scale %s makes a picture of %.0fx%.0f pixels, which is too large", base.show(scale), w, h))
  end
  if scale > 1 then
    local err = base.check_image_size(w // 1, h // 1)
    if err then return nil, err end
  end
  return scale, nil
end

function base.scaled_size(sprite, scale)
  return math.max(1, math.floor(sprite.width * scale + 0.5)), math.max(1, math.floor(sprite.height * scale + 0.5))
end

-- One frame as it is seen (visible layers), scaled with hard pixel edges.
function base.render_scaled(sprite, frame_number, scale)
  local img = base.render(sprite, frame_number)
  local w, h = base.scaled_size(sprite, scale)
  if w ~= img.width or h ~= img.height then img:resize(w, h) end
  return img
end

function base.check_image_size(w, h)
  if w * h > 16384 * 8192 then
    return base.error_invalid_params(string.format("The picture would be %.0fx%.0f pixels, which is too large. Use fewer frames, another layout or a smaller scale", w, h))
  end
  return nil
end

-- Renders the frames from..to and lays them out. o: scale, trim, cols, rows,
-- column_major, padding (between the cells), inner (around each frame).
-- Returns { image, width, height, cell_width, cell_height, frames = { { x, y, w, h, off_x, off_y } } }, err.
function base.make_sheet(sprite, from, to, o)
  local fw, fh = base.scaled_size(sprite, o.scale)
  local count = to - from + 1
  local err = base.check_image_size(fw * count, fh)
  if err then return nil, err end
  local imgs, rects = {}, {}
  local cw, ch = fw, fh
  if o.trim then cw, ch = 1, 1 end
  for i = 1, count do
    local img = base.render_scaled(sprite, from + i - 1, o.scale)
    local r = Rectangle(0, 0, fw, fh)
    if o.trim then
      r = img:shrinkBounds()
      -- An empty frame keeps one transparent pixel.
      if r.isEmpty then r = Rectangle(0, 0, 1, 1) end
      img = Image(img, r)
    end
    imgs[i], rects[i] = img, r
    cw, ch = math.max(cw, r.width), math.max(ch, r.height)
  end
  local padding, inner = o.padding or 0, o.inner or 0
  local step_x, step_y = cw + 2 * inner + padding, ch + 2 * inner + padding
  local sheet = { width = o.cols * step_x - padding, height = o.rows * step_y - padding, cell_width = cw, cell_height = ch, frames = {} }
  err = base.check_image_size(sheet.width, sheet.height)
  if err then return nil, err end
  local out = Image(ImageSpec { width = sheet.width, height = sheet.height, colorMode = ColorMode.RGB, transparentColor = 0 })
  out:clear()
  for i = 1, count do
    local c, r = base.cell_pos(i - 1, o.cols, o.rows, o.column_major)
    local x, y = c * step_x + inner, r * step_y + inner
    out:drawImage(imgs[i], Point(x, y), 255, BlendMode.SRC)
    sheet.frames[i] = { x = x, y = y, w = rects[i].width, h = rects[i].height, off_x = rects[i].x, off_y = rects[i].y }
  end
  sheet.image = out
  return sheet, nil
end

-- Grid for the sheet layout. Returns cols, rows, column_major.
--   horizontal: one row        vertical: one column
--   rows:    row-major grid, `columns` cells per row (default ceil(sqrt(n)))
--   columns: column-major grid, `rows` cells per column (default ceil(sqrt(n)))
-- (Same meaning as Aseprite's own "By Rows" / "By Columns" sheet types.)
function base.grid_layout(sheet_type, count, columns, rows)
  count = math.max(count, 1)
  if sheet_type == "vertical" then
    return 1, count, false
  elseif sheet_type == "rows" then
    local c = math.min(columns or math.ceil(math.sqrt(count)), count)
    return c, math.ceil(count / c), false
  elseif sheet_type == "columns" then
    local r = math.min(rows or math.ceil(math.sqrt(count)), count)
    return math.ceil(count / r), r, true
  end
  return count, 1, false
end

-- 0-based cell index -> col, row
function base.cell_pos(k, cols, rows, column_major)
  if column_major then
    return math.floor(k / rows), k % rows
  end
  return k % cols, math.floor(k / cols)
end

-- Gives every name its own file name: without characters that a file name
-- cannot have, and not twice the same (Windows does not tell A from a).
-- No %c and %s here: with the locale of Aseprite they also match single bytes
-- of letters such as "あ", and what is left is no text any more.
function base.file_namer(replace_spaces)
  local used = {}
  return function(name)
    local n = tostring(name):gsub(replace_spaces and '[\\/:%*%?"<>|\0-\32\127]' or '[\\/:%*%?"<>|\0-\31\127]', "_"):gsub("[%. ]+$", "")
    if n == "" then n = "unnamed" end
    local stem = n:upper():match("^[^%.]*")
    if stem == "CON" or stem == "PRN" or stem == "AUX" or stem == "NUL" or stem:match("^COM%d$") or stem:match("^LPT%d$") then n = "_" .. n end
    local out, i = n, 1
    while used[base.fold(out)] do
      i = i + 1
      out = n .. "_" .. i
    end
    used[base.fold(out)] = true
    return out
  end
end

-- Saving a sprite in a format that lacks layers/tags/etc. (GIF, PNG, ...)
-- shows Aseprite's "File format doesn't support ... continue anyway?" alert
-- whenever a UI exists, even for SaveFileCopyAs{ ui=false } and
-- Sprite:saveCopyAs() (app/file/file.cpp checks the UI context, not the
-- command's ui flag). Nobody answers it during an MCP call, so the call hangs
-- until it times out. Profiles where "Don't show this alert again" was once
-- ticked never see it, which hid the problem; fresh installs on any OS do.
-- The per-format options dialogs ("GIF Options", JPEG quality, ...) behave the
-- same way. Run fn with all of them off (Aseprite then answers "Yes" / uses
-- the stored options) and restore the user's settings afterwards.
-- Runs fn with some of the user's settings changed, and puts them back.
-- list: { settings section, key, value for this time }
function base.with_settings(list, fn)
  local saved = {}
  for _, a in ipairs(list) do
    pcall(function()
      local section = a[1]()
      local old = section[a[2]]
      if old ~= nil and old ~= a[3] then
        section[a[2]] = a[3]
        saved[#saved + 1] = { section, a[2], old }
      end
    end)
  end
  local ok, res = pcall(fn)
  for _, s in ipairs(saved) do pcall(function() s[1][s[2]] = s[3] end) end
  if not ok then error(res, 0) end
  return res
end

local FORMAT_ALERTS = {
  { "save_file", "show_file_format_doesnt_support_alert" },
  { "save_file", "show_export_animation_in_sequence_alert" },
  { "gif", "show_alert" }, { "jpeg", "show_alert" }, { "webp", "show_alert" },
  { "svg", "show_alert" }, { "tga", "show_alert" }, { "css", "show_alert" },
}
function base.without_format_alert(fn)
  local saved = {}
  local prefs = app.preferences
  for _, a in ipairs(FORMAT_ALERTS) do
    pcall(function()
      local sec = prefs[a[1]]
      local old = sec[a[2]]
      if old ~= nil then
        saved[#saved + 1] = { sec, a[2], old }
        sec[a[2]] = false
      end
    end)
  end
  local ok, res = pcall(fn)
  for _, s in ipairs(saved) do
    pcall(function() s[1][s[2]] = s[3] end)
  end
  if not ok then error(res, 0) end
  return res
end

----------------------------------------------------------------------
-- Sprite Commands
----------------------------------------------------------------------
local sprite_cmds = {}

function sprite_cmds.create_sprite(params)
  local n, err = base.ints(params, { { "width", { min = 1, max = 65535, default = 32 } }, { "height", { min = 1, max = 65535, default = 32 } } })
  err = err or base.check_canvas(n.width, n.height)
  if err then return err end
  local color_mode_str = base.optional_string(params, "color_mode", "rgba")

  local mode = ColorMode.RGB
  if color_mode_str == "indexed" then
    mode = ColorMode.INDEXED
  elseif color_mode_str == "grayscale" then
    mode = ColorMode.GRAY
  end

  local sprite = Sprite(n.width, n.height, mode)
  if not sprite then
    return base.error(-32603, "Failed to create sprite")
  end

  return base.success({
    width = sprite.width,
    height = sprite.height,
    color_mode = enum_util.color_mode_name(sprite.colorMode),
    filename = sprite.filename,
    layers = #sprite.layers,
    frames = #sprite.frames,
  })
end

function sprite_cmds.open_sprite(params)
  local path, err = base.require_string(params, "path")
  if err then return err end

  -- app.open() on a missing file pops Aseprite's Console ("File not found");
  -- report it as a normal tool error instead.
  if not app.fs.isFile(path) then
    return base.error(-32001, "File not found: " .. path)
  end

  -- With walk1.png, walk2.png ... in the folder, Aseprite asks whether to open
  -- them as one animation, and nothing goes on until somebody answers. Decide it
  -- here for this one call, unless the user has told Aseprite what to do.
  local prefs, before
  pcall(function()
    prefs = app.preferences.open_file
    before = prefs.open_sequence
  end)
  local open_already, unsaved = {}, false
  for _, s in ipairs(app.sprites) do
    if autosync.same_path(s.filename, path) then
      open_already[#open_already + 1] = s.id
      local known, modified = pcall(function() return s.isModified end)
      unsaved = unsaved or (known and modified)
    end
  end
  local sequence = params.sequence
  if sequence == nil and before == 0 then sequence = false end -- 0: ask, 1: yes, 2: no
  local ok, sprite = pcall(function()
    if before and sequence ~= nil then prefs.open_sequence = sequence and 1 or 2 end
    local opened = app.open(path)
    return opened
  end)
  if before then pcall(function() prefs.open_sequence = before end) end
  if not ok or not sprite then
    return base.error(-32603, "Failed to open file: " .. path)
  end

  local twice = #open_already > 0
  return base.success({
    width = sprite.width,
    height = sprite.height,
    color_mode = enum_util.color_mode_name(sprite.colorMode),
    filename = sprite.filename,
    layers = #sprite.layers,
    frames = #sprite.frames,
    already_open = twice and open_already or nil,
    note = twice and string.format("This file was open already%s. This is a second sprite read from the file, and saving one overwrites the other. To go on with the first, close this one and use set_active_sprite with id %d",
      unsaved and ", with unsaved changes that are not in this one" or "", open_already[1]) or nil,
  })
end

function sprite_cmds.save_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path = base.optional_string(params, "path", nil)
  -- When true, adopt the new filename (real Save As) so the sprite is no longer
  -- the ambiguous "Sprite"; default keeps the historical save-copy behaviour.
  local rename = base.optional_bool(params, "rename", false)
  -- Lua's Sprite:saveAs()/saveCopyAs() do not fire the sprite 'save' event,
  -- so the Godot auto-sync is triggered explicitly after the sprite's own file
  -- was written (suppressing the event path in case a future Aseprite does
  -- fire it, so the export never runs twice).
  local function save(target, how)
    autosync.suppress = (autosync.suppress or 0) + 1
    local ok, files, save_err = pcall(base.save_sprite_file, sprite, target, how)
    autosync.suppress = autosync.suppress - 1
    if not ok then return nil, base.error(-32603, "Save failed: " .. tostring(files)) end
    return files, save_err
  end
  -- own: the file is the sprite's own now, and what is not in it is gone when
  -- the sprite is closed.
  local function finish(answer, file, own)
    if own then
      local what = base.inexact_colors(sprite, file)
      base.inexact[sprite.id] = what and { file = sprite.filename, what = what } or nil
    end
    if (app.fs.fileExtension(file) or ""):lower() == "gif" then
      local gif = base.gif_note(sprite)
      if gif then base.add_note(answer, gif) end
    elseif not own then
      local what = base.inexact_colors(sprite, file)
      if what then base.add_note(answer, "Not the same in the saved file: " .. what) end
    end
    local lost = own and base.not_in_file(sprite, sprite.filename)
    if lost then
      answer.not_saved = lost
      base.add_note(answer, string.format("A .%s file only keeps the finished picture. Not in it: %s. Save it as .aseprite too (path, rename: true) before closing it, or they are lost",
        app.fs.fileExtension(file):lower(), table.concat(lost, "; ")))
    end
    return base.success(answer)
  end
  if path then
    if path == "" then return base.error_invalid_params("path is empty") end
    local _, synced = autosync.find(sprite.filename)
    local files, save_err = save(path, rename and "as" or "copy")
    if save_err then return save_err end
    local resolved, exists, rewritten = base.resolve_saved_path(path)
    if #files > 1 then
      -- A numbered sequence: name the files that are really there.
      resolved = base.resolve_saved_path(files[1])
      exists = true
    end
    local sync = nil
    if rename or autosync.same_path(resolved, sprite.filename) then
      sync = autosync.after_save(sprite, "save_sprite")
    end
    local answer = {
      filename = resolved,
      requested_path = path,
      exists = exists,
      path_rewritten = rewritten,
      saved_as_copy = not rename,
      files = #files > 1 and files or nil,
      note = #files > 1 and "This file type holds one frame, so every frame was saved to its own file" or nil,
      autosync = sync,
    }
    if rename and synced and synced.enabled ~= false and not autosync.find(sprite.filename) then
      base.add_note(answer, "The Godot auto-sync stays with " .. synced.path .. " and does not follow this file. Use enable_godot_autosync for the new one")
    end
    return finish(answer, path, rename)
  elseif sprite.filename and sprite.filename ~= "" and sprite.filename ~= "Sprite" then
    local files, save_err = save(sprite.filename, "as")
    if save_err then return save_err end
    local resolved, exists = base.resolve_saved_path(files[1])
    local sync = autosync.after_save(sprite, "save_sprite")
    return finish({ filename = resolved, exists = exists, files = #files > 1 and files or nil, autosync = sync }, resolved, true)
  else
    return base.error_invalid_params(
      "Sprite has no filename. Please provide a 'path' parameter to save to.")
  end
end

function sprite_cmds.close_sprite(params)
  local sprite, err = base.sprite_or_active(params, true)
  if err then return err end

  -- close() asks nobody and leaves nothing to reopen, so what is in no file is
  -- kept in one first.
  local known, modified = pcall(function() return sprite.isModified end)
  local kept
  local changed = known and modified
  if changed or base.not_in_file(sprite, sprite.filename) then
    local stem = app.fs.fileTitle(sprite.filename):gsub("[^%w%-_]", "_")
    for n = 1, 1000 do
      kept = app.fs.joinPath(app.fs.tempPath, string.format("aseprite_mcp_unsaved_%s_%s_%d.aseprite", stem, os.date("%Y%m%d_%H%M%S"), n))
      if not app.fs.isFile(kept) then break end
    end
    local active = app.sprite
    app.sprite = sprite
    local ok = pcall(base.without_format_alert, function() app.command.SaveFileCopyAs { ui = false, filename = kept } end)
    if active and active ~= sprite then app.sprite = active end
    if not ok or not app.fs.isFile(kept) then
      return base.error(-32603, "The sprite was not closed: it has unsaved changes, and they could not be kept in " .. kept .. ". Save it with save_sprite first")
    end
  end
  base.inexact[sprite.id] = nil
  sprite:close()
  return base.success({
    closed = true,
    unsaved_copy = kept,
    note = kept and "The sprite had " .. (changed and "unsaved changes that are" or "more than its file type can hold, such as layers, tags or times, that is") .. " not in its own file. unsaved_copy is a temporary file with everything. To keep it, open it and save it where it belongs" or nil,
  })
end

function sprite_cmds.get_sprite_info(params)
  local sprite, err = base.sprite_or_active(params)
  if err then return err end

  local layers_info = {}
  for i, layer in ipairs(sprite.layers) do
    layers_info[i] = {
      name = layer.name,
      type = layer.isGroup and "group" or (layer.isTilemap and "tilemap" or "normal"),
      visible = layer.isVisible,
      opacity = layer.opacity,
      blend_mode = enum_util.blend_mode_name(layer.blendMode),
    }
  end

  local tags_info = {}
  for i, tag in ipairs(sprite.tags) do
    tags_info[i] = {
      name = tag.name,
      from_frame = tag.fromFrame.frameNumber,
      to_frame = tag.toFrame.frameNumber,
      ani_dir = enum_util.ani_dir_name(tag.aniDir),
    }
  end

  return base.success({
    filename = sprite.filename,
    width = sprite.width,
    height = sprite.height,
    color_mode = enum_util.color_mode_name(sprite.colorMode),
    frame_count = #sprite.frames,
    layer_count = #sprite.layers,
    tag_count = #sprite.tags,
    slice_count = #sprite.slices,
    grid_width = sprite.gridBounds.width,
    grid_height = sprite.gridBounds.height,
    layers = layers_info,
    tags = tags_info,
    palette_size = #sprite.palettes[1],
  })
end

function sprite_cmds.list_open_sprites(params)
  local sprites = {}
  for i, s in ipairs(app.sprites) do
    sprites[i] = {
      id = s.id,                 -- stable per-session handle (unambiguous)
      filename = s.filename,
      width = s.width,
      height = s.height,
      frames = #s.frames,
      layers = #s.layers,
      is_active = (s == app.sprite),
    }
  end
  return base.success({ sprites = sprites, count = #sprites })
end

-- The sprite named by `id` or `filename`, or the active one when neither is given.
function base.sprite_or_active(params, exact)
  if params.id == nil and params.filename == nil then return base.get_sprite() end
  return base.resolve_sprite(params, exact)
end

-- Resolve a sprite by stable `id` (preferred, unambiguous) or `filename`: the
-- whole path, or the last part of it. exact: the name without its type is not
-- enough (to close a sprite).
function base.resolve_sprite(params, exact)
  if params.id ~= nil then
    local want, err = base.int(params, "id")
    if err then return nil, err end
    for _, s in ipairs(app.sprites) do
      if s.id == want then return s, nil end
    end
    return nil, base.error(-32001, "Sprite not found by id: " .. tostring(want))
  end
  local filename = params.filename
  if filename ~= nil and type(filename) == "string" and filename ~= "" then
    local function plain(p) return (p:gsub("\\", "/")) end
    local want = plain(filename)
    local found = {}
    for _, s in ipairs(app.sprites) do
      if plain(s.filename) == want then found[#found + 1] = s end
    end
    if #found == 0 then
      for _, s in ipairs(app.sprites) do
        if plain(s.filename):sub(-#want - 1) == "/" .. want then found[#found + 1] = s end
      end
    end
    if #found == 0 and not exact and app.fs.fileExtension(filename) == "" then
      -- The name without its type.
      for _, s in ipairs(app.sprites) do
        if app.fs.fileTitle(s.filename) == filename then found[#found + 1] = s end
      end
    end
    if #found == 1 then return found[1], nil end
    if #found == 0 then return nil, base.error(-32001, "Sprite not found: " .. filename) end
    local ids = {}
    for i, s in ipairs(found) do ids[i] = tostring(s.id) end
    return nil, base.error_invalid_params(string.format(
      "%d open sprites are named '%s'. Say which one by its id (%s; see list_open_sprites)", #found, filename, table.concat(ids, ", ")))
  end
  return nil, base.error_invalid_params("Provide a sprite 'id' (from list_open_sprites) or 'filename'")
end

function sprite_cmds.set_active_sprite(params)
  local s, err = base.resolve_sprite(params)
  if err then return err end
  app.sprite = s
  return base.success({ active = s.filename, id = s.id })
end

function sprite_cmds.resize_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, err2 = base.ints(params, { { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } } })
  err2 = err2 or base.check_canvas(n.width, n.height)
  if err2 then return err2 end

  local scale_content = base.optional_bool(params, "scale_content", true)
  local method = base.optional_string(params, "method", "nearest")

  local note
  if sprite.width ~= n.width or sprite.height ~= n.height then
    if scale_content then
      for _, layer in ipairs(base.all_layers(sprite)) do
        if layer.isTilemap and not note then
          local t = layer.tileset.grid.tileSize
          if t.width * n.width % sprite.width ~= 0 or t.height * n.height % sprite.height ~= 0 then
            note = string.format("The %dx%d tiles of '%s' do not scale to whole pixels, so its tiles have another size than the rest of the picture. Use a size where they do, for example twice the old one", t.width, t.height, layer.name)
          end
        end
      end
      app.command.SpriteSize {
        ui = false,
        width = n.width,
        height = n.height,
        method = method,
      }
    else
      -- CanvasSize knows no width/height; the bounds keep the top left corner.
      app.command.CanvasSize { ui = false, bounds = Rectangle(0, 0, n.width, n.height), trimOutside = false }
    end
  end
  if sprite.width ~= n.width or sprite.height ~= n.height then
    return base.error(-32603, string.format("Aseprite did not resize the sprite: it is %dx%d", sprite.width, sprite.height))
  end

  return base.success({
    width = sprite.width,
    height = sprite.height,
    note = note,
  })
end

function sprite_cmds.crop_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local mode = base.optional_string(params, "mode", "content")
  if mode == "selection" then
    if sprite.selection.isEmpty then
      return base.error_invalid_params("Nothing is selected. Use select_rect first, or mode 'content'")
    end
    local area = geometry.clamp_rect(sprite.selection.bounds, sprite)
    if area.width < 1 or area.height < 1 then return base.error_invalid_params("The selection is outside the canvas") end
    app.transaction("Crop Sprite", function() sprite:crop(area) end)
  else
    local any = false
    for i = 1, #sprite.frames do
      if not base.render(sprite, i):isEmpty() then any = true break end
    end
    if not any then return base.error_invalid_params("The sprite has no visible content to crop to") end
    app.command.AutocropSprite { ui = false }
  end

  return base.success({
    width = sprite.width,
    height = sprite.height,
  })
end

function base.top_layers(sprite)
  local out = {}
  for i, l in ipairs(sprite.layers) do out[i] = l end
  return out
end

function sprite_cmds.flatten_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local visible = 0
  for _, l in ipairs(sprite.layers) do if l.isVisible then visible = visible + 1 end end
  if visible == 0 then return base.error_invalid_params("No layer is visible, so there is nothing to flatten") end
  app.transaction("Flatten", function()
    -- A visible group goes with all that is in it: take its hidden layers out first.
    local function rescue(group)
      for i = #group.layers, 1, -1 do
        local l = group.layers[i]
        if not l.isVisible then l.parent = sprite
        elseif l.isGroup then rescue(l) end
      end
    end
    for _, l in ipairs(base.top_layers(sprite)) do
      if l.isGroup and l.isVisible then rescue(l) end
    end
    -- Without visibleOnly Aseprite would also draw the hidden layers.
    app.command.FlattenLayers { ui = false, visibleOnly = true }
  end)

  local hidden = 0
  for _, l in ipairs(sprite.layers) do if not l.isVisible then hidden = hidden + 1 end end
  return base.success({
    layers = #sprite.layers,
    hidden_layers_kept = hidden > 0 and hidden or nil,
  })
end

function sprite_cmds.get_sprite_screenshot(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local frame, err2 = base.frame(sprite, params)
  if err2 then return err2 end

  local data, err3 = base.png_bytes(base.render(sprite, frame.frameNumber))
  if err3 then return err3 end

  return base.success({
    image = _G.MCP_BASE64.encode(data),
    width = sprite.width,
    height = sprite.height,
    frame = frame.frameNumber,
  })
end

function sprite_cmds.set_sprite_grid(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, err2 = base.ints(params, {
    { "grid_width", { min = 1, max = 65535 } }, { "grid_height", { min = 1, max = 65535 } },
    { "origin_x", { min = -65535, max = 65535, default = 0 } }, { "origin_y", { min = -65535, max = 65535, default = 0 } },
  })
  if err2 then return err2 end

  sprite.gridBounds = Rectangle(n.origin_x, n.origin_y, n.grid_width, n.grid_height)

  local g = sprite.gridBounds
  return base.success({
    grid_width = g.width,
    grid_height = g.height,
    origin_x = g.x,
    origin_y = g.y,
  })
end

----------------------------------------------------------------------
-- Layer Commands
----------------------------------------------------------------------
local layer_cmds = {}

local function layer_info(layer, depth)
  depth = depth or 0
  local info = {
    name = layer.name,
    type = layer.isGroup and "group" or (layer.isTilemap and "tilemap" or "normal"),
    visible = layer.isVisible,
    opacity = layer.opacity,
    blend_mode = enum_util.blend_mode_name(layer.blendMode),
    stack_index = layer.stackIndex,
    depth = depth,
    is_editable = layer.isEditable,
    is_background = layer.isBackground,
  }

  if layer.isGroup then
    info.children = {}
    for i, child in ipairs(layer.layers) do
      info.children[i] = layer_info(child, depth + 1)
    end
  end

  return info
end

function layer_cmds.get_layers(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layers = {}
  for i, layer in ipairs(sprite.layers) do
    layers[i] = layer_info(layer)
  end

  return base.success({
    layers = layers,
    count = #sprite.layers,
    active_layer = app.layer and app.layer.name or nil,
  })
end

function layer_cmds.add_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name = base.optional_string(params, "name", nil)
  local layer_type = base.optional_string(params, "type", "normal")
  local parent_name = base.optional_string(params, "parent", nil)
  local below_name = base.optional_string(params, "below", nil)

  local parent_layer = nil
  if parent_name then
    parent_layer = base.find_layer(sprite, parent_name)
    if not parent_layer or not parent_layer.isGroup then
      return base.error_invalid_params("Parent group not found or not a group: " .. parent_name)
    end
  end
  local ref = nil
  if below_name then
    ref = base.find_layer(sprite, below_name)
    if not ref then return base.error_layer_not_found(below_name) end
    if ref.isBackground then return base.error_invalid_params("Nothing can be below the background layer '" .. below_name .. "'") end
    if parent_layer and ref.parent ~= parent_layer then
      return base.error_invalid_params(string.format("Layer '%s' is not in the group '%s'", below_name, parent_name))
    end
    if ref.parent ~= sprite then parent_layer = ref.parent end
  end

  local layer
  app.transaction("Add Layer", function()
    if layer_type == "group" then
      layer = sprite:newGroup()
    elseif layer_type == "tilemap" then
      -- sprite:newLayer() cannot create a tilemap layer; the NewLayer command
      -- can. The created layer becomes app.layer.
      app.command.NewLayer { tilemap = true, gridBounds = sprite.gridBounds }
      layer = app.layer
    else
      layer = sprite:newLayer()
    end

    if layer then
      if name then layer.name = name end
      local into = parent_layer or sprite
      if (parent_layer or ref) and layer.parent ~= into then layer.parent = into end
      if ref then
        local at = ref.stackIndex
        if layer.stackIndex < at then at = at - 1 end
        layer.stackIndex = at
      end
    end
  end)

  if not layer then
    return base.error(-32603, "Failed to create layer")
  end

  local reported_type = "normal"
  if layer.isGroup then
    reported_type = "group"
  elseif layer.isTilemap then
    reported_type = "tilemap"
  end

  return base.success({
    name = layer.name,
    type = reported_type,
    is_tilemap = layer.isTilemap or false,
    stack_index = layer.stackIndex,
    parent = (layer.parent and layer.parent ~= sprite) and layer.parent.name or nil,
    note = base.same_name_note(sprite, layer.name),
  })
end

function layer_cmds.delete_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end

  local layer, err3 = base.one_layer(sprite, name)
  if err3 then return err3 end
  if #sprite.layers == 1 and layer.parent == sprite then
    return base.error_invalid_params("'" .. name .. "' is the only layer of the sprite and cannot be deleted")
  end

  app.transaction("Delete Layer", function()
    sprite:deleteLayer(layer)
  end)

  return base.success({ deleted = name })
end

function layer_cmds.rename_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end
  local new_name, err3 = base.require_string(params, "new_name")
  if err3 then return err3 end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end

  app.transaction("Rename Layer", function()
    layer.name = new_name
  end)

  return base.success({ old_name = name, new_name = new_name, note = base.same_name_note(sprite, new_name) })
end

function layer_cmds.set_layer_visibility(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end

  local visible = params.visible
  if type(visible) ~= "boolean" then
    return base.error_invalid_params("Missing required boolean parameter: visible")
  end

  app.transaction("Set Layer Visibility", function()
    layer.isVisible = visible
  end)

  return base.success({ name = name, visible = visible })
end

function layer_cmds.set_layer_opacity(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end
  local opacity, err3 = base.require_number(params, "opacity")
  if err3 then return err3 end
  if not (opacity >= 0 and opacity <= 255) then return base.error_invalid_params("opacity must be from 0 to 255, got " .. base.show(opacity)) end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end
  if layer.isBackground then
    return base.error_invalid_params("'" .. name .. "' is the background layer, which is always opaque")
  end

  app.transaction("Set Layer Opacity", function()
    layer.opacity = math.floor(opacity + 0.5)
  end)

  return base.success({ name = name, opacity = layer.opacity, note = base.same_name_note(sprite, name) })
end

function layer_cmds.set_layer_blend_mode(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end
  local mode_str, err3 = base.require_string(params, "blend_mode")
  if err3 then return err3 end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end

  local modes = {
    normal = BlendMode.NORMAL,
    multiply = BlendMode.MULTIPLY,
    screen = BlendMode.SCREEN,
    overlay = BlendMode.OVERLAY,
    darken = BlendMode.DARKEN,
    lighten = BlendMode.LIGHTEN,
    color_dodge = BlendMode.COLOR_DODGE,
    color_burn = BlendMode.COLOR_BURN,
    hard_light = BlendMode.HARD_LIGHT,
    soft_light = BlendMode.SOFT_LIGHT,
    difference = BlendMode.DIFFERENCE,
    exclusion = BlendMode.EXCLUSION,
    hue = BlendMode.HSL_HUE,
    saturation = BlendMode.HSL_SATURATION,
    color = BlendMode.HSL_COLOR,
    luminosity = BlendMode.HSL_LUMINOSITY,
    -- The names get_layers reports.
    hsl_hue = BlendMode.HSL_HUE,
    hsl_saturation = BlendMode.HSL_SATURATION,
    hsl_color = BlendMode.HSL_COLOR,
    hsl_luminosity = BlendMode.HSL_LUMINOSITY,
    addition = BlendMode.ADDITION,
    subtract = BlendMode.SUBTRACT,
    divide = BlendMode.DIVIDE,
  }

  local mode = modes[mode_str]
  if not mode then
    return base.error_invalid_params("Unknown blend mode: " .. mode_str)
  end

  app.transaction("Set Blend Mode", function()
    layer.blendMode = mode
  end)

  return base.success({ name = name, blend_mode = mode_str })
end

function layer_cmds.reorder_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end
  if layer.isBackground then return base.error_invalid_params("'" .. name .. "' is the background layer, which is always the lowest") end
  local siblings = layer.parent.layers
  local stack_index, err3 = base.int(params, "stack_index", { min = siblings[1].isBackground and 2 or 1, max = #siblings })
  if err3 then return err3 end

  app.transaction("Reorder Layer", function()
    layer.stackIndex = stack_index
  end)

  return base.success({ name = name, stack_index = layer.stackIndex, note = base.same_name_note(sprite, name) })
end

function layer_cmds.duplicate_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end

  local layer = base.find_layer(sprite, name)
  if not layer then return base.error_layer_not_found(name) end

  local before = #base.all_layers(sprite)
  app.layer = layer
  local new_name = base.optional_string(params, "new_name", nil)
  local new_layer
  app.transaction("Duplicate Layer", function()
    app.command.DuplicateLayer()
    new_layer = app.layer
    if #base.all_layers(sprite) <= before or new_layer == layer then new_layer = nil end
    if new_layer and new_name and new_name ~= "" then new_layer.name = new_name end
  end)
  if not new_layer then
    return base.error(-32603, "Aseprite did not duplicate the layer '" .. name .. "'")
  end

  return base.success({
    name = new_layer.name,
    stack_index = new_layer.stackIndex,
    note = base.same_name_note(sprite, new_layer.name),
  })
end

function layer_cmds.merge_layer_down(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, err2 = base.require_string(params, "name")
  if err2 then return err2 end

  local layer, err3 = base.one_layer(sprite, name)
  if err3 then return err3 end
  if layer.isGroup then return base.error_invalid_params("'" .. name .. "' is a group. Merge the layers inside it, or use flatten_sprite") end
  if layer.isTilemap then return base.error_invalid_params("'" .. name .. "' is a tilemap layer and cannot be merged") end
  local below = layer.stackIndex > 1 and layer.parent.layers[layer.stackIndex - 1] or nil
  if not below then return base.error_invalid_params("There is no layer below '" .. name .. "' to merge it with") end
  if below.isGroup or below.isTilemap then
    return base.error_invalid_params(string.format("The layer below '%s' is %s ('%s'), which nothing can be merged into",
      name, below.isGroup and "a group" or "a tilemap layer", below.name))
  end
  local into, before = below.name, #base.all_layers(sprite)
  local note
  if not below.isVisible and layer.isVisible then
    note = "'" .. into .. "' is hidden, so what was on '" .. name .. "' does not show any more. Show it with set_layer_visibility"
  elseif not layer.isVisible and below.isVisible then
    note = "'" .. name .. "' was hidden and shows now, as part of '" .. into .. "'"
  end

  app.layer = layer
  app.command.MergeDownLayer()
  if #base.all_layers(sprite) ~= before - 1 then
    return base.error(-32603, "Aseprite did not merge the layer '" .. name .. "'")
  end

  return base.success({ merged = name, into = into, note = note })
end

----------------------------------------------------------------------
-- Frame Commands
----------------------------------------------------------------------
local frame_cmds = {}

function frame_cmds.get_frames(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local frames = {}
  for i, frame in ipairs(sprite.frames) do
    frames[i] = {
      number = frame.frameNumber,
      duration_ms = base.ms(frame),
    }
  end

  return base.success({
    frames = frames,
    count = #sprite.frames,
    active_frame = app.frame and app.frame.frameNumber or 1,
  })
end

function frame_cmds.add_frame(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local after, err2 = base.frame(sprite, params, "after")
  if err2 then return err2 end
  local copy = base.optional_bool(params, "copy", false)

  local at = after.frameNumber + 1
  app.transaction("Add Frame", function()
    sprite:newFrame(after)
    if not copy then
      for _, layer in ipairs(base.all_layers(sprite)) do
        if not layer.isGroup then
          local cel = layer:cel(at)
          if cel then sprite:deleteCel(cel) end
        end
      end
    end
  end)
  app.frame = sprite.frames[at]

  return base.success({
    frame = at,
    total_frames = #sprite.frames,
  })
end

function frame_cmds.delete_frame(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  if params.frame == nil then return base.error_invalid_params("Missing required number parameter: frame") end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return err2 end

  if #sprite.frames <= 1 then
    return base.error(-32603, "Cannot delete the last frame")
  end

  local n = frame.frameNumber
  local gone = {}
  for _, tag in ipairs(sprite.tags) do
    if tag.fromFrame.frameNumber == n and tag.toFrame.frameNumber == n then gone[#gone + 1] = tag.name end
  end
  app.transaction("Delete Frame", function()
    sprite:deleteFrame(sprite.frames[n])
  end)

  return base.success({
    deleted = n, total_frames = #sprite.frames,
    removed_tags = #gone > 0 and gone or nil,
    note = #gone > 0 and "It was the only frame of the tag '" .. table.concat(gone, "', '") .. "', which is gone too" or nil,
  })
end

function frame_cmds.set_frame_duration(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  if params.frame == nil then return base.error_invalid_params("Missing required number parameter: frame") end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return err2 end
  local ms, err3 = base.duration(params, "duration_ms")
  if err3 then return err3 end

  app.transaction("Set Frame Duration", function()
    frame.duration = ms / 1000.0
  end)

  return base.success({
    frame = frame.frameNumber,
    duration_ms = base.ms(frame),
  })
end

function frame_cmds.set_frame_range_duration(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local from, to, err2 = base.frame_range(sprite, params)
  if err2 then return err2 end
  local ms, err3 = base.duration(params, "duration_ms")
  if err3 then return err3 end

  app.transaction("Set Frame Range Duration", function()
    for i = from, to do
      sprite.frames[i].duration = ms / 1000.0
    end
  end)

  return base.success({
    from_frame = from,
    to_frame = to,
    duration_ms = ms,
    frames_updated = to - from + 1,
  })
end

function frame_cmds.set_active_frame(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  if params.frame == nil then return base.error_invalid_params("Missing required number parameter: frame") end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return err2 end

  app.frame = frame

  return base.success({ active_frame = app.frame.frameNumber })
end

function frame_cmds.duplicate_frame(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local source, err2 = base.frame(sprite, params)
  if err2 then return err2 end

  local n = source.frameNumber
  app.transaction("Duplicate Frame", function()
    sprite:newFrame(source)
  end)
  app.frame = sprite.frames[n + 1]

  return base.success({
    source_frame = n,
    new_frame = n + 1,
    total_frames = #sprite.frames,
  })
end

function frame_cmds.reverse_frames(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  -- The two ends may come in either order.
  local n, err2 = base.ints(params, { { "from_frame", { min = 1, max = #sprite.frames } }, { "to_frame", { min = 1, max = #sprite.frames } } })
  if err2 then return err2 end
  local from, to = math.min(n.from_frame, n.to_frame), math.max(n.from_frame, n.to_frame)
  if to <= from then
    return base.error_invalid_params("Need at least 2 frames in range to reverse")
  end
  local changes = false
  if sprite.colorMode == ColorMode.INDEXED and #sprite.palettes > 1 then
    local first = color_util.palette(sprite, from).frameNumber
    for i = from + 1, to do changes = changes or color_util.palette(sprite, i).frameNumber ~= first end
  end
  if changes then
    return base.error_invalid_params("The palette of this indexed sprite changes in these frames and would not move along, so the colors would change. Nothing was reversed. Change the sprite to RGB first")
  end

  -- The cels themselves change places (through a spare frame at the end), so
  -- their opacity, z-index, user data and links move along. app.range +
  -- ReverseFrames is unreliable headless.
  app.transaction("Reverse Frames", function()
    local last = #sprite.frames
    local spare = last + 1
    local ranges = {}
    for i, t in ipairs(sprite.tags) do ranges[i] = { t, t.fromFrame.frameNumber, t.toFrame.frameNumber } end
    sprite:newEmptyFrame(spare)
    for _, layer in ipairs(base.all_layers(sprite)) do
      if not layer.isGroup then
        for k = 0, (to - from + 1) // 2 - 1 do
          local i, j = from + k, to - k
          local a, b = layer:cel(i), layer:cel(j)
          if layer.isBackground then
            -- Background cels always fill the canvas and cannot be taken away.
            if a and b then
              local ia, ib = a.image:clone(), b.image:clone()
              a.image, b.image = ib, ia
            end
          else
            if a then a.frameNumber = spare end
            if b then b.frameNumber = i end
            a = layer:cel(spare)
            if a then a.frameNumber = j end
          end
        end
      end
    end
    sprite:deleteFrame(sprite.frames[spare])
    for k = 0, (to - from + 1) // 2 - 1 do
      local f, g = sprite.frames[from + k], sprite.frames[to - k]
      f.duration, g.duration = g.duration, f.duration
    end
    for _, r in ipairs(ranges) do
      if r[1].fromFrame.frameNumber ~= r[2] or r[1].toFrame.frameNumber ~= r[3] then base.set_tag_frames(sprite, r[1], r[2], r[3]) end
    end
  end)

  return base.success({
    from_frame = from,
    to_frame = to,
    reversed = to - from + 1,
  })
end

----------------------------------------------------------------------
-- Cel Commands
----------------------------------------------------------------------
local cel_cmds = {}

function cel_cmds.get_cel(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer, frame_num, cel, err2 = base.cel_target(sprite, params)
  if err2 then return err2 end
  if not cel then
    return base.success({
      exists = false,
      layer = layer.name,
      frame = frame_num,
    })
  end

  return base.success({
    exists = true,
    layer = layer.name,
    frame = frame_num,
    x = cel.position.x,
    y = cel.position.y,
    opacity = cel.opacity,
    image_width = cel.image.width,
    image_height = cel.image.height,
  })
end

function cel_cmds.set_cel_position(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer, frame_num, cel, err2 = base.cel_target(sprite, params)
  if err2 then return err2 end
  local n, err3 = base.ints(params, { { "x", coord = true, cel = true }, { "y", coord = true, cel = true } })
  if err3 then return err3 end
  if not cel then
    return base.error(-32001, string.format("No cel at layer '%s' frame %d", layer.name, frame_num))
  end
  if layer.isBackground then
    return base.error_invalid_params("'" .. layer.name .. "' is the background layer, which always fills the canvas and cannot be moved")
  end

  app.transaction("Set Cel Position", function()
    cel.position = Point(n.x, n.y)
  end)
  base.touch(cel)

  return base.success({ layer = layer.name, frame = frame_num, x = cel.position.x, y = cel.position.y })
end

function cel_cmds.set_cel_opacity(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer, frame_num, cel, err2 = base.cel_target(sprite, params)
  if err2 then return err2 end
  local opacity, err3 = base.require_number(params, "opacity")
  if err3 then return err3 end
  if not (opacity >= 0 and opacity <= 255) then return base.error_invalid_params("opacity must be from 0 to 255, got " .. base.show(opacity)) end
  if not cel then
    return base.error(-32001, string.format("No cel at layer '%s' frame %d", layer.name, frame_num))
  end
  if layer.isBackground then
    return base.error_invalid_params("'" .. layer.name .. "' is the background layer, which is always opaque")
  end

  app.transaction("Set Cel Opacity", function()
    cel.opacity = math.floor(opacity + 0.5)
  end)
  base.touch(cel)

  return base.success({ layer = layer.name, frame = frame_num, opacity = cel.opacity })
end

function cel_cmds.clear_cel(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer, frame_num, cel, err2 = base.cel_target(sprite, params)
  if err2 then return err2 end
  if cel then
    app.transaction("Clear Cel", function()
      sprite:deleteCel(cel)
    end)
  end

  return base.success({
    layer = layer.name, frame = frame_num, cleared = cel ~= nil,
    note = not cel and "There was nothing on this layer and frame" or nil,
  })
end

function cel_cmds.link_cels(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, err2 = base.require_string(params, "layer")
  if err2 then return err2 end
  local layer = base.find_layer(sprite, layer_name)
  if not layer then return base.error_layer_not_found(layer_name) end
  if layer.isGroup then return base.error_invalid_params("'" .. layer_name .. "' is a group, which has no cels of its own. Name a layer inside it") end
  local from_frame, to_frame, err3 = base.frame_range(sprite, params, 2)
  if err3 then return err3 end
  local src = layer:cel(from_frame)
  if not src then
    return base.error(-32001, string.format("No cel at layer '%s' frame %d, so there is nothing to share with the other frames", layer_name, from_frame))
  end

  local replaced = {}
  for i = from_frame + 1, to_frame do
    local c = layer:cel(i)
    if c and (c.position ~= src.position or not c.image:isEqual(src.image)) then replaced[#replaced + 1] = i end
  end

  -- Build the range from a pre-built plain table (index-assigning into
  -- app.range.frames raises a __setters error), then verify the range actually
  -- took before issuing the command — headless it often does not.
  local sel = {}
  for i = from_frame, to_frame do
    sel[#sel + 1] = sprite.frames[i]
  end
  local old_layer, old_frame = app.layer, app.frame
  app.layer = layer
  app.frame = sprite.frames[from_frame]

  -- The command works on what is selected in the timeline, and a hidden timeline
  -- has no selection: show it for that moment.
  local hidden = false
  pcall(function() hidden = app.isUIAvailable and app.preferences.general.visible_timeline == false end)
  if hidden then pcall(function() app.command.Timeline { open = true } end) end
  pcall(function()
    app.range.layers = { layer }
    app.range.frames = sel
    if not app.range.isEmpty and #app.range.frames >= 2 then
      app.command.LinkCels()
    end
  end)
  if hidden then pcall(function() app.command.Timeline { close = true } end) end
  -- Linked cels share one image; look whether they really do.
  local function all_linked()
    local first = layer:cel(from_frame)
    for i = from_frame + 1, to_frame do
      local c = layer:cel(i)
      if not first or not c or c.image.id ~= first.image.id then return false end
    end
    return true
  end
  local linked = all_linked()

  -- Fallback: if the range didn't take, copy the source frame's content across
  -- the range so the frames are visually identical (content copy, not an engine
  -- link).
  if not linked then
    app.transaction("Link Cels (content copy)", function()
      for i = from_frame + 1, to_frame do
        local cel = sprite:newCel(layer, i, src.image, src.position)
        cel.opacity = src.opacity
      end
    end)
  end
  pcall(function() app.layer = old_layer; app.frame = old_frame end)

  return base.success({
    layer = layer_name,
    from_frame = from_frame,
    to_frame = to_frame,
    linked = linked,
    method = linked and "linked" or "content_copied",
    replaced_frames = #replaced > 0 and replaced or nil,
    note = not linked and "The frames show the same picture now, but each has its own copy: a later change to one does not show in the others"
      or #replaced > 0 and "Frames " .. table.concat(replaced, ", ") .. " had a picture of their own here, which is gone (undo brings it back)" or nil,
  })
end

----------------------------------------------------------------------
-- Drawing Commands
----------------------------------------------------------------------
local drawing_cmds = {}

function base.error_outside(sprite, x, y)
  return base.error_invalid_params(string.format("%d,%d is outside the canvas (%dx%d, the first pixel is 0,0)", x, y, sprite.width, sprite.height))
end

-- Layer and frame for tools that only read pixels (tilemap layers are fine).
function base.read_target(sprite, params)
  local layer, err = base.get_target_layer(sprite, params)
  if err then return nil, nil, err end
  if not layer or layer.isGroup then return nil, nil, base.check_pixel_layer(layer) end
  local frame, err2 = base.frame(sprite, params)
  if err2 then return nil, nil, err2 end
  return layer, frame, nil
end

-- The picture in the bytes of a PNG file, as RGB. Returns image, err.
function base.rgb_from_png(bytes)
  if bytes:sub(1, 4) ~= "\137PNG" then
    return nil, base.error_invalid_params("The data is not a PNG picture (base64)")
  end
  local tmp = app.fs.joinPath(app.fs.tempPath, "mcp_tmp.png")
  local f = io.open(tmp, "wb")
  if not f then return nil, base.error(-32603, "Failed to write temp file") end
  f:write(bytes)
  f:close()
  local img = base.load_rgb(tmp)
  os.remove(tmp)
  if not img then return nil, base.error(-32603, "Failed to load image data: Aseprite cannot read this PNG") end
  return img, nil
end

function base.draw_shape(params, shape, label)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, e1 = base.ints(params, {
    { "x", coord = true }, { "y", coord = true }, { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } },
    { "brush_size", { min = 1, max = 64, default = 1 } },
  })
  if e1 then return e1 end
  local color, e2 = base.color(params, "color")
  if e2 then return e2 end
  local filled = base.optional_bool(params, "filled", true)
  local layer, e3 = base.get_target_layer(sprite, params)
  if e3 then return e3 end
  local frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end

  local half = n.brush_size // 2
  local extra, e5 = base.use_tool(sprite, layer, frame, label, Rectangle(n.x - half, n.y - half, n.width + 2 * half, n.height + 2 * half), color, {
    tool = (filled and "filled_" or "") .. shape,
    brush = Brush(n.brush_size),
    points = { Point(n.x, n.y), Point(n.x + n.width - 1, n.y + n.height - 1) },
  })
  if e5 then return e5 end

  return base.success(base.merge({ x = n.x, y = n.y, width = n.width, height = n.height, filled = filled }, extra))
end

function drawing_cmds.put_pixel(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, err2 = base.ints(params, { { "x", coord = true }, { "y", coord = true } })
  if err2 then return err2 end
  local color, err3 = base.color(params, "color")
  if err3 then return err3 end
  local layer, frame, err4 = base.pixel_target(sprite, params)
  if err4 then return err4 end
  if not geometry.in_bounds(n.x, n.y, sprite) then return base.error_outside(sprite, n.x, n.y) end

  local pv = color_util.to_pixel(sprite, color, layer)
  base.edit_cel(sprite, layer, frame.frameNumber, Rectangle(n.x, n.y, 1, 1), "Put Pixel", function(img, ox, oy)
    img:putPixel(n.x - ox, n.y - oy, pv)
  end)

  return base.success({ x = n.x, y = n.y, color = params.color, drawn_color = color_util.drawn_as(sprite, color, layer) })
end

function drawing_cmds.put_pixels(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local pixels = params.pixels
  if not base.is_array(pixels) then
    return base.error_invalid_params("Missing required parameter: pixels (array)")
  end

  local pixel_count = #pixels
  if pixel_count == 0 then
    return base.success({ pixels_set = 0 })
  end

  local layer, frame, err2 = base.pixel_target(sprite, params)
  if err2 then return err2 end

  -- Everything is checked before anything is drawn.
  local list, outside, adjusted, known = {}, 0, 0, {}
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for i = 1, pixel_count do
    local p = pixels[i]
    local n, e = base.ints(p, { { "x", coord = true }, { "y", coord = true } })
    if e then return base.error_invalid_params(string.format("pixel %d: %s", i, e.error.message)) end
    local k = known[p.color]
    if not k then
      local c, e2 = base.color(p, "color")
      if e2 then return base.error_invalid_params(string.format("pixel %d: %s", i, e2.error.message)) end
      k = { color_util.to_pixel(sprite, c, layer), color_util.drawn_as(sprite, c, layer) ~= nil }
      known[p.color] = k
    end
    if geometry.in_bounds(n.x, n.y, sprite) then
      list[#list + 1] = { n.x, n.y, k[1] }
      if k[2] then adjusted = adjusted + 1 end
      if n.x < minx then minx = n.x end
      if n.y < miny then miny = n.y end
      if n.x > maxx then maxx = n.x end
      if n.y > maxy then maxy = n.y end
    else
      outside = outside + 1
    end
  end
  if #list == 0 then
    return base.error_invalid_params(string.format("All %d pixels are outside the canvas (%dx%d)", pixel_count, sprite.width, sprite.height))
  end

  base.edit_cel(sprite, layer, frame.frameNumber, Rectangle(minx, miny, maxx - minx + 1, maxy - miny + 1), "Put Pixels", function(img, ox, oy)
    for _, p in ipairs(list) do img:putPixel(p[1] - ox, p[2] - oy, p[3]) end
  end)

  return base.success({
    pixels_set = #list,
    pixels_outside_canvas = outside > 0 and outside or nil,
    pixels_with_nearest_color = adjusted > 0 and adjusted or nil,
  })
end

function drawing_cmds.get_pixel(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, err2 = base.ints(params, { { "x", coord = true }, { "y", coord = true } })
  if err2 then return err2 end
  local layer, frame, err3 = base.read_target(sprite, params)
  if err3 then return err3 end
  if not geometry.in_bounds(n.x, n.y, sprite) then return base.error_outside(sprite, n.x, n.y) end

  local img, pos = base.cel_pixels(sprite, layer, layer:cel(frame.frameNumber), Rectangle(n.x, n.y, 1, 1))
  local color = Color { r = 0, g = 0, b = 0, a = 0 }
  if img then
    local lx, ly = n.x - pos.x, n.y - pos.y
    if lx >= 0 and ly >= 0 and lx < img.width and ly < img.height then
      color = color_util.of_pixel(sprite, img:getPixel(lx, ly), layer)
    end
  end

  return base.success({
    x = n.x, y = n.y,
    color = color_util.to_hex(color, true),
    r = color.red, g = color.green, b = color.blue, a = color.alpha, alpha = color.alpha,
  })
end

function drawing_cmds.get_image_data(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local format = base.optional_string(params, "format", "base64_png")
  local layer, frame, err2 = base.read_target(sprite, params)
  if err2 then return err2 end

  local img, pos = base.cel_pixels(sprite, layer, layer:cel(frame.frameNumber))
  local empty = img == nil
  if empty then img, pos = base.new_image(sprite, sprite.width, sprite.height), Point(0, 0) end

  local answer = {
    width = img.width,
    height = img.height,
    offset_x = pos.x,
    offset_y = pos.y,
    note = empty and "There is no cel on this layer and frame" or nil,
  }
  if format == "hex_array" then
    if img.width * img.height > 4000000 then
      return base.error_invalid_params(string.format("%dx%d pixels are too many for a list of colors. Use format base64_png", img.width, img.height))
    end
    local pixels, known = {}, {}
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        local pv = img:getPixel(x, y)
        local h = known[pv]
        if not h then
          h = color_util.to_hex8(color_util.of_pixel(sprite, pv, layer))
          known[pv] = h
        end
        pixels[#pixels + 1] = h
      end
    end
    answer.pixels = pixels
  else
    local data, err3 = base.png_bytes(base.to_rgb(sprite, img, layer))
    if err3 then return err3 end
    answer.image = _G.MCP_BASE64.encode(data)
  end
  return base.success(answer)
end

function drawing_cmds.set_image_data(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local format = base.optional_string(params, "format", "base64_png")
  local layer, frame, err2 = base.pixel_target(sprite, params)
  if err2 then return err2 end
  local at, err3 = base.ints(params, {
    { "offset_x", coord = true, cel = true, default = 0 }, { "offset_y", coord = true, cel = true, default = 0 },
  })
  if err3 then return err3 end

  local img
  if format == "hex_array" then
    -- Mirror get_image_data(hex_array): a flat row-major array of hex strings
    -- plus width/height.
    local pixels = params.pixels
    if not base.is_array(pixels) then
      return base.error_invalid_params("hex_array format requires 'pixels' (array of hex strings)")
    end
    local n, err4 = base.ints(params, { { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } } })
    if err4 then return err4 end
    if #pixels ~= n.width * n.height then
      return base.error_invalid_params(string.format(
        "pixels array has %d entries but width*height = %d", #pixels, n.width * n.height))
    end
    img = base.new_image(sprite, n.width, n.height)
    local known = {}
    for i = 1, #pixels do
      local hex = pixels[i]
      local pv = known[hex]
      if not pv then
        local c = color_util.parse(hex)
        if not c then return base.error_invalid_params(string.format("pixel %d: %s is not a color. Use #RRGGBB or #RRGGBBAA", i, base.show(hex))) end
        pv = color_util.to_pixel(sprite, c, layer)
        known[hex] = pv
      end
      img:putPixel((i - 1) % n.width, (i - 1) // n.width, pv)
    end
  elseif format == "base64_png" then
    local data, err4 = base.require_string(params, "data")
    if err4 then return err4 end
    local rgb, err5 = base.rgb_from_png(_G.MCP_BASE64.decode(data))
    if err5 then return err5 end
    img = base.from_rgb(sprite, rgb, layer)
  else
    return base.error_invalid_params("Unknown format: " .. tostring(format) .. ". Use base64_png or hex_array.")
  end

  app.transaction("Set Image Data", function()
    local cel = layer:cel(frame.frameNumber)
    local linked = cel and #base.linked_cels(cel) > 1
    if linked then
      -- Only this frame was asked for: it gets a picture of its own.
      local opacity, z, color, data = cel.opacity, cel.zIndex, cel.color, cel.data
      local own = {}
      pcall(function() for k, v in pairs(cel.properties) do own[k] = v end end) -- older versions have none
      cel = sprite:newCel(layer, frame, img, Point(at.offset_x, at.offset_y))
      if not layer.isBackground then cel.opacity = opacity end
      if z and z ~= 0 then cel.zIndex = z end
      if color.alpha > 0 then cel.color = color end
      if data ~= "" then cel.data = data end
      if next(own) ~= nil then cel.properties = own end
    elseif cel and not layer.isBackground then
      cel.image = img
      cel.position = Point(at.offset_x, at.offset_y)
    else
      sprite:newCel(layer, frame, img, Point(at.offset_x, at.offset_y))
    end
  end)

  base.look(sprite, layer)

  return base.success({ width = img.width, height = img.height, offset_x = at.offset_x, offset_y = at.offset_y })
end

function drawing_cmds.draw_line(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, e1 = base.ints(params, {
    { "x1", coord = true }, { "y1", coord = true }, { "x2", coord = true }, { "y2", coord = true }, { "brush_size", { min = 1, max = 64, default = 1 } },
  })
  if e1 then return e1 end
  local color, e2 = base.color(params, "color")
  if e2 then return e2 end
  local layer, e3 = base.get_target_layer(sprite, params)
  if e3 then return e3 end
  local frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end

  local pad = n.brush_size // 2
  local x, y = math.min(n.x1, n.x2), math.min(n.y1, n.y2)
  local area = Rectangle(x - pad, y - pad, math.abs(n.x2 - n.x1) + 1 + 2 * pad, math.abs(n.y2 - n.y1) + 1 + 2 * pad)
  local extra, e5 = base.use_tool(sprite, layer, frame, "Draw Line", area, color, {
    tool = "line",
    brush = Brush(n.brush_size),
    points = { Point(n.x1, n.y1), Point(n.x2, n.y2) },
  })
  if e5 then return e5 end

  return base.success(base.merge({ x1 = n.x1, y1 = n.y1, x2 = n.x2, y2 = n.y2 }, extra))
end

function drawing_cmds.draw_rect(params)
  return base.draw_shape(params, "rectangle", "Draw Rectangle")
end

function drawing_cmds.draw_ellipse(params)
  return base.draw_shape(params, "ellipse", "Draw Ellipse")
end

function drawing_cmds.flood_fill(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, e1 = base.ints(params, { { "x", coord = true }, { "y", coord = true }, { "tolerance", { min = 0, max = 255, default = 0 } } })
  if e1 then return e1 end
  local color, e2 = base.color(params, "color")
  if e2 then return e2 end
  local contiguous = base.optional_bool(params, "contiguous", true)
  local layer, e3 = base.get_target_layer(sprite, params)
  if e3 then return e3 end
  local frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end
  if not geometry.in_bounds(n.x, n.y, sprite) then return base.error_outside(sprite, n.x, n.y) end

  local extra, e5 = base.use_tool(sprite, layer, frame, "Flood Fill", Rectangle(n.x, n.y, 1, 1), color, {
    tool = "paint_bucket",
    points = { Point(n.x, n.y) },
    tolerance = n.tolerance,
    contiguous = contiguous,
  })
  if e5 then return e5 end

  return base.success(base.merge({ x = n.x, y = n.y, color = params.color }, extra))
end

function drawing_cmds.draw_brush_stroke(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local points_data = params.points
  if not base.is_array(points_data) or #points_data < 1 then
    return base.error_invalid_params("Missing required parameter: points (array of {x,y})")
  end

  local color, e1 = base.color(params, "color")
  if e1 then return e1 end
  local brush_size, e2 = base.int(params, "brush_size", { min = 1, max = 64, default = 1 })
  if e2 then return e2 end
  local brush_type = base.optional_string(params, "brush_type", "circle")
  local layer, e3 = base.get_target_layer(sprite, params)
  if e3 then return e3 end
  local frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end

  local points = {}
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for i = 1, #points_data do
    local p, e = base.ints(points_data[i], { { "x", coord = true }, { "y", coord = true } })
    if e then return base.error_invalid_params(string.format("point %d: %s", i, e.error.message)) end
    points[i] = Point(p.x, p.y)
    minx, miny, maxx, maxy = math.min(minx, p.x), math.min(miny, p.y), math.max(maxx, p.x), math.max(maxy, p.y)
  end

  local types = { square = BrushType.SQUARE, line = BrushType.LINE, circle = BrushType.CIRCLE }
  local pad = brush_size // 2
  local area = Rectangle(minx - pad, miny - pad, maxx - minx + 1 + 2 * pad, maxy - miny + 1 + 2 * pad)
  local extra, e5 = base.use_tool(sprite, layer, frame, "Draw Brush Stroke", area, color, {
    tool = "pencil",
    brush = Brush { type = types[brush_type] or BrushType.CIRCLE, size = brush_size },
    points = points,
  })
  if e5 then return e5 end

  return base.success(base.merge({ points = #points, brush_size = brush_size }, extra))
end

function drawing_cmds.clear_image(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local color, e1 = base.color(params, "color", true)
  if e1 then return e1 end
  local layer, frame, e2 = base.pixel_target(sprite, params)
  if e2 then return e2 end
  -- The background layer has no transparent pixels; Aseprite clears it with the
  -- background color.
  if not color and layer.isBackground then color = app.bgColor end

  local sel = sprite.selection
  local use_sel = not sel.isEmpty
  local pv = color and color_util.to_pixel(sprite, color, layer) or color_util.to_pixel(sprite, Color { r = 0, g = 0, b = 0, a = 0 }, layer)
  local area = color and (use_sel and sel.bounds or Rectangle(0, 0, sprite.width, sprite.height)) or nil

  base.edit_cel(sprite, layer, frame.frameNumber, area, "Clear Image", function(img, ox, oy)
    if not use_sel then img:clear(pv) return end
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        if sel:contains(x + ox, y + oy) then img:putPixel(x, y, pv) end
      end
    end
  end)

  return base.success({
    cleared = true,
    only_selection = use_sel or nil,
    drawn_color = params.color and color_util.drawn_as(sprite, color, layer) or nil,
  })
end

function drawing_cmds.replace_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local from_color, e1 = base.color(params, "from_color")
  if e1 then return e1 end
  local to_color, e2 = base.color(params, "to_color")
  if e2 then return e2 end
  local tolerance, e3 = base.int(params, "tolerance", { min = 0, max = 255, default = 0 })
  if e3 then return e3 end
  local scope = base.optional_string(params, "scope", "cel")

  local cels, skipped = {}, 0
  if scope == "sprite" then
    for _, layer in ipairs(base.all_layers(sprite)) do
      if layer.isTilemap then skipped = skipped + 1
      elseif not layer.isGroup then
        for _, cel in ipairs(base.unique_cels(layer)) do cels[#cels + 1] = cel end
      end
    end
  else
    local e4 = base.check_pixel_layer(app.layer)
    if e4 then return e4 end
    if scope == "layer" then cels = base.unique_cels(app.layer)
    elseif app.cel then cels = { app.cel } end
  end

  if sprite.colorMode == ColorMode.GRAYSCALE then
    from_color = color_util.of_pixel(sprite, color_util.to_pixel(sprite, from_color))
  end
  local function matches(c)
    if tolerance == 0 then
      return c.red == from_color.red and c.green == from_color.green and c.blue == from_color.blue and c.alpha == from_color.alpha
        or (c.alpha == 0 and from_color.alpha == 0)
    end
    if (c.alpha == 0) ~= (from_color.alpha == 0) then return false end
    return c.alpha == 0 or (math.abs(c.red - from_color.red) <= tolerance and math.abs(c.green - from_color.green) <= tolerance
      and math.abs(c.blue - from_color.blue) <= tolerance)
  end

  local replaced, drawn, drawn_list = 0, {}, {}
  local locked, seen_locked = {}, {}
  -- Honour an active selection: only replace pixels inside it.
  local sel = sprite.selection
  local use_sel = not sel.isEmpty

  if sprite.colorMode == ColorMode.INDEXED and #sprite.palettes > 1 then
    -- Linked cels are one picture, but each frame shows it with its palette.
    for _, first in ipairs(cels) do
      local layer, pos, used, at = first.layer, first.position, {}, nil
      for _, cel in ipairs(base.linked_cels(first)) do
        if cel.frameNumber ~= first.frameNumber then
          if not at then
            at = color_util.to_pixel(sprite, to_color, layer, first.frameNumber)
            for px in first.image:pixels() do
              local v = px()
              if used[v] == nil and (not use_sel or sel:contains(px.x + pos.x, px.y + pos.y)) then
                used[v] = matches(color_util.of_pixel(sprite, v, layer, first.frameNumber))
              end
            end
          end
          if scope == "cel" then
            local here = false
            for _, hit in pairs(used) do here = here or hit end
            if not here then break end -- nothing will be drawn
          end
          local same_target, any = color_util.to_pixel(sprite, to_color, layer, cel.frameNumber) == at, false
          for v, hit in pairs(used) do
            any = any or hit
            if matches(color_util.of_pixel(sprite, v, layer, cel.frameNumber)) ~= hit then any, same_target = true, false break end
          end
          if any and not same_target then
            return base.error_invalid_params(string.format(
              "Nothing was replaced: frames %d and %d of '%s' are linked to one picture but have different palettes, so the color is not the same pixels in both. Unlink the cels in Aseprite first",
              first.frameNumber, cel.frameNumber, layer.name))
          end
        end
      end
    end
  end

  app.transaction("Replace Color", function()
    for _, cel in ipairs(cels) do
      local layer = cel.layer
      local to_pv = color_util.to_pixel(sprite, to_color, layer, cel.frameNumber)
      local known = {}
      base.edit_cel(sprite, layer, cel.frameNumber, nil, "Replace Color", function(img, ox, oy)
        local here = 0
        for y = 0, img.height - 1 do
          for x = 0, img.width - 1 do
            local pv = img:getPixel(x, y)
            local hit = known[pv]
            if hit == nil then
              hit = matches(color_util.of_pixel(sprite, pv, layer, cel.frameNumber))
              known[pv] = hit
            end
            if hit and (not use_sel or sel:contains(x + ox, y + oy)) then
              img:putPixel(x, y, to_pv)
              here = here + 1
            end
          end
        end
        replaced = replaced + here
        if here > 0 then
          if not layer.isEditable and not seen_locked[layer.id] then
            seen_locked[layer.id] = true
            locked[#locked + 1] = "'" .. layer.name .. "'"
          end
          -- Frames with their own palette can end up with different colors.
          local got = color_util.drawn_as(sprite, to_color, layer, cel.frameNumber)
          if got and not drawn[got] then
            drawn[got] = true
            drawn_list[#drawn_list + 1] = got
          end
        end
        return here > 0
      end)
    end
  end)
  if scope ~= "cel" then
    base.touched = nil
    base.unseen = #locked > 0 and table.concat(locked, ", ") .. " is locked in Aseprite, and was changed anyway. Undo if it should stay as it was" or nil
  end

  return base.success({
    from_color = params.from_color,
    to_color = params.to_color,
    pixels_replaced = replaced,
    scope = scope,
    drawn_color = #drawn_list > 0 and table.concat(drawn_list, ", ") or nil,
    only_selection = use_sel or nil,
    tilemap_layers_skipped = skipped > 0 and skipped or nil,
  })
end

function drawing_cmds.outline(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local color, e1 = base.color(params, "color")
  if e1 then return e1 end
  local outside = base.optional_bool(params, "outside", true)
  local layer, frame, e2 = base.pixel_target(sprite, params)
  if e2 then return e2 end

  local cel = layer:cel(frame.frameNumber)
  if not cel then
    return base.error(-32001, "No cel content to outline")
  end

  local src, sx, sy = cel.image:clone(), cel.position.x, cel.position.y
  local w, h = src.width, src.height
  local known = {}
  local function solid(x, y)
    x, y = x - sx, y - sy
    if x < 0 or y < 0 or x >= w or y >= h then return false end
    local pv = src:getPixel(x, y)
    local s = known[pv]
    if s == nil then s = color_util.of_pixel(sprite, pv, layer).alpha > 0; known[pv] = s end
    return s
  end
  local outline_pv = color_util.to_pixel(sprite, color, layer)
  local drawn, any = 0, false

  -- One pixel more on every side: the cel may be only as large as its content.
  local area = outside and Rectangle(sx - 1, sy - 1, w + 2, h + 2) or nil
  base.edit_cel(sprite, layer, frame.frameNumber, area, "Outline", function(img, ox, oy)
    for y = oy, oy + img.height - 1 do
      for x = ox, ox + img.width - 1 do
        local here = solid(x, y)
        any = any or here
        local hit
        if outside then hit = not here and (solid(x - 1, y) or solid(x + 1, y) or solid(x, y - 1) or solid(x, y + 1))
        else hit = here and not (solid(x - 1, y) and solid(x + 1, y) and solid(x, y - 1) and solid(x, y + 1)) end
        if hit then img:putPixel(x - ox, y - oy, outline_pv); drawn = drawn + 1 end
      end
    end
    return drawn > 0
  end)
  if not any then return base.error(-32001, "No cel content to outline: every pixel is transparent") end

  return base.success({
    color = params.color, outside = outside, pixels_drawn = drawn,
    drawn_color = color_util.drawn_as(sprite, color, layer),
    note = drawn == 0 and "Nothing was drawn: the content reaches the edge of the canvas on every side" or nil,
  })
end

----------------------------------------------------------------------
-- Selection Commands
----------------------------------------------------------------------
local selection_cmds = {}

-- Apply a new Selection to the sprite honouring the requested combine mode.
-- Aseprite's SelectionMode enum is not applied by :select(); combine explicitly.
local function apply_selection(sprite, new_sel, mode)
  if mode == "add" or mode == "subtract" or mode == "intersect" then
    local result = Selection()
    result:add(sprite.selection)
    if mode == "add" then
      result:add(new_sel)
    elseif mode == "subtract" then
      result:subtract(new_sel)
    else
      result:intersect(new_sel)
    end
    sprite.selection = result
  else
    sprite.selection = new_sel
  end
end

function base.select_area(sprite, params)
  local n, err = base.ints(params, { { "x", coord = true }, { "y", coord = true }, { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } } })
  if err then return nil, err end
  if n.x >= sprite.width or n.y >= sprite.height or n.x + n.width <= 0 or n.y + n.height <= 0 then
    return nil, base.error_invalid_params(string.format("This area is completely outside the canvas (%dx%d)", sprite.width, sprite.height))
  end
  return Rectangle(n.x, n.y, n.width, n.height), nil
end

-- always_bounds: select_rect and select_ellipse have always sent bounds, also
-- for an empty result.
function base.selection_answer(sprite, always_bounds)
  local sel = sprite.selection
  local b = sel.bounds
  if sel.isEmpty then b = Rectangle(0, 0, 0, 0) end
  return base.success({
    is_empty = sel.isEmpty,
    bounds = (always_bounds or not sel.isEmpty) and { x = b.x, y = b.y, width = b.width, height = b.height } or nil,
  })
end

function selection_cmds.select_rect(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local area, e1 = base.select_area(sprite, params)
  if e1 then return e1 end
  apply_selection(sprite, Selection(geometry.clamp_rect(area, sprite)), base.optional_string(params, "mode", "replace"))
  return base.selection_answer(sprite, true)
end

function selection_cmds.select_ellipse(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local area, e1 = base.select_area(sprite, params)
  if e1 then return e1 end
  local x, y, w, h = area.x, area.y, area.width, area.height

  -- Aseprite has no `SelectEllipse` command; build the selection from per-row
  -- spans of the ellipse inscribed in the given bounds.
  local ell = Selection()
  local rx, ry = w / 2.0, h / 2.0
  local cx, cy = x + rx, y + ry
  for row = math.max(0, -y), math.min(h, sprite.height - y) - 1 do
    local py = (y + row + 0.5) - cy
    local t = 1.0 - (py * py) / (ry * ry)
    if t > 0 then
      local dx = rx * math.sqrt(t)
      local x0 = math.max(0, math.ceil(cx - dx - 0.5))
      local x1 = math.min(sprite.width - 1, math.floor(cx + dx - 0.5))
      if x1 >= x0 then
        ell:add(Selection(Rectangle(x0, y + row, x1 - x0 + 1, 1)))
      end
    end
  end
  apply_selection(sprite, ell, base.optional_string(params, "mode", "replace"))
  return base.selection_answer(sprite, true)
end

function selection_cmds.select_all(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  sprite.selection:selectAll()

  return base.success({
    bounds = { x = 0, y = 0, width = sprite.width, height = sprite.height },
  })
end

function selection_cmds.deselect(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  sprite.selection:deselect()

  return base.success({ deselected = true })
end

function selection_cmds.select_by_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local color, e1 = base.color(params, "color")
  if e1 then return e1 end
  local tolerance, e2 = base.int(params, "tolerance", { min = 0, max = 255, default = 0 })
  if e2 then return e2 end
  local mode = base.optional_string(params, "mode", "replace")

  -- MaskByColor replaces the selection; capture the prior one so we can honour
  -- add/subtract/intersect modes.
  local prior = Selection()
  prior:add(sprite.selection)

  local layer = app.layer
  local e3 = base.check_pixel_layer(layer)
  if e3 then return e3 end
  local none = not app.cel or (tolerance == 0 and sprite.colorMode ~= ColorMode.INDEXED and color_util.drawn_as(sprite, color, layer) ~= nil)
  -- In an indexed sprite the command takes the nearest palette entry, however
  -- far away that is, so the pixels are compared here.
  local by_hand = not none and sprite.colorMode == ColorMode.INDEXED

  app.transaction("Select by Color", function()
    sprite.selection:deselect()
    if by_hand then
      local img, pos, found, known = app.cel.image, app.cel.position, Selection(), {}
      local function near(v)
        if known[v] == nil then
          local c = color_util.of_pixel(sprite, v, layer)
          known[v] = color.alpha == 0 and c.alpha == 0 or color.alpha > 0 and c.alpha > 0 and math.abs(c.red - color.red) <= tolerance and math.abs(c.green - color.green) <= tolerance
            and math.abs(c.blue - color.blue) <= tolerance and math.abs(c.alpha - color.alpha) <= tolerance
        end
        return known[v]
      end
      for y = math.max(0, -pos.y), math.min(img.height, sprite.height - pos.y) - 1 do
        local from
        local x1, x2 = math.max(0, -pos.x), math.min(img.width, sprite.width - pos.x)
        for x = x1, x2 do
          local hit = x < x2 and near(img:getPixel(x, y))
          if hit and not from then from = x
          elseif not hit and from then
            found:add(Rectangle(from + pos.x, y + pos.y, x - from, 1))
            from = nil
          end
        end
      end
      sprite.selection = found
    elseif not none then
      -- The color goes in as a parameter: without a UI the command would not
      -- look at app.fgColor, and the user's foreground color stays as it is.
      app.command.MaskByColor { ui = false, color = base.tool_color(sprite, color, layer), tolerance = tolerance }
    end
    if mode == "add" or mode == "subtract" or mode == "intersect" then
      local produced = Selection()
      produced:add(sprite.selection)
      sprite.selection = prior
      apply_selection(sprite, produced, mode)
    end
  end)

  return base.selection_answer(sprite)
end

function selection_cmds.get_selection(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  return base.selection_answer(sprite)
end

function selection_cmds.invert_selection(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  app.command.InvertMask()
  return base.selection_answer(sprite)
end

----------------------------------------------------------------------
-- Palette Commands
----------------------------------------------------------------------
local palette_cmds = {}

function palette_cmds.get_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local palette = sprite.palettes[1]
  local max_colors, e1 = base.int(params, "max_colors", { min = 1, default = #palette })
  if e1 then return e1 end
  local count = math.min(max_colors, #palette)

  local colors = {}
  for i = 0, count - 1 do
    local c = palette:getColor(i)
    colors[i + 1] = {
      index = i,
      color = color_util.to_hex(c, true),
      r = c.red, g = c.green, b = c.blue, a = c.alpha,
    }
  end

  return base.success({ colors = colors, size = #palette })
end

function palette_cmds.set_palette_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local palette = sprite.palettes[1]
  local index, e1 = base.int(params, "index", { min = 0, max = #palette - 1 })
  if e1 then return e1 end
  local color, e2 = base.color(params, "color")
  if e2 then return e2 end

  app.transaction("Set Palette Color", function()
    palette:setColor(index, color)
  end)

  return base.success({ index = index, color = params.color })
end

function palette_cmds.set_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local colors = params.colors
  if not base.is_array(colors) or #colors < 1 then
    return base.error_invalid_params("Missing required parameter: colors (array of hex strings)")
  end
  if #colors > 256 then
    return base.error_invalid_params(string.format("A palette holds at most 256 colors, got %d", #colors))
  end
  local list = {}
  for i = 1, #colors do
    list[i] = color_util.parse(colors[i])
    if not list[i] then
      return base.error_invalid_params(string.format("colors, entry %d: %s is not a color. Use #RRGGBB or #RRGGBBAA. The palette was not changed", i, base.show(colors[i])))
    end
  end
  base.set_palette(sprite, list)

  return base.success({ size = #sprite.palettes[1], note = base.index_note(sprite) })
end

function palette_cmds.add_palette_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local color, e1 = base.color(params, "color")
  if e1 then return e1 end

  local palette = sprite.palettes[1]
  local new_index = #palette
  if new_index >= 256 then
    return base.error_invalid_params("The palette is full: it has 256 colors already")
  end

  app.transaction("Add Palette Color", function()
    palette:resize(new_index + 1)
    palette:setColor(new_index, color)
  end)

  return base.success({ index = new_index, color = params.color, size = #palette })
end

function palette_cmds.resize_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local size, e1 = base.int(params, "size", { min = 1, max = 256 })
  if e1 then return e1 end
  local before = #sprite.palettes[1]

  app.transaction("Resize Palette", function()
    sprite.palettes[1]:resize(size)
  end)

  return base.success({
    size = #sprite.palettes[1],
    note = size < before and sprite.colorMode == ColorMode.INDEXED
      and string.format("This sprite is indexed: pixels that used the removed colors (index %d and up) have no color now", size) or nil,
  })
end

function palette_cmds.load_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  if not app.fs.isFile(path) then return base.error(-32001, "File not found: " .. path) end

  local ok, palette = pcall(function() return Palette { fromFile = path } end)
  if not ok or not palette or #palette < 1 then
    return base.error(-32603, "Failed to load palette from: " .. path)
  end

  app.transaction("Load Palette", function()
    sprite:setPalette(palette)
  end)

  return base.success({ size = #sprite.palettes[1], path = path, note = base.index_note(sprite) })
end

function palette_cmds.save_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local ext = (app.fs.fileExtension(path) or ""):lower()
  local palette_types = { act = true, col = true, gpl = true, hex = true, pal = true }
  if not palette_types[ext] and not base.SAVE_TYPES[ext] then
    return base.error_invalid_params("Nothing was saved: a palette file is .gpl, .pal, .act, .col, .hex, .aseprite or .png, not " .. path)
  end
  local check_after, e2 = base.watch_file(path)
  if e2 then return e2 end

  local ok, msg = pcall(base.without_format_alert, function() sprite.palettes[1]:saveAs(path) end)
  if not ok then return base.error(-32603, "Nothing was saved: " .. tostring(msg)) end
  local e3 = base.check_saved(path) or check_after()
  if e3 then return e3 end

  return base.success({ path = path, size = #sprite.palettes[1] })
end

function palette_cmds.set_fg_color(params)
  local color, e1 = base.color(params, "color")
  if e1 then return e1 end

  app.fgColor = color

  return base.success({ color = params.color })
end

function palette_cmds.set_bg_color(params)
  local color, e1 = base.color(params, "color")
  if e1 then return e1 end

  app.bgColor = color

  return base.success({ color = params.color })
end

-- pick_color: sample the composited sprite (all visible layers) at x,y.
-- On Aseprite 1.3.18+ (API 40) this uses app.useTool{ tool="eyedropper" },
-- which is exactly what the Eyedropper tool picks; on older versions it
-- composites the frame in Lua and reads the pixel. Optionally sets FG/BG.
function palette_cmds.pick_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local x, e1 = base.require_number(params, "x")
  if e1 then return e1 end
  local y, e2 = base.require_number(params, "y")
  if e2 then return e2 end
  x = base.to_int(x)
  y = base.to_int(y)
  local frame, e3 = base.get_target_frame(sprite, params)
  if e3 then return e3 end
  local set_as = base.optional_string(params, "set_as", "none")
  if set_as ~= "none" and set_as ~= "fg" and set_as ~= "bg" then
    return base.error_invalid_params("set_as must be 'none', 'fg' or 'bg'")
  end
  local method = base.optional_string(params, "method", "auto")

  if x < 0 or y < 0 or x >= sprite.width or y >= sprite.height then
    return base.error_invalid_params(string.format(
      "Point (%d, %d) is outside the canvas (%dx%d)", x, y, sprite.width, sprite.height))
  end

  local color = nil
  local used = nil

  local eyedropper_ok = (app.apiVersion or 0) >= 40
  if method ~= "composite" and eyedropper_ok then
    -- The eyedropper always writes FG (left button) or BG (right button);
    -- remember both so set_as="none" leaves the user's colors untouched.
    local old_fg, old_bg = app.fgColor, app.bgColor
    local ok, c = pcall(function()
      return app.useTool {
        tool = "eyedropper",
        points = { Point(x, y) },
        frame = frame,
        button = (set_as == "bg") and MouseButton.RIGHT or MouseButton.LEFT,
      }
    end)
    if ok and c ~= nil and type(c) == "userdata" then
      local okc = pcall(function() local _ = c.red + c.green + c.blue + c.alpha end)
      if okc then
        color = Color(c.red, c.green, c.blue, c.alpha)
        used = "eyedropper"
      end
    end
    if set_as ~= "fg" then app.fgColor = old_fg end
    if set_as ~= "bg" then app.bgColor = old_bg end
    if not color then
      log("pick_color: eyedropper unavailable, using composite fallback: " .. tostring(c))
    end
  end

  if not color then
    if method == "eyedropper" and not eyedropper_ok then
      return base.error(-32001,
        "method 'eyedropper' requires Aseprite 1.3.18+ (API 40); current API is " .. tostring(app.apiVersion),
        { suggestion = "Use method 'auto' or 'composite'" })
    end
    local img = Image(ImageSpec { width = sprite.width, height = sprite.height,
      colorMode = ColorMode.RGB, transparentColor = 0 })
    img:clear()
    img:drawSprite(sprite, frame.frameNumber)
    local pv = img:getPixel(x, y)
    color = Color(app.pixelColor.rgbaR(pv), app.pixelColor.rgbaG(pv),
      app.pixelColor.rgbaB(pv), app.pixelColor.rgbaA(pv))
    used = "composite"
    if set_as == "fg" then app.fgColor = color end
    if set_as == "bg" then app.bgColor = color end
  end

  return base.success({
    x = x, y = y, frame = frame.frameNumber,
    color = color_util.to_hex8(color),
    r = color.red, g = color.green, b = color.blue, a = color.alpha,
    set_as = set_as,
    method = used,
  })
end

-- The pixels can only move along when all frames share one palette.
function base.check_one_palette(sprite)
  if #sprite.palettes < 2 then return nil end
  return base.error_invalid_params(string.format(
    "This indexed sprite has %d palettes (the colors change from frame to frame), so its pixels cannot be moved to new entries. Nothing was changed", #sprite.palettes))
end

function palette_cmds.generate_palette_from_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local max_colors, e1 = base.int(params, "max_colors", { min = 1, max = 256, default = 256 })
  if e1 then return e1 end

  -- An indexed sprite keeps its picture: the pixels move to the new palette,
  -- so every layer counts there, also the hidden ones.
  local indexed = sprite.colorMode == ColorMode.INDEXED
  if indexed then
    local e2 = base.check_one_palette(sprite)
    if e2 then return e2 end
    if max_colors < 2 then
      return base.error_invalid_params("max_colors must be at least 2 for an indexed sprite, because one entry is the transparent one")
    end
  end
  local found, by_hex, of_value, used_tiles, clear_shown = {}, {}, {}, {}, false
  local function count(layer, img, times)
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        local pv = img:getPixel(x, y)
        local key = layer and layer.isBackground and -1 - pv or pv
        local e = of_value[key]
        if e == nil and indexed and pv == sprite.transparentColor then
          -- On a background this entry shows its color. It is kept anyway.
          if layer and layer.isBackground then clear_shown = true end
          e = false
          of_value[key] = e
        end
        if e == nil then
          local c = color_util.of_pixel(sprite, pv, layer)
          e = false
          if c.alpha > 0 then
            local hex = color_util.to_hex(c, indexed)
            e = by_hex[hex]
            if not e then
              e = { hex = hex, count = 0 }
              by_hex[hex] = e
              found[#found + 1] = e
            end
          end
          of_value[key] = e
        end
        if e then e.count = e.count + times end
      end
    end
  end
  for _, layer in ipairs(base.all_layers(sprite, not indexed)) do
    if layer.isTilemap then
      local used = {}
      for i, set in ipairs(sprite.tilesets) do
        if set == layer.tileset then
          used_tiles[i] = used_tiles[i] or {}
          used = used_tiles[i]
        end
      end
      for _, cel in ipairs(layer.cels) do
        for y = 0, cel.image.height - 1 do
          for x = 0, cel.image.width - 1 do
            local i = app.pixelColor.tileI(cel.image:getPixel(x, y))
            used[i] = (used[i] or 0) + 1
          end
        end
      end
    elseif not layer.isGroup then
      for _, cel in ipairs(layer.cels) do count(layer, cel.image, 1) end
    end
  end
  for si, set in ipairs(sprite.tilesets) do
    local used = used_tiles[si]
    for i = 1, #set - 1 do
      -- The pixels of all tiles move along, also of those that are in no map.
      local times = used and used[i]
      if times or indexed then count(nil, set:getTile(i), times or 0) end
    end
  end
  if #found == 0 and not clear_shown then return base.error(-32001, "Nothing is drawn, so there are no colors to take. The palette was not changed") end
  base.by_use(found)

  local clear = indexed and sprite.transparentColor or nil
  local kept = math.min(#found, indexed and max_colors - 1 or max_colors)
  local colors = {}
  for i = 1, kept do colors[i] = color_util.parse(found[i].hex) end

  if not indexed then
    base.set_palette(sprite, colors, "Generate Palette")
  else
    local old = sprite.palettes[1]
    local at = math.min(clear, kept)
    table.insert(colors, at + 1, clear < #old and old:getColor(clear) or Color { r = 0, g = 0, b = 0, a = 0 })
    local pal = Palette(#colors)
    for i, c in ipairs(colors) do pal:setColor(i - 1, c) end
    -- On a background everything is opaque, so it has a map of its own.
    local map, map_background = { [clear] = at }, { [clear] = at }
    for v = 0, 511 do
      local background = v > 255
      v = v % 256
      if v ~= clear then
        -- An index the palette does not have shows nothing.
        local c = v < #old and old:getColor(v) or Color { r = 0, g = 0, b = 0, a = 0 }
        if background then c = color_util.on_background(old, c, clear) end
        local best, best_dist = at, math.huge
        for i, n in ipairs(colors) do
          if i - 1 ~= at then
            local dr, dg, db, da = n.red - c.red, n.green - c.green, n.blue - c.blue, n.alpha - c.alpha
            local dist = dr * dr + dg * dg + db * db + da * da
            if c.alpha > 0 and dist < best_dist then best, best_dist = i - 1, dist end
          end
        end
        if background then map_background[v] = best else map[v] = best end
      end
    end
    app.transaction("Generate Palette", function()
      base.remap_indices(sprite, map, map_background)
      if at ~= clear then sprite.transparentColor = at end
      sprite:setPalette(pal)
    end)
  end

  return base.success({
    unique_colors = #found + (clear_shown and 1 or 0),
    palette_size = #sprite.palettes[1],
    note = indexed and string.format("Entry %d of the new palette is the transparent one. The pixels were moved to the new entries%s", sprite.transparentColor,
      kept < #found and string.format(", %d colors to the nearest one that is left", #found - kept) or "") or nil,
  })
end

function palette_cmds.sort_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local sort_by = base.optional_string(params, "sort_by", "hue")
  local reverse = base.optional_bool(params, "reverse", false)
  local palette = sprite.palettes[1]
  local indexed = sprite.colorMode == ColorMode.INDEXED
  local key = {
    hue = function(c) return c.hslHue end, saturation = function(c) return c.hslSaturation end,
    lightness = function(c) return c.hslLightness end, brightness = function(c) return c.hslLightness end,
    red = function(c) return c.red end, green = function(c) return c.green end, blue = function(c) return c.blue end,
  }
  if not key[sort_by] then
    return base.error_invalid_params("sort_by must be hue, saturation, lightness, brightness, red, green or blue, got " .. base.show(sort_by))
  end

  if indexed then
    local e2 = base.check_one_palette(sprite)
    if e2 then return e2 end
  end

  -- The transparent entry of an indexed sprite stays where it is.
  local fixed = indexed and sprite.transparentColor or -1
  local entries = {}
  for i = 0, #palette - 1 do
    if i ~= fixed then
      local c = palette:getColor(i)
      entries[#entries + 1] = { index = i, color = c, key = key[sort_by](c) }
    end
  end
  table.sort(entries, function(a, b)
    if a.key ~= b.key then
      if reverse then return a.key > b.key end
      return a.key < b.key
    end
    return a.index < b.index
  end)

  local map, pos = {}, 0
  local new = Palette(palette)
  for _, e in ipairs(entries) do
    if pos == fixed then pos = pos + 1 end
    new:setColor(pos, e.color)
    map[e.index] = pos
    pos = pos + 1
  end

  app.transaction("Sort Palette", function()
    if indexed then base.remap_indices(sprite, map) end
    sprite:setPalette(new)
  end)

  return base.success({
    size = #sprite.palettes[1], sort_by = sort_by, reverse = reverse,
    note = indexed and "The pixels were moved along with their colors, so the picture is the same. The transparent entry stays where it was" or nil,
  })
end

function palette_cmds.import_palette_from_image(params)
  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local max_colors, e2 = base.int(params, "max_colors", { min = 1, max = 256, default = 256 })
  if e2 then return e2 end
  local sprite, e3 = base.get_sprite()
  if e3 then return e3 end

  local img, e4 = base.load_rgb(path)
  if e4 then return e4 end

  local pc = app.pixelColor
  local found, of_value = {}, {}
  for y = 0, img.height - 1 do
    for x = 0, img.width - 1 do
      local pv = img:getPixel(x, y)
      if pc.rgbaA(pv) > 0 then
        local rgb = pc.rgba(pc.rgbaR(pv), pc.rgbaG(pv), pc.rgbaB(pv), 255)
        local e = of_value[rgb]
        if not e then
          e = { color = Color { r = pc.rgbaR(pv), g = pc.rgbaG(pv), b = pc.rgbaB(pv) }, count = 0 }
          of_value[rgb] = e
          found[#found + 1] = e
        end
        e.count = e.count + 1
      end
    end
  end
  if #found == 0 then return base.error(-32001, "This picture has no visible pixels, so there are no colors to take. The palette was not changed") end
  base.by_use(found)

  local colors = {}
  for i = 1, math.min(#found, max_colors) do colors[i] = found[i].color end
  base.set_palette(sprite, colors, "Import Palette from Image")

  return base.success({ palette_size = #sprite.palettes[1], source = path, unique_colors = #found, note = base.index_note(sprite) })
end

----------------------------------------------------------------------
-- Tag Commands
----------------------------------------------------------------------
local tag_cmds = {}

function tag_cmds.get_tags(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local tags = {}
  for i, tag in ipairs(sprite.tags) do
    tags[i] = {
      name = tag.name,
      from_frame = tag.fromFrame.frameNumber,
      to_frame = tag.toFrame.frameNumber,
      frame_count = tag.frames,
      ani_dir = enum_util.ani_dir_name(tag.aniDir),
      repeat_count = tag.repeats,
      color = color_util.to_hex(tag.color),
    }
  end

  return base.success({ tags = tags, count = #sprite.tags })
end

function tag_cmds.create_tag(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local from_frame, to_frame, e2 = base.frame_range(sprite, params)
  if e2 then return e2 end
  local color, e3 = base.color(params, "color", true)
  if e3 then return e3 end
  local repeats, e4 = base.int(params, "repeat", { min = 0, max = 65535, optional = true })
  if e4 then return e4 end
  local ani_dir = base.optional_string(params, "ani_dir", nil)
  local dirs = {
    forward = AniDir.FORWARD,
    reverse = AniDir.REVERSE,
    ping_pong = AniDir.PING_PONG,
    ping_pong_reverse = AniDir.PING_PONG_REVERSE,
  }
  if ani_dir and not dirs[ani_dir] then return base.error_invalid_params("Unknown ani_dir: " .. ani_dir) end

  local tag
  app.transaction("Create Tag", function()
    tag = sprite:newTag(from_frame, to_frame)
    tag.name = name
    if color then tag.color = color end
    if ani_dir then tag.aniDir = dirs[ani_dir] end
    if repeats then tag.repeats = repeats end
  end)

  return base.success({
    name = tag.name,
    from_frame = tag.fromFrame.frameNumber,
    to_frame = tag.toFrame.frameNumber,
    note = base.named_note(sprite.tags, "tag", name),
  })
end

function tag_cmds.delete_tag(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end

  local tag, count = base.find_named(sprite.tags, name)
  if not tag then return base.error_tag_not_found(name) end

  app.transaction("Delete Tag", function()
    sprite:deleteTag(tag)
  end)

  return base.success({ deleted = name, note = count > 1 and string.format("%d more tags have this name; only the first one was deleted", count - 1) or nil })
end

function tag_cmds.rename_tag(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local new_name, e2 = base.require_string(params, "new_name")
  if e2 then return e2 end

  local tag = base.find_tag(sprite, name)
  if not tag then return base.error_tag_not_found(name) end

  app.transaction("Rename Tag", function()
    tag.name = new_name
  end)

  return base.success({ old_name = name, new_name = new_name, note = base.named_note(sprite.tags, "tag", new_name) })
end

function tag_cmds.set_tag_color(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local color, e2 = base.color(params, "color")
  if e2 then return e2 end

  local tag = base.find_tag(sprite, name)
  if not tag then return base.error_tag_not_found(name) end

  app.transaction("Set Tag Color", function()
    tag.color = color
  end)

  return base.success({ name = name, color = params.color })
end

function tag_cmds.set_tag_range(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local from_frame, to_frame, e2 = base.frame_range(sprite, params)
  if e2 then return e2 end

  local tag = base.find_tag(sprite, name)
  if not tag then return base.error_tag_not_found(name) end

  app.transaction("Set Tag Range", function()
    base.set_tag_frames(sprite, tag, from_frame, to_frame)
  end)

  return base.success({ name = name, from_frame = tag.fromFrame.frameNumber, to_frame = tag.toFrame.frameNumber })
end

----------------------------------------------------------------------
-- Slice Commands
----------------------------------------------------------------------
local slice_cmds = {}

function slice_cmds.get_slices(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local slices = {}
  for i, slice in ipairs(sprite.slices) do
    local info = {
      name = slice.name,
      bounds = {
        x = slice.bounds.x,
        y = slice.bounds.y,
        width = slice.bounds.width,
        height = slice.bounds.height,
      },
      color = color_util.to_hex(slice.color),
    }
    if slice.center then
      info.center = {
        x = slice.center.x,
        y = slice.center.y,
        width = slice.center.width,
        height = slice.center.height,
      }
    end
    if slice.pivot then
      info.pivot = { x = slice.pivot.x, y = slice.pivot.y }
    end
    slices[i] = info
  end

  return base.success({ slices = slices, count = #sprite.slices })
end

function slice_cmds.create_slice(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local n, e2 = base.ints(params, {
    { "x", coord = true }, { "y", coord = true }, { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } },
  })
  if e2 then return e2 end
  if n.x >= sprite.width or n.y >= sprite.height or n.x + n.width <= 0 or n.y + n.height <= 0 then
    return base.error_invalid_params(string.format("The slice (%d,%d %dx%d) is completely outside the canvas (%dx%d)",
      n.x, n.y, n.width, n.height, sprite.width, sprite.height))
  end
  local color, e3 = base.color(params, "color", true)
  if e3 then return e3 end

  local slice
  app.transaction("Create Slice", function()
    slice = sprite:newSlice(Rectangle(n.x, n.y, n.width, n.height))
    slice.name = name
    if color then slice.color = color end
  end)

  local b = slice.bounds
  return base.success({
    name = name,
    bounds = { x = b.x, y = b.y, width = b.width, height = b.height },
    note = base.named_note(sprite.slices, "slice", name),
  })
end

function slice_cmds.delete_slice(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end

  local target, count = base.find_named(sprite.slices, name)
  if not target then
    return base.error(-32001, "Slice not found: " .. name)
  end

  app.transaction("Delete Slice", function()
    sprite:deleteSlice(target)
  end)

  return base.success({ deleted = name, note = count > 1 and string.format("%d more slices have this name; only the first one was deleted", count - 1) or nil })
end

function slice_cmds.set_slice_9patch(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local target = base.find_named(sprite.slices, name)
  if not target then
    return base.error(-32001, "Slice not found: " .. name)
  end
  local n, e2 = base.ints(params, {
    { "center_x", { min = 0 } }, { "center_y", { min = 0 } }, { "center_width", { min = 1 } }, { "center_height", { min = 1 } },
  })
  if e2 then return e2 end
  local b = target.bounds
  if n.center_x + n.center_width > b.width or n.center_y + n.center_height > b.height then
    return base.error_invalid_params(string.format("The center (%d,%d %dx%d) does not fit into the slice, which is %dx%d",
      n.center_x, n.center_y, n.center_width, n.center_height, b.width, b.height))
  end

  app.transaction("Set 9-Patch", function()
    target.center = Rectangle(n.center_x, n.center_y, n.center_width, n.center_height)
  end)

  local c = target.center
  return base.success({
    name = name,
    center = { x = c.x, y = c.y, width = c.width, height = c.height },
  })
end

function slice_cmds.set_slice_pivot(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end
  local n, e2 = base.ints(params, { { "pivot_x", coord = true }, { "pivot_y", coord = true } })
  if e2 then return e2 end

  local target = base.find_named(sprite.slices, name)
  if not target then
    return base.error(-32001, "Slice not found: " .. name)
  end

  app.transaction("Set Slice Pivot", function()
    target.pivot = Point(n.pivot_x, n.pivot_y)
  end)

  return base.success({ name = name, pivot = { x = target.pivot.x, y = target.pivot.y } })
end

----------------------------------------------------------------------
-- Tilemap Commands
----------------------------------------------------------------------
local tilemap_cmds = {}
local tile_util = {}
local TILE_FLIP_X = 0x80000000
local TILE_FLIP_Y = 0x40000000
local TILE_FLIP_D = 0x20000000

function tilemap_cmds.create_tilemap_layer(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, e1 = base.ints(params, { { "tile_width", { min = 1, max = 4096 } }, { "tile_height", { min = 1, max = 4096 } } })
  if e1 then return e1 end
  local tile_width, tile_height = n.tile_width, n.tile_height

  local name = base.optional_string(params, "name", nil)
  local before = #base.all_layers(sprite)

  local layer
  app.transaction("Create Tilemap Layer", function()
    sprite.gridBounds = Rectangle(0, 0, tile_width, tile_height)
    -- NewLayer{tilemap=true} creates the tilemap layer directly. The previous
    -- sprite:newLayer() call left an orphan empty layer behind on every call.
    -- gridBounds is passed explicitly: without it NewLayer takes the grid of
    -- the active site (e.g. the active tilemap layer's tileset), so a second
    -- tilemap layer silently inherited the previous tile size.
    app.command.NewLayer { tilemap = true, gridBounds = Rectangle(0, 0, tile_width, tile_height) }
    if #base.all_layers(sprite) > before then layer = app.layer end
    if name and layer then
      layer.name = name
    end
  end)
  if not layer or not layer.isTilemap then
    return base.error(-32603, "Aseprite did not create the tilemap layer")
  end

  return base.success({
    name = layer.name,
    tile_width = layer.tileset.grid.tileSize.width,
    tile_height = layer.tileset.grid.tileSize.height,
    is_tilemap = true,
    note = base.same_name_note(sprite, layer.name),
  })
end

function tilemap_cmds.get_tileset(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end

  local layer = base.find_layer(sprite, layer_name)
  if not layer then return base.error_layer_not_found(layer_name) end
  if not layer.isTilemap then
    return base.error(-32001, "Layer is not a tilemap: " .. layer_name)
  end

  local tileset = layer.tileset
  if not tileset then
    return base.error(-32001, "No tileset found for layer: " .. layer_name)
  end

  return base.success({
    name = tileset.name or "",
    tile_count = #tileset,
    tile_width = tileset.grid.tileSize.width,
    tile_height = tileset.grid.tileSize.height,
  })
end

function tilemap_cmds.set_tile(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local n, e2 = base.ints(params, { { "col", { min = -65535, max = 65535 } }, { "row", { min = -65535, max = 65535 } } })
  if e2 then return e2 end
  local layer, e3 = tile_util.require_tilemap(sprite, layer_name)
  if e3 then return e3 end
  local tile_index, e4 = tile_util.index_param(layer, params)
  if e4 then return e4 end
  local frame, e5 = base.get_target_frame(sprite, params)
  if e5 then return e5 end
  local e6 = tile_util.check_growth(sprite, layer, frame, n.col, n.row, 1, 1)
  if e6 then return e6 end

  local tiles_added = 0
  app.transaction("Set Tile", function()
    tiles_added = tile_util.add_empty_tiles(sprite, layer, tile_index)
    tile_util.edit(sprite, layer, frame, n.col, n.row, 1, 1, function(put) put(n.col, n.row, tile_index) end)
  end)

  return base.success({ col = n.col, row = n.row, tile_index = tile_index, empty_tiles_added = tiles_added })
end

function tilemap_cmds.get_tile(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local n, e2 = base.ints(params, { { "col", { min = -65535, max = 65535 } }, { "row", { min = -65535, max = 65535 } } })
  if e2 then return e2 end
  local layer, e3 = tile_util.require_tilemap(sprite, layer_name)
  if e3 then return e3 end
  local frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end

  local value, inside = tile_util.get(layer, layer:cel(frame.frameNumber), n.col, n.row)
  if not inside then
    return base.success({ col = n.col, row = n.row, tile_index = -1, empty = true })
  end
  local index, flags = app.pixelColor.tileI(value), app.pixelColor.tileF(value)
  return base.success({
    col = n.col, row = n.row, tile_index = index, empty = index == 0,
    flip_x = flags & TILE_FLIP_X ~= 0, flip_y = flags & TILE_FLIP_Y ~= 0, flip_d = flags & TILE_FLIP_D ~= 0,
  })
end

function tilemap_cmds.get_tilemap_info(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local layer, e2 = tile_util.require_tilemap(sprite, layer_name)
  if e2 then return e2 end
  local frame, e3 = base.get_target_frame(sprite, params)
  if e3 then return e3 end

  local cel = layer:cel(frame.frameNumber)
  local grid_cols = 0
  local grid_rows = 0
  local first_col, first_row = 0, 0
  local used_tiles = {}

  if cel then
    grid_cols = cel.image.width
    grid_rows = cel.image.height
    first_col, first_row = tile_util.cel_offset(layer, cel)
    local seen = {}
    for y = 0, grid_rows - 1 do
      for x = 0, grid_cols - 1 do
        local idx = app.pixelColor.tileI(cel.image:getPixel(x, y))
        if not seen[idx] then
          seen[idx] = true
          used_tiles[#used_tiles + 1] = idx
        end
      end
    end
    table.sort(used_tiles)
  end

  local tileset = layer.tileset
  return base.success({
    layer = layer_name,
    grid_cols = grid_cols,
    grid_rows = grid_rows,
    first_col = first_col,
    first_row = first_row,
    tile_width = tileset.grid.tileSize.width,
    tile_height = tileset.grid.tileSize.height,
    tile_count = #tileset,
    used_tile_indices = used_tiles,
  })
end

----------------------------------------------------------------------
-- Tile-rect helpers (copy_tiles / fill_tiles)
-- Coordinates are tilemap grid cells relative to the tileset grid origin,
-- i.e. the same cells set_tile / get_tile address for a cel at the origin.
-- A tilemap cel can sit at an offset (Aseprite moves it when the map grows
-- left/up), so the cel position is converted to a cell offset here.
-- Tile values keep their flip flags (high bits) — only the index is remapped.
----------------------------------------------------------------------

function tile_util.require_tilemap(sprite, name)
  local layer = base.find_layer(sprite, name)
  if not layer then return nil, base.error_layer_not_found(name) end
  if not layer.isTilemap then
    return nil, base.error(-32001, "Layer is not a tilemap: " .. tostring(name))
  end
  if not layer.tileset then
    return nil, base.error(-32001, "No tileset found for layer: " .. tostring(name))
  end
  return layer, nil
end

function tile_util.grid(layer)
  local g = layer.tileset.grid
  return g.tileSize.width, g.tileSize.height, g.origin.x, g.origin.y
end

-- Cell offset (col0,row0) of a tilemap cel's image.
function tile_util.cel_offset(layer, cel)
  local tw, th, ox, oy = tile_util.grid(layer)
  return math.floor((cel.position.x - ox) / tw), math.floor((cel.position.y - oy) / th)
end

-- tile_index: an existing tile or one a little further (then empty ones are
-- added up to it). A typo must not add thousands of them.
function tile_util.index_param(layer, params)
  local n = #layer.tileset
  local index, err = base.int(params, "tile_index", { min = 0, max = n - 1 + 1000,
    hint = string.format("The tileset has %d tiles (0-%d)", n, n - 1) })
  if err then return nil, err end
  local tw, th = tile_util.grid(layer)
  if index >= n and (index + 1 - n) * tw * th > base.MAX_PIXELS then
    return nil, base.error_invalid_params(string.format("tile_index %d would add %d empty tiles of %dx%d pixels, which is too much. The tileset has %d tiles (0-%d)",
      index, index + 1 - n, tw, th, n, n - 1))
  end
  return index, nil
end

function tile_util.add_empty_tiles(sprite, layer, tile_index)
  local added = 0
  while #layer.tileset <= tile_index do
    sprite:newTile(layer.tileset)
    added = added + 1
  end
  return added
end

-- First and last cell of the map on `frame` once it covers the given cells.
function tile_util.grown(sprite, layer, frame, col, row, w, h)
  local tw, th = tile_util.grid(layer)
  local cel = layer:cel(frame.frameNumber)
  local c0, r0, cw, ch = 0, 0, math.ceil(sprite.width / tw), math.ceil(sprite.height / th)
  if cel then
    c0, r0 = tile_util.cel_offset(layer, cel)
    cw, ch = cel.image.width, cel.image.height
  end
  return math.min(c0, col), math.min(r0, row), math.max(c0 + cw, col + w) - 1, math.max(r0 + ch, row + h) - 1, cel
end

function tile_util.check_growth(sprite, layer, frame, col, row, w, h)
  local c0, r0, c1, r1 = tile_util.grown(sprite, layer, frame, col, row, w, h)
  local gw, gh = c1 - c0 + 1, r1 - r0 + 1
  if gw > 65535 or gh > 65535 or gw * gh > 4194304 then
    return base.error_invalid_params(string.format("The map would grow to %d x %d tiles. Use a cell nearer to it", gw, gh))
  end
  local tw, th, ox, oy = tile_util.grid(layer)
  local cel = layer:cel(frame.frameNumber)
  if cel then -- it need not lie on the grid
    local oc, orow = tile_util.cel_offset(layer, cel)
    ox, oy = cel.position.x - oc * tw, cel.position.y - orow * th
  end
  if ox + c0 * tw < base.CEL_RANGE.min or oy + r0 * th < base.CEL_RANGE.min then
    return base.error_invalid_params(string.format("The map would start at %d,%d, and an .aseprite file only holds positions down to %d. Use a cell nearer to it",
      ox + c0 * tw, oy + r0 * th, base.CEL_RANGE.min))
  end
  return nil
end

-- Changes the map on `frame` in one step that can be undone; the cel is created
-- or grown (also to the left and up). Must run inside a transaction. fn gets a
-- function put(col, row, value).
function tile_util.edit(sprite, layer, frame, col, row, w, h, fn)
  local tw, th, ox, oy = tile_util.grid(layer)
  local c0, r0, c1, r1, cel = tile_util.grown(sprite, layer, frame, col, row, w, h)
  local pos = Point(ox + c0 * tw, oy + r0 * th)
  local old, img = cel and cel.image, nil
  if old and old.width == c1 - c0 + 1 and old.height == r1 - r0 + 1 then
    img, pos = old:clone(), cel.position
  else
    img = Image(ImageSpec { width = c1 - c0 + 1, height = r1 - r0 + 1, colorMode = ColorMode.TILEMAP })
    img:clear(0)
    if old then
      -- Copy cell values explicitly (no blending semantics for tile values).
      local oc, orow = tile_util.cel_offset(layer, cel)
      for y = 0, old.height - 1 do
        for x = 0, old.width - 1 do
          img:putPixel(x + oc - c0, y + orow - r0, old:getPixel(x, y))
        end
      end
      -- A cel need not lie on the grid: what is there stays where it is.
      pos = Point(cel.position.x + (c0 - oc) * tw, cel.position.y + (r0 - orow) * th)
    end
  end
  fn(function(c, r, value) img:putPixel(c - c0, r - r0, value) end)
  if cel then
    cel.image = img
    if cel.position.x ~= pos.x or cel.position.y ~= pos.y then cel.position = pos end
    base.touch(cel)
  else
    sprite:newCel(layer, frame, img, pos)
  end
end

-- Raw tile value (index + flags) at a grid cell, and whether the map covers it;
-- 0 (empty) outside the cel.
function tile_util.get(layer, cel, col, row)
  if not cel then return 0, false end
  local c0, r0 = tile_util.cel_offset(layer, cel)
  local lx, ly = col - c0, row - r0
  local img = cel.image
  if lx < 0 or ly < 0 or lx >= img.width or ly >= img.height then return 0, false end
  return img:getPixel(lx, ly), true
end

local function tile_rect_params(params, prefix_col, prefix_row)
  local n, err = base.ints(params, {
    { prefix_col, { min = -65535, max = 65535 } }, { prefix_row, { min = -65535, max = 65535 } },
    { "width", { min = 1, max = 65535, default = 1 } }, { "height", { min = 1, max = 65535, default = 1 } },
  })
  if err then return nil, nil, nil, nil, err end
  if n.width * n.height > 1048576 then
    return nil, nil, nil, nil, base.error_invalid_params("tile rect too large (max 1048576 cells)")
  end
  return n[prefix_col], n[prefix_row], n.width, n.height, nil
end


function tilemap_cmds.fill_tiles(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local layer, e2 = tile_util.require_tilemap(sprite, layer_name)
  if e2 then return e2 end
  local col, row, w, h, e3 = tile_rect_params(params, "col", "row")
  if e3 then return e3 end
  local tile_index, e4 = tile_util.index_param(layer, params)
  if e4 then return e4 end
  local frame, e5 = base.get_target_frame(sprite, params)
  if e5 then return e5 end
  local e6 = tile_util.check_growth(sprite, layer, frame, col, row, w, h)
  if e6 then return e6 end

  local flags = 0
  if base.optional_bool(params, "flip_x", false) then flags = flags | TILE_FLIP_X end
  if base.optional_bool(params, "flip_y", false) then flags = flags | TILE_FLIP_Y end
  if base.optional_bool(params, "flip_d", false) then flags = flags | TILE_FLIP_D end
  local value = app.pixelColor.tile(tile_index, flags)

  local tiles_added = 0
  app.transaction("Fill Tiles", function()
    tiles_added = tile_util.add_empty_tiles(sprite, layer, tile_index)
    tile_util.edit(sprite, layer, frame, col, row, w, h, function(put)
      for r = row, row + h - 1 do
        for c = col, col + w - 1 do put(c, r, value) end
      end
    end)
  end)

  return base.success({
    layer = layer_name, frame = frame.frameNumber,
    col = col, row = row, width = w, height = h,
    tile_index = tile_index, cells = w * h,
    empty_tiles_added = tiles_added,
  })
end

function tilemap_cmds.copy_tiles(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local src_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local src_layer, e2 = tile_util.require_tilemap(sprite, src_name)
  if e2 then return e2 end
  local col, row, w, h, e3 = tile_rect_params(params, "col", "row")
  if e3 then return e3 end
  local src_frame, e4 = base.get_target_frame(sprite, params)
  if e4 then return e4 end

  local dst_name = base.optional_string(params, "target_layer", src_name)
  local dst_layer, e5 = tile_util.require_tilemap(sprite, dst_name)
  if e5 then return e5 end
  local dst_frame = src_frame
  if params.target_frame ~= nil then
    local e6
    dst_frame, e6 = base.frame(sprite, params, "target_frame")
    if e6 then return e6 end
  end
  local n, e7 = base.ints(params, { { "target_col", { min = -65535, max = 65535, default = col } }, { "target_row", { min = -65535, max = 65535, default = row } } })
  if e7 then return e7 end
  local tcol, trow = n.target_col, n.target_row
  local e8 = tile_util.check_growth(sprite, dst_layer, dst_frame, tcol, trow, w, h)
  if e8 then return e8 end
  local add_missing = base.optional_bool(params, "add_missing_tiles", true)
  local skip_empty = base.optional_bool(params, "skip_empty", false)

  local src_ts = src_layer.tileset
  local dst_ts = dst_layer.tileset
  local same_tileset = (src_ts == dst_ts)
  local stw, sth = tile_util.grid(src_layer)
  local dtw, dth = tile_util.grid(dst_layer)
  if not same_tileset and (stw ~= dtw or sth ~= dth) then
    return base.error(-32001, string.format(
      "Tile sizes differ (%dx%d vs %dx%d); cannot remap tiles between these tilesets",
      stw, sth, dtw, dth))
  end

  -- Read the source block first (source and target may overlap / be the
  -- same cel).
  local src_cel = src_layer:cel(src_frame.frameNumber)
  local block = {}
  for r = 0, h - 1 do
    for c = 0, w - 1 do
      block[r * w + c] = (tile_util.get(src_layer, src_cel, col + c, row + r))
    end
  end

  local remap = {}          -- src index -> dst index
  local unmatched = {}      -- src indices with no match (add_missing=false)
  local added = 0
  local copied = 0

  app.transaction("Copy Tiles", function()
    local function map_index(si)
      if si == 0 or same_tileset then return si end
      if remap[si] ~= nil then return remap[si] end
      local simg = src_ts:getTile(si)
      local found = nil
      if simg then
        for di = 1, #dst_ts - 1 do
          local dimg = dst_ts:getTile(di)
          if dimg and dimg:isEqual(simg) then found = di; break end
        end
        if not found and add_missing then
          local t = sprite:newTile(dst_ts)
          t.image = simg
          found = t.index
          added = added + 1
        end
      end
      if not found then
        unmatched[#unmatched + 1] = si
        found = 0
      end
      remap[si] = found
      return found
    end

    tile_util.edit(sprite, dst_layer, dst_frame, tcol, trow, w, h, function(put)
      for r = 0, h - 1 do
        for c = 0, w - 1 do
          local v = block[r * w + c]
          local si = app.pixelColor.tileI(v)
          if not (skip_empty and si == 0) then
            local di = map_index(si)
            -- unmatched: leave target empty
            put(tcol + c, trow + r, di == 0 and 0 or app.pixelColor.tile(di, app.pixelColor.tileF(v)))
            copied = copied + 1
          end
        end
      end
    end)
  end)

  local remap_out = {}
  if not same_tileset then
    for si, di in pairs(remap) do
      if si ~= 0 then remap_out[#remap_out + 1] = { source = si, target = di } end
    end
    table.sort(remap_out, function(a, b) return a.source < b.source end)
  end

  return base.success({
    source = { layer = src_name, frame = src_frame.frameNumber, col = col, row = row },
    target = { layer = dst_name, frame = dst_frame.frameNumber, col = tcol, row = trow },
    width = w, height = h,
    cells_written = copied,
    same_tileset = same_tileset,
    remapped = remap_out,
    tiles_added = added,
    unmatched_tiles = unmatched,
  })
end

----------------------------------------------------------------------
-- Export Commands
----------------------------------------------------------------------
local export_cmds = {}

function export_cmds.export_png(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local frame_num, e2 = base.int(params, "frame", { min = 1, max = #sprite.frames, optional = true })
  if e2 then return e2 end
  local scale, e3 = base.scale(sprite, params)
  if e3 then return e3 end
  local e4 = base.check_picture_type(path)
  if e4 then return e4 end

  local from, to = frame_num or 1, frame_num or #sprite.frames
  local numbered = path:find("{frame}", 1, true) ~= nil
  local pattern, note = path, nil
  if from ~= to and not numbered then
    -- Without a place for the number every frame would overwrite the last one.
    pattern = path:sub(1, #path - #app.fs.fileExtension(path) - 1) .. "{frame}." .. app.fs.fileExtension(path)
    note = "One file per frame: the frame number was added to the name. Use {frame} in the path to choose its place, or frame for a single one"
  end

  local targets = {}
  for i = from, to do targets[#targets + 1] = (pattern:gsub("{frame}", string.format("%03d", i))) end
  if numbered or pattern ~= path then
    -- With {frame} in the path, the files this very sprite was opened from
    -- (a numbered sequence) are what the caller names.
    local e5 = base.check_sources(targets, numbered and sprite or nil)
    if e5 then return e5 end
  end

  local files = {}
  for i = from, to do
    local file = targets[i - from + 1]
    local e5 = base.save_image(sprite, base.render_scaled(sprite, i, scale), file)
    if e5 then
      if #files > 0 then e5.error.message = e5.error.message .. string.format(" (%d of %d frames were exported before that)", #files, to - from + 1) end
      return e5
    end
    files[#files + 1] = app.fs.normalizePath(file)
  end

  local resolved, exists, rewritten = base.resolve_saved_path(files[1])
  local _, _, was_posix = base.resolve_saved_path(path)
  return base.success({
    path = resolved,
    requested_path = path,
    exists = exists,
    path_rewritten = rewritten or was_posix,
    frames_exported = #files,
    files = #files > 1 and files or nil,
    note = note,
  })
end

-- The path of a file as seen from the folder of another one ("run.png",
-- "../textures/run.png"); the whole path when they are on different drives.
function base.relative_path(path, from)
  local function parts(p)
    local out = {}
    for s in app.fs.normalizePath(p):gsub("\\", "/"):gmatch("[^/]+") do out[#out + 1] = s end
    return out
  end
  local a, b = parts(path), parts(from)
  local same = 0
  while same < #a - 1 and same < #b - 1 and a[same + 1] == b[same + 1] do same = same + 1 end
  local function absolute(p) return p:match("^[/\\]") or p:match("^%a:") end
  if same == 0 and absolute(path) and not (path:match("^/[^/]") and from:match("^/[^/]")) then
    return (app.fs.normalizePath(path):gsub("\\", "/"))
  end
  return string.rep("../", #b - 1 - same) .. table.concat(a, "/", same + 1)
end

function export_cmds.export_sprite_sheet(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local json_path = base.optional_string(params, "json_path", nil)
  local sheet_type = base.optional_string(params, "sheet_type", "horizontal")
  local n, e2 = base.ints(params, {
    { "columns", { min = 1, max = 65535, optional = true } }, { "rows", { min = 1, max = 65535, optional = true } },
    { "padding", { min = 0, max = 4096, default = 0 } }, { "inner_padding", { min = 0, max = 4096, default = 0 } },
  })
  if e2 then return e2 end
  local scale, e3 = base.scale(sprite, params)
  if e3 then return e3 end
  local trim = base.optional_bool(params, "trim", false)
  local tag_name = base.optional_string(params, "tag", nil)

  local notes = {}
  local from_frame, to_frame = 1, #sprite.frames
  if tag_name then
    local tag, count = base.find_named(sprite.tags, tag_name)
    if not tag then
      return base.error(-32001, "Tag not found: " .. tag_name, { suggestion = "Use get_tags to list the tags of the sprite" })
    end
    if count > 1 then notes[#notes + 1] = string.format("%d tags are named '%s'; the first one was exported", count, tag_name) end
    from_frame = tag.fromFrame.frameNumber
    to_frame = tag.toFrame.frameNumber
  end

  if sheet_type == "packed" then
    sheet_type = "horizontal"
    notes[#notes + 1] = "There is no packed layout: the frames are in one row"
  end
  local frame_count = to_frame - from_frame + 1
  local cols, rows
  if sheet_type == "vertical" then
    cols, rows = 1, frame_count
  elseif sheet_type == "rows" or sheet_type == "columns" then
    cols = n.columns or (n.rows and math.ceil(frame_count / n.rows)) or frame_count
    rows = math.ceil(frame_count / cols)
    if n.rows and rows > n.rows then
      return base.error_invalid_params(string.format("%d frames do not fit into %d columns and %d rows", frame_count, cols, n.rows))
    end
    rows = n.rows or rows
  else -- horizontal
    cols, rows = frame_count, 1
  end
  if (n.columns or n.rows) and (sheet_type == "horizontal" or sheet_type == "vertical") then
    notes[#notes + 1] = "columns and rows only count with sheet_type 'rows' or 'columns'"
  end

  -- Not only on Windows: file names on a Mac usually ignore upper case as well.
  if json_path and base.fold(app.fs.normalizePath(json_path)) == base.fold(app.fs.normalizePath(path)) then
    return base.error_invalid_params("path and json_path are the same file: " .. path)
  end
  local e4 = base.check_picture_type(path) or base.check_folder(path) or (json_path and base.check_writable(json_path))
  if e4 then return e4 end
  local sheet, e5 = base.make_sheet(sprite, from_frame, to_frame, { scale = scale, trim = trim, cols = cols, rows = rows, padding = n.padding, inner = n.inner_padding })
  if e5 then return e5 end
  local e6 = base.save_image(sprite, sheet.image, path)
  if e6 then return e6 end

  if json_path then
    -- The same form as Aseprite's own sprite sheet data (array).
    local fw, fh = base.scaled_size(sprite, scale)
    local title = app.fs.fileTitle(sprite.filename)
    local data = { frames = {}, meta = {
      app = "https://www.aseprite.org/", image = base.relative_path(path, json_path), format = "RGBA8888",
      size = { w = sheet.width, h = sheet.height }, scale = string.format("%g", scale), frameTags = {},
    } }
    for i, f in ipairs(sheet.frames) do
      data.frames[i] = {
        filename = string.format("%s %d", title, i - 1),
        frame = { x = f.x, y = f.y, w = f.w, h = f.h },
        rotated = false,
        trimmed = f.w ~= fw or f.h ~= fh,
        spriteSourceSize = { x = f.off_x, y = f.off_y, w = f.w, h = f.h },
        sourceSize = { w = fw, h = fh },
        duration = base.ms(sprite.frames[from_frame + i - 1]),
      }
    end
    for _, tag in ipairs(sprite.tags) do
      local a, b = math.max(tag.fromFrame.frameNumber, from_frame), math.min(tag.toFrame.frameNumber, to_frame)
      if a <= b then
        table.insert(data.meta.frameTags, { name = tag.name, from = a - from_frame, to = b - from_frame,
          direction = (enum_util.ani_dir_name(tag.aniDir):gsub("ping_pong", "pingpong")) }) -- as Aseprite spells it
      end
    end
    if #data.meta.frameTags == 0 then data.meta.frameTags = nil end
    local ok, e7 = base.write_text_file(json_path, json.encode(data))
    if not ok then
      e7.error.message = e7.error.message .. " (the picture was written: " .. path .. ")"
      return e7
    end
  end

  return base.success({
    path = path,
    json_path = json_path,
    sheet_type = sheet_type,
    columns = cols,
    rows = rows,
    frame_count = frame_count,
    frame_width = sheet.cell_width,
    frame_height = sheet.cell_height,
    sheet_width = sheet.width,
    sheet_height = sheet.height,
    note = #notes > 0 and table.concat(notes, ". ") or nil,
  })
end

function export_cmds.export_gif(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local scale, e2 = base.scale(sprite, params)
  if e2 then return e2 end
  local note
  if (app.fs.fileExtension(path) or ""):lower() ~= "gif" then
    path = path .. ".gif"
    note = "The path did not end in .gif, so it was added"
  end
  local e3 = note and base.check_sources({ path }) or base.check_writable(path)
  if e3 then return e3 end

  -- saveCopyAs() is UI-driven when a GUI is available, so GIF export pops modal
  -- "format doesn't support Layers/Tags" + "GIF Options" dialogs and the
  -- headless MCP call hangs until timeout. The command form with ui=false is
  -- non-interactive.
  local copy, gif
  app.sprite = sprite
  local ok, msg = pcall(function()
    if scale ~= 1 then
      local w, h = base.scaled_size(sprite, scale)
      copy = Sprite(sprite)
      app.sprite = copy
      app.command.SpriteSize { ui = false, width = w, height = h, method = "nearest" }
    end
    base.without_format_alert(function()
      app.command.SaveFileCopyAs { ui = false, filename = path }
    end)
    gif = base.gif_note(copy or sprite)
  end)
  if copy then
    base.shown[copy.id] = nil
    copy:close()
  end
  app.sprite = sprite
  if not ok then return base.error(-32603, "GIF export failed: " .. tostring(msg)) end
  local e4 = base.check_saved(path)
  if e4 then return e4 end

  local answer = { path = path, frames = #sprite.frames, note = note }
  for i = 1, #sprite.frames do base.mark_shown(sprite, i) end
  if gif then base.add_note(answer, gif) end
  return base.success(answer)
end

function export_cmds.export_tileset(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local path, e2 = base.require_string(params, "path")
  if e2 then return e2 end
  local layer, e3 = tile_util.require_tilemap(sprite, layer_name)
  if e3 then return e3 end

  local tileset = layer.tileset
  local tw = tileset.grid.tileSize.width
  local th = tileset.grid.tileSize.height
  local count = #tileset
  local e4 = base.check_image_size(tw * count, th)
  if e4 then return e4 end

  local out_img = Image(ImageSpec { width = tw * count, height = th, colorMode = ColorMode.RGB, transparentColor = 0 })
  out_img:clear()
  for i = 0, count - 1 do
    local tile = tileset:getTile(i)
    if tile then out_img:drawImage(base.to_rgb(sprite, tile), Point(i * tw, 0), 255, BlendMode.SRC) end
  end

  local e5 = base.save_image(sprite, out_img, path)
  if e5 then return e5 end

  return base.success({
    path = path,
    tile_count = count,
    tile_width = tw,
    tile_height = th,
    image_width = tw * count,
    image_height = th,
  })
end

-- Deletes every layer except this one and the groups it is in.
function base.keep_layer(sprite, layer)
  local id = layer.id
  local function holds(x)
    if x.id == id then return true end
    if x.isGroup then for _, c in ipairs(x.layers) do if holds(c) then return true end end end
    return false
  end
  local function prune(list)
    local gone = {}
    for _, x in ipairs(list) do
      if not holds(x) then gone[#gone + 1] = x elseif x.id ~= id then prune(x.layers) end
    end
    for _, x in ipairs(gone) do sprite:deleteLayer(x) end
  end
  prune(sprite.layers)
end

function export_cmds.export_layers(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local output_dir, e1 = base.require_string(params, "output_dir")
  if e1 then return e1 end

  local format = base.optional_string(params, "format", "png")
  local visible_only = base.optional_bool(params, "visible_only", false)
  local ext = "." .. format
  local e2 = base.check_picture_type("x" .. ext)
  if e2 then return e2 end

  -- Work on a copy: the sprite of the user keeps its visibility and undo steps.
  local copy = Sprite(sprite)
  local exported = {}
  local ok, msg = pcall(function()
    local all, wanted = base.all_layers(copy), {}
    for _, l in ipairs(base.all_layers(copy, visible_only)) do
      if not l.isGroup then wanted[#wanted + 1] = l end
    end
    local name_of = base.file_namer(true)
    local index_of = {}
    for i, l in ipairs(all) do index_of[l.id] = i end
    local last
    for _, l in ipairs(all) do l.isVisible = l.isGroup end
    for _, layer in ipairs(wanted) do
      if last then last.isVisible = false end
      layer.isVisible = true
      last = layer
      local stem = app.fs.joinPath(output_dir, name_of(layer.name))
      if #copy.frames == 1 then
        local e = base.check_sources({ stem .. ext })
        if e then return e end
        local files, alone
        if ext == ".aseprite" or ext == ".ase" then
          -- This type keeps hidden layers, so the others have to go.
          alone = Sprite(copy)
          base.keep_layer(alone, base.all_layers(alone)[index_of[layer.id]])
        end
        files, e = base.save_sprite_file(alone or copy, stem .. ext, "copy")
        if alone then alone:close() end
        if e then return e end
        exported[#exported + 1] = { layer = layer.name, path = files[1] }
      else
        -- Render each frame explicitly with a deterministic name and report the
        -- real list (Aseprite numbers the files in its own way).
        local paths = {}
        for fi = 1, #copy.frames do paths[fi] = string.format("%s_%d%s", stem, fi, ext) end
        local e = base.check_sources(paths)
        if e then return e end
        for fi, file_path in ipairs(paths) do
          e = base.save_image(copy, base.render(copy, fi), file_path)
          if e then return e end
          exported[#exported + 1] = { layer = layer.name, frame = fi, path = file_path }
        end
      end
    end
  end)
  copy:close()
  app.sprite = sprite
  if not ok then msg = base.error(-32603, "Export failed: " .. tostring(msg)) end
  if msg then
    if #exported > 0 then msg.error.message = string.format("%s (%d files were exported before that)", msg.error.message, #exported) end
    return msg
  end

  return base.success({
    exported = exported, count = #exported,
    note = #exported == 0 and "There was no layer to export" or nil,
  })
end

function export_cmds.export_tags_as_sheets(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local output_dir, e1 = base.require_string(params, "output_dir")
  if e1 then return e1 end

  local sheet_type = base.optional_string(params, "sheet_type", "horizontal")
  local scale, e2 = base.scale(sprite, params)
  if e2 then return e2 end
  local export_json = base.optional_bool(params, "json", false)

  local exported = {}
  local name_of = base.file_namer()
  local function export_tag(tag)
    local from, to = tag.fromFrame.frameNumber, tag.toFrame.frameNumber
    local cols, rows, column_major = base.grid_layout(sheet_type, to - from + 1)
    local stem = name_of(tag.name)
    local png_path = app.fs.joinPath(output_dir, stem .. ".png")
    local json_path = export_json and app.fs.joinPath(output_dir, stem .. ".json") or nil
    local sheet, e = base.make_sheet(sprite, from, to, { scale = scale, cols = cols, rows = rows, column_major = column_major })
    if e then return e end
    e = base.check_sources({ png_path }) or (json_path and base.check_writable(json_path)) or base.save_image(sprite, sheet.image, png_path)
    if e then return e end

    if json_path then
      local frames_meta = {}
      for i, f in ipairs(sheet.frames) do
        frames_meta[i] = { index = i - 1, region = { x = f.x, y = f.y, w = f.w, h = f.h }, duration_ms = base.ms(sprite.frames[from + i - 1]) }
      end
      local ok, e3 = base.write_text_file(json_path, json.encode({
        tag = tag.name,
        sheet = png_path,
        frame_width = sheet.cell_width,
        frame_height = sheet.cell_height,
        scale = scale,
        sheet_type = sheet_type,
        loop = (tag.repeats == 0),
        direction = enum_util.ani_dir_name(tag.aniDir),
        frames = frames_meta,
      }))
      if not ok then return e3 end
    end
    exported[#exported + 1] = { tag = tag.name, path = png_path, frames = to - from + 1, json_path = json_path }
  end
  for _, tag in ipairs(sprite.tags) do
    local e = export_tag(tag)
    if e then
      if #exported > 0 then e.error.message = string.format("%s (%d of %d tags were exported before that)", e.error.message, #exported, #sprite.tags) end
      return e
    end
  end

  return base.success({
    exported = exported, count = #exported,
    note = #exported == 0 and "Nothing was exported: the sprite has no tags. Use create_tag, or export_sprite_sheet for all frames" or nil,
  })
end

----------------------------------------------------------------------
-- Godot Commands
----------------------------------------------------------------------
local godot_cmds = {}

----------------------------------------------------------------------
-- Godot export core. Shared by export_for_godot, sync_to_godot_project,
-- batch_export_for_godot, generate_spriteframes_tres, get_animation_data,
-- the Godot auto-sync (sprite 'save' event) and the "Godot SpriteFrames"
-- custom file format, so every path produces identical resources.
----------------------------------------------------------------------
local godot_export = {}

local VALID_SHEET_TYPES = { horizontal = true, vertical = true, rows = true, columns = true }

-- Validate/normalize the export options shared by every Godot exporter.
-- Returns opts, err.
function godot_export.parse_options(params)
  params = params or {}
  local o = {}
  o.sheet_type = base.optional_string(params, "sheet_type", "horizontal")
  if not VALID_SHEET_TYPES[o.sheet_type] then
    return nil, base.error_invalid_params("Invalid sheet_type '" .. tostring(o.sheet_type) ..
      "' (expected horizontal, vertical, rows or columns)")
  end
  local n, err = base.ints(params, { { "columns", { min = 1, max = 65535, optional = true } }, { "rows", { min = 1, max = 65535, optional = true } } })
  if err then return nil, err end
  o.columns, o.rows = n.columns, n.rows
  o.scale = params.scale == nil and 1 or params.scale
  if type(o.scale) ~= "number" or not (o.scale > 0 and o.scale <= 64) then
    return nil, base.error_invalid_params("scale must be > 0 and <= 64, got " .. base.show(o.scale))
  end
  o.trim = base.optional_bool(params, "trim", false)
  o.overwrite = base.optional_bool(params, "overwrite", false)
  return o, nil
end

-- Godot's SpriteFrames has no playback direction, so tag directions are
-- emulated by expanding the frame list:
--   forward           a..b
--   reverse           b..a
--   ping_pong         a..b, then b-1..a+1 (the endpoints are not repeated)
--   ping_pong_reverse b..a, then a+1..b-1
-- A name inside a "..." string of a .tres file.
function godot_export.quote(text)
  return (tostring(text):gsub('\\', '\\\\'):gsub('"', '\\"'))
end

-- nil when a name or a folder inside the project stays where it belongs.
function godot_export.check_inside(key, value)
  if value == nil then return nil end
  local bad = value:find('[:%*%?"<>|\0-\31\127]')
  for part in value:gmatch("[^/\\]+") do bad = bad or part == ".." end
  if bad or (key == "name" and not value:find("[^/\\%. ]")) then
    return base.error_invalid_params(string.format("%s cannot be used for files: %s", key, base.show(value)))
  end
  return nil
end

-- The root folder of a Godot project. Returns warning, err: a folder that is
-- not there is a typo, one without project.godot may be one.
function godot_export.check_project(path)
  if not app.fs.isDirectory(path) then
    return nil, base.error(-32001, "godot_project_path is not a directory: " .. path)
  end
  if not app.fs.isFile(app.fs.joinPath(path, "project.godot")) then
    return "There is no project.godot in " .. path .. ", so this may be the wrong folder: the res:// paths count from there", nil
  end
  return nil, nil
end

function godot_export.add_warning(result, text)
  if not text then return end
  result.warnings = result.warnings or {}
  table.insert(result.warnings, 1, text)
end

-- Godot keeps one animation per name; say which ones collide. nil when none do.
function godot_export.read(path)
  if not app.fs.isFile(path) then return nil end
  local f = io.open(path, "rb")
  if not f then return "" end -- it is there and cannot be read: nothing of ours
  local text = f:read("a"):gsub("\r\n", "\n")
  f:close()
  return text
end

function godot_export.wont_replace(path, why)
  return base.error(-32602, "Nothing was exported: " .. path .. " " .. why .. ". Use another name or folder, or overwrite: true to replace the file")
end

-- Whether the text of a .tres or .tscn has something this extension does not
-- write there, because it is another resource or was edited in Godot. ours: the
-- patterns of the lines an export writes. Returns the reason.
function godot_export.foreign(text, kind, ours)
  if not text:find("^" .. kind) then return "is something else than this tool writes" end
  for line in text:gmatch("[^\n]+") do
    local known = line:find(kind) == 1 or line:find("^%s*$")
    for _, pattern in ipairs(ours) do known = known or line:find(pattern) end
    if not known then return "has settings made in Godot that would be lost (" .. line:sub(1, 80) .. ")" end
  end
  return nil
end

-- The same for the tileset of a layer: nil when it is an earlier export of it.
function godot_export.foreign_tileset(path, layer_name, tw, th)
  local text = godot_export.read(path)
  if not text then return nil end
  local owner = text:match('\nmetadata/aseprite_layer = "([^\n]*)"')
  if owner and owner ~= godot_export.quote(layer_name) then return "holds the tiles of the layer '" .. owner .. "'" end
  local w, h = text:match("\ntexture_region_size = Vector2i%((%d+), (%d+)%)")
  if w and (tonumber(w) ~= tw or tonumber(h) ~= th) then
    return string.format("holds other tiles (%sx%s pixels, these are %dx%d)", w, h, tw, th)
  end
  return godot_export.foreign(text, '%[gd_resource type="TileSet"', { '^%[ext_resource type="Texture2D"',
    '^%[sub_resource type="TileSetAtlasSource"', "^%[resource%]$", "^texture = ", "^texture_region_size = ", "^%d+:%d+/0 = 0$",
    "^tile_size = ", "^sources/0 = ", "^metadata/aseprite_layer = ", "^metadata/aseprite_picture = " })
end

-- An AnimationLibrary: animations no tag has, more than the one frame track.
function godot_export.foreign_library(path, names, property_path)
  local text = godot_export.read(path)
  if not text then return nil end
  if not text:find('^%[gd_resource type="AnimationLibrary"') then return "is something else than this tool writes" end
  local mine = {}
  for _, n in ipairs(names) do mine[godot_export.quote(n)] = true end
  -- \1 and \2 stand for the escaped characters, so that " always ends a name.
  local function flat(t) return (t:gsub('\\\\', "\1"):gsub('\\"', "\2")) end
  local own = {}
  for n in pairs(mine) do own[flat(n)] = true end
  for n in flat(text):gmatch('"([^"\n]*)": %a+Resource%(') do
    if not own[n] then return "also has the animation '" .. n:gsub("\1", "\\"):gsub("\2", '"') .. "', which no tag has" end
  end
  if text:find("\ntracks/[1-9]") then return "has tracks made in Godot that would be lost" end
  local want = '.:' .. godot_export.quote(property_path)
  for path_of in text:gmatch('\ntracks/0/path = NodePath%("([^\n]*)"%)') do
    if path_of ~= want then return "animates " .. path_of .. " and not " .. want end
  end
  return nil
end

-- The file a texture path of the .tres means; nil for a res:// path outside of
-- a project.
function godot_export.texture_file(tres_path, path)
  local dir = app.fs.filePath(tres_path)
  if not path:find("^res://") then return app.fs.joinPath(dir, path) end
  local root = godot_export.find_project_root(app.fs.normalizePath(dir))
  return root and app.fs.joinPath(root, path:sub(7)) or nil
end

-- Text in quotes with every sign but letters, digits and _ as a number, so that
-- nothing in it is taken for a part of the file.
function godot_export.plain_strings(text)
  local function code(c) return string.format("\1%02x", c:byte()) end
  return (text:gsub("\\(.)", code):gsub('"([^"]*)"', function(t) return '"' .. t:gsub("[^%w_\1]", code) .. '"' end))
end

-- What a SpriteFrames .tres says, however it is written: Godot sorts the
-- animations, and writes numbers and ids in its own way. A picture beside the
-- .tres counts by its name, so both can be moved.
function godot_export.frames_content(text, tres_path)
  local ext, subs, resource, section = {}, {}, {}, nil
  local function inside(t) return godot_export.plain_strings('"' .. t .. '"'):sub(2, -2) end
  for line in text:gmatch("[^\n]+") do
    local kind, rest = line:match("^%[([%a_]+)(.*)%]%s*$")
    if kind == "ext_resource" then
      local path, id = rest:match(' path="(.*)" id="([^"]*)"')
      if path then
        local file = godot_export.texture_file(tres_path, path)
        local beside = file and autosync.same_path(app.fs.filePath(file), app.fs.filePath(tres_path))
        ext[inside(id)] = godot_export.plain_strings('"' .. (beside and app.fs.fileName(file) or path) .. '"')
      end
      section = nil
    elseif kind == "sub_resource" then
      section = { line:match(' type="[^"]*"') }
      subs[inside(line:match(' id="([^"]*)"') or "")] = section
    elseif kind == "resource" then section = resource
    elseif kind == "gd_resource" then section = nil
    elseif section and not line:find("^metadata/aseprite_export = ") and not line:find("^metadata/aseprite_picture = ") then section[#section + 1] = line end
  end
  local function flat(lines)
    local t = godot_export.plain_strings(table.concat(lines, "\n")):gsub("%s+", ""):gsub("%d+%.%d+", function(n) return string.format("%.3f", tonumber(n)) end)
    return (t:gsub('ExtResource%("([^"]*)"%)', function(id) return "<" .. (ext[id] or "?") .. ">" end))
  end
  for id, lines in pairs(subs) do table.sort(lines); subs[id] = "{" .. flat(lines) .. "}" end
  local all = flat(resource):gsub('SubResource%("([^"]*)"%)', function(id) return subs[id] or "?" end)
  return (all:gsub("animations=(%b[])", function(list)
    local each = {}
    local between = list:gsub("%b{}", function(a) each[#each + 1] = a; return "" end)
    table.sort(each)
    return "animations=" .. between .. table.concat(each, ",")
  end, 1))
end

function godot_export.mark(content)
  local h = -3750763034362895579 -- FNV-1a, 64 bit
  for i = 1, #content do h = (h ~ content:byte(i)) * 1099511628211 end
  return string.format("%016x", h)
end

-- Whether the .tres is as an export wrote it; nil when it does not say
-- (made before 1.3.4, or by something else).
function godot_export.untouched(text, tres_path)
  local mark = text:match('\nmetadata/aseprite_export = "(%x+)"')
  if not mark then return nil end
  return mark == godot_export.mark(godot_export.frames_content(text, tres_path))
end

-- A number for the pixels of an RGB picture, with the colors of clear ones: some
-- put colors there against dark edges.
function godot_export.picture_mark(img)
  if img.colorMode ~= ColorMode.RGB then return nil end
  local h, bytes, unpack = -3750763034362895579, img.bytes, string.unpack
  local row = #bytes // img.height
  for y = 0, img.height - 1 do
    local stop = y * row + img.width * 4
    for i = y * row + 1, stop - 7, 8 do
      h = (h ~ unpack("<i8", bytes, i)) * 1099511628211
      h = h ~ (h >> 32)
    end
    if img.width % 2 == 1 then
      h = (h ~ unpack("<I4", bytes, stop - 3)) * 1099511628211
      h = h ~ (h >> 32)
    end
  end
  return string.format("%dx%d-%016x", img.width, img.height, h)
end

-- What is known of the picture an export replaces: nil when nothing is lost
-- (none there, the same as img, or as the last export wrote it), "changed", or
-- "unknown" when the .tres (its text) does not say, as before 1.3.4.
function godot_export.old_picture(tres, png_path, img)
  if not app.fs.isFile(png_path) then return nil end
  local there = base.load_rgb(png_path)
  if not there then return "changed" end
  local mark, now = tres and tres:match('\nmetadata/aseprite_picture = "([%w-]+)"'), godot_export.picture_mark(there)
  if mark == now or now == godot_export.picture_mark(img) then return nil end
  if mark then return "changed" end
  return not there:isEqual(img) and "unknown" or nil
end

function godot_export.picture_line(img)
  local mark = godot_export.picture_mark(img)
  return mark and string.format('metadata/aseprite_picture = "%s"\n', mark) or ""
end

function base.copy_file(from, to)
  local f = io.open(from, "rb")
  local data = f and f:read("a")
  if f then f:close() end
  local out = data and io.open(to, "wb")
  if not out then return false end
  local ok = out:write(data)
  return out:close() and ok and true or false
end

-- Before a SpriteFrames .tres is replaced: when the one that is there has
-- animations not among names (made in Godot, or their tag has another name
-- now), or was changed after its export and is not the same as the new one, it is kept
-- beside the new one, with its picture (png_path, when that is replaced too).
-- The same when only the picture was changed (picture: see old_picture).
-- Returns the warning, or nil and an error when it cannot be kept.
function godot_export.keep_old(path, new_text, names, png_path, overwrite, picture)
  local text = godot_export.read(path)
  if not text or not text:find('^%[gd_resource type="SpriteFrames"') then return nil, nil end
  local mine, gone = {}, {}
  for _, n in ipairs(names) do mine[godot_export.quote(n)] = true end
  for n in text:gmatch('"name": &"([^\n]-)",?\r?\n?%s*"speed"') do
    if not mine[n] then gone[#gone + 1] = "'" .. n .. "'" end
  end
  local file, why = app.fs.fileName(path), nil
  if #gone > 0 then
    why = string.format("The old %s also had the animation %s, which no tag has now, so the new file does not have it", file, table.concat(gone, ", "))
  elseif godot_export.frames_content(text, path) ~= godot_export.frames_content(new_text, path) then
    local untouched = godot_export.untouched(text, path)
    if not untouched then
      why = string.format(untouched == false and "The old %s was changed after it was exported" or "The old %s may have been changed after it was exported (version 1.3.4 is the first that can tell)", file)
        .. ". Speed, loop, frames and texture are as in the sprite again, also where they were changed in Godot"
    end
  end
  local pic_why = png_path and godot_export.picture_why(png_path, picture)
  if why and picture == "changed" then why = why .. ". " .. pic_why end
  why = why or pic_why
  if not why then return nil, nil end
  return godot_export.keep_files(path, png_path, why, overwrite)
end

function godot_export.picture_why(png_path, picture)
  if not picture then return nil end
  return string.format(picture == "changed" and "The old %s was changed after it was exported" or "The old %s may have been changed after it was exported (version 1.3.4 is the first that can tell)",
    app.fs.fileName(png_path)) .. ". The new one is as in the sprite"
end

function godot_export.keep_files(path, png_path, why, overwrite)
  if png_path and not app.fs.isFile(png_path) then png_path = nil end
  local function free(p) return not app.fs.isFile(p) and not app.fs.isDirectory(p) end
  local ending = ".bak"
  for n = 2, 1000 do
    if free(path .. ending) and (not png_path or free(png_path .. ending)) then break end
    ending = ".bak" .. n
  end
  local kept = path .. ending
  if base.copy_file(path, kept) and (not png_path or base.copy_file(png_path, png_path .. ending)) then
    return why .. ". The old file is kept as " .. kept .. (png_path and ", its picture as " .. app.fs.fileName(png_path) .. ending or ""), nil
  end
  if overwrite then return why .. ". It could not be kept and is gone", nil end
  return nil, base.error(-32603, "Nothing was exported. " .. why .. ", and a copy of the old file cannot be written to " .. kept .. ". Use another name or folder, or overwrite: true to replace it without a copy")
end

-- Why a picture, or the .tres beside it (its text, or nil), is no earlier
-- export of these files. known: the picture is one, or there is none. Returns
-- the path and the reason, or nil.
function godot_export.foreign_picture(tres_path, tres, png_path, res_path, img, kind, known)
  if tres then
    local name, other = app.fs.fileName(png_path), false
    for path in tres:gmatch('\n%[ext_resource [^\n]*path="([^\n]*)" id="') do
      path = path:gsub('\\(.)', "%1")
      if path == res_path then return nil end
      local file = godot_export.texture_file(tres_path, path)
      if file and autosync.same_path(file, png_path) then return nil end
      -- Where there is no such file, both have been moved here.
      if file and app.fs.isFile(file) then other = true
      elseif not other and app.fs.fileName(path) == name then
        local dir = path:match("^res://(.+)/[^/]*$")
        if file or not dir or png_path:gsub("\\", "/"):lower():find("/" .. dir:lower() .. "/" .. name:lower(), 1, true) then return nil end
      end
    end
    if known and not other then return nil end
    return tres_path, "is a " .. kind .. " of another picture"
  end
  if not app.fs.isFile(png_path) then return nil end
  local there = base.load_rgb(png_path)
  if there and there:isEqual(img) then return nil end
  return png_path, "is another picture, not an earlier export (it has no .tres beside it)"
end

function godot_export.name_warnings(names)
  local count, out = {}, {}
  for _, name in ipairs(names) do
    count[name] = (count[name] or 0) + 1
    if count[name] == 2 then
      out[#out + 1] = string.format("Duplicate name: more than one tag is named '%s'. Godot keeps only one animation of a name, so give the tags different names", name)
    end
  end
  return #out > 0 and out or nil
end

function godot_export.frame_sequence(from, to, dir_name)
  local seq = {}
  if dir_name == "reverse" or dir_name == "ping_pong_reverse" then
    for i = to, from, -1 do seq[#seq + 1] = i end
    if dir_name == "ping_pong_reverse" then
      for i = from + 1, to - 1 do seq[#seq + 1] = i end
    end
  else
    for i = from, to do seq[#seq + 1] = i end
    if dir_name == "ping_pong" then
      for i = to - 1, from + 1, -1 do seq[#seq + 1] = i end
    end
  end
  return seq
end

-- Build the frame regions (+ optional sheet image) for a sprite.
-- Frames are composited (all visible layers) into RGBA, scaled with
-- nearest-neighbour when opts.scale ~= 1, and — with opts.trim — cropped to
-- their opaque bounds. Trimmed frames keep their original placement through
-- the AtlasTexture `margin` (Godot restores the full frame size from it), so
-- trimming never shifts the animation.
-- Returns data, sheet_image (sheet_image only when want_image is true).
function godot_export.build(sprite, opts, want_image)
  local fc = #sprite.frames
  local fw, fh = sprite.width, sprite.height
  local s = opts.scale or 1
  local sw = math.max(1, math.floor(fw * s + 0.5))
  local sh = math.max(1, math.floor(fh * s + 0.5))

  local need_render = want_image or opts.trim
  local frame_imgs, bounds = {}, {}
  local cw, ch = sw, sh

  if need_render then
    local too_large = base.check_image_size(sw * fc, sh)
    if too_large then return nil, nil, too_large end
    if opts.trim then cw, ch = 1, 1 end
    for i = 1, fc do
      local img = base.render(sprite, i)
      if sw ~= fw or sh ~= fh then
        img:resize(sw, sh)
      end
      local b = Rectangle(0, 0, sw, sh)
      if opts.trim then
        b = img:shrinkBounds()
        if b.isEmpty then
          -- Fully transparent frame: keep a 1x1 transparent region; the
          -- margin restores the full frame size.
          b = Rectangle(0, 0, 1, 1)
        end
        img = Image(img, b)
      end
      frame_imgs[i] = img
      bounds[i] = b
      if b.width > cw then cw = b.width end
      if b.height > ch then ch = b.height end
    end
  end

  local cols, rows, column_major = base.grid_layout(opts.sheet_type, fc, opts.columns, opts.rows)

  local regions = {}
  for i = 1, fc do
    local c, r = base.cell_pos(i - 1, cols, rows, column_major)
    local b = bounds[i] or Rectangle(0, 0, sw, sh)
    local margin = nil
    if opts.trim and (b.x ~= 0 or b.y ~= 0 or b.width ~= sw or b.height ~= sh) then
      margin = { x = b.x, y = b.y, w = sw - b.width, h = sh - b.height }
    end
    regions[i] = {
      region = { x = c * cw, y = r * ch, w = b.width, h = b.height },
      margin = margin,
    }
  end

  local sheet = nil
  if want_image then
    local too_large = base.check_image_size(cols * cw, rows * ch)
    if too_large then return nil, nil, too_large end
    sheet = Image(ImageSpec { width = cols * cw, height = rows * ch, colorMode = ColorMode.RGB, transparentColor = 0 })
    sheet:clear()
    local copy_mode = BlendMode.SRC or BlendMode.NORMAL
    for i = 1, fc do
      local reg = regions[i].region
      sheet:drawImage(frame_imgs[i], Point(reg.x, reg.y), 255, copy_mode)
    end
  end

  local function frame_entry(i)
    return {
      index = i - 1,
      region = regions[i].region,
      margin = regions[i].margin,
      duration_ms = math.floor(sprite.frames[i].duration * 1000 + 0.5),
    }
  end

  local animations = {}
  if #sprite.tags > 0 then
    for _, tag in ipairs(sprite.tags) do
      local dir = enum_util.ani_dir_name(tag.aniDir)
      local seq = godot_export.frame_sequence(tag.fromFrame.frameNumber, tag.toFrame.frameNumber, dir)
      local frames = {}
      for _, fi in ipairs(seq) do frames[#frames + 1] = frame_entry(fi) end
      local repeats = 0
      pcall(function() repeats = tag.repeats or 0 end)
      animations[#animations + 1] = {
        name = tag.name,
        frames = frames,
        loop = repeats == 0,
        direction = dir,
        direction_emulated = (dir ~= "forward"),
        source_frames = tag.toFrame.frameNumber - tag.fromFrame.frameNumber + 1,
      }
    end
  else
    local frames = {}
    for i = 1, fc do frames[i] = frame_entry(i) end
    animations[1] = {
      name = "default",
      frames = frames,
      loop = true,
      direction = "forward",
      direction_emulated = false,
      source_frames = fc,
    }
  end

  return {
    sprite_width = fw,
    sprite_height = fh,
    frame_width = sw,
    frame_height = sh,
    cell_width = cw,
    cell_height = ch,
    frame_count = fc,
    sheet_type = opts.sheet_type,
    columns = cols,
    rows = rows,
    scale = s,
    trim = opts.trim and true or false,
    sheet_width = cols * cw,
    sheet_height = rows * ch,
    animations = animations,
  }, sheet
end

-- Walk up from `dir` looking for project.godot. Returns the root or nil.
function godot_export.find_project_root(dir)
  if not dir or dir == "" then return nil end
  local d = app.fs.normalizePath(dir)
  for _ = 1, 64 do
    if app.fs.isFile(app.fs.joinPath(d, "project.godot")) then return d end
    local parent = app.fs.filePath(d)
    if not parent or parent == "" or parent == d then return nil end
    d = parent
  end
  return nil
end

-- res:// path of a file inside a Godot project, or nil when not in one.
function godot_export.res_path_for(file_path)
  local norm = app.fs.normalizePath(file_path)
  local root = godot_export.find_project_root(app.fs.filePath(norm))
  if not root then return nil end
  local rel = norm:sub(#root + 1):gsub("\\", "/"):gsub("^/+", "")
  return "res://" .. rel
end

-- Generate SpriteFrames .tres content.
-- Godot 4's SpriteFrames reads only "texture" and "duration" per frame — it has
-- NO "region" key. Regions come from AtlasTexture sub-resources (one per
-- distinct region/margin). Animation names are StringNames (&"name") and
-- per-frame "duration" is a multiplier of the animation's "speed" (FPS).
local function generate_tres(texture_res_path, anim_data, tres_path)
  local tex_id = "1_tex"

  local sub_lines = {}
  local region_to_id = {}
  local sub_count = 0
  local function atlas_id_for(r, m)
    local key = string.format("%d_%d_%d_%d", r.x, r.y, r.w, r.h)
    if m then key = key .. string.format("_m%d_%d_%d_%d", m.x, m.y, m.w, m.h) end
    if region_to_id[key] then return region_to_id[key] end
    local id = "AtlasTexture_" .. sub_count
    region_to_id[key] = id
    sub_count = sub_count + 1
    local body = string.format(
      '[sub_resource type="AtlasTexture" id="%s"]\natlas = ExtResource("%s")\nregion = Rect2(%d, %d, %d, %d)\n',
      id, tex_id, r.x, r.y, r.w, r.h)
    if m then
      body = body .. string.format('margin = Rect2(%d, %d, %d, %d)\n', m.x, m.y, m.w, m.h)
    end
    sub_lines[#sub_lines + 1] = body
    return id
  end

  local anim_entries = {}
  for _, anim in ipairs(anim_data.animations) do
    -- Derive FPS (speed) from the first frame's duration so its multiplier is
    -- 1.0 (matches Aseprite timing).
    local base_ms = nil
    for _, f in ipairs(anim.frames) do
      if f.duration_ms and f.duration_ms > 0 then base_ms = f.duration_ms; break end
    end
    if not base_ms or base_ms <= 0 then base_ms = 100 end
    local speed = 1000.0 / base_ms

    local frames_arr = {}
    for _, f in ipairs(anim.frames) do
      local id = atlas_id_for(f.region, f.margin)
      local dur_mult = (f.duration_ms and f.duration_ms > 0) and (f.duration_ms / base_ms) or 1.0
      frames_arr[#frames_arr + 1] = string.format(
        '{"duration": %.3f, "texture": SubResource("%s")}', dur_mult, id)
    end

    local safe_name = godot_export.quote(anim.name)
    anim_entries[#anim_entries + 1] = string.format(
      '{\n"frames": [%s],\n"loop": %s,\n"name": &"%s",\n"speed": %.3f\n}',
      table.concat(frames_arr, ", "),
      anim.loop and "true" or "false",
      safe_name,
      speed)
  end

  -- load_steps = 1 ext_resource + N sub_resources + 1 (the resource itself)
  local load_steps = 1 + sub_count + 1

  local lines = {}
  lines[#lines + 1] = string.format('[gd_resource type="SpriteFrames" load_steps=%d format=3]', load_steps)
  lines[#lines + 1] = ''
  lines[#lines + 1] = string.format('[ext_resource type="Texture2D" path="%s" id="%s"]', godot_export.quote(texture_res_path), tex_id)
  lines[#lines + 1] = ''
  for _, sl in ipairs(sub_lines) do
    lines[#lines + 1] = sl
  end
  lines[#lines + 1] = '[resource]'
  lines[#lines + 1] = 'animations = [' .. table.concat(anim_entries, ", ") .. ']'

  -- So that the next export knows whether the file was changed since.
  local text = table.concat(lines, "\n") .. "\n"
  return text .. string.format('metadata/aseprite_export = "%s"\n', godot_export.mark(godot_export.frames_content(text, tres_path)))
end

-- Default output base name for a sprite.
function godot_export.default_name(sprite)
  local n = sprite.filename and sprite.filename:match("([^/\\]+)%.[^./\\]+$")
  if not n or n == "" then n = "sprite" end
  return n
end

-- Export the sheet PNG + SpriteFrames .tres (+ JSON) for `sprite`.
-- opts = parse_options() result plus:
--   output_dir (required), name, texture_path (explicit res:// path),
--   write_json (default true), texture_fallback ("res" | "relative").
-- Never saves the source sprite, so it is safe to call from a 'save' event or
-- from inside a custom file format's onsave.
-- Returns result_table, nil  or  nil, error_response.
function godot_export.write(sprite, opts)
  local output_dir = opts.output_dir
  local name = opts.name or godot_export.default_name(sprite)
  local bad = godot_export.check_inside("name", name)
  if bad then return nil, bad end

  local png_path = app.fs.joinPath(output_dir, name .. ".png")
  local tres_path = app.fs.joinPath(output_dir, name .. ".tres")
  local json_path = app.fs.joinPath(output_dir, name .. ".json")
  if autosync.same_path(png_path, sprite.filename) then
    return nil, base.error(-32602, "Nothing was exported: the sheet would overwrite " .. png_path .. ", the file this sprite was opened from",
      { suggestion = "Give another name or output folder" })
  end
  -- With a .tres beside it the picture is an earlier export, not a drawing.
  local err = opts.own_name and not app.fs.isFile(tres_path) and base.check_sources({ png_path })
  if err then return nil, err end

  local anim_data, sheet, build_err = godot_export.build(sprite, opts, true)
  if build_err then return nil, build_err end

  -- Texture reference: explicit res:// path > path inside the detected Godot
  -- project (project.godot found above output_dir) > fallback.
  local res_path = opts.texture_path or godot_export.res_path_for(png_path)
  local res_detected = (opts.texture_path == nil and res_path ~= nil)
  if not res_path then
    if opts.texture_fallback == "relative" then
      res_path = name .. ".png"   -- Godot resolves this relative to the .tres
    else
      res_path = "res://" .. name .. ".png"
    end
  end
  local tres = godot_export.read(tres_path)
  local picture = godot_export.old_picture(tres, png_path, sheet)
  if not opts.overwrite then
    if tres and not tres:find('^%[gd_resource type="SpriteFrames"') then
      return nil, godot_export.wont_replace(tres_path, "is no SpriteFrames resource")
    end
    local other, why = godot_export.foreign_picture(tres_path, tres, png_path, res_path, sheet, "SpriteFrames",
      tres and godot_export.untouched(tres, tres_path) and not picture)
    if other then return nil, godot_export.wont_replace(other, why) end
    local layout = opts.write_json ~= false and godot_export.read(json_path)
    if layout and not layout:find('"sheet_width"', 1, true) then
      return nil, godot_export.wont_replace(json_path, "is no sheet layout")
    end
  end
  err = base.check_writable(tres_path) or base.check_writable(png_path)
  if err then return nil, err end
  local names = {}
  for i, a in ipairs(anim_data.animations) do names[i] = a.name end
  local tres_text = generate_tres(res_path, anim_data, tres_path) .. godot_export.picture_line(sheet)
  local old_kept, keep_err = godot_export.keep_old(tres_path, tres_text, names, png_path, opts.overwrite, picture)
  if keep_err then return nil, keep_err end
  err = base.save_image(sprite, sheet, png_path)
  if err then return nil, err end

  local ok, werr = base.write_text_file(tres_path, tres_text)
  if not ok then return nil, werr end

  local json_written, json_error = false, nil
  if opts.write_json ~= false then
    local ok_json, encoded = pcall(function() return json.encode(anim_data) end)
    if ok_json and encoded then
      local jerr
      json_written, jerr = base.write_text_file(json_path, encoded)
      if not json_written then json_error = "The layout JSON was not written: " .. jerr.error.message end
    else
      json_error = "The layout JSON was not written: " .. tostring(encoded)
    end
  end

  local frames_out = 0
  for _, a in ipairs(anim_data.animations) do frames_out = frames_out + #a.frames end
  local result = {
    png_path = png_path,
    json_path = json_written and json_path or nil,
    tres_path = tres_path,
    texture_res_path = res_path,
    texture_res_detected = res_detected,
    animations = #anim_data.animations,
    total_frames = anim_data.frame_count,
    animation_frames = frames_out,
    sheet_type = anim_data.sheet_type,
    columns = anim_data.columns,
    rows = anim_data.rows,
    sheet_width = anim_data.sheet_width,
    sheet_height = anim_data.sheet_height,
    frame_width = anim_data.frame_width,
    frame_height = anim_data.frame_height,
    scale = anim_data.scale,
    trim = anim_data.trim,
    warnings = godot_export.name_warnings(names),
  }
  godot_export.add_warning(result, json_error)
  godot_export.add_warning(result, old_kept)
  return result, nil
end

function godot_cmds.export_for_godot(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local output_dir, e1 = base.require_string(params, "output_dir")
  if e1 then return e1 end

  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end
  opts.output_dir = output_dir
  opts.name = base.optional_string(params, "name", nil)
  opts.own_name = opts.name == nil
  -- Explicit res:// texture path wins; otherwise detect the Godot project.
  opts.texture_path = base.optional_string(params, "texture_path", nil)

  local result, werr = godot_export.write(sprite, opts)
  if werr then return werr end
  return base.success(result)
end

function godot_cmds.export_atlas_texture(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local output_dir, e1 = base.require_string(params, "output_dir")
  if e1 then return e1 end
  local texture_path, e2 = base.require_string(params, "texture_path")
  if e2 then return e2 end

  if #sprite.slices == 0 then
    return base.error(-32001, "Sprite has no slices to export",
      { suggestion = "Define slices with create_slice first" })
  end

  local exported = {}
  local name_of, paths = base.file_namer(), {}
  for i, slice in ipairs(sprite.slices) do
    paths[i] = app.fs.joinPath(output_dir, name_of(slice.name) .. ".tres")
    local there = not base.optional_bool(params, "overwrite", false) and godot_export.read(paths[i])
    local why = there and godot_export.foreign(there, '%[gd_resource type="AtlasTexture"', { '^%[ext_resource type="Texture2D"', "^%[resource%]$", "^atlas = ", "^region = " })
    if why then return godot_export.wont_replace(paths[i], why) end
  end
  for i, slice in ipairs(sprite.slices) do
    local b = slice.bounds
    local content = string.format(
      '[gd_resource type="AtlasTexture" load_steps=2 format=3]\n\n' ..
      '[ext_resource type="Texture2D" path="%s" id="1_tex"]\n\n' ..
      '[resource]\n' ..
      'atlas = ExtResource("1_tex")\n' ..
      'region = Rect2(%d, %d, %d, %d)\n',
      godot_export.quote(texture_path), b.x, b.y, b.width, b.height
    )
    local tres_path = paths[i]
    local ok, werr = base.write_text_file(tres_path, content)
    if not ok then
      if #exported > 0 then werr.error.message = string.format("%s (%d of %d slices were exported before that)", werr.error.message, #exported, #sprite.slices) end
      return werr
    end
    exported[#exported + 1] = { name = slice.name, path = tres_path }
  end

  return base.success({ exported = exported, count = #exported })
end

function godot_cmds.export_9patch_for_godot(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local slice_name, e1 = base.require_string(params, "slice_name")
  if e1 then return e1 end
  local output_dir, e2 = base.require_string(params, "output_dir")
  if e2 then return e2 end
  local texture_path, e3 = base.require_string(params, "texture_path")
  if e3 then return e3 end

  local target, count = base.find_named(sprite.slices, slice_name)
  if not target then
    return base.error(-32001, "Slice not found: " .. slice_name)
  end

  if not target.center then
    return base.error(-32001, "Slice has no 9-patch center data: " .. slice_name)
  end

  local b = target.bounds
  local c = target.center

  local margin_left = c.x
  local margin_top = c.y
  local margin_right = b.width - (c.x + c.width)
  local margin_bottom = b.height - (c.y + c.height)

  -- Emit a real .tscn with a configured NinePatchRect (a NinePatchRect is a
  -- node, not a resource, so a .tscn is the machine-usable output — the old
  -- commented-out .txt was not). Godot does not allow . : @ / " % in node names.
  local content = string.format(
    '[gd_scene load_steps=2 format=3]\n\n' ..
    '[ext_resource type="Texture2D" path="%s" id="1_tex"]\n\n' ..
    '[node name="%s" type="NinePatchRect"]\n' ..
    'texture = ExtResource("1_tex")\n' ..
    'region_rect = Rect2(%d, %d, %d, %d)\n' ..
    'patch_margin_left = %d\n' ..
    'patch_margin_top = %d\n' ..
    'patch_margin_right = %d\n' ..
    'patch_margin_bottom = %d\n',
    godot_export.quote(texture_path), (slice_name:gsub('[%.:@/"%%\\]', "_")),
    b.x, b.y, b.width, b.height,
    margin_left, margin_top, margin_right, margin_bottom
  )

  local scene_path = app.fs.joinPath(output_dir, base.file_namer()(slice_name) .. "_9patch.tscn")
  local there = not base.optional_bool(params, "overwrite", false) and godot_export.read(scene_path)
  local why = there and godot_export.foreign(there, "%[gd_scene ", { '^%[ext_resource type="Texture2D"', '^%[node name="[^\n]*" type="NinePatchRect"[^\n]*%]$',
    "^texture = ", "^region_rect = ", "^patch_margin_%a+ = " })
  if why then return godot_export.wont_replace(scene_path, why) end
  local ok, werr = base.write_text_file(scene_path, content)
  if not ok then return werr end

  return base.success({
    slice = slice_name,
    region = { x = b.x, y = b.y, width = b.width, height = b.height },
    margins = {
      left = margin_left,
      top = margin_top,
      right = margin_right,
      bottom = margin_bottom,
    },
    scene_path = scene_path,
    note = count > 1 and string.format("%d slices are named '%s'; the first one was exported", count, slice_name) or nil,
  })
end

function godot_cmds.export_tileset_for_godot(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name, e1 = base.require_string(params, "layer")
  if e1 then return e1 end
  local output_dir, e2 = base.require_string(params, "output_dir")
  if e2 then return e2 end
  local layer, e3 = tile_util.require_tilemap(sprite, layer_name)
  if e3 then return e3 end

  local tileset = layer.tileset
  local tw, th = tileset.grid.tileSize.width, tileset.grid.tileSize.height
  -- The tiles have the size they were drawn in: another one would cut them up.
  if params.tile_size ~= nil and (params.tile_size ~= tw or params.tile_size ~= th) then
    return base.error_invalid_params(string.format("tile_size %s does not fit: the tiles of this layer are %dx%d pixels. Leave tile_size out", base.show(params.tile_size), tw, th))
  end
  local count = #tileset
  local name = base.optional_string(params, "name", "tileset")
  local e4 = godot_export.check_inside("name", name)
  if e4 then return e4 end

  local img_path = app.fs.joinPath(output_dir, name .. ".png")
  local tres_path = app.fs.joinPath(output_dir, name .. ".tres")
  if autosync.same_path(img_path, sprite.filename) then
    return base.error(-32602, "Nothing was exported: the atlas would overwrite " .. img_path .. ", the file this sprite was opened from")
  end
  if not base.optional_bool(params, "overwrite", false) then
    local why = godot_export.foreign_tileset(tres_path, layer_name, tw, th)
    if why then
      return godot_export.wont_replace(tres_path, why)
    end
  end
  -- Explicit res:// texture path > the Godot project around output_dir > its root.
  local texture_res = base.optional_string(params, "texture_path", nil) or godot_export.res_path_for(img_path) or ("res://" .. name .. ".png")

  local cols = math.max(1, math.ceil(math.sqrt(count)))
  local rows = math.max(1, math.ceil(count / cols))
  local e5 = base.check_image_size(tw * cols, th * rows)
  if e5 then return e5 end
  local out_img = Image(ImageSpec { width = tw * cols, height = th * rows, colorMode = ColorMode.RGB, transparentColor = 0 })
  out_img:clear()

  -- Record each tile's atlas coordinate. The empty tile 0 of Aseprite takes the
  -- first cell, so tile i is at (i % columns, i / columns).
  local tile_coords = {}
  local placed = 0
  for i = 0, count - 1 do
    local tile = tileset:getTile(i)
    if tile then
      local col = placed % cols
      local row = math.floor(placed / cols)
      out_img:drawImage(base.to_rgb(sprite, tile), Point(col * tw, row * th), 255, BlendMode.SRC)
      tile_coords[#tile_coords + 1] = { col = col, row = row }
      placed = placed + 1
    end
  end
  local overwrite, old_kept, keep_err = base.optional_bool(params, "overwrite", false), nil, nil
  local tres = godot_export.read(tres_path)
  local picture = godot_export.old_picture(tres, img_path, out_img)
  if not overwrite then
    local other, why = godot_export.foreign_picture(tres_path, tres, img_path, texture_res, out_img, "TileSet",
      tres and tres:find("\nmetadata/aseprite_layer = ", 1, true) and not picture)
    if other then return godot_export.wont_replace(other, why) end
  end
  if tres and picture then
    old_kept, keep_err = godot_export.keep_files(tres_path, img_path, godot_export.picture_why(img_path, picture), overwrite)
    if keep_err then return keep_err end
  end
  local e6 = base.check_writable(tres_path) or base.save_image(sprite, out_img, img_path)
  if e6 then return e6 end

  -- A usable Godot 4 TileSet stores its tiles in a TileSetAtlasSource sub-
  -- resource; a bare tile_size (as emitted before) produces zero usable tiles.
  local tile_entries = {}
  for _, tc in ipairs(tile_coords) do
    tile_entries[#tile_entries + 1] = string.format('%d:%d/0 = 0', tc.col, tc.row)
  end

  local tres_content = string.format(
    '[gd_resource type="TileSet" load_steps=3 format=3]\n\n' ..
    '[ext_resource type="Texture2D" path="%s" id="1_tex"]\n\n' ..
    '[sub_resource type="TileSetAtlasSource" id="TileSetAtlasSource_0"]\n' ..
    'texture = ExtResource("1_tex")\n' ..
    'texture_region_size = Vector2i(%d, %d)\n' ..
    '%s\n\n' ..
    '[resource]\n' ..
    'tile_size = Vector2i(%d, %d)\n' ..
    'sources/0 = SubResource("TileSetAtlasSource_0")\n' ..
    'metadata/aseprite_layer = "%s"\n',
    godot_export.quote(texture_res), tw, th,
    table.concat(tile_entries, "\n"),
    tw, th, godot_export.quote(layer_name)
  ) .. godot_export.picture_line(out_img)

  local ok, werr = base.write_text_file(tres_path, tres_content)
  if not ok then return werr end

  return base.success({
    image_path = img_path,
    tres_path = tres_path,
    texture_res_path = texture_res,
    tile_count = placed,
    atlas_columns = cols,
    tile_width = tw,
    tile_height = th,
    warnings = old_kept and { old_kept } or nil,
  })
end

function godot_cmds.get_animation_data(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end

  local data, _, berr = godot_export.build(sprite, opts, false)
  if berr then return berr end
  return base.success(data)
end

function godot_cmds.generate_spriteframes_tres(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local texture_path, e1 = base.require_string(params, "texture_path")
  if e1 then return e1 end
  local output_path, e2 = base.require_string(params, "output_path")
  if e2 then return e2 end

  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end

  -- Same layout code as export_for_godot, so the regions match a sheet that
  -- export_for_godot / export_sprite_sheet produced with the same options.
  local anim_data, _, berr = godot_export.build(sprite, opts, false)
  if berr then return berr end
  local tres_content = generate_tres(texture_path, anim_data, output_path)

  local names = {}
  for i, a in ipairs(anim_data.animations) do names[i] = a.name end
  local there = godot_export.read(output_path)
  tres_content = tres_content .. (there and there:match('\n(metadata/aseprite_picture = "[%w-]+"\n)') or "") -- the picture stays as it is
  if there and not opts.overwrite and not there:find('^%[gd_resource type="SpriteFrames"') then
    return godot_export.wont_replace(output_path, "is no SpriteFrames resource")
  end
  local old_kept, keep_err = godot_export.keep_old(output_path, tres_content, names, nil, opts.overwrite)
  if keep_err then return keep_err end
  local ok, werr = base.write_text_file(output_path, tres_content)
  if not ok then return werr end

  local result = {
    output_path = output_path,
    animations = #anim_data.animations,
    sheet_width = anim_data.sheet_width,
    sheet_height = anim_data.sheet_height,
    columns = anim_data.columns,
    rows = anim_data.rows,
    warnings = godot_export.name_warnings(names),
  }
  godot_export.add_warning(result, old_kept)
  return base.success(result)
end

-- Resolve "<godot_project_path>/<target_dir>" and the matching res:// dir.
local function godot_target(godot_path, target_dir)
  target_dir = (target_dir or "assets/sprites"):gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
  -- target_dir may contain "/" (e.g. "assets/sprites"); normalize so the
  -- filesystem path uses a single consistent separator. The res:// path keeps
  -- forward slashes (Godot's convention).
  local full_dir = app.fs.normalizePath(app.fs.joinPath(godot_path, target_dir))
  local res_dir = (target_dir == "") and "res://" or ("res://" .. target_dir .. "/")
  return full_dir, res_dir, target_dir
end

function godot_cmds.sync_to_godot_project(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local godot_path, e1 = base.require_string(params, "godot_project_path")
  if e1 then return e1 end

  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end
  local warning, e2 = godot_export.check_project(godot_path)
  if e2 then return e2 end
  local target_dir = base.optional_string(params, "target_dir", "assets/sprites")
  local e3 = godot_export.check_inside("target_dir", target_dir)
  if e3 then return e3 end

  local full_dir, res_dir = godot_target(godot_path, target_dir)
  opts.output_dir = full_dir
  opts.name = base.optional_string(params, "name", nil)
  opts.own_name = opts.name == nil
  opts.name = opts.name or godot_export.default_name(sprite)
  -- Pass the correct res:// texture path so the .tres references it directly.
  opts.texture_path = res_dir .. opts.name:gsub("\\", "/") .. ".png"

  local result, werr = godot_export.write(sprite, opts)
  if werr then return werr end
  result.tres_texture_path = opts.texture_path
  godot_export.add_warning(result, warning)
  return base.success(result)
end

function godot_cmds.batch_export_for_godot(params)
  local godot_path, e1 = base.require_string(params, "godot_project_path")
  if e1 then return e1 end

  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end
  if #app.sprites == 0 then return base.error_no_sprite() end
  local warning, e2 = godot_export.check_project(godot_path)
  if e2 then return e2 end
  local target_dir = base.optional_string(params, "target_dir", "assets/sprites")
  local e3 = godot_export.check_inside("target_dir", target_dir)
  if e3 then return e3 end

  local full_dir, res_dir = godot_target(godot_path, target_dir)

  -- De-duplicate output names: unsaved sprites all report filename "Sprite", so
  -- without this every unnamed sprite overwrites the same files.
  local name_of = base.file_namer()
  local exported, failed, first_error = {}, 0, nil
  for si, sprite in ipairs(app.sprites) do
    local base_name = sprite.filename:match("([^/\\]+)%.[^./\\]+$")
    if not base_name or base_name == "" then
      base_name = "sprite" .. si
    end
    local name = name_of(base_name)

    local o = {}
    for k, v in pairs(opts) do o[k] = v end
    o.output_dir = full_dir
    o.name = name
    o.own_name = true
    o.texture_path = res_dir .. name .. ".png"
    local result, werr = godot_export.write(sprite, o)
    if werr then
      failed = failed + 1
      first_error = first_error or werr
      base.shown[sprite.id] = nil
    end
    exported[#exported + 1] = {
      sprite = sprite.filename,
      name = name,
      success = result ~= nil,
      tres_path = result and result.tres_path or nil,
      png_path = result and result.png_path or nil,
      warnings = result and result.warnings or nil,
      error = werr and werr.error and werr.error.message or nil,
    }
  end
  if failed == #exported then
    if failed > 1 then
      local lines = {}
      for i, e in ipairs(exported) do lines[i] = string.format("%s: %s", e.name, e.error or "?") end
      first_error = base.error(-32603, string.format("None of the %d sprites was exported.\n%s", failed, table.concat(lines, "\n")))
    end
    return first_error
  end

  local result = { exported = exported, count = #exported - failed, failed = failed }
  if failed > 0 then godot_export.add_warning(result, string.format("%d of %d sprites failed, see their error", failed, #exported)) end
  godot_export.add_warning(result, warning)
  return base.success(result)
end

----------------------------------------------------------------------
-- Analysis Commands
----------------------------------------------------------------------
local analysis_cmds = {}

-- The picture of one frame (RGB): all visible layers, or one layer alone.
function base.frame_picture(sprite, frame_number, layer)
  if not layer then return base.render(sprite, frame_number) end
  local out = Image(ImageSpec { width = sprite.width, height = sprite.height, colorMode = ColorMode.RGB, transparentColor = 0 })
  out:clear()
  local cel = layer:cel(frame_number)
  if cel then
    local img, pos = base.cel_pixels(sprite, layer, cel, Rectangle(0, 0, sprite.width, sprite.height))
    if img then out:drawImage(base.to_rgb(sprite, img, layer, frame_number), Point(pos.x, pos.y), cel.opacity, BlendMode.NORMAL) end
  end
  return out
end

-- frame_a, frame_b (and layer) of the compare tools. Returns a, b, picture_a, picture_b, err.
function base.compare_target(sprite, params)
  local n, err = base.ints(params, { { "frame_a", { min = 1, max = #sprite.frames } }, { "frame_b", { min = 1, max = #sprite.frames } } })
  if err then return nil, nil, nil, nil, err end
  local name, layer = base.optional_string(params, "layer", nil), nil
  if name then
    layer = base.find_layer(sprite, name)
    if not layer then return nil, nil, nil, nil, base.error_layer_not_found(name) end
    if layer.isGroup then
      return nil, nil, nil, nil, base.error_invalid_params("'" .. name .. "' is a group, which has no pixels of its own. Name a layer inside it")
    end
  end
  return n.frame_a, n.frame_b, base.frame_picture(sprite, n.frame_a, layer), base.frame_picture(sprite, n.frame_b, layer), nil
end

-- Calls fn(x, y, pa, pb) for every pixel that looks different (two fully
-- transparent ones look the same whatever color they hide). Returns the number.
function base.each_difference(a, b, fn)
  local count, alpha = 0, app.pixelColor.rgbaA
  for y = 0, a.height - 1 do
    for x = 0, a.width - 1 do
      local pa, pb = a:getPixel(x, y), b:getPixel(x, y)
      if pa ~= pb and (alpha(pa) > 0 or alpha(pb) > 0) then
        count = count + 1
        if fn then fn(x, y, pa, pb) end
      end
    end
  end
  return count
end

function analysis_cmds.get_color_stats(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local scope = base.optional_string(params, "scope", "sprite")
  local found, by_hex = {}, {}
  local total_pixels = 0

  local function count_cel(layer, cel)
    local img = base.cel_pixels(sprite, layer, cel)
    local known = {}
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        local pv = img:getPixel(x, y)
        local e = known[pv]
        if e == nil then
          local c = color_util.of_pixel(sprite, pv, layer, cel.frameNumber)
          e = false
          if c.alpha > 0 then
            local hex = color_util.to_hex(c, false)
            e = by_hex[hex]
            if not e then
              e = { color = hex, count = 0 }
              by_hex[hex] = e
              found[#found + 1] = e
            end
          end
          known[pv] = e
        end
        if e then
          e.count = e.count + 1
          total_pixels = total_pixels + 1
        end
      end
    end
  end
  local function count_layer(layer)
    if layer.isGroup then
      for _, l in ipairs(layer.layers) do count_layer(l) end
    else
      for _, cel in ipairs(layer.cels) do count_cel(layer, cel) end
    end
  end

  local note
  if scope == "sprite" then
    for _, layer in ipairs(sprite.layers) do count_layer(layer) end
  elseif scope == "layer" then
    if app.layer then
      count_layer(app.layer)
      note = "Layer: " .. app.layer.name
    else
      note = "There is no active layer"
    end
  else
    local cel = app.cel
    if cel then count_cel(cel.layer, cel) else note = "There is no cel on the active layer and frame" end
  end

  base.by_use(found)
  local top = {}
  for i = 1, math.min(20, #found) do
    top[i] = { color = found[i].color, count = found[i].count, percent = found[i].count / total_pixels * 100 }
  end

  return base.success({
    unique_colors = #found,
    total_pixels = total_pixels,
    top_colors = top,
    scope = scope,
    note = note,
  })
end

function analysis_cmds.compare_frames(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  local fa, fb, img_a, img_b, e1 = base.compare_target(sprite, params)
  if e1 then return e1 end

  local diff_count = base.each_difference(img_a, img_b)
  local total = sprite.width * sprite.height

  return base.success({
    frame_a = fa,
    frame_b = fb,
    layer = base.optional_string(params, "layer", nil),
    different_pixels = diff_count,
    total_pixels = total,
    difference_percent = (diff_count / total) * 100,
    identical = diff_count == 0,
  })
end

function analysis_cmds.compare_screenshots(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  local fa, fb, img_a, img_b, e1 = base.compare_target(sprite, { frame_a = params.frame_a, frame_b = params.frame_b })
  if e1 then return e1 end

  local diff_img = Image(ImageSpec { width = sprite.width, height = sprite.height, colorMode = ColorMode.RGB, transparentColor = 0 })
  diff_img:clear()
  local pc = app.pixelColor
  local diff_count = base.each_difference(img_a, img_b, function(x, y, pa, pb)
    if pc.rgbaA(pa) == 0 then
      diff_img:putPixel(x, y, pc.rgba(0, 100, 255, 255))
    elseif pc.rgbaA(pb) == 0 then
      diff_img:putPixel(x, y, pc.rgba(0, 255, 100, 255))
    else
      diff_img:putPixel(x, y, pc.rgba(255, 50, 50, 255))
    end
  end)

  local data, e2 = base.png_bytes(diff_img)
  if e2 then return e2 end

  return base.success({
    diff_image = _G.MCP_BASE64.encode(data),
    frame_a = fa,
    frame_b = fb,
    different_pixels = diff_count,
    total_pixels = sprite.width * sprite.height,
    difference_percent = (diff_count / (sprite.width * sprite.height)) * 100,
  })
end

function analysis_cmds.find_unused_colors(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  if sprite.colorMode ~= ColorMode.INDEXED then
    return base.error(-32001,
      "find_unused_colors only works with indexed color mode sprites (this sprite is " ..
      enum_util.color_mode_name(sprite.colorMode) .. ")")
  end

  -- max_colors caps the number of unused entries returned. A default 256-colour
  -- palette on a tiny sprite otherwise returns ~255 identical entries.
  local max_colors, e1 = base.int(params, "max_colors", { min = 1, default = 64 })
  if e1 then return e1 end

  local palette = sprite.palettes[1]
  -- The transparent entry is no color one could remove.
  local used = { [sprite.transparentColor] = true }
  local function scan(img)
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do used[img:getPixel(x, y)] = true end
    end
  end
  for _, layer in ipairs(base.all_layers(sprite)) do
    if not layer.isGroup and not layer.isTilemap then
      for _, cel in ipairs(base.unique_cels(layer)) do scan(cel.image) end
    end
  end
  for _, tileset in ipairs(sprite.tilesets) do
    for i = 1, #tileset - 1 do scan(tileset:getTile(i)) end
  end

  -- Collapse duplicate palette entries by hex so a padded palette full of the
  -- same colour does not produce a wall of identical rows.
  local unused = {}
  local total_unused, distinct = 0, 0
  local seen_hex = {}
  for i = 0, #palette - 1 do
    if not used[i] then
      total_unused = total_unused + 1
      local hex = color_util.to_hex(palette:getColor(i))
      if not seen_hex[hex] then
        seen_hex[hex] = true
        distinct = distinct + 1
        if #unused < max_colors then
          unused[#unused + 1] = { index = i, color = hex }
        end
      end
    end
  end

  return base.success({
    unused_colors = unused,
    unused_count = #unused,
    total_unused = total_unused,
    truncated = distinct > #unused,
    palette_size = #palette,
    note = total_unused > distinct and string.format("%d unused entries repeat a color that is listed already", total_unused - distinct) or nil,
  })
end

function analysis_cmds.get_sprite_bounds(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local layer_name = base.optional_string(params, "layer", nil)
  local frame_num, e1 = base.int(params, "frame", { min = 1, max = #sprite.frames, optional = true })
  if e1 then return e1 end

  local layers = {}
  if layer_name then
    local l = base.find_layer(sprite, layer_name)
    if not l then return base.error_layer_not_found(layer_name) end
    layers = l.isGroup and base.all_layers(l) or { l }
  else
    -- What can be seen: not in hidden layers, not with an opacity of 0.
    local function walk(list)
      for _, l in ipairs(list) do
        if l.isVisible and (l.opacity or 255) > 0 then
          if l.isGroup then walk(l.layers) else layers[#layers + 1] = l end
        end
      end
    end
    walk(sprite.layers)
  end

  local min_x, min_y = sprite.width, sprite.height
  local max_x, max_y = -1, -1
  local outside = false
  for _, layer in ipairs(layers) do
    local cels = {}
    if not layer.isGroup then
      -- With a palette per frame the same image can look different.
      cels = frame_num and { layer:cel(frame_num) } or #sprite.palettes > 1 and layer.cels or base.unique_cels(layer)
    end
    for _, cel in ipairs(cels) do
      local img, pos = base.cel_pixels(sprite, layer, cel)
      local known = {}
      for y = 0, (not layer_name and cel.opacity == 0) and -1 or img.height - 1 do
        for x = 0, img.width - 1 do
          local pv = img:getPixel(x, y)
          local drawn = known[pv]
          if drawn == nil then
            drawn = color_util.of_pixel(sprite, pv, layer, cel.frameNumber).alpha > 0
            known[pv] = drawn
          end
          if drawn then
            local gx, gy = pos.x + x, pos.y + y
            if geometry.in_bounds(gx, gy, sprite) then
              if gx < min_x then min_x = gx end
              if gy < min_y then min_y = gy end
              if gx > max_x then max_x = gx end
              if gy > max_y then max_y = gy end
            else
              outside = true
            end
          end
        end
      end
    end
  end

  local note = outside and "There are also pixels outside the canvas, which are not counted" or nil
  if max_x < 0 then
    return base.success({ empty = true, note = note })
  end

  return base.success({
    x = min_x,
    y = min_y,
    width = max_x - min_x + 1,
    height = max_y - min_y + 1,
    empty = false,
    note = note,
  })
end

function analysis_cmds.validate_animation(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local issues = {}

  for i = 1, #sprite.frames do
    if base.render(sprite, i):isEmpty() then
      issues[#issues + 1] = {
        type = "empty_frame",
        frame = i,
        message = string.format("Frame %d has no visible content", i),
      }
    end
  end

  for _, tag in ipairs(sprite.tags) do
    local durations = {}
    for i = tag.fromFrame.frameNumber, tag.toFrame.frameNumber do
      local d = sprite.frames[i].duration
      durations[d] = (durations[d] or 0) + 1
    end
    local unique = 0
    for _ in pairs(durations) do unique = unique + 1 end
    if unique > 1 then
      issues[#issues + 1] = {
        type = "inconsistent_duration",
        tag = tag.name,
        message = string.format("Tag '%s' has %d different frame durations", tag.name, unique),
      }
    end
  end

  if #sprite.tags > 0 then
    local covered = {}
    for _, tag in ipairs(sprite.tags) do
      for i = tag.fromFrame.frameNumber, tag.toFrame.frameNumber do
        covered[i] = true
      end
    end
    for i = 1, #sprite.frames do
      if not covered[i] then
        issues[#issues + 1] = {
          type = "orphan_frame",
          frame = i,
          message = string.format("Frame %d is not covered by any animation tag", i),
        }
      end
    end
  end

  return base.success({
    valid = #issues == 0,
    issue_count = #issues,
    issues = issues,
    note = #sprite.tags == 0 and #sprite.frames > 1 and "The sprite has no animation tags, so exports will have one animation with all frames" or nil,
  })
end

----------------------------------------------------------------------
-- Editor Commands
----------------------------------------------------------------------
local editor_cmds = {}

-- A copy of a Lua value that JSON can hold. A table that contains itself makes
-- Aseprite's json.encode crash the whole program; other values it cannot hold
-- would get lost or leave the caller without an answer.
function base.for_json(v, parents, depth)
  local kind = type(v)
  if kind == "nil" or kind == "boolean" then return v end
  if kind == "string" then
    if utf8.len(v) then return v end
    return (v:gsub("[\128-\255]", "\239\191\189"))
  end
  if kind == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return tostring(v) end
    return v
  end
  if kind ~= "table" then
    local ok, text = pcall(tostring, v)
    return ok and base.for_json(text) or "<" .. kind .. ">"
  end
  parents, depth = parents or {}, (depth or 0) + 1
  if parents[v] then return "<a table that contains itself>" end
  if depth > 60 then return "<nested too deeply>" end
  parents[v] = true
  -- A list has the keys 1 to n and no others (#v alone does not tell).
  local keys, last, list = 0, 0, true
  for k in pairs(v) do
    keys = keys + 1
    if math.type(k) == "integer" and k >= 1 then last = math.max(last, k) else list = false end
  end
  local out = {}
  if list and last == keys then
    for i = 1, keys do out[i] = base.for_json(v[i], parents, depth) end
  else
    -- 1 and "1" are two keys in Lua but one in JSON: the text keeps its name.
    local others = {}
    for k, x in pairs(v) do
      local name = type(k) == "string" and base.for_json(k)
      if name and out[name] == nil then out[name] = base.for_json(x, parents, depth) else others[#others + 1] = k end
    end
    for _, k in ipairs(others) do
      local name = base.for_json(tostring(k))
      if out[name] ~= nil then name = "[" .. name .. "]" end
      while out[name] ~= nil do name = name .. "'" end
      out[name] = base.for_json(v[k], parents, depth)
    end
  end
  parents[v] = nil
  return out
end

-- Runs Undo/Redo up to `steps` times and returns how many really happened.
function base.history(sprite, params, command, left)
  local steps, err = base.int(params, "steps", { min = 1, max = 10000, default = 1 })
  if err then return nil, err end
  local done = 0
  for _ = 1, steps do
    local ok, before = pcall(function() return sprite.undoHistory[left] end)
    if ok and before and before < 1 then break end
    app.command[command]()
    done = done + 1
  end
  return done, nil
end

function editor_cmds.execute_script(params)
  local code, err = base.require_string(params, "code")
  if err then return err end

  local fn, load_err = load(code, "mcp_script", "t")
  if not fn then
    return base.error(-32603, "Lua compile error: " .. tostring(load_err))
  end

  local out = table.pack(pcall(fn))
  local result = out[2]
  if not out[1] then
    local text = base.for_json(result)
    if type(text) == "table" then text = json.encode(text) end
    return base.error(-32603, "Lua runtime error: " .. tostring(text))
  end

  while out.n > 2 and out[out.n] == nil do out.n = out.n - 1 end
  if out.n > 2 then
    local all = {}
    for i = 2, out.n do
      local v = out[i]
      if v == nil then v = "nil" elseif type(v) ~= "table" then v = tostring(v) end
      all[i - 1] = base.for_json(v)
    end
    if type(result) == "table" and all[1][1] == nil and all[1].more_results == nil then
      -- The fields of a table stay where they are for a single value.
      all[1].more_results = table.move(all, 2, #all, 1, {})
      return base.success(all[1])
    end
    return base.success({ result = all[1], results = all })
  end
  if type(result) == "table" then return base.success(base.for_json(result)) end
  if result ~= nil then
    return base.success({ result = base.for_json(tostring(result)) })
  end

  return base.success({ executed = true })
end

function editor_cmds.undo(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  local done, e1 = base.history(sprite, params, "Undo", "undoSteps")
  if e1 then return e1 end
  return base.success({ undone = done, note = done == 0 and "There was nothing to undo" or nil })
end

function editor_cmds.redo(params)
  local sprite, err = base.get_sprite()
  if err then return err end
  local done, e1 = base.history(sprite, params, "Redo", "redoSteps")
  if e1 then return e1 end
  return base.success({ redone = done, note = done == 0 and "There was nothing to redo" or nil })
end

----------------------------------------------------------------------
-- Template Commands
----------------------------------------------------------------------
local template_cmds = {}

function template_cmds.create_character_template(params)
  local size, err = base.int(params, "size", { min = 1, max = 512, default = 32 })
  if err then return err end
  local animations = params.animations

  local anim_defs
  if base.is_array(animations) and #animations > 0 then
    anim_defs = {}
    for i = 1, #animations do
      local frames, e = base.int(animations[i], "frames", { min = 1, max = 1000, default = 4 })
      if e then return base.error_invalid_params(string.format("animation %d: %s", i, e.error.message)) end
      anim_defs[i] = { name = animations[i].name or ("anim_" .. i), frames = frames }
    end
  else
    anim_defs = {
      { name = "idle", frames = 4 },
      { name = "walk", frames = 6 },
      { name = "attack", frames = 4 },
    }
  end

  local total_frames = 0
  for _, ad in ipairs(anim_defs) do
    total_frames = total_frames + ad.frames
  end
  if total_frames > 1000 then
    return base.error_invalid_params(string.format("%d frames are too many for a template (at most 1000)", total_frames))
  end

  local sprite = Sprite(size, size, ColorMode.RGB)
  if not sprite then
    return base.error(-32603, "Failed to create sprite")
  end

  app.transaction("Create Character Template", function()
    sprite.layers[1].name = "body"

    local outline_layer = sprite:newLayer()
    outline_layer.name = "outline"
    outline_layer.stackIndex = 1

    local effects_layer = sprite:newLayer()
    effects_layer.name = "effects"

    local shadow_layer = sprite:newLayer()
    shadow_layer.name = "shadow"
    shadow_layer.opacity = 128
    shadow_layer.stackIndex = 1

    for _ = 2, total_frames do
      sprite:newEmptyFrame(#sprite.frames + 1)
    end

    local frame_offset = 1
    for _, ad in ipairs(anim_defs) do
      local tag = sprite:newTag(frame_offset, frame_offset + ad.frames - 1)
      tag.name = ad.name
      frame_offset = frame_offset + ad.frames
    end

    for i = 1, #sprite.frames do
      sprite.frames[i].duration = 0.1
    end
  end)
  app.frame = 1

  local tag_info = {}
  for i, tag in ipairs(sprite.tags) do
    tag_info[i] = {
      name = tag.name,
      from_frame = tag.fromFrame.frameNumber,
      to_frame = tag.toFrame.frameNumber,
    }
  end

  return base.success({
    size = size,
    total_frames = #sprite.frames,
    layers = base.layer_names(sprite),
    animations = tag_info,
  })
end

function template_cmds.create_tileset_template(params)
  local n, err = base.ints(params, {
    { "tile_size", { min = 1, max = 4096, default = 16 } }, { "columns", { min = 1, max = 65535, default = 8 } }, { "rows", { min = 1, max = 65535, default = 8 } },
  })
  if err then return err end
  local tile_size, columns, rows = n.tile_size, n.columns, n.rows

  local width = tile_size * columns
  local height = tile_size * rows
  if width > 65535 or height > 65535 then
    return base.error_invalid_params(string.format("%d x %d tiles of %d pixels make a canvas of %dx%d, more than Aseprite can hold (65535 per side)",
      columns, rows, tile_size, width, height))
  end
  local err2 = base.check_canvas(width, height)
  if err2 then return err2 end

  local sprite = Sprite(width, height, ColorMode.RGB)
  if not sprite then
    return base.error(-32603, "Failed to create sprite")
  end

  app.transaction("Create Tileset Template", function()
    sprite.layers[1].name = "tiles"
    sprite.gridBounds = Rectangle(0, 0, tile_size, tile_size)

    local grid_layer = sprite:newLayer()
    grid_layer.name = "grid"
    base.mark_helper(grid_layer)
    grid_layer.opacity = 60

    local grid_color = app.pixelColor.rgba(255, 255, 255, 80)
    local img = Image(width, height, ColorMode.RGB)
    img:clear()
    for col = 1, columns - 1 do img:clear(Rectangle(col * tile_size, 0, 1, height), grid_color) end
    for row = 1, rows - 1 do img:clear(Rectangle(0, row * tile_size, width, 1), grid_color) end
    sprite:newCel(grid_layer, 1, img, Point(0, 0))
  end)
  app.layer = sprite.layers[1]

  return base.success({
    tile_size = tile_size,
    columns = columns,
    rows = rows,
    width = sprite.width,
    height = sprite.height,
    layers = base.layer_names(sprite),
  })
end

----------------------------------------------------------------------
-- Advanced Commands (interpolation, symmetry, ramps, preview, etc.)
----------------------------------------------------------------------
local advanced_cmds = {}

-- Helper: RGB <-> HSL conversion
local function rgb_to_hsl(r, g, b)
  r, g, b = r / 255, g / 255, b / 255
  local max_c = math.max(r, g, b)
  local min_c = math.min(r, g, b)
  local h, s, l = 0, 0, (max_c + min_c) / 2
  if max_c ~= min_c then
    local d = max_c - min_c
    s = l > 0.5 and d / (2 - max_c - min_c) or d / (max_c + min_c)
    if max_c == r then
      h = (g - b) / d + (g < b and 6 or 0)
    elseif max_c == g then
      h = (b - r) / d + 2
    else
      h = (r - g) / d + 4
    end
    h = h / 6
  end
  return h * 360, s, l
end

local function hsl_to_rgb(h, s, l)
  h = ((h % 360) + 360) % 360
  h = h / 360
  if s == 0 then
    local v = math.floor(l * 255 + 0.5)
    return v, v, v
  end
  local function hue2rgb(p, q, t)
    if t < 0 then t = t + 1 end
    if t > 1 then t = t - 1 end
    if t < 1/6 then return p + (q - p) * 6 * t end
    if t < 1/2 then return q end
    if t < 2/3 then return p + (q - p) * (2/3 - t) * 6 end
    return p
  end
  local q = l < 0.5 and l * (1 + s) or l + s - l * s
  local p = 2 * l - q
  local r = hue2rgb(p, q, h + 1/3)
  local g2 = hue2rgb(p, q, h)
  local b2 = hue2rgb(p, q, h - 1/3)
  return math.floor(r * 255 + 0.5), math.floor(g2 * 255 + 0.5), math.floor(b2 * 255 + 0.5)
end

-- 1. interpolate_frames
function advanced_cmds.interpolate_frames(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local from_frame, to_frame, e1 = base.frame_range(sprite, params, 2)
  if e1 then return e1 end
  local steps, e2 = base.int(params, "steps", { min = 1, max = 100, default = 1 })
  if e2 then return e2 end
  if (to_frame - from_frame) * steps > 1000 then
    return base.error_invalid_params(string.format("This would add %d frames (at most 1000)", (to_frame - from_frame) * steps))
  end

  local pc = app.pixelColor
  -- The colours in between, weighted by their opacity: something that fades
  -- out keeps its colour and does not get darker.
  -- oa, ob: the opacity of the two cels. The new cel gets the one in between,
  -- so the pixel only has to make up the difference.
  local function mix(a, b, t, oa, ob)
    local wa, wb = a.alpha * oa * (1 - t), b.alpha * ob * t
    local sum = wa + wb
    local between = oa * (1 - t) + ob * t
    local alpha = between > 0 and math.min(255, math.floor(sum / between + 0.5)) or 0
    if alpha == 0 then return Color { r = 0, g = 0, b = 0, a = 0 } end
    local function part(x, y) return math.floor((x * wa + y * wb) / sum + 0.5) end
    return Color { r = part(a.red, b.red), g = part(a.green, b.green), b = part(a.blue, b.blue), a = alpha }
  end
  local clear = Color { r = 0, g = 0, b = 0, a = 0 }

  local function blend(layer, cel_a, cel_b, t, oa, ob, a, b)
    local ia, ib = cel_a and cel_a.image, cel_b and cel_b.image
    local pa, pb = cel_a and cel_a.position, cel_b and cel_b.position
    local r
    if cel_a then r = Rectangle(pa.x, pa.y, ia.width, ia.height) end
    if cel_b then local q = Rectangle(pb.x, pb.y, ib.width, ib.height); r = r and r:union(q) or q end
    local out = base.new_image(sprite, r.width, r.height)
    local known = {}
    local function at(img, pos, x, y)
      if not img then return -1 end
      x, y = x - pos.x, y - pos.y
      if x < 0 or y < 0 or x >= img.width or y >= img.height then return -1 end
      return img:getPixel(x, y)
    end
    for y = r.y, r.y + r.height - 1 do
      for x = r.x, r.x + r.width - 1 do
        local va, vb = at(ia, pa, x, y), at(ib, pb, x, y)
        local row = known[va]
        if not row then row = {}; known[va] = row end
        local pv = row[vb]
        if not pv then
          local ca = va >= 0 and color_util.of_pixel(sprite, va, layer, a) or clear
          local cb = vb >= 0 and color_util.of_pixel(sprite, vb, layer, b) or clear
          -- With one cel only it fades as a whole, through its opacity.
          if not cel_a then pv = vb elseif not cel_b then pv = va
          else pv = color_util.to_pixel(sprite, mix(ca, cb, t, oa, ob), layer, a) end
          row[vb] = pv
        end
        out:putPixel(x - r.x, y - r.y, pv)
      end
    end
    return out, Point(r.x, r.y)
  end

  if sprite.colorMode == ColorMode.INDEXED and #sprite.palettes > 1 then
    return base.error_invalid_params("The palette of this indexed sprite changes from frame to frame, so there is no palette for the colors in between. Nothing was added. Change the sprite to RGB first")
  end
  local pixels, largest, where = 0, 0, ""
  for a = from_frame, to_frame - 1 do
    for _, layer in ipairs(base.all_layers(sprite)) do
      if layer.isTilemap then
        -- Each new frame gets a copy of the map: 4 bytes a cell, as for a pixel.
        local cel_a, cel_b = layer:cel(a), layer:cel(a + 1)
        local cells = math.max(cel_a and cel_a.image.width * cel_a.image.height or 0, cel_b and cel_b.image.width * cel_b.image.height or 0)
        pixels = pixels + cells * steps
        if cells > largest then
          largest = cells
          where = string.format("%d cells on layer '%s' between frames %d and %d", cells, layer.name, a, a + 1)
        end
      elseif not layer.isGroup then
        local cel_a, cel_b = layer:cel(a), layer:cel(a + 1)
        local r = cel_a and cel_b and cel_a.bounds:union(cel_b.bounds) or cel_a and cel_a.bounds or cel_b and cel_b.bounds
        if r then
          if r.width > 65535 or r.height > 65535 then
            return base.error_invalid_params(string.format("The cels on layer '%s' in frames %d and %d lie too far apart: a picture over both would have %dx%d pixels, and 65535 is the most. Nothing was added",
              layer.name, a, a + 1, r.width, r.height))
          end
          pixels = pixels + r.width * r.height * steps
          if r.width * r.height > largest then
            largest = r.width * r.height
            where = string.format("%dx%d on layer '%s' between frames %d and %d", r.width, r.height, layer.name, a, a + 1)
          end
        end
      end
    end
  end
  if pixels > base.MAX_PIXELS then
    return base.error_invalid_params(string.format("The new frames would have %.0f million pixels, which is too many (the largest picture: %s). Nothing was added. Use fewer steps or frames",
      pixels / 1e6, where))
  end

  local frames_added, tilemaps = 0, false
  app.transaction("Interpolate Frames", function()
    -- From the back, so that the numbers of the frames before stay as they are.
    for a = to_frame - 1, from_frame, -1 do
      for _ = 1, steps do
        sprite:newEmptyFrame(a + 1)
        frames_added = frames_added + 1
      end
      local b = a + steps + 1
      for _, layer in ipairs(base.all_layers(sprite)) do
        local cel_a = not layer.isGroup and layer:cel(a) or nil
        local cel_b = not layer.isGroup and layer:cel(b) or nil
        if cel_a or cel_b then
          for s = 1, steps do
            local t = s / (steps + 1)
            if layer.isTilemap then
              -- Tile numbers have nothing in between: keep the nearer frame.
              tilemaps = true
              local near = cel_a
              if t > 0.5 then near = cel_b end
              if near then sprite:newCel(layer, a + s, near.image, near.position).opacity = near.opacity end
            else
              local oa, ob = cel_a and cel_a.opacity or 0, cel_b and cel_b.opacity or 0
              local img, pos = blend(layer, cel_a, cel_b, t, oa, ob, a, b)
              local cel = sprite:newCel(layer, a + s, img, pos)
              if not layer.isBackground then cel.opacity = math.floor(oa + (ob - oa) * t + 0.5) end
            end
          end
        end
      end
    end
  end)

  local notes = {}
  if tilemaps then notes[1] = "Tilemap layers were copied from the nearer frame, because tiles cannot be mixed" end
  if sprite.colorMode == ColorMode.INDEXED then
    notes[#notes + 1] = "Colors in between were set to the nearest one in the palette of this indexed sprite"
  end
  return base.success({
    frames_added = frames_added,
    total_frames = #sprite.frames,
    note = #notes > 0 and table.concat(notes, ". ") or nil,
  })
end

-- 2. draw_symmetry
function advanced_cmds.draw_symmetry(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local pixels = params.pixels
  if not base.is_array(pixels) or #pixels == 0 then
    return base.error_invalid_params("Missing required parameter: pixels (array of {x,y,color})")
  end

  local mode = base.optional_string(params, "mode", "horizontal")
  local layer, frame, e1 = base.pixel_target(sprite, params)
  if e1 then return e1 end

  -- Where a pixel at v lands: the axis lies on the edge in front of the pixel
  -- with its number; x.5 is the middle of a pixel. The default is the middle of
  -- the canvas, also for an odd size.
  local axis = params.axis
  if axis ~= nil and (type(axis) ~= "number" or axis ~= axis or math.abs(axis) > 65535) then
    return base.error_invalid_params("axis must be a number from -65535 to 65535, got " .. base.show(axis))
  end
  local sum_x = axis and math.floor(2 * axis + 0.5) or sprite.width
  local sum_y = axis and math.floor(2 * axis + 0.5) or sprite.height

  -- Every target point (source + mirrors) inside the canvas, once.
  local writes, order, outside, known = {}, {}, 0, {}
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  local function add_write(x, y, pv)
    if not geometry.in_bounds(x, y, sprite) then outside = outside + 1 return end
    local key = y * sprite.width + x
    if not writes[key] then order[#order + 1] = key end
    writes[key] = { x, y, pv }
    minx, miny, maxx, maxy = math.min(minx, x), math.min(miny, y), math.max(maxx, x), math.max(maxy, y)
  end
  for i = 1, #pixels do
    local p = pixels[i]
    local n, e = base.ints(p, { { "x", coord = true }, { "y", coord = true } })
    if e then return base.error_invalid_params(string.format("pixel %d: %s", i, e.error.message)) end
    local pv = known[p.color]
    if not pv then
      local c, e2 = base.color(p, "color")
      if e2 then return base.error_invalid_params(string.format("pixel %d: %s", i, e2.error.message)) end
      pv = color_util.to_pixel(sprite, c, layer)
      known[p.color] = pv
    end
    local mx, my = sum_x - n.x - 1, sum_y - n.y - 1
    if mode == "both" then add_write(mx, my, pv) end
    if mode == "horizontal" or mode == "both" then add_write(mx, n.y, pv) end
    if mode == "vertical" or mode == "both" then add_write(n.x, my, pv) end
    add_write(n.x, n.y, pv)
  end
  if #order == 0 then
    return base.error_invalid_params(string.format("All pixels and their mirror images are outside the canvas (%dx%d)", sprite.width, sprite.height))
  end

  base.edit_cel(sprite, layer, frame.frameNumber, Rectangle(minx, miny, maxx - minx + 1, maxy - miny + 1), "Draw Symmetry", function(img, ox, oy)
    for _, key in ipairs(order) do
      local w = writes[key]
      img:putPixel(w[1] - ox, w[2] - oy, w[3])
    end
  end)

  return base.success({ pixels_drawn = #order, pixels_outside_canvas = outside > 0 and outside or nil })
end

-- 3. generate_color_ramp
function advanced_cmds.generate_color_ramp(params)
  local bc, e1 = base.color(params, "base_color")
  if e1 then return e1 end
  local total, e2 = base.int(params, "steps", { min = 2, max = 256, default = 5 })
  if e2 then return e2 end
  local hue_shift = base.optional_number(params, "hue_shift", 0)
  local set_pal = base.optional_bool(params, "set_palette", false)
  local sprite = app.sprite
  if set_pal and not sprite then return base.error_no_sprite() end

  local bh, bs_val, bl = rgb_to_hsl(bc.red, bc.green, bc.blue)

  local colors = {}
  -- `steps` is the total number of colours returned (shadow side + base +
  -- highlight side), so the count matches the requested value.
  for i = 0, total - 1 do
    local frac = i / (total - 1)
    local l_val, h_val

    if frac < 0.5 then
      -- shadow side: darker, shift hue toward blue/purple
      local shadow_t = frac / 0.5
      l_val = bl * shadow_t * 0.5 + bl * 0.1 * (1 - shadow_t)
      h_val = bh + hue_shift * (1 - shadow_t) * (-1)
    elseif frac > 0.5 then
      -- highlight side: brighter, shift hue toward yellow
      local hi_t = (frac - 0.5) / 0.5
      l_val = bl + (1 - bl) * hi_t * 0.85
      h_val = bh + hue_shift * hi_t
    else
      l_val = bl
      h_val = bh
    end

    local r, g, b = hsl_to_rgb(h_val, bs_val, math.max(0, math.min(1, l_val)))
    local hex = string.format("#%02X%02X%02X", r, g, b)
    colors[#colors + 1] = hex
  end

  if set_pal then
    local list = {}
    for i, hex in ipairs(colors) do list[i] = color_util.parse(hex) end
    base.set_palette(sprite, list, "Set Color Ramp Palette")
  end

  return base.success({
    colors = colors,
    count = #colors,
    note = set_pal and base.index_note(sprite) or nil,
  })
end

-- 4. get_animation_preview
function advanced_cmds.get_animation_preview(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local scale = base.optional_number(params, "scale", 1)
  if not (scale > 0 and scale <= 64) then return base.error_invalid_params("scale must be above 0 and at most 64, got " .. base.show(scale)) end
  local max_frames, e1 = base.int(params, "max_frames", { min = 1, default = 30 })
  if e1 then return e1 end

  local frame_count = math.min(#sprite.frames, max_frames)
  local scaled_w = math.max(1, math.floor(sprite.width * scale))
  local scaled_h = math.max(1, math.floor(sprite.height * scale))
  local strip_w = scaled_w * frame_count
  if strip_w > 65535 or scaled_h > 65535 or strip_w * scaled_h > 64 * 1024 * 1024 then
    return base.error_invalid_params(string.format("The preview would be %dx%d pixels. Use a smaller scale or max_frames", strip_w, scaled_h))
  end

  local strip = Image(ImageSpec { width = strip_w, height = scaled_h, colorMode = ColorMode.RGB, transparentColor = 0 })
  strip:clear()
  local frame_meta = {}
  for i = 1, frame_count do
    local flat = base.render(sprite, i)
    if scaled_w ~= flat.width or scaled_h ~= flat.height then flat:resize(scaled_w, scaled_h) end
    strip:drawImage(flat, Point((i - 1) * scaled_w, 0), 255, BlendMode.SRC)
    frame_meta[i] = { index = i, duration_ms = base.ms(sprite.frames[i]) }
  end

  local data, e2 = base.png_bytes(strip)
  if e2 then return e2 end

  return base.success({
    image = _G.MCP_BASE64.encode(data),
    frame_count = frame_count,
    total_frames = #sprite.frames,
    frame_width = scaled_w,
    frame_height = scaled_h,
    strip_width = strip_w,
    frames = frame_meta,
    note = frame_count < #sprite.frames and string.format("Only the first %d of %d frames are shown; raise max_frames for more", frame_count, #sprite.frames) or nil,
  })
end

function base.slices_note(sprite)
  local n = #sprite.slices
  return string.format("%d slice%s kept the old place on the canvas and may not fit the picture now. Check with get_slices", n, n > 1 and "s" or "")
end

-- 5. flip_sprite
function advanced_cmds.flip_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local direction, e1 = base.require_string(params, "direction")
  if e1 then return e1 end
  local scope = base.optional_string(params, "scope", "sprite")

  if direction ~= "horizontal" and direction ~= "vertical" then
    return base.error_invalid_params("direction must be 'horizontal' or 'vertical'")
  end

  -- "cel" turns the cel round where it is; "frame" and "sprite" mirror the
  -- whole canvas.
  local cels = {}
  if scope == "cel" then
    if not app.cel then return base.error(-32001, "There is no cel on the active layer and frame") end
    cels = { app.cel }
  else
    for _, layer in ipairs(base.all_layers(sprite)) do
      if not layer.isGroup then
        if scope == "frame" then cels[#cels + 1] = layer:cel(app.frame.frameNumber)
        else for _, c in ipairs(base.unique_cels(layer)) do cels[#cels + 1] = c end end
      end
    end
  end
  if #cels == 0 then return base.error(-32001, "There is nothing to flip") end
  if scope ~= "cel" then
    for _, cel in ipairs(cels) do
      local b = cel.bounds
      local at = direction == "horizontal" and sprite.width - b.x - b.width or sprite.height - b.y - b.height
      if not cel.layer.isBackground and (at < base.CEL_RANGE.min or at > base.CEL_RANGE.max) then
        return base.error_invalid_params(string.format("This would move the cel of '%s' in frame %d to %d, and an .aseprite file only holds positions from %d to %d. Nothing was flipped",
          cel.layer.name, cel.frameNumber, at, base.CEL_RANGE.min, base.CEL_RANGE.max))
      end
    end
  end

  local left_out = 0
  app.transaction("Flip " .. scope .. " " .. direction, function()
    for _, cel in ipairs(cels) do
      if not base.flip_cel(sprite, cel, direction, scope == "cel") then left_out = left_out + 1
      elseif scope ~= "sprite" then base.touch(cel) end
    end
  end)
  if left_out == #cels then
    return base.error_invalid_params("Nothing was flipped: the tilemap does not fit its tile grid on the other side of the canvas")
  end

  local answer = {
    direction = direction, scope = scope, cels_flipped = #cels - left_out,
    note = left_out > 0 and string.format("%d tilemap cels were left out: they do not fit their tile grid on the other side of the canvas", left_out) or nil,
  }
  if scope == "sprite" and #sprite.slices > 0 then base.add_note(answer, base.slices_note(sprite)) end
  return base.success(answer)
end

-- 6. rotate_sprite
function advanced_cmds.rotate_sprite(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local angle, e1 = base.require_number(params, "angle")
  if e1 then return e1 end

  if angle ~= 90 and angle ~= 180 and angle ~= 270 then
    return base.error_invalid_params("angle must be 90, 180, or 270")
  end
  for _, layer in ipairs(base.all_layers(sprite)) do
    if layer.isTilemap and #layer.cels > 0 then
      return base.error_invalid_params("'" .. layer.name .. "' is a tilemap layer, whose tiles cannot be rotated. Nothing was changed")
    end
  end

  local w, h = sprite.width, sprite.height
  local turned = math.tointeger(angle)
  for _, cel in ipairs(sprite.cels) do
    local b = cel.bounds
    local left, below = w - b.x - b.width, h - b.y - b.height
    local x = turned == 90 and below or turned == 180 and left or b.y
    local y = turned == 90 and b.x or turned == 180 and below or left
    if not cel.layer.isBackground and (math.min(x, y) < base.CEL_RANGE.min or math.max(x, y) > base.CEL_RANGE.max) then
      return base.error_invalid_params(string.format("This would move the cel of '%s' in frame %d to %d,%d, and an .aseprite file only holds positions from %d to %d. Nothing was rotated",
        cel.layer.name, cel.frameNumber, x, y, base.CEL_RANGE.min, base.CEL_RANGE.max))
    end
  end
  app.command.Rotate { ui = false, target = "canvas", angle = turned == 270 and "-90" or tostring(turned) }
  if turned ~= 180 and (sprite.width ~= h or sprite.height ~= w) then
    return base.error(-32603, "Aseprite did not rotate the sprite")
  end

  return base.success({
    angle = angle,
    new_width = sprite.width,
    new_height = sprite.height,
    note = #sprite.slices > 0 and base.slices_note(sprite) or nil,
  })
end

-- 7. shift_cel
function advanced_cmds.shift_cel(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local n, e1 = base.ints(params, { { "dx", { min = -65535, max = 65535 } }, { "dy", { min = -65535, max = 65535 } } })
  if e1 then return e1 end
  local wrap = base.optional_bool(params, "wrap", false)

  local layer, frame, e2 = base.pixel_target(sprite, params)
  if e2 then return e2 end

  local cel = layer:cel(frame.frameNumber)
  if not cel then
    return base.error(-32000, "No cel at this layer/frame")
  end

  if not wrap and not layer.isBackground then
    local x, y = cel.position.x + n.dx, cel.position.y + n.dy
    local lo, hi = base.CEL_RANGE.min, base.CEL_RANGE.max
    if x < lo or x > hi or y < lo or y > hi then
      return base.error_invalid_params(string.format("This would move the cel to %d,%d, and an .aseprite file only holds positions from %d to %d. Nothing was moved", x, y, lo, hi))
    end
  end

  local w, h = sprite.width, sprite.height
  local note
  app.transaction("Shift Cel", function()
    if not wrap and not layer.isBackground then
      -- The cel moves; what leaves the canvas is hidden, not lost.
      cel.position = Point(cel.position.x + n.dx, cel.position.y + n.dy)
      return
    end
    -- The part of the cel that is on the canvas.
    local function visible()
      local old = base.new_image(sprite, w, h)
      old:drawImage(cel.image, cel.position, 255, BlendMode.SRC)
      return old
    end
    local img, ox, oy
    if wrap then
      local content = cel.image:shrinkBounds()
      if not content.isEmpty then
        local pic, px, py
        if content.width <= w and content.height <= h then
          -- Also what hangs over the edge now goes round to the other side.
          pic = Image(cel.image, content)
          px, py = cel.position.x + content.x, cel.position.y + content.y
        else
          pic, px, py = visible(), 0, 0
          note = "The cel was larger than the canvas: only the part that was visible went round, the rest is gone (undo brings it back)"
        end
        local x, y = (px + n.dx) % w, (py + n.dy) % h
        -- As large as needed: the whole width only when the picture is split.
        local iw, ih
        ox, iw = math.min(x, base.CEL_RANGE.max), pic.width
        if layer.isBackground or x + iw > w then ox, iw = 0, w else iw = x + iw - ox end
        oy, ih = math.min(y, base.CEL_RANGE.max), pic.height
        if layer.isBackground or y + ih > h then oy, ih = 0, h else ih = y + ih - oy end
        img = base.new_image(sprite, iw, ih)
        for _, at in ipairs { Point(x, y), Point(x - w, y), Point(x, y - h), Point(x - w, y - h) } do
          -- Not SRC: the clear rest of one copy must not wipe out another.
          img:drawImage(pic, Point(at.x - ox, at.y - oy), 255, BlendMode.NORMAL)
        end
      end
    else
      ox, oy, img = 0, 0, base.new_image(sprite, w, h)
      img:clear(color_util.to_pixel(sprite, app.bgColor, layer))
      img:drawImage(visible(), Point(n.dx, n.dy), 255, BlendMode.SRC)
    end
    if not img then return end -- nothing to see in it
    cel.image = img
    if cel.position.x ~= ox or cel.position.y ~= oy then cel.position = Point(ox, oy) end
  end)
  base.touch(cel)

  return base.success({ dx = n.dx, dy = n.dy, wrap = wrap, note = note })
end

-- 8. apply_dither
function advanced_cmds.apply_dither(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local ca, e1 = base.color(params, "color_a")
  if e1 then return e1 end
  local cb, e2 = base.color(params, "color_b")
  if e2 then return e2 end
  local pattern = base.optional_string(params, "pattern", "checker")
  local n, e3 = base.ints(params, { { "x", coord = true }, { "y", coord = true }, { "width", { min = 1, max = 65535 } }, { "height", { min = 1, max = 65535 } } })
  if e3 then return e3 end
  local layer, frame, e4 = base.pixel_target(sprite, params)
  if e4 then return e4 end
  local area = geometry.clamp_rect(Rectangle(n.x, n.y, n.width, n.height), sprite)
  if area.width < 1 or area.height < 1 then
    return base.error_invalid_params(string.format("This area is completely outside the canvas (%dx%d)", sprite.width, sprite.height))
  end

  local pv_a = color_util.to_pixel(sprite, ca, layer)
  local pv_b = color_util.to_pixel(sprite, cb, layer)

  -- Bayer matrices
  local bayer2 = { {0, 2}, {3, 1} }
  local bayer4 = {
    { 0, 8, 2, 10},
    {12, 4, 14, 6},
    { 3, 11, 1, 9},
    {15, 7, 13, 5},
  }

  base.edit_cel(sprite, layer, frame.frameNumber, area, "Apply Dither", function(img, ox, oy)
    for py = area.y, area.y + area.height - 1 do
      for px = area.x, area.x + area.width - 1 do
        local use_a = true

        if pattern == "checker" then
          use_a = ((px + py) % 2 == 0)
        elseif pattern == "bayer2" then
          use_a = (bayer2[py % 2 + 1][px % 2 + 1] < 2)
        elseif pattern == "bayer4" then
          use_a = (bayer4[py % 4 + 1][px % 4 + 1] < 8)
        elseif pattern == "horizontal" then
          use_a = (py % 2 == 0)
        elseif pattern == "vertical" then
          use_a = (px % 2 == 0)
        end
        img:putPixel(px - ox, py - oy, use_a and pv_a or pv_b)
      end
    end
  end)

  return base.success({
    pattern = pattern,
    area = { x = area.x, y = area.y, width = area.width, height = area.height },
    drawn_color_a = color_util.drawn_as(sprite, ca, layer),
    drawn_color_b = color_util.drawn_as(sprite, cb, layer),
  })
end

-- 9. load_reference_image
function advanced_cmds.load_reference_image(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local path, e1 = base.require_string(params, "path")
  if e1 then return e1 end
  local opacity, e2 = base.int(params, "opacity", { min = 0, max = 255, default = 128 })
  if e2 then return e2 end
  local name = base.optional_string(params, "name", "Reference")

  local rgb, e3 = base.load_rgb(path)
  if e3 then return e3 end

  local old_layer = app.layer
  app.transaction("Load Reference Image", function()
    local ref_layer = sprite:newLayer()
    ref_layer.name = name
    base.mark_helper(ref_layer)
    ref_layer.opacity = opacity
    sprite:newCel(ref_layer, 1, base.from_rgb(sprite, rgb, ref_layer, 1), Point(0, 0))
    ref_layer.isEditable = false
    ref_layer.stackIndex = sprite.layers[1].isBackground and 2 or 1
  end)
  -- What is drawn next without a layer name belongs on the art, not on the reference.
  if old_layer then app.layer = old_layer end

  return base.success({
    layer_name = name,
    image_width = rgb.width,
    image_height = rgb.height,
    note = #sprite.frames > 1 and "The picture is on frame 1 only" or nil,
  })
end

-- 10. generate_animation_player_tres
function advanced_cmds.generate_animation_player_tres(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local _, e1 = base.require_string(params, "texture_path")
  if e1 then return e1 end
  local output_path, e2 = base.require_string(params, "output_path")
  if e2 then return e2 end
  local property_path = base.optional_string(params, "property_path", "frame")

  local animations = {}
  if #sprite.tags > 0 then
    for _, tag in ipairs(sprite.tags) do
      animations[#animations + 1] = {
        name = tag.name,
        -- Reverse and ping-pong are written out, as in the SpriteFrames export.
        frames = godot_export.frame_sequence(tag.fromFrame.frameNumber, tag.toFrame.frameNumber, enum_util.ani_dir_name(tag.aniDir)),
        loop = (tag.repeats == 0),
      }
    end
  else
    animations[1] = { name = "default", frames = godot_export.frame_sequence(1, #sprite.frames, "forward"), loop = true }
  end
  local quote = godot_export.quote

  -- Build .tres content. The tracks animate ".:frame", so the Texture2D is
  -- never referenced — the ext_resource is dropped (texture_path is accepted
  -- for backward compatibility but intentionally unused).
  local lines = {}
  -- load_steps = N sub_resources + 1 (the resource itself)
  lines[#lines + 1] = string.format('[gd_resource type="AnimationLibrary" load_steps=%d format=3]', #animations + 1)
  lines[#lines + 1] = ""

  local anim_names, data_entries = {}, {}
  for ai, anim in ipairs(animations) do
    local res_id = tostring(ai + 1)
    local times, values, transitions = {}, {}, {}
    local t = 0
    for _, fi in ipairs(anim.frames) do
      times[#times + 1] = string.format("%.3f", t)
      values[#values + 1] = tostring(fi - 1)
      transitions[#transitions + 1] = "1.0"
      t = t + sprite.frames[fi].duration
    end
    lines[#lines + 1] = string.format('[sub_resource type="Animation" id="%s"]', res_id)
    lines[#lines + 1] = 'resource_name = "' .. quote(anim.name) .. '"'
    lines[#lines + 1] = string.format('length = %.3f', t)
    if anim.loop then
      lines[#lines + 1] = 'loop_mode = 1'
    end

    lines[#lines + 1] = 'tracks/0/type = "value"'
    lines[#lines + 1] = 'tracks/0/path = NodePath(".:' .. quote(property_path) .. '")'
    lines[#lines + 1] = 'tracks/0/interp = 1'
    lines[#lines + 1] = string.format('tracks/0/keys = {"times": PackedFloat32Array(%s), "transitions": PackedFloat32Array(%s), "update": 1, "values": [%s]}',
      table.concat(times, ", "),
      table.concat(transitions, ", "),
      table.concat(values, ", "))
    lines[#lines + 1] = ""

    anim_names[#anim_names + 1] = anim.name
    data_entries[#data_entries + 1] = '&"' .. quote(anim.name) .. '": SubResource("' .. res_id .. '")'
  end

  -- Emit a SINGLE merged _data dictionary. The previous code wrote one
  -- `_data = {...}` line per animation; the parser applies them in order, so
  -- only the last animation survived.
  lines[#lines + 1] = '[resource]'
  lines[#lines + 1] = '_data = {' .. table.concat(data_entries, ", ") .. '}'

  local content = table.concat(lines, "\n") .. "\n"

  if not base.optional_bool(params, "overwrite", false) then
    local why = godot_export.foreign_library(output_path, anim_names, property_path)
    if why then return godot_export.wont_replace(output_path, why) end
  end
  local ok, werr = base.write_text_file(output_path, content)
  if not ok then return werr end

  return base.success({
    output_path = output_path,
    animations = anim_names,
    warnings = godot_export.name_warnings(anim_names),
  })
end

-- 11. define_autotile_rules
function advanced_cmds.define_autotile_rules(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local tile_size, e1 = base.int(params, "tile_size", { min = 1, max = math.min(sprite.width, sprite.height),
    hint = string.format("The sprite is %dx%d", sprite.width, sprite.height) })
  if e1 then return e1 end
  local tile_type, e2 = base.require_string(params, "type")
  if e2 then return e2 end

  if tile_type ~= "blob47" and tile_type ~= "minimal16" and tile_type ~= "wang" then
    return base.error_invalid_params("type must be 'blob47', 'minimal16', or 'wang'")
  end

  local cols = math.floor(sprite.width / tile_size)
  local rows = math.floor(sprite.height / tile_size)
  local tile_count = cols * rows

  -- One rule per tile of the set (47 for blob, else 16), in reading order.
  local wanted = tile_type == "blob47" and 47 or 16
  local rules = {}
  for i = 0, math.min(tile_count, wanted) - 1 do
    rules[#rules + 1] = {
      index = i,
      col = i % cols,
      row = math.floor(i / cols),
      bitmask = tile_type ~= "wang" and i or nil,
      edge_mask = tile_type == "wang" and i or nil,
    }
  end

  -- Store as sprite user data (JSON in sprite.data)
  local metadata = {
    autotile_type = tile_type,
    tile_size = tile_size,
    columns = cols,
    rows = rows,
    tile_count = tile_count,
    rules = rules,
  }
  local metadata_json = json.encode(metadata)

  -- The user data is one text: anything else in it is lost, so hand it back.
  local old = sprite.data
  if old == "" then old = nil end
  if old then
    local ok, decoded = pcall(json.decode, old)
    if ok and decoded ~= nil and type(decoded) ~= "string" and type(decoded) ~= "number" then
      local ok2, kind = pcall(function() return decoded.autotile_type end)
      if ok2 and kind ~= nil then old = nil end
    end
  end

  app.transaction("Define Autotile Rules", function()
    sprite.data = metadata_json
  end)

  return base.success({
    type = tile_type,
    tile_count = tile_count,
    tile_size = tile_size,
    rule_count = #rules,
    replaced_user_data = old,
    note = #rules < wanted and string.format("The sprite has only %d tiles, but %s needs %d", tile_count, tile_type, wanted) or nil,
  })
end

-- Read back the autotile rules stored by define_autotile_rules. Without this
-- the rules were write-only (persisted to sprite.data but consumed by nothing).
function advanced_cmds.get_autotile_rules(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  if not sprite.data or sprite.data == "" then
    return base.success({ defined = false })
  end
  local ok_dec, decoded = pcall(function() return json.decode(sprite.data) end)
  if not ok_dec or decoded == nil or decoded.autotile_type == nil then
    return base.success({ defined = false })
  end

  -- Rebuild rules as plain Lua tables: json.decode returns userdata, and
  -- re-encoding nested userdata in the response silently yields null.
  local rules = {}
  if base.is_array(decoded.rules) then
    for i = 1, #decoded.rules do
      local r = decoded.rules[i]
      rules[#rules + 1] = {
        index = base.to_int(r.index),
        col = base.to_int(r.col),
        row = base.to_int(r.row),
        bitmask = r.bitmask ~= nil and base.to_int(r.bitmask) or nil,
        edge_mask = r.edge_mask ~= nil and base.to_int(r.edge_mask) or nil,
      }
    end
  end

  return base.success({
    defined = true,
    autotile_type = decoded.autotile_type,
    tile_size = base.to_int(decoded.tile_size),
    columns = base.to_int(decoded.columns),
    rows = base.to_int(decoded.rows),
    tile_count = base.to_int(decoded.tile_count),
    rules = rules,
  })
end

-- 12. set_lospec_palette
function advanced_cmds.set_lospec_palette(params)
  local sprite, err = base.get_sprite()
  if err then return err end

  local name, e1 = base.require_string(params, "name")
  if e1 then return e1 end

  local palettes = {
    ["pico-8"] = {
      "#000000", "#1D2B53", "#7E2553", "#008751",
      "#AB5236", "#5F574F", "#C2C3C7", "#FFF1E8",
      "#FF004D", "#FFA300", "#FFEC27", "#00E436",
      "#29ADFF", "#83769C", "#FF77A8", "#FFCCAA",
    },
    ["endesga-32"] = {
      "#BE4A2F", "#D77643", "#EAD4AA", "#E4A672",
      "#B86F50", "#733E39", "#3E2731", "#A22633",
      "#E43B44", "#F77622", "#FEAE34", "#FEE761",
      "#63C74D", "#3E8948", "#265C42", "#193C3E",
      "#124E89", "#0099DB", "#2CE8F5", "#FFFFFF",
      "#C0CBDC", "#8B9BB4", "#5A6988", "#3A4466",
      "#262B44", "#181425", "#FF0044", "#68386C",
      "#B55088", "#F6757A", "#E8B796", "#C28569",
    },
    ["arne-16"] = {
      "#000000", "#493C2B", "#BE2633", "#E06F8B",
      "#9D9D9D", "#A46422", "#EB8931", "#F7E26B",
      "#FFFFFF", "#1B2632", "#2F484E", "#44891A",
      "#A3CE27", "#005784", "#31A2F2", "#B2DCEF",
    },
    ["sweetie-16"] = {
      "#1A1C2C", "#5D275D", "#B13E53", "#EF7D57",
      "#FFCD75", "#A7F070", "#38B764", "#257179",
      "#29366F", "#3B5DC9", "#41A6F6", "#73EFF7",
      "#F4F4F4", "#94B0C2", "#566C86", "#333C57",
    },
    ["resurrect-64"] = {
      "#2E222F", "#3E3546", "#625565", "#966C6C",
      "#AB947A", "#694F62", "#7F708A", "#9BABB2",
      "#C7DCD0", "#FFFFFF", "#6E2727", "#B33831",
      "#EA4F36", "#F57D4A", "#AE2334", "#E83B3B",
      "#FB6B1D", "#F79617", "#F9C22B", "#7A3045",
      "#9E4539", "#CD683D", "#E6904E", "#FBB954",
      "#4C3E24", "#676633", "#A2A947", "#D5E04B",
      "#FBFF86", "#165A4C", "#239063", "#1EBC73",
      "#91DB69", "#CDDF6C", "#313638", "#374E4A",
      "#547E64", "#92A984", "#B2BA90", "#0B5E65",
      "#0B8A8F", "#0EAF9B", "#30E1B9", "#8FF8E2",
      "#323353", "#484A77", "#4D65B4", "#4D9BE6",
      "#8FD3FF", "#45293F", "#6B3E75", "#905EA9",
      "#A884F3", "#EAADED", "#753C54", "#A24B6F",
      "#CF657F", "#ED8099", "#831C5D", "#C32454",
      "#F04F78", "#F68181", "#FCA790", "#FDCBB0",
    },
    ["apollo"] = {
      "#172038", "#253A5E", "#3C5E8B", "#4F8FBA",
      "#73BED3", "#A4DDDB", "#19332D", "#25562E",
      "#468232", "#75A743", "#A8CA58", "#D0DA91",
      "#4D2B32", "#7A4841", "#AD7757", "#C09473",
      "#D7B594", "#E7D5B3", "#341C27", "#602C2C",
      "#884B2B", "#BE772B", "#DE9E41", "#E8C170",
      "#241527", "#411D31", "#752438", "#A53030",
      "#CF573C", "#DA863E", "#1E1D39", "#402751",
      "#7A367B", "#A23E8C", "#C65197", "#DF84A5",
      "#090A14", "#10141F", "#151D28", "#202E37",
      "#394A50", "#577277", "#819796", "#A8B5B2",
      "#C7CFCC", "#EBEDE9",
    },
    ["island-joy-16"] = {
      "#FFFFFF", "#6DF7C1", "#11ADC1", "#606C81",
      "#1E8875", "#5BB361", "#A1E55A", "#F7E476",
      "#F99252", "#CB4D68", "#6A3771", "#C92464",
      "#F48CB6", "#F7B69E", "#9B9C82", "#393457",
    },
    ["slso8"] = {
      "#0D2B45", "#203C56", "#544E68", "#8D697A",
      "#D08159", "#FFAA5E", "#FFD4A3", "#FFECD6",
    },
    ["na16"] = {
      "#8C8FAE", "#584563", "#3E2137", "#9A6348",
      "#D79B7D", "#F5EDBA", "#C0C741", "#647D34",
      "#E4943A", "#9D303B", "#D26471", "#70377F",
      "#7EC4C1", "#34859D", "#17434B", "#1F0E1C",
    },
    ["crimson"] = {
      "#1A1C2C", "#572956", "#B14156", "#EE7B58",
      "#FFD079", "#A0F072", "#38B86E", "#276E7B",
      "#29366F", "#405BD0", "#4FA4F7", "#86ECF8",
      "#F4F4F4", "#93B6C1", "#557185", "#324056",
    },
  }

  local pal_colors = palettes[name]
  if not pal_colors then
    local available = {}
    for k, _ in pairs(palettes) do
      available[#available + 1] = k
    end
    table.sort(available)
    return base.error_invalid_params("Unknown palette: " .. name .. ". Available: " .. table.concat(available, ", "))
  end

  local list = {}
  for i, hex in ipairs(pal_colors) do list[i] = color_util.parse(hex) end
  base.set_palette(sprite, list, "Set Lospec Palette: " .. name)

  return base.success({
    name = name,
    size = #pal_colors,
    colors = pal_colors,
    note = base.index_note(sprite),
  })
end

-- 13. copy_between_sprites
function advanced_cmds.copy_between_sprites(params)
  local src_layer_name, e3 = base.require_string(params, "source_layer")
  if e3 then return e3 end
  local tgt_layer_name = base.optional_string(params, "target_layer", nil) or src_layer_name

  -- Prefer stable ids (source_id/target_id); fall back to filenames.
  local src_sprite, s_err = base.resolve_sprite({ id = params.source_id, filename = params.source_filename })
  if s_err then s_err.error.message = "source: " .. s_err.error.message return s_err end
  local tgt_sprite, t_err = base.resolve_sprite({ id = params.target_id, filename = params.target_filename })
  if t_err then t_err.error.message = "target: " .. t_err.error.message return t_err end

  -- Find source layer
  local src_layer = base.find_layer(src_sprite, src_layer_name)
  if not src_layer then
    return base.error_layer_not_found(src_layer_name)
  end
  if src_layer.isGroup then return base.check_pixel_layer(src_layer) end
  local frame_num, e4 = base.int(params, "frame", { min = 1, max = #src_sprite.frames, default = 1 })
  if e4 then return e4 end

  local src_cel = src_layer:cel(frame_num)
  if not src_cel then
    return base.error(-32000, "No cel at source layer/frame")
  end
  local tgt_layer = base.find_layer(tgt_sprite, tgt_layer_name)
  if tgt_layer then
    local e5 = base.check_pixel_layer(tgt_layer)
    if e5 then return e5 end
  end

  -- The picture in the target's own colours: the same index or pixel value
  -- means something else in another colour mode or with another palette.
  local img, pos = base.cel_pixels(src_sprite, src_layer, src_cel)
  if img.width > 65535 or img.height > 65535 then
    return base.error_invalid_params(string.format("Nothing was copied: the tilemap makes a picture of %dx%d pixels, and 65535 is the most a cel can have", img.width, img.height))
  end
  local alike = src_sprite.colorMode == tgt_sprite.colorMode
  if alike and src_sprite.colorMode == ColorMode.INDEXED then
    local a, b = color_util.palette(src_sprite, frame_num), color_util.palette(tgt_sprite, frame_num)
    alike = #a == #b and color_util.clear_index(src_sprite, src_layer) == color_util.clear_index(tgt_sprite, tgt_layer)
    for i = 0, #a - 1 do
      if not alike then break end
      alike = a:getColor(i).rgbaPixel == b:getColor(i).rgbaPixel
    end
  end
  if alike then img = img:clone()
  else img = base.from_rgb(tgt_sprite, base.to_rgb(src_sprite, img, src_layer, frame_num), tgt_layer, frame_num) end

  local active = app.sprite
  local frames_added, replaced = 0, false
  app.sprite = tgt_sprite
  local ok, msg = pcall(app.transaction, "Copy Between Sprites", function()
    while #tgt_sprite.frames < frame_num do
      tgt_sprite:newEmptyFrame()
      frames_added = frames_added + 1
    end
    if not tgt_layer then
      tgt_layer = tgt_sprite:newLayer()
      tgt_layer.name = tgt_layer_name
    end
    replaced = tgt_layer:cel(frame_num) ~= nil
    local cel = tgt_sprite:newCel(tgt_layer, frame_num, img, Point(pos.x, pos.y))
    if not tgt_layer.isBackground then cel.opacity = src_cel.opacity end
    cel.data = src_cel.data
  end)
  if active then app.sprite = active end
  if not ok then return base.error(-32603, "Nothing was copied: " .. tostring(msg)) end

  return base.success({
    source = src_sprite.filename,
    target = tgt_sprite.filename,
    source_id = src_sprite.id,
    target_id = tgt_sprite.id,
    layer = tgt_layer_name,
    frame = frame_num,
    replaced = replaced or nil,
    frames_added = frames_added > 0 and frames_added or nil,
  })
end

----------------------------------------------------------------------
-- Godot auto-sync on save (Aseprite 1.3.18.2+ / API 41: sprite 'save' event)
-- Configuration is persisted in plugin.preferences.autosync as a LIST of
-- entries (Aseprite writes preference table keys unescaped, so absolute
-- Windows paths must never be used as keys — they are stored as values).
----------------------------------------------------------------------
local AUTOSYNC_MIN_API = 41

autosync.suppress = autosync.suppress or 0
autosync.attached = {}   -- [sprite.id] = { sprite = Sprite, listener = id, path = string }
autosync.last = {}       -- [normalized path] = last run status
autosync.running = false
autosync.site_listener = nil

function autosync.supported()
  return (app.apiVersion or 0) >= AUTOSYNC_MIN_API
end

function autosync.unsupported_error()
  return base.error(-32001,
    "Godot auto-sync requires Aseprite 1.3.18.2 or newer (scripting API 41, sprite 'save' event). " ..
    "This Aseprite is " .. tostring(app.version) .. " (API " .. tostring(app.apiVersion) .. ").",
    { suggestion = "Update Aseprite, or call export_for_godot / sync_to_godot_project after saving" })
end

-- Comparison key for a path (case-insensitive on Windows).
function autosync.key(path)
  if not path or path == "" then return nil end
  local p = app.fs.normalizePath(path)
  if app.fs.pathSeparator == "\\" then p = base.fold(p) end
  return p
end

function base.same_path(a, b) return autosync.same_path(a, b) end

function autosync.same_path(a, b)
  local ka, kb = autosync.key(a), autosync.key(b)
  return ka ~= nil and ka == kb
end

function autosync.entries()
  if not plugin_ref then return {} end
  local prefs = plugin_ref.preferences
  if type(prefs.autosync) ~= "table" then prefs.autosync = {} end
  return prefs.autosync
end

function autosync.find(path)
  local k = autosync.key(path)
  if not k then return nil, nil end
  for i, e in ipairs(autosync.entries()) do
    if autosync.key(e.path) == k then return i, e end
  end
  return nil, nil
end

-- A sprite counts as file-backed only when its filename is an absolute path
-- to an existing file (new sprites are just "Sprite").
function autosync.is_file_backed(sprite)
  local fn = sprite and sprite.filename
  return fn ~= nil and fn ~= "" and app.fs.isFile(fn)
end

-- Run the export for one entry. Never saves the source sprite.
function autosync.run(sprite, entry, reason)
  if autosync.running then
    return { ok = false, error = "auto-sync already running" }
  end
  autosync.running = true
  local status
  local ok, perr = pcall(function()
    local opts, oerr = godot_export.parse_options(entry)
    if oerr then
      status = { ok = false, error = oerr.error.message }
      return
    end
    local target = entry.target_dir or "assets/sprites"
    target = target:gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
    local name = entry.name
    if not name or name == "" then
      name = godot_export.default_name(sprite)
      opts.own_name = true
    end
    opts.output_dir = app.fs.normalizePath(app.fs.joinPath(entry.godot_project_path, target))
    opts.name = name
    opts.texture_path = entry.texture_path
    if not opts.texture_path or opts.texture_path == "" then
      opts.texture_path = ((target == "") and "res://" or ("res://" .. target .. "/")) .. name .. ".png"
    end
    opts.write_json = entry.write_json == true
    local result, werr = godot_export.write(sprite, opts)
    if werr then
      status = { ok = false, error = werr.error and werr.error.message or "export failed" }
    else
      status = { ok = true, tres_path = result.tres_path, png_path = result.png_path,
                 texture_res_path = result.texture_res_path, animations = result.animations, warnings = result.warnings }
    end
  end)
  autosync.running = false
  if not ok then status = { ok = false, error = tostring(perr) } end
  status.reason = reason
  status.time = os.date("%Y-%m-%d %H:%M:%S")
  autosync.last[autosync.key(entry.path)] = status
  if status.ok then
    log("Auto-sync (" .. tostring(reason) .. "): " .. tostring(status.tres_path))
  else
    log("Auto-sync failed (" .. tostring(reason) .. "): " .. tostring(status.error))
  end
  return status
end

-- Called after the sprite's own file was written (by save_sprite, or by the
-- 'save' event for user saves). Returns the run status or nil when the
-- sprite has no auto-sync configuration.
function autosync.after_save(sprite, reason)
  if not autosync.supported() then return nil end
  local okf, fn = pcall(function() return sprite.filename end)
  if not okf then return nil end
  local _, entry = autosync.find(fn)
  if not entry or entry.enabled == false then return nil end
  return autosync.run(sprite, entry, reason)
end

function autosync.detach(sprite_id)
  local a = autosync.attached[sprite_id]
  if not a then return end
  pcall(function() a.sprite.events:off(a.listener) end)
  autosync.attached[sprite_id] = nil
end

function autosync.attach(sprite)
  if not autosync.supported() then return false end
  local ok, sid = pcall(function() return sprite.id end)
  if not ok or sid == nil then return false end
  if autosync.attached[sid] then return true end
  local listener
  local okl, lerr = pcall(function()
    listener = sprite.events:on("save", function()
      if (autosync.suppress or 0) > 0 then return end
      autosync.after_save(sprite, "save_event")
    end)
  end)
  if not okl then
    log("Auto-sync: could not subscribe to sprite save event: " .. tostring(lerr))
    return false
  end
  autosync.attached[sid] = { sprite = sprite, listener = listener, path = sprite.filename }
  log("Auto-sync attached: " .. tostring(sprite.filename))
  return true
end

-- Attach to every open sprite that has a configuration; forget sprites that
-- were closed (their event objects are destroyed with the document).
function autosync.scan()
  if not autosync.supported() or not plugin_ref then return end
  local live = {}
  for _, s in ipairs(app.sprites) do
    local ok, sid = pcall(function() return s.id end)
    if ok and sid ~= nil then
      live[sid] = true
      if not autosync.attached[sid] then
        local _, entry = autosync.find(s.filename)
        if entry and entry.enabled ~= false then autosync.attach(s) end
      end
    end
  end
  for sid, _ in pairs(autosync.attached) do
    if not live[sid] then autosync.attached[sid] = nil end
  end
end

function autosync.start()
  if not autosync.supported() then
    log("Auto-sync unavailable (needs API " .. AUTOSYNC_MIN_API .. ", have " .. tostring(app.apiVersion) .. ")")
    return
  end
  if autosync.site_listener == nil then
    local ok, id = pcall(function()
      return app.events:on("sitechange", function() autosync.scan() end)
    end)
    if ok then autosync.site_listener = id end
  end
  autosync.scan()
end

function autosync.stop()
  for sid, _ in pairs(autosync.attached) do autosync.detach(sid) end
  if autosync.site_listener ~= nil then
    pcall(function() app.events:off(autosync.site_listener) end)
    autosync.site_listener = nil
  end
end

-- Resolve the sprite an auto-sync command targets: id / filename of an open
-- sprite, else the active sprite.
local function autosync_target_sprite(params)
  if params.id ~= nil or (type(params.filename) == "string" and params.filename ~= "") then
    return base.resolve_sprite(params)
  end
  return base.get_sprite()
end

function godot_cmds.enable_godot_autosync(params)
  if not autosync.supported() then return autosync.unsupported_error() end
  local sprite, err = autosync_target_sprite(params)
  if err then return err end
  if not autosync.is_file_backed(sprite) then
    return base.error(-32001,
      "The sprite must be saved to a file first (auto-sync is keyed by its file path)",
      { suggestion = "Call save_sprite with path=<file>.aseprite and rename=true" })
  end
  local godot_path, e1 = base.require_string(params, "godot_project_path")
  if e1 then return e1 end
  local warning, e2 = godot_export.check_project(godot_path)
  if e2 then return e2 end
  local opts, oerr = godot_export.parse_options(params)
  if oerr then return oerr end
  local e3 = godot_export.check_inside("target_dir", base.optional_string(params, "target_dir", nil))
    or godot_export.check_inside("name", base.optional_string(params, "name", nil))
  if e3 then return e3 end

  local path = app.fs.normalizePath(sprite.filename)
  local entry = {
    path = path,
    godot_project_path = app.fs.normalizePath(godot_path),
    target_dir = base.optional_string(params, "target_dir", "assets/sprites"),
    name = base.optional_string(params, "name", nil),
    texture_path = base.optional_string(params, "texture_path", nil),
    sheet_type = opts.sheet_type,
    columns = opts.columns,
    rows = opts.rows,
    scale = opts.scale,
    trim = opts.trim,
    write_json = base.optional_bool(params, "write_json", false),
    overwrite = opts.overwrite or nil,
    enabled = true,
  }
  local list = autosync.entries()
  local idx = autosync.find(path)
  if idx then list[idx] = entry else list[#list + 1] = entry end
  -- Reassigning the table marks the preferences dirty for serialization.
  plugin_ref.preferences.autosync = list

  autosync.attach(sprite)

  local run = nil
  if base.optional_bool(params, "run_now", true) then
    run = autosync.run(sprite, entry, "enable")
  end
  return base.success({
    enabled = true,
    path = path,
    config = entry,
    attached = autosync.attached[sprite.id] ~= nil,
    initial_export = run,
    warnings = warning and { warning } or nil,
  })
end

function godot_cmds.disable_godot_autosync(params)
  local path = base.optional_string(params, "path", nil)
  if not path then
    local sprite, err = autosync_target_sprite(params)
    if err then return err end
    path = sprite.filename
  end
  local idx, entry = autosync.find(path)
  if not idx then
    return base.error(-32001, "No Godot auto-sync is configured for: " .. tostring(path))
  end
  local list = autosync.entries()
  table.remove(list, idx)
  plugin_ref.preferences.autosync = list
  for sid, a in pairs(autosync.attached) do
    if autosync.same_path(a.path, entry.path) then autosync.detach(sid) end
  end
  autosync.last[autosync.key(entry.path)] = nil
  return base.success({ disabled = true, path = entry.path, remaining = #list })
end

function godot_cmds.get_godot_autosync_status(params)
  local out = {}
  for _, e in ipairs(autosync.entries()) do
    local open, attached = false, false
    for _, s in ipairs(app.sprites) do
      if autosync.same_path(s.filename, e.path) then
        open = true
        attached = autosync.attached[s.id] ~= nil
        break
      end
    end
    out[#out + 1] = {
      path = e.path,
      godot_project_path = e.godot_project_path,
      target_dir = e.target_dir,
      name = e.name,
      texture_path = e.texture_path,
      sheet_type = e.sheet_type,
      columns = e.columns,
      rows = e.rows,
      scale = e.scale,
      trim = e.trim,
      write_json = e.write_json,
      enabled = e.enabled ~= false,
      file_exists = app.fs.isFile(e.path),
      open = open,
      attached = attached,
      last_run = autosync.last[autosync.key(e.path)],
    }
  end
  return base.success({
    supported = autosync.supported(),
    required = "Aseprite 1.3.18.2+ (API 41)",
    api_version = app.apiVersion,
    entries = out,
    count = #out,
  })
end

----------------------------------------------------------------------
-- "Godot SpriteFrames" custom file format (Aseprite 1.3.18+ / API 40)
-- File > Export As... > "<name>.spriteframes" writes, next to it:
--   <name>.tres  Godot SpriteFrames resource (texture path auto-detected from
--                the enclosing Godot project, else relative to the .tres)
--   <name>.png   the sprite sheet atlas
-- and the .spriteframes file itself as a small JSON manifest of that export.
-- Aseprite matches formats by the text after the LAST dot only, so a
-- ".spriteframes.tres" double extension can never match, and claiming ".tres"
-- would hijack a generic Godot resource extension (TileSet, materials, ...)
-- for every Aseprite open/save dialog and clash with other extensions. A
-- distinct extension is the safe choice.
----------------------------------------------------------------------
local file_format = { registered = false, error = nil, extension = "spriteframes" }

-- FILE_SUPPORT_TAGS (0x1000) is not exposed through the Lua FormatSupport
-- table; declaring it avoids a "format doesn't support tags" warning dialog.
local FILE_SUPPORT_TAGS_FLAG = 0x1000

function file_format.onsave(ev)
  local sprite = ev.sprite
  if not sprite then error("No sprite to export") end
  local out_dir = app.fs.filePath(ev.filename)
  local name = app.fs.fileTitle(ev.filename)
  local opts = godot_export.parse_options({})
  opts.output_dir = out_dir
  opts.name = name
  opts.write_json = false
  opts.texture_fallback = "relative"
  local result, werr = godot_export.write(sprite, opts)
  if werr then
    error("Godot SpriteFrames export failed: " .. tostring(werr.error and werr.error.message))
  end
  local manifest = {
    generator = "Aseprite MCP Pro " .. VERSION,
    format = "Godot SpriteFrames",
    source = sprite.filename,
    tres_path = result.tres_path,
    png_path = result.png_path,
    texture_res_path = result.texture_res_path,
    animations = result.animations,
    frames = result.total_frames,
  }
  local ok_json, encoded = pcall(function() return json.encode(manifest) end)
  ev.file:write(ok_json and encoded or "{}")
  log("Godot SpriteFrames export: " .. tostring(result.tres_path))
  file_format.keep_unsaved_mark(sprite)
  return true
end

-- Aseprite marks the document as saved after ANY successful custom-format
-- save, including File > Export / saveCopyAs. For an export that would drop
-- the "unsaved changes" mark of the .aseprite and let the user close it
-- without the save prompt. Restore the mark right after the save completes
-- with a tiny undoable no-op (re-assigning sprite.data).
function file_format.keep_unsaved_mark(sprite)
  local ok, was_modified = pcall(function() return sprite.isModified end)
  if not ok or not was_modified or not app.isUIAvailable then return end
  local t
  t = Timer {
    interval = 0.01,
    ontick = function()
      t:stop()
      pcall(function()
        if sprite.isModified then return end
        local fn = sprite.filename or ""
        if fn:lower():sub(-(#file_format.extension + 1)) == "." .. file_format.extension then
          return -- a real Save As to .spriteframes: the saved state is correct
        end
        app.transaction("Keep Unsaved Changes Mark", function()
          sprite.data = sprite.data
        end)
      end)
    end,
  }
  t:start()
end

function file_format.onload(ev)
  error("Importing Godot SpriteFrames into Aseprite is not supported. " ..
    "The .spriteframes file is an export manifest; open the original .aseprite file instead.")
end

function file_format.register(plugin)
  if (app.apiVersion or 0) < 40 then
    file_format.error = "requires Aseprite 1.3.18+ (API 40)"
    return false
  end
  local okf, nf = pcall(function() return plugin.newFileFormat end)
  if not okf or not nf then
    file_format.error = "plugin:newFileFormat not available"
    return false
  end
  local supports = FormatSupport.RGB | FormatSupport.RGBA | FormatSupport.GRAY |
    FormatSupport.GRAYA | FormatSupport.INDEXED | FormatSupport.LAYER |
    FormatSupport.FRAME | FormatSupport.PALETTE | FILE_SUPPORT_TAGS_FLAG
  if FormatSupport.PALETTE_ALPHA then supports = supports | FormatSupport.PALETTE_ALPHA end
  local ok, rerr = pcall(function()
    plugin:newFileFormat {
      name = "Godot SpriteFrames",
      extensions = { file_format.extension },
      binary = false,
      supports = supports,
      onload = file_format.onload,
      onsave = file_format.onsave,
    }
  end)
  if not ok then
    file_format.error = tostring(rerr)
    log("Godot SpriteFrames format not registered: " .. tostring(rerr))
    return false
  end
  file_format.registered = true
  base.SAVE_TYPES[file_format.extension] = "animation"
  base.SAVES_ALL[file_format.extension] = true
  return true
end

----------------------------------------------------------------------
-- Register all commands into handlers table
----------------------------------------------------------------------
local function load_commands()
  -- Sprite commands
  handlers["create_sprite"] = sprite_cmds.create_sprite
  handlers["open_sprite"] = sprite_cmds.open_sprite
  handlers["save_sprite"] = sprite_cmds.save_sprite
  handlers["close_sprite"] = sprite_cmds.close_sprite
  handlers["get_sprite_info"] = sprite_cmds.get_sprite_info
  handlers["list_open_sprites"] = sprite_cmds.list_open_sprites
  handlers["set_active_sprite"] = sprite_cmds.set_active_sprite
  handlers["resize_sprite"] = sprite_cmds.resize_sprite
  handlers["crop_sprite"] = sprite_cmds.crop_sprite
  handlers["flatten_sprite"] = sprite_cmds.flatten_sprite
  handlers["get_sprite_screenshot"] = sprite_cmds.get_sprite_screenshot
  handlers["set_sprite_grid"] = sprite_cmds.set_sprite_grid

  -- Layer commands
  handlers["get_layers"] = layer_cmds.get_layers
  handlers["add_layer"] = layer_cmds.add_layer
  handlers["delete_layer"] = layer_cmds.delete_layer
  handlers["rename_layer"] = layer_cmds.rename_layer
  handlers["set_layer_visibility"] = layer_cmds.set_layer_visibility
  handlers["set_layer_opacity"] = layer_cmds.set_layer_opacity
  handlers["set_layer_blend_mode"] = layer_cmds.set_layer_blend_mode
  handlers["reorder_layer"] = layer_cmds.reorder_layer
  handlers["duplicate_layer"] = layer_cmds.duplicate_layer
  handlers["merge_layer_down"] = layer_cmds.merge_layer_down

  -- Frame commands
  handlers["get_frames"] = frame_cmds.get_frames
  handlers["add_frame"] = frame_cmds.add_frame
  handlers["delete_frame"] = frame_cmds.delete_frame
  handlers["set_frame_duration"] = frame_cmds.set_frame_duration
  handlers["set_frame_range_duration"] = frame_cmds.set_frame_range_duration
  handlers["set_active_frame"] = frame_cmds.set_active_frame
  handlers["duplicate_frame"] = frame_cmds.duplicate_frame
  handlers["reverse_frames"] = frame_cmds.reverse_frames

  -- Cel commands
  handlers["get_cel"] = cel_cmds.get_cel
  handlers["set_cel_position"] = cel_cmds.set_cel_position
  handlers["set_cel_opacity"] = cel_cmds.set_cel_opacity
  handlers["clear_cel"] = cel_cmds.clear_cel
  handlers["link_cels"] = cel_cmds.link_cels

  -- Drawing commands
  handlers["put_pixel"] = drawing_cmds.put_pixel
  handlers["put_pixels"] = drawing_cmds.put_pixels
  handlers["get_pixel"] = drawing_cmds.get_pixel
  handlers["get_image_data"] = drawing_cmds.get_image_data
  handlers["set_image_data"] = drawing_cmds.set_image_data
  handlers["draw_line"] = drawing_cmds.draw_line
  handlers["draw_rect"] = drawing_cmds.draw_rect
  handlers["draw_ellipse"] = drawing_cmds.draw_ellipse
  handlers["flood_fill"] = drawing_cmds.flood_fill
  handlers["draw_brush_stroke"] = drawing_cmds.draw_brush_stroke
  handlers["clear_image"] = drawing_cmds.clear_image
  handlers["replace_color"] = drawing_cmds.replace_color
  handlers["outline"] = drawing_cmds.outline

  -- Selection commands
  handlers["select_rect"] = selection_cmds.select_rect
  handlers["select_ellipse"] = selection_cmds.select_ellipse
  handlers["select_all"] = selection_cmds.select_all
  handlers["deselect"] = selection_cmds.deselect
  handlers["select_by_color"] = selection_cmds.select_by_color
  handlers["get_selection"] = selection_cmds.get_selection
  handlers["invert_selection"] = selection_cmds.invert_selection

  -- Palette commands
  handlers["get_palette"] = palette_cmds.get_palette
  handlers["set_palette_color"] = palette_cmds.set_palette_color
  handlers["set_palette"] = palette_cmds.set_palette
  handlers["add_palette_color"] = palette_cmds.add_palette_color
  handlers["resize_palette"] = palette_cmds.resize_palette
  handlers["load_palette"] = palette_cmds.load_palette
  handlers["save_palette"] = palette_cmds.save_palette
  handlers["set_fg_color"] = palette_cmds.set_fg_color
  handlers["set_bg_color"] = palette_cmds.set_bg_color
  handlers["pick_color"] = palette_cmds.pick_color
  handlers["generate_palette_from_sprite"] = palette_cmds.generate_palette_from_sprite
  handlers["sort_palette"] = palette_cmds.sort_palette
  handlers["import_palette_from_image"] = palette_cmds.import_palette_from_image

  -- Tag commands
  handlers["get_tags"] = tag_cmds.get_tags
  handlers["create_tag"] = tag_cmds.create_tag
  handlers["delete_tag"] = tag_cmds.delete_tag
  handlers["rename_tag"] = tag_cmds.rename_tag
  handlers["set_tag_color"] = tag_cmds.set_tag_color
  handlers["set_tag_range"] = tag_cmds.set_tag_range

  -- Slice commands
  handlers["get_slices"] = slice_cmds.get_slices
  handlers["create_slice"] = slice_cmds.create_slice
  handlers["delete_slice"] = slice_cmds.delete_slice
  handlers["set_slice_9patch"] = slice_cmds.set_slice_9patch
  handlers["set_slice_pivot"] = slice_cmds.set_slice_pivot

  -- Tilemap commands
  handlers["create_tilemap_layer"] = tilemap_cmds.create_tilemap_layer
  handlers["get_tileset"] = tilemap_cmds.get_tileset
  handlers["set_tile"] = tilemap_cmds.set_tile
  handlers["get_tile"] = tilemap_cmds.get_tile
  handlers["get_tilemap_info"] = tilemap_cmds.get_tilemap_info
  handlers["copy_tiles"] = tilemap_cmds.copy_tiles
  handlers["fill_tiles"] = tilemap_cmds.fill_tiles

  -- Export commands
  handlers["export_png"] = export_cmds.export_png
  handlers["export_sprite_sheet"] = export_cmds.export_sprite_sheet
  handlers["export_gif"] = export_cmds.export_gif
  handlers["export_tileset"] = export_cmds.export_tileset
  handlers["export_layers"] = export_cmds.export_layers
  handlers["export_tags_as_sheets"] = export_cmds.export_tags_as_sheets

  -- Godot commands
  handlers["export_for_godot"] = godot_cmds.export_for_godot
  handlers["export_atlas_texture"] = godot_cmds.export_atlas_texture
  handlers["export_9patch_for_godot"] = godot_cmds.export_9patch_for_godot
  handlers["export_tileset_for_godot"] = godot_cmds.export_tileset_for_godot
  handlers["get_animation_data"] = godot_cmds.get_animation_data
  handlers["generate_spriteframes_tres"] = godot_cmds.generate_spriteframes_tres
  handlers["sync_to_godot_project"] = godot_cmds.sync_to_godot_project
  handlers["batch_export_for_godot"] = godot_cmds.batch_export_for_godot
  handlers["enable_godot_autosync"] = godot_cmds.enable_godot_autosync
  handlers["disable_godot_autosync"] = godot_cmds.disable_godot_autosync
  handlers["get_godot_autosync_status"] = godot_cmds.get_godot_autosync_status

  -- Analysis commands
  handlers["get_color_stats"] = analysis_cmds.get_color_stats
  handlers["compare_frames"] = analysis_cmds.compare_frames
  handlers["compare_screenshots"] = analysis_cmds.compare_screenshots
  handlers["find_unused_colors"] = analysis_cmds.find_unused_colors
  handlers["get_sprite_bounds"] = analysis_cmds.get_sprite_bounds
  handlers["validate_animation"] = analysis_cmds.validate_animation

  -- Editor commands
  handlers["execute_script"] = editor_cmds.execute_script
  handlers["undo"] = editor_cmds.undo
  handlers["redo"] = editor_cmds.redo

  -- Template commands
  handlers["create_character_template"] = template_cmds.create_character_template
  handlers["create_tileset_template"] = template_cmds.create_tileset_template

  -- Advanced commands
  handlers["interpolate_frames"] = advanced_cmds.interpolate_frames
  handlers["draw_symmetry"] = advanced_cmds.draw_symmetry
  handlers["generate_color_ramp"] = advanced_cmds.generate_color_ramp
  handlers["get_animation_preview"] = advanced_cmds.get_animation_preview
  handlers["flip_sprite"] = advanced_cmds.flip_sprite
  handlers["rotate_sprite"] = advanced_cmds.rotate_sprite
  handlers["shift_cel"] = advanced_cmds.shift_cel
  handlers["apply_dither"] = advanced_cmds.apply_dither
  handlers["load_reference_image"] = advanced_cmds.load_reference_image
  handlers["generate_animation_player_tres"] = advanced_cmds.generate_animation_player_tres
  handlers["define_autotile_rules"] = advanced_cmds.define_autotile_rules
  handlers["get_autotile_rules"] = advanced_cmds.get_autotile_rules
  handlers["set_lospec_palette"] = advanced_cmds.set_lospec_palette
  handlers["copy_between_sprites"] = advanced_cmds.copy_between_sprites

  local total = 0
  for _ in pairs(handlers) do total = total + 1 end
  log("Total commands registered: " .. total)
end

----------------------------------------------------------------------
-- Helper
----------------------------------------------------------------------
local function count_keys(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

----------------------------------------------------------------------
-- JSON-RPC dispatch
----------------------------------------------------------------------
local EXPORTS = {
  export_png = true, export_gif = true, export_sprite_sheet = true, export_tags_as_sheets = true,
  export_for_godot = true, sync_to_godot_project = true, batch_export_for_godot = true, enable_godot_autosync = true,
}

local function dispatch(method, params)
  if method == "ping" then
    return { method = "pong" }
  end

  if method == "get_version" or method == "get_server_info" then
    return { result = {
      extension_version = VERSION,
      version = VERSION,
      tool_count = count_keys(handlers) + 1, -- get_server_info itself is answered here
      aseprite_version = tostring(app.version),
      api_version = app.apiVersion,
      ui_available = app.isUIAvailable,
      port = port,
      connected = connected,
      connection = connection_info and connection_info() or nil,
      verbose_logging = verbose_logging,
      recent_log = recent_log(),
      features = {
        godot_autosync = autosync.supported(),            -- API 41 (1.3.18.2+)
        godot_spriteframes_format = file_format.registered, -- API 40 (1.3.18+)
        godot_spriteframes_format_error = file_format.error,
        godot_spriteframes_extension = file_format.extension,
        eyedropper_use_tool = (app.apiVersion or 0) >= 40,
      },
      autosync_entries = #autosync.entries(),
    } }
  end

  local handler = handlers[method]
  if not handler then
    return {
      error = {
        code = -32601,
        message = "Method not found: " .. tostring(method),
      }
    }
  end

  color_util.frame = app.frame and app.frame.frameNumber or nil
  base.touched, base.unseen, base.shown = nil, nil, {}
  local ok, result = pcall(handler, params or {})
  if not ok then
    if type(result) == "table" and result.answer then return result.answer end
    return {
      error = {
        code = -32603,
        message = "Internal error: " .. tostring(result),
      }
    }
  end

  local answer = type(result) == "table" and result.result
  if type(answer) == "table" then
    if base.touched then
      local frames = {}
      for n in pairs(base.touched) do frames[#frames + 1] = n end
      table.sort(frames)
      answer.linked_frames = frames
      base.add_note(answer, "The cels of frames " .. table.concat(frames, ", ") .. " are linked, so all of them changed. To change one frame only, undo, write its picture back with get_image_data and set_image_data (that ends its link) and try again")
    end
    if base.unseen then base.add_note(answer, base.unseen) end
    if answer.initial_export and answer.initial_export.ok == false then base.shown = {} end -- nothing was written
    if EXPORTS[method] or (method == "save_sprite" and answer.autosync) then
      local names = base.visible_helpers()
      if #names > 0 then
        base.add_note(answer, "The helper layer " .. table.concat(names, ", ") .. " is visible, so it is part of the exported pictures. Hide it with set_layer_visibility and export again if it should not be")
      end
    end
  end
  return result
end

----------------------------------------------------------------------
-- WebSocket message handler
----------------------------------------------------------------------
local on_server_control -- defined with the connection code below

local function on_message(msg_data)
  local ok, request = pcall(json.decode, msg_data)
  if not ok or not request then
    log("Failed to parse JSON: " .. tostring(msg_data):sub(1, 100))
    return
  end

  local method = request.method
  -- "1.3.3:close_sprite": the server needs at least this version, because older
  -- ones would ignore a parameter and do something else. They do not know the
  -- name and refuse.
  local need, plain = tostring(method):match("^(%d+%.%d+%.%d+):(.+)$")
  if need then
    local function number(v)
      local a, b, c = v:match("(%d+)%.(%d+)%.(%d+)")
      return a * 1000000 + b * 1000 + c
    end
    -- 1.3.4 brought overwrite; VERSION changes only with the release.
    if number(need) <= math.max(number(VERSION), number("1.3.4")) then method = plain end
  end
  local params = request.params or {}
  local id = request.id

  -- Server control messages (v1.3.1+ servers): never dispatched as commands.
  if method == "welcome" or method == "rejected" then
    if on_server_control then on_server_control(method, params) end
    return
  end

  local response = dispatch(method, params)

  -- The connection can end while a command runs. An error here would open
  -- Aseprite's Console in front of the user.
  local function send(text)
    local sent, why = pcall(function() ws:sendText(text) end)
    -- A ping would wait for the rest of a large answer (see hunt.look).
    base.ping_after = os.time() + #text // (1 << 20)
    if not sent then log("The answer was not sent: " .. tostring(why)) end
  end

  if id then
    response.jsonrpc = "2.0"
    response.id = id

    local ok2, encoded = pcall(json.encode, response)
    if not ok2 then
      -- Without an answer the caller would wait until it gives up.
      log("Failed to encode response: " .. tostring(encoded))
      ok2, encoded = pcall(json.encode, { jsonrpc = "2.0", id = id,
        error = { code = -32603, message = "The command ran, but its answer cannot be sent: " .. base.for_json(tostring(encoded)) } })
    elseif #encoded > base.MAX_MESSAGE then
      -- The server would drop the connection, and with it all waiting calls.
      ok2, encoded = pcall(json.encode, { jsonrpc = "2.0", id = id,
        error = { code = -32603, message = string.format("The command ran, but its answer is too large to send (%.0f MB, the most is %.0f MB)", #encoded / 1e6, base.MAX_MESSAGE / 1e6) } })
    end
    if ok2 and ws then send(encoded) end
    -- Changes made by a script do not show in the window by themselves.
    if app.isUIAvailable then pcall(function() app.refresh() end) end
  elseif response and response.method == "pong" then
    local ok2, encoded = pcall(json.encode, { jsonrpc = "2.0", method = "pong" })
    if ok2 and ws then
      send(encoded)
    end
  end
end

----------------------------------------------------------------------
-- WebSocket connection
----------------------------------------------------------------------
-- Advance to the next port in the scan range. Multiple MCP servers bind
-- 6515..6519; a single hard-coded port can never reach a server that landed on
-- a fallback port, so failed reconnects rotate through the range.
local function advance_port()
  port = port + 1
  if port > PORT_MAX or port < PORT_MIN then
    port = PORT_MIN
  end
end

-- Each connect() bumps the generation and captures it in the socket's own
-- closure. When the server replaces an old client, that old socket eventually
-- fires CLOSE — without this guard the shared `ws`/`connected` state for the
-- NEW, healthy socket would be wiped, triggering a self-sustaining
-- reconnect/close storm. Stale sockets ignore their own events and only ever
-- close themselves, never the shared `ws`.
local generation = 0
local stale_retries = 0
-- Port-hunting state: while we have never connected, every failed attempt
-- rotates to the next port (a dead port errors instantly on normal networking,
-- so waiting for the stale timer would never hunt). Once a port has carried a
-- session, only that port is tried for STICKY_SECONDS (a client that restarts
-- its server: another client may have a server on another port). After that
-- every second attempt goes to it and the others go around, because the server
-- almost always comes back on the port it had.
-- Windows needs 2 s to say that nobody listens on a port. A server answers at
-- once, so the attempts at the other ports are cut short (HUNT_CHECKS).
local hunt = {
  STICKY_SECONDS = 9,
  HUNT_CHECKS = 3,      -- 1 to 1.5 s, in the first round
  LATER_CHECKS = 7,     -- 3 to 3.5 s: for a slow server, and still short enough
  FAST_SECONDS = 300,   -- so long after a session one attempt a second,
  SLOW_INTERVAL = 3,    -- then, and before the first session, every 3 s
  port = nil,           -- the port that carried the last session
  other = nil,          -- the last of the other ports that was tried
  tried = 0,            -- how many attempts there were at other ports
  lost_at = 0,          -- when that session ended
  began = 0,            -- when the last attempt began
  checks = 0,           -- how often start_health_check has seen it unfinished
  forget = nil,         -- lets go of the socket of the last attempt
  leaving = nil,        -- the socket that the health check after the next is to close
  waited = false,       -- whether the next one has been
}
local connect_failed = false

-- On Windows the library does not notice a server that is gone without a
-- goodbye (it does not look for that event), so the connection would count as
-- open until it is stale. Sending does notice: then CLOSE comes. The answer to
-- the ping comes from the WebSocket library of the server, whatever its version.
base.is_windows = select(2, pcall(function() return app.os.windows end)) == true
base.ping_after = 0
function hunt.look(now)
  if base.is_windows and quiet_seconds >= 1 and now >= base.ping_after then
    pcall(function() ws:sendPing("") end)
  end
end

function hunt.leave()
  local sock = hunt.leaving
  hunt.leaving = nil
  if sock then pcall(function() sock:close() end) end
end

function hunt.next_port()
  if not hunt.port then
    advance_port()
  elseif port ~= hunt.port then
    port = hunt.port
  elseif os.time() - hunt.lost_at >= hunt.STICKY_SECONDS then
    port = hunt.other or port
    repeat advance_port() until port ~= hunt.port
    hunt.other = port
    hunt.tried = hunt.tried + 1
  end
end

-- An attempt at another port has had its time.
function hunt.is_over()
  if not hunt.port or port == hunt.port then return false end
  return hunt.checks >= (hunt.tried <= PORT_MAX - PORT_MIN and hunt.HUNT_CHECKS or hunt.LATER_CHECKS)
end
-- Aseprite 1.3.19+ (beta, PR aseprite#5965) gates WebSocket creation behind a
-- per-extension "network" permission prompt. The prompt is modal and runs a
-- nested UI loop, so timers keep ticking while it is open: never start a
-- second connect while one is still waiting for the user, and if the user
-- denies access stop auto-reconnecting (re-prompting every 3 s would make
-- Aseprite unusable) until they pick Help > MCP Pro: Reconnect.
local connecting = false
local network_denied = false

-- Duplicate-connection / flap protection (v1.3.1).
-- * instance_id identifies this Aseprite process; together with `generation`
--   it is sent in a `hello` right after OPEN, so a v1.3.1+ server can tell a
--   legitimate reconnect (higher generation) from a leftover socket (same or
--   lower generation) and from another Aseprite window, and reject the
--   duplicate instead of kicking the live connection off.
-- * Aseprite's WebSocket (IXWebSocket) reconnects on its own by default. That
--   built-in reconnect raced the plugin's own reconnect: a superseded socket
--   came back as a second connection, the server replaced the live one with
--   it, and the two kept knocking each other off (the reported
--   connect/disconnect loop). The plugin is the only reconnect authority now;
--   a dropped socket is closed at once, and an OPEN it still sends is ignored.
--   The wait of the built-in one must stay SHORT: close() waits for the thread
--   of the library, and when it comes just before that thread goes to sleep,
--   the thread misses the signal and sleeps the whole wait. Aseprite does not
--   react until then (up to 1 h with the 3600 of v1.3.1 to v1.3.4).
-- * Sessions that die young count as flaps and back off exponentially
--   (3 s .. 60 s); a rejection from the server backs off too.
local WS_AUTO_RECONNECT_WAIT_S = 0.2
local FLAP_SESSION_SECONDS = 10
local BACKOFF_MAX_SECONDS = 60
local instance_id = string.format("%x-%x-%x", os.time(), math.random(0, 0x7fffffff),
  math.floor((os.clock() * 1000000) % 0x7fffffff))
local opened_at = nil
local flap_count = 0
local next_connect_at = 0
local server_id = nil
local last_reject = nil

local function backoff_seconds(n)
  local s = 3 * (2 ^ math.max(0, n - 1))
  if s > BACKOFF_MAX_SECONDS then s = BACKOFF_MAX_SECONDS end
  return math.floor(s)
end

-- Called when the current session ends (CLOSE/ERROR after OPEN).
local function note_session_end()
  if opened_at then
    hunt.lost_at = os.time()
    if os.time() - opened_at < FLAP_SESSION_SECONDS then
      flap_count = flap_count + 1
      next_connect_at = os.time() + backoff_seconds(flap_count)
      log("Short-lived connection (" .. flap_count .. " in a row); next attempt in " ..
        backoff_seconds(flap_count) .. " s")
    else
      flap_count = 0
    end
    opened_at = nil
  end
end

local function connect()
  if connecting then return end
  if connected and ws then
    -- Never keep two sockets: an explicit reconnect replaces the current one.
    log("Replacing the current connection")
  end
  -- Destroy old connection completely
  if ws then
    pcall(function() ws:close() end)
    ws = nil
  end
  -- A closed WebSocket keeps files open (on Linux and a Mac two for every
  -- attempt) until Lua collects it. Aseprite never lets go of `onreceive`, so
  -- that must not hold the socket. Without this a program may not open any
  -- more files at some point: on a Mac the limit is usually 256.
  if hunt.forget then
    hunt.forget()
    hunt.forget = nil
    collectgarbage()
  end
  connected = false
  quiet_seconds = 0
  base.ping_after = 0
  hunt.began, hunt.checks = os.time(), 0
  generation = generation + 1
  local my_gen = generation
  local opened = false

  local url = "ws://127.0.0.1:" .. port
  log("Connecting to " .. url .. "...")

  local sock
  hunt.forget = function() sock = nil end
  connecting = true
  local ok_ws, ws_err = pcall(function()
    sock = WebSocket {
      url = url,
      deflate = false,
      -- Keep IXWebSocket's own auto-reconnect out of the way (see above).
      minreconnectwait = WS_AUTO_RECONNECT_WAIT_S,
      maxreconnectwait = WS_AUTO_RECONNECT_WAIT_S,
      onreceive = function(mt, data, err)
        if not sock then return end -- let go of long ago
        if my_gen ~= generation or ws ~= sock then
          -- Event from a socket that has already been superseded or dropped:
          -- ignore it, also a command (its caller was told that it failed), and
          -- make sure it is fully closed.
          pcall(function() sock:close() end)
          return
        end
        quiet_seconds = 0
        if mt == WebSocketMessageType.OPEN then
          if opened then
            -- A second OPEN on the same object is the library's own
            -- auto-reconnect; only the plugin decides about reconnects.
            log("Ignoring library auto-reconnect")
            pcall(function() sock:close() end)
            ws = nil
            connected = false
            return
          end
          connected = true
          opened = true
          opened_at = os.time()
          stale_retries = 0
          hunt.port = port
          hunt.other, hunt.tried = nil, 0
          log("Connected to MCP server (generation " .. my_gen .. ")")
          -- Identify this socket so the server can de-duplicate. Older
          -- servers ignore the notification (no id, no reply).
          pcall(function()
            sock:sendText(json.encode({ jsonrpc = "2.0", method = "hello", params = {
              instance = instance_id, generation = my_gen, version = VERSION } }))
          end)
        elseif mt == WebSocketMessageType.TEXT then
          on_message(data)
          -- Nothing arrives while a command runs: that is not silence.
          quiet_seconds = 0
        elseif mt == WebSocketMessageType.CLOSE then
          connected = false
          log("Disconnected from MCP server")
          note_session_end()
          if base.is_windows then
            -- Not at once: the library begins to connect again at this moment,
            -- and it forgets a close() that comes just before. Then close()
            -- waits until Windows gives up that attempt (2 s), and Aseprite
            -- with it. The health check after the next closes it: that is half
            -- a second at least.
            hunt.leaving, hunt.waited = sock, false
          else
            pcall(function() sock:close() end)
          end
          ws = nil
        elseif mt == WebSocketMessageType.ERROR then
          connected = false
          note_session_end()
          if not opened then
            -- Connect attempt failed (e.g. ECONNREFUSED): let the health check
            -- decide whether to rotate to the next port.
            connect_failed = true
          end
          log("WebSocket error: " .. tostring(err))
          pcall(function() sock:close() end)
          ws = nil
        end
      end
    }
  end)
  connecting = false
  if not ok_ws or not sock then
    ws = nil
    local msg = tostring(ws_err)
    if msg:find("permission") then
      network_denied = true
      log("Network access denied for the extension; auto-connect paused. " ..
        "Use Help > MCP Pro: Reconnect to be asked again (" .. msg .. ")")
    else
      connect_failed = true
      log("Could not create WebSocket: " .. msg)
    end
    return
  end
  network_denied = false
  ws = sock
  local ok_c, c_err = pcall(function() sock:connect() end)
  if not ok_c then
    log("WebSocket connect failed: " .. tostring(c_err))
    ws = nil
    connect_failed = true
  end
end

connection_info = function()
  return {
    instance_id = instance_id,
    generation = generation,
    flap_count = flap_count,
    retry_in_seconds = math.max(0, next_connect_at - os.time()),
    last_reject = last_reject,
    server_id = server_id,
  }
end

on_server_control = function(method, params)
  if method == "welcome" then
    server_id = params and params.server or nil
    last_reject = nil
    log("Server accepted this connection (server " .. tostring(server_id) .. ")")
  elseif method == "rejected" then
    -- The server keeps another, live connection (ours from an older
    -- generation, or another Aseprite window). Drop this one and back off;
    -- if another Aseprite owns this server, look at the next port.
    local reason = params and params.reason or "unknown"
    last_reject = reason
    connected = false
    opened_at = nil
    flap_count = flap_count + 1
    next_connect_at = os.time() + backoff_seconds(flap_count)
    log("Server rejected this connection (" .. tostring(reason) .. "); retrying in " ..
      backoff_seconds(flap_count) .. " s")
    if reason == "busy" then
      hunt.port = nil
      advance_port()
    end
    generation = generation + 1 -- ignore the rest of this socket's events
    if ws then pcall(function() ws:close() end) end
    ws = nil
  end
end

----------------------------------------------------------------------
-- Persistent health check timer (always running)
-- Checks twice a second; if disconnected, attempts reconnect.
-- This handles: server restart, network hiccups, initial connection.
----------------------------------------------------------------------
local health_timer = nil

local function start_health_check()
  if health_timer then return end
  local last_check = os.time()
  health_timer = Timer {
    interval = CHECK_INTERVAL_SECONDS,
    ontick = function()
      local now = os.time()
      -- No check runs while Aseprite is busy or the computer sleeps, and what
      -- arrived meanwhile may still wait: such a time counts as one second.
      local passed = math.max(0, math.min(1, now - last_check))
      last_check = now
      if hunt.leaving then
        if not hunt.waited then
          hunt.waited = true
          return
        end
        hunt.leave()
      end
      if network_denied or connecting then return end
      quiet_seconds = quiet_seconds + passed
      if not connected and not ws and now < next_connect_at then
        return -- backing off after flapping or a rejection
      end
      local stale = quiet_seconds > STALE_SECONDS
      if connected then
        -- Server pings keep quiet_seconds low; if it grows the peer
        -- vanished without a CLOSE/ERROR event — reconnect on the SAME port
        -- (the established server almost always still owns it; under WSL
        -- mirrored networking a dead-port connect hangs instead of erroring, so
        -- blindly rotating ports here would drift away from a live server).
        -- Only rotate after several consecutive stale cycles, in case the
        -- server genuinely moved.
        if stale then
          hunt.lost_at = now
          stale_retries = stale_retries + 1
          if stale_retries >= 3 then
            log("Connection stale repeatedly, trying next port")
            advance_port()
            stale_retries = 0
          else
            log("Connection stale, reconnecting (same port)")
          end
          connected = false
          connect()
        else
          hunt.look(now)
        end
      elseif not ws then
        local fast = hunt.port and now - hunt.lost_at < hunt.FAST_SECONDS
        if connect_failed and now - hunt.began < (fast and 1 or hunt.SLOW_INTERVAL) then return end
        if connect_failed then
          connect_failed = false
          hunt.next_port()
        end
        connect()
      else
        hunt.checks = hunt.checks + 1
        if stale or hunt.is_over() then
          -- Stuck mid-connect (no OPEN, no CLOSE/ERROR — WSL mirrored networking
          -- hangs instead of erroring), or an attempt at another port that is
          -- cut short.
          if stale then log("Connect attempt stalled") end
          hunt.next_port()
          connect()
        end
      end
    end
  }
  health_timer:start()
end

----------------------------------------------------------------------
-- Plugin lifecycle
----------------------------------------------------------------------
function init(plugin)
  plugin_ref = plugin
  verbose_logging = (plugin.preferences and plugin.preferences.verbose_logging == true) or false
  log("Aseprite MCP Pro v" .. VERSION .. " initializing...")

  if plugin.preferences and plugin.preferences.port then
    port = plugin.preferences.port
  end
  -- Clamp a stale/out-of-range inherited preference back into the scan range so
  -- we never start hunting from a port that can never be reached.
  if type(port) ~= "number" or port < PORT_MIN or port > PORT_MAX then
    port = DEFAULT_PORT
  end

  load_commands()

  -- Optional Aseprite 1.3.18+ integrations (feature-detected).
  file_format.register(plugin)
  autosync.start()

  plugin:newCommand {
    id = "mcp_reconnect",
    title = "MCP Pro: Reconnect",
    group = "help_about",
    onclick = function()
      log("Manual reconnect requested")
      network_denied = false
      flap_count = 0
      next_connect_at = 0
      connect()
    end,
  }

  plugin:newCommand {
    id = "mcp_status",
    title = "MCP Pro: Status",
    group = "help_about",
    onclick = function()
      local status = connected and "Connected" or "Disconnected"
      if not connected and next_connect_at > os.time() then
        status = status .. " (retrying in " .. (next_connect_at - os.time()) .. " s" ..
          (last_reject and (", last rejected: " .. last_reject) or "") .. ")"
      end
      local dlg = Dialog("Aseprite MCP Pro")
      dlg:label { label = "Version:", text = VERSION }
      dlg:newrow()
      dlg:label { label = "Status:", text = network_denied and "Network access denied (use MCP Pro: Reconnect)" or status }
      dlg:newrow()
      dlg:label { label = "Port:", text = tostring(port) }
      dlg:newrow()
      dlg:label { label = "Commands:", text = tostring(count_keys(handlers)) }
      dlg:newrow()
      dlg:label { label = "Aseprite:", text = tostring(app.version) .. " (API " .. tostring(app.apiVersion) .. ")" }
      dlg:newrow()
      dlg:label { label = "Godot auto-sync:", text = autosync.supported() and
        (tostring(#autosync.entries()) .. " configured") or "needs Aseprite 1.3.18.2+" }
      dlg:newrow()
      dlg:label { label = "Last log:", text = log_lines[#log_lines] or "-" }
      dlg:button { id = "showlog", text = "Show Log",
        onclick = function()
          -- Printing is fine here: the user explicitly asked to see the log.
          print("---- Aseprite MCP Pro: recent log ----")
          for _, l in ipairs(log_lines) do print(l) end
        end }
      dlg:button { id = "close", text = "Close" }
      dlg:show()
    end,
  }

  plugin:newCommand {
    id = "mcp_settings",
    title = "MCP Pro: Settings",
    group = "help_about",
    onclick = function()
      local dlg = Dialog("MCP Pro Settings")
      dlg:number { id = "port", label = "Server Port:", text = tostring(port) }
      dlg:check { id = "verbose", label = "Logging:", text = "Verbose (echo log to the Console window)",
        selected = verbose_logging }
      dlg:button { id = "ok", text = "Save" }
      dlg:button { id = "cancel", text = "Cancel" }
      dlg:show()

      if dlg.data.ok then
        verbose_logging = dlg.data.verbose and true or false
        plugin.preferences.verbose_logging = verbose_logging
        local new_port = math.floor(dlg.data.port)
        if new_port < PORT_MIN or new_port > PORT_MAX then
          app.alert("The server uses a port from " .. PORT_MIN .. " to " .. PORT_MAX .. ". It is still " .. port .. ".")
        elseif new_port ~= port then
          port = new_port
          plugin.preferences.port = port
          hunt.port, hunt.other, hunt.tried, hunt.lost_at = port, nil, 0, os.time()
          log("Port changed to " .. port .. ". Reconnecting...")
          connect()
        end
      end
    end,
  }

  -- Connect only when there is a UI: in CLI/batch mode (e.g.
  -- "aseprite -b x.aseprite --save-as x.spriteframes") the event loop never
  -- runs, so a socket could only kick the GUI instance off the MCP server.
  -- The first connect is deferred out of init() so the menu commands above
  -- exist even if a permission prompt (Aseprite 1.3.19+) is denied.
  if app.isUIAvailable then
    start_health_check()
    local first
    first = Timer {
      interval = 0.1,
      ontick = function()
        first:stop()
        if not ws then connect() end
      end,
    }
    first:start()
  else
    log("No UI (batch mode): not connecting to the MCP server")
  end
end

function exit(plugin)
  log("Aseprite MCP Pro shutting down...")
  autosync.stop()
  if health_timer then
    health_timer:stop()
    health_timer = nil
  end
  hunt.leave()
  if ws then
    pcall(function() ws:close() end)
    ws = nil
  end
  connected = false
end
