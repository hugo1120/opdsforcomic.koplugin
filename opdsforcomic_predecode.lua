-- Low-priority background subprocess pre-decoder for oversized comic sheets.
-- Runs Image.decode + grayscale in a forked child (nice +10 on Linux) so the
-- temporary 50-60 MiB full-sheet inflate never fragments the parent heap, and
-- streams the compact downscaled BlitBuffer back through an anonymous unlinked
-- /tmp tmpfs file (~15-30 ms for 7 MiB vs ~1.8 s over a 64 KiB pipe).
-- When the reader turns onto the page currently being pre-decoded, take()
-- promotes the child's priority and joins it instead of discarding its work.
local Predecode = {}
Predecode.__index = Predecode

local live = setmetatable({}, { __mode = "k" })
local DEFAULT_MAX_BYTES = 10 * 1024 * 1024
local DEFAULT_READY_SLOTS = 2
local DEFAULT_READY_MAX_BYTES = 16 * 1024 * 1024
local DEFAULT_TIMEOUT = 25
local JOIN_MAX_WAIT = 12
local xfer_seq = 0

local function failureText(reason)
    return tostring(reason or "predecode failed"):gsub("[\r\n]", " "):sub(1, 240)
end

-- A split-budget decode (up to 2x OUTPUT_BYTES = ~6.95 Mpx) has strictly more
-- detail than a non-split decode (~3.48 Mpx), so it also satisfies a rotated or
-- non-split request without killing/restarting the background child.
local function splitSatisfies(have_split, want_split)
    return have_split == want_split or (not want_split and have_split == true)
end

-- A predecoded buffer toned with `have_gamma` satisfies `want_gamma` when:
--   * both match (exact hit, 0 ms UI darken), OR
--   * `have_gamma` is untoned (1.0 / nil), since renderSlot can apply gamma in
--     ~30 ms via LUT instead of throwing away a 350 ms background decode.
-- A buffer already darkened with a DIFFERENT gamma cannot be un-darkened.
local function gammaSatisfies(have_gamma, want_gamma)
    local hg = tonumber(have_gamma) or 1.0
    local wg = tonumber(want_gamma) or 1.0
    if math.abs(hg - wg) < 1e-3 then return true end
    return math.abs(hg - 1.0) < 1e-3
end

-- Combined gamma + saturation match: an exact (gamma, sat) hit skips UI toning
-- completely; a completely untoned (1.0, 1.0) buffer satisfies any request so
-- renderSlot can run one fused pass instead of re-decoding. A buffer already
-- toned with a different gamma or saturation cannot be safely re-toned.
local function toneSatisfies(have_gamma, want_gamma, have_sat, want_sat)
    local hg = tonumber(have_gamma) or 1.0
    local wg = tonumber(want_gamma) or 1.0
    local hs = tonumber(have_sat) or 1.0
    local ws = tonumber(want_sat) or 1.0
    if math.abs(hg - wg) < 1e-3 and math.abs(hs - ws) < 1e-3 then return true end
    return gammaSatisfies(hg, 1.0) and math.abs(hs - 1.0) < 1e-3
end

local function ensurePosixCdefs(ffi, C)
    if not pcall(function() return C.prctl end) then
        pcall(ffi.cdef, "int prctl(int option, ...);")
    end
    if not pcall(function() return C.setpriority end) then
        pcall(ffi.cdef, "int setpriority(int which, unsigned int who, int prio);")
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

-- Opens an anonymous tmpfs file in /tmp and unlinks it BEFORE fork() so the
-- kernel reclaims all pages automatically even on SIGKILL or crash.
local function openAnonTmp(ffi, C, prefix)
    if ffi.os ~= "Linux" then return nil end
    xfer_seq = xfer_seq + 1
    local path = string.format("/tmp/%s_%d_%d", prefix, tonumber(C.getpid()), xfer_seq)
    -- O_RDWR (2) | O_CREAT (64) | O_EXCL (128) = 194 on Linux; mode 0600 = 384.
    local fd = C.open(path, 194, 384)
    if fd < 0 then return nil end
    os.remove(path)
    return fd
end

local function writeFdPtr(ffi, C, fd, ptr, len)
    local offset = 0
    while offset < len do
        local n = tonumber(C.write(fd, ptr + offset, len - offset))
        if n > 0 then offset = offset + n
        elseif n < 0 and ffi.errno() == 4 then -- EINTR
        else return false end
    end
    return true
end

local function readXferBB(ffi, C, BB, fd, parsed)
    if tonumber(C.lseek(fd, 0, 0)) ~= 0 then return nil, "xfer seek failed" end
    local ok_bb, bb = pcall(BB.new, parsed.w, parsed.h, parsed.bb_type)
    if not ok_bb or not bb then return nil, "parent bb alloc failed" end
    if tonumber(bb.stride) ~= parsed.stride then
        bb:free()
        return nil, "stride mismatch"
    end
    local dst_ptr = ffi.cast("uint8_t*", bb.data)
    local offset, expected = 0, parsed.expected
    while offset < expected do
        local n = tonumber(C.read(fd, dst_ptr + offset, expected - offset))
        if n > 0 then offset = offset + n
        elseif n < 0 and ffi.errno() == 4 then -- EINTR
        else
            bb:free()
            return nil, "xfer short read"
        end
    end
    return bb
end

function Predecode:new(options)
    local inst = setmetatable({
        options = options or {},
        ready = nil,
        ready_list = {},
        job = nil,
        closed = false,
    }, self)
    live[inst] = true
    return inst
end

function Predecode:_reap(job)
    local ffiutil = require("ffi/util")
    local UI = require("ui/uimanager")
    local function collect()
        if not ffiutil.isSubProcessDone(job.pid) then
            UI:scheduleIn(0.2, collect)
        elseif job.standby then
            job.standby = false
            UI:allowStandby()
        end
    end
    collect()
end

function Predecode:cancel()
    local job = self.job
    if not job then return end
    self.job = nil
    local UI = require("ui/uimanager")
    local ffiutil = require("ffi/util")
    local C = require("ffi").C
    UI:unschedule(job.poll)
    if job.fd then C.close(job.fd); job.fd = nil end
    if job.xfer_fd then
        if job.completed then pcall(C.ftruncate, job.xfer_fd, 0) end
        C.close(job.xfer_fd)
        job.xfer_fd = nil
    end
    if job.bb then job.bb:free(); job.bb = nil end
    if not job.reaped and not ffiutil.isSubProcessDone(job.pid) then
        if not job.completed then
            C.kill(job.pid, 9)
        end
        self:_reap(job)
    elseif job.standby then
        job.standby = false
        UI:allowStandby()
    end
end

local function entryBytes(entry)
    if not entry or not entry.bb then return 0 end
    local stride, h = tonumber(entry.bb.stride) or 0, tonumber(entry.bb.h) or 0
    return stride * h
end

function Predecode:_syncLegacyReady()
    self.ready = self.ready_list[1]
end

function Predecode:_storeReady(index, ws, bb, gamma, sat)
    local list = self.ready_list
    for i = #list, 1, -1 do
        if list[i].index == index then
            if list[i].bb and list[i].bb ~= bb then list[i].bb:free() end
            table.remove(list, i)
        end
    end
    table.insert(list, 1, {
        index = index,
        want_split = ws,
        bb = bb,
        gamma = tonumber(gamma) or 1.0,
        sat = tonumber(sat) or 1.0,
    })
    local max_slots = (self.options and self.options.ready_slots) or DEFAULT_READY_SLOTS
    local max_total = (self.options and self.options.ready_max_bytes) or DEFAULT_READY_MAX_BYTES
    local total = 0
    for i = 1, #list do total = total + entryBytes(list[i]) end
    while #list > 1 and (#list > max_slots or total > max_total) do
        local old = table.remove(list)
        total = total - entryBytes(old)
        if old and old.bb then old.bb:free() end
    end
    self:_syncLegacyReady()
end

function Predecode:dropReady()
    local list = self.ready_list
    local seen = {}
    for i = #list, 1, -1 do
        local entry = list[i]
        if entry and entry.bb and not seen[entry.bb] then
            seen[entry.bb] = true
            entry.bb:free()
        end
        list[i] = nil
    end
    if self.ready and self.ready.bb and not seen[self.ready.bb] then
        self.ready.bb:free()
    end
    self.ready = nil
end

function Predecode:dropAll()
    self:cancel()
    self:dropReady()
end

function Predecode:close()
    self.closed = true
    self:dropAll()
    live[self] = nil
end

function Predecode.closeAll()
    for inst in pairs(live) do inst:close() end
end

function Predecode:matches(index, want_split, want_gamma, want_sat)
    local ws = want_split and true or false
    local list = self.ready_list
    for i = 1, #list do
        local e = list[i]
        if e.index == index and splitSatisfies(e.want_split, ws)
            and toneSatisfies(e.gamma, want_gamma, e.sat, want_sat) then
            return true, "ready"
        end
    end
    if self.ready and self.ready.index == index and splitSatisfies(self.ready.want_split, ws)
        and toneSatisfies(self.ready.gamma, want_gamma, self.ready.sat, want_sat) then
        return true, "ready"
    end
    if self.job and self.job.index == index and splitSatisfies(self.job.want_split, ws)
        and toneSatisfies(self.job.gamma, want_gamma, self.job.sat, want_sat) then
        return true, "inflight"
    end
    return false
end

--- Parses the child protocol header line. Exposed for unit testing.
--- "S" = BlitBuffer written to anonymous /tmp tmpfs fd; "B" = inline over pipe;
--- "E" = error message over pipe.
function Predecode.parseHeader(line, max_bytes)
    max_bytes = max_bytes or DEFAULT_MAX_BYTES
    local kind = line:sub(1, 1)
    if kind == "B" or kind == "S" then
        local w, h, bb_type, stride, decode_ms = line:match("^[BS] (%d+) (%d+) (%d+) (%d+) (%d+)$")
        w, h, bb_type, stride, decode_ms = tonumber(w), tonumber(h), tonumber(bb_type), tonumber(stride), tonumber(decode_ms)
        if not w or not h or not bb_type or not stride or not decode_ms then return nil end
        if w < 1 or h < 1 or stride < w then return nil end
        local expected = stride * h
        if expected < 1 or expected > max_bytes then return nil end
        return {
            kind = kind,
            w = w,
            h = h,
            bb_type = bb_type,
            stride = stride,
            expected = expected,
            decode_ms = decode_ms,
        }
    elseif kind == "E" then
        local length, decode_ms = line:match("^E (%d+) (%d+)$")
        length, decode_ms = tonumber(length), tonumber(decode_ms)
        if not length or length < 1 or length > 240 or not decode_ms then return nil end
        return {
            kind = "E",
            expected = length,
            decode_ms = decode_ms,
        }
    end
    return nil
end

-- Drains available bytes from job.fd into job state.
-- Returns status ("pending", "ready", "error"), payload_or_reason, drained_bytes.
local function drainJob(job, ffi, C, ffiutil, BB, max_bytes, now, time_limit)
    local poll_started, drained, reads = now(), 0, 0
    while drained < 512 * 1024 and reads < 12 and (not time_limit or now() - poll_started < time_limit) do
        local available = ffiutil.getNonBlockingReadSize(job.fd)
        if available == nil then return "error", "pipe error", drained end
        if available == 0 then break end

        if not job.expected then
            local amount = math.min(available, 256)
            local n = tonumber(C.read(job.fd, job.header_buf, amount))
            reads = reads + 1
            if n > 0 then
                drained = drained + n
                local chunk = ffi.string(job.header_buf, n)
                local combined = job.header .. chunk
                local newline = combined:find("\n", 1, true)
                if not newline then
                    if #combined > 96 then return "error", "invalid header", drained end
                    job.header = combined
                else
                    if newline > 96 then return "error", "invalid header", drained end
                    local parsed = Predecode.parseHeader(combined:sub(1, newline - 1), max_bytes)
                    if not parsed then return "error", "invalid header", drained end
                    job.expected = parsed.expected
                    job.decode_ms = parsed.decode_ms
                    job.kind = parsed.kind
                    job.header = nil
                    if parsed.kind == "S" then
                        if not job.xfer_fd then return "error", "missing xfer fd", drained end
                        local done_bb, xerr = readXferBB(ffi, C, BB, job.xfer_fd, parsed)
                        if not done_bb then return "error", xerr or "xfer read failed", drained end
                        job.completed = true
                        return "ready", done_bb, drained
                    end
                    local tail = combined:sub(newline + 1)
                    if parsed.kind == "B" then
                        local ok_bb, bb = pcall(BB.new, parsed.w, parsed.h, parsed.bb_type)
                        if not ok_bb or not bb then return "error", "parent bb alloc failed", drained end
                        if tonumber(bb.stride) ~= parsed.stride then
                            bb:free()
                            return "error", "stride mismatch", drained
                        end
                        job.bb = bb
                        job.dst_ptr = ffi.cast("uint8_t*", bb.data)
                        if #tail > 0 then
                            if #tail > job.expected then return "error", "oversized payload", drained end
                            ffi.copy(job.dst_ptr, tail, #tail)
                            job.bytes = #tail
                        end
                    else
                        job.err_chunks = #tail > 0 and { tail } or {}
                        job.bytes = #tail
                    end
                end
            elseif n < 0 and ffi.errno() ~= 4 then
                return "error", "read error", drained
            else
                break
            end
        elseif job.kind == "B" then
            local remaining = job.expected - job.bytes
            if remaining <= 0 then break end
            local amount = math.min(available, remaining, 512 * 1024 - drained)
            local n = tonumber(C.read(job.fd, job.dst_ptr + job.bytes, amount))
            reads = reads + 1
            if n > 0 then
                drained = drained + n
                job.bytes = job.bytes + n
            elseif n < 0 and ffi.errno() ~= 4 then
                return "error", "read error", drained
            else
                break
            end
        else
            local remaining = job.expected - job.bytes
            if remaining <= 0 then break end
            local amount = math.min(available, remaining, 256)
            local n = tonumber(C.read(job.fd, job.header_buf, amount))
            reads = reads + 1
            if n > 0 then
                drained = drained + n
                job.err_chunks[#job.err_chunks + 1] = ffi.string(job.header_buf, n)
                job.bytes = job.bytes + n
            elseif n < 0 and ffi.errno() ~= 4 then
                return "error", "read error", drained
            else
                break
            end
        end
    end

    if not job.reaped and ffiutil.isSubProcessDone(job.pid) then
        job.reaped = true
    end
    if job.reaped then
        local remaining = ffiutil.getNonBlockingReadSize(job.fd)
        if remaining == 0 then
            if job.expected and job.bytes == job.expected then
                if job.kind == "B" and job.bb then
                    local done_bb = job.bb
                    job.bb = nil
                    job.completed = true
                    return "ready", done_bb, drained
                else
                    local msg = job.err_chunks and table.concat(job.err_chunks) or "child failed"
                    return "error", msg, drained
                end
            else
                return "error", "incomplete response", drained
            end
        elseif job.expected and job.bytes >= job.expected then
            return "error", "oversized response", drained
        end
    end
    return "pending", nil, drained
end

--- Transfers ownership of a pre-decoded BlitBuffer if it matches (index, want_split).
--- If a background child is ALREADY decoding the requested page, promotes its
--- CPU priority to 0 and joins it instead of discarding seconds of decode work.
--- Otherwise cancels any unrelated background child before returning nil.
function Predecode:take(index, want_split, log, want_gamma, want_sat)
    local ws = want_split and true or false
    local list = self.ready_list
    for i = 1, #list do
        local e = list[i]
        if e.index == index and splitSatisfies(e.want_split, ws)
            and toneSatisfies(e.gamma, want_gamma, e.sat, want_sat) then
            table.remove(list, i)
            self:_syncLegacyReady()
            return e.bb, e.gamma or 1.0, e.sat or 1.0
        end
    end
    if self.ready and self.ready.index == index and splitSatisfies(self.ready.want_split, ws)
        and toneSatisfies(self.ready.gamma, want_gamma, self.ready.sat, want_sat) then
        local bb, g, s = self.ready.bb, self.ready.gamma or 1.0, self.ready.sat or 1.0
        self.ready = nil
        return bb, g, s
    end
    local job = self.job
    if job and job.index == index and splitSatisfies(job.want_split, ws)
        and toneSatisfies(job.gamma, want_gamma, job.sat, want_sat) and job.fd then
        local ffi = require("ffi")
        local C = ffi.C
        local ffiutil = require("ffi/util")
        local UI = require("ui/uimanager")
        local BB = require("ffi/blitbuffer")
        local opts = self.options
        local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
        local timeout = opts.timeout or DEFAULT_TIMEOUT
        local now = opts.now or ffiutil.getTimestamp

        UI:unschedule(job.poll)
        if ffi.os == "Linux" then
            ensurePosixCdefs(ffi, C)
            -- Promote background child from nice +10 to foreground priority 0.
            pcall(function() C.setpriority(0, job.pid, 0) end)
        end

        local join_started = now()
        local deadline = math.min(job.started + timeout, join_started + JOIN_MAX_WAIT)
        local pfd = (ffi.os == "Linux") and pcall(ffi.typeof, "struct pollfd")
            and ffi.new("struct pollfd[1]") or nil

        while self.job == job do
            local state, payload = drainJob(job, ffi, C, ffiutil, BB, max_bytes, now, nil)
            if state == "ready" then
                local wait_ms = math.max(0, math.floor((now() - join_started) * 1000))
                local total_ms = math.max(0, math.floor((now() - job.started) * 1000))
                local decode_ms = job.decode_ms or 0
                local job_gamma = job.gamma or 1.0
                local job_sat = job.sat or 1.0
                self:cancel()
                if log then
                    log("predecode: page %d joined inflight %dx%d (waited %d ms, decode %d ms, total %d ms)",
                        index, payload:getWidth(), payload:getHeight(), wait_ms, decode_ms, total_ms)
                end
                return payload, job_gamma, job_sat
            elseif state == "error" then
                self:cancel()
                if log then
                    log("predecode: page %d join aborted (%s), falling back", index, tostring(payload))
                end
                return nil
            end
            local left = deadline - now()
            if left <= 0 then
                self:cancel()
                if log then
                    log("predecode: page %d join deadline exceeded, falling back", index)
                end
                return nil
            end
            if pfd then
                pfd[0].fd = job.fd
                pfd[0].events = 1 -- POLLIN
                pfd[0].revents = 0
                local wait_ms = math.min(100, math.max(1, math.floor(left * 1000)))
                C.poll(pfd, 1, wait_ms)
            else
                ffiutil.usleep(5000)
            end
        end
        return nil
    end
    -- Foreground is about to decode a different page: stop background work first.
    self:cancel()
    return nil
end

function Predecode:start(index, data, want_split, log, on_ready, on_error, exact_fit, gamma_value, sat_value)
    if self.closed or self.disabled then return false, "closed" end
    if type(data) ~= "string" or #data == 0 then return false, "empty" end
    local Image = require("opdsforcomic_image")
    local should_predecode = Image.shouldPredecode or Image.isLarge
    if not should_predecode(data) then return false, "not large" end

    local ws = want_split and true or false
    local gval = tonumber(gamma_value) or 1.0
    local sval = tonumber(sat_value) or 1.0
    local same, state = self:matches(index, ws, gval, sval)
    if same then
        -- Refresh LRU recency when a ready entry is re-requested.
        if state == "ready" then
            local list = self.ready_list
            for i = 2, #list do
                if list[i].index == index and splitSatisfies(list[i].want_split, ws)
                    and toneSatisfies(list[i].gamma, gval, list[i].sat, sval) then
                    local e = table.remove(list, i)
                    table.insert(list, 1, e)
                    self:_syncLegacyReady()
                    break
                end
            end
        end
        return true, state
    end

    -- Cancel any different in-flight job, but keep ready_list entries intact so
    -- brief back-turns or rotations do not throw away already-decoded sheets.
    self:cancel()

    local ffiutil = require("ffi/util")
    if not ffiutil.runInSubProcess then
        self.disabled = true
        return false, "unsupported"
    end

    local ffi = require("ffi")
    local C = ffi.C
    local UI = require("ui/uimanager")
    local BB = require("ffi/blitbuffer")
    local Perf = require("opdsforcomic_perf")
    local opts = self.options
    local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
    local timeout = opts.timeout or DEFAULT_TIMEOUT
    local now = opts.now or ffiutil.getTimestamp

    local parent_pid
    if ffi.os == "Linux" then
        ensurePosixCdefs(ffi, C)
        parent_pid = tonumber(C.getpid())
    end

    local allocated, pipe, header_buf = pcall(function()
        return ffi.new("int[2]", { -1, -1 }), ffi.new("uint8_t[?]", 256)
    end)
    if not allocated then return false, "allocation failed" end
    if C.pipe(pipe) ~= 0 then return false, "pipe failed: errno " .. ffi.errno() end
    local fd, write_fd = tonumber(pipe[0]), tonumber(pipe[1])
    local xfer_fd = openAnonTmp(ffi, C, "opds_pd")
    local started = now()

    local ok, pid, launch_error = pcall(ffiutil.runInSubProcess, function()
        C.close(fd)
        if parent_pid then
            if C.prctl(1, ffi.cast("unsigned long", 9), ffi.cast("unsigned long", 0),
                    ffi.cast("unsigned long", 0), ffi.cast("unsigned long", 0)) ~= 0
                or tonumber(C.getppid()) ~= parent_pid then
                if xfer_fd then C.close(xfer_fd) end
                C.close(write_fd)
                return
            end
            -- Yield CPU to parent UI (nice 0) while keeping a fair share vs network workers.
            pcall(function() C.setpriority(0, 0, 5) end)
        end

        local function writeStr(target_fd, s)
            return writeFdPtr(ffi, C, target_fd, ffi.cast("const char*", s), #s)
        end

        local bb, kind_or_err, detail
        local decoded, dec_err = pcall(function()
            -- Signal Lowmem that we are already inside a disposable forked child
            -- so >64 MiB PNGs can run banded streaming libpng directly with no
            -- nested fork and zero risk to parent reader.lua.
            require("opdsforcomic_lowmem").in_subprocess = true
            local out, fail_kind, fail_detail = Image.decode(data, nil, ws, exact_fit)
            if not out then
                kind_or_err, detail = fail_kind, fail_detail
                return
            end
            out = Perf.grayscale(out)
            -- Apply gamma LUT + color saturation off the UI thread when
            -- requested (autocrop off), cutting prewarm UI work down to ~1-3 ms
            -- on both monochrome (TYPE_BB8) and color (TYPE_BBRGB24/32) readers.
            local need_g = gval and math.abs(gval - 1.0) >= 1e-3
            local need_s = sval and math.abs(sval - 1.0) >= 1e-3
            if need_g or need_s then
                local kind = out:getType()
                if kind == BB.TYPE_BB8 and need_g and Perf.applyGamma8 then
                    Perf.applyGamma8(out, gval)
                elseif (kind == BB.TYPE_BBRGB24 or kind == BB.TYPE_BBRGB32) then
                    if Perf.applyToneColorRGB then
                        Perf.applyToneColorRGB(out, gval, sval, kind == BB.TYPE_BBRGB32 and 4 or 3)
                    elseif need_g and Perf.applyGammaRGB then
                        Perf.applyGammaRGB(out, gval, kind == BB.TYPE_BBRGB32 and 4 or 3)
                    end
                end
            end
            bb = out
        end)

        local decode_ms = math.max(0, math.floor((now() - started) * 1000))
        if decoded and bb then
            local w, h = bb:getWidth(), bb:getHeight()
            local bb_type = bb:getType()
            local stride = tonumber(bb.stride)
            local bytes = stride * h
            if Perf.canStash(bb) and bytes > 0 and bytes <= max_bytes then
                if xfer_fd and writeFdPtr(ffi, C, xfer_fd, ffi.cast("const char*", bb.data), bytes) then
                    C.close(xfer_fd)
                    xfer_fd = nil
                    writeStr(write_fd, string.format("S %d %d %d %d %d\n", w, h, bb_type, stride, decode_ms))
                else
                    if xfer_fd then C.close(xfer_fd); xfer_fd = nil end
                    local hdr = string.format("B %d %d %d %d %d\n", w, h, bb_type, stride, decode_ms)
                    if writeStr(write_fd, hdr) then
                        writeFdPtr(ffi, C, write_fd, ffi.cast("const char*", bb.data), bytes)
                    end
                end
            else
                if xfer_fd then C.close(xfer_fd); xfer_fd = nil end
                local msg = failureText("predecode exceeds byte budget")
                if writeStr(write_fd, string.format("E %d %d\n", #msg, decode_ms)) then
                    writeStr(write_fd, msg)
                end
            end
            bb:free()
        else
            if xfer_fd then C.close(xfer_fd); xfer_fd = nil end
            local msg = failureText(decoded and (detail or kind_or_err) or dec_err)
            if writeStr(write_fd, string.format("E %d %d\n", #msg, decode_ms)) then
                writeStr(write_fd, msg)
            end
        end
        C.close(write_fd)
    end)

    C.close(write_fd)
    if not ok or not pid then
        C.close(fd)
        if xfer_fd then C.close(xfer_fd) end
        return false, failureText(ok and launch_error or pid)
    end

    local job = {
        pid = pid,
        fd = fd,
        xfer_fd = xfer_fd,
        index = index,
        want_split = ws,
        gamma = gval,
        sat = sval,
        started = started,
        header = "",
        header_buf = header_buf,
        bytes = 0,
        err_chunks = nil,
        bb = nil,
        dst_ptr = nil,
        completed = false,
    }
    self.job = job
    UI:preventStandby()
    job.standby = true

    local function failJob(reason)
        if self.job ~= job then return end
        self:cancel()
        if log then log("predecode: page %d aborted (%s)", index, tostring(reason)) end
        if on_error then on_error(index, reason) end
    end

    job.poll = function()
        if self.job ~= job or self.closed then return end
        if now() - job.started >= timeout then failJob("deadline"); return end

        local state, payload, drained = drainJob(job, ffi, C, ffiutil, BB, max_bytes, now, 0.003)
        if state == "ready" then
            local total_ms = math.max(0, math.floor((now() - job.started) * 1000))
            local decode_ms = job.decode_ms or 0
            local transfer_ms = math.max(0, total_ms - decode_ms)
            local job_gamma = job.gamma or 1.0
            local job_sat = job.sat or 1.0
            self:cancel()
            self:_storeReady(index, ws, payload, job_gamma, job_sat)
            if log then
                log("predecode: page %d ready %dx%d (decode %d ms, transfer %d ms, total %d ms)",
                    index, payload:getWidth(), payload:getHeight(),
                    decode_ms, transfer_ms, total_ms)
            end
            if on_ready then on_ready(index, ws) end
            return
        elseif state == "error" then
            failJob(payload)
            return
        end
        local fast = (drained or 0) > 0 or (job.expected and job.bytes >= job.expected)
        UI:scheduleIn(fast and 0.005 or 0.10, job.poll)
    end

    if log then log("predecode: started page %d (split=%s)", index, tostring(ws)) end
    UI:scheduleIn(0.35, job.poll)
    return true, "started"
end

return Predecode
