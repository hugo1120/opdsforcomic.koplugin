-- Plugin-local image and cache policies; no changes to KOReader globals.
local Perf = {}

-- Reads current process RSS and immediately available+reclaimable physical RAM
-- from Linux procfs (<0.1 ms). Returns nil on non-Linux hosts/unit tests.
-- On Linux 3.0.35 (Kobo, no MemAvailable), Active(file)+Inactive(file) excludes
-- non-reclaimable tmpfs/Shmem pages so available RAM stays accurate.
function Perf.memoryStatus()
    local mem_f = io.open("/proc/meminfo", "r")
    if not mem_f then return nil end
    local info = {}
    for line in mem_f:lines() do
        local key, val = line:match("^([^:]+):%s*(%d+)")
        if key and val then info[key] = tonumber(val) end
    end
    mem_f:close()

    local avail_kb
    if info["MemAvailable"] then
        avail_kb = info["MemAvailable"]
    elseif info["MemFree"] then
        local file_cache = (info["Active(file)"] and info["Inactive(file)"])
            and (info["Active(file)"] + info["Inactive(file)"])
            or math.max(0, (info["Cached"] or 0) - (info["Shmem"] or 0))
        avail_kb = info["MemFree"] + (info["Buffers"] or 0) + file_cache - (info["Dirty"] or 0)
    end
    if not avail_kb then return nil end
    if avail_kb < 0 then avail_kb = 0 end

    local rss_kb = 0
    local st_f = io.open("/proc/self/status", "r")
    if st_f then
        for line in st_f:lines() do
            local v = line:match("^VmRSS:%s*(%d+)")
            if v then rss_kb = tonumber(v) or 0; break end
        end
        st_f:close()
    end
    return {
        avail_kb = avail_kb,
        rss_kb = rss_kb,
        total_kb = info["MemTotal"] or 0,
    }
end

-- Returns true when Linux reports at least `need_bytes` of free+reclaimable
-- physical RAM (or when procfs is unavailable on non-Linux/test hosts).
function Perf.hasSystemRam(need_bytes)
    local st = Perf.memoryStatus()
    if not st then return true, nil end
    return st.avail_kb * 1024 >= need_bytes, st
end

-- What one decoded picture may weigh. A 4000x3000 scan reduces to 3344x2508 of
-- greyscale = 8,386,752 bytes, so the former 8 MiB (8,388,608) left 1,856
-- bytes of headroom: it admitted the page but no second one, and the reader
-- paid a full re-decode every time they turned back (1.0 s, measured on a
-- Kobo with a 4000x3000 chapter). 10 MiB keeps the arithmetic honest for that
-- class of page and still stays far below what the 512 MB device can spare.
local STASH_ENTRY_MAX_BYTES = 10 * 1024 * 1024

function Perf.canStash(bb)
    -- Leave room for the next decode instead of duplicating a huge whole sheet.
    return bb.stride * bb.h <= STASH_ENTRY_MAX_BYTES
end

-- Use the same luminance conversion as Blitbuffer's final grayscale blit.
-- Alpha-bearing images retain their format to preserve composition semantics.
function Perf.grayscale(bb, log)
    local Device = require("device")
    local BB = require("ffi/blitbuffer")
    local kind = bb:getType()
    if Device:hasColorScreen() or (kind ~= BB.TYPE_BBRGB24 and kind ~= BB.TYPE_BBRGB16) then
        return bb
    end
    local gray
    local ok = pcall(function()
        gray = BB.new(bb:getWidth(), bb:getHeight(), BB.TYPE_BB8)
        gray:blitFrom(bb, 0, 0, 0, 0, bb:getWidth(), bb:getHeight())
    end)
    if not ok then
        if gray then gray:free() end
        return bb
    end
    if log then log("grayscale: %d -> %d bytes", bb.stride * bb.h, gray.stride * gray.h) end
    bb:free()
    return gray
end

-- Fast 2-pass fixed-point streaming k-box + bilinear downscaler for 8-bit
-- grayscale (TYPE_BB8) BlitBuffers across ALL comic resolutions (0.125x..0.99x):
--   * factor >= 0.50 (k=1): 2-pass bilinear (1600x2400 -> 1236x1855: 96 ms, 17 ms/tick)
--   * 0.25 <= factor < 0.50 (k=2): on-the-fly 2x2 box row + bilinear (3113x2233 -> 1404: 93 ms vs MuPDF 220 ms; 4000x3000 -> 1404: 131 ms vs MuPDF 415 ms)
--   * 0.125 <= factor < 0.25 (k=4): on-the-fly 4x4 box row + bilinear (6000x4000 -> 1404: 343 ms vs MuPDF 1097 ms)
-- On-the-fly kxk pre-averaging uses only a single scratch row (~2 KB) instead
-- of a full intermediate image, prevents screentone moire/pixel-skipping below
-- 0.5x, and yields to touch/remote events every ~16-20 ms via step().
local FAST_SCALE_MIN_FACTOR = 0.125
local PRESCALE_PIXELS_PER_TICK = 400000
Perf.FAST_SCALE_MIN_FACTOR = FAST_SCALE_MIN_FACTOR

local _ok_bit, _bit = pcall(require, "bit")
local _band = _ok_bit and _bit.band or nil
local _bor = _ok_bit and _bit.bor or nil
local _lshift = _ok_bit and _bit.lshift or nil
local _rshift = _ok_bit and _bit.rshift or nil
local _ok_ffi, _ffi = pcall(require, "ffi")

local function box2x2Gray8Row(r0, r1, out, hw, hw4)
    for x = 0, hw4 - 1, 4 do
        local sx = x * 2
        out[x]     = _rshift(r0[sx]     + r0[sx + 1] + r1[sx]     + r1[sx + 1] + 2, 2)
        out[x + 1] = _rshift(r0[sx + 2] + r0[sx + 3] + r1[sx + 2] + r1[sx + 3] + 2, 2)
        out[x + 2] = _rshift(r0[sx + 4] + r0[sx + 5] + r1[sx + 4] + r1[sx + 5] + 2, 2)
        out[x + 3] = _rshift(r0[sx + 6] + r0[sx + 7] + r1[sx + 6] + r1[sx + 7] + 2, 2)
    end
    for x = hw4, hw - 1 do
        local sx = x * 2
        out[x] = _rshift(r0[sx] + r0[sx + 1] + r1[sx] + r1[sx + 1] + 2, 2)
    end
end

local function box4x4Gray8Row(sp, spitch, out, hw)
    local r0 = sp
    local r1 = r0 + spitch
    local r2 = r1 + spitch
    local r3 = r2 + spitch
    for x = 0, hw - 1 do
        local sx = x * 4
        local s = r0[sx] + r0[sx + 1] + r0[sx + 2] + r0[sx + 3]
                + r1[sx] + r1[sx + 1] + r1[sx + 2] + r1[sx + 3]
                + r2[sx] + r2[sx + 1] + r2[sx + 2] + r2[sx + 3]
                + r3[sx] + r3[sx + 1] + r3[sx + 2] + r3[sx + 3]
        out[x] = _rshift(s + 8, 4)
    end
end

local function hinterpGray8Row(sr, out, xi, xf, dw, dw4)
    for x = 0, dw4 - 1, 4 do
        local i0 = xi[x];     local a0 = sr[i0]; out[x]     = a0 * 128 + (sr[i0 + 1] - a0) * xf[x]
        local i1 = xi[x + 1]; local a1 = sr[i1]; out[x + 1] = a1 * 128 + (sr[i1 + 1] - a1) * xf[x + 1]
        local i2 = xi[x + 2]; local a2 = sr[i2]; out[x + 2] = a2 * 128 + (sr[i2 + 1] - a2) * xf[x + 2]
        local i3 = xi[x + 3]; local a3 = sr[i3]; out[x + 3] = a3 * 128 + (sr[i3 + 1] - a3) * xf[x + 3]
    end
    for x = dw4, dw - 1 do
        local i0 = xi[x]; local a0 = sr[i0]
        out[x] = a0 * 128 + (sr[i0 + 1] - a0) * xf[x]
    end
end

local function fetchHinterpRow(sp, spitch, ey, out, xi, xf, dw, dw4, k, box_row, ew, ew4)
    if k == 1 then
        hinterpGray8Row(sp + ey * spitch, out, xi, xf, dw, dw4)
    elseif k == 2 then
        local r0 = sp + (ey * 2) * spitch
        box2x2Gray8Row(r0, r0 + spitch, box_row, ew, ew4)
        hinterpGray8Row(box_row, out, xi, xf, dw, dw4)
    else
        box4x4Gray8Row(sp + (ey * 4) * spitch, spitch, box_row, ew)
        hinterpGray8Row(box_row, out, xi, xf, dw, dw4)
    end
end

local function vinterpGray8RowAligned(h0, h1, dr, wy1, dw, dw4)
    local dr32 = _ffi.cast("uint32_t*", dr)
    local j = 0
    for x = 0, dw4 - 1, 4 do
        local t0 = h0[x];     local p0 = _rshift(t0 * 128 + (h1[x]     - t0) * wy1 + 8192, 14)
        local t1 = h0[x + 1]; local p1 = _rshift(t1 * 128 + (h1[x + 1] - t1) * wy1 + 8192, 14)
        local t2 = h0[x + 2]; local p2 = _rshift(t2 * 128 + (h1[x + 2] - t2) * wy1 + 8192, 14)
        local t3 = h0[x + 3]; local p3 = _rshift(t3 * 128 + (h1[x + 3] - t3) * wy1 + 8192, 14)
        dr32[j] = _bor(p0, _lshift(p1, 8), _lshift(p2, 16), _lshift(p3, 24))
        j = j + 1
    end
    for x = dw4, dw - 1 do
        local t = h0[x]
        dr[x] = _rshift(t * 128 + (h1[x] - t) * wy1 + 8192, 14)
    end
end

local function vinterpGray8RowBytes(h0, h1, dr, wy1, dw, dw4)
    for x = 0, dw4 - 1, 4 do
        local t0 = h0[x];     dr[x]     = _rshift(t0 * 128 + (h1[x]     - t0) * wy1 + 8192, 14)
        local t1 = h0[x + 1]; dr[x + 1] = _rshift(t1 * 128 + (h1[x + 1] - t1) * wy1 + 8192, 14)
        local t2 = h0[x + 2]; dr[x + 2] = _rshift(t2 * 128 + (h1[x + 2] - t2) * wy1 + 8192, 14)
        local t3 = h0[x + 3]; dr[x + 3] = _rshift(t3 * 128 + (h1[x + 3] - t3) * wy1 + 8192, 14)
    end
    for x = dw4, dw - 1 do
        local t = h0[x]
        dr[x] = _rshift(t * 128 + (h1[x] - t) * wy1 + 8192, 14)
    end
end

local GrayScaler = {}
GrayScaler.__index = GrayScaler

function GrayScaler:step(max_rows)
    if not self.dst or not self.src or self.src.data == nil then return true end
    if self.y >= self.dh then return true end
    local rows = max_rows or self.rows_per_tick
    local y_end = self.y + rows
    if y_end > self.dh then y_end = self.dh end
    local sp, dp, spitch, dpitch = self.sp, self.dp, self.spitch, self.dpitch
    local xi, xf, dw, dw4 = self.xi, self.xf, self.dw, self.dw4
    local h0, h1, cy0, cy1 = self.h0, self.h1, self.cy0, self.cy1
    local max_sy, scale_y, sy1_max = self.max_sy, self.scale_y, self.sy1_max
    local aligned = self.aligned
    local k, box_row, ew, ew4 = self.box_k, self.box_row, self.ew, self.ew4
    for y = self.y, y_end - 1 do
        local fy = (y + 0.5) * scale_y - 0.5
        if fy < 0 then fy = 0 end
        local iy = math.floor(fy)
        local ffrac = fy - iy
        if iy > max_sy then iy = max_sy; ffrac = 1.0 end
        local iy1 = iy + 1
        if iy1 > sy1_max then iy1 = sy1_max end
        local wy1 = math.floor(ffrac * 128 + 0.5)
        if iy ~= cy0 then
            if iy == cy1 then
                h0, h1 = h1, h0
                cy0 = iy
                fetchHinterpRow(sp, spitch, iy1, h1, xi, xf, dw, dw4, k, box_row, ew, ew4)
                cy1 = iy1
            else
                fetchHinterpRow(sp, spitch, iy, h0, xi, xf, dw, dw4, k, box_row, ew, ew4)
                cy0 = iy
                fetchHinterpRow(sp, spitch, iy1, h1, xi, xf, dw, dw4, k, box_row, ew, ew4)
                cy1 = iy1
            end
        end
        if aligned then
            vinterpGray8RowAligned(h0, h1, dp + y * dpitch, wy1, dw, dw4)
        else
            vinterpGray8RowBytes(h0, h1, dp + y * dpitch, wy1, dw, dw4)
        end
    end
    self.h0, self.h1, self.cy0, self.cy1 = h0, h1, cy0, cy1
    self.y = y_end
    return self.y >= self.dh
end

function GrayScaler:finish()
    if not self.dst then return nil end
    if self.y < self.dh then
        if not self.src or self.src.data == nil then
            self:free()
            return nil
        end
        self:step(self.dh - self.y)
    end
    local out = self.dst
    self.dst = nil
    self.src = nil
    return out
end

function GrayScaler:free()
    if self.dst then
        self.dst:free()
        self.dst = nil
    end
    self.src = nil
end

--- Creates an incremental streaming k-box + 2-pass bilinear scaler for a real
--- TYPE_BB8 buffer when both axes are downscaled by factor >= 0.125.
--- Returns nil for color/alpha buffers, mocks, degenerate sizes, or < 0.125x
--- shrinks so callers cleanly fall back to MuPDF RenderImage:scaleBlitBuffer.
function Perf.createGrayScaler(source, tw, th)
    if not _ok_ffi or not _ok_bit then return nil end
    if not source or type(source.data) ~= "cdata" or not source.stride or not source.getType then
        return nil
    end
    local sw, sh = source:getWidth(), source:getHeight()
    if not sw or not sh or sw < 2 or sh < 2 or not tw or not th or tw < 1 or th < 1 then
        return nil
    end
    if tw >= sw and th >= sh then return nil end
    local min_f = math.min(tw / sw, th / sh)
    if min_f < FAST_SCALE_MIN_FACTOR then
        return nil
    end
    local k = 1
    if min_f < 0.25 and sw >= 8 and sh >= 8 then
        k = 4
    elseif min_f < 0.5 and sw >= 4 and sh >= 4 then
        k = 2
    end
    local ew, eh = math.floor(sw / k), math.floor(sh / k)
    if ew < 2 or eh < 2 then return nil end
    local ok_bb, BB = pcall(require, "ffi/blitbuffer")
    if not ok_bb or not BB or not BB.TYPE_BB8 or source:getType() ~= BB.TYPE_BB8 then
        return nil
    end
    local ok_alloc, dst = pcall(BB.new, tw, th, BB.TYPE_BB8)
    if not ok_alloc or not dst or type(dst.data) ~= "cdata" then
        if dst and dst.free then pcall(dst.free, dst) end
        return nil
    end
    local xi = _ffi.new("int32_t[?]", tw)
    local xf = _ffi.new("uint8_t[?]", tw)
    local max_sx = ew - 2
    local scale_x = ew / tw
    for x = 0, tw - 1 do
        local fx = (x + 0.5) * scale_x - 0.5
        if fx < 0 then fx = 0 end
        local ix = math.floor(fx)
        local frac = fx - ix
        if ix > max_sx then ix = max_sx; frac = 1.0 end
        xi[x] = ix
        xf[x] = math.floor(frac * 128 + 0.5)
    end
    local dpitch = tonumber(dst.stride)
    return setmetatable({
        src = source,
        dst = dst,
        sp = _ffi.cast("uint8_t*", source.data),
        dp = _ffi.cast("uint8_t*", dst.data),
        spitch = tonumber(source.stride),
        dpitch = dpitch,
        aligned = (_band(dpitch, 3) == 0),
        sw = sw, sh = sh, ew = ew, eh = eh, ew4 = _band(ew, -4),
        box_k = k,
        box_row = (k > 1) and _ffi.new("uint8_t[?]", ew) or nil,
        dw = tw, dh = th,
        dw4 = _band(tw, -4),
        xi = xi, xf = xf,
        h0 = _ffi.new("uint16_t[?]", tw),
        h1 = _ffi.new("uint16_t[?]", tw),
        cy0 = -1, cy1 = -1,
        max_sy = eh - 2,
        sy1_max = eh - 1,
        scale_y = eh / th,
        rows_per_tick = math.max(32, math.floor(PRESCALE_PIXELS_PER_TICK / (tw * k))),
        y = 0,
    }, GrayScaler)
end

--- Scales a BlitBuffer using the fast FFI 2-pass grayscale bilinear path when
--- eligible (TYPE_BB8, factor >= 0.5), falling back to MuPDF otherwise.
function Perf.scaleBlitBufferFast(source, tw, th)
    local scaler = Perf.createGrayScaler(source, tw, th)
    if scaler then
        local out = scaler:finish()
        if out then return out end
    end
    local ok, result = pcall(function()
        return require("ui/renderimage"):scaleBlitBuffer(source, tw, th, false)
    end)
    if ok and result and result ~= source then
        return result
    end
    return nil
end

--- Starts a cooperative incremental fit-to-screen prescaler for idle ticks.
--- Returns scaler, tw, th (or nil, tw, th when synchronous fallback is needed).
function Perf.createPrescaler(source, avail_w, avail_h, rotated)
    if not source or not avail_w or not avail_h or avail_w < 1 or avail_h < 1 then return nil end
    local w, h = source:getWidth(), source:getHeight()
    if w < 1 or h < 1 then return nil end
    local factor = rotated and math.min(avail_w / h, avail_h / w) or math.min(avail_w / w, avail_h / h)
    if not factor or factor <= 0 or factor >= 1 then return nil end
    local tw, th = math.max(1, math.floor(w * factor)), math.max(1, math.floor(h * factor))
    return Perf.createGrayScaler(source, tw, th), tw, th
end

-- Wrap only this widget. Its source remains full resolution for future zooms;
-- ImageWidget owns the temporary scaled/rotated buffer, as in its normal path.
--
-- The takeover used to be rotated-only, which left the *upright* shrink inside
-- the stock `_render` (imagewidget.lua, the "scaling by" branch) -- untimed and
-- unattributable, even though a device log shows 132 of them at a median scale
-- factor of 0.75. The upright branch is the same takeover with w/h not
-- swapped; the stock renderer sees scale_factor == 1 and skips its own pass.
-- Pre-scales a source buffer to its exact fit-to-screen target dimensions so
-- the next page turn skips MuPDF scaleBlitBuffer on the UI critical path.
-- Returns scaled_bb, tw, th (or nil if no downscale is needed).
function Perf.prescaleBuffer(source, avail_w, avail_h, rotated)
    if not source or not avail_w or not avail_h or avail_w < 1 or avail_h < 1 then return nil end
    local w, h = source:getWidth(), source:getHeight()
    if w < 1 or h < 1 then return nil end
    local factor = rotated and math.min(avail_w / h, avail_h / w) or math.min(avail_w / w, avail_h / h)
    if not factor or factor <= 0 or factor >= 1 then return nil end
    local tw, th = math.max(1, math.floor(w * factor)), math.max(1, math.floor(h * factor))
    local result = Perf.scaleBlitBufferFast(source, tw, th)
    if result and result ~= source then
        return result, tw, th
    end
    return nil
end

function Perf.prepareWidget(widget, log, now, take_prescaled, save_prescaled, on_display)
    local render = widget._render
    widget._render = function(this)
        if this._bb then return end
        local started = now()
        local source, requested = this.image, this.scale_factor
        local disposable = this.image_disposable
        local angle = this.rotation_angle or 0
        local rotated = angle % 180 ~= 0
        local factor, w, h
        if source and requested ~= nil then
            w, h = source:getWidth(), source:getHeight()
            -- Rotated, the buffer's w/h land on the screen's h/w; scale to fit
            -- must divide the swapped pair. Upright divides them straight.
            if rotated then
                factor = requested == 0 and math.min(this.width / h, this.height / w) or requested
            else
                factor = requested == 0 and math.min(this.width / w, this.height / h) or requested
            end
        end
        local scaled, used_prescaled
        if factor and factor > 0 and factor < 1 then
            local tw, th = math.max(1, math.floor(w * factor)), math.max(1, math.floor(h * factor))
            if requested == 0 and take_prescaled then
                local hit = take_prescaled(w, h, tw, th, angle)
                if hit then
                    scaled, used_prescaled = hit, true
                    this.image, this.image_disposable, this.scale_factor = scaled, true, 1
                end
            end
            if not scaled then
                local result = Perf.scaleBlitBufferFast(source, tw, th)
                if result and result ~= source then
                    scaled = result
                    this.image, this.image_disposable, this.scale_factor = scaled, true, 1
                    if requested == 0 and save_prescaled then
                        save_prescaled(w, h, tw, th, angle, scaled)
                    end
                end
            end
        end
        local ok, err = pcall(render, this)
        this.image, this.image_disposable = source, disposable
        if not ok then
            if this._bb and this._bb ~= source and this._bb_disposable then
                this._bb:free()
            elseif scaled and not this._bb then
                scaled:free()
            end
            this._bb, this._bb_disposable = nil, false
            this.scale_factor, this._initial_scale_factor = requested, requested
            this._img_w, this._img_h, this._bb_w, this._bb_h = nil, nil, nil, nil
            error(err, 0)
        end
        if scaled then
            this.scale_factor = factor
            this._initial_scale_factor = requested
            -- The stock renderer only saw the shrunken buffer, so the source
            -- size it would normally record has to be restored by hand --
            -- swapped when a rotation is part of this render.
            if rotated then
                this._img_w, this._img_h = h, w
            else
                this._img_w, this._img_h = w, h
            end
        end
        local suffix = ""
        if scaled then
            if used_prescaled then
                suffix = rotated and " (prescaled before rotation)" or " (prescaled)"
            else
                suffix = rotated and " (scale before rotation)" or " (scale)"
            end
        end
        local display_ms = math.floor((now() - started) * 1000)
        log("display: %d ms%s", display_ms, suffix)
        if on_display then
            on_display(display_ms, used_prescaled and true or false, scaled ~= nil)
        end
    end
end

-- Reassemble cached halves without allocating copies of either input.
-- When left_meta and right_meta carry original sheet placement and clean margin
-- background colors (0 or 255), cropped halves are restored onto a full spread
-- canvas at their exact source coordinates. Output belongs to the viewer.
function Perf.joinHalves(left, right, left_meta, right_meta)
    if left:getType() ~= right:getType() then return nil end
    local Blitbuffer = require("ffi/blitbuffer")
    if left_meta and right_meta
        and left_meta.sheet_w and left_meta.sheet_h
        and left_meta.sheet_w == right_meta.sheet_w
        and left_meta.sheet_h == right_meta.sheet_h
        and left_meta.bg ~= nil and right_meta.bg ~= nil then
        local sw, sh = left_meta.sheet_w, left_meta.sheet_h
        local lw, lh = left:getWidth(), left:getHeight()
        local rw, rh = right:getWidth(), right:getHeight()
        if sw < 2 or sh < 1 then return nil end
        if left_meta.x < 0 or left_meta.y < 0 or left_meta.x + lw > sw or left_meta.y + lh > sh then
            return nil
        end
        if right_meta.x < 0 or right_meta.y < 0 or right_meta.x + rw > sw or right_meta.y + rh > sh then
            return nil
        end
        local bpp = math.max(1, math.floor(left.stride / math.max(1, lw)))
        if sw * bpp * sh > STASH_ENTRY_MAX_BYTES then return nil end
        local out
        local ok = pcall(function()
            out = Blitbuffer.new(sw, sh, left:getType())
            if not out then return end
            if not Perf.canStash(out) then out:free(); out = nil; return end
            local split_x = math.floor(sw / 2)
            local lcol = left_meta.bg == 0 and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
            local rcol = right_meta.bg == 0 and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
            out:paintRect(0, 0, split_x, sh, lcol)
            out:paintRect(split_x, 0, sw - split_x, sh, rcol)
            out:blitFrom(left, left_meta.x, left_meta.y, 0, 0, lw, lh)
            out:blitFrom(right, right_meta.x, right_meta.y, 0, 0, rw, rh)
        end)
        if not ok then
            if out then out:free() end
            return nil
        end
        return out
    end
    if left:getHeight() ~= right:getHeight()
        or left.stride * left.h + right.stride * right.h > STASH_ENTRY_MAX_BYTES then
        return nil
    end
    local out
    local ok = pcall(function()
        local w, h = left:getWidth(), left:getHeight()
        out = Blitbuffer.new(w + right:getWidth(), h, left:getType())
        if not out then return end
        if not Perf.canStash(out) then out:free(); out = nil; return end
        out:blitFrom(left, 0, 0, 0, 0, w, h)
        out:blitFrom(right, w, 0, 0, 0, right:getWidth(), h)
    end)
    if not ok then
        if out then out:free() end
        return nil
    end
    return out
end

local function entrySize(v)
    return type(v) == "number" and v or #v
end

-- Decide admission before changing the cache. Protect the current page and
-- strictly prioritize leading (ahead) pages over trailing (behind) pages so
-- background backfill never evicts a freshly downloaded forward page.
function Perf.rawAdmission(cache, target, size, current, budget, direction)
    if size > budget then return nil end
    local total, entries, candidates = size, 1, {}
    local distance = math.abs(target - current)
    local has_dir = direction and direction ~= 0
    local target_behind = has_dir and (target - current) * direction < 0
    for index, data in pairs(cache) do
        if index ~= target then
            total = total + entrySize(data)
            entries = entries + 1
            if index ~= current then
                local index_behind = has_dir and (index - current) * direction < 0
                local lower_prio
                if has_dir then
                    lower_prio = (index_behind and not target_behind)
                        or (index_behind == target_behind and math.abs(index - current) > distance)
                else
                    lower_prio = math.abs(index - current) > distance
                end
                if lower_prio then
                    candidates[#candidates + 1] = index
                end
            end
        end
    end
    table.sort(candidates, function(a, b)
        if has_dir then
            local a_behind = (a - current) * direction < 0
            local b_behind = (b - current) * direction < 0
            if a_behind ~= b_behind then return a_behind end
        end
        local da, db = math.abs(a - current), math.abs(b - current)
        if da ~= db then return da > db end
        return has_dir and (a - current) * direction < (b - current) * direction or false
    end)
    local evict = {}
    for _, index in ipairs(candidates) do
        if total <= budget then break end
        total = total - entrySize(cache[index])
        entries = entries - 1
        evict[#evict + 1] = index
    end
    -- Only an immediate leading pair gets headroom; never grow the whole window.
    local pair = direction and target == current + direction and cache[current]
        and entries == 2 and total <= budget + math.floor(budget / 4)
    return (total <= budget or pair) and evict or nil
end

function Perf.prefetchTarget(cache, current, count, ahead, behind, direction, budget, on_disk, known_sizes, inflight)
    local bytes, entries = 0, 0
    for _, data in pairs(cache) do bytes, entries = bytes + #data, entries + 1 end
    local estimate = entries > 0 and math.ceil(bytes / entries) or 256 * 1024
    -- Account for pages already in flight on another lane so a second worker
    -- does not download a multi-megabyte page doomed to fail budget admission.
    local effective_cache = cache
    if inflight and next(inflight) ~= nil then
        local stub_cache = {}
        for k, v in pairs(cache) do stub_cache[k] = v end
        local pending = {}
        for index in pairs(inflight) do
            if not stub_cache[index] then pending[#pending + 1] = index end
        end
        table.sort(pending, function(a, b)
            return math.abs(a - current) < math.abs(b - current)
        end)
        for _, index in ipairs(pending) do
            local size = (known_sizes and known_sizes[index]) or estimate
            local evict = Perf.rawAdmission(stub_cache, index, size, current, budget, direction)
            if evict then
                for _, old in ipairs(evict) do stub_cache[old] = nil end
                stub_cache[index] = size
            end
        end
        effective_cache = stub_cache
    end
    local blocked
    local function scan(sign, depth)
        for offset = 1, depth do
            local index = current + offset * sign
            if index >= 0 and index < count and not cache[index] and not on_disk(index) then
                local size = (known_sizes and known_sizes[index]) or estimate
                if Perf.rawAdmission(effective_cache, index, size, current, budget, direction) then
                    return index
                end
                blocked = blocked or index
            end
        end
    end
    local target
    if direction < 0 then target = scan(-1, ahead) or scan(1, behind)
    else target = scan(1, ahead) or scan(-1, behind) end
    return target, not target and blocked or nil
end

-- Fast 256-byte FFI LUT gamma curve for 8-bit grayscale (TYPE_BB8) buffers.
-- Matches MuPDF's fz_gamma_pixmap(ctx, pix, gamma) bit-for-bit
-- (floor((i / 255)^gamma * 255), verified 0/1280 diffs across gamma 1.5..4.0
-- on Kobo) while avoiding MuPDF context/pixmap overhead and processing 4 pixels
-- per loop iteration via a branchless uint32_t word loop.
local gamma8_lut_cache = {}

function Perf.getGamma8Lut(gamma_value)
    local key = math.floor((tonumber(gamma_value) or 1) * 1000 + 0.5)
    local lut = gamma8_lut_cache[key]
    if lut then return lut end
    local ffi = require("ffi")
    lut = ffi.new("uint8_t[256]")
    local g = tonumber(gamma_value) or 1
    for i = 0, 255 do
        local v = math.floor(math.pow(i / 255, g) * 255)
        if v < 0 then v = 0 elseif v > 255 then v = 255 end
        lut[i] = v
    end
    gamma8_lut_cache[key] = lut
    return lut
end

function Perf.applyGamma8(bb, gamma_value)
    if not bb then return nil end
    local g = tonumber(gamma_value) or 1
    if math.abs(g - 1) < 1e-6 then return bb end
    local ffi = require("ffi")
    local bit = require("bit")
    local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift
    local lut = Perf.getGamma8Lut(g)
    local bw, bh, stride = bb:getWidth(), bb:getHeight(), tonumber(bb.stride)
    if bw < 1 or bh < 1 then return bb end
    local base = ffi.cast("uint8_t*", bb.data)
    if stride == bw then
        local total = bw * bh
        local n32 = math.floor(total / 4)
        local p32 = ffi.cast("uint32_t*", base)
        for i = 0, n32 - 1 do
            local v = p32[i]
            local b0 = lut[band(v, 255)]
            local b1 = lut[band(rshift(v, 8), 255)]
            local b2 = lut[band(rshift(v, 16), 255)]
            local b3 = lut[rshift(v, 24)]
            p32[i] = bor(b0, lshift(b1, 8), lshift(b2, 16), lshift(b3, 24))
        end
        for i = n32 * 4, total - 1 do
            base[i] = lut[base[i]]
        end
        return bb
    end
    local w32 = math.floor(bw / 4)
    local tail_start = w32 * 4
    for y = 0, bh - 1 do
        local row = base + y * stride
        local p32 = ffi.cast("uint32_t*", row)
        for x = 0, w32 - 1 do
            local v = p32[x]
            local b0 = lut[band(v, 255)]
            local b1 = lut[band(rshift(v, 8), 255)]
            local b2 = lut[band(rshift(v, 16), 255)]
            local b3 = lut[rshift(v, 24)]
            p32[x] = bor(b0, lshift(b1, 8), lshift(b2, 16), lshift(b3, 24))
        end
        for x = tail_start, bw - 1 do
            row[x] = lut[row[x]]
        end
    end
    return bb
end

return Perf
