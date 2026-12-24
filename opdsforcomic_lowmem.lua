-- Bounded decoders for oversized images on monochrome readers. Native APIs
-- used here contain their own error handling; no longjmp crosses Lua frames.

--- How much larger than the panel a decoded page is kept.
---
--- 1.15, and not more, because the headroom is *not* for zooming. The reader
--- said they hardly ever zoom (2026-11-16), so paying for a 3x margin buys
--- nothing they use. What the margin does have to cover is auto crop, which
--- trims 3-7% of the page area (measured `crop 2123x3059 -> 109,31..2123,3027`):
--- decoding exactly to the panel would leave a cropped page ~4% short and
--- force an upscale on paint, which is the one way this change could look
--- worse than what it replaces. 1.15 keeps a 1.1x margin after the worst crop
--- seen, and still leaves native pixels up to 1.77x on screen for the odd
--- close look.
---
--- The old target was a flat 8 MiB, sized so a 4000x3000 scan (8,386,752 B)
--- would just fit. The panel on those devices is 1404x1855 = 2.6 MB, so 68 of
--- 113 pages in the dev.7 log decoded larger than the screen, the worst at
--- 3.15x, and every page then paid a second shrink before painting (measured
--- median 158 ms, 71 pages).
---
--- Cost: zooming past ~1.77x now interpolates instead of showing real pixels.
--- Raise PANEL_ZOOM to 1.3-2.0 if that turns out to matter; scale time is
--- output-bound, so it grows roughly with the square of this number.
local PANEL_ZOOM = 1.15

--- The decode target, in greyscale bytes (one byte is one pixel).
---
--- Read from the panel rather than hard-coded: the same build ships to readers
--- with different screens, and getRawSize is orientation-independent, so the
--- budget does not change when the reader rotates.
local function panelBudget()
    local ok, size = pcall(function()
        return require("device").screen:getSize()
    end)
    if ok and size and size.w and size.h and size.w > 0 and size.h > 0 then
        local pixels = size.w * size.h * PANEL_ZOOM * PANEL_ZOOM
        -- Never let a tiny panel budget *less* than a phone-sized page, and
        -- never let an odd screen ask for more than the old flat cap.
        return math.max(2 * 1024 * 1024, math.min(math.floor(pixels), 8 * 1024 * 1024))
    end
    -- No device (unit tests, bare lupa): keep the old behaviour rather than
    -- guessing, so the numeric tests stay meaningful.
    return 8 * 1024 * 1024
end

local Lowmem = {OUTPUT_BYTES = panelBudget(), WORK_BYTES = 64 * 1024 * 1024}
Lowmem.PANEL_ZOOM = PANEL_ZOOM
local png_api, jpeg_api

--- Reduction factor below which the resize uses Leptonica's area-average map.
--- Above it a bilinear pass is several times faster and keeps the line art of
--- a mild reduction well enough. See the call site in decodePng.
local AREA_MAP_BELOW = 0.55
Lowmem.AREA_MAP_BELOW = AREA_MAP_BELOW

function Lowmem.targetSize(w, h, channels, budget)
    local limit = budget or Lowmem.OUTPUT_BYTES
    -- OUTPUT_BYTES is a *pixel* budget, counted in greyscale bytes. The ratio
    -- therefore ignores channels on purpose: an RGBA sheet costs 4x the memory
    -- but should keep the same pixel count. Dividing by channels here (as this
    -- did before) shrank an alpha PNG to a quarter of a grey page's pixels at
    -- the same budget, which is not what the budget is asking for.
    local ratio = math.min(1, math.sqrt(limit / (w * h)))
    local tw, th = math.max(1, math.floor(w * ratio)), math.max(1, math.floor(h * ratio))
    -- Clamping a very thin image's short side to one pixel can exceed the
    -- area budget; constrain its long side after that rounding.
    if tw * th > limit then
        if tw < th then th = math.floor(limit / tw)
        else tw = math.floor(limit / th) end
    end
    return tw, th
end

local function fail(kind, detail)
    error({kind = kind, detail = detail}, 0)
end

local function errorResult(err)
    local kind, detail = require("opdsforcomic_image").errorKind(err)
    return nil, kind, detail
end

-- Peak resident set in KiB, straight from procfs. Only the oversized path asks:
-- how close a 21.8 Mpx inflate comes to the ceiling is what decides whether a
-- background decode could ever hold the same sheet in the parent process.
local function peakRssKb()
    local file = io.open("/proc/self/status", "r")
    if not file then return 0 end
    local hwm = 0
    for line in file:lines() do
        local value = line:match("^VmHWM:%s*(%d+)")
        if value then hwm = tonumber(value) or 0; break end
    end
    file:close()
    return hwm
end

local function pngBackend()
    if png_api then return png_api end
    local ffi = require("ffi")
    require("ffi/leptonica_h")
    if not pcall(ffi.typeof, "opds_png_image") then
        ffi.cdef[[
        typedef struct {
            void *opaque;
            unsigned int version, width, height, format, flags, colormap_entries, warning_or_error;
            char message[64];
        } opds_png_image;
        int png_image_begin_read_from_memory(opds_png_image *, const void *, size_t);
        int png_image_finish_read(opds_png_image *, const void *, void *, int, void *);
        void png_image_free(opds_png_image *);
        PIX *pixCreate(l_int32, l_int32, l_int32);
        l_uint32 *pixGetData(PIX *);
        l_int32 pixGetWpl(const PIX *);
        l_ok pixSetSpp(PIX *, l_int32);
        l_ok pixEndianByteSwap(PIX *);
        PIX *pixScaleAreaMap(PIX *, l_float32, l_float32);
        PIX *pixScaleGrayLI(PIX *, l_float32, l_float32);
        PIX *pixScaleColorLI(PIX *, l_float32, l_float32);
        PIX *pixGetRGBComponent(PIX *, l_int32);
        l_ok pixSetRGBComponent(PIX *, PIX *, l_int32);
        ]]
    end
    local P, L = ffi.loadlib("png16", 16), ffi.loadlib("leptonica", "6")
    -- Resolve symbols before allocating decoder state or pixel storage.
    assert(P.png_image_begin_read_from_memory and P.png_image_finish_read and P.png_image_free)
    assert(L.pixCreate and L.pixScaleAreaMap and L.pixScaleGrayLI and L.pixScaleColorLI)
    assert(L.pixSetSpp and L.pixEndianByteSwap and L.pixGetData and L.pixGetWpl)
    assert(L.pixGetRGBComponent and L.pixSetRGBComponent)
    png_api = {ffi = ffi, P = P, L = L, BB = require("ffi/blitbuffer")}
    return png_api
end

function Lowmem.decodePNG(data, log, is_split)
    local loaded, api = pcall(pngBackend)
    if not loaded then return nil, "backend", tostring(api) end
    local ffi, P, L, BB = api.ffi, api.P, api.L, api.BB
    local state = ffi.new("opds_png_image", {version = 1})
    local source, scaled = ffi.new("PIX*[1]"), ffi.new("PIX*[1]")
    local alpha_source, alpha_scaled = ffi.new("PIX*[1]"), ffi.new("PIX*[1]")
    local output
    local ok, err = pcall(function()
        -- Timestamps come from the same clock the page-turn instrumentation
        -- uses, but stay a function-local so no module upvalue grows (the
        -- 60-upvalue ceiling is real and silent when exceeded).
        local clock = require("ffi/util").getTimestamp
        if P.png_image_begin_read_from_memory(state, data, #data) == 0 then
            fail("decode", ffi.string(state.message))
        end
        local w, h = tonumber(state.width), tonumber(state.height)
        -- Keep alpha-bearing images in RGBA: interpolate premultiplied channels
        -- together instead of flattening transparent artwork onto a background.
        local alpha = require("bit").band(state.format, 1) ~= 0
        local channels = alpha and 4 or 1
        local stride = math.ceil(w * channels / 4) * 4
        local spread_png = is_split and h > 0 and (w / h) >= 1.15 and (w / h) <= 2.1
        local output_budget = spread_png and math.min(Lowmem.OUTPUT_BYTES * 2, 8 * 1024 * 1024) or Lowmem.OUTPUT_BYTES
        local work_bytes = alpha and (stride * h + w * h + output_budget * 4) or (stride * h)
        if w < 1 or h < 1 or work_bytes > Lowmem.WORK_BYTES then
            fail("budget", "PNG decoded pixels exceed the 64 MiB working budget")
        end
        source[0] = L.pixCreate(w, h, alpha and 32 or 8)
        if source[0] == nil then fail("memory", "cannot allocate PNG pixel buffer") end
        if alpha then L.pixSetSpp(source[0], 4) end
        state.format = alpha and 3 or 0 -- straight sRGB RGBA, or sRGB grayscale
        -- libpng inflates the whole sheet to source pixels; the matching
        -- resample below is charged separately so the two costs stay visible.
        local inflate_started = clock()
        if P.png_image_finish_read(state, nil, L.pixGetData(source[0]), stride, nil) == 0 then
            local detail = ffi.string(state.message)
            local kind = require("opdsforcomic_image").errorKind(detail)
            fail(kind == "memory" and kind or "decode", detail)
        end
        local inflate_ms = math.floor((clock() - inflate_started) * 1000)
        -- Alpha premultiplication and the in-place endian swap are O(source
        -- pixels) too. Grouped as one "prep" figure so a slow pass here cannot
        -- hide inside a field named for a different stage.
        local prep_started = clock()
        if alpha then
            -- libpng's optimized associated-alpha mode mixes linear-light and
            -- sRGB samples. BB instead needs ordinary sRGB byte premultiplication.
            local p = ffi.cast("unsigned char*", L.pixGetData(source[0]))
            for i = 0, w * h * 4 - 4, 4 do
                local a = p[i + 3]
                if a < 255 then
                    p[i] = math.floor((p[i] * a + 127) / 255)
                    p[i + 1] = math.floor((p[i + 1] * a + 127) / 255)
                    p[i + 2] = math.floor((p[i + 2] * a + 127) / 255)
                end
            end
        end
        local tw, th = Lowmem.targetSize(w, h, channels, output_budget)
        local sx, sy = tw / w, th / h
        local filter
        local function resize(pix, is_gray)
            -- The generic scaler copies even plain 8bpp input. Calling the
            -- matching filter directly avoids another full grayscale sheet.
            --
            -- Area averaging is the only filter in the set that pre-filters,
            -- and it is also by far the slowest: a 5474x3980 sheet measured
            -- 1764 ms at 0.62 on the device, which is 62% of the whole decode
            -- and the reason those chapters cost 3.1 s a page. A mild
            -- reduction like that 0.62 keeps more of the line art with a
            -- bilinear pass than the wait is worth, so the threshold sits at
            -- 0.55 instead of 0.7; anything stronger stays on area sampling.
            if math.max(sx, sy) < AREA_MAP_BELOW then
                filter = "area"
                return L.pixScaleAreaMap(pix, sx, sy)
            end
            filter = "bilinear"
            if is_gray then return L.pixScaleGrayLI(pix, sx, sy) end
            return L.pixScaleColorLI(pix, sx, sy)
        end
        -- Leptonica's raster uses MSB-first words. Swap in place, with no second
        -- full-size image; pixScale chooses area sampling for strong reductions.
        L.pixEndianByteSwap(source[0])
        local prep_ms = math.floor((clock() - prep_started) * 1000)
        local scale_started = clock()
        if alpha then
            -- Leptonica's automatic alpha transfer calls pixScale, which
            -- sharpens alpha even when the outer RGB resize disables it.
            -- Resize both planes explicitly with identical unsharpened filters.
            alpha_source[0] = L.pixGetRGBComponent(source[0], 3) -- L_ALPHA_CHANNEL
            if alpha_source[0] == nil then fail("memory", "cannot allocate alpha plane") end
            L.pixSetSpp(source[0], 3)
            scaled[0] = resize(source[0], false)
        else
            scaled[0] = resize(source[0], true)
        end
        if scaled[0] == nil then fail("memory", "cannot allocate resized PNG") end
        L.pixDestroy(source)
        if alpha then
            alpha_scaled[0] = resize(alpha_source[0], true)
            if alpha_scaled[0] == nil then fail("memory", "cannot allocate resized alpha") end
            L.pixDestroy(alpha_source)
            if L.pixSetRGBComponent(scaled[0], alpha_scaled[0], 3) ~= 0 then
                fail("render", "cannot attach resized alpha plane")
            end
            L.pixSetSpp(scaled[0], 4)
            L.pixDestroy(alpha_scaled)
        end
        local scale_ms = math.floor((clock() - scale_started) * 1000)
        local tail_started = clock()
        L.pixEndianByteSwap(scaled[0])
        tw, th = L.pixGetWidth(scaled[0]), L.pixGetHeight(scaled[0])
        local kind = alpha and BB.TYPE_BBRGB32 or BB.TYPE_BB8
        local view = BB.new(tw, th, kind, L.pixGetData(scaled[0]), L.pixGetWpl(scaled[0]) * 4)
        output = BB.new(tw, th, kind)
        output:blitFrom(view, 0, 0, 0, 0, tw, th)
        if alpha and require("ffi/mupdf").bgr then
            local p = ffi.cast("unsigned char*", output.data)
            for i = 0, tw * th * 4 - 4, 4 do p[i], p[i + 2] = p[i + 2], p[i] end
        end
        local tail_ms = math.floor((clock() - tail_started) * 1000)
        if log then log("lowmem: PNG %dx%d -> %dx%d, %d px of %d budget (inflate %d ms, prep %d ms, scale %d ms %s, tail %d ms, peak %d KB)%s",
            w, h, tw, th, tw * th, output_budget, inflate_ms, prep_ms, scale_ms,
            tostring(filter or "?"), tail_ms,
            peakRssKb(), alpha and " (alpha retained)" or " (direct gray)") end
    end)
    P.png_image_free(state)
    L.pixDestroy(alpha_scaled)
    L.pixDestroy(alpha_source)
    L.pixDestroy(scaled)
    L.pixDestroy(source)
    if not ok then
        if output then output:free() end
        return errorResult(err)
    end
    return output
end

local function jpegBackend()
    if jpeg_api then return jpeg_api end
    local ffi = require("ffi")
    require("ffi/turbojpeg_h")
    if not pcall(ffi.typeof, "opds_tjscalingfactor") then
        ffi.cdef[[
        typedef struct { int num, denom; } opds_tjscalingfactor;
        opds_tjscalingfactor *tj3GetScalingFactors(int *);
        int tj3SetScalingFactor(tjhandle, opds_tjscalingfactor);
        ]]
    end
    local J = ffi.loadlib("turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg")
    local init = pcall(function() return J.tj3Init end) and J.tj3Init or function(t)
        return J.tj3InitVersion(t, J.TURBOJPEG_VERSION_NUMBER)
    end
    assert(J.tj3GetScalingFactors and J.tj3SetScalingFactor)
    jpeg_api = {ffi = ffi, J = J, init = init, BB = require("ffi/blitbuffer")}
    return jpeg_api
end

function Lowmem.decodeJPEG(data, log)
    local loaded, api = pcall(jpegBackend)
    if not loaded then return nil, "backend", tostring(api) end
    local ffi, J, BB = api.ffi, api.J, api.BB
    local handle, output
    local ok, err = pcall(function()
        local clock = require("ffi/util").getTimestamp
        handle = api.init(J.TJINIT_DECOMPRESS)
        if handle == nil then fail("memory", "cannot allocate JPEG decoder") end
        local function checked(result)
            if result < 0 then
                local detail = ffi.string(J.tj3GetErrorStr(handle))
                local lower = detail:lower()
                if lower:find("memory limit", 1, true) or lower:find("backing store", 1, true)
                    or lower:find("too many scans", 1, true) or lower:find("scan limit", 1, true) then
                    fail("budget", detail)
                end
                if lower:find("unsupported", 1, true) or lower:find("not supported", 1, true) then
                    fail("backend", detail)
                end
                local kind = require("opdsforcomic_image").errorKind(detail)
                fail(kind == "memory" and kind or "decode", detail)
            end
        end
        -- Coefficient storage for progressive JPEGs also needs a bound.
        checked(J.tj3Set(handle, J.TJPARAM_MAXMEMORY, 32))
        checked(J.tj3Set(handle, J.TJPARAM_SCANLIMIT, 100))
        checked(J.tj3DecompressHeader(handle, data, #data))
        local w, h = J.tj3Get(handle, J.TJPARAM_JPEGWIDTH), J.tj3Get(handle, J.TJPARAM_JPEGHEIGHT)
        if w < 1 or h < 1 or w * h > Lowmem.WORK_BYTES then
            fail("budget", "JPEG dimensions exceed the low-memory working budget")
        end
        local count = ffi.new("int[1]")
        local factors, best, best_pixels = J.tj3GetScalingFactors(count), nil, 0
        if factors == nil then fail("backend", "JPEG scaling factors unavailable") end
        -- Deliberately NOT Lowmem.OUTPUT_BYTES. TurboJPEG can only scale by
        -- 1, 1/2, 1/4, 1/8 ..., and the panel-derived budget lands *between*
        -- two of those rungs: for a 6191x4400 sheet the 1/2 rung is 6.8 Mp and
        -- the 1/4 rung is 1.7 Mp, so budgeting 4.4 Mp would pick 1/4 and hand
        -- the viewer fewer pixels than the screen has -- it would then be
        -- upscaled on paint and look worse for a saving that only matters on
        -- the PNG path (JPEG already decodes at 31 Mp/s, PNG is the 3 s one).
        -- So JPEG keeps the flat cap and stays on the 1/2 rung.
        local JPEG_BUDGET = 8 * 1024 * 1024
        local tw, th
        for i = 0, count[0] - 1 do
            local f = factors[i]
            local cw, ch = math.ceil(w * f.num / f.denom), math.ceil(h * f.num / f.denom)
            local pixels = cw * ch
            if f.num <= f.denom and pixels <= JPEG_BUDGET and pixels > best_pixels then
                best, best_pixels, tw, th = f, pixels, cw, ch
            end
        end
        if not best then fail("budget", "JPEG cannot fit the low-memory output budget") end
        checked(J.tj3SetScalingFactor(handle, best))
        output = BB.new(tw, th, BB.TYPE_BB8)
        -- TurboJPEG scales while it decompresses, so there is a single block
        -- here rather than separate inflate/resample stages. Reported anyway so
        -- the two backends can be compared on the same log line shape.
        local decode_started = clock()
        checked(J.tj3Decompress8(handle, data, #data, ffi.cast("unsigned char*", output.data),
            output.stride, J.TJPF_GRAY))
        local decode_ms = math.floor((clock() - decode_started) * 1000)
        if log then log("lowmem: JPEG %dx%d -> %dx%d, %d px of %d budget (decode %d ms, peak %d KB)",
            w, h, tw, th, tw * th, JPEG_BUDGET, decode_ms, peakRssKb()) end
    end)
    if handle ~= nil then J.tj3Destroy(handle) end
    if not ok then
        if output then output:free() end
        return errorResult(err)
    end
    return output
end

return Lowmem
