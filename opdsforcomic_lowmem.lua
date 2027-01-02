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

local Lowmem = {
    OUTPUT_BYTES = panelBudget(),
    WORK_BYTES = 64 * 1024 * 1024,
    STREAM_MAX_PIXELS = 512 * 1024 * 1024,
    STREAM_MAX_DIM = 65536,
    STREAM_BAND_BYTES = 4 * 1024 * 1024,
    EARLY_DC_COEFF_BYTES = 180 * 1024 * 1024,
    EARLY_DC_MIN_LONG = 5600,
    EARLY_DC_MIN_SHORT = 4000,
    in_subprocess = false,
}
Lowmem.PANEL_ZOOM = PANEL_ZOOM
local png_api, png_stream_api, jpeg_api
local stream_xfer_seq = 0

--- Reduction factor below which the resize uses Leptonica's anti-aliased
--- smoothing scaler (pixScaleSmooth). Benchmarks on Kobo Aura One LE show
--- pixScaleSmooth is 2.5-3x faster than pixScaleAreaMap / pixScaleGrayLI below
--- 0.70 (626-810 ms vs 1933 ms on 9034x6480 -> 3113x2233, 433 ms vs 1143 ms on
--- 5474x3980 -> 3113x2233) with zero extra full-sheet intermediate allocation.
--- Above 0.70 bilinear stays sharper on mild reductions and avoids Leptonica's
--- `< 0.7` warning. AREA_MAP_BELOW is kept exported for legacy diagnostics.
local AREA_MAP_BELOW = 0.55
local SMOOTH_BELOW = 0.70
Lowmem.AREA_MAP_BELOW = AREA_MAP_BELOW
Lowmem.SMOOTH_BELOW = SMOOTH_BELOW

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

--- Computes exact 1:1 viewport target dimensions when both Auto-Crop and Panel
--- Zoom are disabled, so each single page or split half fits directly inside
--- `(fit_w, fit_h)` with `factor >= 1.0` and bypasses secondary UI scaling.
function Lowmem.exactFitTarget(w, h, spread_png, fit_w, fit_h, budget)
    if not w or not h or w < 1 or h < 1 or not fit_w or not fit_h or fit_w < 1 or fit_h < 1 then
        return Lowmem.targetSize(w, h, 1, budget)
    end
    local limit = budget or Lowmem.OUTPUT_BYTES
    local tw, th
    if spread_png then
        local ratio = math.min(1, fit_w / (w * 0.5), fit_h / h)
        tw = math.max(2, math.floor(w * ratio / 2) * 2)
        th = math.max(1, math.floor(h * ratio))
    else
        local short_s, long_s = math.min(fit_w, fit_h), math.max(fit_w, fit_h)
        local box_w, box_h = (w > h) and long_s or short_s, (w > h) and short_s or long_s
        local ratio = math.min(1, box_w / w, box_h / h)
        tw = math.max(1, math.floor(w * ratio))
        th = math.max(1, math.floor(h * ratio))
    end
    if tw * th > limit then
        return Lowmem.targetSize(w, h, 1, limit)
    end
    return tw, th
end

--- Splits a full-size source sheet (w x h) into contiguous horizontal bands
--- aligned to integer output rows (tw x th) so each source strip fits within
--- `band_bytes` (~4 MiB) of working RAM. Pure Lua for direct unit testing.
function Lowmem.streamPlan(w, h, tw, th, band_bytes)
    band_bytes = band_bytes or Lowmem.STREAM_BAND_BYTES
    if w < 1 or h < 1 or tw < 1 or th < 1 then return {} end
    local row_stride = math.max(1, math.ceil(w / 4) * 4)
    local max_src_rows = math.max(1, math.floor(band_bytes / row_stride))
    local out_step = math.max(8, math.min(th, math.floor(max_src_rows * th / h)))
    local bands, dy = {}, 0
    while dy < th do
        local dy1 = math.min(th, dy + out_step)
        if th - dy1 > 0 and th - dy1 < 8 then dy1 = th end
        local sy0 = math.floor(dy * h / th)
        local sy1 = (dy1 == th) and h or math.floor(dy1 * h / th)
        if sy1 > sy0 then
            bands[#bands + 1] = { dy0 = dy, dy1 = dy1, sy0 = sy0, sy1 = sy1 }
        end
        dy = dy1
    end
    return bands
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
        PIX *pixScaleAreaMap2(PIX *);
        PIX *pixScaleSmooth(PIX *, l_float32, l_float32);
        PIX *pixScaleGrayLI(PIX *, l_float32, l_float32);
        PIX *pixScaleColorLI(PIX *, l_float32, l_float32);
        PIX *pixGetRGBComponent(PIX *, l_int32);
        l_ok pixSetRGBComponent(PIX *, PIX *, l_int32);
        ]]
    end
    local P, L = ffi.loadlib("png16", 16), ffi.loadlib("leptonica", "6")
    -- Resolve symbols before allocating decoder state or pixel storage.
    assert(P.png_image_begin_read_from_memory and P.png_image_finish_read and P.png_image_free)
    assert(L.pixCreate and L.pixScaleAreaMap and L.pixScaleAreaMap2 and L.pixScaleSmooth and L.pixScaleGrayLI and L.pixScaleColorLI)
    assert(L.pixSetSpp and L.pixEndianByteSwap and L.pixGetData and L.pixGetWpl)
    assert(L.pixGetRGBComponent and L.pixSetRGBComponent)
    png_api = {ffi = ffi, P = P, L = L, BB = require("ffi/blitbuffer")}
    return png_api
end

local function pngStreamBackend()
    if png_stream_api then return png_stream_api end
    local base = pngBackend()
    local ffi, P, L, BB = base.ffi, base.P, base.L, base.BB
    local C = ffi.C
    if not pcall(function() return C.fmemopen end) then
        pcall(ffi.cdef, "void *fmemopen(void *, size_t, const char *);")
    end
    if not pcall(function() return C.fclose end) then
        pcall(ffi.cdef, "int fclose(void *);")
    end
    if not pcall(ffi.typeof, "opds_png_color_16") then
        ffi.cdef[[
        typedef struct { unsigned char index; unsigned short red, green, blue, gray; } opds_png_color_16;
        const char *png_get_libpng_ver(void *);
        void *png_create_read_struct(const char *, void *, void *, void *);
        void *png_create_info_struct(void *);
        void png_destroy_read_struct(void **, void **, void **);
        void png_init_io(void *, void *);
        void png_read_info(void *, void *);
        unsigned int png_get_IHDR(void *, void *, unsigned int *, unsigned int *, int *, int *, int *, int *, int *);
        unsigned int png_get_valid(void *, void *, unsigned int);
        void png_set_strip_16(void *);
        void png_set_palette_to_rgb(void *);
        void png_set_expand_gray_1_2_4_to_8(void *);
        void png_set_tRNS_to_alpha(void *);
        void png_set_background(void *, const opds_png_color_16 *, int, int, double);
        void png_set_rgb_to_gray(void *, int, double, double);
        void png_read_update_info(void *, void *);
        size_t png_get_rowbytes(void *, void *);
        void png_read_row(void *, unsigned char *, unsigned char *);
        void png_read_end(void *, void *);
        ]]
    end
    assert(C.fmemopen and C.fclose and P.png_get_libpng_ver and P.png_create_read_struct)
    assert(P.png_init_io and P.png_read_info and P.png_get_IHDR and P.png_read_row and P.png_read_end)
    png_stream_api = {
        ffi = ffi, C = C, P = P, L = L, BB = BB,
        ver = ffi.string(P.png_get_libpng_ver(nil)),
    }
    return png_stream_api
end

-- Decodes an oversized (>64 MiB) non-interlaced PNG in ~4 MiB horizontal strips
-- directly into the compact grayscale target BlitBuffer (~10-16 MiB peak RAM
-- even for 256-512 Mpx sheets). Must ONLY be called inside a disposable subprocess
-- because libpng's row reader signals corrupt IDAT streams via longjmp/abort.
local function decodePNGStreamedInProcess(data, output_budget, log, exact_fit, spread_png)
    local loaded, api = pcall(pngStreamBackend)
    if not loaded then return nil, "backend", tostring(api) end
    local ffi, C, P, L, BB = api.ffi, api.C, api.P, api.L, api.BB
    local clock = require("ffi/util").getTimestamp
    local fp, rp, ip, output
    local band_slot, scaled_slot = ffi.new("PIX*[1]"), ffi.new("PIX*[1]")
    local ok, err = pcall(function()
        local has_ram, mem = require("opdsforcomic_perf").hasSystemRam(
            output_budget + Lowmem.STREAM_BAND_BYTES + 32 * 1024 * 1024)
        if not has_ram then
            fail("memory", string.format("insufficient physical RAM for streamed PNG (%d MB free)",
                math.floor(mem.avail_kb / 1024)))
        end
        fp = C.fmemopen(ffi.cast("void*", data), #data, "rb")
        if fp == nil then fail("memory", "cannot open PNG memory stream") end
        rp = P.png_create_read_struct(api.ver, nil, nil, nil)
        if rp == nil then fail("memory", "cannot allocate libpng read struct") end
        ip = P.png_create_info_struct(rp)
        if ip == nil then fail("memory", "cannot allocate libpng info struct") end
        P.png_init_io(rp, fp)
        P.png_read_info(rp, ip)

        local w_p, h_p = ffi.new("unsigned int[1]"), ffi.new("unsigned int[1]")
        local bd_p, ct_p, it_p = ffi.new("int[1]"), ffi.new("int[1]"), ffi.new("int[1]")
        P.png_get_IHDR(rp, ip, w_p, h_p, bd_p, ct_p, it_p, nil, nil)
        local w, h = tonumber(w_p[0]), tonumber(h_p[0])
        local bd, ct, it = tonumber(bd_p[0]), tonumber(ct_p[0]), tonumber(it_p[0])
        if w < 1 or h < 1 or w > Lowmem.STREAM_MAX_DIM or h > Lowmem.STREAM_MAX_DIM
            or w * h > Lowmem.STREAM_MAX_PIXELS then
            fail("budget", string.format("PNG dimensions (%dx%d = %.1f Mpx) exceed the 512 Mpx streaming budget",
                w, h, (w * h) / 1048576))
        end
        if it ~= 0 then
            fail("budget", "interlaced PNG exceeds the 64 MiB working budget")
        end

        -- Canonical libpng transforms to 8-bit opaque grayscale (flattening any
        -- alpha or tRNS transparency onto white).
        if bd == 16 then P.png_set_strip_16(rp) end
        if ct == 3 then P.png_set_palette_to_rgb(rp) end
        if ct == 0 and bd < 8 then P.png_set_expand_gray_1_2_4_to_8(rp) end
        local has_trns = P.png_get_valid(rp, ip, 0x0010) ~= 0
        if has_trns then P.png_set_tRNS_to_alpha(rp) end
        if ct == 4 or ct == 6 or has_trns then
            local bg = ffi.new("opds_png_color_16", { 0, 255, 255, 255, 255 })
            P.png_set_background(rp, bg, 1, 0, 1.0)
        end
        if ct == 2 or ct == 3 or ct == 6 then
            P.png_set_rgb_to_gray(rp, 1, -1, -1)
        end
        P.png_read_update_info(rp, ip)
        local rowbytes = tonumber(P.png_get_rowbytes(rp, ip))
        if rowbytes ~= w then
            fail("decode", string.format("unexpected streamed PNG rowbytes (%d vs %d)", rowbytes, w))
        end

        local tw, th
        if exact_fit and exact_fit.w and exact_fit.h then
            tw, th = Lowmem.exactFitTarget(w, h, spread_png, exact_fit.w, exact_fit.h, output_budget)
        else
            tw, th = Lowmem.targetSize(w, h, 1, output_budget)
        end
        output = BB.new(tw, th, BB.TYPE_BB8)
        if not output then fail("memory", "cannot allocate streamed PNG output") end
        output:fill(BB.COLOR_WHITE)

        local bands = Lowmem.streamPlan(w, h, tw, th, Lowmem.STREAM_BAND_BYTES)
        local inflate_sec, scale_sec = 0, 0
        for _, b in ipairs(bands) do
            local bh, oh = b.sy1 - b.sy0, b.dy1 - b.dy0
            band_slot[0] = L.pixCreate(w, bh, 8)
            if band_slot[0] == nil then fail("memory", "cannot allocate PNG band buffer") end
            local bptr = ffi.cast("unsigned char*", L.pixGetData(band_slot[0]))
            local bstride = tonumber(L.pixGetWpl(band_slot[0])) * 4
            local t_inf = clock()
            for r = 0, bh - 1 do
                P.png_read_row(rp, bptr + r * bstride, nil)
            end
            inflate_sec = inflate_sec + (clock() - t_inf)

            local t_sc = clock()
            L.pixEndianByteSwap(band_slot[0])
            local sx, sy = tw / w, oh / bh
            if math.max(sx, sy) < SMOOTH_BELOW then
                scaled_slot[0] = L.pixScaleSmooth(band_slot[0], sx, sy)
            else
                scaled_slot[0] = L.pixScaleGrayLI(band_slot[0], sx, sy)
            end
            L.pixDestroy(band_slot)
            if scaled_slot[0] == nil then fail("memory", "cannot scale PNG band") end
            L.pixEndianByteSwap(scaled_slot[0])
            local gw, gh = tonumber(L.pixGetWidth(scaled_slot[0])), tonumber(L.pixGetHeight(scaled_slot[0]))
            local view = BB.new(gw, gh, BB.TYPE_BB8, L.pixGetData(scaled_slot[0]),
                tonumber(L.pixGetWpl(scaled_slot[0])) * 4)
            local cw, ch = math.min(gw, tw), math.min(gh, th - b.dy0)
            output:blitFrom(view, 0, b.dy0, 0, 0, cw, ch)
            if ch > 0 and ch < oh and b.dy0 + oh <= th then
                for extra = ch, oh - 1 do
                    output:blitFrom(output, 0, b.dy0 + extra, 0, b.dy0 + ch - 1, cw, 1)
                end
            end
            L.pixDestroy(scaled_slot)
            scale_sec = scale_sec + (clock() - t_sc)
        end
        P.png_read_end(rp, nil)
        if log then
            log("lowmem: PNG %dx%d -> %dx%d, %d px of %d budget (%d bands, inflate %d ms, scale %d ms, peak %d KB) (streamed gray)",
                w, h, tw, th, tw * th, output_budget, #bands,
                math.floor(inflate_sec * 1000), math.floor(scale_sec * 1000), peakRssKb())
        end
    end)
    L.pixDestroy(scaled_slot)
    L.pixDestroy(band_slot)
    if rp ~= nil then
        local rpa = ffi.new("void*[1]", rp)
        local ipa = ip ~= nil and ffi.new("void*[1]", ip) or nil
        P.png_destroy_read_struct(rpa, ipa, nil)
    end
    if fp ~= nil then C.fclose(fp) end
    if not ok then
        if output then output:free(); output = nil end
        return errorResult(err)
    end
    return output
end

local function ensureStreamPosixCdefs(ffi, C)
    if not pcall(function() return C.prctl end) then
        pcall(ffi.cdef, "int prctl(int option, ...);")
    end
    if not pcall(function() return C.open end) then
        pcall(ffi.cdef, "int open(const char *, int, ...);")
    end
    if not pcall(function() return C.lseek end) then
        pcall(ffi.cdef, "long lseek(int, long, int);")
    end
    if not pcall(function() return C.ftruncate end) then
        pcall(ffi.cdef, "int ftruncate(int, long);")
    end
    if not pcall(ffi.typeof, "struct pollfd") then
        pcall(ffi.cdef, "struct pollfd { int fd; short events; short revents; };")
    end
    if not pcall(function() return C.poll end) then
        pcall(ffi.cdef, "int poll(struct pollfd *, unsigned long, int);")
    end
end

-- Isolates foreground banded streaming PNG decode in a short-lived child
-- process so any libpng longjmp/abort on corrupt data can never crash reader.lua.
local function decodePNGStreamedIsolated(data, w, h, output_budget, log, exact_fit, spread_png)
    local ffi = require("ffi")
    local ffiutil = require("ffi/util")
    if ffi.os ~= "Linux" or not ffiutil.runInSubProcess then
        return nil, "budget", "PNG decoded pixels exceed the 64 MiB working budget"
    end
    local C = ffi.C
    local BB = require("ffi/blitbuffer")
    local clock = ffiutil.getTimestamp
    ensureStreamPosixCdefs(ffi, C)

    local pipe = ffi.new("int[2]", { -1, -1 })
    if C.pipe(pipe) ~= 0 then return nil, "memory", "cannot create stream pipe" end
    local rfd, wfd = tonumber(pipe[0]), tonumber(pipe[1])
    stream_xfer_seq = stream_xfer_seq + 1
    local xfer_path = string.format("/tmp/opds_st_%d_%d", tonumber(C.getpid()), stream_xfer_seq)
    local xfer_fd = C.open(xfer_path, 194, 384) -- O_RDWR|O_CREAT|O_EXCL, 0600
    if xfer_fd < 0 then
        C.close(rfd); C.close(wfd)
        return nil, "memory", "cannot create stream xfer file"
    end
    os.remove(xfer_path)

    local parent_pid = tonumber(C.getpid())
    local started = clock()
    local function writeAll(fd, ptr, len)
        local off = 0
        while off < len do
            local n = tonumber(C.write(fd, ptr + off, len - off))
            if n > 0 then off = off + n
            elseif n < 0 and ffi.errno() == 4 then
            else return false end
        end
        return true
    end

    local ok_fork, pid = pcall(ffiutil.runInSubProcess, function()
        C.close(rfd)
        if C.prctl(1, ffi.cast("unsigned long", 9), ffi.cast("unsigned long", 0),
                ffi.cast("unsigned long", 0), ffi.cast("unsigned long", 0)) ~= 0
            or tonumber(C.getppid()) ~= parent_pid then
            C.close(xfer_fd); C.close(wfd)
            return
        end
        Lowmem.in_subprocess = true
        local bb, kind, detail = decodePNGStreamedInProcess(data, output_budget, nil, exact_fit, spread_png)
        local ms = math.max(0, math.floor((clock() - started) * 1000))
        if bb then
            local bw, bh = bb:getWidth(), bb:getHeight()
            local bt, bs = bb:getType(), tonumber(bb.stride)
            local bytes = bs * bh
            if bytes > 0 and bytes <= 10 * 1024 * 1024
                and writeAll(xfer_fd, ffi.cast("const char*", bb.data), bytes) then
                C.close(xfer_fd); xfer_fd = -1
                local hdr = string.format("S %d %d %d %d %d\n", bw, bh, bt, bs, ms)
                writeAll(wfd, ffi.cast("const char*", hdr), #hdr)
            else
                local msg = "E memory streamed PNG output exceeds transfer limit\n"
                writeAll(wfd, ffi.cast("const char*", msg), #msg)
            end
            bb:free()
        else
            local clean = tostring(detail or "streamed PNG failed"):gsub("[\r\n]", " "):sub(1, 200)
            local msg = string.format("E %s %s\n", tostring(kind or "decode"), clean)
            writeAll(wfd, ffi.cast("const char*", msg), #msg)
        end
        if xfer_fd >= 0 then C.close(xfer_fd) end
        C.close(wfd)
    end)
    C.close(wfd)
    if not ok_fork or not pid then
        C.close(rfd); C.close(xfer_fd)
        return nil, "memory", "cannot fork streamed PNG decoder"
    end

    local buf, chunks, deadline = ffi.new("uint8_t[256]"), {}, clock() + 45
    local pfd = ffi.new("struct pollfd[1]")
    local done_header = nil
    while true do
        local left = deadline - clock()
        if left <= 0 then break end
        pfd[0].fd = rfd
        pfd[0].events = 1 -- POLLIN
        pfd[0].revents = 0
        local r = C.poll(pfd, 1, math.min(200, math.max(1, math.floor(left * 1000))))
        if r > 0 then
            local n = tonumber(C.read(rfd, buf, 256))
            if n > 0 then
                chunks[#chunks + 1] = ffi.string(buf, n)
                local combined = table.concat(chunks)
                local nl = combined:find("\n", 1, true)
                if nl then done_header = combined:sub(1, nl - 1); break end
                if #combined > 512 then break end
            elseif n == 0 then
                break
            elseif ffi.errno() ~= 4 then
                break
            end
        elseif r < 0 and ffi.errno() ~= 4 then
            break
        end
    end
    C.close(rfd)

    local output, fail_kind, fail_detail
    if done_header then
        local bw, bh, bt, bs, ms = done_header:match("^S (%d+) (%d+) (%d+) (%d+) (%d+)$")
        if bw then
            bw, bh, bt, bs, ms = tonumber(bw), tonumber(bh), tonumber(bt), tonumber(bs), tonumber(ms)
            local expected = bs * bh
            if tonumber(C.lseek(xfer_fd, 0, 0)) == 0 then
                local ok_bb, bb = pcall(BB.new, bw, bh, bt)
                if ok_bb and bb and tonumber(bb.stride) == bs then
                    local dst, off = ffi.cast("uint8_t*", bb.data), 0
                    while off < expected do
                        local n = tonumber(C.read(xfer_fd, dst + off, expected - off))
                        if n > 0 then off = off + n
                        elseif n < 0 and ffi.errno() == 4 then
                        else break end
                    end
                    if off == expected then
                        output = bb
                        if log then
                            log("lowmem: PNG %dx%d -> %dx%d, %d px of %d budget (streamed isolated %d ms, peak %d KB) (streamed gray)",
                                w, h, bw, bh, bw * bh, output_budget, ms, peakRssKb())
                        end
                    else
                        bb:free()
                        fail_kind, fail_detail = "decode", "incomplete streamed PNG transfer"
                    end
                else
                    if ok_bb and bb then bb:free() end
                    fail_kind, fail_detail = "memory", "cannot allocate parent buffer for streamed PNG"
                end
            else
                fail_kind, fail_detail = "render", "streamed PNG transfer seek failed"
            end
        else
            local ek, ed = done_header:match("^E (%S+) (.*)$")
            fail_kind = ek or "decode"
            fail_detail = ed or "streamed PNG decode failed"
        end
    else
        fail_kind = (clock() >= deadline) and "decode" or "decode"
        fail_detail = (clock() >= deadline) and "streamed PNG decode timed out" or "corrupt or truncated oversized PNG"
    end

    pcall(C.ftruncate, xfer_fd, 0)
    C.close(xfer_fd)
    if not ffiutil.isSubProcessDone(pid) then
        if not output then C.kill(pid, 9) end
        for _ = 1, 50 do
            if ffiutil.isSubProcessDone(pid) then break end
            ffiutil.usleep(10000)
        end
    end
    if output then return output end
    return nil, fail_kind or "decode", fail_detail or "streamed PNG decode failed"
end

function Lowmem.decodePNG(data, log, is_split, exact_fit)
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
        -- Keep alpha-bearing images in RGBA when they fit inside the working
        -- budget. For giant color spreads saved with an alpha channel (e.g.
        -- 9034x6480 RGBA32 = 320 MiB), flatten onto white directly inside
        -- libpng so they decode in 1 byte/pixel (58.5 MiB) instead of failing
        -- or blowing past physical RAM on monochrome e-ink readers.
        local alpha = require("bit").band(state.format, 1) ~= 0
        local flatten_bg = nil
        local channels = alpha and 4 or 1
        local stride = math.ceil(w * channels / 4) * 4
        local spread_png = is_split and h > 0 and (w / h) >= 1.15 and (w / h) <= 2.1
        local output_budget = spread_png and math.min(Lowmem.OUTPUT_BYTES * 2, 8 * 1024 * 1024) or Lowmem.OUTPUT_BYTES
        local work_bytes = alpha and (stride * h + w * h + output_budget * 4) or (stride * h)
        if alpha and w >= 1 and h >= 1 and work_bytes > Lowmem.WORK_BYTES then
            local gray_stride = math.ceil(w / 4) * 4
            if gray_stride * h <= Lowmem.WORK_BYTES then
                alpha = false
                channels = 1
                stride = gray_stride
                work_bytes = gray_stride * h
                flatten_bg = ffi.new("unsigned char[3]", { 255, 255, 255 })
            end
        end
        if w < 1 or h < 1 then
            fail("decode", "invalid PNG dimensions")
        end
        if work_bytes > Lowmem.WORK_BYTES then
            if w > Lowmem.STREAM_MAX_DIM or h > Lowmem.STREAM_MAX_DIM
                or w * h > Lowmem.STREAM_MAX_PIXELS then
                fail("budget", string.format("PNG dimensions (%dx%d = %.1f Mpx) exceed the 512 Mpx streaming budget",
                    w, h, (w * h) / 1048576))
            end
            P.png_image_free(state)
            local s_bb, s_kind, s_detail
            if Lowmem.in_subprocess then
                s_bb, s_kind, s_detail = decodePNGStreamedInProcess(data, output_budget, log, exact_fit, spread_png)
            else
                s_bb, s_kind, s_detail = decodePNGStreamedIsolated(data, w, h, output_budget, log, exact_fit, spread_png)
            end
            if not s_bb then fail(s_kind or "decode", s_detail or "streamed PNG decode failed") end
            output = s_bb
            return
        end
        -- Check real physical available RAM before pixCreate: Linux with
        -- overcommit_memory=0 hands out non-NULL pointers even when physical
        -- RAM is exhausted, causing a hard OOM freeze during inflate page faults.
        local has_ram, mem = require("opdsforcomic_perf").hasSystemRam(work_bytes + 48 * 1024 * 1024)
        if not has_ram then
            fail("memory", string.format("insufficient physical RAM (%d MB free, need %d MB)",
                math.floor(mem.avail_kb / 1024), math.ceil((work_bytes + 48 * 1024 * 1024) / 1048576)))
        end
        source[0] = L.pixCreate(w, h, alpha and 32 or 8)
        if source[0] == nil then fail("memory", "cannot allocate PNG pixel buffer") end
        if alpha then L.pixSetSpp(source[0], 4) end
        state.format = alpha and 3 or 0 -- straight sRGB RGBA, or sRGB grayscale
        -- libpng inflates the whole sheet to source pixels; the matching
        -- resample below is charged separately so the two costs stay visible.
        local inflate_started = clock()
        if P.png_image_finish_read(state, flatten_bg, L.pixGetData(source[0]), stride, nil) == 0 then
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
        local tw, th
        if exact_fit and exact_fit.w and exact_fit.h then
            tw, th = Lowmem.exactFitTarget(w, h, spread_png, exact_fit.w, exact_fit.h, output_budget)
        else
            tw, th = Lowmem.targetSize(w, h, channels, output_budget)
        end
        local sx, sy = tw / w, th / h
        local filter
        local function resize(pix_slot, is_gray, drop_input)
            local pix = pix_slot[0]
            -- The generic scaler copies even plain 8bpp input. Calling the
            -- matching filter directly avoids another full grayscale sheet.
            --
            -- Below 0.70, Leptonica's pixScaleSmooth performs local box-average
            -- anti-aliasing directly at each sampled output pixel with zero
            -- intermediate full-sheet allocation: measured 626-810 ms on
            -- 9034x6480 -> 3113x2233 (vs 1933 ms area / 1488 ms area2+area)
            -- and 433 ms on 5474x3980 -> 3113x2233 (vs 1143 ms bilinear), and
            -- works identically on 8bpp gray and 32bpp RGB planes.
            if math.max(sx, sy) < SMOOTH_BELOW then
                filter = "smooth"
                local out = L.pixScaleSmooth(pix, sx, sy)
                if drop_input and out ~= nil then L.pixDestroy(pix_slot) end
                return out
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
            scaled[0] = resize(source, false, true)
        else
            scaled[0] = resize(source, true, true)
        end
        if scaled[0] == nil then fail("memory", "cannot allocate resized PNG") end
        L.pixDestroy(source)
        if alpha then
            alpha_scaled[0] = resize(alpha_source, true, true)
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
        if output then output:free(); output = nil end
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
    if not pcall(function() return ffi.C.malloc end) then
        pcall(ffi.cdef, "void *malloc(size_t); void free(void *);")
    end
    if not pcall(function() return ffi.C.calloc end) then
        pcall(ffi.cdef, "void *calloc(size_t, size_t);")
    end
    if not pcall(function() return ffi.C.memchr end) then
        pcall(ffi.cdef, "const void *memchr(const void *, int, size_t);")
    end
    if not pcall(function() return ffi.C.memcpy end) then
        pcall(ffi.cdef, "void *memcpy(void *, const void *, size_t);")
    end
    local J = ffi.loadlib("turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg")
    local init = pcall(function() return J.tj3Init end) and J.tj3Init or function(t)
        return J.tj3InitVersion(t, J.TURBOJPEG_VERSION_NUMBER)
    end
    assert(J.tj3GetScalingFactors and J.tj3SetScalingFactor)
    jpeg_api = {ffi = ffi, C = ffi.C, J = J, init = init, BB = require("ffi/blitbuffer")}
    return jpeg_api
end

--- Computes the safe TurboJPEG progressive coefficient memory limit (in MiB)
--- from live physical RAM so giant color covers (20+ MB progressive JPEGs)
--- succeed while always preserving >= 96 MiB of headroom against OOM freezes.
function Lowmem.jpegMaxMemoryMb(avail_kb)
    if not avail_kb or avail_kb <= 0 then return 32 end
    local avail_mb = math.floor(avail_kb / 1024)
    return math.max(32, math.min(240, avail_mb - 96))
end

--- Converts a decoded 4-byte Adobe/libjpeg-turbo CMYK buffer (0=no ink=white,
--- 255=full ink=black) to 8-bit grayscale in place onto `dst_bb`.
function Lowmem.cmykToGray(src_ptr, w, h, dst_bb)
    local ffi = require("ffi")
    local dst_base = ffi.cast("uint8_t*", dst_bb.data)
    local dstride = tonumber(dst_bb.stride)
    local sstride = w * 4
    for y = 0, h - 1 do
        local srow = src_ptr + y * sstride
        local drow = dst_base + y * dstride
        for x = 0, w - 1 do
            local i = x * 4
            local ik = 255 - srow[i + 3]
            local lum = 77 * (255 - srow[i]) + 150 * (255 - srow[i + 1]) + 29 * (255 - srow[i + 2])
            drow[x] = math.floor((lum * ik + 32640) / 65280)
        end
    end
end

--- Converts a decoded 4-byte Adobe/libjpeg-turbo CMYK buffer (0=no ink=white,
--- 255=full ink=black) to 24-bit RGB (TYPE_BBRGB24) in place onto `dst_bb`.
function Lowmem.cmykToRGB(src_ptr, w, h, dst_bb)
    local ffi = require("ffi")
    local dst_base = ffi.cast("uint8_t*", dst_bb.data)
    local dstride = tonumber(dst_bb.stride)
    local sstride = w * 4
    for y = 0, h - 1 do
        local srow = src_ptr + y * sstride
        local drow = dst_base + y * dstride
        for x = 0, w - 1 do
            local i = x * 4
            local o = x * 3
            local ik = 255 - srow[i + 3]
            drow[o]     = math.floor(((255 - srow[i])     * ik + 127) / 255)
            drow[o + 1] = math.floor(((255 - srow[i + 1]) * ik + 127) / 255)
            drow[o + 2] = math.floor(((255 - srow[i + 2]) * ik + 127) / 255)
        end
    end
end

-- Decides whether a progressive JPEG (SOF2) should use early-stop DC streaming
-- (~1-2 MB download, 1/8 native-resolution preview) instead of downloading all
-- 15-25 MB of AC scans that exceed safe progressive DCT memory anyway.
function Lowmem.shouldEarlyStopProgressive(w, h, comps)
    if not w or not h or not comps or #comps < 1 then return false, 0 end
    local long_s, short_s = (w > h) and w or h, (w > h) and h or w
    if long_s < Lowmem.EARLY_DC_MIN_LONG or short_s < Lowmem.EARLY_DC_MIN_SHORT then
        return false, 0
    end
    local hmax, vmax = 1, 1
    for i = 1, #comps do
        if comps[i].H > hmax then hmax = comps[i].H end
        if comps[i].V > vmax then vmax = comps[i].V end
    end
    local coeff_bytes = 0
    for i = 1, #comps do
        local bx = math.ceil(w * comps[i].H / (8 * hmax))
        local by = math.ceil(h * comps[i].V / (8 * vmax))
        coeff_bytes = coeff_bytes + bx * by * 128
    end
    return coeff_bytes > Lowmem.EARLY_DC_COEFF_BYTES, coeff_bytes
end

-- Header-only SOF2 inspector for progressive JPEGs. Returns w, h, comps, coeff_bytes
-- or nil when not a SOF2 progressive JPEG.
function Lowmem.inspectProgressiveJpeg(data)
    if type(data) ~= "string" or #data < 4 or data:byte(1) ~= 0xFF or data:byte(2) ~= 0xD8 then
        return nil
    end
    local pos, len = 3, #data
    while pos + 1 <= len do
        local ff = data:find("\255", pos, true)
        if not ff or ff >= len then return nil end
        pos = ff + 1
        while pos <= len and data:byte(pos) == 0xFF do pos = pos + 1 end
        if pos > len then return nil end
        local marker = data:byte(pos)
        pos = pos + 1
        if marker == 0xD9 or marker == 0xDA then return nil
        elseif marker == 0xC0 or marker == 0xC1 then return nil
        elseif marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
            -- standalone
        else
            if pos + 1 > len then return nil end
            local seg_len = data:byte(pos) * 256 + data:byte(pos + 1)
            if seg_len < 2 or pos + seg_len - 1 > len then return nil end
            if marker == 0xC2 then
                local p = pos + 2
                if seg_len < 8 then return nil end
                local h = data:byte(p + 1) * 256 + data:byte(p + 2)
                local w = data:byte(p + 3) * 256 + data:byte(p + 4)
                local nf = data:byte(p + 5)
                if nf < 1 or nf > 4 or seg_len < 8 + nf * 3 then return nil end
                local comps, hmax, vmax = {}, 1, 1
                for i = 1, nf do
                    local cid = data:byte(p + 6 + (i - 1) * 3)
                    local hv = data:byte(p + 7 + (i - 1) * 3)
                    local ch, cv = math.floor(hv / 16), hv % 16
                    if ch < 1 or cv < 1 then return nil end
                    if ch > hmax then hmax = ch end
                    if cv > vmax then vmax = cv end
                    comps[i] = { id = cid, H = ch, V = cv }
                end
                local coeff_bytes = 0
                for i = 1, nf do
                    local bx = math.ceil(w * comps[i].H / (8 * hmax))
                    local by = math.ceil(h * comps[i].V / (8 * vmax))
                    coeff_bytes = coeff_bytes + bx * by * 128
                end
                return w, h, comps, coeff_bytes
            end
            pos = pos + seg_len
        end
    end
    return nil
end

-- Incremental HTTP chunk watcher that detects oversized progressive JPEGs
-- (SOF2 exceeding EARLY_DC_COEFF_BYTES) and signals the HTTP sink to stop
-- cleanly right after the initial DC scan(s) finish (~0.5-2 MB instead of
-- downloading 18-23 MB of AC high-frequency data).
function Lowmem.createEarlyDcWatcher()
    local w = {
        disabled = false,
        tracking = false,
        done = false,
        state = "init",
        buf = "",
        marker = 0,
        seg_need = 0,
        skip_rem = 0,
        want_ids = nil,
        want_count = 0,
        seen_dc = {},
        in_dc_ids = nil,
        w = 0,
        h = 0,
        coeff_bytes = 0,
    }

    local function allDcSeen()
        if not w.want_ids or w.want_count == 0 then return false end
        for id in pairs(w.want_ids) do
            if not w.seen_dc[id] then return false end
        end
        return true
    end

    local function handleSegmentBody(marker, body)
        if marker == 0xC2 then -- SOF2
            if #body < 6 then w.disabled = true; return end
            local prec = body:byte(1)
            local h = body:byte(2) * 256 + body:byte(3)
            local width = body:byte(4) * 256 + body:byte(5)
            local nf = body:byte(6)
            if prec ~= 8 or nf < 1 or nf > 4 or #body < 6 + nf * 3 then
                w.disabled = true; return
            end
            local comps = {}
            for i = 1, nf do
                local cid = body:byte(7 + (i - 1) * 3)
                local hv = body:byte(8 + (i - 1) * 3)
                local ch, cv = math.floor(hv / 16), hv % 16
                if ch < 1 or cv < 1 then w.disabled = true; return end
                comps[i] = { id = cid, H = ch, V = cv }
            end
            local should, coeff_bytes = Lowmem.shouldEarlyStopProgressive(width, h, comps)
            if not should then
                w.disabled = true
                return
            end
            w.w, w.h, w.coeff_bytes = width, h, coeff_bytes
            w.tracking = true
            w.want_ids, w.want_count = {}, 0
            local is_ascii_rgb = (nf == 3 and comps[1].id == 82 and comps[2].id == 71 and comps[3].id == 66)
            if nf == 4 or is_ascii_rgb then
                for i = 1, nf do
                    w.want_ids[comps[i].id] = true
                    w.want_count = w.want_count + 1
                end
            else
                -- YCbCr / GRAY: component 1 (Y) alone yields exact luminance.
                w.want_ids[comps[1].id] = true
                w.want_count = 1
            end
        elseif marker == 0xDA then -- SOS
            if not w.tracking or #body < 4 then
                w.in_dc_ids = nil
                return
            end
            local ns = body:byte(1)
            if ns < 1 or ns > 4 or #body < 1 + ns * 2 + 3 then
                w.disabled = true; return
            end
            local ss = body:byte(2 + ns * 2)
            local se = body:byte(3 + ns * 2)
            local ah_al = body:byte(4 + ns * 2)
            local ah, al = math.floor(ah_al / 16), ah_al % 16
            if ss == 0 and se == 0 and al <= 2 then
                local ids = {}
                for s = 1, ns do ids[s] = body:byte(2 + (s - 1) * 2) end
                w.in_dc_ids = ids
            else
                w.in_dc_ids = nil
            end
        end
    end

    -- Feeds one HTTP chunk. Returns (done, cut_len): when done is true, the
    -- caller should append only chunk:sub(1, cut_len) (plus EOI) and abort the
    -- HTTP stream immediately.
    function w:feed(chunk)
        if self.disabled or self.done or not chunk or #chunk == 0 then
            return self.done, nil
        end
        local i, n = 1, #chunk
        while i <= n and not self.disabled and not self.done do
            local st = self.state
            if st == "init" then
                local need = 2 - #self.buf
                local take = math.min(need, n - i + 1)
                self.buf = self.buf .. chunk:sub(i, i + take - 1)
                i = i + take
                if #self.buf == 2 then
                    if self.buf:byte(1) ~= 0xFF or self.buf:byte(2) ~= 0xD8 then
                        self.disabled = true
                        return false, nil
                    end
                    self.buf = ""
                    self.state = "find_ff"
                end
            elseif st == "find_ff" then
                local ff = chunk:find("\255", i, true)
                if not ff then return false, nil end
                i = ff + 1
                self.state = "after_ff"
            elseif st == "after_ff" then
                local m = chunk:byte(i)
                i = i + 1
                if m == 0xFF then
                    -- stay in after_ff (padding 0xFF)
                elseif m == 0xD9 then
                    self.disabled = true
                    return false, nil
                elseif m == 0x00 or m == 0x01 or (m >= 0xD0 and m <= 0xD7) then
                    self.state = "find_ff"
                elseif m == 0xC0 or m == 0xC1 then
                    -- Baseline/sequential JPEG: never early-stop.
                    self.disabled = true
                    return false, nil
                else
                    self.marker = m
                    self.buf = ""
                    self.state = "seg_len"
                end
            elseif st == "seg_len" then
                local need = 2 - #self.buf
                local take = math.min(need, n - i + 1)
                self.buf = self.buf .. chunk:sub(i, i + take - 1)
                i = i + take
                if #self.buf == 2 then
                    local sl = self.buf:byte(1) * 256 + self.buf:byte(2)
                    self.buf = ""
                    if sl < 2 then self.disabled = true; return false, nil end
                    local body_len = sl - 2
                    if self.marker == 0xC2 or (self.marker == 0xDA and self.tracking) then
                        if body_len > 256 then self.disabled = true; return false, nil end
                        self.seg_need = body_len
                        self.state = "seg_body"
                    elseif self.marker == 0xDA then
                        -- Reached SOS without seeing an oversized SOF2 -> disable.
                        self.disabled = true
                        return false, nil
                    elseif body_len > 0 then
                        self.skip_rem = body_len
                        self.state = "skip"
                    else
                        self.state = "find_ff"
                    end
                end
            elseif st == "skip" then
                local avail = n - i + 1
                if avail >= self.skip_rem then
                    i = i + self.skip_rem
                    self.skip_rem = 0
                    self.state = "find_ff"
                else
                    self.skip_rem = self.skip_rem - avail
                    return false, nil
                end
            elseif st == "seg_body" then
                local need = self.seg_need - #self.buf
                local take = math.min(need, n - i + 1)
                self.buf = self.buf .. chunk:sub(i, i + take - 1)
                i = i + take
                if #self.buf == self.seg_need then
                    local body = self.buf
                    self.buf = ""
                    handleSegmentBody(self.marker, body)
                    if self.disabled then return false, nil end
                    if self.marker == 0xDA then
                        self.state = "entropy"
                    else
                        self.state = "find_ff"
                    end
                end
            elseif st == "entropy" then
                local ff = chunk:find("\255", i, true)
                if not ff then return false, nil end
                self.entropy_ff_in_chunk = ff
                i = ff + 1
                self.state = "entropy_ff"
            elseif st == "entropy_ff" then
                local b2 = chunk:byte(i)
                i = i + 1
                if b2 == 0xFF then
                    -- padding 0xFF inside entropy before marker
                elseif b2 == 0x00 or (b2 >= 0xD0 and b2 <= 0xD7) then
                    self.entropy_ff_in_chunk = nil
                    self.state = "entropy"
                else
                    -- Real marker ended the entropy scan!
                    if self.in_dc_ids then
                        for _, id in ipairs(self.in_dc_ids) do
                            self.seen_dc[id] = true
                        end
                        self.in_dc_ids = nil
                        if allDcSeen() then
                            self.done = true
                            -- Cut right before the 0xFF marker byte if it fell in this chunk
                            -- (0 means the 0xFF was the last byte of the previous chunk).
                            local cut_len = self.entropy_ff_in_chunk and (self.entropy_ff_in_chunk - 1) or 0
                            return true, cut_len
                        end
                    end
                    self.entropy_ff_in_chunk = nil
                    if b2 == 0xD9 then
                        self.disabled = true
                        return false, nil
                    else
                        self.marker = b2
                        self.buf = ""
                        self.state = "seg_len"
                    end
                end
            end
        end
        if self.state == "entropy_ff" then
            -- 0xFF fell at the end of this chunk; next chunk's byte 1 decides.
            self.entropy_ff_in_chunk = nil
        end
        return false, nil
    end

    return w
end

-- Fast C memchr scanner to skip entropy payloads until the next non-stuffed,
-- non-RST marker (0xFF followed by byte != 0x00, != 0xFF, not 0xD0..0xD7).
local function skipEntropyFast(ffi, C, ptr, len, pos)
    while pos + 1 < len do
        local found = C.memchr(ptr + pos, 0xFF, len - pos)
        if found == nil then return len end
        pos = tonumber(ffi.cast("const uint8_t*", found) - ptr)
        if pos + 1 >= len then return len end
        local b2 = ptr[pos + 1]
        if b2 == 0x00 or (b2 >= 0xD0 and b2 <= 0xD7) then
            pos = pos + 2
        elseif b2 == 0xFF then
            pos = pos + 1
        else
            return pos
        end
    end
    return len
end

-- Pure flat-FFI 10-bit Huffman LUT builder (zero Lua table lookups in hot loop).
local function buildDcHuffFast(ffi, bit, bits, vals)
    local bor, lshift = bit.bor, bit.lshift
    local lut = ffi.new("int32_t[1024]") -- packed: (sym << 8) | blen, 0 = >10-bit
    local minc = ffi.new("int32_t[17]")
    local maxc = ffi.new("int32_t[17]")
    local valp = ffi.new("int32_t[17]")
    local val_arr = ffi.new("uint8_t[256]")
    local code, k = 0, 0
    for blen = 1, 16 do
        local cnt = bits[blen]
        minc[blen] = code
        valp[blen] = k
        if cnt > 0 then
            for _ = 1, cnt do
                local sym = vals[k + 1]
                val_arr[k] = sym
                if blen <= 10 then
                    local shift = 10 - blen
                    local base = lshift(code, shift)
                    local rep = lshift(1, shift)
                    local packed = bor(lshift(sym, 8), blen)
                    for r = 0, rep - 1 do lut[base + r] = packed end
                end
                code = code + 1
                k = k + 1
            end
            maxc[blen] = code - 1
        else
            maxc[blen] = -1
        end
        code = code * 2
    end
    return { lut = lut, minc = minc, maxc = maxc, valp = valp, vals = val_arr }
end

-- Slow fallback for rare 11..16-bit DC Huffman codes (called < 0.1% of blocks).
local function decodeHuffSlow(ptr, len, pos, bitbuf, nbits, eof_marker, tbl, band, bor, lshift, rshift)
    local minc, maxc, valp, vals = tbl.minc, tbl.maxc, tbl.valp, tbl.vals
    local code = 0
    for blen = 1, 16 do
        if nbits < 1 then
            while nbits < 16 and not eof_marker do
                if pos >= len then eof_marker = 0xD9; break end
                local b = ptr[pos]; pos = pos + 1
                if b == 0xFF then
                    while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
                    if pos >= len then eof_marker = 0xD9; break end
                    local b2 = ptr[pos]
                    if b2 == 0x00 then
                        pos = pos + 1
                        bitbuf = bor(lshift(bitbuf, 8), 0xFF)
                        nbits = nbits + 8
                    else
                        pos = pos - 1; eof_marker = b2; break
                    end
                else
                    bitbuf = bor(lshift(bitbuf, 8), b)
                    nbits = nbits + 8
                end
            end
        end
        local bit_v = 0
        if nbits >= 1 then
            nbits = nbits - 1
            bit_v = band(rshift(bitbuf, nbits), 1)
        end
        code = code * 2 + bit_v
        if code <= maxc[blen] then
            return vals[valp[blen] + (code - minc[blen])], pos, bitbuf, nbits, eof_marker
        end
    end
    return -1, pos, bitbuf, nbits, eof_marker
end

local function consumeRestartFast(ptr, len, pos, eof_marker)
    if eof_marker and eof_marker >= 0xD0 and eof_marker <= 0xD7 then
        return pos + 2, nil
    end
    while pos + 1 < len do
        if ptr[pos] == 0xFF then
            local q = pos + 1
            while q < len and ptr[q] == 0xFF do q = q + 1 end
            if q < len and ptr[q] >= 0xD0 and ptr[q] <= 0xD7 then
                return q + 1, nil
            elseif q < len and ptr[q] ~= 0x00 then
                return pos, nil
            end
        end
        pos = pos + 1
    end
    return pos, nil
end

local dc_mask_tab, dc_ext_off

local function getDcSignTabs(ffi, bit)
    if dc_mask_tab then return dc_mask_tab, dc_ext_off end
    local lshift = bit.lshift
    dc_mask_tab = ffi.new("int32_t[16]")
    dc_ext_off = ffi.new("int32_t[16]")
    for c = 0, 15 do
        dc_mask_tab[c] = (c == 0) and 0 or (lshift(1, c) - 1)
        dc_ext_off[c] = (c == 0) and 0 or (1 - lshift(1, c))
    end
    return dc_mask_tab, dc_ext_off
end

-- Unstuffs one progressive DC scan (up to the next non-00/non-RST marker) into
-- a flat C-heap buffer with 32 zero guard bytes using C memchr + memcpy.
-- Removing 0xFF byte-stuffing ahead of time lets the ARMv7 JIT loop decode
-- 17M+ DC blocks/s with zero refill or EOF branches.
local function unstuffDcScan(ffi, C, src_ptr, src_len, start_pos)
    local pos, ff_count = start_pos, 0
    while pos + 1 < src_len do
        local found = C.memchr(src_ptr + pos, 0xFF, src_len - pos)
        if found == nil then pos = src_len; break end
        pos = tonumber(ffi.cast("const uint8_t*", found) - src_ptr)
        if pos + 1 >= src_len then pos = src_len; break end
        local b2 = src_ptr[pos + 1]
        if b2 == 0x00 then
            ff_count = ff_count + 1
            pos = pos + 2
        elseif b2 >= 0xD0 and b2 <= 0xD7 then
            pos = pos + 2
        elseif b2 == 0xFF then
            pos = pos + 1
        else
            break
        end
    end
    local raw_len = pos - start_pos
    if raw_len <= 0 or raw_len > 16 * 1024 * 1024 then return nil end
    local raw_mem = C.malloc(raw_len + 32)
    if raw_mem == nil then return nil end
    local out = ffi.cast("uint8_t*", raw_mem)
    local d = 0
    if ff_count == 0 then
        C.memcpy(out, src_ptr + start_pos, raw_len)
        d = raw_len
    else
        local p = start_pos
        while p < pos do
            local found = C.memchr(src_ptr + p, 0xFF, pos - p)
            if found == nil then
                local rem = pos - p
                C.memcpy(out + d, src_ptr + p, rem)
                d = d + rem
                break
            end
            local fp = tonumber(ffi.cast("const uint8_t*", found) - src_ptr)
            local span = fp - p
            if span > 0 then
                C.memcpy(out + d, src_ptr + p, span)
                d = d + span
            end
            if fp + 1 < pos and src_ptr[fp + 1] == 0x00 then
                out[d] = 0xFF; d = d + 1
                p = fp + 2
            else
                p = fp + 1
            end
        end
    end
    for z = 0, 31 do out[d + z] = 0 end
    return raw_mem, out, d, pos
end

-- Cold path (<0.01% of DC blocks) for 11..16-bit Huffman codes on unstuffed buffer.
local function decodeBlockSlow(u, bitpos, tbl, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
    local minc, maxc, valp, vals = tbl.minc, tbl.maxc, tbl.valp, tbl.vals
    local bp = rshift(bitpos, 3)
    local w32 = lshift(bor(lshift(u[bp], 24), lshift(u[bp + 1], 16), lshift(u[bp + 2], 8), u[bp + 3]), band(bitpos, 7))
    local code, cat = 0, -1
    for blen = 1, 16 do
        code = code * 2 + band(rshift(w32, 32 - blen), 1)
        if code <= maxc[blen] then
            cat = vals[valp[blen] + (code - minc[blen])]
            bitpos = bitpos + blen
            break
        end
    end
    if cat < 0 or cat > 15 then fail("decode", "invalid progressive DC Huffman code") end
    if cat == 0 then return 0, bitpos end
    local bp2 = rshift(bitpos, 3)
    local m32 = lshift(bor(lshift(u[bp2], 24), lshift(u[bp2 + 1], 16), lshift(u[bp2 + 2], 8), u[bp2 + 3]), band(bitpos, 7))
    local v = band(rshift(m32, 32 - cat), mask_tab[cat])
    local neg = bnot(arshift(m32, 31))
    return v + band(neg, ext_off[cat]), bitpos + cat
end

-- 100% branchless fast-path DC block decoder (single ARMv7 JIT trace, 0 side-traces).
local function decodeOneBranchless(u, bitpos, lut, tbl, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
    local bp = rshift(bitpos, 3)
    local w32 = lshift(bor(lshift(u[bp], 24), lshift(u[bp + 1], 16), lshift(u[bp + 2], 8), u[bp + 3]), band(bitpos, 7))
    local entry = lut[rshift(w32, 22)]
    if entry == 0 then
        return decodeBlockSlow(u, bitpos, tbl, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
    end
    local blen = band(entry, 255)
    local cat = rshift(entry, 8)
    local mag = lshift(w32, blen)
    local v = band(rshift(mag, 32 - cat), mask_tab[cat])
    local neg = bnot(arshift(mag, 31))
    return v + band(neg, ext_off[cat]), bitpos + blen + cat
end

-- Specialized 1-trace branchless DC scan decoders for ah == 0, restart_interval == 0.
local function decodeDcScanBranchless(u, ulen, scan_comps, scan_tbls, ns, mcu_cols, mcu_rows,
    al, bit, mask_tab, ext_off)
    local band, bor, bnot, lshift, rshift, arshift =
        bit.band, bit.bor, bit.bnot, bit.lshift, bit.rshift, bit.arshift
    local bitpos = 0

    if ns == 1 then
        local c = scan_comps[1]
        local t1 = scan_tbls[1]
        local l1 = t1.lut
        local b1, s1, cbx, cby = c.buf, c.stride, c.bx, c.by
        local p1, d1 = 0, 0
        if s1 == cbx then
            for idx = 0, cbx * cby - 1 do
                if rshift(bitpos, 3) > ulen then break end
                d1, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p1 = p1 + d1
                if b1 ~= nil then b1[idx] = lshift(p1, al) end
            end
        else
            for by = 0, cby - 1 do
                local row = by * s1
                for bx = 0, cbx - 1 do
                    if rshift(bitpos, 3) > ulen then break end
                    d1, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                    p1 = p1 + d1
                    if b1 ~= nil then b1[row + bx] = lshift(p1, al) end
                end
            end
        end
        return
    end

    local all_1x1 = true
    for s = 1, ns do
        if scan_comps[s].H ~= 1 or scan_comps[s].V ~= 1 then all_1x1 = false; break end
    end

    if all_1x1 and ns == 4 then
        local b1, b2, b3, b4 = scan_comps[1].buf, scan_comps[2].buf, scan_comps[3].buf, scan_comps[4].buf
        local t1, t2, t3, t4 = scan_tbls[1], scan_tbls[2], scan_tbls[3], scan_tbls[4]
        local l1, l2, l3, l4 = t1.lut, t2.lut, t3.lut, t4.lut
        local p1, p2, p3, p4 = 0, 0, 0, 0
        local d1, d2, d3, d4
        for idx = 0, mcu_cols * mcu_rows - 1 do
            if rshift(bitpos, 3) > ulen then break end
            d1, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p1 = p1 + d1; if b1 ~= nil then b1[idx] = lshift(p1, al) end
            d2, bitpos = decodeOneBranchless(u, bitpos, l2, t2, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p2 = p2 + d2; if b2 ~= nil then b2[idx] = lshift(p2, al) end
            d3, bitpos = decodeOneBranchless(u, bitpos, l3, t3, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p3 = p3 + d3; if b3 ~= nil then b3[idx] = lshift(p3, al) end
            d4, bitpos = decodeOneBranchless(u, bitpos, l4, t4, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p4 = p4 + d4; if b4 ~= nil then b4[idx] = lshift(p4, al) end
        end
        return
    end

    if all_1x1 and ns == 3 then
        local b1, b2, b3 = scan_comps[1].buf, scan_comps[2].buf, scan_comps[3].buf
        local t1, t2, t3 = scan_tbls[1], scan_tbls[2], scan_tbls[3]
        local l1, l2, l3 = t1.lut, t2.lut, t3.lut
        local p1, p2, p3 = 0, 0, 0
        local d1, d2, d3
        for idx = 0, mcu_cols * mcu_rows - 1 do
            if rshift(bitpos, 3) > ulen then break end
            d1, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p1 = p1 + d1; if b1 ~= nil then b1[idx] = lshift(p1, al) end
            d2, bitpos = decodeOneBranchless(u, bitpos, l2, t2, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p2 = p2 + d2; if b2 ~= nil then b2[idx] = lshift(p2, al) end
            d3, bitpos = decodeOneBranchless(u, bitpos, l3, t3, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
            p3 = p3 + d3; if b3 ~= nil then b3[idx] = lshift(p3, al) end
        end
        return
    end

    -- Standard 4:2:0 progressive YCbCr (c1: 2x2, c2: 1x1, c3: 1x1, chroma ignored).
    if ns == 3 and scan_comps[1].H == 2 and scan_comps[1].V == 2
        and scan_comps[2].H == 1 and scan_comps[2].V == 1
        and scan_comps[3].H == 1 and scan_comps[3].V == 1
        and scan_comps[2].buf == nil and scan_comps[3].buf == nil then
        local b1, s1 = scan_comps[1].buf, scan_comps[1].stride
        local t1, t2, t3 = scan_tbls[1], scan_tbls[2], scan_tbls[3]
        local l1, l2, l3 = t1.lut, t2.lut, t3.lut
        local p1, p2, p3 = 0, 0, 0
        local d
        for my = 0, mcu_rows - 1 do
            local r0 = (my * 2) * s1
            local r1 = r0 + s1
            for mx = 0, mcu_cols - 1 do
                if rshift(bitpos, 3) > ulen then break end
                local x0 = mx * 2
                d, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p1 = p1 + d; if b1 ~= nil then b1[r0 + x0] = lshift(p1, al) end
                d, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p1 = p1 + d; if b1 ~= nil then b1[r0 + x0 + 1] = lshift(p1, al) end
                d, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p1 = p1 + d; if b1 ~= nil then b1[r1 + x0] = lshift(p1, al) end
                d, bitpos = decodeOneBranchless(u, bitpos, l1, t1, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p1 = p1 + d; if b1 ~= nil then b1[r1 + x0 + 1] = lshift(p1, al) end
                d, bitpos = decodeOneBranchless(u, bitpos, l2, t2, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p2 = p2 + d
                d, bitpos = decodeOneBranchless(u, bitpos, l3, t3, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                p3 = p3 + d
            end
        end
        return
    end

    -- Generic sampling fallback (e.g. 4:2:2, 4:4:0, ns=2), still branchless per block.
    local preds = { 0, 0, 0, 0 }
    local d
    for my = 0, mcu_rows - 1 do
        for mx = 0, mcu_cols - 1 do
            if rshift(bitpos, 3) > ulen then return end
            for s = 1, ns do
                local c = scan_comps[s]
                local tbl = scan_tbls[s]
                local lut = tbl.lut
                local cbuf, cstride, ch, cv = c.buf, c.stride, c.H, c.V
                local base_y, base_x = my * cv, mx * ch
                local ps = preds[s]
                for vy = 0, cv - 1 do
                    local row_off = (base_y + vy) * cstride + base_x
                    for hx = 0, ch - 1 do
                        d, bitpos = decodeOneBranchless(u, bitpos, lut, tbl, band, bor, bnot, lshift, rshift, arshift, mask_tab, ext_off)
                        ps = ps + d
                        if cbuf ~= nil then cbuf[row_off + hx] = lshift(ps, al) end
                    end
                end
                preds[s] = ps
            end
        end
    end
end

-- Streaming DC scan decoder fallback (used when DRI restart_interval > 0 or Ah > 0).
local function decodeDcScanJIT(ptr, len, pos, scan_comps, scan_tbls, ns, mcu_cols, mcu_rows,
    ah, al, restart_interval, bit)
    local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift
    local bitbuf, nbits, eof_marker = 0, 0, nil
    local pred1, pred2, pred3, pred4 = 0, 0, 0, 0
    local shift_bit = lshift(1, al)
    local mcu_count = 0

    if ns == 1 then
        local c = scan_comps[1]
        local tbl = scan_tbls[1]
        local lut = tbl and tbl.lut
        local cbuf, cstride, cbx, cby = c.buf, c.stride, c.bx, c.by
        local mcu_total = cbx * cby
        for by = 0, cby - 1 do
            local row_off = by * cstride
            for bx = 0, cbx - 1 do
                while nbits < 16 and not eof_marker do
                    if pos >= len then eof_marker = 0xD9; break end
                    local b = ptr[pos]; pos = pos + 1
                    if b == 0xFF then
                        while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
                        if pos >= len then eof_marker = 0xD9; break end
                        local b2 = ptr[pos]
                        if b2 == 0x00 then
                            pos = pos + 1
                            bitbuf = bor(lshift(bitbuf, 8), 0xFF)
                            nbits = nbits + 8
                        else
                            pos = pos - 1; eof_marker = b2; break
                        end
                    else
                        bitbuf = bor(lshift(bitbuf, 8), b)
                        nbits = nbits + 8
                    end
                end
                if ah == 0 then
                    local cat = -1
                    if nbits >= 10 then
                        local entry = lut[band(rshift(bitbuf, nbits - 10), 1023)]
                        if entry > 0 then
                            nbits = nbits - band(entry, 255)
                            cat = rshift(entry, 8)
                        end
                    end
                    if cat < 0 then
                        cat, pos, bitbuf, nbits, eof_marker = decodeHuffSlow(
                            ptr, len, pos, bitbuf, nbits, eof_marker, tbl, band, bor, lshift, rshift)
                        if cat < 0 or cat > 15 then return nil, "invalid progressive DC Huffman code" end
                    end
                    if cat > 0 then
                        while nbits < cat and not eof_marker do
                            if pos >= len then eof_marker = 0xD9; break end
                            local b = ptr[pos]; pos = pos + 1
                            if b == 0xFF then
                                while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
                                if pos >= len then eof_marker = 0xD9; break end
                                local b2 = ptr[pos]
                                if b2 == 0x00 then
                                    pos = pos + 1
                                    bitbuf = bor(lshift(bitbuf, 8), 0xFF)
                                    nbits = nbits + 8
                                else
                                    pos = pos - 1; eof_marker = b2; break
                                end
                            else
                                bitbuf = bor(lshift(bitbuf, 8), b)
                                nbits = nbits + 8
                            end
                        end
                        local v
                        if nbits >= cat then
                            nbits = nbits - cat
                            v = band(rshift(bitbuf, nbits), lshift(1, cat) - 1)
                        else
                            v = lshift(band(bitbuf, lshift(1, nbits) - 1), cat - nbits)
                            nbits = 0; bitbuf = 0
                        end
                        local half = lshift(1, cat - 1)
                        if v < half then v = v - lshift(1, cat) + 1 end
                        pred1 = pred1 + v
                    end
                    if cbuf ~= nil then cbuf[row_off + bx] = lshift(pred1, al) end
                else
                    local b_ref = 0
                    if nbits >= 1 then
                        nbits = nbits - 1
                        b_ref = band(rshift(bitbuf, nbits), 1)
                    end
                    if b_ref ~= 0 and cbuf ~= nil then
                        cbuf[row_off + bx] = bor(cbuf[row_off + bx], shift_bit)
                    end
                end
                mcu_count = mcu_count + 1
                if restart_interval > 0 and (mcu_count % restart_interval) == 0 and mcu_count < mcu_total then
                    bitbuf, nbits, pred1 = 0, 0, 0
                    pos, eof_marker = consumeRestartFast(ptr, len, pos, eof_marker)
                end
            end
        end
        return pos
    end

    -- Interleaved multi-component DC scan (ns = 2..4, standard Photoshop/libjpeg).
    local mcu_total = mcu_cols * mcu_rows
    local preds = { 0, 0, 0, 0 }
    for my = 0, mcu_rows - 1 do
        for mx = 0, mcu_cols - 1 do
            for s = 1, ns do
                local c = scan_comps[s]
                local tbl = scan_tbls[s]
                local lut = tbl and tbl.lut
                local cbuf, cstride, ch, cv = c.buf, c.stride, c.H, c.V
                local base_y, base_x = my * cv, mx * ch
                local ps = preds[s]
                for vy = 0, cv - 1 do
                    local row_off = (base_y + vy) * cstride + base_x
                    for hx = 0, ch - 1 do
                        while nbits < 16 and not eof_marker do
                            if pos >= len then eof_marker = 0xD9; break end
                            local b = ptr[pos]; pos = pos + 1
                            if b == 0xFF then
                                while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
                                if pos >= len then eof_marker = 0xD9; break end
                                local b2 = ptr[pos]
                                if b2 == 0x00 then
                                    pos = pos + 1
                                    bitbuf = bor(lshift(bitbuf, 8), 0xFF)
                                    nbits = nbits + 8
                                else
                                    pos = pos - 1; eof_marker = b2; break
                                end
                            else
                                bitbuf = bor(lshift(bitbuf, 8), b)
                                nbits = nbits + 8
                            end
                        end
                        if ah == 0 then
                            local cat = -1
                            if nbits >= 10 then
                                local entry = lut[band(rshift(bitbuf, nbits - 10), 1023)]
                                if entry > 0 then
                                    nbits = nbits - band(entry, 255)
                                    cat = rshift(entry, 8)
                                end
                            end
                            if cat < 0 then
                                cat, pos, bitbuf, nbits, eof_marker = decodeHuffSlow(
                                    ptr, len, pos, bitbuf, nbits, eof_marker, tbl, band, bor, lshift, rshift)
                                if cat < 0 or cat > 15 then return nil, "invalid progressive DC Huffman code" end
                            end
                            if cat > 0 then
                                while nbits < cat and not eof_marker do
                                    if pos >= len then eof_marker = 0xD9; break end
                                    local b = ptr[pos]; pos = pos + 1
                                    if b == 0xFF then
                                        while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
                                        if pos >= len then eof_marker = 0xD9; break end
                                        local b2 = ptr[pos]
                                        if b2 == 0x00 then
                                            pos = pos + 1
                                            bitbuf = bor(lshift(bitbuf, 8), 0xFF)
                                            nbits = nbits + 8
                                        else
                                            pos = pos - 1; eof_marker = b2; break
                                        end
                                    else
                                        bitbuf = bor(lshift(bitbuf, 8), b)
                                        nbits = nbits + 8
                                    end
                                end
                                local v
                                if nbits >= cat then
                                    nbits = nbits - cat
                                    v = band(rshift(bitbuf, nbits), lshift(1, cat) - 1)
                                else
                                    v = lshift(band(bitbuf, lshift(1, nbits) - 1), cat - nbits)
                                    nbits = 0; bitbuf = 0
                                end
                                local half = lshift(1, cat - 1)
                                if v < half then v = v - lshift(1, cat) + 1 end
                                ps = ps + v
                            end
                            if cbuf ~= nil then cbuf[row_off + hx] = lshift(ps, al) end
                        else
                            local b_ref = 0
                            if nbits >= 1 then
                                nbits = nbits - 1
                                b_ref = band(rshift(bitbuf, nbits), 1)
                            end
                            if b_ref ~= 0 and cbuf ~= nil then
                                cbuf[row_off + hx] = bor(cbuf[row_off + hx], shift_bit)
                            end
                        end
                    end
                end
                preds[s] = ps
            end
            mcu_count = mcu_count + 1
            if restart_interval > 0 and (mcu_count % restart_interval) == 0 and mcu_count < mcu_total then
                bitbuf, nbits = 0, 0
                preds[1], preds[2], preds[3], preds[4] = 0, 0, 0, 0
                pos, eof_marker = consumeRestartFast(ptr, len, pos, eof_marker)
            end
        end
    end
    return pos
end

-- Decodes only the DC scans (Ss=0, Se=0) of an oversized progressive JPEG
-- (SOF2) directly into a 1/8-scale grayscale BlitBuffer (~3-6 MiB RAM, ~100-300 ms).
-- Stops as soon as all needed components have DC precision Al <= 2 (6-8 bits =
-- 64-256 gray levels, far finer than 16-level e-ink), skipping remaining AC scans
-- via C memchr so 18-23 MB color covers never stall the reader.
function Lowmem.decodeProgressiveJpegDC(data, cs, log)
    local ffi = require("ffi")
    local bit = require("bit")
    local band, lshift, rshift = bit.band, bit.lshift, bit.rshift
    local C = ffi.C
    if not pcall(function() return C.calloc end) then
        pcall(ffi.cdef, "void *calloc(size_t, size_t); void free(void *);")
    end
    if not pcall(function() return C.memchr end) then
        pcall(ffi.cdef, "const void *memchr(const void *, int, size_t);")
    end
    if not pcall(function() return C.memcpy end) then
        pcall(ffi.cdef, "void *memcpy(void *, const void *, size_t);")
    end
    if not pcall(function() return C.malloc end) then
        pcall(ffi.cdef, "void *malloc(size_t);")
    end
    local mask_tab, ext_off = getDcSignTabs(ffi, bit)
    local BB = require("ffi/blitbuffer")
    local clock = require("ffi/util").getTimestamp
    local started = clock()

    local ptr = ffi.cast("const uint8_t*", data)
    local len = #data
    if len < 4 or ptr[0] ~= 0xFF or ptr[1] ~= 0xD8 then
        return nil, "decode", "not a JPEG stream"
    end

    local qdc = {}      -- quant table id (0..3) -> DC quant step
    local huff_dc = {}  -- huff table id (0..3) -> fast 10-bit DC LUT
    local comps = nil   -- 1..Nf component descriptors
    local comp_by_id = {}
    local img_w, img_h, nf, hmax, vmax = 0, 0, 0, 1, 1
    local mcu_cols, mcu_rows = 0, 0
    local restart_interval = 0
    local allocs = {}
    local output

    local ok, err = pcall(function()
        local pos = 2
        local dc_done_al = {} -- comp index -> lowest Al completed
        local needed = {}     -- comp index -> true if pixel luminance uses it
        local needed_count = 0
        local scans_decoded = 0

        local function allNeededDone()
            if needed_count == 0 then return false end
            for ci in pairs(needed) do
                local al_v = dc_done_al[ci]
                -- Al <= 2 already provides 6-8 bits (64-256 gray levels), far
                -- exceeding 4-bit (16-level) e-ink without scanning 17+ MB of AC.
                if al_v == nil or al_v > 2 then return false end
            end
            return true
        end

        while pos + 1 < len do
            local ff = C.memchr(ptr + pos, 0xFF, len - pos)
            if ff == nil then break end
            pos = tonumber(ffi.cast("const uint8_t*", ff) - ptr) + 1
            while pos < len and ptr[pos] == 0xFF do pos = pos + 1 end
            if pos >= len then break end
            local marker = ptr[pos]
            pos = pos + 1

            if marker == 0xD9 then break -- EOI
            elseif marker == 0x00 or (marker >= 0xD0 and marker <= 0xD7) or marker == 0x01 then
                -- standalone marker
            else
                if pos + 1 >= len then break end
                local seg_len = ptr[pos] * 256 + ptr[pos + 1]
                if seg_len < 2 or pos + seg_len > len then fail("decode", "truncated JPEG marker") end
                local seg_end = pos + seg_len
                local p = pos + 2

                if marker == 0xDB then -- DQT
                    while p < seg_end do
                        local pt = ptr[p]; p = p + 1
                        local pq, tq = rshift(pt, 4), band(pt, 15)
                        if pq == 0 then
                            if p + 64 > seg_end then fail("decode", "truncated DQT") end
                            qdc[tq] = ptr[p]
                            p = p + 64
                        elseif pq == 1 then
                            if p + 128 > seg_end then fail("decode", "truncated 16-bit DQT") end
                            qdc[tq] = ptr[p] * 256 + ptr[p + 1]
                            p = p + 128
                        else
                            fail("decode", "invalid DQT precision")
                        end
                    end
                    pos = seg_end
                elseif marker == 0xC4 then -- DHT
                    while p < seg_end do
                        local tc_th = ptr[p]; p = p + 1
                        local tc, th = rshift(tc_th, 4), band(tc_th, 15)
                        if p + 16 > seg_end then fail("decode", "truncated DHT") end
                        local bits, total = {}, 0
                        for i = 1, 16 do
                            local c = ptr[p + i - 1]
                            bits[i] = c
                            total = total + c
                        end
                        p = p + 16
                        if p + total > seg_end then fail("decode", "truncated DHT symbols") end
                        if tc == 0 then
                            local vals = {}
                            for i = 1, total do vals[i] = ptr[p + i - 1] end
                            huff_dc[th] = buildDcHuffFast(ffi, bit, bits, vals)
                        end
                        p = p + total
                    end
                    pos = seg_end
                elseif marker == 0xDD then -- DRI
                    if seg_len >= 4 then restart_interval = ptr[p] * 256 + ptr[p + 1] end
                    pos = seg_end
                elseif marker == 0xC2 or marker == 0xC0 or marker == 0xC1 then -- SOF
                    local prec = ptr[p]
                    if prec ~= 8 then fail("budget", "unsupported JPEG bit precision " .. tostring(prec)) end
                    img_h = ptr[p + 1] * 256 + ptr[p + 2]
                    img_w = ptr[p + 3] * 256 + ptr[p + 4]
                    nf = ptr[p + 5]
                    if img_w < 1 or img_h < 1 or nf < 1 or nf > 4 then
                        fail("decode", "invalid JPEG SOF geometry")
                    end
                    if p + 6 + nf * 3 > seg_end then fail("decode", "truncated SOF") end
                    comps, comp_by_id = {}, {}
                    hmax, vmax = 1, 1
                    for i = 1, nf do
                        local cid = ptr[p + 6 + (i - 1) * 3]
                        local hv = ptr[p + 7 + (i - 1) * 3]
                        local tq = ptr[p + 8 + (i - 1) * 3]
                        local ch, cv = rshift(hv, 4), band(hv, 15)
                        if ch < 1 or cv < 1 then fail("decode", "invalid JPEG sampling factor") end
                        if ch > hmax then hmax = ch end
                        if cv > vmax then vmax = cv end
                        comps[i] = { id = cid, H = ch, V = cv, tq = tq, index = i }
                        comp_by_id[cid] = comps[i]
                    end
                    mcu_cols = math.ceil(img_w / (8 * hmax))
                    mcu_rows = math.ceil(img_h / (8 * vmax))
                    needed, needed_count = {}, 0
                    if cs == 4 and nf == 4 then
                        needed[1] = true; needed[4] = true; needed_count = 2
                    elseif cs == 3 and nf == 4 then
                        for i = 1, 4 do needed[i] = true end; needed_count = 4
                    elseif cs == 0 and nf >= 3 then
                        for i = 1, 3 do needed[i] = true end; needed_count = 3
                    else
                        needed[1] = true; needed_count = 1
                    end
                    local out_w, out_h = math.ceil(img_w / 8), math.ceil(img_h / 8)
                    if out_w * out_h > 10 * 1024 * 1024 then
                        fail("budget", "progressive JPEG DC resolution exceeds output cap")
                    end
                    local total_dc_bytes = 0
                    for i = 1, nf do
                        local c = comps[i]
                        c.bx = math.ceil(img_w * c.H / (8 * hmax))
                        c.by = math.ceil(img_h * c.V / (8 * vmax))
                        c.stride = mcu_cols * c.H
                        c.alloc_rows = mcu_rows * c.V
                        if needed[i] then
                            total_dc_bytes = total_dc_bytes + c.stride * c.alloc_rows * 2
                        end
                    end
                    if total_dc_bytes > 32 * 1024 * 1024 then
                        fail("budget", "progressive JPEG DC buffers exceed 32 MiB")
                    end
                    local ok_ram = require("opdsforcomic_perf").hasSystemRam(
                        total_dc_bytes + out_w * out_h + 48 * 1024 * 1024)
                    if not ok_ram then fail("memory", "insufficient RAM for progressive DC decode") end
                    for i = 1, nf do
                        if needed[i] then
                            local c = comps[i]
                            local mem = C.calloc(c.stride * c.alloc_rows, 2)
                            if mem == nil then fail("memory", "cannot allocate DC component buffer") end
                            allocs[#allocs + 1] = mem
                            c.buf = ffi.cast("int16_t*", mem)
                        end
                    end
                    pos = seg_end
                elseif marker == 0xDA then -- SOS
                    if not comps then fail("decode", "SOS before SOF") end
                    local ns = ptr[p]
                    if ns < 1 or ns > 4 or p + 1 + ns * 2 + 3 > seg_end then
                        fail("decode", "invalid SOS header")
                    end
                    local scan_comps, scan_tbls = {}, {}
                    for s = 1, ns do
                        local cid = ptr[p + 1 + (s - 1) * 2]
                        local td = rshift(ptr[p + 2 + (s - 1) * 2], 4)
                        local c = comp_by_id[cid]
                        if not c then fail("decode", "unknown SOS component id") end
                        scan_comps[s] = c
                        scan_tbls[s] = huff_dc[td]
                    end
                    local ss = ptr[p + 1 + ns * 2]
                    local se = ptr[p + 2 + ns * 2]
                    local ah_al = ptr[p + 3 + ns * 2]
                    local ah, al = rshift(ah_al, 4), band(ah_al, 15)
                    pos = seg_end

                    if ss == 0 and se == 0 then
                        if ah == 0 then
                            for s = 1, ns do
                                if not scan_tbls[s] then fail("decode", "missing DC Huffman table") end
                            end
                        end
                        local used_fast = false
                        if ah == 0 and restart_interval == 0 then
                            local u_mem, u_ptr, u_len, next_pos = unstuffDcScan(ffi, C, ptr, len, pos)
                            if u_mem ~= nil then
                                allocs[#allocs + 1] = u_mem
                                local alloc_idx = #allocs
                                decodeDcScanBranchless(u_ptr, u_len, scan_comps, scan_tbls, ns,
                                    mcu_cols, mcu_rows, al, bit, mask_tab, ext_off)
                                C.free(u_mem)
                                allocs[alloc_idx] = nil
                                pos = next_pos
                                used_fast = true
                            end
                        end
                        if not used_fast then
                            local next_pos, scan_err = decodeDcScanJIT(
                                ptr, len, pos, scan_comps, scan_tbls, ns,
                                mcu_cols, mcu_rows, ah, al, restart_interval, bit)
                            if not next_pos then fail("decode", scan_err or "DC scan decode failed") end
                            pos = next_pos
                        end
                        scans_decoded = scans_decoded + 1
                        for s = 1, ns do
                            local ci = scan_comps[s].index
                            if dc_done_al[ci] == nil or al < dc_done_al[ci] then
                                dc_done_al[ci] = al
                            end
                        end
                        if allNeededDone() then break end
                    end
                    pos = skipEntropyFast(ffi, C, ptr, len, pos)
                else
                    pos = seg_end
                end
            end
        end

        if not comps or scans_decoded == 0 then
            fail("decode", "progressive JPEG contains no readable DC scan")
        end
        for ci in pairs(needed) do
            if dc_done_al[ci] == nil then
                fail("decode", "incomplete progressive JPEG DC scans")
            end
            if not qdc[comps[ci].tq] then
                fail("decode", "missing JPEG DC quantization table")
            end
        end

        local out_w, out_h = math.ceil(img_w / 8), math.ceil(img_h / 8)
        output = BB.new(out_w, out_h, BB.TYPE_BB8)
        if not output then fail("memory", "cannot allocate progressive DC output") end
        local dst_base = ffi.cast("uint8_t*", output.data)
        local dstride = tonumber(output.stride)

        local function dequant(val, q, al_v)
            if al_v and al_v > 0 then val = val + lshift(1, al_v - 1) end
            local p = math.floor(val * q * 0.125 + 128.5)
            if p < 0 then return 0 elseif p > 255 then return 255 end
            return p
        end

        if cs == 4 and nf == 4 then
            local cy, ck = comps[1], comps[4]
            local qy, qk = qdc[cy.tq], qdc[ck.tq]
            local ay, ak = dc_done_al[1], dc_done_al[4]
            local by_buf, bk_buf = cy.buf, ck.buf
            local sy, sk = cy.stride, ck.stride
            local y_same = (cy.H == hmax and cy.V == vmax)
            local k_same = (ck.H == hmax and ck.V == vmax)
            for oy = 0, out_h - 1 do
                local drow = dst_base + oy * dstride
                local ry = (y_same and oy or math.floor(oy * cy.V / vmax)) * sy
                local rk = (k_same and oy or math.floor(oy * ck.V / vmax)) * sk
                for ox = 0, out_w - 1 do
                    local yv = dequant(by_buf[ry + (y_same and ox or math.floor(ox * cy.H / hmax))], qy, ay)
                    local kv = dequant(bk_buf[rk + (k_same and ox or math.floor(ox * ck.H / hmax))], qk, ak)
                    drow[ox] = math.floor((yv * (255 - kv) + 127) / 255)
                end
            end
        elseif cs == 3 and nf == 4 then
            local c1, c2, c3, c4 = comps[1], comps[2], comps[3], comps[4]
            local q1, q2, q3, q4 = qdc[c1.tq], qdc[c2.tq], qdc[c3.tq], qdc[c4.tq]
            local a1, a2, a3, a4 = dc_done_al[1], dc_done_al[2], dc_done_al[3], dc_done_al[4]
            for oy = 0, out_h - 1 do
                local drow = dst_base + oy * dstride
                local r1 = math.floor(oy * c1.V / vmax) * c1.stride
                local r2 = math.floor(oy * c2.V / vmax) * c2.stride
                local r3 = math.floor(oy * c3.V / vmax) * c3.stride
                local r4 = math.floor(oy * c4.V / vmax) * c4.stride
                for ox = 0, out_w - 1 do
                    local v1 = 255 - dequant(c1.buf[r1 + math.floor(ox * c1.H / hmax)], q1, a1)
                    local v2 = 255 - dequant(c2.buf[r2 + math.floor(ox * c2.H / hmax)], q2, a2)
                    local v3 = 255 - dequant(c3.buf[r3 + math.floor(ox * c3.H / hmax)], q3, a3)
                    local v4 = 255 - dequant(c4.buf[r4 + math.floor(ox * c4.H / hmax)], q4, a4)
                    drow[ox] = math.floor(((77 * v1 + 150 * v2 + 29 * v3) * v4 + 32640) / 65280)
                end
            end
        elseif cs == 0 and nf >= 3 then
            local c1, c2, c3 = comps[1], comps[2], comps[3]
            local q1, q2, q3 = qdc[c1.tq], qdc[c2.tq], qdc[c3.tq]
            local a1, a2, a3 = dc_done_al[1], dc_done_al[2], dc_done_al[3]
            for oy = 0, out_h - 1 do
                local drow = dst_base + oy * dstride
                local r1 = math.floor(oy * c1.V / vmax) * c1.stride
                local r2 = math.floor(oy * c2.V / vmax) * c2.stride
                local r3 = math.floor(oy * c3.V / vmax) * c3.stride
                for ox = 0, out_w - 1 do
                    local v1 = dequant(c1.buf[r1 + math.floor(ox * c1.H / hmax)], q1, a1)
                    local v2 = dequant(c2.buf[r2 + math.floor(ox * c2.H / hmax)], q2, a2)
                    local v3 = dequant(c3.buf[r3 + math.floor(ox * c3.H / hmax)], q3, a3)
                    drow[ox] = math.floor((77 * v1 + 150 * v2 + 29 * v3 + 128) / 256)
                end
            end
        else
            local cy = comps[1]
            local qy, ay, by_buf, sy = qdc[cy.tq], dc_done_al[1], cy.buf, cy.stride
            local y_same = (cy.H == hmax and cy.V == vmax)
            for oy = 0, out_h - 1 do
                local drow = dst_base + oy * dstride
                local ry = (y_same and oy or math.floor(oy * cy.V / vmax)) * sy
                for ox = 0, out_w - 1 do
                    drow[ox] = dequant(by_buf[ry + (y_same and ox or math.floor(ox * cy.H / hmax))], qy, ay)
                end
            end
        end

        if log then
            log("lowmem: JPEG %dx%d cs=%d prog=1 -> %dx%d (DC 1/8 fast, %d scans, %d ms, peak %d KB)",
                img_w, img_h, tonumber(cs) or -1, out_w, out_h, scans_decoded,
                math.floor((clock() - started) * 1000), peakRssKb())
        end
    end)

    for _, mem in pairs(allocs) do
        if mem ~= nil then C.free(mem) end
    end
    if not ok then
        if output then output:free() end
        return errorResult(err)
    end
    return output
end

function Lowmem.decodeJPEG(data, log, want_color)
    local loaded, api = pcall(jpegBackend)
    if not loaded then return nil, "backend", tostring(api) end
    local ffi, C, J, BB = api.ffi, api.C, api.J, api.BB
    local handle, output, tmp_buf
    local last_cs, last_prog = nil, 0
    local ok, err = pcall(function()
        local clock = require("ffi/util").getTimestamp
        handle = api.init(J.TJINIT_DECOMPRESS)
        if handle == nil then fail("memory", "cannot allocate JPEG decoder") end
        local w, h, cs, prog, max_mem_mb
        local function checked(result)
            if result < 0 then
                local detail = ffi.string(J.tj3GetErrorStr(handle))
                if w and h then
                    detail = string.format("%s (%dx%d cs=%s prog=%s maxmem=%sMB)",
                        detail, w, h, tostring(cs), tostring(prog), tostring(max_mem_mb))
                end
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
        -- Coefficient storage for progressive JPEGs needs a generous bound on
        -- giant 20+ MB color covers, derived from live available physical RAM so
        -- the reader stays >= 96 MiB clear of OOM freezes.
        local Perf = require("opdsforcomic_perf")
        local mem = Perf.memoryStatus and Perf.memoryStatus() or nil
        max_mem_mb = Lowmem.jpegMaxMemoryMb(mem and mem.avail_kb)
        checked(J.tj3Set(handle, J.TJPARAM_MAXMEMORY, max_mem_mb))
        checked(J.tj3Set(handle, J.TJPARAM_SCANLIMIT, 100))
        checked(J.tj3DecompressHeader(handle, data, #data))
        w, h = J.tj3Get(handle, J.TJPARAM_JPEGWIDTH), J.tj3Get(handle, J.TJPARAM_JPEGHEIGHT)
        cs = J.tj3Get(handle, J.TJPARAM_COLORSPACE)
        prog = J.tj3Get(handle, J.TJPARAM_PROGRESSIVE)
        last_cs, last_prog = cs, prog
        -- Fast path for oversized progressive JPEGs on monochrome readers:
        -- jump directly to our JIT-compiled 1/8 grayscale DC decoder.
        if not want_color and prog == 1 then
            local pw, ph, pcomps, coeff_bytes = Lowmem.inspectProgressiveJpeg(data)
            if pcomps and (coeff_bytes > max_mem_mb * 1024 * 1024
                or Lowmem.shouldEarlyStopProgressive(pw, ph, pcomps)) then
                local dc_bb, dc_kind, dc_detail = Lowmem.decodeProgressiveJpegDC(data, cs, log)
                if dc_bb then
                    output = dc_bb
                    return
                end
                if log then
                    log("lowmem: direct progressive DC path failed (%s): %s",
                        tostring(dc_kind), tostring(dc_detail))
                end
            end
        end
        -- TurboJPEG scales during DCT decompression (1/2, 1/4, 1/8) and caps
        -- progressive coefficient memory via TJPARAM_MAXMEMORY, so images up
        -- to 256 Mpx never allocate full-resolution pixel memory.
        if w < 1 or h < 1 or w > Lowmem.STREAM_MAX_DIM or h > Lowmem.STREAM_MAX_DIM
            or w * h > Lowmem.STREAM_MAX_PIXELS then
            fail("budget", string.format("JPEG dimensions (%dx%d = %.1f Mpx) exceed the low-memory working budget",
                w, h, (w * h) / 1048576))
        end
        -- TJCS_CMYK (3) and TJCS_YCCK (4) reject TJPF_GRAY/TJPF_RGB in
        -- libjpeg-turbo; decompress to TJPF_CMYK into a transient C heap buffer
        -- and convert directly to grayscale or RGB24.
        local is_cmyk = (cs == 3 or cs == 4)
        local is_rgb_cs = (cs == 0)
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
        -- Color / CMYK cap pixels at 6 Mp so RGB24 stays <= 18 MiB (fits 24 MiB color stash).
        local JPEG_BUDGET = 8 * 1024 * 1024
        if want_color or is_cmyk then JPEG_BUDGET = 6 * 1024 * 1024 end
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
        output = BB.new(tw, th, want_color and BB.TYPE_BBRGB24 or BB.TYPE_BB8)
        if not output then fail("memory", "cannot allocate JPEG output buffer") end
        -- TurboJPEG scales while it decompresses, so there is a single block
        -- here rather than separate inflate/resample stages.
        local decode_started = clock()
        local mode_tag = want_color and " (color DCT)" or ""
        if is_cmyk then
            local tmp_bytes = tw * th * 4
            local has_ram = Perf.hasSystemRam(tmp_bytes + 48 * 1024 * 1024)
            if not has_ram then fail("memory", "insufficient physical RAM for CMYK JPEG decode") end
            tmp_buf = C.malloc(tmp_bytes)
            if tmp_buf == nil then fail("memory", "cannot allocate CMYK JPEG buffer") end
            local cmyk_ptr = ffi.cast("unsigned char*", tmp_buf)
            checked(J.tj3Decompress8(handle, data, #data, cmyk_ptr, tw * 4, J.TJPF_CMYK))
            if want_color then
                Lowmem.cmykToRGB(cmyk_ptr, tw, th, output)
                mode_tag = " (CMYK->RGB)"
            else
                Lowmem.cmykToGray(cmyk_ptr, tw, th, output)
                mode_tag = " (CMYK->gray)"
            end
            C.free(tmp_buf); tmp_buf = nil
        elseif want_color then
            checked(J.tj3Decompress8(handle, data, #data, ffi.cast("unsigned char*", output.data),
                output.stride, J.TJPF_RGB))
        elseif is_rgb_cs then
            local r = J.tj3Decompress8(handle, data, #data, ffi.cast("unsigned char*", output.data),
                output.stride, J.TJPF_GRAY)
            if r < 0 then
                local tmp_bytes = tw * th * 3
                if not Perf.hasSystemRam(tmp_bytes + 48 * 1024 * 1024) then
                    fail("memory", "insufficient physical RAM for RGB JPEG decode")
                end
                tmp_buf = C.malloc(tmp_bytes)
                if tmp_buf == nil then fail("memory", "cannot allocate RGB JPEG buffer") end
                local rgb_ptr = ffi.cast("unsigned char*", tmp_buf)
                checked(J.tj3Decompress8(handle, data, #data, rgb_ptr, tw * 3, J.TJPF_RGB))
                local dst_base, dstride, sstride = ffi.cast("uint8_t*", output.data), tonumber(output.stride), tw * 3
                for y = 0, th - 1 do
                    local srow, drow = rgb_ptr + y * sstride, dst_base + y * dstride
                    for x = 0, tw - 1 do
                        local i = x * 3
                        drow[x] = math.floor((77 * srow[i] + 150 * srow[i + 1] + 29 * srow[i + 2] + 128) / 256)
                    end
                end
                C.free(tmp_buf); tmp_buf = nil
                mode_tag = " (RGB->gray)"
            end
        else
            checked(J.tj3Decompress8(handle, data, #data, ffi.cast("unsigned char*", output.data),
                output.stride, J.TJPF_GRAY))
        end
        local decode_ms = math.floor((clock() - decode_started) * 1000)
        if log then log("lowmem: JPEG %dx%d cs=%d prog=%d maxmem=%dMB -> %dx%d, %d px of %d budget (decode %d ms, peak %d KB)%s",
            w, h, cs, prog, max_mem_mb, tw, th, tw * th, JPEG_BUDGET, decode_ms, peakRssKb(), mode_tag) end
    end)
    if tmp_buf ~= nil then C.free(tmp_buf) end
    if handle ~= nil then J.tj3Destroy(handle) end
    if not ok then
        if output then output:free(); output = nil end
        local kind, detail = require("opdsforcomic_image").errorKind(err)
        -- When a massive progressive JPEG (e.g. 11473x14999 YCbCr = 516 MiB or
        -- 6071x8379 YCCK = 407 MiB) exceeds libjpeg-turbo's full-image DCT
        -- coefficient memory cap, decode its DC scans directly at 1/8 scale
        -- (~3-6 MiB RAM, native screen resolution) instead of failing.
        if kind == "budget" and last_prog == 1
            and tostring(detail):lower():find("memory limit", 1, true) then
            local dc_bb, dc_kind, dc_detail = Lowmem.decodeProgressiveJpegDC(data, last_cs, log)
            if dc_bb then return dc_bb end
            if log then
                log("lowmem: progressive DC fallback failed (%s): %s",
                    tostring(dc_kind), tostring(dc_detail))
            end
        end
        return nil, kind, detail
    end
    return output
end

return Lowmem
