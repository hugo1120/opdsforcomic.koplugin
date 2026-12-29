-- On-demand comic panel zoom for ImageViewer streams.
-- Uses KOReader's bundled Leptonica for 8-connected component detection on a
-- downsampled grayscale view, with adaptive luminance thresholding (covering
-- gamma-darkened and black-gutter pages) and a centered local fallback crop.
local Panel = {}

Panel.ZOOM_KEY = "opdsforcomic_panel_zoom"
Panel.AUTOROTATE_KEY = "opdsforcomic_panel_autorotate"
Panel.ROTATE_CCW_KEY = "opdsforcomic_rotate_ccw"

-- Downsample target along the longer side before running connected components.
-- Keeps thin white gutters intact (~3px on screen -> >=1px) while bounding
-- detection memory to ~0.4-0.5 MiB.
local DETECT_MAX_SIDE = 768
local BRIGHT_GAP = 35
local DARK_GAP = 35
local MIN_CONTRAST = 40
local BRIGHT_PASS_MIN_P95 = 120
local DARK_PASS_MAX_P05 = 55
local DARK_PASS_MIN_CONTRAST = 80
local DARK_PASS_MIN_RATIO = 0.25
local PAD_FRACTION = 0.015
local FALLBACK_FRACTION = 0.52
local ROTATE_GAIN_MIN = 1.15

local lep_api

function Panel.isEnabled()
    local v = G_reader_settings:readSetting(Panel.ZOOM_KEY)
    return v == nil or v == true
end

function Panel.setEnabled(enabled)
    G_reader_settings:saveSetting(Panel.ZOOM_KEY, enabled and true or false)
end

function Panel.toggleEnabled()
    local next_val = not Panel.isEnabled()
    Panel.setEnabled(next_val)
    return next_val
end

function Panel.isAutoRotate()
    local v = G_reader_settings:readSetting(Panel.AUTOROTATE_KEY)
    return v == nil or v == true
end

function Panel.setAutoRotate(enabled)
    G_reader_settings:saveSetting(Panel.AUTOROTATE_KEY, enabled and true or false)
end

function Panel.toggleAutoRotate()
    local next_val = not Panel.isAutoRotate()
    Panel.setAutoRotate(next_val)
    return next_val
end

local function leptonicaBackend()
    if lep_api then return lep_api end
    local ffi = require("ffi")
    require("ffi/leptonica_h")
    if not pcall(ffi.typeof, "opds_lep_panel_probe") then
        ffi.cdef[[
        typedef int opds_lep_panel_probe;
        PIX *pixCreate(l_int32, l_int32, l_int32);
        l_uint32 *pixGetData(PIX *);
        l_int32 pixGetWpl(const PIX *);
        l_ok pixEndianByteSwap(PIX *);
        ]]
    end
    local L = ffi.loadlib("leptonica", "6")
    assert(L.pixCreate and L.pixDestroy and L.pixGetData and L.pixGetWpl)
    assert(L.pixEndianByteSwap and L.pixThresholdToBinary and L.pixInvert)
    assert(L.pixConnCompBB and L.boxaGetCount and L.boxaGetBoxGeometry and L.boxaDestroy)
    lep_api = { ffi = ffi, L = L }
    return lep_api
end

--- Maps a screen touch position to rendered ImageWidget buffer coordinates.
--- Returns nil when the touch lands outside the rendered image (letterbox).
function Panel.screenToWidgetPos(wg, sx, sy)
    if not wg or not wg.dimen or not wg._bb then return nil end
    if sx < wg.dimen.x or sx >= wg.dimen.x + wg.dimen.w
        or sy < wg.dimen.y or sy >= wg.dimen.y + wg.dimen.h then
        return nil
    end
    local bw = wg._bb_w or wg._bb:getWidth()
    local bh = wg._bb_h or wg._bb:getHeight()
    if not bw or not bh or bw < 1 or bh < 1 then return nil end
    local rx = (sx - wg.dimen.x) + (wg._offset_x or 0)
    local ry = (sy - wg.dimen.y) + (wg._offset_y or 0)
    if rx < 0 or rx >= bw or ry < 0 or ry >= bh then return nil end
    return {
        x = rx,
        y = ry,
        w = bw,
        h = bh,
        angle = (wg.rotation_angle or 0) % 360,
    }
end

--- Inverse-maps a rectangle from the rendered (possibly rotated and scaled)
--- widget buffer back to unrotated source BlitBuffer pixel coordinates.
--- Rotation matches BlitBuffer:getPhysicalRect / rotatedCopy conventions.
function Panel.rotatedRectToSource(rect, bw, bh, src_w, src_h, angle)
    if not rect or bw < 1 or bh < 1 or src_w < 1 or src_h < 1 then return nil end
    local rot = math.floor(((angle or 0) % 360) / 90) % 4
    local swapped = (rot == 1 or rot == 3)
    local rot_w = swapped and src_h or src_w
    local rot_h = swapped and src_w or src_h
    local sx, sy = rot_w / bw, rot_h / bh
    local lx = rect.x * sx
    local ly = rect.y * sy
    local lw = rect.w * sx
    local lh = rect.h * sy

    local px, py, pw, ph
    if rot == 0 then
        px, py, pw, ph = lx, ly, lw, lh
    elseif rot == 1 then
        px, py, pw, ph = src_w - (ly + lh), lx, lh, lw
    elseif rot == 2 then
        px, py, pw, ph = src_w - (lx + lw), src_h - (ly + lh), lw, lh
    else
        px, py, pw, ph = ly, src_h - (lx + lw), lh, lw
    end

    local x0 = math.max(0, math.floor(px))
    local y0 = math.max(0, math.floor(py))
    local x1 = math.min(src_w, math.ceil(px + pw))
    local y1 = math.min(src_h, math.ceil(py + ph))
    if x1 <= x0 or y1 <= y0 then return nil end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- Computes 5th and 95th percentile luminance and dark-pixel share from a
--- 0..255 histogram table.
function Panel.histogramStats(hist, total)
    if not total or total <= 0 then
        return 0, 255, 0
    end
    local target_lo = math.max(1, math.floor(total * 0.05))
    local target_hi = math.max(1, math.ceil(total * 0.95))
    local acc, p05, p95 = 0, nil, nil
    for v = 0, 255 do
        acc = acc + (hist[v] or 0)
        if not p05 and acc >= target_lo then p05 = v end
        if not p95 and acc >= target_hi then p95 = v; break end
    end
    p05 = p05 or 0
    p95 = p95 or 255
    local dark_limit = math.min(255, p05 + DARK_GAP)
    local dark_count = 0
    for v = 0, dark_limit do
        dark_count = dark_count + (hist[v] or 0)
    end
    return p05, p95, dark_count / total
end

--- Selects the best comic panel bounding box containing (px, py) from a list of
--- connected-component boxes.
---
--- Filtering drops tiny noise fragments and full-page frames/merged blobs.
--- Among surviving boxes containing the touch point, the largest enclosing box
--- wins so long-pressing a floating speech bubble or face inside a closed panel
--- zooms the whole panel rather than just that inner fragment.
function Panel.selectBox(boxes, img_w, img_h, px, py)
    if not boxes or img_w < 16 or img_h < 16 then return nil end
    local is_spread = (img_w / img_h) >= 1.15
    local min_w = img_w / (is_spread and 20 or 10)
    local min_h = img_h / 12
    local page_area = img_w * img_h
    local min_area = page_area / (is_spread and 80 or 45)
    local max_area = page_area * 0.78

    local best, best_area = nil, -1
    for i = 1, #boxes do
        local b = boxes[i]
        local bw, bh = b.w, b.h
        local area = bw * bh
        if bw >= min_w and bh >= min_h and area >= min_area and area < max_area
            and not (bw >= img_w * 0.90 and bh >= img_h * 0.90) then
            if px >= b.x and px <= b.x + bw and py >= b.y and py <= b.y + bh then
                if area > best_area then
                    best, best_area = b, area
                end
            end
        end
    end
    if not best then return nil end

    local pad = math.max(1, math.floor(math.min(img_w, img_h) * PAD_FRACTION))
    local x0 = math.max(0, best.x - pad)
    local y0 = math.max(0, best.y - pad)
    local x1 = math.min(img_w, best.x + best.w + pad)
    local y1 = math.min(img_h, best.y + best.h + pad)
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- Centered local fallback region (~52% W x H, ~2x zoom) clamped inside the
--- image so edge and corner holds keep a full-sized crop.
function Panel.fallbackBox(img_w, img_h, px, py)
    if img_w < 16 or img_h < 16 then return nil end
    local fw = math.max(16, math.min(img_w, math.floor(img_w * FALLBACK_FRACTION)))
    local fh = math.max(16, math.min(img_h, math.floor(img_h * FALLBACK_FRACTION)))
    local x0 = math.floor(px - fw / 2)
    local y0 = math.floor(py - fh / 2)
    if x0 < 0 then x0 = 0 elseif x0 + fw > img_w then x0 = img_w - fw end
    if y0 < 0 then y0 = 0 elseif y0 + fh > img_h then y0 = img_h - fh end
    return { x = x0, y = y0, w = fw, h = fh }
end

--- Decides whether the panel popup should be rotated 90 degrees to maximize
--- screen fill. Requires a clear scale gain (>= 15%) before flipping away from
--- the reader's current viewing orientation, avoiding awkward rotations on
--- near-square panels.
function Panel.shouldRotate(panel_w, panel_h, screen_w, screen_h, viewer_rotated, auto_rotate)
    local cur = viewer_rotated and true or false
    if not auto_rotate then return cur end
    if not panel_w or not panel_h or panel_w < 1 or panel_h < 1
        or not screen_w or not screen_h or screen_w < 1 or screen_h < 1 then
        return cur
    end
    local s_up = math.min(screen_w / panel_w, screen_h / panel_h)
    local s_rot = math.min(screen_w / panel_h, screen_h / panel_w)
    if not cur then
        return s_rot >= s_up * ROTATE_GAIN_MIN
    end
    if s_up >= s_rot * ROTATE_GAIN_MIN then
        return false
    end
    return true
end

local function extractBoxes(L, ffi, bin_pix, min_w, min_h)
    local boxa = ffi.new("BOXA*[1]")
    boxa[0] = L.pixConnCompBB(bin_pix, 8)
    if boxa[0] == nil then return nil end
    local boxes = {}
    local count = L.boxaGetCount(boxa[0])
    local geo = ffi.new("l_int32[4]")
    for i = 0, count - 1 do
        if L.boxaGetBoxGeometry(boxa[0], i, geo, geo + 1, geo + 2, geo + 3) == 0 then
            local bw, bh = tonumber(geo[2]), tonumber(geo[3])
            -- Skip tiny screentone/noise islands before allocating Lua tables.
            if bw >= min_w and bh >= min_h then
                boxes[#boxes + 1] = {
                    x = tonumber(geo[0]),
                    y = tonumber(geo[1]),
                    w = bw,
                    h = bh,
                }
            end
        end
    end
    L.boxaDestroy(boxa)
    return boxes
end

local function selectFromCache(cache_entry, w, h, px, py)
    local dw, dh = cache_entry.dw, cache_entry.dh
    local dpx = px * dw / w
    local dpy = py * dh / h
    local found, mode
    if cache_entry.bright then
        found = Panel.selectBox(cache_entry.bright, dw, dh, dpx, dpy)
        if found then mode = "bright" end
    end
    if not found and cache_entry.dark then
        found = Panel.selectBox(cache_entry.dark, dw, dh, dpx, dpy)
        if found then mode = "dark" end
    end
    if found then
        local x0 = math.max(0, math.floor(found.x * w / dw))
        local y0 = math.max(0, math.floor(found.y * h / dh))
        local x1 = math.min(w, math.ceil((found.x + found.w) * w / dw))
        local y1 = math.min(h, math.ceil((found.y + found.h) * h / dh))
        if x1 > x0 and y1 > y0 then
            return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }, mode
        end
    end
    return nil, nil
end

--- Detects the panel bounding box containing (px, py) in rendered buffer `bb`.
--- Optional `wg_cache_host` (the ImageWidget instance) caches the extracted
--- boxes for the lifetime of that widget so repeated long-presses on different
--- panels of the same page skip downsampling and Leptonica (~2 ms vs ~55 ms).
--- Returns rect in `bb` coordinates, mode ("bright", "dark", or "fallback"),
--- and an optional short diagnostic string.
function Panel.detectPanel(bb, px, py, log, wg_cache_host)
    if not bb then return nil end
    local w, h = bb:getWidth(), bb:getHeight()
    if w < 16 or h < 16 then return nil end

    local cached = wg_cache_host and wg_cache_host._opds_panel_cache
    if cached and cached.w == w and cached.h == h then
        local rect, mode = selectFromCache(cached, w, h, px, py)
        if rect then return rect, mode .. "(cached)", cached.diag end
        return Panel.fallbackBox(w, h, px, py), "fallback(cached)", cached.diag
    end

    local loaded, api = pcall(leptonicaBackend)
    if not loaded then
        if log then log("panel: leptonica unavailable (%s), using fallback", tostring(api)) end
        return Panel.fallbackBox(w, h, px, py), "fallback"
    end

    local ffi, L = api.ffi, api.L
    local BB = require("ffi/blitbuffer")
    local max_side = math.max(w, h)
    local scale = max_side > DETECT_MAX_SIDE and (DETECT_MAX_SIDE / max_side) or 1
    local dw = math.max(16, math.floor(w * scale))
    local dh = math.max(16, math.floor(h * scale))

    local gray_tmp
    local pixg = ffi.new("PIX*[1]")
    local bin = ffi.new("PIX*[1]")
    local bright_boxes, dark_boxes
    local diag_info

    local ok, err = pcall(function()
        local src_bb = bb
        local kind = bb:getType()
        local has_rot = bb.getRotation and bb:getRotation() ~= 0
        if kind ~= BB.TYPE_BB8 or has_rot then
            gray_tmp = BB.new(w, h, BB.TYPE_BB8)
            if not gray_tmp then error("cannot allocate temp grayscale buffer", 0) end
            if kind == BB.TYPE_BBRGB32 or kind == BB.TYPE_BB8A then
                -- Flatten transparent margins to white so alpha=0 does not look
                -- like black ink.
                gray_tmp:fill(BB.COLOR_WHITE)
                gray_tmp:pmulalphablitFrom(bb, 0, 0, 0, 0, w, h)
            else
                gray_tmp:blitFrom(bb, 0, 0, 0, 0, w, h)
            end
            src_bb = gray_tmp
        end

        pixg[0] = L.pixCreate(dw, dh, 8)
        if pixg[0] == nil then error("cannot allocate Leptonica PIX", 0) end

        local src_ptr = ffi.cast("const uint8_t*", src_bb.data)
        local src_stride = tonumber(src_bb.stride)
        local dst_ptr = ffi.cast("uint8_t*", L.pixGetData(pixg[0]))
        local dst_stride = tonumber(L.pixGetWpl(pixg[0])) * 4

        local hist = {}
        for v = 0, 255 do hist[v] = 0 end
        local sx_map = {}
        for x = 0, dw - 1 do
            sx_map[x] = math.min(w - 1, math.floor((x + 0.5) * w / dw))
        end

        for y = 0, dh - 1 do
            local sy = math.min(h - 1, math.floor((y + 0.5) * h / dh))
            local srow = src_ptr + sy * src_stride
            local drow = dst_ptr + y * dst_stride
            local sample_row = (y % 2 == 0)
            for x = 0, dw - 1 do
                local v = srow[sx_map[x]]
                drow[x] = v
                if sample_row and (x % 2 == 0) then
                    hist[v] = hist[v] + 1
                end
            end
        end

        -- Leptonica stores 8bpp rasters in MSB-first 32-bit words.
        L.pixEndianByteSwap(pixg[0])

        local hist_total = math.ceil(dh / 2) * math.ceil(dw / 2)
        local p05, p95, dark_ratio = Panel.histogramStats(hist, hist_total)
        local is_spread = (dw / dh) >= 1.15
        local pre_min_w = math.floor(dw / (is_spread and 20 or 10))
        local pre_min_h = math.floor(dh / 12)
        if p95 - p05 >= MIN_CONTRAST then
            -- Pass 1: bright gutters (normal white pages, yellowed scans, and
            -- gamma-darkened pages where white drops below KOReader's fixed 205,
            -- down to ~135 at gamma=10).
            if p95 >= BRIGHT_PASS_MIN_P95 then
                local bright_thresh = math.max(1, math.min(255, math.max(p05 + 25, p95 - BRIGHT_GAP)))
                bin[0] = L.pixThresholdToBinary(pixg[0], bright_thresh)
                if bin[0] ~= nil then
                    bright_boxes = extractBoxes(L, ffi, bin[0], pre_min_w, pre_min_h)
                    L.pixDestroy(bin)
                end
            end

            -- Pass 2: dark gutters (black-background flashback pages), only if
            -- the page genuinely has dark gutters plus strong contrast against
            -- bright panels.
            if p05 <= DARK_PASS_MAX_P05
                and (p95 - p05) >= DARK_PASS_MIN_CONTRAST
                and dark_ratio >= DARK_PASS_MIN_RATIO then
                local dark_thresh = math.max(0, math.min(254, math.min(p95 - 25, p05 + DARK_GAP)))
                bin[0] = L.pixThresholdToBinary(pixg[0], dark_thresh + 1)
                if bin[0] ~= nil then
                    L.pixInvert(bin[0], bin[0])
                    dark_boxes = extractBoxes(L, ffi, bin[0], pre_min_w, pre_min_h)
                    L.pixDestroy(bin)
                end
            end
        end
        diag_info = string.format("p05=%d p95=%d b=%d d=%d",
            p05, p95, bright_boxes and #bright_boxes or 0, dark_boxes and #dark_boxes or 0)
    end)

    L.pixDestroy(bin)
    L.pixDestroy(pixg)
    if gray_tmp then gray_tmp:free() end

    if not ok then
        if log then log("panel: detection error (%s), using fallback", tostring(err)) end
        return Panel.fallbackBox(w, h, px, py), "fallback"
    end

    local entry = {
        w = w, h = h, dw = dw, dh = dh,
        bright = bright_boxes, dark = dark_boxes,
        diag = diag_info,
    }
    if wg_cache_host then
        wg_cache_host._opds_panel_cache = entry
    end

    local rect, mode = selectFromCache(entry, w, h, px, py)
    if rect then
        return rect, mode, diag_info
    end
    return Panel.fallbackBox(w, h, px, py), "fallback", diag_info
end

local function cropBlitbuffer(src, rect)
    if not src or not rect or rect.w < 1 or rect.h < 1 then return nil end
    local BB = require("ffi/blitbuffer")
    local out
    local ok = pcall(function()
        out = BB.new(rect.w, rect.h, src:getType())
        if out then
            out:blitFrom(src, 0, 0, rect.x, rect.y, rect.w, rect.h)
        end
    end)
    if not ok then
        if out then out:free() end
        return nil
    end
    return out
end

--- Opens a fullscreen ImageViewer popup for a cropped panel BlitBuffer.
--- Tap anywhere, Back, swipe down, or remote/hardware page-turn keys close it.
function Panel.showPopup(panel_bb, want_rotated, log, now)
    local ImageViewer = require("ui/widget/imageviewer")
    local UIManager = require("ui/uimanager")
    local Device = require("device")
    local Perf = require("opdsforcomic_perf")

    local popup = ImageViewer:new{
        image = panel_bb,
        image_disposable = true,
        fullscreen = true,
        with_title_bar = false,
        scale_factor = 0,
        rotated = want_rotated,
        _panel_want_rotated = want_rotated,
        _new_image_wg = function(this)
            -- Enforce our auto-rotate choice even if KOReader's global
            -- imageviewer_rotate_auto_for_best_fit was applied in init().
            if this._panel_want_rotated ~= nil then
                this.rotated = this._panel_want_rotated
                this._panel_want_rotated = nil
            end
            ImageViewer._new_image_wg(this)
            if this.rotated and this._image_wg then
                this._image_wg.rotation_angle = G_reader_settings:isTrue(Panel.ROTATE_CCW_KEY) and 270 or 90
            end
            if this._image_wg and now then
                Perf.prepareWidget(this._image_wg, log or function() end, now)
            end
        end,
    }

    -- Single tap anywhere dismisses the panel popup immediately.
    popup.onTap = function(this)
        this:onClose()
        return true
    end

    -- Remote and physical page-turn actions close the popup back to the page.
    popup.onGotoViewRel = function(this)
        this:onClose()
        return true
    end
    popup.onGotoView = function(this)
        this:onClose()
        return true
    end
    local groups = Device.input and Device.input.group
    if groups then
        popup.key_events = popup.key_events or {}
        popup.key_events.ZoomIn = nil
        popup.key_events.ZoomOut = nil
        local close_keys = {}
        if groups.Back then close_keys[#close_keys + 1] = { groups.Back } end
        if groups.PgFwd then close_keys[#close_keys + 1] = { groups.PgFwd } end
        if groups.PgBack then close_keys[#close_keys + 1] = { groups.PgBack } end
        if #close_keys > 0 then
            popup.key_events.Close = close_keys
        end
    end

    -- Keep remote rotate and full-refresh scoped to the popup while open.
    popup.onSetRotationMode = function(this)
        this.rotated = not this.rotated and true or false
        this:update()
        return true
    end
    popup.onFullRefresh = function(this)
        this.dithered = true
        UIManager:setDirty(nil, "full", nil, true)
        return true
    end

    UIManager:show(popup)
    return popup
end

--- Runs panel zoom for a long press on `viewer` at screen position `pos`.
--- Returns true when a panel popup was shown, false to let caller fall back.
function Panel.zoomAt(viewer, pos, log, now)
    if not viewer or not pos or not viewer.image or not viewer._image_wg then return false end
    local started = now and now() or nil
    local hit = Panel.screenToWidgetPos(viewer._image_wg, pos.x, pos.y)
    if not hit then return false end

    local rect, mode, diag = Panel.detectPanel(viewer._image_wg._bb, hit.x, hit.y, log, viewer._image_wg)
    if not rect then return false end

    local src_w, src_h = viewer.image:getWidth(), viewer.image:getHeight()
    local src_rect = Panel.rotatedRectToSource(rect, hit.w, hit.h, src_w, src_h, hit.angle)
    if not src_rect then return false end

    local cropped = cropBlitbuffer(viewer.image, src_rect)
    if not cropped then return false end

    local Screen = require("device").screen
    local want_rotated = Panel.shouldRotate(
        src_rect.w, src_rect.h,
        Screen:getWidth(), Screen:getHeight(),
        viewer.rotated,
        Panel.isAutoRotate()
    )
    local ok, popup_or_err = pcall(Panel.showPopup, cropped, want_rotated, log, now)
    if not ok then
        cropped:free()
        if log then log("panel: popup failed (%s)", tostring(popup_or_err)) end
        return false
    end
    if log then
        local elapsed = started and math.floor((now() - started) * 1000) or 0
        log("panel: %s %dx%d+%d+%d (src %dx%d) rotate=%s in %d ms%s",
            tostring(mode), src_rect.w, src_rect.h, src_rect.x, src_rect.y,
            src_w, src_h, tostring(want_rotated), elapsed,
            diag and (" [" .. diag .. "]") or "")
    end
    return true
end

--- Attaches fit-to-screen long-press panel zoom onto an ImageViewer instance.
function Panel.attach(viewer, log, now)
    local orig_on_hold = viewer.onHold
    viewer.onHold = function(this, arg, ges)
        if Panel.isEnabled() and not this.buttons_visible and this.scale_factor == 0
            and ges and ges.pos and Panel.zoomAt(this, ges.pos, log, now) then
            return true
        end
        return orig_on_hold(this, arg, ges)
    end
end

return Panel
