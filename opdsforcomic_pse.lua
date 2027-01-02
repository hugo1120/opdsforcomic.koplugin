local DataStorage = require("datastorage")
local http = require("socket.http")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local logger = require("logger")
local Notification = require("ui/widget/notification")
local RenderImage = require("ui/renderimage")
local Screen = require("device").screen
local socket = require("socket")
local socketutil = require("socketutil")
local UIManager = require("ui/uimanager")
local url = require("socket.url")
local util = require("util")
local lfs = require("libs/libkoreader-lfs")
local ffiUtil = require("ffi/util")
local _ = require("gettext")
local T = ffiUtil.template

local OPDSPSE = {}

--[[--
Page prefetching and caching.

The stock plugin fetches each page lazily on the UI thread: page N is
requested only when the viewer asks for it, blocking on a full HTTP round
trip followed by a JPEG decode. On a slow device over a slow link that makes
every page turn wait.

This fork keeps pages either side of the current one ready:

  * raw image bytes, evicting pages furthest from the current source page
  * optional disk cache (disabled by default)
  * cancellable subprocess prefetch while the reader is looking at a page
  * decoded whole pages and halves with a shared 20 MiB stash budget

ImageViewer owns and frees every buffer handed to it. Stash hits return a
private copy, so the cached original never becomes a freed viewer buffer.
]]

--- Number of pages kept ready ahead of / behind the current page.
---
--- Depth ahead is nearly free in steady state: reading forwards consumes one
--- prefetched page per turn and fetches exactly one new one, so 2 and 3 cost
--- the same bandwidth and differ only in how much slack there is before the
--- reader outruns the link. Depth behind is insurance for jumping backwards
--- past what is still cached.
local PREFETCH_AHEAD = 3
local PREFETCH_BEHIND = 2
--- How long to wait after a page turn before fetching, in seconds. Lets the
--- e-ink refresh settle before launching a background fetch.
local PREFETCH_DELAY = 0.35
--- Delay between successive fetches while filling the window. Shorter than
--- PREFETCH_DELAY; limits process churn while the cache fills.
local PREFETCH_CHAIN_DELAY = 0.25
--- When a dialog is on top of the viewer, a prefetch is postponed by this
--- much and retried, up to PREFETCH_DEFER_MAX times, instead of blocking the
--- UI thread behind an open dialog. Roughly ten seconds of patience in total.
local PREFETCH_DEFER_DELAY = 0.5
local PREFETCH_DEFER_MAX = 20
--- Memory cache bound, in bytes rather than pages, so a server with large
--- pages keeps fewer of them instead of quietly eating memory. MIN_PAGES is
--- the floor that keeps it usable even when a single page is huge.
--- 9 MiB, not 8: on device a big chapter's two-page look-ahead sat at 7.33 MiB
--- against an 8.39 MiB target and was refused 229 times in two days, each
--- refusal turning a prefetch hit into a synchronous ~700 ms download. The
--- admission path already grants a leading pair 25% of headroom, so the real
--- ceiling here is ~11.25 MiB; one more MiB stayed well clear of the 200 MB
--- alarm on the 512 MB device.
---
--- 12 MiB since 2026-11-05: the 2026-11-04 log shows the same refusal coming
--- back on a chapter of 1833x2837 JPEGs at 1.5-2.0 MB each -- four
--- `prefetch: budget skip` between 6.6 and 9.3 MB cached, and 17 of 23 turns
--- falling back to the network at 1000-1500 ms a page. Five pages of that size
--- do not fit in nine; twelve holds them and still leaves the alarm line alone
--- (measured VmHWM 100.9 MB against 200).
--- 32 MiB since 0.1.9-dev.9: matches FETCH_MAX_BYTES so consecutive 18-23 MB
--- color covers fit the leading pair (40 MiB headroom) instead of dropping
--- prefetched covers and stalling the UI thread on 9 s synchronous downloads.
--- Live /proc/meminfo guards still pause prefetch if free RAM drops < 110 MB.
local MEM_CACHE_MAX_BYTES = 32 * 1024 * 1024
local MEM_CACHE_MIN_PAGES = 2
--- Prefetch timeouts, in seconds. Six seconds clears single-core CPU contention
--- when background predecode overlaps a 4-5 MB Wi-Fi download, while still
--- bounded by PREFETCH_TOTAL_TIMEOUT (15 s) and running off the UI thread.
local PREFETCH_BLOCK_TIMEOUT = 6
local PREFETCH_TOTAL_TIMEOUT = 30
--- How many prefetch failures *inside one PREFETCH_FAIL_WINDOW* leave the
--- look-ahead chain down for PREFETCH_COOLDOWN. A window, not a streak: the
--- failure this break exists for is a link that is intermittently bad, and a
--- streak count cannot see it — fail, fail, succeed, fail, fail clears the
--- count on every success and never reaches three. Five such moments in the
--- 2026-09-25 log (14:15, 14:16, 14:46, 17:25, 19:57) walked straight past it.
local PREFETCH_FAIL_MAX = 3
--- How long the chain stays down once that happens, in seconds. Long enough for
--- a Wi-Fi reassociation to complete, short enough that the reader never has to
--- do anything to get prefetching back.
local PREFETCH_COOLDOWN = 45

--- The close-time progress report. How long to wait after the viewer closes
--- before sending it, and the timeouts for the request itself, in seconds.
---
--- Reports run in a serial subprocess queue. The delay lets the browser paint;
--- socket and worker deadlines bound both network waits and DNS resolution.
local PROGRESS_REPORT_DELAY = 1
local PROGRESS_BLOCK_TIMEOUT = 4
local PROGRESS_TOTAL_TIMEOUT = 8

--- On-disk page cache. Off by default: writing a page to the SD card is
--- synchronous and sits on the page-turn path, which costs more than it
--- saves unless the reader actually revisits chapters. Measured logs showed
--- zero disk hits in a normal session. Turn it on if you re-read chapters
--- and would rather pay at fetch time than at open time.
local DISK_CACHE_ENABLED = false
local DISK_CACHE_SUBDIR = "opdsforcomic_pse"
local DISK_CACHE_MAX_BYTES = 64 * 1024 * 1024
--- Pages already on disk are trusted only for this long, in seconds.
local DISK_CACHE_MAX_AGE = 30 * 24 * 60 * 60

--- Downscale images to at most this multiple of the screen size before handing
--- them to the viewer. 0 disables it, and it is disabled by default.
---
--- This is off because it usually costs more than it saves: the ImageViewer
--- starts at scale_factor 0 ("scaled for best fit", see imageviewer.lua), so
--- ImageWidget scales the buffer down to the screen anyway. Capping at 3x the
--- screen would make it scale twice — once here, once there — for no CPU gain.
--- A cap of exactly 1x would make the second scale a no-op and cut the memory
--- a page retains (a full-resolution scan can be tens of MB), but it would also
--- make zooming in pointless. Worth revisiting only if the logs show memory
--- pressure rather than network or decode being the bottleneck.
local MAX_DECODE_SCALE = 0

--- How many finished spread halves the stash keeps, least recently used first
--- out.
---
--- Three, and the number is derived rather than tuned. The stash holds both
--- halves of a sheet now (see renderSlot), so the question is which three. Read
--- a spread left to right and the slots go h1 sN, h2 sN, h1 sN+1, h2 sN+1. A
--- slot is only ever reached without a decode if it is already resident, and
--- the slots that can be reached that way are the neighbours of where the
--- reader is: sitting on h1 sN that is {h2 sN ahead, h2 sN-1 behind}, and
--- sitting on h2 sN it is {h1 sN behind}. The largest set that covers every
--- position at once is {h1 sN, h2 sN, h2 sN-1} -- three. Depth two loses the
--- first member, which is why a back turn onto the *front* half of a sheet
--- re-decoded; depth four buys nothing at all.
---
--- Measured on this panel: a stashed half costs ~140 ms to hand over against
--- ~1180 ms to decode, cut and crop a fresh one, and a chapter's log showed
--- seven of twenty-seven screens rendered more than once, all of them front
--- halves -- 10.1 s of a 43-render session spent decoding pictures the reader
--- had already seen.
---
--- Depth is also limited by the shared 20 MiB byte budget and a 10 MiB
--- per-entry admission limit. Large monochrome PNG/JPEG pages are reduced by
--- the low-memory decoder before splitting; the cache never retains their
--- full-resolution buffers. KOReader's memory warning is only an alert, not
--- an allocation limit, so these budgets must leave room for decode and UI.
---
--- Both numbers were 8/16 until 2026-10-22. A 4000x3000 chapter decodes to
--- 3344x2508 = 8,386,752 bytes, which the 16 MiB total could hold exactly
--- once: every page turn evicted the one before it, and turning back cost a
--- 1.0 s re-decode (7 `released decoded cache before allocation` in one
--- device log, all in that chapter). 20 MiB holds a leading pair of them.
--- Measured peak on that device was 107 MB against a 200 MB warning line, so
--- the extra 4 MiB is affordable; the 32/64 that 0.1.6 rejected is not.
--- 4 slots since 0.1.9-dev.3 (still bounded by STASH_TOTAL_MAX_BYTES = 20 MiB):
--- allows idle prewarm to stash both halves of the next spread without evicting
--- the current spread's other half, so both forward and back turns hit stash.
--- 6 slots since 0.1.9-dev.12 (still strictly bounded by STASH_TOTAL_MAX_BYTES =
--- 20 MiB): holds up to 3 spreads (6 halves) so brief back-turns of 2-3 pages
--- stay instant (~10 ms) instead of evicting and re-decoding for 1.4 s.
local STASH_DEPTH = 6
local STASH_TOTAL_MAX_BYTES = 20 * 1024 * 1024

--- Auto page crop, trimming blank margins. Off by default: it costs a grid of
--- pixel reads per page and it can only ever guess.
---
--- The approach follows TinyPic / Kindle Comic Converter, which detect the
--- background colour from the corners, binarise, and take the bounding box of
--- what is left, with several chances to bail out and leave the page alone.
--- The one deliberate difference is sampling: those tools scan every pixel
--- through PIL, which is far too slow in Lua on this class of device. Page
--- margins are large relative to the page, so a coarse grid resolves them.
---
--- TinyPic also offers a page-number pass. It is not implemented here: it has
--- to tell a page number from a small panel sitting at the bottom centre, and
--- getting that wrong silently deletes artwork.
local AUTOCROP_KEY = "opdsforcomic_autocrop"
local AUTOCROP_SAMPLES = 96        -- grid points per axis
--- 0..3, mapped to a binarisation threshold of 240 - power*64, as TinyPic
--- does. Kept well below TinyPic's default of 1.0: cropping into a light
--- screentone is far worse than leaving a margin behind.
local AUTOCROP_POWER = 0.6
local AUTOCROP_EDGE_BAND = 2       -- outermost grid lines treated as border
local AUTOCROP_EDGE_NOISE_MAX = 0.02
local AUTOCROP_MIN_GAIN = 0.02     -- ignore trims smaller than this fraction
local AUTOCROP_MAX_TRIM = 0.35     -- never cut more than this off one side

--- The plugin cannot ship a translation catalogue of its own: KOReader's
--- gettext only ever reads l10n/<lang>/koreader.mo from the install root
--- (see gettext.lua), and no bundled plugin carries one. So the few labels
--- added here bring their own two languages.
local function L(en, zh)
    local lang = _.current_lang
    if lang and lang:sub(1, 2) == "zh" then return zh end
    return en
end

--- Showing two pages at once, laid out the way the KOReader comic plugin
--- (comicreader.koplugin) does it, which is also where the pairing rules and
--- the "first page is cover" idea come from.
---
--- Here it is a display-time composite rather than a reader-level one: the
--- page-stream path hands ImageViewer a single buffer, so two pages are
--- decoded and stitched into one wide image before display. Prefetching is
--- untouched by any of this, because it caches raw bytes per source page
--- regardless of how many of them end up side by side.
local DUAL_KEY = "opdsforcomic_dual_page"
local DUAL_RTL_KEY = "opdsforcomic_dual_rtl"
local DUAL_COVER_KEY = "opdsforcomic_dual_cover"
--- Remembers whether the current DUAL_KEY value came from the rotation or from
--- a by-hand toggle. Rotation and dual-page are tied together, but only
--- dual-page is persisted: without this flag a chapter opened right after a
--- rotated one would come up two-page while upright. Tracking the origin lets
--- an automatic value be dropped on entry while a by-hand choice carries over.
local DUAL_AUTO_KEY = "opdsforcomic_dual_auto"

--- Left-handed hold: the whole screen flipped upside down (180°).
---
--- The reader flips the *device*, not the page, and that is what makes this
--- free. KOReader's input layer answers a 180° screen rotation by swapping the
--- physical page-turn keys (input.lua: the DEVICE_ROTATED_UPSIDE_DOWN row of
--- rotation_map turns LPgFwd into LPgBack, RPgFwd into RPgBack, Up into Down),
--- so flipping the screen flips the buttons too -- exactly what a left-hand
--- grip needs, with nothing for this file to remap by hand. A by-hand toggle
--- while reading applies immediately; the setting is recalled when a chapter
--- opens, and the rotation is put back when the viewer closes, so the file
--- manager does not come up upside down.
local INVERT_KEY = "opdsforcomic_invert180"
local INVERT_180 = 2 -- rotation modes advance in 90° steps; +2 is upside down.

--- Cutting a two-page scan into the two pages it holds.
---
--- Some releases store a spread as one landscape image. Read as it comes it is
--- a page to squint at, and pairing it with its neighbour under dual-page
--- would put four pages on screen. So each sheet is measured, and when it
--- really does hold two pages the reader is shown one of them at a time.
---
--- The verdict rests on the sheet's aspect ratio, because that is the only
--- thing known about an image before it is decoded -- and the one property
--- that holds at any scan resolution. A manga page is portrait; two of them
--- side by side are landscape. 1.15 rather than 1.0 because a scan trimmed to
--- its artwork loses most of its margin and can come out barely wider than
--- tall, while a genuine pair sits nearer 1.4. The upper bound is there
--- because past roughly two pages' worth of width the sheet is a strip -- a
--- panorama panel, or the scanner's own mess -- and halving that would slice
--- artwork instead of separating pages.
---
--- What no ratio can catch is a scan stored rotated a quarter turn: a lone
--- page in that state is landscape and would be cut in half. Nothing local
--- tells that apart from a spread, so the cure is to turn the setting off.
local SPLIT_KEY = "opdsforcomic_split_spread"
local SPLIT_MIN_ASPECT = 1.15
local SPLIT_MAX_ASPECT = 2.1

local function splitOn()
    return G_reader_settings:isTrue(SPLIT_KEY)
end

--- Does this sheet hold two pages?
local function looksLikeSpread(w, h)
    if not w or not h or h <= 0 then return false end
    local aspect = w / h
    return aspect >= SPLIT_MIN_ASPECT and aspect <= SPLIT_MAX_ASPECT
end

local function dualPageOn()
    -- Never alongside the split: gluing two spreads together would put four
    -- pages on one screen. Deciding it in this one place rather than at each
    -- call site means the pairing, the page counts and the prefetch depth all
    -- follow without having to know the split exists.
    if splitOn() then return false end
    return G_reader_settings:isTrue(DUAL_KEY)
end

--- Right to left unless the reader says otherwise: this is a manga plugin.
--- One direction for the whole plugin: it decides which page of a pair goes on
--- the right when two are stitched together, and which half of a sheet is read
--- first when one is cut in two.
local function rtlReading()
    local v = G_reader_settings:readSetting(DUAL_RTL_KEY)
    return v == nil or v == true
end

local function dualCoverFirst()
    return G_reader_settings:isTrue(DUAL_COVER_KEY)
end

--- Source pages (1-based) making up a 1-based spread.
---
--- Without a cover the spreads are (1,2) (3,4) (5,6)…; with one, page 1
--- stands alone and the spreads become (2,3) (4,5) (6,7)… — that shift is
--- the whole point of the setting, since a scanned cover otherwise gets
--- paired with the first story page and every later pair is out by one.
local function spreadPages(spread, pages)
    if not dualPageOn() then return { spread } end
    local base
    if dualCoverFirst() then
        if spread <= 1 then return { 1 } end
        base = 2 * (spread - 1)
    else
        base = 2 * spread - 1
    end
    if base > pages then return {} end
    local out = { base }
    if base + 1 <= pages then out[#out + 1] = base + 1 end
    return out
end

local function spreadCountOf(pages)
    if not dualPageOn() then return pages end
    if pages < 1 then return 0 end
    if dualCoverFirst() then
        return 1 + math.ceil((pages - 1) / 2)
    end
    return math.ceil(pages / 2)
end

--- Inverse of spreadPages: which spread holds a given 1-based source page.
local function spreadOfPage(page)
    if not dualPageOn() then return page end
    if dualCoverFirst() then
        if page <= 1 then return 1 end
        return math.floor(page / 2) + 1
    end
    return math.ceil(page / 2)
end

local LOG_PREFIX = "opdsforcomic: "
local function log(fmt, ...)
    if select("#", ...) > 0 then
        logger.dbg(LOG_PREFIX .. string.format(fmt, ...))
    else
        logger.dbg(LOG_PREFIX .. fmt)
    end
end

-- NOTE: ffi/util's getTimestamp() returns *seconds* (secs + usecs/1e6), not
-- milliseconds. Keep the timestamps in that unit and convert only the delta,
-- so the arithmetic stays in double precision.
local ok_time, monotonic_time = pcall(require, "ui/time")
local function now()
    if ok_time and monotonic_time and monotonic_time.now and monotonic_time.to_s then
        local v = monotonic_time.now()
        if type(v) == "number" then return monotonic_time.to_s(v) end
    end
    return ffiUtil.getTimestamp()
end

local function elapsedMs(started)
    return math.floor((now() - started) * 1000)
end

--- djb2, kept in double range so it stays exact. Filenames only need to be
--- stable and collision-rare, not cryptographic.
local function hashKey(s)
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % 4294967296
    end
    return string.format("%08x%x", h, #s)
end

local disk_cache_dir
local disk_cache_unavailable = false

local function getDiskCacheDir()
    if disk_cache_unavailable or not DISK_CACHE_ENABLED then return nil end
    if disk_cache_dir then return disk_cache_dir end
    local dir = DataStorage:getDataDir() .. "/cache/" .. DISK_CACHE_SUBDIR
    if not util.directoryExists(dir) then
        local ok = util.makePath(dir)
        if not ok or not util.directoryExists(dir) then
            log("disk cache unavailable, continuing memory-only")
            disk_cache_unavailable = true
            return nil
        end
    end
    disk_cache_dir = dir
    return dir
end

--- `key` identifies a page uniquely: the catalog's page-URL template plus the
--- page index. Hashing only the index would make different chapters and
--- different servers collide on the same cache file.
local function diskCachePath(key)
    local dir = getDiskCacheDir()
    if not dir then return nil end
    return dir .. "/" .. hashKey(key)
end

local function diskCacheGet(key)
    local path = diskCachePath(key)
    if not path then return nil end
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    if attr.modification and os.time() - attr.modification > DISK_CACHE_MAX_AGE then
        os.remove(path)
        return nil
    end
    local data = util.readFromFile(path, "rb")
    if not data or #data == 0 then
        os.remove(path)
        return nil
    end
    return data
end

local function diskCachePut(key, data)
    local path = diskCachePath(key)
    if not path or not data then return false end
    util.writeToFile(data, path, false, false, false)
    return true
end

--- Existence check without reading the file, so the prefetcher can skip a
--- page that is already on disk instead of downloading it again.
local function diskCacheHas(key)
    local path = diskCachePath(key)
    if not path then return false end
    local attr = lfs.attributes(path)
    return attr ~= nil and attr.mode == "file" and (attr.size or 0) > 0
end

--- Trims the cache back under its size cap, oldest files first. Runs on a
--- scheduled callback rather than inline, so opening a chapter never waits
--- on a directory walk.
local function diskCacheEvict()
    local dir = getDiskCacheDir()
    if not dir then return end
    local files, total = {}, 0
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local path = dir .. "/" .. entry
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" then
                local size = attr.size or 0
                total = total + size
                table.insert(files, {
                    path = path, size = size, mtime = attr.modification or 0,
                })
            end
        end
    end
    if total <= DISK_CACHE_MAX_BYTES then
        log("disk cache: %d files, %.1f MB", #files, total / 1048576)
        return
    end
    table.sort(files, function(a, b) return a.mtime < b.mtime end)
    local removed, freed = 0, 0
    for _, f in ipairs(files) do
        if total <= DISK_CACHE_MAX_BYTES then break end
        if os.remove(f.path) then
            total = total - f.size
            freed = freed + f.size
            removed = removed + 1
        end
    end
    log("disk cache: evicted %d files (%.1f MB), %.1f MB left",
        removed, freed / 1048576, total / 1048576)
end

--- Renders image bytes, downscaling first if the image is much larger than
--- the screen. Returns nil if the bytes could not be decoded at all.
--- Reads the page on a coarse grid and reports which samples look like ink.
---
--- Everything downstream works off this grid rather than the pixels: a
--- full-resolution scan is tens of millions of pixels and Lua is in no
--- position to walk them on this hardware.
local function samplePage(bb)
    local w, h = bb:getWidth(), bb:getHeight()
    if w < 16 or h < 16 then return nil end

    local cols = math.min(AUTOCROP_SAMPLES, w)
    local rows = math.min(AUTOCROP_SAMPLES, h)

    local lum = {}
    for r = 1, rows do
        local y = math.floor((r - 0.5) * h / rows)
        local row = {}
        for c = 1, cols do
            local x = math.floor((c - 0.5) * w / cols)
            local px = bb:getPixel(x, y)
            -- getColor8() reduces every buffer type to a 0..255 grey.
            row[c] = px and px:getColor8().a or 255
        end
        lum[r] = row
    end

    -- Background from the four corners. Manga has black pages as well as
    -- white ones, and assuming white on a black page would invert the whole
    -- decision — cropping the artwork away and keeping the margins.
    local corners = (lum[1][1] + lum[1][cols] + lum[rows][1] + lum[rows][cols]) / 4
    local invert = corners <= 128

    local threshold = 240 - AUTOCROP_POWER * 64
    local content, col_hits, row_hits = {}, {}, {}
    for c = 1, cols do col_hits[c] = 0 end
    for r = 1, rows do
        row_hits[r] = 0
        content[r] = {}
        for c = 1, cols do
            local v = lum[r][c]
            if invert then v = 255 - v end
            if v <= threshold then
                content[r][c] = true
                col_hits[c] = col_hits[c] + 1
                row_hits[r] = row_hits[r] + 1
            else
                content[r][c] = false
            end
        end
    end

    return {
        w = w, h = h, cols = cols, rows = rows, corners = corners,
        content = content, col_hits = col_hits, row_hits = row_hits,
    }
end

--- Clears content from the outermost grid lines when they hold only a trace
--- of it. A speck or two of scanner noise on the very edge would otherwise
--- pin the bounding box to the page border and defeat the crop entirely.
--- TinyPic's ignore_pixels_near_edge, run on the sampled grid.
local function clearEdgeNoise(a)
    local function clearLine(is_row, idx)
        local total = is_row and a.cols or a.rows
        local hits = is_row and a.row_hits[idx] or a.col_hits[idx]
        if hits == 0 or hits / total >= AUTOCROP_EDGE_NOISE_MAX then return end
        for i = 1, total do
            local r = is_row and idx or i
            local c = is_row and i or idx
            if a.content[r][c] then
                a.content[r][c] = false
                a.row_hits[r] = a.row_hits[r] - 1
                a.col_hits[c] = a.col_hits[c] - 1
            end
        end
    end
    for k = 1, AUTOCROP_EDGE_BAND do
        clearLine(true, k)
        clearLine(true, a.rows - k + 1)
        clearLine(false, k)
        clearLine(false, a.cols - k + 1)
    end
end

--- Grid cells back to page pixels, padded by one cell. A cell is about the
--- resolution of the measurement, so that slack is what keeps the crop from
--- shaving a sliver off the artwork.
local function gridBBox(a)
    local top, bottom, left, right
    for r = 1, a.rows do
        if a.row_hits[r] > 0 then
            top = top or r
            bottom = r
        end
    end
    for c = 1, a.cols do
        if a.col_hits[c] > 0 then
            left = left or c
            right = c
        end
    end
    if not top or not left then return nil end

    local pad_x = math.ceil(a.w / a.cols)
    local pad_y = math.ceil(a.h / a.rows)
    local x0 = math.max(0, math.floor((left - 1) * a.w / a.cols) - pad_x)
    local y0 = math.max(0, math.floor((top - 1) * a.h / a.rows) - pad_y)
    local x1 = math.min(a.w, math.floor(right * a.w / a.cols) + pad_x)
    local y1 = math.min(a.h, math.floor(bottom * a.h / a.rows) + pad_y)
    return x0, y0, x1, y1
end

--- Returns a crop box, or nil to leave the page alone.
local function measureCrop(bb)
    local a = samplePage(bb)
    if not a then return nil end
    clearEdgeNoise(a)

    local x0, y0, x1, y1 = gridBBox(a)
    if not x0 then return nil end

    -- Bail out unless the crop both gains something and stays sane. This is
    -- guesswork on a sampled grid: doing nothing is always an acceptable
    -- answer, cropping into the artwork is not.
    local w, h = a.w, a.h
    if x0 > w * AUTOCROP_MAX_TRIM or (w - x1) > w * AUTOCROP_MAX_TRIM then return nil end
    if y0 > h * AUTOCROP_MAX_TRIM or (h - y1) > h * AUTOCROP_MAX_TRIM then return nil end
    local gain_x = (x0 + (w - x1)) / w
    local gain_y = (y0 + (h - y1)) / h
    if gain_x < AUTOCROP_MIN_GAIN and gain_y < AUTOCROP_MIN_GAIN then return nil end
    if x1 - x0 < w * 0.2 or y1 - y0 < h * 0.2 then return nil end

    local bg
    if a.corners >= 235 then bg = 255
    elseif a.corners <= 20 then bg = 0 end
    return { x0, y0, x1, y1, bg = bg }
end

--- Tone: the "washed-out" / "too dark" cure, as one gamma slider.
---
--- Linear contrast (raise the numbers) needs a negative offset for the bright
--- side, and no BlitBuffer C primitive accepts one. A gamma curve,
--- out = 255*(in/255)^g does what the two complaints actually want: over 1
--- darkens the midtones, under 1 brightens them, black and white stay put.
--- fz_gamma_pixmap is that curve in C; KOReader's PDF reader exposes it as
--- its Contrast slider.
---
--- Verified on this device by a throwaway probe before writing any of this:
--- a plugin may ffi.loadlib("wrap-mupdf") and build its own fz_context (the
--- version string must match the library, so it is read out of ffi/mupdf.lua
--- rather than hardcoded); and one pass over a half-page (1994x3000) measured
--- ~54 ms. The probe only stood up the gray path (TYPE_BB8, JPEG pages via
--- TurboJPEG); PNG pages take MuPDF's renderImage, which hands back BBRGB24,
--- so that path is driven with fz_device_rgb on the same layout assumption
--- (stride walked as given) and is being validated on device now.
local DARKEN_KEY = "opdsforcomic_darken"
local DARKEN_DEFAULT = 1.0

--- The gammas the tone control walks through, brightest first.
---
--- One list rather than a range, because the two directions cannot share a
--- step. Brightening is steep -- 0.5 is already obvious on a scan -- so 0.1 is
--- the useful resolution and the whole bright side is five rungs. Darkening is
--- flat near white: a pow curve with g > 1 mostly eats midtones, so a white 240
--- only falls to 226 at g=2 and 200 at g=4, which means the number has to look
--- absurd before e-ink shows anything -- and walking up there at 0.1 would cost
--- about ninety taps to cross. Hence the coarse 1.0 ladder above 1.0.
---
--- Handed to the SpinWidget as a value_table of *strings*: the widget prints a
--- table entry exactly as it stands, so "1.0" survives as "1.0" rather than the
--- "1" Lua's tostring would make of it.
local TONE_LEVELS = {
    "0.5", "0.6", "0.7", "0.8", "0.9", -- brightening: steep, so fine steps
    "1.0",                             -- untouched
    "2", "3", "4", "5", "6", "7", "8", "9", "10", -- darkening: flat, so coarse
}
--- Where "1.0" sits in the list above, and where a fresh reader starts.
local TONE_DEFAULT_INDEX = 6

--- Where `gamma` sits on that ladder.
---
--- A value off the ladder -- saved by a build whose control was a plain range,
--- or typed into settings.reader.lua by hand -- lands on the nearest rung
--- instead of falling off it, so the dialog always opens on something it can
--- offer. Ties go to the lower rung, which is the one that darkens less.
local function toneIndex(gamma)
    local best, best_gap = TONE_DEFAULT_INDEX, math.huge
    for i = 1, #TONE_LEVELS do
        local gap = math.abs(tonumber(TONE_LEVELS[i]) - gamma)
        if gap < best_gap then
            best, best_gap = i, gap
        end
    end
    return best
end

--- The reader's gamma. 1.0 is "leave it alone". The type check covers both the
--- first shipped build, which stored a boolean here, and a hand-edited
--- settings.reader.lua holding a string: neither is a gamma, and either one
--- would otherwise reach the curve -- or the ladder, which subtracts it.
local function gammaValue()
    local v = G_reader_settings:readSetting(DARKEN_KEY, DARKEN_DEFAULT)
    if type(v) ~= "number" then return DARKEN_DEFAULT end
    return v
end

--- Color saturation multiplier k (1.0 = untouched, up to 2.5 in 0.1 steps)
--- for color e-ink screens such as Kaleido 3. Always 1.0 on monochrome readers.
local function saturationValue()
    local Device = require("device")
    if not (Device and Device.hasColorScreen and Device:hasColorScreen()) then
        return 1.0
    end
    local v = G_reader_settings:readSetting("opdsforcomic_saturation", 1.0)
    if type(v) ~= "number" or v < 1.0 then return 1.0 end
    if v > 2.5 then return 2.5 end
    return math.floor(v * 10 + 0.5) / 10
end

--- Assigned the real FFI implementation below -- after renderSlot on purpose,
--- so the render path stays testable without a device; a test injects a mock.
local darkenBuffer = nil

--- Applies the curve (and optional RGB saturation on color screens) to a
--- freshly decoded sheet, in place. Returns the sheet unchanged (nil for
--- "nothing happened" so the caller can tell) when the backer cannot run.
--- Never fails the page.
local function applyDarken(bb, gamma_value, sat_value)
    if not darkenBuffer then return nil end
    return darkenBuffer(bb, gamma_value, sat_value)
end

local function cropTo(bb, box)
    local w, h = box[3] - box[1], box[4] - box[2]
    if w <= 0 or h <= 0 then return nil end
    local Blitbuffer = require("ffi/blitbuffer")
    local out = Blitbuffer.new(w, h, bb:getType())
    if not out then return nil end
    out:blitFrom(bb, 0, 0, box[1], box[2], w, h)
    return out
end

--- Where half number `side` (1 or 2) sits on a two-page sheet, as a box in the
--- sheet's own coordinates.
---
--- Side 1 is the first page of the pair, and in a right-to-left manga that is
--- the half on the right. The cut is the geometric middle: a scan's gutter can
--- be a black band, a hairline rule or a crease, and every one of those reads
--- as content or as noise depending on the paper, so a search for it would
--- sometimes land inside a panel. The middle is never wrong by much, and the
--- auto crop trims what is left of the gutter when it is switched on.
---
--- Returned as a box rather than as a cut-out buffer because the box is what
--- both callers actually want: one cuts the half as it came off the sheet, the
--- other cuts it with its crop box already applied. Keeping the arithmetic in
--- one place is what stops those two from drifting apart.
local function halfRect(sheet_w, sheet_h, side, rtl)
    local left_w = math.floor(sheet_w / 2)
    if left_w < 1 or sheet_w - left_w < 1 then return nil end
    -- `side == 1` means "the first page of the pair"; rtl puts that page on the
    -- right, so the two only disagree when the reader asked for the other
    -- reading direction.
    if (side == 1) == rtl then
        return { left_w, 0, sheet_w, sheet_h }
    end
    return { 0, 0, left_w, sheet_h }
end

--- Cuts half `rect` out of `sheet` in one pass, applying `box` -- a crop box
--- measured on that half -- at the same time. `box` is a table, or false for a
--- half that was measured and had nothing to trim; the caller only gets here
--- once the box is known either way.
---
--- The offsets add because each box is stated in its own frame: `rect` is in
--- the sheet's coordinates and `box` is in the half's, so the trim is just
--- shifted by where the half sits.
---
--- One pass instead of two is the entire point. Cutting a half out and then
--- trimming it moves the same pixels twice; on this panel the pair measured
--- 293 ms (cut) + 259 ms (crop) of a 1180 ms half render, against ~250 ms for
--- the fused form. It matters most on re-renders, which are what a chapter
--- actually spends its time on: the first render of a half has to cut before
--- there is anything to measure (see renderSlot).
local function cutHalf(sheet, rect, box)
    if box then
        return cropTo(sheet, { rect[1] + box[1], rect[2] + box[2],
                               rect[1] + box[3], rect[2] + box[4] })
    end
    return cropTo(sheet, rect)
end

--- A private copy of a BlitBuffer.
---
--- Needed wherever one buffer has to be kept while the caller carries on using
--- -- and eventually frees -- the original. The page table is marked
--- image_disposable, so the viewer frees whatever the page table hands it;
--- anything the plugin wants to hold past that hand-over has to be a copy.
local function copyBlitbuffer(bb, for_stash)
    if for_stash and not require("opdsforcomic_perf").canStash(bb) then return nil end
    local w, h = bb:getWidth(), bb:getHeight()
    local Blitbuffer = require("ffi/blitbuffer")
    local copy
    local ok = pcall(function()
        copy = Blitbuffer.new(w, h, bb:getType())
        if copy then copy:blitFrom(bb, 0, 0, 0, 0, w, h) end
    end)
    if not ok then
        if copy then copy:free() end
        return nil
    end
    return copy
end

--- Auto crops `bb`, measuring at most once per image. `key` names the image in
--- `cache`: the halves of a sheet are different pictures from the sheet, so
--- they are measured apart, in a table of their own, and named apart in the log
--- so a measured half is not read as a measurement of the whole page.
local function autoCrop(bb, key, cache, label)
    if not G_reader_settings:isTrue(AUTOCROP_KEY) then return bb end
    local box = cache[key]
    if box == nil then
        box = measureCrop(bb) or false
        cache[key] = box
        if box then
            log("%s: crop %dx%d -> %d,%d..%d,%d", label,
                bb:getWidth(), bb:getHeight(), box[1], box[2], box[3], box[4])
        else
            log("%s: nothing to trim", label)
        end
    end
    if box then
        local cropped = cropTo(bb, box)
        if cropped then
            bb:free()
            bb = cropped
        end
    end
    return bb
end

--- Caps a decoded buffer at the decode budget (see MAX_DECODE_SCALE). Frees the
--- input whenever it hands back a different buffer, so callers can just take
--- whatever they are given.
local function fitToDecodeBudget(bb, label)
    if MAX_DECODE_SCALE <= 0 then return bb end
    local w, h = bb:getWidth(), bb:getHeight()
    local max_w = Screen:getWidth() * MAX_DECODE_SCALE
    local max_h = Screen:getHeight() * MAX_DECODE_SCALE
    if w <= max_w and h <= max_h then return bb end
    local ratio = math.min(max_w / w, max_h / h)
    local tw, th = math.floor(w * ratio), math.floor(h * ratio)
    -- free_orig_bb=false: keep the original if scaling fails, so we never
    -- hand back a buffer that was already freed. scaleBlitBuffer returns the
    -- input unchanged when the target size already matches, so only free the
    -- original when we actually got a distinct buffer back.
    local scaled = RenderImage:scaleBlitBuffer(bb, tw, th, false)
    if scaled and scaled ~= bb then
        bb:free()
        log("%s: downscaled %dx%d -> %dx%d", label, w, h, tw, th)
        return scaled
    end
    log("%s: downscale failed, using full size %dx%d", label, w, h)
    return bb
end

--- Decodes one page and returns what one display slot shows of it: the whole
--- page, or the half of it the slot asks for when the sheet turns out to hold
--- two pages. Also reports the verdict, so the caller can remember it.
---
--- Both halves are cut while the sheet is still decoded. The one that is not
--- this slot goes to `stash`; nothing about this page turn needs it, but the
--- screen after this one does, and cutting it there would mean decoding the
--- whole sheet all over again -- by a wide margin the most expensive thing this
--- plugin does. A 12.6 Mpx spread costs ~950 ms that way and ~35 ms this way.
local function renderSlot(data, index, half, rotated, crop_cache, half_crop_cache, stash, predecoded_bb, exact_fit, predecoded_gamma, predecoded_sat)
    -- Where a slow page turn actually goes. Everything here but the decode is
    -- this plugin's own work, and on a measured turn that was 551 ms of
    -- 1180 ms -- nearly half, and the reason the work moved off the decoder.
    -- Split into decode / cut / crop / keep so the next round aims at whichever
    -- figure is big rather than at whichever looks big. Each figure is stated on
    -- the measured form: cut and crop are separate only while a half's box is
    -- unknown, and on the fused form the one clip is reported as cut with crop
    -- at zero. The log says which form it was.
    local started = now()
    local want_split = splitOn() and not rotated and half ~= nil
    local bb, failure, detail, decode_ms
    if predecoded_bb then
        bb = predecoded_bb
        decode_ms = 0
        log("page %d: predecode hit (%dx%d)", index, bb:getWidth(), bb:getHeight())
    else
        bb, failure, detail = require("opdsforcomic_image").decode(data, log, want_split, exact_fit)
        if not bb then
            log("page %d: decode failed (%d bytes, %s): %s", index, #data,
                tostring(failure), tostring(detail))
            return nil, false, failure
        end
        decode_ms = elapsedMs(started)
        local gray_started = now()
        bb = require("opdsforcomic_perf").grayscale(bb, log)
        log("page %d: grayscale %d ms", index, elapsedMs(gray_started))
    end
    local gamma_ms, darken_ok = 0, false
    local cut_ms, crop_ms, keep_ms = 0, 0, 0
    local gamma_value = gammaValue()
    local sat_value = saturationValue()
    local bb_kind = bb:getType()
    local BB_mod = require("ffi/blitbuffer")
    local is_rgb = (bb_kind == BB_mod.TYPE_BBRGB24 or bb_kind == BB_mod.TYPE_BBRGB32)
    local eff_sat = is_rgb and sat_value or 1.0
    local need_tone = (math.abs(gamma_value - DARKEN_DEFAULT) >= 1e-3)
        or (math.abs(eff_sat - 1.0) >= 1e-3)
    local already_toned = predecoded_bb ~= nil and predecoded_gamma ~= nil
        and math.abs(predecoded_gamma - gamma_value) < 1e-3
        and (not is_rgb or math.abs((predecoded_sat or 1.0) - eff_sat) < 1e-3)
        and (bb_kind == BB_mod.TYPE_BB8 or is_rgb)

    --- Curves one finished buffer, timing it. A missing or failing backend
    --- leaves the page as it is, never fails it.
    ---
    --- Applied on the way out, never to the sheet on the way in. The crop has to
    --- measure the pixels the scan actually has: autoCrop calls a sample "ink"
    --- below a fixed threshold (240 - 0.6*64 = 201.6), and a sheet curved first
    --- moves its own background under that line -- white sits at 226 at gamma 2,
    --- 213 at 3 and 200 at 4 -- so from 4 upwards every margin sample counts as
    --- content, the box becomes the whole page, the gain check fails and the
    --- crop quietly stops doing anything. Which is precisely the range this
    --- control exists for. Curving afterwards is cheaper too: the halves it runs
    --- on are already cut and capped.
    ---
    --- Every buffer that leaves here carries the curve, the stashed one
    --- included, or the next page turn would show the same sheet both ways.
    local function tone(buffer)
        if not buffer or not need_tone or already_toned then return buffer end
        local gm_started = now()
        local darkened = applyDarken(buffer, gamma_value, eff_sat)
        gamma_ms = gamma_ms + elapsedMs(gm_started)
        if darkened then
            darken_ok = true
            return darkened
        end
        return buffer
    end

    -- Measured on the sheet, before anything is trimmed off it: the ratio is
    -- what the verdict rests on, and a crop would move it. Rotation turns the
    -- whole idea off -- a sideways view is a request to see the spread, not to
    -- be handed half of it.
    local spread = false
    if splitOn() and not rotated and half then
        spread = looksLikeSpread(bb:getWidth(), bb:getHeight())
    end

    if spread then
        local cut_started = now()
        local rtl = rtlReading()
        local sheet_w, sheet_h = bb:getWidth(), bb:getHeight()
        local mine_rect = halfRect(sheet_w, sheet_h, half, rtl)
        if mine_rect then
            local other_half = half == 1 and 2 or 1
            local other_rect = halfRect(sheet_w, sheet_h, other_half, rtl)
            local mine_key, other_key = index * 2 + half, index * 2 + other_half
            local label = string.format("page %d half %d", index, half)
            local other_label = string.format("page %d half %d", index, other_half)
            local mine, other, fused

            -- Two passes over each half, or four over the pair. A crop box is
            -- measured on the half itself, so the first render of a half has to
            -- cut it out before there is anything to measure -- four passes,
            -- exactly as it always was. The answer is then kept in
            -- half_crop_cache, and from that half's second render onwards the
            -- box is known and the sheet can be clipped straight to the trimmed
            -- half. A chapter spends most of its renders on repeats, so the
            -- expensive form is now the rare one.
            if half_crop_cache[mine_key] ~= nil and half_crop_cache[other_key] ~= nil then
                mine = cutHalf(bb, mine_rect, half_crop_cache[mine_key])
                other = other_rect and cutHalf(bb, other_rect, half_crop_cache[other_key]) or nil
                fused = true
                cut_ms = elapsedMs(cut_started)
            else
                mine = cropTo(bb, mine_rect)
                other = other_rect and cropTo(bb, other_rect) or nil
                cut_ms = elapsedMs(cut_started)
                local crop_started = now()
                -- Each half is measured on its own rather than inheriting the
                -- sheet's box: it carries one outer margin and one gutter, and
                -- both are the crop's business. Measured separately from this
                -- half for the same reason, which is also why the two live in
                -- half_crop_cache and not in crop_cache.
                if mine then mine = autoCrop(mine, mine_key, half_crop_cache, label) end
                if other then other = autoCrop(other, other_key, half_crop_cache, other_label) end
                crop_ms = elapsedMs(crop_started)
            end

            if mine then
                local autocrop_on = G_reader_settings:isTrue(AUTOCROP_KEY)
                local function halfMeta(rect, box)
                    if not rect then return nil end
                    if not autocrop_on or box == false then
                        return { sheet_w = sheet_w, sheet_h = sheet_h, x = rect[1], y = rect[2], bg = 255 }
                    end
                    if type(box) == "table" and box.bg ~= nil then
                        return {
                            sheet_w = sheet_w, sheet_h = sheet_h,
                            x = rect[1] + box[1], y = rect[2] + box[2],
                            bg = box.bg,
                        }
                    end
                    return nil
                end
                local mine_meta = halfMeta(mine_rect, half_crop_cache[mine_key])
                local other_meta = halfMeta(other_rect, half_crop_cache[other_key])
                bb:free()
                bb = mine
                -- The cap sits outside the timed windows: it belongs to the
                -- buffer either way, and at MAX_DECODE_SCALE 0 it is a no-op.
                bb = fitToDecodeBudget(bb, label)
                bb = tone(bb)
                if other then
                    other = fitToDecodeBudget(other, other_label)
                    other = tone(other)
                    -- The eviction this may cause is logged by stashHalf itself,
                    -- so a back turn that still decodes can be read from the log.
                    if stash then
                        stash(other_key, other, other_meta)
                    else
                        other:free()
                    end
                end
                -- Keep the half being handed over too. renderSlot is the only
                -- place that ever holds both halves of a sheet, and without this
                -- the half it returns can never be served from the stash -- which
                -- is why a back turn onto the front half of a sheet, and every
                -- settings change that re-renders the screen under the reader,
                -- paid for the whole decode again. The copy is the price of it:
                -- the viewer frees whatever the page table gives it.
                if stash then
                    local keep_started = now()
                    local kept = copyBlitbuffer(bb, true)
                    keep_ms = elapsedMs(keep_started)
                    if kept then stash(mine_key, kept, mine_meta) end
                end
                if darken_ok then
                    if eff_sat ~= 1.0 then
                        log("%s: tone %d ms, gamma %.1f, sat %.1f", label, gamma_ms, gamma_value, eff_sat)
                    else
                        log("%s: darken %d ms, gamma %.1f", label, gamma_ms, gamma_value)
                    end
                end
                log("%s: decode %d ms, cut %d ms, crop %d ms, keep %d ms%s", label,
                    decode_ms, cut_ms, crop_ms, keep_ms, fused and " (fused clip)" or "")
                return bb, true
            elseif other then
                -- The half asked for could not be cut but the other one could.
                -- Nothing to show this turn, and nothing worth keeping it for.
                other:free()
            end
        end
        spread = false
    end

    -- skip_crop while rotated: turning the page sideways is usually about
    -- seeing the whole spread, so trimming it there works against the reader.
    local label = string.format("page %d", index)
    if not rotated then
        local crop_started = now()
        bb = autoCrop(bb, index, crop_cache, label)
        crop_ms = elapsedMs(crop_started)
    end
    bb = fitToDecodeBudget(bb, label)
    bb = tone(bb)
    if darken_ok then
        if eff_sat ~= 1.0 then
            log("%s: tone %d ms, gamma %.1f, sat %.1f", label, gamma_ms, gamma_value, eff_sat)
        else
            log("%s: darken %d ms, gamma %.1f", label, gamma_ms, gamma_value)
        end
    end
    log("%s: decode %d ms, cut %d ms, crop %d ms, keep %d ms%s", label,
        decode_ms, cut_ms, crop_ms, keep_ms,
        rotated and " (rotated, crop skipped)" or "")
    return bb, false
end

-- This function attempts to pull chapter progress from Kavita.

--- The real darkenBuffer: an in-place gamma pass through MuPDF.
---
--- Every step that can fail returns nil and leaves the page un-darkened,
--- with a log line naming what was missing; the failure modes that exist on
--- devices are a missing wrap-mupdf or an fz_context the library refuses.
--- Shown pages are never the thing that breaks.
local pse_ffi = require("ffi")
local pse_blitbuffer = require("ffi/blitbuffer")
local pse_cdef_ok, pse_lib, pse_ctx, pse_gray, pse_rgb

local function pseFindModule(name)
    local rel = name:gsub("%.", "/")
    for pattern in package.path:gmatch("[^;]+") do
        local path = pattern:gsub("%?", function() return rel end)
        local f = io.open(path, "r")
        if f then
            f:close()
            return path
        end
    end
end

local function pseFzVersion()
    local path = pseFindModule("ffi.mupdf")
    local f = path and io.open(path, "r")
    if not f then return nil end
    local src = f:read("*a")
    f:close()
    return src and src:match('FZ_VERSION%s*=%s*"([^"]+)"') or nil
end

local function pseGammaContext()
    if pse_ctx then return pse_ctx end
    if not pse_cdef_ok then
        pcall(require, "ffi/mupdf_h")
        pse_cdef_ok = pcall(pse_ffi.cdef, [[
            fz_context *fz_new_context_imp(const fz_alloc_context *, const fz_locks_context *, size_t, const char *);
            void fz_drop_context(fz_context *);
            fz_colorspace *fz_device_gray(fz_context *);
            fz_colorspace *fz_device_rgb(fz_context *);
            fz_pixmap *mupdf_new_pixmap_with_data(fz_context *, fz_colorspace *, int, int, fz_separations *, int, int, unsigned char *);
            void fz_gamma_pixmap(fz_context *, fz_pixmap *, float);
            void fz_drop_pixmap(fz_context *, fz_pixmap *);
        ]])
        if not pse_cdef_ok then return nil end
    end
    local ok, lib = pcall(pse_ffi.loadlib, "wrap-mupdf")
    if not ok or not lib then
        logger.dbg(string.format("opdsforcomic: tone unavailable: wrap-mupdf (%s)", tostring(lib)))
        return nil
    end
    local version = pseFzVersion()
    local ctx = version and lib.fz_new_context_imp(nil, nil, 32 * 1024 * 1024, version) or nil
    if ctx == nil or ctx == pse_ffi.NULL then
        logger.dbg("opdsforcomic: tone unavailable: no fz_context (version mismatch?)")
        return nil
    end
    pse_lib, pse_ctx = lib, ctx
    pse_gray = lib.fz_device_gray(ctx)
    pse_rgb = lib.fz_device_rgb(ctx)
    return pse_ctx
end

--- The colorspace/alpha pair must match the buffer's own channels or every
--- pixel after the first row lands on the wrong bytes. The gray pair was stood
--- up on device by the probe; the RGB pairs follow the same layout rule
--- (stride walked as given) and are being confirmed on device with this build.
darkenBuffer = function(bb, gamma_value, sat_value)
    if not bb then return nil end
    local g = tonumber(gamma_value) or DARKEN_DEFAULT
    local s = tonumber(sat_value) or 1.0
    local need_g = math.abs(g - DARKEN_DEFAULT) >= 1e-3
    local need_s = math.abs(s - 1.0) >= 1e-3
    if not need_g and not need_s then return nil end
    local t = bb:getType()
    if t == pse_blitbuffer.TYPE_BB8 then
        if not need_g then return nil end
        local ok_p, Perf = pcall(require, "opdsforcomic_perf")
        if ok_p and Perf and Perf.applyGamma8 then
            local ok_g, res = pcall(Perf.applyGamma8, bb, g)
            if ok_g and res then
                logger.dbg(string.format("opdsforcomic: tone applied, type %s, gamma %.1f, %dx%d (lut)",
                    tostring(t), g, bb:getWidth(), bb:getHeight()))
                return res
            end
        end
    elseif t == pse_blitbuffer.TYPE_BBRGB24 or t == pse_blitbuffer.TYPE_BBRGB32 then
        local ok_p, Perf = pcall(require, "opdsforcomic_perf")
        if ok_p and Perf and Perf.applyToneColorRGB then
            local bpp = (t == pse_blitbuffer.TYPE_BBRGB32) and 4 or 3
            local ok_g, res = pcall(Perf.applyToneColorRGB, bb, g, s, bpp)
            if ok_g and res then
                OPDSPSE._last_tone = { ok = true, g = g, s = s, bpp = bpp }
                logger.dbg(string.format("opdsforcomic: tone applied, type %s, gamma %.1f, sat %.1f, %dx%d (lut-rgb)",
                    tostring(t), g, s, bb:getWidth(), bb:getHeight()))
                return res
            else
                OPDSPSE._last_tone = { ok = false, g = g, s = s, bpp = bpp, err = tostring(res) }
                logger.warn(string.format("opdsforcomic: applyToneColorRGB failed (ok=%s, type=%s, %dx%d, stride=%s): %s",
                    tostring(ok_g), tostring(t), bb:getWidth(), bb:getHeight(), tostring(bb.stride), tostring(res)))
            end
        end
    end
    if not need_g then return nil end
    local ctx = pseGammaContext()
    if not ctx then return nil end
    local colorspace, alpha
    if t == pse_blitbuffer.TYPE_BB8 then
        colorspace, alpha = pse_gray, 0
    elseif t == pse_blitbuffer.TYPE_BB8A then
        colorspace, alpha = pse_gray, 1
    elseif t == pse_blitbuffer.TYPE_BBRGB24 then
        colorspace, alpha = pse_rgb, 0
    elseif t == pse_blitbuffer.TYPE_BBRGB32 then
        colorspace, alpha = pse_rgb, 1
    else
        logger.dbg(string.format("opdsforcomic: tone skipped, unhandled buffer type %s",
            tostring(t)))
        return nil
    end
    local pix = pse_lib.mupdf_new_pixmap_with_data(ctx, colorspace,
        bb:getWidth(), bb:getHeight(), nil, alpha, bb.stride,
        pse_ffi.cast("unsigned char*", bb.data))
    if pix == nil then
        logger.dbg("opdsforcomic: tone skipped: no pixmap (memory?)")
        return nil
    end
    local ok = pcall(function()
        pse_lib.fz_gamma_pixmap(ctx, pix, gamma_value)
    end)
    pcall(function()
        pse_lib.fz_drop_pixmap(ctx, pix)
    end)
    if not ok then
        logger.dbg("opdsforcomic: tone skipped: fz_gamma_pixmap failed")
        return nil
    end
    logger.dbg(string.format("opdsforcomic: tone applied, type %s, gamma %.1f, %dx%d",
        tostring(t), gamma_value,
        bb:getWidth(), bb:getHeight()))
    return bb
end

--- Page turns that come from outside the viewer.
---
--- Nothing is more central to a reader than "turn the page", and for the
--- wrong reasons it is the first thing to break here. KOReader drives remote
--- controls and a reader's physical keys with the same GotoViewRel event
--- (readerpaging.lua:111 maps page-forward to onGotoViewRel(1)), delivered
--- through UIManager:sendEvent to the topmost widget. The ImageViewer this
--- plugin shows has no onGotoViewRel, so a remote /koreader/event/GotoViewRel/1
--- fell through to nothing and never turned the page.
---
--- The event's unit is "one view", which here is one display slot: what
--- switchToImageNum counts. Under the split that is a half, under dual-page a
--- spread -- the same thing a touch tap flips to, so the arithmetic is just
--- cur + diff, clamped to the list.
---
--- `on_boundary` is optional and is called with the direction of a turn that
--- could not move -- forward off the last slot, back off the first. That turn is
--- the only place in KOReader where "this chapter is finished" can be observed
--- at all: ImageViewer clamps and returns without saying anything
--- (imageviewer.lua:495), and its two handlers are what the touch taps and the
--- physical keys arrive on, so intercepting here is what covers all three ways
--- of asking for a turn. Without it the behaviour is exactly what it was -- a
--- no-op at the ends of the list.
local function bindExternalPageTurns(viewer, on_boundary)
    viewer.onGotoViewRel = function(self, diff)
        local cur = self._images_list_cur or 1
        local nb = self._images_list_nb or 1
        local target = math.max(1, math.min(nb, cur + (diff or 0)))
        -- switchToImageNum's first line is a no-op guard against the *same*
        -- number, so a target that actually moved needs no help; a target that
        -- did not move is exactly the case the guard exists for.
        if target ~= cur then
            self:switchToImageNum(target)
        elseif on_boundary and (diff or 0) ~= 0 and on_boundary((diff or 0) > 0) then
            -- Consumed only when the offer was actually made. A direction of
            -- zero is not a turn and is left alone, and an unhandled boundary
            -- still returns nothing, so this event walks the stack exactly as
            -- far as it did before.
            return true
        end
    end
    -- The absolute form, used by some remote controls. Also in slots, for the
    -- same reason as above.
    viewer.onGotoView = function(self, view)
        local nb = self._images_list_nb or 1
        local target = math.max(1, math.min(nb, view or 1))
        self:switchToImageNum(target)
    end

    -- Touch taps and physical keys, wrapped for the same reason as the relative
    -- event above: these two are where a tap on the left or right third of the
    -- screen lands (imageviewer.lua:534-536) and where the page-turn keys land
    -- through the key_events bound below, and each of them is also the place
    -- where a turn off the end of the list is swallowed without a word. Only
    -- that case is intercepted; every other turn is handed to the original
    -- method untouched, so ordinary paging is not on this path at all.
    --
    -- Captured rather than reached for through the metatable at call time: the
    -- assignment below shadows the class method on this instance, and an
    -- instance that later grew a second override should compose with this one
    -- instead of replacing what it found.
    if on_boundary then
        local orig_on_show_next = viewer.onShowNextImage
        local orig_on_show_prev = viewer.onShowPrevImage
        viewer.onShowNextImage = function(this, ...)
            if (this._images_list_cur or 1) >= (this._images_list_nb or 1) and on_boundary(true) then
                return true
            end
            return orig_on_show_next(this, ...)
        end
        viewer.onShowPrevImage = function(this, ...)
            if (this._images_list_cur or 1) <= 1 and on_boundary(false) then
                return true
            end
            return orig_on_show_prev(this, ...)
        end
    end

    -- Physical keys. ImageViewer binds PgFwd/PgBack itself, but only when
    -- Device:hasKeys() and only when self.image is a table, and a device's key
    -- map can name the groups differently -- on this device the two turn out
    -- to be RPgBack/RPgFwd (kobo device.lua:833). Binding here makes the
    -- mapping unconditional and explicit; the events land on
    -- onShowNextImage/onShowPrevImage, which by now is either the wrapper bound
    -- above or ImageViewer's own -- either way the handlers need no code of
    -- ours, and either way a key turns the page exactly as a tap does.
    -- Merged, never replacing: Close must survive, and a binding the widget
    -- already made is not worth the churn of remaking.
    local groups = require("device").input.group
    viewer.key_events = viewer.key_events or {}
    if not viewer.key_events.ShowNextImage then
        viewer.key_events.ShowNextImage = { { groups.PgFwd } }
    end
    if not viewer.key_events.ShowPrevImage then
        viewer.key_events.ShowPrevImage = { { groups.PgBack } }
    end
end

-- Both decoded caches share a byte budget; full-size RGB scans can be much
-- larger than the usual pages. The viewer always owns a separate copy.
function OPDSPSE:trimStash(halves, pages, on_evict)
    local max_total = STASH_TOTAL_MAX_BYTES
    local ok_p, Perf = pcall(require, "opdsforcomic_perf")
    if ok_p and Perf and Perf.budgets then
        max_total = Perf.budgets().stash_total_max or max_total
    end
    local total = 0
    for _, list in ipairs({ halves, pages }) do
        for _, entry in ipairs(list) do
            total = total + entry.bb.stride * entry.bb.h
        end
    end
    while total > max_total do
        local half, page = halves[#halves], pages[#pages]
        local list = halves
        if not half or (page and page.used < half.used) then list = pages end
        local entry = table.remove(list)
        if not entry then break end
        total = total - entry.bb.stride * entry.bb.h
        if on_evict then on_evict(entry.bb) end
        entry.bb:free()
    end
end

function OPDSPSE:getLastPage(remote_url, username, password)
    local last_page = 0

    -- create URL's and reference vars
    local chapter = string.match(remote_url, "chapterId=(%w+)")
    local api_key = string.match(remote_url, "opds/(.+)/image")
    local progress_url = string.match(remote_url, "(.+)/api").."/api/Reader/get-progress?chapterId="..chapter
    local auth_url = string.match(remote_url, "(.+)/api").."/api/Plugin/authenticate?apiKey="..api_key.."&pluginName=KOReader-OPDS"

    -- Do an HTTP POST to get the Bearer Token for authentication of the /api/Reader/get-progress endpoint
    local auth_parsed = url.parse(auth_url)
    local auth_data = {}
    local auth_code, auth_headers, auth_status
    if auth_parsed.scheme == "http" or auth_parsed.scheme == "https" then
        socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        auth_code, auth_headers, auth_status = socket.skip(1, http.request {
            method = "POST",
            url         = auth_url,
            headers     = {
                ["Accept-Encoding"] = "identity",
                ["Authentication"] = api_key,
            },
            -- Same reason as every other request in this file: only the custom
            -- sink honours the total timeout (see socketutil.lua:39-51).
            sink        = socketutil.table_sink(auth_data),
            user        = username,
            password    = password,
        })
        socketutil:reset_timeout()
    else
        UIManager:show(InfoMessage:new {
            text = T(_("Invalid protocol:\n%1"), auth_parsed.scheme),
        })
    end

    if auth_code == 200 then
        -- if http request for bearer token was successful, pull bearer token from response and
        -- attempt to pull progress for chapterId in remote_url
        local auth_body = table.concat(auth_data)
        local bearer_token = auth_body:match("\"token\":\"(.+)\",\"refresh")

        if bearer_token then
            -- Do HTTP GET request for chapter progress
            local progress_parsed = url.parse(progress_url)
            local progress_data = {}
            local progress_code, progress_headers, progress_status
            if progress_parsed.scheme == "http" or progress_parsed.scheme == "https" then
                socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
                progress_code, progress_headers, progress_status = socket.skip(1, http.request {
                    url         = progress_url,
                    headers     = {
                        ["Accept-Encoding"] = "identity",
                        ["Authorization"] = "Bearer "..bearer_token,
                    },
                    sink        = socketutil.table_sink(progress_data),
                    user        = username,
                    password    = password,
                })
                socketutil:reset_timeout()
            else
                UIManager:show(InfoMessage:new {
                    text = T(_("Invalid protocol:\n%1"), progress_parsed.scheme),
                })
            end

            if progress_code == 200 then
                -- if HTTP GET was successful, pull page number from response.
                -- tonumber, and a digits-only capture: the old .+ could run well
                -- past the field, and a 200 whose body does not carry it at all
                -- left last_page at nil -- which the caller then adds 1 to, an
                -- arithmetic error that would take the whole chapter down over a
                -- progress lookup that is only a convenience.
                local body = table.concat(progress_data)
                local captured = body:match("\"pageNum\":(%-?%d+),\"seriesId")
                last_page = tonumber(captured) or 0
            else
                logger.dbg("OPDSPSE:getLastPage: Progress Request failed:", progress_status or progress_code)
                logger.dbg("OPDSPSE:getLastPage: Progress Response headers:", progress_headers)
            end
        end
    else
        logger.dbg("OPDSPSE:getLastPage: Authentication Request failed:", auth_status or auth_code)
        logger.dbg("OPDSPSE:getLastPage: Authentication Response headers:", auth_headers)
    end

    -- returns page number. If the HTTP Requests were unsuccessful, defaults to 0.
    return last_page;
end

--- `chapter_nav` is the chapter's neighbours in the list it was opened from, as
--- built by OPDSBrowser:suwayomiChapterNav, or nil for every caller that has no
--- chapter list to speak of -- a single cover, a plain download. Nil is the
--- whole switch: with it the reader behaves exactly as it did before, including
--- doing nothing at all at the ends of the list.
function OPDSPSE:attachUnderlineIndicator(btn)
    if not btn or btn._opds_underline_bound then return end
    btn._opds_underline_bound = true
    local Blitbuffer = require("ffi/blitbuffer")
    local paintTo = btn.paintTo
    function btn:paintTo(bb, x, y)
        paintTo(self, bb, x, y)
        if self._opds_active and self.enabled ~= false and self.dimen and self.dimen.w and self.dimen.h then
            local bar_h = math.max(3, Screen:scaleBySize(3))
            local content_w = self.label_widget and self.label_widget.getSize and self.label_widget:getSize().w or math.floor(self.dimen.w * 0.45)
            local bar_w = math.min(self.dimen.w - Screen:scaleBySize(12), math.max(Screen:scaleBySize(18), content_w))
            local bx = x + math.floor((self.dimen.w - bar_w) / 2)
            local by = y + self.dimen.h - bar_h - Screen:scaleBySize(1)
            bb:paintRect(bx, by, bar_w, bar_h, Blitbuffer.COLOR_BLACK)
        end
    end
end

function OPDSPSE:attachPanelZoom(viewer)
    require("opdsforcomic_panel").attach(viewer, log, now)
end

function OPDSPSE:createPredecoder()
    local b = require("opdsforcomic_perf").budgets()
    return require("opdsforcomic_predecode"):new{
        now = now,
        timeout = 25,
        max_bytes = b.predecode_max_bytes,
        ready_max_bytes = b.predecode_ready_max,
    }
end

function OPDSPSE:streamPages(remote_url, count, continue, username, password, last_page_read, chapter_nav)
    local on_close = self._next_on_close
    self._next_on_close = nil
    local Perf = require("opdsforcomic_perf")
    local prefetch_state = { direction = 1, inflight = {}, known_sizes = {} }
    local predecoder = self:createPredecoder()
    local predecode_deferrals = 0
    -- Counts turns so the first one of a chapter can arm the look-ahead with no
    -- settle delay. A function-level local on purpose: streamPages sits at the
    -- 60-upvalue ceiling and a new module-level name would not compile.
    local turns_seen = 0
    local worker = require("opdsforcomic_worker"):new{
        now = now, timeout = PREFETCH_TOTAL_TIMEOUT + 5, max_bytes = MEM_CACHE_MAX_BYTES,
    }
    -- A second lane for the look-ahead. One request in flight cannot keep three
    -- pages fed: measured on device, a prefetch spent 322 ms fetching and
    -- another 240 ms handing the bytes back over the pipe, so at a turn every
    -- 2.5 s the window stayed a page short and 17 of 23 turns fell back to a
    -- 1000-1500 ms synchronous download. Two lanes overlap fetch with handoff;
    -- a third would only queue on the same link.
    local prefetch_lane_b = require("opdsforcomic_worker"):new{
        now = now, timeout = PREFETCH_TOTAL_TIMEOUT + 5, max_bytes = MEM_CACHE_MAX_BYTES,
    }
    --- The lane a new prefetch may use, or nil when both are busy.
    local function idleLane()
        if not worker.job then return worker end
        if not prefetch_lane_b.job then return prefetch_lane_b end
        return nil
    end
    --- Both lanes, for the callers that mean "stop all speculative work".
    local function cancelLanes()
        worker:cancel()
        prefetch_lane_b:cancel()
        -- A cancelled job never calls its callback, so its in-flight mark has
        -- to be dropped here or that page would be skipped as "already on its
        -- way" for the rest of the chapter.
        for index in pairs(prefetch_state.inflight) do
            prefetch_state.inflight[index] = nil
        end
    end
    OPDSPSE.progress_queue = OPDSPSE.progress_queue or require("opdsforcomic_worker").Queue:new{
        now = now, timeout = PROGRESS_TOTAL_TIMEOUT + 2, max_bytes = 64, max_pending = 12,
    }
    worker.progress_queue = OPDSPSE.progress_queue
    -- Invalidate old/deferred reports before this reader can send newer progress.
    worker.progress_session = worker.progress_queue:begin(
        remote_url .. "\0" .. (username or "") .. "\0" .. (password or ""))
    -- attempt to pull chapter progress from Kavita if user pressed
    -- "Page Stream" button.
    -- We have to pull the progress here, otherwise the creation of the page_table
    -- will overwrite the book progress before we pull it, making it always 0.
    local ok, last_page = pcall(function() return self:getLastPage(remote_url, username, password) end)
    if not ok then
        log("no progress available (not a Kavita server?), starting at page 1")
        last_page = 0
    end

    -- Build tag. Temporary, and the only reason it exists: this plugin logs no
    -- version of its own, so a device test cannot be told apart from testing
    -- the previous build unless the log says which one ran. Remove together
    -- with the "not a JPEG" diagnostic in renderSlot.
    --
    -- The token after the label is the whole point, so it changes whenever the
    -- build does. 2026-09-16c shipped as 0.1.2 and is what the 2026-09-25 audit
    -- was taken against; 2026-09-25 is the timeout/breaker/stash round;
    -- 2026-10-08 is the low-memory and module-split round; 2026-10-20 is the
    -- dual-page auto-rotation round; 2026-10-22 is the decoded-cache and
    -- prefetch-chain round; 2026-11-05 is the scale/budget/two-lane round. The prefetch
    -- breaker's own line ("N failures in 60 s") is the other place a
    -- log says which of the two it came from. The label stays "perf-fixes" so
    -- the tooling that slices on it keeps working.
    log("opening stream: %d pages [perf-fixes 0.1.11]", count)

    -- Raw image bytes, keyed by 0-based page index (ImageViewer page numbers
    -- are 1-based, so index == key - 1, as elsewhere in this file).
    -- Declared here, assigned after ImageViewer:new below, because the cache
    -- helpers need to know the current page and are defined before it. Without
    -- this forward declaration they would read a *global* named viewer, which
    -- is always nil — Lua locals only come into scope at their declaration.
    local viewer
    local initial_slot = 1
    local resume_source = 1
    local stash_clock = 0
    local displayed_source
    local pending_slot
    local last_load_failed = false

    local cache = {}
    local cache_bytes = 0
    -- page index -> crop box, or false once measured with nothing to trim
    local crop_cache = {}
    -- The same, for the halves of a split sheet, keyed by index * 2 + half.
    -- Kept apart from crop_cache on purpose: a half is a different picture from
    -- the sheet it came out of, and one key space shared between them would let
    -- a box measured on a whole page be applied to a half of one.
    local half_crop_cache = {}
    -- The other halves of the spreads being read, already cut, trimmed and
    -- capped: the screens a page turn away. Least recently used first, never
    -- more than STASH_DEPTH of them. A hit is served a private copy -- see
    -- takeStashedHalf.
    --
    -- The reading direction the half was cut in travels with it, per entry
    -- rather than per stash: the cut depends on it, so the same key stands for
    -- the opposite half once the setting is flipped, and a cut buffer cannot be
    -- re-cut, only re-decoded. Keeping it beside the buffer is what lets an
    -- entry survive a direction that changed and changed back.
    local stash_entries = {}
    -- The same idea for whole pages -- the path taken whenever the split is
    -- off, and by every page of a split chapter that is not a spread. Kept in
    -- its own list rather than folded into stash_entries because the two key
    -- spaces would collide, not because the two behave differently: a half is
    -- keyed index * 2 + half, which covers every positive integer, so there is
    -- no number left over for a whole page to be keyed by. Sharing the list
    -- would need an offset, and an offset is one more thing to get wrong; a
    -- second table costs nothing and reads as what it is.
    --
    -- This is where the repeat renders go. Re-rendering a page that has already
    -- been rendered costs a full decode every time -- the memory cache holds the
    -- compressed bytes, not the decoded picture -- and on this path there was
    -- nothing to catch it: the 2026-09-25 log has 104 repeat renders costing
    -- 17.9 s, and 96 of them had nothing between the two renders but ordinary
    -- page turns. At a depth of STASH_DEPTH the entries that survive are worth
    -- about 10.7 s of that; the rest are revisits far enough apart that no
    -- sensible depth would have held them.
    --
    -- Each entry carries the rotation and the split it was rendered under, for
    -- the same reason the halves carry the direction they were cut in: cropping
    -- is skipped while the view is rotated and the split decides whether the
    -- screen is the page or half of it, so the same index stands for a different
    -- picture under different settings, and a finished buffer cannot be re-made
    -- in place, only re-decoded.
    local page_stash = {}
    -- Source page -> how many display slots it holds, 1 or 2. Filled in as
    -- pages are decoded, because looking at one is the only way to know, and
    -- measuring the whole chapter up front would mean downloading it before
    -- showing any of it.
    local slots = {}
    local closed = false
    local retried = {}
    -- How many times the prefetch chain has deferred because a dialog was on
    -- top of the viewer. Bounded, so a widget that never goes away cannot park
    -- the chain forever — the next page turn re-arms it anyway.
    local prefetch_deferrals = 0
    -- When the chain is already due to run, or nil. A page turn re-arms the
    -- chain, and the old code unscheduled whatever was pending and pushed it
    -- back by PREFETCH_DELAY every time -- so a reader flipping faster than
    -- 350 ms never let a single fetch start. Measured on device: 23 turns in
    -- one chapter, 17 of them back on the network at 640-1400 ms a page.
    local prefetch_due = nil
    local last_failure_notice = 0
    -- When the recent prefetch failures happened, oldest first, and the time the
    -- chain may run again. The chain already stops on the first failure, but
    -- every page turn re-arms it, so a reader flipping through a chapter on a
    -- dead link launches a fresh synchronous fetch on every turn -- each one
    -- owning the UI thread for as long as the block timeout allows (19 s and
    -- 31.5 s were both measured in one session). A short circuit break turns
    -- those into one: once PREFETCH_FAIL_MAX of them have landed inside one
    -- PREFETCH_FAIL_WINDOW the chain stays down until the cooldown has passed,
    -- and a page turn goes back to being a page turn.
    --
    -- Timestamps rather than a counter, and that is the whole point of the
    -- change: the counter was reset by any success, so the failure this break
    -- is for -- an intermittently bad link, fail-fail-succeed-fail-fail --
    -- never reached the threshold, and the break never once fired on it.
    local prefetch_fail_times = {}
    local prefetch_gate_until = 0
    -- Whether the updateProgress rewrite in fetchPageData has been reported.
    -- Once per chapter, not once per fetch: the rewrite is a property of the
    -- catalog's template, so repeating it every prefetch would be noise.
    -- Where the chapter opened, and whether the close-time report has been
    -- sent. Both belong to the chapter, not to a page: the report tells the
    -- catalog where the reader stopped, and it is only worth sending if that is
    -- further along than where they started (see reportProgress).
    local initial_source = nil
    local reported_progress = false

    -- Two tunables that have to be locals of this function rather than
    -- module-level ones, for the reason spelled out at atChapterEdge further
    -- down: every module-level name this function mentions is one of *its*
    -- upvalues, and it already sits at exactly 60, the LuaJIT ceiling. A new
    -- module-level name referenced from in here would make it 61, and the
    -- plugin loader would drop the whole plugin from every menu behind a single
    -- WARN. Function-locals cost registers instead, which this function has.
    --- The timeout fetchPageData gives a page the reader is actually waiting on,
    --- in seconds. Deliberately not socketutil.FILE_BLOCK_TIMEOUT, which is 15:
    --- the 2026-09-25 log puts the slowest *successful* page fetch at 1.87 s
    --- (p95 1.62 s, p50 572 ms), so the last thirteen seconds of that limit only
    --- ever bought a longer freeze — six turns in a row paid it in full at
    --- 15 s each while the server was merely slow. Eight keeps 4x headroom over
    --- the slowest success ever measured, and a turn that trips it is retried by
    --- the reader tapping again, which is a far cheaper failure than a screen
    --- that will not respond.
    local FETCH_BLOCK_TIMEOUT = 8
    --- Hard foreground HTTP payload cap (32 MiB) so a giant uncompressed color
    --- PNG cannot OOM-freeze a 512 MB reader during Lua table.concat.
    local FETCH_MAX_BYTES = 32 * 1024 * 1024
    --- The span, in seconds, over which prefetch failures are counted before the
    --- chain is gated. Long enough to cover one bad patch of Wi-Fi, short enough
    --- that a gate raised on it is not still in force long after the link came
    --- back — PREFETCH_COOLDOWN is what decides length, this decides only what
    --- counts as "the same bad patch".
    local PREFETCH_FAIL_WINDOW = 60

    --- Lets the whole stash go. Called where every entry stops being valid at
    --- once -- a change of auto-crop or of tone rebuilds every half and every
    --- whole page differently -- and on the way out, so it does not outlive the
    --- chapter. A change of reading direction is handled per entry instead, in
    --- takeStashedHalf: it invalidates the cut, not the buffers. So is a change
    --- of rotation for whole pages, in takeStashedPage.
    ---
    --- `keep` newest entries per list survive, which the pre-emptive release
    --- below uses to hold on to the page it just rendered. Not rebinding the
    --- lists to fresh tables, so the keeps can stay where they are.
    -- Multi-slot LRU of fit-to-screen pre-scaled BlitBuffers (6 slots; <= 16 MiB
    -- on monochrome 512 MB readers, <= 48 MiB / 10 MiB per entry on 1 GB color
    -- readers like Kobo Libra Colour so 6.4-8.5 MB RGB24/32 pages stay cached).
    local PRESCALED_MAX_SLOTS = 6
    local PRESCALED_MAX_BYTES = 16 * 1024 * 1024
    local PRESCALED_ENTRY_MAX = 4 * 1024 * 1024
    do
        local b = Perf.budgets()
        PRESCALED_MAX_SLOTS = b.prescaled_max_slots or PRESCALED_MAX_SLOTS
        PRESCALED_MAX_BYTES = b.prescaled_max_bytes or PRESCALED_MAX_BYTES
        PRESCALED_ENTRY_MAX = b.prescaled_entry_max or PRESCALED_ENTRY_MAX
    end
    local prescaled_cache = {}
    local prescaled_bytes = 0
    local function cancelPendingPrescale(bb_filter)
        local p = prescaled_cache.pending
        if p and (not bb_filter or p.src_bb == bb_filter) then
            if p.scaler then p.scaler:free() end
            prescaled_cache.pending = nil
        end
    end
    local function dropPrescaled()
        cancelPendingPrescale()
        for i = #prescaled_cache, 1, -1 do
            if prescaled_cache[i].bb then prescaled_cache[i].bb:free() end
            prescaled_cache[i] = nil
        end
        prescaled_bytes = 0
    end

    local function storePrescaled(entry)
        if not entry or not entry.bb then return end
        local bytes = entry.bb.stride * entry.bb.h
        if bytes <= 0 or bytes > PRESCALED_ENTRY_MAX then
            entry.bb:free()
            return
        end
        for i = #prescaled_cache, 1, -1 do
            local e = prescaled_cache[i]
            if e.slot == entry.slot and e.tw == entry.tw and e.th == entry.th
                and e.angle == entry.angle and e.rotated == entry.rotated
                and e.split == entry.split and e.rtl == entry.rtl then
                prescaled_bytes = prescaled_bytes - e.bytes
                e.bb:free()
                table.remove(prescaled_cache, i)
            end
        end
        entry.bytes = bytes
        table.insert(prescaled_cache, 1, entry)
        prescaled_bytes = prescaled_bytes + bytes
        while #prescaled_cache > PRESCALED_MAX_SLOTS or prescaled_bytes > PRESCALED_MAX_BYTES do
            local old = table.remove(prescaled_cache)
            if not old then break end
            prescaled_bytes = prescaled_bytes - old.bytes
            old.bb:free()
        end
    end

    local function hasPrescaled(slot, src, w, h, tw, th, angle, rtl, rotated, split)
        for _, e in ipairs(prescaled_cache) do
            if e.slot == slot and e.src == src and e.src_w == w and e.src_h == h
                and e.tw == tw and e.th == th and e.angle == angle
                and e.rtl == rtl and e.rotated == rotated and e.split == split then
                return true
            end
        end
        return false
    end

    local function dropStash(keep)
        dropPrescaled()
        keep = keep or 0
        for i = #stash_entries, keep + 1, -1 do
            stash_entries[i].bb:free()
            stash_entries[i] = nil
        end
        for i = #page_stash, keep + 1, -1 do
            page_stash[i].bb:free()
            page_stash[i] = nil
        end
    end

    --- Keeps one half of a spread for the page turns around this one. The buffer
    --- is owned here from now on: the caller hands it over and must not free it
    --- or touch it again.
    local function stashHalf(key, bb, meta)
        if not Perf.canStash(bb) then bb:free(); return end
        -- A key can arrive twice only if a slot is rendered, turned away from
        -- and rendered again inside one step. Then the buffer already held is
        -- the same half, and the incoming one is the fresher: drop the old,
        -- rather than carrying the same picture twice and evicting a different
        -- half for the privilege.
        for i = #stash_entries, 1, -1 do
            local entry = stash_entries[i]
            if entry.key == key then
                cancelPendingPrescale(entry.bb)
                entry.bb:free()
                table.remove(stash_entries, i)
            end
        end
        -- The direction the cut was made in is part of what is being kept.
        -- halfRect puts side 1 on the right in a right-to-left book, so the same
        -- key stands for the opposite half once the reader flips the setting --
        -- and a cut buffer cannot be re-cut, only re-decoded.
        stash_clock = stash_clock + 1
        table.insert(stash_entries, 1, { key = key, bb = bb, rtl = rtlReading(), used = stash_clock, meta = meta })
        while #stash_entries > STASH_DEPTH do
            local evicted = table.remove(stash_entries)
            log("stash: evict key %d, %d kept", evicted.key, #stash_entries)
            cancelPendingPrescale(evicted.bb)
            evicted.bb:free()
        end
        self:trimStash(stash_entries, page_stash, cancelPendingPrescale)
    end

    --- A private copy of the stashed half, or nil. The copy is not decoration:
    --- the viewer frees whatever the page table hands it (the page table is
    --- marked image_disposable), so lending a stashed buffer out would free it
    --- out from under the turn after this one -- and coming back would pay for
    --- the whole decode again.
    local function takeStashedHalf(key)
        for i = 1, #stash_entries do
            local entry = stash_entries[i]
            if entry.key == key then
                -- Cut for the other reading direction, so it holds the wrong
                -- half of the sheet: worth one re-decode to avoid handing the
                -- reader that. Dropped rather than kept, so the next turn
                -- re-cuts and re-stashes it the right way round instead of
                -- finding this one again.
                if entry.rtl ~= rtlReading() then
                    cancelPendingPrescale(entry.bb)
                    entry.bb:free()
                    table.remove(stash_entries, i)
                    return nil
                end
                -- Asked for, so keep it: move it to the front, where the entry
                -- the reader is actually bouncing between outlives the one a
                -- single turn past put here. Only the ordering changes -- the
                -- entry stays in the stash, and the caller gets a copy.
                table.remove(stash_entries, i)
                stash_clock = stash_clock + 1
                entry.used = stash_clock
                table.insert(stash_entries, 1, entry)
                return copyBlitbuffer(entry.bb)
            end
        end
        return nil
    end

    --- Whether the view is sideways right now. The viewer is still nil while
    --- ImageViewer's constructor loads page one; treat that as upright.
    local function isRotated()
        return viewer and viewer.rotated or false
    end

    --- Keeps a whole page for the page turns around this one, keyed by the
    --- 0-based source index like cache and crop_cache — the caller is working in
    --- 1-based viewer pages, so it has to subtract the one. Same contract as
    --- stashHalf otherwise: the buffer is owned here from now on, and the caller
    --- must not free it or touch it again.
    local function stashPage(index, bb)
        if not Perf.canStash(bb) then bb:free(); return end
        for i = #page_stash, 1, -1 do
            local entry = page_stash[i]
            if entry.index == index then
                -- The same page arriving twice in one step: keep the fresher
                -- buffer rather than carrying the picture twice and evicting a
                -- different page for the privilege.
                cancelPendingPrescale(entry.bb)
                entry.bb:free()
                table.remove(page_stash, i)
            end
        end
        stash_clock = stash_clock + 1
        table.insert(page_stash, 1, {
            index = index, bb = bb,
            used = stash_clock,
            -- The two settings that decide what "this page" is a picture of, and
            -- they have to travel with the buffer because neither can be undone
            -- in place: cropping is skipped while the view is rotated, and the
            -- split decides whether the screen is the whole page or half of it.
            -- Without the split here, a page stashed as a whole with the split
            -- off would be handed back as one with the split on -- and it might
            -- well be a spread that should have been cut, which is a wrong
            -- picture, not a slow one.
            rotated = isRotated(), split = splitOn(),
        })
        while #page_stash > STASH_DEPTH do
            local evicted = table.remove(page_stash)
            log("stash: evict whole page %d, %d kept", evicted.index, #page_stash)
            cancelPendingPrescale(evicted.bb)
            evicted.bb:free()
        end
        self:trimStash(stash_entries, page_stash, cancelPendingPrescale)
    end

    --- A private copy of the stashed whole page, or nil. Spelled out rather than
    --- sharing takeStashedHalf's body: the two keys mean different things, and
    --- only this one has a rotation to compare instead of a reading direction.
    --- The copy matters for the same reason it does there.
    local function takeStashedPage(index)
        for i = 1, #page_stash do
            local entry = page_stash[i]
            if entry.index == index then
                -- Rendered under other settings, so it is not the picture being
                -- asked for: worth one re-decode to avoid showing it. Dropped
                -- rather than kept, so the next turn renders and re-stashes it
                -- the right way instead of finding this one again — exactly what
                -- the halves do for the reading direction. Rotation and the
                -- split are both checked because both change the pixels, and
                -- neither wipes the stash the way a change of crop or tone does.
                if entry.rotated ~= isRotated() or entry.split ~= splitOn() then
                    cancelPendingPrescale(entry.bb)
                    entry.bb:free()
                    table.remove(page_stash, i)
                    return nil
                end
                -- Asked for, so keep it, and move it to the front: the page the
                -- reader is bouncing between should outlive the one a single
                -- turn past put here. Only the ordering changes; the caller gets
                -- a copy.
                table.remove(page_stash, i)
                stash_clock = stash_clock + 1
                entry.used = stash_clock
                table.insert(page_stash, 1, entry)
                return copyBlitbuffer(entry.bb)
            end
        end
        return nil
    end

    -- Stashed halves carry the active gamma (dropStash clears them on any tone
    -- change) and can reconstruct the rotated spread without a cold 3.5 s decode.
    -- When autocrop trimmed clean white/black margins, half metadata restores the
    -- halves at their exact original coordinates on a matching spread canvas.
    local function takeStashedSheet(index)
        if MAX_DECODE_SCALE ~= 0 then return nil end
        local first, second = index * 2 + 1, index * 2 + 2
        local halves = {}
        for _, entry in ipairs(stash_entries) do
            if (entry.key == first or entry.key == second) and entry.rtl == rtlReading() then
                halves[entry.key] = entry
            end
        end
        local left_e, right_e = halves[first], halves[second]
        if not left_e or not right_e then return nil end
        if rtlReading() then left_e, right_e = right_e, left_e end
        local cropped = G_reader_settings:isTrue(AUTOCROP_KEY)
            and (half_crop_cache[first] ~= false or half_crop_cache[second] ~= false)
        local bb
        if cropped then
            if left_e.meta and right_e.meta then
                bb = Perf.joinHalves(left_e.bb, right_e.bb, left_e.meta, right_e.meta)
            end
        else
            bb = Perf.joinHalves(left_e.bb, right_e.bb)
        end
        if bb then log("page %d: whole sheet reused from %s halves", index, cropped and "cropped" or "intact") end
        return bb
    end

    --- Whether a sheet is being cut in two at this moment. Rotation switches
    --- the split off rather than re-pairing anything: a sideways view is a
    --- request to see the whole spread, which is also what the reader gets
    --- when they turn it back (see toggleRotation).
    local function splitActive()
        return splitOn() and not isRotated()
    end

    --- Display slots a source page occupies. A page nobody has decoded yet is
    --- taken to hold two: the setting is an assertion the reader makes about
    --- the whole chapter ("this release stores spreads"), and the first page
    --- that proves otherwise is what corrects it.
    local function slotsOfSource(page)
        if not splitActive() then return 1 end
        local n = slots[page]
        if n then return n end
        return 2
    end

    --- Display slots in the chapter, which is what the viewer counts.
    local function slotCount()
        if not splitActive() then
            -- Dual page, or plain single page: the existing pairing already
            -- answers this, and dualPageOn() is false whenever the split is on.
            return spreadCountOf(count)
        end
        local n = 0
        for i = 1, count do n = n + slotsOfSource(i) end
        return n
    end

    --- The source page a display slot shows, and which half of it that slot
    --- asks for (nil for a whole page). The walk is linear in the number of
    --- pages and the count is in the low hundreds, so there is nothing worth
    --- caching here.
    local function sourceOfSlot(slot)
        if not splitActive() then return spreadPages(slot, count)[1], nil end
        local n = 0
        for i = 1, count do
            local k = slotsOfSource(i)
            if slot <= n + k then
                return i, k == 2 and (slot - n) or nil
            end
            n = n + k
        end
        return nil, nil
    end

    --- The first display slot of a source page. Learning what this page holds
    --- never moves its first slot: only the pages before it are counted.
    --- A second slot that disappears must still be re-anchored to this one.
    local function firstSlotOfSource(page)
        if not splitActive() then return spreadOfPage(page) end
        local n = 1
        for i = 1, page - 1 do n = n + slotsOfSource(i) end
        return n
    end

    --- Records what a decoded sheet holds, including one first reached while
    --- turning backwards. The render path re-anchors a disappearing second
    --- slot before ImageViewer updates the page counter.
    local function learnSlots(page, n)
        if slots[page] == n then return end
        local old = slots[page] or 2
        slots[page] = n
        local delta = n - old
        if delta ~= 0 then
            -- Preserve every cached prescaled page BEFORE `page` (their slot
            -- numbers did not move!), drop only `page` itself, and shift any
            -- cached slots strictly AFTER `page` by `delta`.
            for i = #prescaled_cache, 1, -1 do
                local e = prescaled_cache[i]
                if e.src == page then
                    prescaled_bytes = prescaled_bytes - e.bytes
                    e.bb:free()
                    table.remove(prescaled_cache, i)
                elseif e.src and e.src > page then
                    e.slot = e.slot + delta
                end
            end
            local pend = prescaled_cache.pending
            if pend then
                if pend.src == page then
                    cancelPendingPrescale()
                elseif pend.src and pend.src > page then
                    pend.slot = pend.slot + delta
                end
            end
        end
        log("page %d: %s", page,
            n == 2 and "two pages on the sheet, splitting" or "one page on the sheet")
        if viewer then viewer._images_list_nb = slotCount() end
    end

    local function takePrescaled(w, h, tw, th, angle)
        if last_load_failed or not viewer then return nil end
        local slot = viewer._images_list_cur
        local cur_src = slot and sourceOfSlot(slot)
        local rtl, rot, spl = rtlReading(), isRotated(), splitOn()
        for i = 1, #prescaled_cache do
            local p = prescaled_cache[i]
            if p.slot == slot and p.src == cur_src and p.src_w == w and p.src_h == h
                and p.tw == tw and p.th == th and p.angle == angle
                and p.rtl == rtl and p.rotated == rot and p.split == spl then
                table.remove(prescaled_cache, i)
                table.insert(prescaled_cache, 1, p)
                return copyBlitbuffer(p.bb)
            end
        end
        local pend = prescaled_cache.pending
        if pend and pend.slot == slot and pend.src == cur_src and pend.src_w == w and pend.src_h == h
            and pend.tw == tw and pend.th == th and pend.angle == angle
            and pend.rtl == rtl and pend.rotated == rot and pend.split == spl then
            prescaled_cache.pending = nil
            local done_bb = pend.scaler and pend.scaler:finish() or nil
            if done_bb then
                local copy = copyBlitbuffer(done_bb)
                storePrescaled({
                    slot = pend.slot, src = pend.src,
                    src_w = pend.src_w, src_h = pend.src_h,
                    tw = pend.tw, th = pend.th, angle = pend.angle,
                    rtl = pend.rtl, rotated = pend.rotated, split = pend.split,
                    bb = done_bb,
                })
                return copy
            end
        end
        return nil
    end

    local function savePrescaled(w, h, tw, th, angle, scaled_bb)
        if last_load_failed or not viewer or not scaled_bb then return end
        local bytes = scaled_bb.stride * scaled_bb.h
        if bytes <= 0 or bytes > PRESCALED_ENTRY_MAX then return end
        local slot = viewer._images_list_cur
        local cur_src = slot and sourceOfSlot(slot)
        if not slot or not cur_src then return end
        local copy = copyBlitbuffer(scaled_bb)
        if not copy then return end
        storePrescaled({
            slot = slot, src = cur_src,
            src_w = w, src_h = h, tw = tw, th = th, angle = angle,
            rtl = rtlReading(), rotated = isRotated(), split = splitOn(),
            bb = copy,
        })
    end

    local function cacheCount()
        local n = 0
        for _ in pairs(cache) do n = n + 1 end
        return n
    end

    --- Evicts whatever is furthest from the page being read.
    ---
    --- Distance, not insertion order: the prefetcher fills forwards first and
    --- backwards second, so evicting oldest-first would drop exactly the pages
    --- the reader is about to need and keep the ones already behind them.
    --- MIN_PAGES keeps the cache usable even if one page exceeds the byte cap.
    local function cacheEvict(current, direction, min_pages)
        -- ImageViewer loads the new buffer before updating its current slot.
        -- Foreground loads supply the target; prefetch uses the displayed page.
        if current == nil then
            current = viewer and ((sourceOfSlot(viewer._images_list_cur or 1) or 1) - 1) or 0
        end
        direction = direction or prefetch_state.direction
        min_pages = min_pages or MEM_CACHE_MIN_PAGES
        while cache_bytes > MEM_CACHE_MAX_BYTES and cacheCount() > min_pages do
            -- Distances are measured in 0-based source pages, because that is
            -- what the keys are. The viewer, however, counts display slots --
            -- spreads under dual-page, halves of a sheet under the split -- so
            -- its page number is only the source index in the plain single-page
            -- case. Feeding it straight in would measure every distance from a
            -- point behind the reader and so evict exactly the pages ahead of
            -- them, which is the opposite of the intent above.
            local worst, worst_dist, worst_behind
            for index, data in pairs(cache) do
                if index ~= current then
                    local dist = math.abs(index - current)
                    local behind = direction and direction ~= 0 and (index - current) * direction < 0 or false
                    if worst == nil
                        or (behind and not worst_behind)
                        or (behind == worst_behind and dist > worst_dist)
                        or (behind == worst_behind and dist == worst_dist
                            and (index - current) * direction < (worst - current) * direction) then
                        worst, worst_dist, worst_behind = index, dist, behind
                    end
                end
            end
            if worst == nil then return end
            cache_bytes = cache_bytes - #cache[worst]
            cache[worst] = nil
        end
    end

    local function cacheStore(index, data, is_prefetch)
        local current = viewer and ((sourceOfSlot(viewer._images_list_cur or 1) or 1) - 1) or 0
        local direction = prefetch_state.direction
        if is_prefetch then
            local evict = Perf.rawAdmission(cache, index, #data, current, MEM_CACHE_MAX_BYTES, direction)
            if not evict then return false end
            for _, old in ipairs(evict) do
                cache_bytes = cache_bytes - #cache[old]
                cache[old] = nil
            end
        else
            if #data > MEM_CACHE_MAX_BYTES then
                if cache[index] then
                    cache_bytes = cache_bytes - #cache[index]
                    cache[index] = nil
                end
                return false
            end
            if index ~= current then
                direction = index > current and 1 or -1
            end
        end
        local previous = cache[index]
        if previous then
            cache_bytes = cache_bytes - #previous
        end
        cache[index] = data
        cache_bytes = cache_bytes + #data
        cacheEvict(is_prefetch and current or index, direction, is_prefetch and MEM_CACHE_MIN_PAGES or 1)
        return cache[index] ~= nil
    end

    local function cacheDrop(index)
        local data = cache[index]
        if data then
            cache_bytes = cache_bytes - #data
            cache[index] = nil
        end
    end

    -- Blocking fetch. Returns the image bytes, or nil plus a reason.
    local function fetchPageData(index, is_prefetch)
        local page_url = remote_url:gsub("{pageNumber}", tostring(index))
        -- Kept for the sake of catalogs that do offer a width placeholder, but
        -- it does nothing on Suwayomi: the page endpoint takes only
        -- updateProgress / format / opds, and the image is written out at its
        -- stored resolution (Page.getPageImageServe -> ImageIO, no resize
        -- anywhere). So the oversampling of large pages has no server-side fix
        -- and the only lever left is decoding less of the JPEG.
        page_url = page_url:gsub("{maxWidth}", tostring(Screen:getWidth()))
        -- A prefetch must not report progress. The catalog serves us the whole
        -- page URL -- everything but the page number already filled in -- so
        -- whatever it put in the query is passed through untouched. That is
        -- right for a page the reader actually turned to, and wrong for a
        -- prefetch, which serves pages they have not reached yet: on Suwayomi
        -- updateProgress=true makes the server record the page just served as
        -- the reading position and push it to KOReader sync, so a look-ahead of
        -- a few pages parks the progress ahead of the reader, and a prefetch
        -- that reaches the last page marks the whole chapter read.
        --
        -- The pattern keeps the query delimiter in a capture rather than
        -- matching the parameter name bare, so a longer name that merely ends
        -- in "updateProgress" cannot be hit, and whatever separator the
        -- catalog used survives the rewrite.
        if is_prefetch then
            page_url = page_url:gsub("([?&])updateProgress=[^&]*", "%1updateProgress=false")
        end
        local parsed = url.parse(page_url)
        if parsed.scheme ~= "http" and parsed.scheme ~= "https" then
            -- A prefetch failing this way is not worth interrupting the reader
            -- over: the page will be fetched again, loudly, on a real turn.
            if not is_prefetch then
                UIManager:show(InfoMessage:new {
                    text = T(_("Invalid protocol:\n%1"), parsed.scheme),
                })
            end
            return nil, "invalid protocol"
        end

        local started = now()
        local page_data = {}
        if is_prefetch then
            socketutil:set_timeout(PREFETCH_BLOCK_TIMEOUT, PREFETCH_TOTAL_TIMEOUT)
        else
            -- FETCH_BLOCK_TIMEOUT, not socketutil.FILE_BLOCK_TIMEOUT: see where
            -- the constant is declared. This is the wait the reader sits through
            -- with a dead screen, and the server either answers inside a couple
            -- of seconds or is not going to, so the extra ones buy nothing but a
            -- longer freeze. The total below still bounds a server that dribbles
            -- an image out chunk by chunk.
            socketutil:set_timeout(FETCH_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        end
        local sink = socketutil.table_sink(page_data)
        local received = 0
        local max_fetch_bytes = is_prefetch and MEM_CACHE_MAX_BYTES or FETCH_MAX_BYTES
        local dc_watcher = (not require("device"):hasColorScreen())
            and require("opdsforcomic_lowmem").createEarlyDcWatcher() or nil
        local requested, result, code, headers, status = pcall(http.request, {
            url         = page_url,
            headers     = {
                ["Accept-Encoding"] = "identity",
            },
            -- table_sink, not ltn12.sink.table, for the reason spelled out at
            -- reportProgress below: a bare sink leaves the total timeout
            -- unserved and keeps only the per-read block timeout, which
            -- restarts on every chunk. This is the one request on the page-turn
            -- path, so it is the one place where a server that dribbles an
            -- image out holds the UI thread for as long as it likes -- measured
            -- at 19 s and 31 s against a nominal limit of 15 s.
            sink        = function(chunk, err)
                if chunk and dc_watcher and not dc_watcher.disabled then
                    local dc_done, cut_len = dc_watcher:feed(chunk)
                    if dc_done then
                        if cut_len and cut_len > 0 then
                            local head = chunk:sub(1, cut_len)
                            received = received + #head
                            sink(head, err)
                        end
                        return nil, "dc_preview"
                    end
                end
                received = received + (chunk and #chunk or 0)
                if received > max_fetch_bytes then
                    return nil, is_prefetch and "prefetch byte budget" or "budget"
                end
                return sink(chunk, err)
            end,
            user        = username,
            password    = password,
        })
        socketutil:reset_timeout()
        local elapsed = elapsedMs(started)

        if requested and dc_watcher and dc_watcher.done
            and (code == "dc_preview" or (result and code == 200)) then
            local data = table.concat(page_data)
            page_data = nil
            sink = nil
            -- Append clean EOI (0xFF 0xD9); if the split fell right after a
            -- trailing 0xFF byte, complete it with 0xD9 alone.
            if #data > 0 then
                data = data .. (data:byte(#data) == 0xFF and "\217" or "\255\217")
                log("page %d: %s fetched %d bytes (early DC preview for %dx%d) in %d ms",
                    index, is_prefetch and "prefetch" or "fetch", #data,
                    dc_watcher.w, dc_watcher.h, elapsed)
                return data
            end
        end

        if requested and code == 200 and result then
            if received > 6 * 1024 * 1024 and not Perf.hasSystemRam(received * 2 + 48 * 1024 * 1024) then
                page_data = nil
                sink = nil
                collectgarbage("collect")
                log("page %d: %s aborted (%d bytes), insufficient RAM before concat",
                    index, is_prefetch and "prefetch" or "fetch", received)
                return nil, "memory"
            end
            local data = table.concat(page_data)
            page_data = nil
            sink = nil
            local expected = headers and tonumber(headers["content-length"])
            if #data == 0 or (expected and #data ~= expected) then return nil, "incomplete image" end
            if not is_prefetch and #data > 6 * 1024 * 1024 then
                -- Immediately release temporary HTTP chunk tables before decode.
                collectgarbage("collect")
            end
            log("page %d: %s fetched %d bytes in %d ms",
                index, is_prefetch and "prefetch" or "fetch", #data, elapsed)
            return data
        end
        page_data = nil
        sink = nil
        local failure = requested and (status or code) or "request exception"
        log("page %d: %s FAILED after %d ms: %s",
            index, is_prefetch and "prefetch" or "fetch", elapsed, tostring(failure))
        logger.dbg("OPDSPSE:streamPages: Response headers:", headers)
        return nil, tostring(failure or "request failed")
    end

    --- Tells the catalog which page the reader stopped on. Takes a source page,
    --- the same numbering the catalog and the jump dialog use.
    ---
    --- This is a whole page request, not a metadata write, because the
    --- page-streaming protocol has no metadata write: the only hook it offers a
    --- client for reporting progress is asking for a page with
    --- `updateProgress=true`, which makes the server record the page it just
    --- served. Hence once per chapter rather than once per turn -- it costs one
    --- page image, roughly 0.8 MB on this library, which is about 1% of what
    --- reading the chapter costs in the first place.
    ---
    --- It is needed at all because of prefetching. A warm cache answers almost
    --- every page turn out of memory (91 of 100 in the last measured session),
    --- so the requests that carry the progress flag are only the few that
    --- missed, and the server's idea of the position stays wherever the last
    --- miss happened to fall -- never the page the reader closed on.
    local function reportProgress(page)
        if reported_progress then return end
        -- Forward only. Closing behind where the chapter opened means the
        -- reader went back over something, and that is no reason to move the
        -- catalog's idea of their position backwards -- nor to make the server
        -- forget that a chapter it had finished is finished.
        if not page or not initial_source or page <= initial_source then
            log("progress: not reporting page %s, no further than page %s",
                tostring(page), tostring(initial_source))
            return
        end
        -- Attempted counts as done. A failed report is not worth retrying
        -- within the same chapter: the next close carries a better position.
        reported_progress = true

        -- Acting only where the catalog asked for it: a template without the
        -- parameter belongs to a server that records progress some other way or
        -- not at all, and the request would be a page image downloaded for
        -- nothing.
        if not remote_url:match("[?&]updateProgress=true") then
            log("progress: page %d not reported, catalog does not ask for it", page)
            return
        end
        -- {pageNumber} is zero-based; the source page handed in is not.
        local page_url = remote_url:gsub("{pageNumber}", tostring(page - 1))
        page_url = page_url:gsub("{maxWidth}", tostring(Screen:getWidth()))
        local parsed = url.parse(page_url)
        if parsed.scheme ~= "http" and parsed.scheme ~= "https" then
            log("progress: page %d not reported, invalid protocol %s",
                page, tostring(parsed.scheme))
            return
        end

        -- Name resolution sits outside every socket timeout in this file and
        -- has been measured at 20 s on this device, which the reader would feel
        -- as a frozen file browser. isConnected() is a sysfs read plus
        -- getifaddrs and costs nothing, so checking it is free insurance.
        -- Deliberately not isOnline(), which would be a DNS query of its own.
        local NetworkMgr = require("ui/network/manager")
        if not NetworkMgr:isConnected() then
            log("progress: page %d not reported, no link", page)
            return
        end

        local queued, reason = worker.progress_queue:submit(worker.progress_session, function()
            if not require("ui/network/manager"):isConnected() then return "offline" end
            socketutil:set_timeout(PROGRESS_BLOCK_TIMEOUT, PROGRESS_TOTAL_TIMEOUT)
            -- Retain at most one chunk while keeping socketutil's total timeout.
            -- Only a small status crosses the pipe, never the discarded image.
            local body, received = {}, 0
            local sink = socketutil.table_sink(body)
            local requested, result, code, headers = pcall(http.request, {
                url = page_url,
                headers = {["Accept-Encoding"] = "identity"},
                sink = function(chunk, err)
                    local ok, failure = sink(chunk, err)
                    body[1] = nil
                    received = received + (chunk and #chunk or 0)
                    return ok, failure
                end,
                user = username,
                password = password,
            })
            socketutil:reset_timeout()
            local expected = headers and tonumber(headers["content-length"])
            if requested and result and code == 200 and (not expected or expected == received) then
                return "ok"
            end
            return "request failed"
        end, function(result, failure, timing)
            if result == "ok" then
                log("progress: reported page %d in %d ms (background)", page, timing.total_ms)
            else
                log("progress: page %d NOT reported (background): %s", page, tostring(failure or result))
            end
        end)
        if queued then
            log("progress: queued page %d for background report", page)
        else
            log("progress: page %d not queued: %s", page, tostring(reason))
        end
    end

    -- Identifies a page across chapters and servers, for both cache layers.
    local function pageKey(index)
        return remote_url .. "#" .. index
    end

    -- Memory first, then disk, then join an in-flight prefetch lane for this
    -- exact page (if any), then foreground network. Returns data plus source.
    local function loadPage(index, is_prefetch)
        local data = cache[index]
        if data then return data, "mem" end
        data = diskCacheGet(pageKey(index))
        if data then
            cacheStore(index, data)
            return data, "disk"
        end
        if not is_prefetch then
            local hit_lane, other_lane
            if worker.job and worker.job.index == index then
                hit_lane, other_lane = worker, prefetch_lane_b
            elseif prefetch_lane_b.job and prefetch_lane_b.job.index == index then
                hit_lane, other_lane = prefetch_lane_b, worker
            end
            if hit_lane and hit_lane.join then
                -- Stop only the unrelated lane so the in-flight transfer for
                -- `index` gets full link bandwidth instead of restarting from 0.
                if other_lane and other_lane.job then
                    local other_idx = other_lane.job.index
                    other_lane:cancel()
                    if other_idx ~= nil then prefetch_state.inflight[other_idx] = nil end
                end
                local jdata, jerr, jwait = hit_lane:join(index, FETCH_BLOCK_TIMEOUT)
                prefetch_state.inflight[index] = nil
                if jdata then
                    cacheStore(index, jdata)
                    diskCachePut(pageKey(index), jdata)
                    log("page %d: joined inflight prefetch (%d bytes, waited %d ms)",
                        index, #jdata, jwait or 0)
                    if prefetch_state.kickoff then
                        prefetch_state.kickoff(index + prefetch_state.direction)
                    end
                    return jdata, "join"
                else
                    log("page %d: prefetch join aborted (%s after %d ms), fetching foreground",
                        index, tostring(jerr), jwait or 0)
                end
            end
        end
        -- Foreground misses take priority over speculative network work.
        cancelLanes()
        local fetch_err
        data, fetch_err = fetchPageData(index, is_prefetch)
        if data then
            cacheStore(index, data)
            diskCachePut(pageKey(index), data)
            -- Overlap the next page's background network fetch with the
            -- upcoming synchronous foreground PNG/JPEG decode (~1.4 s).
            if not is_prefetch and prefetch_state.kickoff then
                prefetch_state.kickoff(index + prefetch_state.direction)
            end
        end
        return data, data and "net" or nil, fetch_err
    end

    -- Offload gamma LUT + color saturation into the background Predecode child
    -- only when Auto-Crop is disabled (Auto-Crop must sample raw untoned margins).
    -- Local helper reads Device via require() to avoid adding streamPages upvalues.
    local function satValue()
        local d = require("device")
        if not (d and d.hasColorScreen and d:hasColorScreen()) then return 1.0 end
        local v = G_reader_settings:readSetting("opdsforcomic_saturation", 1.0)
        if type(v) ~= "number" or v < 1.0 then return 1.0 end
        if v > 2.5 then return 2.5 end
        return math.floor(v * 10 + 0.5) / 10
    end
    local function predecodeGamma()
        return G_reader_settings:isTrue(AUTOCROP_KEY) and DARKEN_DEFAULT or gammaValue()
    end
    local function predecodeSat()
        return G_reader_settings:isTrue(AUTOCROP_KEY) and 1.0 or satValue()
    end

    local function renderPageData(data, index, half, rotated)
        local Image = require("opdsforcomic_image")
        prefetch_state.decode_failures = prefetch_state.decode_failures or {}
        local failures = prefetch_state.decode_failures
        local previous = failures[index]
        if previous and now() < previous.retry_at then return nil, false, previous.kind end
        local reclaimed = false
        --- `hard` is the failure path: the allocation has already failed, so
        --- stop everything speculative and hand the whole stash back. The
        --- pre-emptive path keeps the newest entry and leaves the prefetch
        --- running, because the prefetch worker is a separate process: killing
        --- it frees nothing in this one. On device that cancel was paid on
        --- every turn of a 4000x3000 chapter -- each page decoded to 8.4 MB,
        --- was classified large, and took the look-ahead down with it while the
        --- page just rendered, the one a back-turn wants, was thrown away. The
        --- kept entry is bounded by canStash (10 MiB) and the shared budget
        --- still trims everything else.
        local function reclaim(hard, want_gc)
            if hard then
                cancelLanes()
                predecoder:dropAll()
                for k, v in pairs(cache) do
                    if k ~= index then
                        cache_bytes = cache_bytes - #v
                        cache[k] = nil
                    end
                end
            end
            local keep = 0
            if not hard then keep = 1 end
            dropStash(keep)
            if hard or want_gc then
                collectgarbage("collect")
            else
                collectgarbage("step", 20)
            end
            if hard then reclaimed = true end
            log("page %d: released decoded cache before allocation%s", index,
                hard and "" or (want_gc and " (kept the newest + GC)" or " (kept the newest)"))
        end
        local want_split = splitOn() and not rotated and half ~= nil
        local exact_fit = (not G_reader_settings:isTrue(AUTOCROP_KEY)
            and not require("opdsforcomic_panel").isEnabled()
            and viewer and viewer.width and viewer.img_container_h
            and viewer.width > 0 and viewer.img_container_h > 0)
            and { w = viewer.width, h = viewer.img_container_h } or nil
        local pre_bb, pre_gamma, pre_sat = predecoder:take(index, want_split, log, predecodeGamma(), predecodeSat())
        if not pre_bb then
            local mem = Perf.memoryStatus()
            local rss_lim = Perf.budgets().reclaim_rss_kb
            local under_pressure = (mem and (mem.avail_kb < 160 * 1024 or mem.rss_kb > rss_lim))
                or #data > 6 * 1024 * 1024
            if (not mem and Image.isLarge(data)) or under_pressure then
                reclaim(false, under_pressure)
            end
        end
        local function attempt()
            local supplied, supplied_gamma, supplied_sat = pre_bb, pre_gamma, pre_sat
            pre_bb, pre_gamma, pre_sat = nil, nil, nil
            local ok, bb, spread, failure = pcall(renderSlot, data, index, half, rotated,
                crop_cache, half_crop_cache, stashHalf, supplied, exact_fit, supplied_gamma, supplied_sat)
            if ok then return bb, spread, failure end
            if supplied then pcall(supplied.free, supplied) end
            local kind, detail = Image.errorKind(bb)
            log("page %d: render failed (%s): %s", index, kind, tostring(detail))
            return nil, false, kind
        end
        local bb, spread, failure = attempt()
        if not bb and failure == "memory" and not reclaimed then
            reclaim(true)
            bb, spread, failure = attempt()
        end
        if bb then
            failures[index] = nil
        elseif failure == "decode" then
            -- Only invalid image data justifies downloading the bytes again.
            failures[index] = nil
            cacheDrop(index)
        else
            failure = failure or "render"
            failures[index] = {kind = failure, retry_at = now() + 10}
            if failure == "memory" then
                prefetch_state.memory_until = now() + 10
                collectgarbage("collect")
            end
            if (failure == "budget" or failure == "backend") and #data > 6 * 1024 * 1024 then
                -- Do not pin 15-24 MB of undecodable raw bytes in cache, or
                -- neighboring pages get budget-skipped and stall on demand.
                cacheDrop(index)
                collectgarbage("collect")
                log("page %d: dropped oversized raw image (%d bytes) after %s failure; retry cooldown 10 s",
                    index, #data, failure)
            else
                log("page %d: keeping raw image after %s failure; retry cooldown 10 s", index, failure)
            end
        end
        return bb, spread, failure
    end

    local page_table = {image_disposable = true}
    -- NOTE: the first parameter must not be named `_`. In this file `_` is
    -- gettext, and a parameter of that name shadows it, so the error paths
    -- below would call a table instead of translating a string and crash
    -- KOReader. Upstream has the same trap at opdspse.lua:106; it is only
    -- reachable there on an invalid protocol, which is why it went unnoticed.
    -- Renders one display slot. In dual-page mode that is a spread: both
    -- source pages get decoded and stitched into a single wide buffer. In
    -- split mode it is one half of a single sheet, cut off after decoding.
    -- The caches and the prefetcher stay keyed by source page either way, so
    -- nothing about them has to know how many pages are shown at once -- or
    -- how many screens one page is shown across.
    setmetatable(page_table, {__index = function (_page_table, key)
        last_load_failed = false
        if type(key) ~= "number" then
            return RenderImage:renderImageFile("resources/koreader.png", false)
        end
        -- The stock constructor always asks for slot 1. Render the resume slot
        -- instead and set its actual number immediately after construction.
        if not viewer then key = initial_slot end
        local started = now()
        local rotated = isRotated()
        local src, half = sourceOfSlot(key)
        -- Dual mode shows two source pages at once, so a slot is both of them;
        -- split mode shows one half of one page, so a slot is the page alone
        -- with `half` naming the piece. Never both: dualPageOn() reports false
        -- whenever the split is switched on.
        local wanted = dualPageOn() and spreadPages(key, count) or { src }

        local function placeholder(label, failure)
            last_load_failed = true
            -- Failures are deliberately not cached, so turning away and back
            -- retries instead of showing the placeholder forever. Tell the
            -- reader what happened, throttled so a run of failures is not a
            -- stream of popups.
            log("%s: no data, showing placeholder", label)
            if os.time() - last_failure_notice > 20 then
                last_failure_notice = os.time()
                Notification:notify(failure == "memory"
                    and L("Not enough memory for this image. Wait 10 seconds, then turn back to retry.",
                        "图片内存不足，请等 10 秒后翻回此页重试。")
                    or failure == "budget"
                    and L("This image exceeds the low-memory budget. Use a smaller source image.",
                        "此图片超出省内存解码预算，请先缩小源图片。")
                    or T(_("Page %1 failed to load. Turn the page and back to retry."), key),
                    Notification.SOURCE_ALWAYS_SHOW)
            end
            return RenderImage:renderImageFile("resources/koreader.png", false)
        end

        if not src or #wanted == 0 then
            return RenderImage:renderImageFile("resources/koreader.png", false)
        end

        local bbs, source, spread = {}, nil, false
        for _, page in ipairs(wanted) do
            local index = page - 1 -- caches are keyed by 0-based source page
            local bb, is_spread

            -- The stashed half answers this slot without touching the compressed
            -- bytes at all: it is this very sheet, cut and trimmed one page turn
            -- ago. Tested before the load, so a hit costs neither a cache lookup
            -- nor a decode.
            if splitOn() and not rotated and half then
                bb = takeStashedHalf(index * 2 + half)
                if bb then
                    source = source or "stash"
                    is_spread = true
                end
            elseif not dualPageOn() then
                -- The same for a whole page, which is every slot when the split
                -- is off and the non-spread ones when it is on. Never consulted
                -- under dual-page: there the slot is a stitched pair, so neither
                -- source page on its own is the screen being asked for.
                bb = takeStashedPage(index)
                if not bb and rotated and splitOn() then bb = takeStashedSheet(index) end
                if bb then
                    source = source or "stash"
                    is_spread = false
                end
            end

            if not bb then
                -- Respect active decode failure cooldown BEFORE hitting the
                -- network so tapping again on a failed oversized page does not
                -- block 25 s re-downloading a file that will be skipped anyway.
                local prev_fail = prefetch_state.decode_failures and prefetch_state.decode_failures[index]
                if prev_fail and now() < prev_fail.retry_at then
                    for _, done in ipairs(bbs) do done:free() end
                    return placeholder("page " .. page, prev_fail.kind)
                end
                local data, from, fetch_err = loadPage(index, false)
                if not data then
                    for _, done in ipairs(bbs) do done:free() end
                    local fail_kind = (fetch_err == "budget" or fetch_err == "memory") and fetch_err or nil
                    if fail_kind then retried[index] = true end
                    return placeholder("page " .. page, fail_kind)
                end
                source = source or from
                local failure
                bb, is_spread, failure = renderPageData(data, index, half, rotated)
                if not bb then
                    for _, done in ipairs(bbs) do done:free() end
                    return placeholder("page " .. page, failure)
                end
            end
            spread = is_spread
            bbs[#bbs + 1] = bb
        end

        -- A backward turn may first reach an unknown sheet's second slot.
        -- Learn single pages there too, or both slots show the same whole page.
        -- ImageViewer assigns its requested index *after* this lookup, so defer
        -- the correction until update(), before it paints the page counter.
        if splitOn() and not rotated then
            learnSlots(src, spread and 2 or 1)
            if not spread then
                local first_slot = firstSlotOfSource(src)
                if key ~= first_slot then
                    log("page %d: single sheet %d, remap to slot %d", key, src, first_slot)
                    key = first_slot
                    pending_slot = first_slot
                end
            end
        end

        if #bbs == 1 then
            -- Keep a copy of the finished screen, so that turning back onto this
            -- page costs a memcpy instead of a decode. Guarded exactly as the
            -- lookup above is, and that guard is not decoration: dual-page is
            -- where an entry would be a copy nothing could ever read back -- the
            -- lookup refuses to run under it -- so writing one there would spend
            -- a full page-sized memcpy per turn on a slot that is a stitched pair
            -- most of the time and a single page only at the ends.
            -- `src` is a 1-based viewer page while the stash is keyed like the
            -- caches, hence the -1.
            if not spread and source ~= "stash" and not dualPageOn() then
                local kept = copyBlitbuffer(bbs[1], true)
                if kept then stashPage(src - 1, kept) end
            end
            displayed_source = src
            local prep_ms = elapsedMs(started)
            prefetch_state.page_stats = {
                src = src, w = bbs[1]:getWidth(), h = bbs[1]:getHeight(),
                bb_type = bbs[1]:getType(),
                source = source or "mem", prep_ms = prep_ms,
                display_ms = nil, prescaled = false, scaled = false,
            }
            log("page %d: ready in %d ms via %s as %dx%d%s", key,
                prep_ms, source, bbs[1]:getWidth(), bbs[1]:getHeight(),
                spread and string.format(" (half %d of sheet %d)", half, src) or "")
            return bbs[1]
        end

        -- Stitch. Right to left puts the first page on the right, which is
        -- the whole difference between the two reading directions.
        local w1, h1 = bbs[1]:getWidth(), bbs[1]:getHeight()
        local w2, h2 = bbs[2]:getWidth(), bbs[2]:getHeight()
        local Blitbuffer = require("ffi/blitbuffer")
        local composite
        local stitched, stitch_error = pcall(function()
            local t1, t2 = bbs[1]:getType(), bbs[2]:getType()
            local out_type = (t1 ~= t2 and not require("device"):hasColorScreen()) and Blitbuffer.TYPE_BB8 or t1
            composite = Blitbuffer.new(w1 + w2, math.max(h1, h2), out_type)
            if not composite then return end
            composite:fill(Blitbuffer.COLOR_WHITE)
            local function paste(src_bb, dx, w, h)
                local t = src_bb:getType()
                if t == Blitbuffer.TYPE_BBRGB32 or t == Blitbuffer.TYPE_BB8A then
                    composite:pmulalphablitFrom(src_bb, dx, 0, 0, 0, w, h)
                else
                    composite:blitFrom(src_bb, dx, 0, 0, 0, w, h)
                end
            end
            if rtlReading() then
                paste(bbs[2], 0, w2, h2)
                paste(bbs[1], w2, w1, h1)
            else
                paste(bbs[1], 0, w1, h1)
                paste(bbs[2], w1, w2, h2)
            end
        end)
        -- The source buffers are dead weight once stitched. Freeing them here
        -- keeps the peak at three buffers instead of holding all of them.
        for _, done in ipairs(bbs) do done:free() end
        if not stitched or not composite then
            if composite then composite:free() end
            local failure = require("opdsforcomic_image").errorKind(stitch_error)
            log("spread %d: composition failed (%s)", key, failure)
            return placeholder("spread " .. key, failure)
        end

        displayed_source = wanted[#wanted]
        local prep_ms = elapsedMs(started)
        prefetch_state.page_stats = {
            src = displayed_source, w = composite:getWidth(), h = composite:getHeight(),
            bb_type = composite:getType(),
            source = source or "mem", prep_ms = prep_ms,
            display_ms = nil, prescaled = false, scaled = false,
        }
        log("spread %d (%s): ready in %d ms via %s as %dx%d", key,
            table.concat(wanted, ","), prep_ms, source,
            composite:getWidth(), composite:getHeight())
        return composite
    end})

    -- Rotation and dual-page travel together (see toggleRotation), but only one
    -- of the two survives a chapter change: rotation is per-viewer state, so a
    -- freshly opened chapter is always upright, while dual-page is persisted.
    -- A chapter opened right after a rotated one would therefore come up
    -- two-page with the view upright -- exactly the pairing the dual-page rule
    -- exists to avoid. Drop the setting only when the rotation put it there;
    -- a value the reader chose by hand is theirs to keep.
    --
    -- Split mode gets the same treatment: rotation carries a dual-page value
    -- with it, so one made that way must not come back as a hand-made one on
    -- top of a split chapter.
    if G_reader_settings:isTrue(DUAL_AUTO_KEY) and (dualPageOn() or splitOn()) then
        G_reader_settings:saveSetting(DUAL_KEY, false)
    end

    if not continue then
        local resume = tonumber(last_page_read) or tonumber(last_page) or 0
        resume = math.max(1, math.min(count, math.floor(resume) + 1))
        resume_source = resume
        initial_slot = firstSlotOfSource(resume)
    end

    local ImageViewer = require("ui/widget/imageviewer")
    local ROTATE_CCW_KEY = "opdsforcomic_rotate_ccw"
    viewer = ImageViewer:new{
        image = page_table,
        fullscreen = true,
        with_title_bar = false,
        image_disposable = false, -- instead set page_table image_disposable to true
        images_list_nb = math.max(2, slotCount()),
        _new_image_wg = function(this)
            ImageViewer._new_image_wg(this)
            if this.rotated and this._image_wg then
                this._image_wg.rotation_angle = G_reader_settings:isTrue(ROTATE_CCW_KEY) and 270 or 90
            end
            Perf.prepareWidget(this._image_wg, log, now, takePrescaled, savePrescaled,
                function(display_ms, used_prescaled, did_scale)
                    local st = prefetch_state.page_stats
                    if st then
                        st.display_ms = display_ms
                        st.prescaled = used_prescaled
                        st.scaled = did_scale
                    end
                end)
        end,
    }
    -- Rendering the resume slot above taught learnSlots how many screens this
    -- sheet holds, which can renumber a split chapter's slots: take the number
    -- again rather than trusting the one computed before the constructor ran.
    initial_slot = firstSlotOfSource(resume_source)
    viewer._images_list_cur = initial_slot

    -- The stock constructor auto-rotates for best fit (imageviewer.lua:163):
    -- when the buffer it was handed is landscape and the screen is not, it turns
    -- `rotated` on -- gated on the reader's global
    -- imageviewer_rotate_auto_for_best_fit preference. That preference belongs
    -- to the stock image viewer, where a page has no meaning beyond its shape.
    -- Here it fires exactly on the pages this plugin exists for: a two-page
    -- scan that is shown whole is landscape by nature, and the stitched pair of
    -- dual-page mode (see above) is landscape by construction. Measured on
    -- device: a 2469x1100 sheet came up sideways and filled the screen on every
    -- entry into that chapter, with neither the split nor the dual-page mode
    -- switched on.
    --
    -- So the claim is taken back unconditionally -- a chapter opens upright, and
    -- sideways is something the reader asks for with the rotate button (see the
    -- note above). This is not a lost feature: the same sheet is one button
    -- press away, and that press is undoable.
    --
    -- Cheap to undo as well: the buffer in hand was rendered while `viewer` was
    -- still nil, so `isRotated()` answered false and it is already upright.
    -- Clearing the flag therefore matches what is on hand instead of forcing a
    -- second decode, which is what used to happen through the reload below.
    if viewer.rotated then
        log("viewer: constructor wanted this page sideways, opening upright")
        viewer.rotated = false
    end

    -- Left-handed hold, applied here and not in the constructor: the flip is a
    -- screen-global rotation, so it must be taken down with the viewer, and
    -- the original mode is the only thing that can restore it exactly.
    -- Remembered before applyDisplayModeChange may re-pair slots below.
    viewer.orig_rotation_mode = Screen:getRotationMode()
    if G_reader_settings:isTrue(INVERT_KEY) then
        Screen:setRotationMode((viewer.orig_rotation_mode + INVERT_180) % 4)
    end

    -- The constructor writes the count it received before decoding the initial
    -- source page. Recount after learning whether that page holds one or two
    -- screens; learnSlots keeps the count current on subsequent page turns.
    viewer._images_list_nb = slotCount()

    local orig_on_tap = viewer.onTap
    local orig_on_swipe = viewer.onSwipe
    local INVERT_TAP_KEY = "opdsforcomic_invert_tap"
    do
        local Device = require("device")
        local BD = require("ui/bidi")
        viewer.onTap = function(this, arg, ges)
            if this._images_list and ges and ges.pos and G_reader_settings:isTrue(INVERT_TAP_KEY)
                and this.main_frame and this.main_frame.dimen
                and not ges.pos:notIntersectWith(this.main_frame.dimen) then
                local w, h = Screen:getWidth(), Screen:getHeight()
                if not Device:hasMultitouch() and not this.buttons_visible
                    and ges.pos.x < w / 10 and ges.pos.y > h * 9 / 10 then
                    return orig_on_tap(this, arg, ges)
                end
                if ges.pos.x < w / 3 then
                    if BD.mirroredUILayout() then this:onShowPrevImage() else this:onShowNextImage() end
                    return true
                elseif ges.pos.x > w * 2 / 3 then
                    if BD.mirroredUILayout() then this:onShowNextImage() else this:onShowPrevImage() end
                    return true
                end
            end
            return orig_on_tap(this, arg, ges)
        end
        viewer.onSwipe = function(this, arg, ges)
            if this._images_list and this.scale_factor == 0 then
                local dir = ges.direction
                if dir == "west" or dir == "east" then
                    local w = Screen:getWidth()
                    local px = ges.pos and ges.pos.x
                    local dist = ges.distance or 0
                    -- On 300 DPI e-ink panels, lifting a thumb after tapping near
                    -- the right (or left) bezel often rolls 60-180 px outward into
                    -- the bezel, which GesDetector reports as an opposite-direction
                    -- swipe (e.g. right-edge tap -> "swipe east" -> previous page).
                    -- Treat outward bezel rolls and short edge drifts as taps at
                    -- the start point instead of reversing the reader's turn.
                    local outward_roll = px and (
                        (dir == "east" and px > w * 2 / 3)
                        or (dir == "west" and px < w / 3)
                    )
                    if outward_roll or dist < w * 0.14 then
                        if px and (px < w / 3 or px > w * 2 / 3) then
                            return this:onTap(arg, ges)
                        end
                        return true
                    end
                    local inv = G_reader_settings:isTrue(INVERT_TAP_KEY)
                    if (dir == "west") ~= inv then
                        this:onShowNextImage()
                    else
                        this:onShowPrevImage()
                    end
                    return true
                elseif dir == "south" then
                    local w = Screen:getWidth()
                    if ges.pos.x >= w / 8 and ges.pos.x <= w * 7 / 8 then
                        return true
                    end
                end
            end
            return orig_on_swipe(this, arg, ges)
        end
    end

    -- A turn that could not move: the reader has run off the end of the chapter
    -- and is asking for more. That is the only form this moment takes -- see
    -- bindExternalPageTurns -- so this closure is what stands in for the
    -- "chapter finished" event KOReader does not have.
    --
    -- Kept as a local, and deliberately touching nothing but what is already in
    -- scope above it: this function sits at exactly 60 upvalues, the LuaJIT
    -- ceiling, and naming one more module-level local from in here would stop
    -- the plugin loading. The dialog itself lives in a method on OPDSPSE for the
    -- same reason -- a method call through `self` costs this function nothing,
    -- and the method gets a budget of its own for the widget code it needs.
    local function atChapterEdge(forward)
        if not chapter_nav then return false end
        self:showChapterChooser(viewer, chapter_nav, forward, false, count)
        return true
    end

    -- Remote page-turners and physical page-turn keys talk to readers in
    -- GotoViewRel events. ImageViewer has no such handler, so this viewer was
    -- deaf to all of them; see bindExternalPageTurns. Bound before the widget
    -- is shown, so no event can slip through the window in between.
    bindExternalPageTurns(viewer, atChapterEdge)
    self:attachPanelZoom(viewer)

    -- The remote's rotate button, same channel. It answers by *pressing* the
    -- on-screen Rotate button rather than by aiming at the absolute mode the
    -- event name suggests: viewer.rotated is per-viewer and a new viewer is
    -- built per chapter, so the view is always upright at open while the remote
    -- keeps its own 0/1 state -- an absolute mapping would go quiet on the first
    -- press after a chapter change, which reads as a broken button. The value
    -- is logged, not acted on.
    --
    -- Written here rather than as a module-level helper, and that is a hard
    -- constraint, not a style choice: LuaJIT allows 60 upvalues per function and
    -- this one sits at exactly 60, so referencing one more module-level local
    -- stops the plugin loading altogether -- "function at line <N> has more
    -- than 60 upvalues", logged as a WARN, plugin silently gone from every
    -- menu. A local costs nothing. See NOTES 5h and test_luajit_load.py, which
    -- compiles this file under a real LuaJIT precisely because the host tests
    -- run on Lua 5.5 and cannot see the limit at all.
    local toggleRotation
    viewer.onSetRotationMode = function(self, mode)
        log("remote rotate: SetRotationMode/%s -> toggling", tostring(mode))
        toggleRotation()
        -- Consumed: declining would let the walk continue down the window
        -- stack, where FileManager answers this event, so the device would
        -- rotate on top of the page.
        return true
    end

    -- The remote's full-refresh button, same channel. ImageViewer has no
    -- onFullRefresh either, and the event's one handler in the tree
    -- (DeviceListener:onFullRefresh) cannot be reached from here: sendEvent
    -- offers the event to the topmost widget, then to *active* widgets only --
    -- and the rest of the stack is skipped unless a widget is flagged
    -- is_always_active, which neither FileManager nor this browser is
    -- (filemanager.lua:414 registers DeviceListener without `always_active`).
    -- So the event went nowhere and the button did nothing in the reader.
    --
    -- The body is the long-press on the page image, copied rather than
    -- reimplemented (imageviewer.lua:637): that gesture is the reference for
    -- what "full refresh" means here, it is the only way to clear ghosting in
    -- this reader, and it is what the user pointed at. It matters because
    -- full_refresh_count is 0 on this device, so nothing promotes a partial
    -- refresh to a flashing one by itself.
    --
    -- `self.dithered` looks like global state and is not: it lives on the
    -- viewer, and streamPages builds a viewer per chapter, so it dies with the
    -- chapter it was set in. On this panel it is close to inert anyway --
    -- hardware dithering is gated on Kaleido plus colour
    -- (ffi/framebuffer_mxcfb.lua:370), so all it changes here is an 8-pixel
    -- rectangle alignment constraint.
    viewer.onFullRefresh = function(self)
        log("remote refresh: FullRefresh -> flashing")
        if prefetch_state then prefetch_state.color_turns = 0 end
        self.dithered = true
        UIManager:setDirty(nil, "full", nil, true)
        -- Consumed like the rotate handler. DeviceListener does the same two
        -- things minus the log, so declining would refresh twice.
        return true
    end

    -- Page turns repaint through ImageViewer's own wfm_mode, which is "ui" on
    -- every panel that is not Kaleido (imageviewer.lua:377). On this device
    -- waveform_ui and waveform_partial are the same waveform mode (AUTO, 257),
    -- so the two differ in exactly one thing: UIManager promotes only
    -- `mode == "partial"` to a flashing refresh (uimanager.lua:1163). "ui"
    -- never flashes, so ghosting accumulates for as long as the chapter stays
    -- open, and the reader's only way to clear it is a long press, which
    -- nothing tells them about.
    --
    -- Answering "partial" instead costs nothing here and restores the ordinary
    -- clear every FULL_REFRESH_COUNT turns. It is done by answering
    -- hasKaleidoWfm affirmatively for the duration of one update() call, not by
    -- copying ImageViewer:update into this file: wfm_mode is a local, so the
    -- only thing an outside caller can influence is that predicate, and
    -- narrowing the override to the call keeps it off everything else. (The
    -- predicate's other readers are a CFA waveform boost in framebuffer_mxcfb
    -- that is already guarded on Kaleido, and two widget colour checks -- none
    -- of them runs inside update().)
    --
    -- Worth knowing: hasKaleidoWfm is a *function* on the device, not a flag.
    -- generic/device.lua declares `local function yes() return true end` and
    -- then writes `hasKaleidoWfm = no`, which is how a `Device:hasX()` call
    -- manages to read what looks like a boolean field.
    --
    -- The reader keeps the last word: "avoid_flashing_ui" downgrades a regional
    -- partial back to "ui" (uimanager.lua:1148), so anyone who would rather
    -- keep the present never-flash behaviour gets it by switching that on under
    -- E-ink settings.
    local Device = require("device")
    local orig_update = viewer.update
    local orig_has_kaleido_wfm = Device.hasKaleidoWfm
    local function colorRefreshMode()
        local m = G_reader_settings:readSetting("opdsforcomic_color_refresh")
        if m == "regal" or m == "5p" or m == "3p" or m == "full" then return m end
        return "regal"
    end
    -- Decouples GLR16 from GLRC16 for a single repaint on MTK Kaleido 3 devices:
    -- keeping dither=true preserves hardware 4-bit Floyd-Steinberg dithering
    -- (HWTCON_FLAG_USE_DITHERING_Y8_Y4_S) and hardware CFA_EINK_G2 post-processing,
    -- while steering waveform_color_reagl -> waveform_reagl (GLR16) eliminates the
    -- two-stage GLRC16 color-exposure fade. Restored immediately in afterPaint()
    -- and unconditionally in onCloseWidget().
    local function restoreColorReagl()
        if prefetch_state.orig_color_reagl ~= nil then
            Screen.waveform_color_reagl = prefetch_state.orig_color_reagl
            prefetch_state.orig_color_reagl = nil
        end
        if prefetch_state.orig_after_paint ~= nil then
            Screen.afterPaint = prefetch_state.orig_after_paint
            prefetch_state.orig_after_paint = nil
        end
    end
    local function armGlr16DitheredOnce()
        if type(Screen.waveform_color_reagl) ~= "number"
            or type(Screen.waveform_reagl) ~= "number" then
            return false
        end
        if prefetch_state.orig_color_reagl == nil then
            prefetch_state.orig_color_reagl = Screen.waveform_color_reagl
        end
        Screen.waveform_color_reagl = Screen.waveform_reagl
        if prefetch_state.orig_after_paint == nil then
            local orig_ap = Screen.afterPaint
            prefetch_state.orig_after_paint = orig_ap
            Screen.afterPaint = function(fb, ...)
                restoreColorReagl()
                if orig_ap then return orig_ap(fb, ...) end
            end
        end
        return true
    end
    viewer.update = function(this, ...)
        if pending_slot then
            this._images_list_cur = pending_slot
            pending_slot = nil
        end
        if Device:hasColorScreen() then
            -- Kaleido 3 (e.g. Kobo Libra Colour) refresh modes:
            --   "regal": GLR16 anti-ghosting WITH hardware dithering + CFA_EINK_G2,
            --            without GLRC16 two-stage color-exposure fade (default)
            --   "5p"   : fast AUTO partial + clean GCC16 full clear every 5 turns
            --   "3p"   : fast AUTO partial + clean GCC16 full clear every 3 turns
            --   "full" : clean GCC16 full clear on every turn (toolbar stays "ui")
            local mode = colorRefreshMode()
            local first_open = (prefetch_state.last_painted_slot == nil)
            local is_turn = (not first_open and this._images_list_cur ~= prefetch_state.last_painted_slot)
            local forced_repaint = prefetch_state.force_color_repaint
            if forced_repaint then prefetch_state.force_color_repaint = nil end
            prefetch_state.last_painted_slot = this._images_list_cur

            local want_full = false
            if mode == "full" then
                want_full = is_turn or first_open or forced_repaint
            elseif mode == "3p" or mode == "5p" then
                local period = (mode == "5p") and 5 or 3
                if first_open or forced_repaint then
                    prefetch_state.color_turns = 0
                    want_full = true
                elseif is_turn then
                    prefetch_state.color_turns = (prefetch_state.color_turns or 0) + 1
                    if prefetch_state.color_turns >= period then
                        prefetch_state.color_turns = 0
                        want_full = true
                    end
                end
            elseif mode == "regal" then
                if is_turn and UIManager.FULL_REFRESH_COUNT and UIManager.FULL_REFRESH_COUNT > 0 then
                    prefetch_state.color_turns = (prefetch_state.color_turns or 0) + 1
                    if prefetch_state.color_turns >= UIManager.FULL_REFRESH_COUNT then
                        prefetch_state.color_turns = 0
                        want_full = true
                    end
                end
            end

            if want_full then
                restoreColorReagl()
                local orig_set_dirty = UIManager.setDirty
                UIManager.setDirty = function(mgr, widget, refresh_arg, region, dither)
                    if widget == this and type(refresh_arg) == "function" then
                        local orig_fn = refresh_arg
                        refresh_arg = function()
                            local _, reg, dith = orig_fn()
                            return "full", reg, dith
                        end
                    end
                    return orig_set_dirty(mgr, widget, refresh_arg, region, dither)
                end
                local ok, err = pcall(orig_update, this, ...)
                UIManager.setDirty = orig_set_dirty
                if not ok then error(err, 0) end
                return
            end

            if mode == "regal" and (is_turn or first_open or forced_repaint) then
                if armGlr16DitheredOnce() then
                    -- Keep dither=true so hardware Floyd-Steinberg dithering and
                    -- CFA_EINK_G2 stay active while GLR16 avoids GLRC16 fade.
                    local ok, err = pcall(orig_update, this, ...)
                    if not ok then
                        restoreColorReagl()
                        error(err, 0)
                    end
                    return
                end
                local orig_set_dirty = UIManager.setDirty
                UIManager.setDirty = function(mgr, widget, refresh_arg, region, dither)
                    if widget == this and type(refresh_arg) == "function" then
                        local orig_fn = refresh_arg
                        refresh_arg = function()
                            local _, reg = orig_fn()
                            return "partial", reg, false
                        end
                    end
                    return orig_set_dirty(mgr, widget, refresh_arg, region, dither)
                end
                local ok, err = pcall(orig_update, this, ...)
                UIManager.setDirty = orig_set_dirty
                this.dithered = false
                if not ok then error(err, 0) end
                return
            end

            -- Fast non-flashing "ui" (HWTCON_WAVEFORM_MODE_AUTO partial).
            restoreColorReagl()
            Device.hasKaleidoWfm = function() return false end
            local ok, err = pcall(orig_update, this, ...)
            Device.hasKaleidoWfm = orig_has_kaleido_wfm
            if not ok then error(err, 0) end
            return
        end
        Device.hasKaleidoWfm = function() return true end
        -- Restore before re-raising: the override must not outlive the call
        -- that needs it, whether that call succeeds or throws.
        local ok, err = pcall(orig_update, this, ...)
        Device.hasKaleidoWfm = orig_has_kaleido_wfm
        if not ok then error(err, 0) end
    end

    -- Swipe-to-close is off: closing is the Close button's job.
    --
    -- A one-finger flick while the page is scaled to fit closes the whole
    -- chapter and drops the reader back in the catalog (ImageViewer:onSwipe,
    -- the "south" branch) — with no confirmation and nothing on screen to
    -- explain it. On e-ink, where a tap that drifts a few millimetres is
    -- indistinguishable from a short flick, that is a booby trap, and the
    -- reader was not aiming at anything.
    --
    -- Note what is *not* done here: onSwipe itself is left alone, because
    -- whether a given flick closes depends on the zoom level and on where the
    -- finger started, and panning/zooming on the sides run through the same
    -- handler. Re-deriving those conditions to carve out the one that closes
    -- would mean duplicating frontend logic that can silently drift. Instead
    -- the close is refused from the inside: anything reached *through* a swipe
    -- cannot end the chapter, whatever the policy above it becomes.
    --
    -- Every other way out still works — the Close button, the Back key, a
    -- multiswipe — so this cannot strand the reader.
    local in_swipe = false
    local orig_on_swipe = viewer.onSwipe
    viewer.onSwipe = function(this, ...)
        in_swipe = true
        -- The flag has to come back down even when the handler throws. Left
        -- up it refuses every later onClose, and nothing else ever clears it:
        -- the chapter could not be closed at all, by any route, and only a
        -- restart would get the reader out. The error is re-raised once the
        -- flag is reset, so the failure still surfaces -- only the stuck state
        -- is prevented. (error(..., 0) keeps the original message intact
        -- instead of prefixing it with this wrapper's line number.)
        local ok, handled = pcall(orig_on_swipe, this, ...)
        in_swipe = false
        if not ok then error(handled, 0) end
        return handled
    end
    local orig_on_close = viewer.onClose
    viewer.onClose = function(this, ...)
        if in_swipe then
            log("swipe-to-close suppressed")
            return true
        end
        return orig_on_close(this, ...)
    end

    -- Re-render the current page from scratch. Used to recover from a failed
    -- load without making the reader navigate away and back by hand, and by
    -- every setting that changes what a viewer slot means.
    --
    -- `why` names whoever asked, and only the log reads it. It is not
    -- decoration: this call puts the screen under the reader through the whole
    -- render path again, which on a spread is a 1.2 s decode, and a chapter's
    -- log showed ten seconds of that with no way to tell what had asked for it
    -- -- the settings that call this one log nothing of their own. One field
    -- here is the difference between attributing that time and guessing at it.
    local function reloadCurrentPage(why, keep_prescaled)
        if not keep_prescaled then dropPrescaled() end
        log("reload: %s", why or "unspecified")
        local current = viewer._images_list_cur
        if not current then return end
        viewer._images_list_cur = nil -- defeat switchToImageNum's no-op check
        viewer:switchToImageNum(current, true)
    end

    --- The source page the reader is looking at right now, under whatever
    --- settings are in force at this moment. Call this *before* flipping a
    --- setting that changes what a viewer slot means.
    local function currentSourcePage()
        local cur = viewer._images_list_cur or 1
        return sourceOfSlot(cur) or 1
    end

    --- Applies a change that alters what a viewer slot means. Dual-page, the
    --- cover offset and the split all renumber the slots, so the position and
    --- the total have to be remapped across the change; the source page under
    --- the reader is the thing that stays fixed.
    local function applyDisplayModeChange(source_page, why)
        viewer._images_list_nb = slotCount()
        viewer._images_list_cur = firstSlotOfSource(source_page)
        reloadCurrentPage(why)
    end

    --- Flips the rotation and puts the result on screen.
    ---
    --- Rotation carries dual-page with it, in both directions: a sideways view
    --- is a two-page spread, which is the only reason to turn the page at all,
    --- and an upright view is not. The two-page row in the display dialog still
    --- works on its own -- turning it on by hand while upright is respected --
    --- the next rotation change just re-syncs it.
    ---
    --- The split needs no setting written: rotation *is* its mode switch. A
    --- sideways view shows the whole sheet and an upright one shows its two
    --- halves, which renumbers the slots on its own. Dual-page never applies
    --- while the split is on -- gluing two spreads together would put four
    --- pages on one screen -- so the branch below is skipped there.
    ---
    --- Kept this far down on purpose: the locals it reads
    --- (currentSourcePage/applyDisplayModeChange and friends) are declared
    --- above, and a local declared further down is not yet in scope, so the
    --- calls would quietly go to nil globals. `toggleRotation = function()`
    --- rather than `local function` because the remote-rotate handler bound
    --- near the top of this function captured this local as an upvalue, and a
    --- second declaration here would create a different variable and leave
    --- that closure calling nil.
    toggleRotation = function()
        -- Read the position first: the source page is the only thing that
        -- survives the flip, since everything else about a slot's meaning
        -- depends on the rotation being flipped.
        local src = currentSourcePage()
        local split_before = splitActive()
        local dual_before = dualPageOn()

        viewer.rotated = not viewer.rotated and true or false

        if not splitOn() and dual_before ~= viewer.rotated then
            G_reader_settings:saveSetting(DUAL_KEY, viewer.rotated)
            G_reader_settings:saveSetting(DUAL_AUTO_KEY, true)
        end

        local renumbered = split_before ~= splitActive() or dual_before ~= dualPageOn()
        log("rotate -> %s, dual-page -> %s, split -> %s%s", tostring(viewer.rotated),
            tostring(dualPageOn()), tostring(splitActive()),
            renumbered and " (re-pairing)" or "")
        if renumbered then
            viewer._images_list_nb = slotCount()
            viewer._images_list_cur = firstSlotOfSource(src)
            reloadCurrentPage("rotation (re-pairing)", true)
        elseif G_reader_settings:isTrue(AUTOCROP_KEY) then
            -- Cropping is skipped while the view is rotated (see renderSlot),
            -- so with it on the page really does have to be rendered again.
            reloadCurrentPage("rotation (crop re-measure)", true)
        else
            -- Nothing that changes which buffer this page is: the re-render
            -- would decode a byte-for-byte identical one. update() re-uses the
            -- buffer already on hand, re-applies the rotation angle and
            -- refreshes the button label.
            viewer:update()
        end
    end

    --- Opened by a long press on Rotate. Tap stays a plain toggle because
    --- rotating is the frequent action; the rest is set once and forgotten.
    local function showDisplayDialog()
        local ButtonDialog = require("ui/widget/buttondialog")
        local Panel = require("opdsforcomic_panel")
        local dialog
        local function syncDisplayButtons()
            local button_table = dialog and (dialog.button_table or dialog.buttontable)
            if not button_table or not button_table.getButtonById then return end
            local function set(id, active)
                local btn = button_table:getButtonById(id)
                if btn then
                    self:attachUnderlineIndicator(btn)
                    btn._opds_active = active and true or false
                end
            end
            set("dir_90ccw", viewer.rotated and G_reader_settings:isTrue(ROTATE_CCW_KEY))
            set("dir_0", not viewer.rotated and not G_reader_settings:isTrue(INVERT_KEY))
            set("dir_90cw", viewer.rotated and not G_reader_settings:isTrue(ROTATE_CCW_KEY))
            set("dir_180", not viewer.rotated and G_reader_settings:isTrue(INVERT_KEY))
            set("mode_single", not dualPageOn() and not splitOn())
            set("mode_dual", dualPageOn())
            set("mode_split", splitOn())
            set("dir_rtl", (dualPageOn() or splitOn()) and rtlReading())
            set("dir_ltr", (dualPageOn() or splitOn()) and not rtlReading())
            set("opt_cover", dualPageOn() and dualCoverFirst())
            set("opt_invert_tap", G_reader_settings:isTrue(INVERT_TAP_KEY))
            set("opt_panel_zoom", Panel.isEnabled())
            set("opt_panel_autorotate", Panel.isEnabled() and Panel.isAutoRotate())
            if Device:hasColorScreen() then
                local cm = colorRefreshMode()
                set("color_wfm_regal", cm == "regal")
                set("color_wfm_5p", cm == "5p")
                set("color_wfm_3p", cm == "3p")
                set("color_wfm_full", cm == "full")
            end
        end
        local function clearInvert()
            if G_reader_settings:isTrue(INVERT_KEY) then
                G_reader_settings:flipNilOrFalse(INVERT_KEY)
                Screen:setRotationMode((Screen:getRotationMode() + INVERT_180) % 4)
                UIManager:setDirty("all", "full")
                return true
            end
            return false
        end
        local function setSideways(want_ccw)
            local inverted = clearInvert()
            local changed = G_reader_settings:isTrue(ROTATE_CCW_KEY) ~= want_ccw
            if changed then
                G_reader_settings:saveSetting(ROTATE_CCW_KEY, want_ccw)
            end
            if changed or inverted then dropPrescaled() end
            if not viewer.rotated then
                toggleRotation()
            elseif changed or inverted then
                viewer:update()
            end
            syncDisplayButtons()
            UIManager:setDirty(dialog, "ui")
        end
        local display_rows = {
            {
                {
                    id = "dir_90ccw",
                        icon = "rotation.P.90CCW",
                        no_vertical_sep = true,
                        callback = function() setSideways(true) end,
                    },
                    {
                        id = "dir_0",
                        icon = "rotation.P.0UR",
                        no_vertical_sep = true,
                        callback = function()
                            clearInvert()
                            if viewer.rotated then toggleRotation() end
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "dir_90cw",
                        icon = "rotation.P.90CW",
                        no_vertical_sep = true,
                        callback = function() setSideways(false) end,
                    },
                    {
                        id = "dir_180",
                        icon = "rotation.P.180UD",
                        no_vertical_sep = true,
                        callback = function()
                            if not G_reader_settings:isTrue(INVERT_KEY) then
                                G_reader_settings:saveSetting(INVERT_KEY, true)
                                Screen:setRotationMode(
                                    (Screen:getRotationMode() + INVERT_180) % 4)
                                UIManager:setDirty("all", "full")
                            end
                            if viewer.rotated then toggleRotation() end
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                },
                {
                    {
                        id = "mode_single",
                        icon = "zoom.page",
                        no_vertical_sep = true,
                        callback = function()
                            if not dualPageOn() and not splitOn() then
                                syncDisplayButtons()
                                UIManager:setDirty(dialog, "ui")
                                return
                            end
                            local src = currentSourcePage()
                            G_reader_settings:saveSetting(SPLIT_KEY, false)
                            G_reader_settings:saveSetting(DUAL_KEY, false)
                            G_reader_settings:saveSetting(DUAL_AUTO_KEY, false)
                            applyDisplayModeChange(src, "single")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "mode_dual",
                        icon = "book.opened",
                        no_vertical_sep = true,
                        callback = function()
                            if dualPageOn() then
                                syncDisplayButtons()
                                UIManager:setDirty(dialog, "ui")
                                return
                            end
                            local src = currentSourcePage()
                            G_reader_settings:saveSetting(SPLIT_KEY, false)
                            G_reader_settings:saveSetting(DUAL_KEY, true)
                            G_reader_settings:saveSetting(DUAL_AUTO_KEY, false)
                            applyDisplayModeChange(src, "two-pages")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "mode_split",
                        icon = "zoom.column",
                        no_vertical_sep = true,
                        callback = function()
                            if splitOn() then
                                syncDisplayButtons()
                                UIManager:setDirty(dialog, "ui")
                                return
                            end
                            local src = currentSourcePage()
                            G_reader_settings:saveSetting(DUAL_KEY, false)
                            G_reader_settings:saveSetting(DUAL_AUTO_KEY, false)
                            G_reader_settings:saveSetting(SPLIT_KEY, true)
                            applyDisplayModeChange(src, "split")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                },
                {
                    {
                        id = "dir_rtl",
                        icon = "direction.RLTB",
                        no_vertical_sep = true,
                        enabled_func = function()
                            return dualPageOn() or splitOn()
                        end,
                        callback = function()
                            if rtlReading() then
                                syncDisplayButtons()
                                UIManager:setDirty(dialog, "ui")
                                return
                            end
                            G_reader_settings:saveSetting(DUAL_RTL_KEY, true)
                            half_crop_cache = {}
                            reloadCurrentPage("right-to-left")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "dir_ltr",
                        icon = "direction.LRTB",
                        no_vertical_sep = true,
                        enabled_func = function()
                            return dualPageOn() or splitOn()
                        end,
                        callback = function()
                            if not rtlReading() then
                                syncDisplayButtons()
                                UIManager:setDirty(dialog, "ui")
                                return
                            end
                            G_reader_settings:saveSetting(DUAL_RTL_KEY, false)
                            half_crop_cache = {}
                            reloadCurrentPage("right-to-left")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                },
                {},
                {
                    {
                        id = "opt_cover",
                        text = L("Cover", "封面单页"),
                        no_vertical_sep = true,
                        enabled_func = dualPageOn,
                        callback = function()
                            local src = currentSourcePage()
                            G_reader_settings:flipNilOrFalse(DUAL_COVER_KEY)
                            applyDisplayModeChange(src, "cover-first")
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "opt_invert_tap",
                        text = L("Flip tap", "反转翻页"),
                        no_vertical_sep = true,
                        callback = function()
                            G_reader_settings:flipNilOrFalse(INVERT_TAP_KEY)
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                },
                {
                    {
                        id = "opt_panel_zoom",
                        text = L("Panel zoom", "分格放大"),
                        no_vertical_sep = true,
                        callback = function()
                            Panel.toggleEnabled()
                            dropStash()
                            predecoder:dropAll()
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                    {
                        id = "opt_panel_autorotate",
                        text = L("Auto-rotate", "分格横转"),
                        no_vertical_sep = true,
                        enabled_func = Panel.isEnabled,
                        callback = function()
                            Panel.toggleAutoRotate()
                            syncDisplayButtons()
                            UIManager:setDirty(dialog, "ui")
                        end,
                    },
                },
        }
        if Device:hasColorScreen() then
            display_rows[#display_rows + 1] = {
                {
                    id = "color_wfm_regal",
                    text = L("\u{f021} Regal", "\u{f021} 均衡"),
                    no_vertical_sep = true,
                    callback = function()
                        G_reader_settings:saveSetting("opdsforcomic_color_refresh", "regal")
                        prefetch_state.color_turns = 0
                        syncDisplayButtons()
                        UIManager:setDirty(dialog, "ui")
                    end,
                },
                {
                    id = "color_wfm_5p",
                    text = L("\u{f021} 5p", "\u{f021} 5页"),
                    no_vertical_sep = true,
                    callback = function()
                        G_reader_settings:saveSetting("opdsforcomic_color_refresh", "5p")
                        prefetch_state.color_turns = 0
                        syncDisplayButtons()
                        UIManager:setDirty(dialog, "ui")
                    end,
                },
                {
                    id = "color_wfm_3p",
                    text = L("\u{f021} 3p", "\u{f021} 3页"),
                    no_vertical_sep = true,
                    callback = function()
                        G_reader_settings:saveSetting("opdsforcomic_color_refresh", "3p")
                        prefetch_state.color_turns = 0
                        syncDisplayButtons()
                        UIManager:setDirty(dialog, "ui")
                    end,
                },
                {
                    id = "color_wfm_full",
                    text = L("\u{f021} 1p", "\u{f021} 每页"),
                    no_vertical_sep = true,
                    callback = function()
                        G_reader_settings:saveSetting("opdsforcomic_color_refresh", "full")
                        prefetch_state.color_turns = 0
                        syncDisplayButtons()
                        UIManager:setDirty(dialog, "ui")
                    end,
                },
            }
        end
        display_rows[#display_rows + 1] = {}
        display_rows[#display_rows + 1] = {
            {
                icon = "close",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                end,
            },
        }
        dialog = ButtonDialog:new{
            title = L("Display", "显示方式"),
            title_align = "center",
            width_factor = 0.78,
            use_info_style = false,
            buttons = display_rows,
        }
        syncDisplayButtons()
        UIManager:show(dialog)
    end

    -- Idle prewarm: warms the next display slot into the decoded stash (when
    -- already predecoded or small enough to decode quickly) and pre-scales its
    -- fit-to-screen BlitBuffer into `prescaled` so the next page turn bypasses
    -- both decode and MuPDF scaleBlitBuffer on the UI critical path.
    local armPredecode
    local armPrewarm
    local prewarm_deferrals = 0

    local function findStashedForSlot(src, half, rotated)
        local idx = src - 1
        if splitOn() and not rotated and half then
            local key = idx * 2 + half
            for _, entry in ipairs(stash_entries) do
                if entry.key == key and entry.rtl == rtlReading() then
                    return entry.bb
                end
            end
            return nil
        end
        if not dualPageOn() then
            for _, entry in ipairs(page_stash) do
                if entry.index == idx and entry.rotated == rotated and entry.split == splitOn() then
                    return entry.bb
                end
            end
        end
        return nil
    end

    local function prewarmNext()
        if closed or dualPageOn() or not viewer then return end
        if viewer.scale_factor ~= 0 then return end
        if prefetch_state.memory_until and now() < prefetch_state.memory_until then return end
        local stack = UIManager._window_stack
        local top = stack and stack[#stack]
        if viewer.buttons_visible or (top and top.widget ~= viewer) then
            if prewarm_deferrals < 10 then
                prewarm_deferrals = prewarm_deferrals + 1
                armPrewarm(0.8)
            end
            return
        end
        prewarm_deferrals = 0
        local cur = viewer._images_list_cur
        if not cur then return end
        local next_slot = cur + prefetch_state.direction
        if next_slot < 1 or next_slot > slotCount() then return end
        if prescaled_cache.pending and prescaled_cache.pending.slot ~= next_slot then
            cancelPendingPrescale()
        end
        local rotated = isRotated()
        local angle = rotated and (G_reader_settings:isTrue(ROTATE_CCW_KEY) and 270 or 90) or 0
        local next_src, next_half = sourceOfSlot(next_slot)
        if not next_src then return end
        local bb = findStashedForSlot(next_src, next_half, rotated)
        if not bb then
            -- Never learnSlots on an unknown earlier sheet while walking backwards,
            -- as shrinking its slot count would shift viewer._images_list_cur.
            if splitOn() and not rotated and next_half and prefetch_state.direction < 0
                and slots[next_src] == nil then
                return
            end
            local next_idx = next_src - 1
            local data = cache[next_idx]
            if not data then return end
            local want_split = splitOn() and not rotated and next_half ~= nil
            local pre_ok, pre_state = predecoder:matches(next_idx, want_split, predecodeGamma(), predecodeSat())
            local Image = require("opdsforcomic_image")
            local should_pre = (Image.shouldPredecode or Image.isLarge)(data)
            if should_pre and not predecoder.disabled and pre_state ~= "ready" then
                if not pre_ok then armPredecode(0.05) end
                return
            end
            local started = now()
            local warmed, is_spread = renderPageData(data, next_idx, next_half, rotated)
            if not warmed then return end
            if splitOn() and not rotated then
                learnSlots(next_src, is_spread and 2 or 1)
            end
            if is_spread then
                warmed:free()
            else
                stashPage(next_idx, warmed)
            end
            log("prewarm: warmed slot %d (source %d) in %d ms",
                next_slot, next_src, elapsedMs(started))
            -- Prescale on a separate tick so touch input stays responsive, and
            -- let predecode advance to the sheet after this one while idle.
            if findStashedForSlot(next_src, is_spread and next_half or nil, rotated) then
                armPrewarm(0.08)
                armPredecode(0.20)
            end
            return
        end
        local avail_w, avail_h = viewer.width, viewer.img_container_h
        if not avail_w or not avail_h or avail_w < 1 or avail_h < 1 then return end
        local sw, sh = bb:getWidth(), bb:getHeight()
        local is_rot_angle = angle % 180 ~= 0
        local factor = is_rot_angle and math.min(avail_w / sh, avail_h / sw) or math.min(avail_w / sw, avail_h / sh)
        if not factor or factor <= 0 or factor >= 1 then return end
        local want_tw, want_th = math.max(1, math.floor(sw * factor)), math.max(1, math.floor(sh * factor))
        if hasPrescaled(next_slot, next_src, sw, sh, want_tw, want_th, angle, rtlReading(), rotated, splitOn()) then
            return
        end
        local rtl, spl = rtlReading(), splitOn()
        local pend = prescaled_cache.pending
        if pend then
            if pend.slot == next_slot and pend.src == next_src and pend.src_bb == bb
                and pend.src_w == sw and pend.src_h == sh
                and pend.tw == want_tw and pend.th == want_th and pend.angle == angle
                and pend.rtl == rtl and pend.rotated == rotated and pend.split == spl then
                local done = pend.scaler:step()
                pend.ticks = pend.ticks + 1
                if not done then
                    armPrewarm(0.01)
                    return
                end
                prescaled_cache.pending = nil
                local scaled = pend.scaler:finish()
                if scaled then
                    storePrescaled({
                        slot = pend.slot, src = pend.src,
                        src_w = pend.src_w, src_h = pend.src_h,
                        tw = pend.tw, th = pend.th, angle = pend.angle,
                        rtl = pend.rtl, rotated = pend.rotated, split = pend.split,
                        bb = scaled,
                    })
                    log("prewarm: prescaled slot %d -> %dx%d in %d ms (%d ticks)",
                        pend.slot, pend.tw, pend.th, elapsedMs(pend.started), pend.ticks)
                end
                return
            else
                cancelPendingPrescale()
            end
        end
        local started = now()
        local scaler, tw, th = Perf.createPrescaler(bb, avail_w, avail_h, is_rot_angle)
        if scaler then
            local done = scaler:step()
            if not done then
                prescaled_cache.pending = {
                    slot = next_slot, src = next_src, src_bb = bb,
                    src_w = sw, src_h = sh, tw = tw, th = th, angle = angle,
                    rtl = rtl, rotated = rotated, split = spl,
                    scaler = scaler, started = started, ticks = 1,
                }
                armPrewarm(0.01)
                return
            end
            local scaled = scaler:finish()
            if scaled then
                storePrescaled({
                    slot = next_slot, src = next_src,
                    src_w = sw, src_h = sh, tw = tw, th = th, angle = angle,
                    rtl = rtl, rotated = rotated, split = spl,
                    bb = scaled,
                })
                log("prewarm: prescaled slot %d -> %dx%d in %d ms (1 tick)",
                    next_slot, tw, th, elapsedMs(started))
            end
            return
        end
        local scaled, stw, sth = Perf.prescaleBuffer(bb, avail_w, avail_h, is_rot_angle)
        if scaled then
            storePrescaled({
                slot = next_slot,
                src = next_src,
                src_w = sw,
                src_h = sh,
                tw = stw,
                th = sth,
                angle = angle,
                rtl = rtl,
                rotated = rotated,
                split = spl,
                bb = scaled,
            })
            log("prewarm: prescaled slot %d -> %dx%d in %d ms",
                next_slot, stw, sth, elapsedMs(started))
        end
    end

    armPrewarm = function(delay)
        if closed then return end
        UIManager:unschedule(prewarmNext)
        UIManager:scheduleIn(delay or 0.45, prewarmNext)
    end

    -- Background pre-decode for the next oversized source page once its raw
    -- bytes are resident in `cache`. Runs at nice +10 in a forked child so the
    -- 50-60 MiB PNG inflate never touches the parent heap and completes while
    -- the reader is still on the current sheet.
    local function predecodeNext()
        if closed or dualPageOn() then return end
        if prefetch_state.memory_until and now() < prefetch_state.memory_until then return end
        local stack = UIManager._window_stack
        local top = stack and stack[#stack]
        if viewer and top and top.widget ~= viewer then
            if predecode_deferrals < 10 then
                predecode_deferrals = predecode_deferrals + 1
                armPredecode(0.5)
            end
            return
        end
        predecode_deferrals = 0
        local mem = Perf.memoryStatus()
        local pd_rss = Perf.budgets().predecode_rss_kb
        if mem and (mem.avail_kb < 140 * 1024 or mem.rss_kb > pd_rss) then
            if mem.rss_kb > pd_rss then
                collectgarbage("collect")
                mem = Perf.memoryStatus()
            end
            if mem and (mem.avail_kb < 140 * 1024 or mem.rss_kb > pd_rss) then
                log("predecode: skipped under memory pressure (avail %d MB, rss %d MB)",
                    math.floor(mem.avail_kb / 1024), math.floor(mem.rss_kb / 1024))
                return
            end
        end
        local current = viewer and viewer._images_list_cur
        if not current then return end
        local src, cur_half = sourceOfSlot(current)
        if not src then return end
        local Image = require("opdsforcomic_image")
        -- Look up to 2 sheets ahead so once sheet N+1 is warmed into the stash,
        -- predecode immediately starts decoding sheet N+2 while reading N half 2.
        -- Also check offset = 0 first when sitting on one half of a split sheet
        -- whose sibling half was evicted from stash (e.g. after a back-turn), so
        -- the next turn onto that sibling half does not pay a cold 3.5 s decode.
        -- Always use splitOn() as want_split so temporarily rotating sideways
        -- never kills an in-flight spread predecode (split=true satisfies both).
        local want_split = splitOn()
        local start_offset = 1
        if want_split and not isRotated() and cur_half then
            local sibling = (prefetch_state.direction > 0 and cur_half == 1 and 2)
                or (prefetch_state.direction < 0 and cur_half == 2 and 1) or nil
            if sibling then
                local sib_key = (src - 1) * 2 + sibling
                local has_sib = false
                for _, entry in ipairs(stash_entries) do
                    if entry.key == sib_key and entry.rtl == rtlReading() then
                        has_sib = true
                        break
                    end
                end
                if not has_sib then start_offset = 0 end
            end
        end
        for offset = start_offset, 2 do
            local next_index = src - 1 + offset * prefetch_state.direction
            if next_index < 0 or next_index >= count then break end
            local in_stash = false
            if offset > 0 then
                if want_split then
                    local k1, k2 = next_index * 2 + 1, next_index * 2 + 2
                    for _, entry in ipairs(stash_entries) do
                        if (entry.key == k1 or entry.key == k2) and entry.rtl == rtlReading() then
                            in_stash = true
                            break
                        end
                    end
                end
                if not in_stash then
                    for _, entry in ipairs(page_stash) do
                        if entry.index == next_index and entry.rotated == isRotated() and entry.split == splitOn() then
                            in_stash = true
                            break
                        end
                    end
                end
            end
            if not in_stash then
                local failures = prefetch_state.decode_failures
                local prev_fail = failures and failures[next_index]
                if not (prev_fail and now() < prev_fail.retry_at) then
                    local data = cache[next_index]
                    if not data then
                        if offset <= 1 then return end
                    else
                        local want_gamma = predecodeGamma()
                        local want_sat = predecodeSat()
                        local matched, mstate = predecoder:matches(next_index, want_split, want_gamma, want_sat)
                        if matched then
                            if mstate == "inflight" then return end
                            -- Already decoded in the 2-slot predecoder cache; keep
                            -- scanning so offset+1 can also be predecoded ahead.
                        elseif (Image.shouldPredecode or Image.isLarge)(data) then
                            local exact_fit = (not G_reader_settings:isTrue(AUTOCROP_KEY)
                                and not require("opdsforcomic_panel").isEnabled()
                                and viewer and viewer.width and viewer.img_container_h
                                and viewer.width > 0 and viewer.img_container_h > 0)
                                and { w = viewer.width, h = viewer.img_container_h } or nil
                            predecoder:start(next_index, data, want_split, log, function()
                                armPrewarm(0.05)
                                armPredecode(0.25)
                            end, function(failed_idx, reason)
                                prefetch_state.decode_failures = prefetch_state.decode_failures or {}
                                prefetch_state.decode_failures[failed_idx] = {
                                    kind = tostring(reason or "decode"),
                                    retry_at = now() + 10,
                                }
                            end, exact_fit, want_gamma, want_sat)
                            return
                        end
                    end
                end
            end
        end
    end
    armPredecode = function(delay)
        if closed then return end
        UIManager:unschedule(predecodeNext)
        UIManager:scheduleIn(delay or 0.15, predecodeNext)
    end

    -- Fill the look-ahead window one page per scheduled callback, so no single
    -- fetch blocks for long and the pending one stays cancellable. The chain
    -- stops on failure and re-arms on the next page turn, which keeps a dead
    -- server from being hammered.
    local schedulePrefetch
    local function launchPrefetchLane(lane, target)
        prefetch_state.inflight[target] = true
        local launched, launch_reason = lane:start(target, fetchPageData, function(data, reason, timing)
            prefetch_state.inflight[target] = nil
            if closed then return end
            if data then
                if not cacheStore(target, data, true) then
                    -- Remember the real byte length so we do not re-download
                    -- the same oversized page on every turn while disk cache
                    -- is disabled and the memory window has not moved on.
                    prefetch_state.known_sizes[target] = #data
                    local saved = diskCachePut(pageKey(target), data)
                    log("prefetch: page %d (%d bytes) no longer fits in memory, %s",
                        target, #data, saved and "kept on disk" or "dropped")
                    return
                end
                prefetch_state.known_sizes[target] = nil
                diskCachePut(pageKey(target), data)
                log("prefetch: page %d received in parent (%d bytes)", target, #data)
                if timing then
                    log("prefetch: page %d timing: fetch %d ms, handoff %d ms, total %d ms",
                        target, timing.fetch_ms or 0, timing.transfer_ms or 0, timing.total_ms)
                end
                local cur_src = viewer and sourceOfSlot(viewer._images_list_cur or 1)
                if cur_src then
                    local delta = (target - (cur_src - 1)) * prefetch_state.direction
                    if delta == 1 then
                        armPredecode(0.05)
                        armPrewarm(0.10)
                    elseif delta == 2 then
                        armPredecode(0.05)
                    end
                end
                schedulePrefetch(PREFETCH_CHAIN_DELAY)
            else
                log("prefetch: page %d worker failed (%s)", target, tostring(reason))
                if reason == "response byte budget" or reason == "prefetch byte budget" then
                    -- Page exceeds raw cache budget (e.g. giant uncompressed color
                    -- PNG). Remember so prefetch skips it without tripping the
                    -- network failure circuit breaker or re-downloading it.
                    prefetch_state.known_sizes[target] = MEM_CACHE_MAX_BYTES + 1
                    schedulePrefetch(PREFETCH_CHAIN_DELAY)
                    return
                end
                -- Counted towards the circuit break above. A lone failure costs
                -- nothing extra: the gate only refuses future launches. A success
                -- deliberately does *not* clear the record any more -- see the note
                -- on prefetch_fail_times.
                local t = now()
                local kept = {}
                for i = 1, #prefetch_fail_times do
                    if t - prefetch_fail_times[i] < PREFETCH_FAIL_WINDOW then
                        kept[#kept + 1] = prefetch_fail_times[i]
                    end
                end
                kept[#kept + 1] = t
                prefetch_fail_times = kept
                if #prefetch_fail_times >= PREFETCH_FAIL_MAX then
                    prefetch_gate_until = t + PREFETCH_COOLDOWN
                    log("prefetch: %d failures in %d s, standing down for %d s",
                        #prefetch_fail_times, PREFETCH_FAIL_WINDOW, PREFETCH_COOLDOWN)
                end
            end
        end)
        if not launched then
            -- Nothing was started, so no callback will ever clear the mark.
            prefetch_state.inflight[target] = nil
            if launch_reason == "unsupported" or launch_reason == "closed" then
                prefetch_state.disabled = true
                log("prefetch: disabled (%s)", launch_reason)
            else
                prefetch_state.launch_failures = math.min((prefetch_state.launch_failures or 0) + 1, 5)
                local delay = math.min(30, 2 ^ prefetch_state.launch_failures)
                prefetch_gate_until = math.max(prefetch_gate_until, now() + delay)
                log("prefetch: start failed (%s), retry in %d s", tostring(launch_reason), delay)
                schedulePrefetch(delay)
            end
        else
            prefetch_state.launch_failures = 0
            if not prefetch_state.progress_flag_logged and remote_url:match("[?&]updateProgress=[^&]*") then
                prefetch_state.progress_flag_logged = true
                log("prefetch: updateProgress forced to false, page turns stay authoritative")
            end
            -- Come straight back for the other lane instead of waiting for this
            -- fetch to finish: that wait is what kept the window one page short.
            -- The chain ends by itself on the next pass, when the window is
            -- full (target == nil).
            schedulePrefetch(PREFETCH_CHAIN_DELAY)
        end
    end

    local function prefetchNext()
        prefetch_due = nil
        if closed or prefetch_state.disabled then return end
        local lane = idleLane()
        if not lane then
            -- Both lanes in flight is the ordinary steady state while the
            -- window fills; the chain keeps ticking so a page is launched the
            -- moment one frees, rather than waiting for the next page turn.
            -- Reported at most every 2 s, so a long stall cannot fill the log.
            local t = now()
            if not prefetch_state.busy_logged or t - prefetch_state.busy_logged > 2 then
                prefetch_state.busy_logged = t
                log("prefetch: both lanes busy, chain continues in %d ms",
                    math.floor(PREFETCH_CHAIN_DELAY * 1000))
            end
            schedulePrefetch(PREFETCH_CHAIN_DELAY)
            return
        end
        if prefetch_state.memory_until and now() < prefetch_state.memory_until then
            schedulePrefetch(prefetch_state.memory_until - now())
            return
        end
        -- Avoid running 2 parallel giant HTTP downloads on top of an active
        -- background predecode child, and stand down when physical RAM is tight.
        if predecoder.job and (worker.job or prefetch_lane_b.job) then
            schedulePrefetch(PREFETCH_CHAIN_DELAY)
            return
        end
        local mem = Perf.memoryStatus()
        local pf_rss = Perf.budgets().prefetch_rss_kb
        if mem and (mem.avail_kb < 110 * 1024 or mem.rss_kb > pf_rss) then
            if mem.rss_kb > pf_rss then
                collectgarbage("collect")
                mem = Perf.memoryStatus()
            end
            if mem and (mem.avail_kb < 110 * 1024 or mem.rss_kb > pf_rss) then
                log("prefetch: paused under memory pressure (avail %d MB, rss %d MB)",
                    math.floor(mem.avail_kb / 1024), math.floor(mem.rss_kb / 1024))
                schedulePrefetch(2)
                return
            end
        end
        -- Use the cheap link check. isOnline() performs DNS on this UI thread;
        -- DNS for the image request itself belongs in the bounded child process.
        local NetworkMgr = require("ui/network/manager")
        if not NetworkMgr:isConnected() then
            log("prefetch: no link, staying idle")
            return
        end
        -- Circuit break in effect: leave the chain down for PREFETCH_COOLDOWN
        -- once PREFETCH_FAIL_MAX failures have landed inside one
        -- PREFETCH_FAIL_WINDOW. Retrying on every page turn against a link
        -- already known to be bad is what turned four slow requests into 91
        -- seconds of unresponsive UI in one measured session.
        if now() < prefetch_gate_until then
            schedulePrefetch(prefetch_gate_until - now())
            return
        end
        -- Avoid launching speculative work while a dialog is on top.
        local stack = UIManager._window_stack
        local top = stack and stack[#stack]
        if viewer and top and top.widget ~= viewer then
            if prefetch_deferrals < PREFETCH_DEFER_MAX then
                prefetch_deferrals = prefetch_deferrals + 1
                schedulePrefetch(PREFETCH_DEFER_DELAY)
            end
            return
        end
        prefetch_deferrals = 0
        local current = viewer._images_list_cur
        if not current then return end
        -- The window is counted in source pages, because that is the unit the
        -- cache and the fetcher work in; one screen is not. Working back from
        -- the screens the constants name: a spread is two source pages wide, so
        -- dual-page doubles the depth, while a split sheet is two screens tall,
        -- so the split halves it. Same number of screens ready either way.
        local first_page = sourceOfSlot(current) or current
        local base = first_page - 1
        local ahead, behind = PREFETCH_AHEAD, PREFETCH_BEHIND
        if dualPageOn() then
            ahead, behind = ahead * 2, behind * 2
        elseif splitActive() then
            -- Keep full 3-sheet runway ahead (bounded by 32 MiB cache) so fast
            -- spread-to-spread flipping does not starve prefetch into foreground misses.
            ahead = PREFETCH_AHEAD
            behind = math.max(1, math.ceil(behind / 2))
        end
        -- A page already on disk needs no prefetch: it will load quickly
        -- enough on demand, and re-downloading it would waste the network we
        -- are trying to spare. A page another lane is already fetching is the
        -- same case with a sharper edge: the cache entry only appears when the
        -- bytes land, so without the mark both lanes would fetch it.
        local target, blocked = Perf.prefetchTarget(cache, base, count, ahead, behind,
            prefetch_state.direction, MEM_CACHE_MAX_BYTES,
            function(index)
                return prefetch_state.inflight[index] or diskCacheHas(pageKey(index))
            end, prefetch_state.known_sizes, prefetch_state.inflight)
        if target == nil then
            local signature = string.format("%d:%d:%d:%s", base, prefetch_state.direction,
                cache_bytes, tostring(blocked))
            if blocked and prefetch_state.budget_skip ~= signature then
                log("prefetch: budget skip page %d at source %d (%d cached bytes, %d target bytes)",
                    blocked, base, cache_bytes, MEM_CACHE_MAX_BYTES)
            end
            prefetch_state.budget_skip = signature
            return
        end
        prefetch_state.budget_skip = nil
        launchPrefetchLane(lane, target)
    end

    -- Immediate single-page background prefetch kickoff invoked from loadPage
    -- right after a foreground fetch finishes, overlapping next-page Wi-Fi I/O
    -- with the upcoming synchronous ~1.4 s PNG decode on the UI thread.
    prefetch_state.kickoff = function(target)
        if closed or prefetch_state.disabled then return end
        if not target or target < 0 or target >= count then return end
        if cache[target] or prefetch_state.inflight[target] or diskCacheHas(pageKey(target)) then return end
        if now() < prefetch_gate_until then return end
        if prefetch_state.memory_until and now() < prefetch_state.memory_until then return end
        local lane = idleLane()
        if not lane then return end
        local mem = Perf.memoryStatus()
        if mem and (mem.avail_kb < 120 * 1024 or mem.rss_kb > Perf.budgets().kickoff_rss_kb) then return end
        if not require("ui/network/manager"):isConnected() then return end
        local est = (prefetch_state.known_sizes and prefetch_state.known_sizes[target]) or (2 * 1024 * 1024)
        local base = target - prefetch_state.direction
        if not Perf.rawAdmission(cache, target, est, base, MEM_CACHE_MAX_BYTES, prefetch_state.direction) then
            return
        end
        launchPrefetchLane(lane, target)
    end
    --- Called with no argument after a page turn (settle first), and with
    --- PREFETCH_CHAIN_DELAY from the chain itself (keep filling).
    ---
    --- A pending chain due no later than this request is left alone: it reads
    --- the current page when it runs, so it is already the right fetch, and
    --- unscheduling it on every turn is what starved a fast-flipping reader.
    --- Only a request that would run sooner is worth replacing.
    schedulePrefetch = function(delay)
        delay = delay or PREFETCH_DELAY
        local due = now() + delay
        -- Only a pending callback that is still in the future can be kept; a
        -- deadline left behind by a cancelled callback is stale, not pending,
        -- and treating it as pending would lock the chain down for good.
        local pending = prefetch_due
        if pending and pending > now() and pending <= due then return end
        UIManager:unschedule(prefetchNext)
        prefetch_due = due
        UIManager:scheduleIn(delay, prefetchNext)
    end

    -- Automatically resume look-ahead prefetching when Wi-Fi finishes
    -- reassociating after suspend/resume instead of waiting for a cold turn.
    viewer.onNetworkConnected = function(this)
        if not closed then
            log("prefetch: network connected, resuming look-ahead")
            prefetch_gate_until = 0
            prefetch_fail_times = {}
            schedulePrefetch(0.2)
        end
        return false
    end

    -- Re-arm the look-ahead on every page turn, including the initial one.
    local orig_switch_to_image_num = viewer.switchToImageNum
    viewer.switchToImageNum = function(this, image_num, reloading)
        local previous = sourceOfSlot((reloading and image_num or this._images_list_cur) or 1)
        local turn_started = now()
        orig_switch_to_image_num(this, image_num)
        -- Learning a single sheet on a backward turn may have collapsed its
        -- requested second slot. Retry and prefetch must follow the actual one.
        image_num = this._images_list_cur
        -- A load that had to hit the network was a prefetch miss; retry it
        -- once shortly after, in case the failure was a transient timeout.
        -- image_num is a display slot -- a spread under dual-page, half a sheet
        -- under the split -- and the caches are keyed by source page, so map
        -- across before looking anything up.
        local src = sourceOfSlot(image_num or 1)
        if not reloading and src and previous and src ~= previous then
            local direction = src > previous and 1 or -1
            if direction ~= prefetch_state.direction or math.abs(src - previous) > PREFETCH_AHEAD then
                cancelLanes()
            end
            prefetch_state.direction = direction
        end
        log("%s: source %s -> %s, prepared in %d ms", reloading and "redraw" or "turn",
            tostring(previous), tostring(src), elapsedMs(turn_started))
        local index = src and (src - 1) or -1
        if index >= 0 and last_load_failed and not retried[index]
            and not (prefetch_state.decode_failures and prefetch_state.decode_failures[index]) then
            retried[index] = true
            UIManager:scheduleIn(2.5, function()
                if closed or viewer._images_list_cur ~= image_num or not last_load_failed then return end
                log("page %d: retrying after failure", index)
                reloadCurrentPage("retry after failure")
            end)
        end
        -- The first turn of a chapter arms the look-ahead with no settle delay:
        -- the reader is about to read a page, not to flip through them, so the
        -- 0.35 s is dead time before the first prefetch forks -- measured on
        -- device, the first prefetch of a 103-page chapter only started 1 s
        -- after the first screen was ready. Later turns keep the delay, which
        -- is what stops a fast-flipping reader from forking per turn.
        turns_seen = turns_seen + 1
        -- An explicit branch, not a one-liner `and nil or 0`: `true and nil` is
        -- nil, so that idiom collapses to 0 on *every* turn and a fast-flipping
        -- reader forks a prefetch per turn -- exactly what the delay prevents.
        -- (Spelled out rather than quoted so a grep for the broken shape finds
        -- nothing in this file; test_dual_lane.py simulates the collapse.)
        if turns_seen == 1 then
            schedulePrefetch(0)
        else
            schedulePrefetch()
        end
        local next_slot = (image_num or 1) + prefetch_state.direction
        local next_src, next_half = sourceOfSlot(next_slot)
        if next_src and findStashedForSlot(next_src, next_half, isRotated()) then
            -- Next display slot is already in stash (e.g. half 2 of current
            -- spread): prescale it first on an idle CPU (~180 ms) so the very
            -- next turn hits 8 ms display, then start predecode for sheet N+1
            -- without single-core contention.
            armPrewarm(0.12)
            armPredecode(reloading and 0.45 or 0.38)
        else
            armPredecode(reloading and 0.35 or 0.12)
            armPrewarm(0.30)
        end
    end

    -- The memory cache holds plain strings, so there is nothing to free, but a
    -- queued prefetch must not outlive the viewer and touch it after it is gone.
    local orig_on_close_widget = viewer.onCloseWidget
    viewer.onCloseWidget = function(this, ...)
        closed = true
        restoreColorReagl()
        worker:close()
        prefetch_lane_b:close()
        predecoder:close()
        UIManager:unschedule(prefetchNext)
        UIManager:unschedule(predecodeNext)
        UIManager:unschedule(prewarmNext)
        dropPrescaled()
        -- Left-handed hold flips the whole screen; the file manager does not
        -- want to inherit that, so the rotation the chapter was opened in is
        -- restored when the viewer goes down. Only if it actually changed: on
        -- a fresh KOReader the screen is already upright, and setting the
        -- same mode back is harmless, but skipping the call keeps the log's
        -- setRotationMode noise out.
        if Screen:getRotationMode() ~= viewer.orig_rotation_mode then
            Screen:setRotationMode(viewer.orig_rotation_mode)
        end
        -- Read before anything is torn down: the slot-to-page mapping goes away
        -- with the viewer, and the number the catalog understands is the source
        -- page, not the slot.
        -- Successful rendering records the last source in a pair. A placeholder
        -- must not advance progress for a page that failed to load.
        local last_source = displayed_source
        cache, cache_bytes = {}, 0
        crop_cache, half_crop_cache = {}, {}
        -- The stash holds a buffer, not a box, so it has to be let go by hand
        -- rather than dropped with the two tables above.
        dropStash()
        if this._status_text then
            this._status_text:free()
            this._status_text = nil
        end
        if this._images_list_nb and this._images_list_nb <= 1 and this.progress_container then
            this.progress_container:free()
            this.progress_container = nil
        end
        -- Queue after closing; the report itself runs off the UI thread.
        -- Not guarded on `closed`: this chapter still owns its final position.
        local notify_close = on_close and not this._switching_chapter
        UIManager:scheduleIn(PROGRESS_REPORT_DELAY, function()
            reportProgress(last_source)
            if notify_close then
                worker.progress_queue:whenIdle(on_close)
            end
        end)
        return orig_on_close_widget(this, ...)
    end

    -- The stock bar offers scale / rotate / close. Add a page jump and an
    -- auto-crop toggle.
    --
    -- The "scale" and "rotate" ids have to survive: ImageViewer:update() looks
    -- them up by id and calls setText() on the result, so dropping either
    -- would crash on the very next repaint.
    local ButtonTable = require("ui/widget/buttontable")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Geom = require("ui/geometry")

    -- Long press on the page-jump key is the way to the chapters further away.
    -- A tap only ever reaches the single neighbour the boundary offer puts on
    -- screen, and there has to be some way to step two or three chapters
    -- without leaving the reader for the list. Left nil when the chapter was
    -- not opened from a list (a cover, a plain download): the chooser would
    -- have nothing to offer there, and an inert key beats an empty dialog.
    local hold_goto
    if chapter_nav then
        hold_goto = function()
            self:showChapterChooser(viewer, chapter_nav, true, true, count)
        end
    end

    -- The frontlight panel, hung on the one long press that already means "this
    -- is too dark" for gamma. Reached by broadcast rather than by calling
    -- Device:showLightDialog(), and that is the whole point of doing it this
    -- way: the widget adapts itself to the device, so this file needs no
    -- per-model branch at all. It builds the Warmth section only where the
    -- panel reports natural light, and the Configure button only on the boards
    -- that have neither a mixer nor an API (frontlightwidget.lua:65-66, 323) --
    -- so one call covers a plain white frontlight, an Aura One's R/G/B
    -- ComfortLight, and a newer mixed-light board, and a device with no
    -- frontlight never gets here in the first place.
    --
    -- `ShowFlDialog` is exactly what the stock settings menu sends
    -- (common_settings_menu_table.lua:36) instead of calling showLightDialog
    -- directly: broadcastEvent walks every window-level widget without
    -- stopping, where sendEvent only reaches the topmost one and the active
    -- ones, so anything else that cares about the frontlight still hears it.
    --
    -- Two things here are load-bearing and neither is stylistic:
    --
    --   * **The guard must be called.** Every capability flag on Device is a
    --     *function*, not a boolean -- generic/device.lua:70-71 defines
    --     `yes`/`no` as `function yes() return true end`. So
    --     `Device.hasFrontlight` without parentheses is truthy on every
    --     device ever made, and this key would open a panel whose slider
    --     moves nothing on a reader that has no light.
    --   * **The requires are in here, as locals.** streamPages sits at
    --     exactly 60 upvalues with zero headroom, and a module-level
    --     reference is what pushes it to 61 and makes the plugin vanish from
    --     every menu. A local costs nothing; see the note on toggleRotation
    --     below and NOTES 5h.
    --
    -- Left nil when there is no frontlight, matching hold_goto above: an
    -- inert key beats a control that cannot do anything.
    local hold_frontlight
    do
        local device = require("device")
        if device:hasFrontlight() then
            local Event = require("ui/event")
            hold_frontlight = function()
                UIManager:broadcastEvent(Event:new("ShowFlDialog"))
            end
        end
    end

    viewer.button_table = ButtonTable:new{
        width = viewer.width - 2 * viewer.button_padding,
        buttons = {
            {
                {
                    -- id "scale" is required by ImageViewer:update()
                    id = "scale",
                    icon = "appbar.pagefit",
                    no_vertical_sep = true,
                    callback = function()
                        viewer.scale_factor = viewer._scale_to_fit and 1 or 0
                        viewer._scale_to_fit = not viewer._scale_to_fit
                        viewer._center_x_ratio = 0.5
                        viewer._center_y_ratio = 0.5
                        viewer:update()
                    end,
                    hold_callback = function()
                        prefetch_state.color_turns = 0
                        viewer.dithered = true
                        UIManager:setDirty(nil, "full", nil, true)
                    end,
                },
                {
                    -- id "rotate" is required by ImageViewer:update()
                    id = "rotate",
                    icon = "appbar.rotation",
                    no_vertical_sep = true,
                    -- toggleRotation also turns dual-page on and off with the
                    -- rotation, so it may have to re-pair the pages and redraw.
                    -- When neither the pairing nor the crop changed, it only
                    -- re-applies the rotation to the buffer already decoded.
                    callback = toggleRotation,
                    hold_callback = showDisplayDialog,
                },
                {
                    id = "goto",
                    icon = "appbar.navigation",
                    no_vertical_sep = true,
                    -- Both numbers are read at tap time: the split learns what
                    -- each sheet holds as it reads, so where the reader is moves
                    -- during a chapter even though the total does not.
                    callback = function()
                        OPDSPSE:jumpToPage(viewer, count, currentSourcePage(), firstSlotOfSource)
                    end,
                    hold_callback = hold_goto,
                },
                {
                    id = "crop",
                    icon = "appbar.crop",
                    no_vertical_sep = true,
                    -- The checkmark is gone along with the text. Button paints
                    -- a ✓ by appending to its text and refreshing the label
                    -- with setText(), and an icon button's label is an
                    -- IconWidget, which has no setText -- keeping the
                    -- checked_func would crash on the very tap that toggles it.
                    callback = function()
                        G_reader_settings:flipNilOrFalse(AUTOCROP_KEY)
                        -- the setting changed, so measure again
                        crop_cache, half_crop_cache = {}, {}
                        -- Same reason, and one stronger: the stash is not a box
                        -- but a finished picture cut to the old box. Keeping it
                        -- would show the reader the crop they just turned off.
                        dropStash()
                        -- reloadCurrentPage goes through switchToImageNum, which
                        -- ends in update(); a second update() here would free
                        -- the widget it just built and resample the same buffer
                        -- again, plus one more full-screen refresh. The tick in
                        -- this button's own checkbox is repainted by the tap.
                        reloadCurrentPage("auto-crop")
                    end,
                },
                {
                    id = "darken",
                    icon = "appbar.contrast",
                    no_vertical_sep = true,
                    callback = function()
                        -- Color screens combine Tone (gamma) and Color Saturation (k)
                        -- side-by-side in one native DoubleSpinWidget so readers can
                        -- boost Kaleido 3 vibrancy in 0.1 steps from 1.0 without adding
                        -- a toolbar button. Monochrome screens keep the original SpinWidget.
                        if Device:hasColorScreen() then
                            local DoubleSpinWidget = require("ui/widget/doublespinwidget")
                            local before_g = gammaValue()
                            local before_s = satValue()
                            local function round1(v, lo, hi, def)
                                local n = tonumber(v) or def
                                n = math.floor(n * 10 + 0.5) / 10
                                if n < lo then n = lo elseif n > hi then n = hi end
                                return n
                            end
                            UIManager:show(DoubleSpinWidget:new{
                                title_text = L("Tone & Color", "明暗与色彩"),
                                left_text = L("Tone", "明暗"),
                                left_value = before_g,
                                left_min = 0.5,
                                left_max = 10.0,
                                left_step = 0.1,
                                left_hold_step = 1.0,
                                left_precision = "%.1f",
                                right_text = L("Saturation", "饱和度"),
                                right_value = before_s,
                                right_min = 1.0,
                                right_max = 2.5,
                                right_step = 0.1,
                                right_hold_step = 0.5,
                                right_precision = "%.1f",
                                extra_text = "\u{f021} 1.0 / 1.0",
                                extra_callback = function()
                                    G_reader_settings:saveSetting(DARKEN_KEY, DARKEN_DEFAULT)
                                    G_reader_settings:saveSetting("opdsforcomic_saturation", 1.0)
                                end,
                                callback = function(left_val, right_val)
                                    G_reader_settings:saveSetting(DARKEN_KEY, round1(left_val, 0.5, 10.0, DARKEN_DEFAULT))
                                    G_reader_settings:saveSetting("opdsforcomic_saturation", round1(right_val, 1.0, 2.5, 1.0))
                                end,
                                close_callback = function()
                                    local after_g = gammaValue()
                                    local after_s = satValue()
                                    log("tone: gamma %.1f, sat %.1f", after_g, after_s)
                                    if math.abs(after_g - before_g) < 1e-3 and math.abs(after_s - before_s) < 1e-3 then
                                        return
                                    end
                                    dropStash()
                                    predecoder:dropAll()
                                    prefetch_state.force_color_repaint = true
                                    reloadCurrentPage("darken")
                                end,
                            })
                            return
                        end
                        -- Re-renders the current page on close only, not per
                        -- tick: a tick is a ~1.3 s decode-and-crop, far too slow
                        -- to sit inside the widget's feedback loop. The number
                        -- in the middle is the feedback.
                        local SpinWidget = require("ui/widget/spinwidget")
                        -- What the page underneath was drawn with. Closing
                        -- without moving the control is a common way out of this
                        -- dialog, and it used to buy a full decode to redraw a
                        -- page that was already right -- three times in one
                        -- measured session. Compared against the saved setting
                        -- rather than the widget's own number, because the
                        -- setting is what reaches the renderer.
                        local before = gammaValue()
                        UIManager:show(SpinWidget:new{
                            title_text = L("Tone", "明暗"),
                            -- A value_table, not a range: the ladder carries two
                            -- resolutions and one value_step cannot express both.
                            -- The entries are what gets printed, which is also
                            -- why they are strings -- "1.0" has to stay "1.0".
                            value_table = TONE_LEVELS,
                            value_index = toneIndex(gammaValue()),
                            value_hold_step = 4, -- one hold crosses the bright side
                            -- Deliberately not SpinWidget's own default_value
                            -- button: with a value_table that button sets only
                            -- value_index, while the picker prints and reports
                            -- self.value -- so it would save the old gamma from
                            -- under a label reading "Default value: 1.0". This
                            -- one writes the setting itself; the close callback
                            -- below is what re-renders.
                            extra_text = "\u{f021} 1.0",
                            extra_callback = function()
                                G_reader_settings:saveSetting(DARKEN_KEY, DARKEN_DEFAULT)
                            end,
                            callback = function(spin)
                                G_reader_settings:saveSetting(DARKEN_KEY, tonumber(spin.value))
                            end,
                            close_callback = function()
                                -- The gamma actually in force, stated here rather
                                -- than only inside the render pass: at 1.0 that
                                -- pass is skipped and logs nothing at all, so a
                                -- log without this line cannot tell "the control
                                -- was left alone" from "the new value never
                                -- reached the renderer".
                                local after = gammaValue()
                                log("tone: %.1f", after)
                                if after == before then return end
                                -- Finished pictures carry the old curve. The crop
                                -- boxes do not: they are measured on untoned
                                -- pixels now, so re-measuring them here would
                                -- only spend that time a second time.
                                dropStash()
                                predecoder:dropAll()
                                reloadCurrentPage("darken")
                            end,
                        })
                    end,
                    -- Same button, the other kind of "make it brighter": the tap
                    -- stays on the picture's own gamma, the long press opens the
                    -- device's light. Keeps the rule the other two long presses
                    -- already follow -- a hold is the finer layer of the same
                    -- category (rotate -> display panel, go to -> chapter list).
                    hold_callback = hold_frontlight,
                },
                {
                    id = "close",
                    icon = "close",
                    no_vertical_sep = true,
                    callback = function() viewer:onClose() end,
                    hold_callback = chapter_nav and function()
                        if chapter_nav.show_list then chapter_nav.show_list() end
                        viewer:onClose()
                    end or nil,
                },
            },
        },
        zero_sep = true,
        show_parent = viewer,
    }

    local function syncToolbarState()
        local button_table = viewer.button_table
        if not button_table then return end
        local function set(id, active)
            local btn = button_table:getButtonById(id)
            if btn then
                self:attachUnderlineIndicator(btn)
                btn.frame.invert = false
                btn._opds_active = active and true or false
            end
        end
        set("scale", not viewer._scale_to_fit)
        set("rotate", viewer.rotated and true or false)
        set("crop", G_reader_settings:isTrue(AUTOCROP_KEY))
        set("darken", gammaValue() ~= DARKEN_DEFAULT or satValue() ~= 1.0)
    end
    syncToolbarState()

    local status_text
    local formatStatus
    do
        local TextWidget = require("ui/widget/textwidget")
        local VerticalGroup = require("ui/widget/verticalgroup")
        local InputContainer = require("ui/widget/container/inputcontainer")
        local GestureRange = require("ui/gesturerange")
        local Font = require("ui/font")
        local Size = require("ui/size")
        formatStatus = function()
            return string.format("%d / %d", currentSourcePage() or 1, count)
        end
        local function formatPageStatsDialog()
            local cur = currentSourcePage() or 1
            local st = prefetch_state.page_stats
            local lines = {
                L(string.format("Page %d / %d", cur, count),
                    string.format("第 %d / %d 页", cur, count)),
            }
            if st and st.src == cur then
                local function fmtMs(ms)
                    if not ms then return "-" end
                    if ms >= 1000 then return string.format("%.2f s", ms / 1000) end
                    return string.format("%d ms", ms)
                end
                local src_label = st.source == "stash" and L("Decoded stash", "已解码缓存")
                    or st.source == "join" and L("Prefetch join", "后台预取接力")
                    or st.source == "disk" and L("Disk cache", "磁盘缓存")
                    or st.source == "net" and L("Network fetch", "网络拉取")
                    or L("Memory raw", "内存原图解码")
                local fmt_tag = ""
                if Device:hasColorScreen() and st.bb_type ~= nil then
                    local BB_mod = require("ffi/blitbuffer")
                    local fn = st.bb_type == BB_mod.TYPE_BBRGB24 and "RGB24"
                        or st.bb_type == BB_mod.TYPE_BBRGB32 and "RGB32"
                        or st.bb_type == BB_mod.TYPE_BB8 and "BB8"
                        or ("T" .. tostring(st.bb_type))
                    fmt_tag = " (" .. fn .. ")"
                end
                lines[#lines + 1] = L(
                    string.format("Size: %d x %d%s", st.w or 0, st.h or 0, fmt_tag),
                    string.format("分辨率：%d × %d%s", st.w or 0, st.h or 0, fmt_tag))
                lines[#lines + 1] = L(
                    string.format("Load: %s (%s)", src_label, fmtMs(st.prep_ms)),
                    string.format("加载：%s（%s）", src_label, fmtMs(st.prep_ms)))
                if st.display_ms ~= nil then
                    local disp_label = st.prescaled and L("Prescaled hit", "预缩放命中")
                        or st.scaled and L("Live scale", "实时缩放")
                        or L("1:1 native", "原图直出")
                    lines[#lines + 1] = L(
                        string.format("Render: %s (%s)", disp_label, fmtMs(st.display_ms)),
                        string.format("渲染：%s（%s）", disp_label, fmtMs(st.display_ms)))
                end
            end
            lines[#lines + 1] = L(
                string.format("Cache: prescaled %d/%d, raw %.1f MB",
                    #prescaled_cache, PRESCALED_MAX_SLOTS, cache_bytes / (1024 * 1024)),
                string.format("缓存：预缩放 %d/%d · 原图 %.1f MB",
                    #prescaled_cache, PRESCALED_MAX_SLOTS, cache_bytes / (1024 * 1024)))
            local mem = Perf.memoryStatus()
            if mem then
                lines[#lines + 1] = L(
                    string.format("RAM: RSS %d MB / Avail %d MB",
                        math.floor(mem.rss_kb / 1024), math.floor(mem.avail_kb / 1024)),
                    string.format("内存：已用 %d MB / 可用 %d MB",
                        math.floor(mem.rss_kb / 1024), math.floor(mem.avail_kb / 1024)))
            end
            if Device:hasColorScreen() then
                local cm = colorRefreshMode()
                local regal_tag = (type(Screen.waveform_color_reagl) == "number"
                    and type(Screen.waveform_reagl) == "number")
                    and ((Screen.CFA_PROCESSING_FLAG and Screen.CFA_PROCESSING_FLAG ~= 0)
                        and L("Regal (GLR16+Dither+G2)", "均衡 (GLR16+抖动+G2)")
                        or L("Regal (GLR16+Dither)", "均衡 (GLR16+抖动)"))
                    or L("Regal (GLR16)", "均衡 (GLR16)")
                local cm_label = cm == "full" and L("Every page (GCC16)", "每页全刷 (GCC16)")
                    or cm == "regal" and regal_tag
                    or cm == "5p" and L("Every 5p (AUTO+GCC16)", "每5页全刷 (AUTO+GCC16)")
                    or L("Every 3p (AUTO+GCC16)", "每3页全刷 (AUTO+GCC16)")
                local sv = satValue()
                local sat_suffix = ""
                if sv ~= 1.0 then
                    local lt = self._last_tone
                    local tag = (lt and lt.ok == false) and " (!)" or ""
                    sat_suffix = L(string.format(" | Sat %.1fx%s", sv, tag),
                        string.format(" · 饱和度 %.1f×%s", sv, tag))
                end
                lines[#lines + 1] = L(
                    "Color: " .. cm_label .. sat_suffix,
                    "彩屏：" .. cm_label .. sat_suffix)
            end
            return table.concat(lines, "\n")
        end
        status_text = TextWidget:new{
            text = formatStatus(),
            face = Font:getFace("smallinfofont"),
            max_width = viewer.width - 2 * viewer.button_padding,
        }
        viewer._status_text = status_text
        local status_holder = InputContainer:new{
            CenterContainer:new{
                dimen = Geom:new{
                    w = viewer.width,
                    h = status_text:getSize().h + 2 * Size.padding.default,
                },
                status_text,
            },
        }
        status_holder.ges_events = {
            HoldPageStatus = {
                GestureRange:new{
                    ges = "hold",
                    range = function()
                        return (viewer.buttons_visible and status_holder.dimen)
                            or Geom:new{ x = 0, y = 0, w = 0, h = 0 }
                    end,
                },
            },
        }
        status_holder.onHoldPageStatus = function()
            UIManager:show(InfoMessage:new{
                text = formatPageStatsDialog(),
                show_icon = false,
            })
            return true
        end
        viewer.button_container = VerticalGroup:new{
            align = "center",
            status_holder,
            CenterContainer:new{
                dimen = Geom:new{
                    w = viewer.width,
                    h = viewer.button_table:getSize().h,
                },
                viewer.button_table,
            },
        }
    end

    -- ImageViewer:update() relabels the scale/rotate buttons via setText(),
    -- which on these icon-carrying buttons would rebuild them as text buttons
    -- (setText calls init() and swaps the label widget). The relabel exists to
    -- flip a textual label the icons have replaced, so it is swallowed; the ids
    -- themselves are still required by update(), and the wrapper keeps them.
    for _, btn_id in ipairs({ "scale", "rotate" }) do
        local btn = viewer.button_table:getButtonById(btn_id)
        if btn_id == "scale" then
            function btn:setText()
                status_text:setText(formatStatus())
                syncToolbarState()
            end
        else
            function btn:setText() end
        end
    end

    -- Nothing to re-render: the rotation the constructor wanted was dropped
    -- above before the image widget was built, so what it painted is already
    -- the upright screen. This used to be a branch that reloaded the page
    -- whenever the constructor had rotated it -- which on a two-page scan was
    -- every entry, one full decode of the sheet, for a screen that was wrong
    -- anyway.
    -- Refresh the progress bar and replaced controls using the decoded image.
    viewer:update()
    UIManager:show(viewer)
    if continue then
        self:jumpToPage(viewer, count, currentSourcePage(), firstSlotOfSource)
    else
        -- No second render; the wrapper still arms prefetch and failure retry.
        viewer:switchToImageNum(initial_slot)
    end

    -- Where the reader landed. Recorded after the jump above, so the close-time
    -- report can tell a chapter that was read from one that was merely opened
    -- and closed -- and never moves the catalog's position backwards because of
    -- the latter. See reportProgress.
    initial_source = displayed_source or currentSourcePage()
    -- The pair, not the conversion: the index as the catalog stored it and the
    -- source page the reader actually landed on. Logging both keeps the
    -- off-by-one auditable from the log alone -- `resume index 20` next to
    -- `landed on source page 21` -- without restating the `+ 1` above in a
    -- second place. Two copies of a conversion is what let the two sides drift
    -- apart in the first place.
    log("resume: catalog index %s, landed on source page %d",
        tostring(last_page_read), initial_source)

    -- Trim the disk cache once the viewer is up, so opening a chapter never
    -- waits on a directory walk.
    UIManager:scheduleIn(5, function()
        if closed then return end
        diskCacheEvict()
    end)
end

--- Shows a page number dialog for page streaming.
---
--- The numbers are source pages, the ones the catalog shows, whatever the
--- display mode happens to be. Counting screens instead would have the reader
--- converting in their head to answer "which page am I on": a spread would be
--- two of them under dual-page and one sheet would be two more under the split,
--- so the same book would report three different totals. `to_slot` maps the
--- answer onto whatever the viewer is counting; it is handed in rather than
--- recomputed here because the mapping lives in streamPages.
function OPDSPSE:jumpToPage(viewer, count, current_source, to_slot)
    local total = count
    local current = current_source or 1
    local input_dialog
    input_dialog = InputDialog:new{
        title = T(L("Page %1 of %2", "第 %1 页，共 %2 页"), current, total),
        input = tostring(current),
        input_type = "number",
        input_hint = "(" .. "1 - " .. total .. ")",
        buttons = {
            {
                {
                    icon = "chevron.first",
                    no_vertical_sep = true,
                    callback = function()
                        UIManager:close(input_dialog)
                        viewer:switchToImageNum(to_slot and to_slot(1) or 1)
                    end,
                },
                {
                    icon = "chevron.last",
                    no_vertical_sep = true,
                    callback = function()
                        UIManager:close(input_dialog)
                        viewer:switchToImageNum(to_slot and to_slot(total) or total)
                    end,
                },
                {
                    icon = "close",
                    id = "close",
                    no_vertical_sep = true,
                    callback = function()
                        UIManager:close(input_dialog)
                    end,
                },
                {
                    icon = "check",
                    no_vertical_sep = true,
                    is_enter_default = true,
                    callback = function()
                        local page_num = input_dialog:getInputValue()
                        if page_num then
                            UIManager:close(input_dialog)
                            -- floor before the clamp: input_type="number" hands
                            -- back tonumber(text), so a reader who types "12.5"
                            -- gets a fractional page. firstSlotOfSource() counts
                            -- with an integer loop, and a fraction steps through
                            -- it zero times -- the jump would land somewhere
                            -- else entirely, without a word about it.
                            local target = math.floor(math.min(math.max(1, page_num), total))
                            viewer:switchToImageNum(to_slot and to_slot(target) or target)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(input_dialog)
    input_dialog:onShowKeyboard()
end

--- The chapter number a title starts with, or nil.
---
--- Tolerant of a prefix, because Suwayomi puts a read/unread marker in front of
--- the name ("⌛  11 - 刃牙 Vol.11"). Anchored on the dash that follows the
--- number, and the anchor is the whole point: without it a series name carrying
--- a volume range would parse as a chapter number. The History feed's titles are
--- "⌛  [板垣恵介][刃牙 完全版][Vol.01-Vol.24][完结][bili]: 10 - …", where the
--- first digits in the string are the "01" of "Vol.01".
local function chapterNumberIn(title)
    if type(title) ~= "string" then return nil end
    local digits = title:match("^[^%d]*(%d+)%s*%-")
    return digits and tonumber(digits) or nil
end

--- Whether the chapter named by `other_title` comes before the one named by
--- `here_title`. Returns nil when the titles do not say.
---
--- Asked one neighbour at a time, so the answer does not depend on which way the
--- list runs -- a Suwayomi feed may hand its chapters over newest first, and then
--- the entry before this one in the list is the *later* chapter, which is the
--- reader's "前一张并不是上一张". Comparing each neighbour with the chapter in
--- between also still works at the ends of a series, where only one neighbour
--- exists to ask.
---
--- Equal numbers return nil on purpose. A title that carries digits which are
--- not its chapter number -- the History feed's "[Vol.01-Vol.24][完结][bili]: 10
--- - …" parses as 1 on every row of that series -- would answer "earlier" for
--- both neighbours at once. Refusing to answer leaves the caller on list order,
--- which is at least the order the reader saw.
local function isEarlierChapter(here_title, other_title)
    local here, other = chapterNumberIn(here_title), chapterNumberIn(other_title)
    if not here or not other or here == other then return nil end
    return other < here
end

--- Offers the chapters next to the one on screen.
---
--- `wide` is the long press on the page-jump button: the chapters on either side
--- of the current one, in list order, with the current one marked. List order on
--- purpose -- it is the order of the chapter list the reader picked this one
--- from, so it is the order they already recognise, and they scan it the same
--- way they scanned that list.
---
--- The narrow shape is a turn that could not move, and it offers just the two
--- neighbours, ordered by the direction of the turn: ask to go forward and the
--- forward chapter is listed first. Which of the two is the earlier chapter is
--- decided by their own numbers where they say -- see isEarlierChapter -- rather
--- than by list position, because that is exactly the case this dialog exists
--- for.
---
--- `total` is logged rather than shown. It is what lets a device log tell this
--- dialog apart from an offer made at another boundary.
function OPDSPSE:showChapterChooser(viewer, nav, forward, wide, total)
    -- No nav means the chapter was not opened from a list -- a single cover, a
    -- plain download -- and there is nothing to offer. Checked here as well as
    -- in the boundary callback so that neither of them has to be the only thing
    -- standing between a nil and an index into it.
    if not nav then return end
    if nav.ensure_neighbors then nav.ensure_neighbors(wide and 5 or 1) end
    local chapters, index = nav.chapters, nav.index
    if type(chapters) ~= "table" or not index then return end

    local function nameOf(entry)
        local text = entry and (entry.title or entry.text)
        return type(text) == "string" and text or "?"
    end

    -- Walks the chapter list outwards from where the reader is. Counts chapters
    -- and not entries: navigation rows a feed may have interleaved with its
    -- chapters are filtered out before the list gets here.
    local function nearby(dir, want)
        local found, i = {}, index + dir
        while #found < want and i >= 1 and i <= #chapters do
            table.insert(found, chapters[i])
            i = i + dir
        end
        return found
    end

    local span = wide and 5 or 1
    local before, after = nearby(-1, span), nearby(1, span)
    local back, on_ward = before[1], after[1]

    if not back and not on_ward then
        UIManager:show(InfoMessage:new{
            text = L("No other chapters in this list.", "这个列表里没有其它章节。"),
        })
        return
    end

    if not wide then
        -- A short window, on the two sides reachable by accident or by asking
        -- for something that is not there. Back off the first page is one turn
        -- away from ordinary reading, and a reader working backwards through a
        -- chapter arrives at it with the finger still moving. The same window
        -- covers "there is nothing that way", or the last chapter of a series
        -- would re-open a dialog whose only real answer is Cancel on every turn.
        local nothing_that_way = forward and not on_ward or (not forward and not back)
        if not forward or nothing_that_way then
            local now = os.time()
            if nav.offered_at and now - nav.offered_at < 3 then return end
            nav.offered_at = now
        end
    end

    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog

    --- Opens `entry` in place of the chapter on screen.
    ---
    --- The viewer goes down first, and it has to: its onCloseWidget is what
    --- reports the position back to the catalog and lets go of the cache, the
    --- crop boxes and the stash, and it is bound to the viewer being replaced.
    --- Leaving it open would strand that work on a widget nothing will ever close
    --- again. The report it schedules cannot land on the wrong chapter either --
    --- reportProgress closes over the stream URL of the chapter it was built for.
    local function goTo(entry)
        UIManager:close(dialog)
        viewer._switching_chapter = true
        viewer:onClose()
        nav.open(entry)
    end

    --- Closes without changing the chapter.
    ---
    --- The repaint is not cosmetic. The dialog covered the page, this device runs
    --- with full_refresh_count = 0 and the viewer has no title bar, so nothing
    --- else would ever repaint that area and the reader would go on reading
    --- through the shape of the dialog they just dismissed. "ui" is the mode a
    --- page turn uses here, so it costs what turning a page costs and asks for no
    --- flash the reader has not asked for -- a long press is still the way to a
    --- real clean.
    local function dismiss()
        UIManager:close(dialog)
        UIManager:setDirty(viewer, "ui", dialog.movable and dialog.movable.dimen)
    end

    local function chapterRow(entry)
        return {
            -- Long names are the norm here ("186 - [天王寺大×郷力也][ミナミの帝王
            -- 南之帝王][hugo2233机翻]_Vol.186_tinypic"), and the name is the
            -- entire point of the row, so truncating it would defeat the dialog.
            -- This lets Button shrink the font and fall back to two wrapped lines
            -- instead of cutting the name off.
            avoid_text_truncation = true,
            align = "left",
            text = nameOf(entry),
            callback = function() goTo(entry) end,
        }
    end

    local rows = {}

    if not wide then
        -- Direction first. The two entries are ordered by the turn the reader
        -- made; which of them is the *earlier* chapter is asked of their own
        -- numbers, and list position is the fallback where the titles are silent
        -- -- including at the ends of a series, where there is only one.
        local here = nameOf(chapters[index])
        local back_is_earlier = isEarlierChapter(here, nameOf(back))
        if back_is_earlier == nil then
            -- Nothing readable on that side. The other neighbour's answer is
            -- about itself, so it settles this one by being its opposite: if the
            -- only neighbour on offer is the earlier chapter, the missing one
            -- would have been the later. Where neither can be read -- or there is
            -- no other neighbour either -- list order is the only guess left.
            --
            -- Written out rather than as `x and false or true`, which reads like
            -- "the opposite of x" and is not: it collapses to `true` whatever x
            -- is, because `true and false` is false and `nil and false` is nil,
            -- and both fall through to the `or true`. That dead branch is exactly
            -- the case at the end of a list running newest-first.
            local next_is_earlier = isEarlierChapter(here, nameOf(on_ward))
            if next_is_earlier ~= nil then
                back_is_earlier = not next_is_earlier
            else
                back_is_earlier = true
            end
        end
        local earlier, later = back, on_ward
        if not back_is_earlier then
            earlier, later = on_ward, back
        end
        -- The label travels with the chapter's role, not with its position in
        -- this dialog. At the first chapter of a series the only neighbour is
        -- the *next* one, and a label taken from the row's slot would call it
        -- "上一章" -- offering the reader the wrong chapter under a name they
        -- have no reason to doubt.
        local ordered
        if forward then
            ordered = { { later, "\u{25B6}" }, { earlier, "\u{25C0}" } }
        else
            ordered = { { earlier, "\u{25C0}" }, { later, "\u{25B6}" } }
        end
        for _, pair in ipairs(ordered) do
            -- Always two pairs, but the entry inside one of them is nil at the
            -- first and last chapters of a series. That side is skipped rather
            -- than offered as a row with no chapter behind it -- and the row
            -- would be tappable, since only the anchor is disabled.
            if pair[1] then
                local row = chapterRow(pair[1])
                -- One line, not two, because Button's label is a single-line
                -- TextWidget: a newline in `text` does not break the line, it
                -- just puts an unmatched glyph in it.
                row.text = pair[2] .. " " .. row.text
                table.insert(rows, { row })
            end
        end
        local bottom = {
            {
                icon = "appbar.menu",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    self:showChapterChooser(viewer, nav, forward, true, total)
                end,
            },
        }
        if forward and not later then
            table.insert(bottom, {
                icon = "appbar.filebrowser",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    if nav.show_list then nav.show_list() end
                    viewer:onClose()
                end,
            })
        end
        table.insert(bottom, { icon = "close", no_vertical_sep = true, callback = dismiss })
        table.insert(rows, bottom)
    else
        for i = #before, 1, -1 do
            table.insert(rows, { chapterRow(before[i]) })
        end
        table.insert(rows, { {
            -- The anchor the rest of the list is read around. Not tappable:
            -- re-opening the chapter already on screen would close the viewer and
            -- re-fetch what is decoded in front of the reader.
            text = "\u{25CF} " .. nameOf(chapters[index]),
            avoid_text_truncation = true,
            align = "left",
            enabled = false,
        } })
        for _, entry in ipairs(after) do
            table.insert(rows, { chapterRow(entry) })
        end
        table.insert(rows, {
            {
                icon = "appbar.filebrowser",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    if nav.show_list then nav.show_list() end
                    viewer:onClose()
                end,
            },
            { icon = "close", no_vertical_sep = true, callback = dismiss },
        })
    end

    dialog = ButtonDialog:new{
        title = wide and L("Chapters", "章节")
            or (forward and L("End of chapter", "本章结束") or L("Start of chapter", "本章开头")),
        title_align = "center",
        use_info_style = false,
        width_factor = 0.84,
        buttons = rows,
    }
    log("chapter chooser: %s, %d row(s), %d pages in this one",
        wide and "wide" or (forward and "forward" or "back"), #rows, total or 0)
    UIManager:show(dialog)
end

return OPDSPSE
