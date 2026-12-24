-- Plugin-local image and cache policies; no changes to KOReader globals.
local Perf = {}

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

-- Wrap only this widget. Its source remains full resolution for future zooms;
-- ImageWidget owns the temporary scaled/rotated buffer, as in its normal path.
--
-- The takeover used to be rotated-only, which left the *upright* shrink inside
-- the stock `_render` (imagewidget.lua, the "scaling by" branch) -- untimed and
-- unattributable, even though a device log shows 132 of them at a median scale
-- factor of 0.75. The upright branch is the same takeover with w/h not
-- swapped; the stock renderer sees scale_factor == 1 and skips its own pass.
function Perf.prepareWidget(widget, log, now)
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
        local scaled
        if factor and factor > 0 and factor < 1 then
            local ok, result = pcall(function()
                return require("ui/renderimage"):scaleBlitBuffer(source,
                    math.max(1, math.floor(w * factor)), math.max(1, math.floor(h * factor)), false)
            end)
            if ok and result and result ~= source then
                scaled = result
                this.image, this.image_disposable, this.scale_factor = scaled, true, 1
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
        log("display: %d ms%s", math.floor((now() - started) * 1000),
            scaled and (rotated and " (scale before rotation)" or " (scale)") or "")
    end
end

-- Reassemble intact cached halves without allocating copies of either input.
-- The caller verifies crop/tone compatibility; the output belongs to the viewer.
function Perf.joinHalves(left, right)
    if left:getHeight() ~= right:getHeight() or left:getType() ~= right:getType()
        or left.stride * left.h + right.stride * right.h > STASH_ENTRY_MAX_BYTES then
        return nil
    end
    local out
    local ok = pcall(function()
        local w, h = left:getWidth(), left:getHeight()
        out = require("ffi/blitbuffer").new(w + right:getWidth(), h, left:getType())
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

-- Decide admission before changing the cache. Protect the current page and
-- prefer the reading direction when two candidates are equally near.
function Perf.rawAdmission(cache, target, size, current, budget, direction)
    if size > budget then return nil end
    local total, entries, candidates = size, 1, {}
    local distance = math.abs(target - current)
    for index, data in pairs(cache) do
        if index ~= target then
            total = total + #data
            entries = entries + 1
            local farther = math.abs(index - current) > distance
            local trailing = direction and (target - current) * direction > 0
                and (index - current) * direction < 0
                and math.abs(index - current) == distance
            if index ~= current and (farther or trailing) then
                candidates[#candidates + 1] = index
            end
        end
    end
    table.sort(candidates, function(a, b)
        local da, db = math.abs(a - current), math.abs(b - current)
        if da ~= db then return da > db end
        return direction and (a - current) * direction < (b - current) * direction or false
    end)
    local evict = {}
    for _, index in ipairs(candidates) do
        if total <= budget then break end
        total = total - #cache[index]
        entries = entries - 1
        evict[#evict + 1] = index
    end
    -- Only an immediate leading pair gets headroom; never grow the whole window.
    local pair = direction and target == current + direction and cache[current]
        and entries == 2 and total <= budget + math.floor(budget / 4)
    return (total <= budget or pair) and evict or nil
end

function Perf.prefetchTarget(cache, current, count, ahead, behind, direction, budget, on_disk)
    local bytes, entries = 0, 0
    for _, data in pairs(cache) do bytes, entries = bytes + #data, entries + 1 end
    local estimate = entries > 0 and math.ceil(bytes / entries) or 256 * 1024
    local blocked
    local function scan(sign, depth)
        for offset = 1, depth do
            local index = current + offset * sign
            if index >= 0 and index < count and not cache[index] and not on_disk(index) then
                if Perf.rawAdmission(cache, index, estimate, current, budget, direction) then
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

return Perf
