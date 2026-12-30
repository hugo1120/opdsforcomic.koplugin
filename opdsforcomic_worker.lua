-- One cancellable prefetch per reader. Parent transfers large payloads through
-- an anonymous unlinked /tmp tmpfs file (Linux) with a tiny control pipe header
-- so multi-megabyte handoffs take ~15 ms instead of ~1-2 s of 64 KiB pipe
-- polling, falling back seamlessly to pipe transfer when tmpfs is unavailable.
local Worker = {}
Worker.__index = Worker
local live = setmetatable({}, {__mode = "k"})
local xfer_seq = 0

local function failureText(reason)
    return tostring(reason or "fetch failed"):gsub("[\r\n]", " "):sub(1, 240)
end

local function ensurePosixCdefs(ffi, C)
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
    if not pcall(function() return C.mmap end) then
        pcall(ffi.cdef, "void *mmap(void *, size_t, int, int, int, long);")
    end
    if not pcall(function() return C.munmap end) then
        pcall(ffi.cdef, "int munmap(void *, size_t);")
    end
    if not pcall(function() return C.malloc end) then
        pcall(ffi.cdef, "void *malloc(size_t);")
    end
    if not pcall(function() return C.free end) then
        pcall(ffi.cdef, "void free(void *);")
    end
    if not pcall(ffi.typeof, "struct pollfd") then
        pcall(ffi.cdef, "struct pollfd { int fd; short events; short revents; };")
    end
    if not pcall(function() return C.poll end) then
        pcall(ffi.cdef, "int poll(struct pollfd *, unsigned long, int);")
    end
end

-- Opens an anonymous tmpfs transfer file in /tmp and unlinks it BEFORE fork()
-- so the kernel reclaims all pages automatically even on SIGKILL or crash.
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

local function writeFdAll(ffi, C, fd, value)
    local ptr, offset, len = ffi.cast("const char *", value), 0, #value
    while offset < len do
        local n = tonumber(C.write(fd, ptr + offset, len - offset))
        if n > 0 then offset = offset + n
        elseif n < 0 and ffi.errno() == 4 then -- EINTR
        else return false end
    end
    return true
end

local function readXferString(ffi, C, fd, length)
    -- Zero-copy mmap directly from /tmp tmpfs into a Lua string: avoids
    -- allocating a multi-megabyte ffi.new GC buffer (which caused +30-40 MB
    -- VmRSS retention on 32-bit ARM LuaJIT) and eliminates one full memcpy.
    if ffi.os == "Linux" and pcall(function() return C.mmap and C.munmap end) then
        -- PROT_READ (1), MAP_SHARED (1)
        local mapped = C.mmap(nil, length, 1, 1, fd, 0)
        if tonumber(ffi.cast("intptr_t", mapped)) ~= -1 then
            local ok, s = pcall(ffi.string, mapped, length)
            C.munmap(mapped, length)
            if ok and s then return s end
            return nil, "xfer string alloc failed"
        end
    end
    if tonumber(C.lseek(fd, 0, 0)) ~= 0 then return nil, "xfer seek failed" end
    local buf = C.malloc(length)
    if buf == nil then return nil, "xfer alloc failed" end
    local ptr = ffi.cast("uint8_t*", buf)
    local offset = 0
    while offset < length do
        local n = tonumber(C.read(fd, ptr + offset, length - offset))
        if n > 0 then offset = offset + n
        elseif n < 0 and ffi.errno() == 4 then -- EINTR
        else
            C.free(buf)
            return nil, "xfer short read"
        end
    end
    local ok, s = pcall(ffi.string, ptr, length)
    C.free(buf)
    if not ok then return nil, "xfer string alloc failed" end
    return s
end

function Worker:new(options)
    local worker = setmetatable({ options = options }, self)
    live[worker] = true
    return worker
end

function Worker:_reap(job)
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

function Worker:cancel()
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
    if not job.reaped and not ffiutil.isSubProcessDone(job.pid) then
        if not job.completed then
            -- Kill the owned PID too: cancellation can precede the child's setpgid.
            C.kill(job.pid, 9)
        end
        self:_reap(job)
    elseif job.standby then
        job.standby = false
        UI:allowStandby()
    end
end

function Worker:close()
    self.closed = true
    self:cancel()
    live[self] = nil
end

--- Blocks briefly to join an in-flight prefetch child already downloading
--- `index`, instead of killing a nearly finished HTTP transfer and restarting
--- from byte 0. Returns data, nil, wait_ms on success, or nil, reason, wait_ms.
function Worker:join(index, max_wait_s)
    local job = self.job
    if not job or job.index ~= index or not job.fd or self.closed then
        return nil, "no matching job", 0
    end
    local ffi = require("ffi")
    local C = ffi.C
    local ffiutil = require("ffi/util")
    local UI = require("ui/uimanager")
    local opts = self.options
    local max_bytes = opts.max_bytes
    local now = opts.now or ffiutil.getTimestamp

    UI:unschedule(job.poll)
    if ffi.os == "Linux" then
        ensurePosixCdefs(ffi, C)
    end

    local join_started = now()
    local limit = max_wait_s or opts.timeout or 8
    local deadline = math.min(job.started + (opts.timeout or 30), join_started + limit)
    local pfd = (ffi.os == "Linux") and pcall(ffi.typeof, "struct pollfd")
        and ffi.new("struct pollfd[1]") or nil

    local function finishJoin(data, reason)
        local wait_ms = math.max(0, math.floor((now() - join_started) * 1000))
        if self.job == job then
            self:cancel()
        end
        return data, reason, wait_ms
    end

    while self.job == job and not self.closed do
        local drained = 0
        while drained < 512 * 1024 do
            local available = ffiutil.getNonBlockingReadSize(job.fd)
            if available == nil then return finishJoin(nil, "pipe error") end
            if available == 0 then break end
            local amount = math.min(available, 64 * 1024, 512 * 1024 - drained)
            local n = tonumber(C.read(job.fd, job.buffer, amount))
            if n > 0 then
                drained = drained + n
                local chunk = ffi.string(job.buffer, n)
                if not job.expected then
                    local header = job.header .. chunk
                    local newline = header:find("\n", 1, true)
                    if not newline then
                        if #header > 64 then return finishJoin(nil, "invalid header") end
                        job.header = header
                        chunk = ""
                    else
                        if newline > 64 then return finishJoin(nil, "invalid header") end
                        local kind, length, fetch_ms = header:sub(1, newline - 1):match("^([DES]) (%d+) (%d+)$")
                        length, fetch_ms = tonumber(length), tonumber(fetch_ms)
                        local cap = kind == "E" and 240 or max_bytes
                        if not length or length < 1 or length > cap or not fetch_ms then
                            return finishJoin(nil, "invalid header")
                        end
                        job.expected, job.fetch_ms, job.header = length, fetch_ms, nil
                        if kind == "S" then
                            if not job.xfer_fd then return finishJoin(nil, "missing xfer fd") end
                            local body, xerr = readXferString(ffi, C, job.xfer_fd, length)
                            job.completed = true
                            if body then return finishJoin(body, nil) end
                            return finishJoin(nil, xerr or "xfer read failed")
                        end
                        job.error_response = kind == "E"
                        chunk = header:sub(newline + 1)
                    end
                end
                if #chunk > 0 then
                    job.chunks[#job.chunks + 1] = chunk
                    job.bytes = job.bytes + #chunk
                end
                if job.bytes > (job.expected or max_bytes) then
                    return finishJoin(nil, "oversized response")
                end
            elseif n < 0 and ffi.errno() ~= 4 then
                return finishJoin(nil, "read error")
            else
                break
            end
        end
        if not job.reaped and ffiutil.isSubProcessDone(job.pid) then
            job.reaped = true
        end
        if job.reaped then
            local remaining = ffiutil.getNonBlockingReadSize(job.fd)
            if remaining == 0 then
                if job.expected and job.bytes == job.expected then
                    job.completed = true
                    local body = table.concat(job.chunks)
                    if job.error_response then return finishJoin(nil, body) end
                    return finishJoin(body, nil)
                end
                return finishJoin(nil, "incomplete response")
            end
        end
        local left = deadline - now()
        if left <= 0 then
            return finishJoin(nil, "join deadline")
        end
        if pfd then
            pfd[0].fd = job.fd
            pfd[0].events = 1 -- POLLIN
            pfd[0].revents = 0
            C.poll(pfd, 1, math.min(100, math.max(1, math.floor(left * 1000))))
        else
            ffiutil.usleep(5000)
        end
    end
    return finishJoin(nil, "cancelled")
end

function Worker.closeAll()
    for worker in pairs(live) do worker:close() end
end

function Worker:start(index, fetch, done)
    if self.closed then return false, "closed" end
    if self.job then return false, "busy" end
    local ffiutil = require("ffi/util")
    if not ffiutil.runInSubProcess then return false, "unsupported" end
    local ffi = require("ffi")
    local C = ffi.C
    local UI = require("ui/uimanager")
    local opts = self.options
    local max_bytes = opts.max_bytes
    local parent_pid
    if ffi.os == "Linux" then
        ensurePosixCdefs(ffi, C)
        parent_pid = tonumber(C.getpid())
    end
    -- Own the pipe here: ffi/util's with_pipe path does not close it on fork failure.
    local allocated, pipe, read_buffer = pcall(function()
        return ffi.new("int[2]", {-1, -1}), ffi.new("char[?]", 64 * 1024)
    end)
    if not allocated then return false, "allocation failed: " .. failureText(pipe) end
    if C.pipe(pipe) ~= 0 then return false, "pipe failed: errno " .. ffi.errno() end
    local fd, write_fd = tonumber(pipe[0]), tonumber(pipe[1])
    local xfer_fd = (max_bytes and max_bytes > 64 * 1024) and openAnonTmp(ffi, C, "opds_pf") or nil
    local started = opts.now()
    local ok, pid, launch_error = pcall(ffiutil.runInSubProcess, function()
        C.close(fd)
        if parent_pid then
            -- UI timers vanish on quit/USBMS. Never leave an orphaned HTTP/DNS
            -- worker holding the device's mounted files after the parent exits.
            if C.prctl(1, ffi.cast("unsigned long", 9), ffi.cast("unsigned long", 0),
                    ffi.cast("unsigned long", 0), ffi.cast("unsigned long", 0)) ~= 0
                or tonumber(C.getppid()) ~= parent_pid then
                if xfer_fd then C.close(xfer_fd) end
                C.close(write_fd)
                return
            end
        end
        local fetched, data, reason = pcall(fetch, index, true)
        local kind = "D"
        if not fetched then
            kind, data = "E", "fetch exception: " .. failureText(data)
        elseif type(data) ~= "string" or #data == 0 then
            kind, data = "E", failureText(reason or "empty response")
        elseif #data > max_bytes then
            kind, data = "E", "response byte budget"
        end
        if kind == "E" then data = failureText(data) end
        local fetch_ms = math.max(0, math.floor((opts.now() - started) * 1000))
        if kind == "D" and xfer_fd then
            if writeFdAll(ffi, C, xfer_fd, data) then
                C.close(xfer_fd)
                xfer_fd = nil
                writeFdAll(ffi, C, write_fd, string.format("S %d %d\n", #data, fetch_ms))
                C.close(write_fd)
                return
            end
            C.close(xfer_fd)
            xfer_fd = nil
        elseif xfer_fd then
            C.close(xfer_fd)
            xfer_fd = nil
        end
        if writeFdAll(ffi, C, write_fd, string.format("%s %d %d\n", kind, #data, fetch_ms)) then
            writeFdAll(ffi, C, write_fd, data)
        end
        C.close(write_fd)
    end)
    C.close(write_fd)
    if not ok or not pid then
        C.close(fd)
        if xfer_fd then C.close(xfer_fd) end
        return false, failureText(ok and launch_error or pid)
    end
    local job = {pid = pid, fd = fd, xfer_fd = xfer_fd, index = index, started = started,
        chunks = {}, bytes = 0, header = "", buffer = read_buffer}
    self.job = job
    UI:preventStandby()
    job.standby = true
    local function finish(data, reason)
        if self.job ~= job then return end
        local total_ms = math.max(0, math.floor((opts.now() - job.started) * 1000))
        self:cancel()
        done(data, reason, {total_ms = total_ms, fetch_ms = job.fetch_ms,
            transfer_ms = job.fetch_ms and math.max(0, total_ms - job.fetch_ms)})
    end
    job.poll = function()
        if self.job ~= job or self.closed then return end
        if opts.now() - job.started >= opts.timeout then finish(nil, "deadline"); return end
        local poll_started, drained, reads = opts.now(), 0, 0
        while drained < 512 * 1024 and reads < 12 and opts.now() - poll_started < 0.003 do
            local available = ffiutil.getNonBlockingReadSize(job.fd)
            if available == nil then finish(nil, "pipe error"); return end
            if available == 0 then break end
            local amount = math.min(available, 64 * 1024, 512 * 1024 - drained)
            local n = tonumber(C.read(job.fd, job.buffer, amount))
            reads = reads + 1
            if n > 0 then
                drained = drained + n
                local chunk = ffi.string(job.buffer, n)
                if not job.expected then
                    local header = job.header .. chunk
                    local newline = header:find("\n", 1, true)
                    if not newline then
                        if #header > 64 then finish(nil, "invalid header"); return end
                        job.header = header
                        chunk = ""
                    else
                        if newline > 64 then finish(nil, "invalid header"); return end
                        local kind, length, fetch_ms = header:sub(1, newline - 1):match("^([DES]) (%d+) (%d+)$")
                        length, fetch_ms = tonumber(length), tonumber(fetch_ms)
                        local limit = kind == "E" and 240 or max_bytes
                        if not length or length < 1 or length > limit or not fetch_ms then
                            finish(nil, "invalid header"); return
                        end
                        job.expected, job.fetch_ms, job.header = length, fetch_ms, nil
                        if kind == "S" then
                            if not job.xfer_fd then finish(nil, "missing xfer fd"); return end
                            local body, xerr = readXferString(ffi, C, job.xfer_fd, length)
                            job.completed = true
                            if body then
                                finish(body)
                            else
                                finish(nil, xerr or "xfer read failed")
                            end
                            return
                        end
                        job.error_response = kind == "E"
                        chunk = header:sub(newline + 1)
                    end
                end
                if #chunk > 0 then
                    job.chunks[#job.chunks + 1] = chunk
                    job.bytes = job.bytes + #chunk
                end
                if job.bytes > (job.expected or max_bytes) then finish(nil, "oversized response"); return end
            elseif n < 0 and ffi.errno() ~= 4 then finish(nil, "read error"); return
            else break end
        end
        -- Do not wait for child exit before draining: a full pipe blocks writes.
        if not job.reaped and ffiutil.isSubProcessDone(job.pid) then
            job.reaped = true
        end
        if job.reaped then
            local remaining = ffiutil.getNonBlockingReadSize(job.fd)
            if remaining == 0 then
                if job.expected and job.bytes == job.expected then
                    job.completed = true
                    local body = table.concat(job.chunks)
                    if job.error_response then finish(nil, body) else finish(body) end
                else finish(nil, "incomplete response") end
                return
            end
        end
        UI:scheduleIn(drained > 0 and 0.001 or 0.06, job.poll)
    end
    UI:scheduleIn(0.05, job.poll)
    return true
end

-- Serial, bounded progress reports shared across readers. Session identity
-- invalidates even a deferred report when the same chapter is reopened.
local Queue = {}
Queue.__index = Queue
Worker.Queue = Queue

function Queue:new(options)
    return setmetatable({options = options, pending = {},
        sessions = setmetatable({}, {__mode = "v"})}, self)
end

function Queue:begin(key)
    if self.closed then return {obsolete = true} end
    local previous = self.sessions[key]
    if previous then
        previous.obsolete = true
        for i = #self.pending, 1, -1 do
            if self.pending[i].session == previous then table.remove(self.pending, i) end
        end
        if self.active and self.active.session == previous then
            self.active.worker:close()
            self.active = nil
        end
    end
    local session = {}
    self.sessions[key] = session
    self:_next()
    return session
end

function Queue:_next()
    if self.closed or self.active then return end
    local task = table.remove(self.pending, 1)
    if not task then
        local waiters = self.idle_waiters
        if waiters and #waiters > 0 then
            self.idle_waiters = nil
            for _, fn in ipairs(waiters) do pcall(fn) end
        end
        return
    end
    self.active = task
    task.worker = Worker:new(self.options)
    local function completed(data, reason, timing)
        if self.active ~= task then return end
        self.active = nil
        task.done(data, reason, timing)
        self:_next()
    end
    local launched, reason = task.worker:start(0, task.fetch, completed)
    if not launched then
        completed(nil, reason or "subprocess unavailable")
    end
end

function Queue:submit(session, fetch, done)
    if self.closed then return false, "queue closed" end
    if session.obsolete then return false, "superseded session" end
    if #self.pending >= (self.options.max_pending or 12) then return false, "queue full" end
    self.pending[#self.pending + 1] = {session = session, fetch = fetch, done = done}
    self:_next()
    return true
end

function Queue:whenIdle(fn)
    if self.closed or type(fn) ~= "function" then return end
    if not self.active and #self.pending == 0 then
        pcall(fn)
        return
    end
    self.idle_waiters = self.idle_waiters or {}
    self.idle_waiters[#self.idle_waiters + 1] = fn
end

function Queue:close()
    self.closed = true
    for _, session in pairs(self.sessions) do session.obsolete = true end
    self.sessions, self.pending, self.idle_waiters = {}, {}, nil
    if self.active then
        self.active.worker:close()
        self.active = nil
    end
end

return Worker
