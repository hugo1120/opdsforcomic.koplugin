local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local Cache = require("cache")
local CheckButton = require("ui/widget/checkbutton")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local DocumentRegistry = require("document/documentregistry")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local OPDSParser = require("opdsforcomic_parser")
local OPDSPSE = require("opdsforcomic_pse")
local SpinWidget = require("ui/widget/spinwidget")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local http = require("socket.http")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socketutil = require("socketutil")
local url = require("socket.url")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = ffiUtil.template

-- Raw feeds and their HTTP validators: at most 20 entries and 8 MiB.
local CatalogCache = Cache:new{
    size = 8 * 1024 * 1024,
    avg_itemsize = math.ceil(8 * 1024 * 1024 / 20),
}

local ok_time, monotonic_time = pcall(require, "ui/time")
local function browserNow()
    if ok_time and monotonic_time and monotonic_time.now and monotonic_time.to_s then
        local v = monotonic_time.now()
        if type(v) == "number" then return monotonic_time.to_s(v) end
    end
    return require("socket").gettime()
end

local function L(en, zh)
    local lang = _.current_lang
    if lang and lang:sub(1, 2) == "zh" then return zh end
    return en
end

local function isHistoryUrl(item_url)
    if type(item_url) ~= "string" then return false end
    local lower = item_url:lower()
    return lower:find("history", 1, true) ~= nil
        or lower:find("keep-reading", 1, true) ~= nil
        or lower:find("on-deck", 1, true) ~= nil
        or lower:find("ondeck", 1, true) ~= nil
end

local function urlOrigin(u)
    if type(u) ~= "string" then return nil end
    local parsed = url.parse(u)
    if not parsed or not parsed.scheme or not parsed.host then return nil end
    local scheme = parsed.scheme:lower()
    local port = parsed.port
    if not port or port == "" then
        port = scheme == "https" and "443" or "80"
    end
    return scheme .. "://" .. parsed.host:lower() .. ":" .. tostring(port)
end

local function trimText(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function parseShortcutFile(file)
    local data = util.readFromFile(file, "rb")
    if type(data) == "string" then
        data = data:gsub("^\239\187\191", ""):gsub("\r", "")
        local lines = {}
        for line in (data .. "\n"):gmatch("(.-)\n") do
            local text = trimText(line)
            if text ~= "" then
                lines[#lines + 1] = text
            end
        end
        if #lines > 0 then
            local spec = {}
            local matched = false
            for _, line in ipairs(lines) do
                local k, v = line:match("^([^=]+)=(.*)$")
                if k then
                    local key = trimText(k):lower()
                    local val = trimText(v)
                    if val ~= "" then
                        if key == "server" then
                            spec.server = val
                            matched = true
                        elseif key == "url" then
                            spec.url = val
                            matched = true
                        elseif key == "title" then
                            spec.title = val
                            matched = true
                        end
                    end
                end
            end
            if matched then
                return { server = spec.server, url = spec.url, title = spec.title }
            end
            local first = lines[1]
            if first:match("^https?://") then
                return { url = first }
            end
            return { server = first }
        end
    end
    local name = file:match("([^/\\]+)$") or tostring(file)
    name = name:gsub("%.[Oo][Pp][Dd][Ss][Cc][Oo][Mm][Ii][Cc]$", "")
    return { basename = name, empty = true }
end

local function resolveShortcutServer(servers, spec)
    if type(servers) ~= "table" or type(spec) ~= "table" then return nil end
    if spec.server and spec.server ~= "" then
        for _, s in ipairs(servers) do
            if s.title == spec.server then return s end
        end
        local lower = spec.server:lower()
        for _, s in ipairs(servers) do
            if type(s.title) == "string" and s.title:lower() == lower then return s end
        end
    end
    if spec.url and spec.url ~= "" then
        for _, s in ipairs(servers) do
            if s.url == spec.url then return s end
        end
        local best, best_len = nil, 0
        for _, s in ipairs(servers) do
            if type(s.url) == "string" and s.url ~= "" then
                local base = s.url:gsub("/+$", "")
                if base ~= "" and spec.url:sub(1, #base) == base then
                    local nxt = spec.url:sub(#base + 1, #base + 1)
                    if (nxt == "" or nxt == "/" or nxt == "?") and #base > best_len then
                        best, best_len = s, #base
                    end
                end
            end
        end
        if best then return best end
        local origin = urlOrigin(spec.url)
        if origin then
            for _, s in ipairs(servers) do
                if urlOrigin(s.url) == origin then return s end
            end
        end
    end
    if spec.empty and spec.basename and spec.basename ~= "" then
        for _, s in ipairs(servers) do
            if s.title == spec.basename then return s end
        end
        local lower = spec.basename:lower()
        for _, s in ipairs(servers) do
            if type(s.title) == "string" and s.title:lower() == lower then return s end
        end
    end
    return nil
end

local function parseFeedBody(feed)
    if type(feed) ~= "string" then return nil end
    feed = feed:gsub("^\239\187\191", ""):match("^%s*(.*)$")
    local start = feed and feed:sub(1, 1)
    if start == "<" then -- OPDS 1.x
        return OPDSParser:parse(feed)
    elseif start == "{" then -- OPDS 2.0
        local JSON = require("json")
        local ret, result = pcall(JSON.decode, feed)
        if ret then
            result.is_opds2 = true
            return result
        end
    end
end

-- logger.info is not printf. It walks its varargs, tostrings each one and joins
-- them with a space (frontend/logger.lua:71-90), so a format string handed to it
-- arrives in the log verbatim with its placeholders intact and the values
-- trailing after it as extra fields:
--
--     Suwayomi series: fetched %d chapter(s), %d page(s) so far, from %s 23 1 http://...
--
-- Every logger call in this file that carries a placeholder therefore formats
-- first. (pse.lua's own log() wrapper has always done this; these calls were the
-- ones that went around it.) Worth stating here rather than at each site because
-- a call that looks right and logs something unreadable is invisible until the
-- day the line is needed.

local OPDSBrowser = Menu:extend{
    opds20_feed          = "application/opds+json, application/atom+xml;profile=opds-catalog, */*",
    catalog_type         = "application/atom%+xml",
    search_type          = "application/opensearchdescription%+xml",
    search_template_type = "application/atom%+xml",
    acquisition_rel      = "^http://opds%-spec%.org/acquisition",
    borrow_rel           = "http://opds-spec.org/acquisition/borrow",
    stream_rel           = "http://vaemendis.net/opds-pse/stream",
    facet_rel            = "http://opds-spec.org/facet",
    download_rel         = {
        ["download"] = true,
        ["publication"] = true,
        ["http://opds-spec.org/acquisition"] = true,
        ["http://opds-spec.org/acquisition/open-access"] = true,
    },
    catalog_rel          = {
        ["subsection"] = true,
        ["http://opds-spec.org/subsection"] = true,
        ["http://opds-spec.org/crawlable"] = true,
        ["http://opds-spec.org/sort/popular"] = true,
        ["http://opds-spec.org/sort/new"] = true,
    },
    image_rel            = {
        ["http://opds-spec.org/image"] = true,
        ["http://opds-spec.org/cover"] = true, -- ManyBooks.net, not in spec
        ["x-stanza-cover-image"] = true,
    },
    thumbnail_rel        = {
        ["http://opds-spec.org/image/thumbnail"] = true,
        ["http://opds-spec.org/thumbnail"] = true, -- ManyBooks.net, not in spec
        ["x-stanza-cover-image-thumbnail"] = true,
    },

    root_catalog_title    = nil,
    root_catalog_username = nil,
    root_catalog_password = nil,
    facet_groups          = nil, -- Stores OPDS facet groups

    title_shrink_font_to_fit = true,
}

local function get_value(value)
    if type(value) == "table" then
        return value[1]
    end
    return value
end

function OPDSBrowser:init()
    if self._refresh_worker then
        self._refresh_worker:cancel()
    end
    self._nav_seq = (self._nav_seq or 0) + 1
    self._stale_catalogs = {}
    self._watched_catalogs = nil
    self.item_table = self:genItemTableFromRoot()
    self.catalog_title = nil
    self.title_bar_left_icon = "appbar.menu"
    self.onLeftButtonTap = function()
        self:showOPDSMenu()
    end
    self.facet_groups = nil -- Initialize facet groups storage
    Menu.init(self) -- call parent's init()
end

function OPDSBrowser:onCloseWidget()
    if self._refresh_worker then
        self._refresh_worker:close()
        self._refresh_worker = nil
    end
    return Menu.onCloseWidget(self)
end

function OPDSBrowser:showOPDSMenu()
    local dialog
    dialog = ButtonDialog:new{
        buttons = {
            {{
                    text = _("Add catalog"),
                    callback = function()
                        UIManager:close(dialog)
                        self:addEditCatalog()
                    end,
                    align = "left",
            }},
            {},
            {{
                    text = _("Sync all catalogs"),
                    callback = function()
                        UIManager:close(dialog)
                        NetworkMgr:runWhenConnected(function()
                            self.sync_force = false
                            self:checkSyncDownload()
                        end)
                    end,
                    align = "left",
            }},
            {{
                    text = _("Force sync all catalogs"),
                    callback = function()
                        UIManager:close(dialog)
                        NetworkMgr:runWhenConnected(function()
                            self.sync_force = true
                            self:checkSyncDownload()
                        end)
                    end,
                    align = "left",
            }},
            {{
                    text = _("Set max number of files to sync"),
                    callback = function()
                        self:setMaxSyncDownload()
                    end,
                    align = "left",
            }},
            {{
                    text = _("Set sync folder"),
                    callback = function()
                        self:setSyncDir()
                    end,
                    align = "left",
            }},
            {{
                    text = _("Set file types to sync"),
                    callback = function()
                        self:setSyncFiletypes()
                    end,
                    align = "left",
            }},
        },
        shrink_unneeded_width = true,
        anchor = function()
            return self.title_bar.left_button.image.dimen
        end,
    }
    UIManager:show(dialog)
end

function OPDSBrowser:openShortcut(file)
    local spec = parseShortcutFile(file)
    local matched = resolveShortcutServer(self.servers, spec)
    if spec.empty and not matched then return end
    local target_url = spec.url or (matched and matched.url)
    if not target_url then
        Notification:notify(L("Catalog not found: ", "未找到书库：") .. tostring(spec.server or ""))
        return
    end
    self.root_catalog_title = (matched and matched.title) or spec.title or spec.server or target_url
    self.root_catalog_username = matched and matched.username or nil
    self.root_catalog_password = matched and matched.password or nil
    self.root_catalog_raw_names = matched and matched.raw_names or nil
    self.catalog_title = spec.title or (matched and matched.title) or spec.server or target_url
    if target_url:match("%%s") then
        NetworkMgr:runWhenConnected(function()
            self:searchCatalog(target_url)
        end)
    else
        NetworkMgr:runWhenConnected(function()
            self:updateCatalog(target_url, false, isHistoryUrl(target_url))
        end)
    end
end

function OPDSBrowser:showCatalogMenu()
    local current_path = self.paths and self.paths[#self.paths]
    if not current_path or not current_path.url then return end
    local catalog_url = current_path.url
    local dialog
    local top = {
        {
            icon = "cre.render.reload",
            no_vertical_sep = true,
            callback = function()
                UIManager:close(dialog)
                NetworkMgr:runWhenConnected(function()
                    self:updateCatalog(catalog_url, true, true)
                end)
            end,
        },
        {
            icon = "plus",
            no_vertical_sep = true,
            callback = function()
                UIManager:close(dialog)
                self:addSubCatalog(catalog_url)
            end,
        },
        {
            icon = "bookmark",
            no_vertical_sep = true,
            callback = function()
                UIManager:close(dialog)
                local root_title = self.root_catalog_title
                local sub_title = current_path.title or self.catalog_title
                local default_name
                if root_title and root_title ~= "" and sub_title and sub_title ~= "" and root_title ~= sub_title then
                    default_name = root_title .. " - " .. sub_title
                else
                    default_name = sub_title or root_title
                end
                self:createShortcut({
                    server = self.root_catalog_title,
                    url = catalog_url,
                    title = sub_title,
                    default_name = default_name,
                })
            end,
        },
    }
    if self.search_url then
        table.insert(top, {
            icon = "appbar.search",
            no_vertical_sep = true,
            callback = function()
                UIManager:close(dialog)
                self:searchCatalog(self.search_url)
            end,
        })
    end
    local buttons = { top }
    if self.facet_groups then
        table.insert(buttons, {}) -- separator
        for group_name, links in ffiUtil.orderedPairs(self.facet_groups) do
            local title = string.format("\u{f0b0} %s (%s)", group_name, #links) -- 'filter' sign
            table.insert(buttons, {{
                text = title,
                callback = function()
                    self:showFacetLinkList(title, links, catalog_url, dialog)
                end,
                menu_style = true,
            }})
        end
    end
    dialog = ButtonDialog:new{
        buttons = buttons,
        shrink_unneeded_width = true,
        anchor = function()
            return self.title_bar.left_button.image.dimen
        end,
    }
    UIManager:show(dialog)
end

function OPDSBrowser:showFacetLinkList(title, links, catalog_url, dialog)
    local item_table = {}
    for i, link in ipairs(links) do
        item_table[i] = {
            text = link.title,
            mandatory = link["thr:count"],
            bold = link["opds:activeFacet"] == "true" or nil,
            href = link.href,
        }
    end
    local link_list = Menu:new{
        title = title,
        item_table = item_table,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(menu_self, item)
            UIManager:close(menu_self)
            UIManager:close(dialog)
            self:updateCatalog(url.absolute(catalog_url, item.href))
        end,
    }
    UIManager:show(link_list)
end

local function buildRootEntry(server)
    local icons = ""
    if server.username then
        icons = "\u{f2c0}"
    end
    if server.sync then
        icons = "\u{f46a} " .. icons
    end
    return {
        text       = server.title,
        mandatory  = icons,
        url        = server.url,
        username   = server.username,
        password   = server.password,
        raw_names  = server.raw_names, -- use server raw filenames for download
        searchable = server.url and server.url:match("%%s") and true or false,
        sync       = server.sync,
    }
end

-- Builds the root list of catalogs
function OPDSBrowser:genItemTableFromRoot()
    local item_table = {
        {
            text = _("Downloads"),
            mandatory = #self.downloads,
        },
    }
    for _, server in ipairs(self.servers) do
        table.insert(item_table, buildRootEntry(server))
    end
    return item_table
end

-- Shows dialog to edit properties of the new/existing catalog
function OPDSBrowser:addEditCatalog(item)
    local fields = {
        {
            hint = _("Catalog name"),
        },
        {
            hint = _("Catalog URL"),
        },
        {
            hint = _("Username (optional)"),
        },
        {
            hint = _("Password (optional)"),
            text_type = "password",
        },
    }
    local title
    if item then
        title = _("Edit OPDS catalog")
        fields[1].text = item.text
        fields[2].text = item.url
        fields[3].text = item.username
        fields[4].text = item.password
    else
        title = _("Add OPDS catalog")
    end

    local dialog, check_button_raw_names, check_button_sync_catalog
    dialog = MultiInputDialog:new{
        title = title,
        fields = fields,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    callback = function()
                        local new_fields = dialog:getFields()
                        new_fields[5] = check_button_raw_names.checked or nil
                        new_fields[6] = check_button_sync_catalog.checked or nil
                        self:editCatalogFromInput(new_fields, item)
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    check_button_raw_names = CheckButton:new{
        text = _("Use server filenames"),
        checked = item and item.raw_names,
        parent = dialog,
    }
    check_button_sync_catalog = CheckButton:new{
        text = _("Sync catalog"),
        checked = item and item.sync,
        parent = dialog,
    }
    dialog:addWidget(check_button_raw_names)
    dialog:addWidget(check_button_sync_catalog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Shows dialog to add a subcatalog to the root list
function OPDSBrowser:addSubCatalog(item_url)
    local dialog
    dialog = InputDialog:new{
        title = _("Add OPDS catalog"),
        input = self.root_catalog_title .. " - " .. self.catalog_title,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local name = dialog:getInputText()
                        if name ~= "" then
                            UIManager:close(dialog)
                            local fields = {name, item_url,
                                self.root_catalog_username, self.root_catalog_password, self.root_catalog_raw_names}
                            self:editCatalogFromInput(fields, nil, true) -- no init, stay in the subcatalog
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function OPDSBrowser:createShortcut(spec)
    spec = spec or {}
    local fc = self._manager and self._manager.ui and self._manager.ui.file_chooser
    local dir = (fc and fc.path) or G_reader_settings:readSetting("home_dir")
    if not dir or dir == "" then
        Notification:notify(L("Shortcut folder not found", "未找到快捷方式目录"))
        return
    end
    local function sanitize(name)
        name = tostring(name or ""):gsub('[\\/:*?"<>|%c]', "_")
        return (name:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^%.+", ""):gsub("%.+$", ""))
    end
    local default_name = sanitize(spec.default_name or spec.title or spec.server)
    local dialog
    local function writeShortcut(content, filepath, filename)
        if util.writeToFile(content, filepath, true, false, true) then
            if fc and fc.refreshPath then fc:refreshPath() end
            Notification:notify(L("Shortcut saved: ", "已创建快捷方式：") .. filename)
        else
            Notification:notify(L("Failed to save shortcut", "创建快捷方式失败"))
        end
    end
    dialog = InputDialog:new{
        title = L("Create shortcut", "创建快捷方式"),
        input = default_name,
        buttons = {
            {
                {
                    text = L("Cancel", "取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = L("Save", "保存"),
                    is_enter_default = true,
                    callback = function()
                        local name = trimText(dialog:getInputText()):gsub("%.[Oo][Pp][Dd][Ss][Cc][Oo][Mm][Ii][Cc]$", "")
                        local clean = sanitize(name)
                        if clean == "" then return end
                        UIManager:close(dialog)
                        local filename = clean .. ".opdscomic"
                        local filepath = dir:gsub("/+$", "") .. "/" .. filename
                        local function strip(v)
                            return tostring(v or ""):gsub("[\r\n]", "")
                        end
                        local content
                        if spec.url and spec.url ~= "" then
                            local lines = {}
                            local server = strip(spec.server)
                            local title = strip(spec.title)
                            if server ~= "" then lines[#lines + 1] = "server=" .. server end
                            lines[#lines + 1] = "url=" .. strip(spec.url)
                            if title ~= "" then lines[#lines + 1] = "title=" .. title end
                            content = table.concat(lines, "\n") .. "\n"
                        else
                            content = "server=" .. strip(spec.server) .. "\n"
                        end
                        local function doWrite()
                            writeShortcut(content, filepath, filename)
                        end
                        if lfs.attributes(filepath) then
                            UIManager:show(ConfirmBox:new{
                                text = L("Overwrite existing shortcut?\n", "覆盖已有快捷方式？\n") .. filename,
                                ok_text = L("Overwrite", "覆盖"),
                                ok_callback = doWrite,
                            })
                        else
                            doWrite()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Saves catalog properties from input dialog
function OPDSBrowser:editCatalogFromInput(fields, item, no_refresh)
    local new_server = {
        title     = fields[1],
        url       = fields[2]:match("^%a+://") and fields[2] or "http://" .. fields[2],
        username  = fields[3] ~= "" and fields[3] or nil,
        password  = fields[4] ~= "" and fields[4] or nil,
        raw_names = fields[5],
        sync      = fields[6],
    }
    local new_item = buildRootEntry(new_server)
    local new_idx, itemnumber
    if item then
        new_idx = item.idx
        itemnumber = -1
    else
        new_idx = #self.servers + 2
        itemnumber = new_idx
    end
    self.servers[new_idx - 1] = new_server -- first item is "Downloads"
    self.item_table[new_idx] = new_item
    if not no_refresh then
        self:switchItemTable(nil, self.item_table, itemnumber)
    end
    self._manager.updated = true
end

-- Deletes catalog from the root list
function OPDSBrowser:deleteCatalog(item)
    table.remove(self.servers, item.idx - 1)
    table.remove(self.item_table, item.idx)
    self:switchItemTable(nil, self.item_table, -1)
    self._manager.updated = true
end

-- Bound each socket wait; table_sink also enforces the overall body deadline.
local FEED_BLOCK_TIMEOUT = 5

-- Fetches feed from server
function OPDSBrowser:fetchFeed(item_url, headers_only, cached, quiet)
    local sink = {}
    socketutil:set_timeout(FEED_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local request = {
        url      = item_url,
        method   = headers_only and "HEAD" or "GET",
        -- Explicitly specify that we don't support compressed content.
        -- Some servers will still break RFC2616 14.3 and send crap instead.
        headers  = {
            ["Accept-Encoding"] = "identity",
            ["Accept"] = self.opds20_feed, -- prefer OPDS 2.0
        },
        sink     = socketutil.table_sink(sink),
        user     = self.root_catalog_username,
        password = self.root_catalog_password,
    }
    if cached and not headers_only then
        request.headers["If-None-Match"] = cached.etag
        request.headers["If-Modified-Since"] = cached.last_modified
    end
    logger.dbg("Request:", socketutil.redact_request(request))
    local ok, result, code, headers, status = pcall(http.request, request)
    socketutil:reset_timeout()
    if not ok then code, headers, status = nil, nil, tostring(result) end

    if headers_only then
        return headers
    end
    if code == 200 then
        local xml = table.concat(sink)
        return xml ~= "" and xml or nil, headers, code
    elseif code == 304 and cached and cached.feed then
        return cached.feed, headers, code
    end

    local text, icon
    if headers and headers.location and code == 301 then
        text = T(_("The catalog has been permanently moved. Please update catalog URL to '%1'."), BD.url(headers.location))
    elseif headers and headers.location and code == 302
        and item_url:match("^https")
        and headers.location:match("^http[^s]") then
        text = T(_("Insecure HTTPS → HTTP downgrade attempted by redirect from:\n\n'%1'\n\nto\n\n'%2'.\n\nPlease inform the server administrator that many clients disallow this because it could be a downgrade attack."),
            BD.url(item_url), BD.url(headers.location))
            icon = "notice-warning"
    else
        local error_message = {
            ["401"] = _("Authentication required for catalog. Please add a username and password."),
            ["403"] = _("Failed to authenticate. Please check your username and password."),
            ["404"] = _("Catalog not found."),
            ["406"] = _("Cannot get catalog. Server refuses to serve uncompressed content."),
        }
        text = code and error_message[tostring(code)] or T(_("Cannot get catalog. Server response status: %1."), status or code)
    end
    if not quiet then
        UIManager:show(InfoMessage:new{
            text = text,
            icon = icon,
        })
    end
    logger.dbg(string.format("OPDS: Failed to fetch catalog `%s`: %s", item_url, text))
end

-- Parses feed to catalog
function OPDSBrowser:parseFeed(item_url, quiet, no_cache)
    -- Credentials partition the cache without appearing in its diagnostic logs.
    local key = item_url .. "\0" .. (self.root_catalog_username or "")
        .. "\0" .. (self.root_catalog_password or "")
    local cached = not no_cache and CatalogCache:check(key) or nil
    local feed, headers, code = self:fetchFeed(item_url, false, cached, quiet)
    if feed and headers and #feed + #key + 256 <= 8 * 1024 * 1024 then
        CatalogCache:insert(key, {
            feed = feed,
            etag = headers.etag or (code == 304 and cached and cached.etag or nil),
            last_modified = headers["last-modified"]
                or (code == 304 and cached and cached.last_modified or nil),
        }, #feed + #key + 256)
    end
    return parseFeedBody(feed)
end

function OPDSBrowser:getServerFileName(item_url, filetype)
    local headers = self:fetchFeed(item_url, true)
    local filename

    if headers then
        logger.dbg("OPDSBrowser: server file headers", socketutil.redact_headers(headers))
        local disposition = headers["content-disposition"]
        if disposition then
            -- Try to get filename inside quotes (can contain spaces)
            filename = disposition:match('filename="([^"]+)"')
            if not filename then
                -- Fallback: try filename without quotes, until end or semicolon
                filename = disposition:match('filename=([^;]+)')
            end
        end

        -- If not found, try from redirect URL (location)
        if not filename and headers["location"] then
            filename = headers["location"]:gsub(".*/", "")
        end
    end

    -- If still no filename, extract from original URL (remove path and query params)
    if not filename then
        filename = item_url:gsub(".*/", ""):gsub("?.*", "")
    end

    if filename and filetype then
        local current_suffix = util.getFileNameSuffix(filename)
        -- Add extension if missing
        if not current_suffix then
            filename = filename .. "." .. filetype:lower()
        end
    end
    filename = util.urlDecode(filename)
    return filename
end

-- Generates link to search in catalog
function OPDSBrowser:getSearchTemplate(osd_url)
    -- parse search descriptor
    local search_descriptor = self:parseFeed(osd_url)
    if search_descriptor and search_descriptor.OpenSearchDescription and search_descriptor.OpenSearchDescription.Url then
        for _, candidate in ipairs(search_descriptor.OpenSearchDescription.Url) do
            if candidate.type and candidate.template and candidate.type:find(self.search_template_type) then
                return candidate.template:gsub("{searchTerms}", "%%s")
            end
        end
    end
end

-- Generates menu items from the fetched list of catalog entries
function OPDSBrowser:genItemTableFromURL(item_url, no_cache)
    local ok, catalog = pcall(self.parseFeed, self, item_url, false, no_cache)
    if not ok then
        logger.info("Cannot get catalog info from", item_url, catalog)
        UIManager:show(InfoMessage:new{
            text = T(_("Cannot get catalog info from %1"), (item_url and BD.url(item_url) or "nil")),
        })
        catalog = nil
    end
    if catalog and catalog.is_opds2 then
        return self:genItemTableFromCatalog2(catalog, item_url)
    else
        return self:genItemTableFromCatalog(catalog, item_url)
    end
end

function OPDSBrowser:genItemTableFromCatalog2(catalog, item_url)
    self.catalog_title = catalog.metadata and catalog.metadata.title or self.catalog_title
    self.facet_groups = nil
    self.search_url = nil
    local item_table = { hrefs = {} }

    if type(catalog.links) == "table" then
        for _, link in ipairs(catalog.links) do
            local rel = get_value(link.rel)
            if rel and link.href then
                if rel == "search" then
                    if link.href:gsub("{.*}", ""):find("query") then
                        self.search_url = url.absolute(item_url, link.href:gsub("{.*}", "%%s"))
                    else
                        self.search_url = url.absolute(item_url, link.href:gsub("{.*}", "%?query=%%s"))
                    end
                else
                    item_table.hrefs[rel] = url.absolute(item_url, link.href)
                end
            end
        end
    end

    local function get_facet(f_link, f_rel)
        local href = url.absolute(item_url, f_link.href)
        return {
            title = f_link.title,
            href = href,
             -- mimic OPDS 1.x
            ["thr:count"] = f_link.properties and f_link.properties.numberOfItems,
            ["opds:activeFacet"] = (f_rel == "self" or item_url == href) and "true",
        }
    end

    if type(catalog.facets) == "table" then
        self.facet_groups = self.facet_groups or {}
        for _, facet in ipairs(catalog.facets) do
            self.facet_groups[facet.metadata.title] = {}
            for i, link in ipairs(facet.links) do
                if link.href then
                    local rel = get_value(link.rel)
                    table.insert(self.facet_groups[facet.metadata.title], get_facet(link, rel))
                end
            end
        end
    end

    local nav_nb = 0
    local function add_navigation(navigation, top_title)
        for _, nav in ipairs(navigation) do
            local rel = get_value(nav.rel)
            if nav.title and nav.href and (not rel or rel ~= "self") then
                if top_title and rel == self.facet_rel then -- facet
                    self.facet_groups = self.facet_groups or {}
                    self.facet_groups[top_title] = self.facet_groups[top_title] or {}
                    table.insert(self.facet_groups[top_title], get_facet(nav, rel))
                else -- navigation
                    nav_nb = nav_nb + 1 -- navigations precede collections (groups) in the list
                    local numberOfItems = nav.properties and nav.properties.numberOfItems
                    table.insert(item_table, nav_nb, {
                        text = top_title and top_title .. " - " .. nav.title or nav.title,
                        url = url.absolute(item_url, nav.href),
                        mandatory = numberOfItems and numberOfItems .. " \u{e602}" or "\u{e602}", -- 'play arrow' sign
                        acquisitions = {},
                    })
                end
            end
        end
    end

    if type(catalog.navigation) == "table" then
        add_navigation(catalog.navigation)
    end

    if type(catalog.groups) == "table" then
        for _, group in ipairs(catalog.groups) do
            local title = group.metadata and group.metadata.title
            if type(group.navigation) == "table" then -- navigation
                add_navigation(group.navigation, title)
            else -- collection
                local href = group.links and group.links[1] and group.links[1].href
                if title and href then
                    local numberOfItems = group.metadata.numberOfItems or 0
                    table.insert(item_table, {
                        text = title,
                        url = url.absolute(item_url, href),
                        mandatory = numberOfItems ~= 0 and numberOfItems or "-",
                        acquisitions = {},
                    })
                end
            end
        end
    end

    if type(catalog.publications) == "table" then
        for _, entry in ipairs(catalog.publications) do
            table.insert(item_table, self:getItemFromPublication(entry, item_url))
        end
    end

    return item_table
end

function OPDSBrowser:getItemFromPublication(entry, item_url)
    local title, author, content
    if type(entry.metadata) == "table" then
        content = entry.metadata.description
        title = entry.metadata.title or _("Unknown")
        author = entry.metadata.author
        if type(author) == "table" then
            if type(author.name) == "string" then
                author = author.name
            elseif type(author.name) == "table" then
                author = table.concat(author.name, ", ")
            elseif type(author[1]) == "string" then
                author = table.concat(author, ", ")
            elseif type(author[1]) == "table" then
                local t = {}
                for _, v in ipairs(author) do
                    if type(v.name) == "string" then
                        table.insert(t, v.name)
                    elseif type(v.name) == "table" then
                        table.insert(t, table.concat(v.name, ", "))
                    end
                end
                author = table.concat(t, ", ")
            end
        end
        author = (type(author) == "string" and author ~= "") and author or _("Unknown Author")
    end

    local thumbnail, image
    if type(entry.images) == "table" then
        for _, link in ipairs(entry.images) do
            local rel = get_value(link.rel)
            if self.thumbnail_rel[rel] then
                thumbnail = url.absolute(item_url, link.href)
            elseif self.image_rel[rel] then
                image = url.absolute(item_url, link.href)
            end
        end
        thumbnail = thumbnail or (entry.images[1] and url.absolute(item_url, entry.images[1].href))
        image = image or thumbnail
    end

    local acquisitions = {}
    if type(entry.links) == "table" then
        for _, link in ipairs(entry.links) do
            local rel = get_value(link.rel)
            if rel and rel ~= "self" then
                if rel == self.borrow_rel then
                    table.insert(acquisitions, {
                        type = "borrow",
                    })
                elseif rel:match(self.acquisition_rel) then
                    if util.tableGetValue(link, "properties", "indirectAcquisition", 1, "type") then
                        -- indirect acquisition
                        local link_feed = self:parseFeed(url.absolute(item_url, link.href))
                        if type(link_feed) == "table" and type(link_feed.links) == "table" then
                            for _, in_link in ipairs(link_feed.links) do
                                local in_rel = get_value(in_link.rel)
                                if in_rel and self.download_rel[in_rel] then
                                    table.insert(acquisitions, {
                                        type = in_link.type,
                                        title = in_link.title,
                                        href = url.absolute(item_url, in_link.href),
                                    })
                                end
                            end
                        end
                    else
                        table.insert(acquisitions, {
                            type = link.type,
                            title = link.title,
                            href = url.absolute(item_url, link.href),
                        })
                    end
                end
            end
        end
    end

    return { -- book list item
        text = title .. " - " .. author,
        title = title,
        author = author,
        content = content,
        thumbnail = thumbnail,
        image = image,
        acquisitions = acquisitions,
    }
end

-- Generates catalog item table and processes OPDS facets/search links
function OPDSBrowser:genItemTableFromCatalog(catalog, item_url)
    local item_table = {}
    self.facet_groups = nil -- Reset facets
    self.search_url = nil   -- Reset search URL

    if not catalog then
        return item_table
    end

    local feed = catalog.feed or catalog
    self.facet_groups = {} -- Initialize table to store facet groups

    local function build_href(href)
        return url.absolute(item_url, href)
    end

    local has_opensearch = false
    local hrefs = {}
    if feed.link then
        for __, link in ipairs(feed.link) do
            if link.type ~= nil then
                if link.type:find(self.catalog_type) then
                    if link.rel and link.href then
                        hrefs[link.rel] = build_href(link.href)
                    end
                end
                if not self.sync then
                    -- OpenSearch
                    if link.type:find(self.search_type) then
                        if link.href then
                            self.search_url = build_href(self:getSearchTemplate(build_href(link.href)))
                            has_opensearch = true
                        end
                    end
                    -- Calibre search (also matches the actual template for OpenSearch!)
                    if link.type:find(self.search_template_type) and link.rel and link.rel:find("search") then
                        if link.href and not has_opensearch then
                            self.search_url = build_href(link.href:gsub("{searchTerms}", "%%s"))
                        end
                    end
                    -- Process OPDS facets
                    if link.rel == self.facet_rel then
                        local group_name = link["opds:facetGroup"] or _("Filters")
                        if not self.facet_groups[group_name] then
                            self.facet_groups[group_name] = {}
                        end
                        table.insert(self.facet_groups[group_name], link)
                    end
                end
            end
        end
    end
    item_table.hrefs = hrefs

    for __, entry in ipairs(feed.entry or {}) do
        local item = {}
        item.acquisitions = {}
        if entry.link then
            for ___, link in ipairs(entry.link) do
                local link_href = build_href(link.href)
                if link.type and link.type:find(self.catalog_type)
                        and (not link.rel or self.catalog_rel[link.rel]) then
                    item.url = link_href
                end
                -- Some catalogs do not use the rel attribute to denote
                -- a publication. Arxiv uses title. Specifically, it uses
                -- a title attribute that contains pdf. (title="pdf")
                if link.rel or link.title then
                    if link.rel == self.borrow_rel then
                        table.insert(item.acquisitions, {
                            type = "borrow",
                        })
                    elseif link.rel and link.rel:match(self.acquisition_rel) then
                        table.insert(item.acquisitions, {
                            type  = link.type,
                            href  = link_href,
                            title = link.title,
                        })
                    elseif link.rel == self.stream_rel then
                        -- https://vaemendis.net/opds-pse/
                        -- «count» MUST provide the number of pages of the document
                        -- namespace may be not "pse"
                        local count, last_read
                        for k, v in pairs(link) do
                            if k:sub(-6) == ":count" then
                                count = tonumber(v)
                            elseif k:sub(-9) == ":lastRead" then
                                last_read = tonumber(v)
                            end
                        end
                        if count then
                            table.insert(item.acquisitions, {
                                type  = link.type,
                                href  = link_href,
                                title = link.title,
                                count = count,
                                last_read = last_read and last_read > 0 and last_read or nil
                            })
                        end
                    elseif self.thumbnail_rel[link.rel] then
                        item.thumbnail = link_href
                    elseif self.image_rel[link.rel] then
                        item.image = link_href
                    elseif link.rel ~= "alternate" and DocumentRegistry:hasProvider(nil, link.type) then
                        table.insert(item.acquisitions, {
                            type  = link.type,
                            href  = link_href,
                            title = link.title,
                        })
                    end
                    -- This statement grabs the catalog items that are
                    -- indicated by title="pdf" or whose type is
                    -- "application/pdf"
                    if link.title == "pdf" or link.type == "application/pdf"
                        and link.rel ~= "subsection" then
                        -- Check for the presence of the pdf suffix and add it
                        -- if it's missing.
                        local original_href = link.href
                        local parsed = url.parse(original_href)
                        if not parsed then parsed = { path = original_href } end
                        local path = parsed.path or ""
                        -- Calibre web OPDS download links end with "/<filetype>/"
                        if not util.stringEndsWith(path, "/pdf/") then
                            local appended = false
                            if util.getFileNameSuffix(path) ~= "pdf" then
                                if path == "" then
                                    path = ".pdf"
                                else
                                    path = path .. ".pdf"
                                end
                                appended = true
                            end
                            if appended then
                                parsed.path = path
                                local new_href = url.build(parsed)
                                table.insert(item.acquisitions, {
                                    type = link.title,
                                    href = build_href(new_href),
                                })
                            end
                        end
                    end
                end
            end
        end
        local title = _("Unknown")
        if type(entry.title) == "string" then
            title = entry.title
        elseif type(entry.title) == "table" then
            if type(entry.title.type) == "string" and type(entry.title.div) == "string" and entry.title.div ~= "" then
                title = entry.title.div
            end
        end
        item.text = title
        local author = _("Unknown Author")
        if type(entry.author) == "table" and entry.author.name then
            author = entry.author.name
            if type(author) == "table" then
                if #author > 0 then
                    author = table.concat(author, ", ")
                else
                    -- we may get an empty table on https://gallica.bnf.fr/opds
                    author = nil
                end
            end
            if author then
                item.text = title .. " - " .. author
            end
        end
        item.title = title
        item.author = author
        item.content = entry.content or entry.summary
        if not item.mandatory then
            local p, tot
            if type(item.content) == "string" then
                local ps, ts = item.content:match("Progress:%s*(%d+)%s+of%s+(%d+)")
                p, tot = tonumber(ps), tonumber(ts)
            end
            if p and tot and tot > 0 then
                if p >= tot then
                    item.mandatory = "\u{2713}"
                    item.mandatory_dim = true
                else
                    item.mandatory = string.format("%d/%d", p, tot)
                    item.mandatory_dim = (p == 0)
                end
            else
                local acq
                for _, a in ipairs(item.acquisitions or {}) do
                    if a.count then
                        acq = a
                        break
                    end
                end
                if acq then
                    if acq.last_read and acq.last_read >= acq.count then
                        item.mandatory = "\u{2713}"
                        item.mandatory_dim = true
                    elseif acq.last_read and acq.last_read > 0 then
                        item.mandatory = string.format("%d/%d", acq.last_read, acq.count)
                    else
                        item.mandatory = tostring(acq.count)
                        item.mandatory_dim = true
                    end
                elseif type(title) == "string" and title:sub(1, 3) == "\226\156\133" then
                    item.mandatory = "\u{2713}"
                    item.mandatory_dim = true
                end
            end
        end
        table.insert(item_table, item)
    end

    if next(self.facet_groups) == nil then self.facet_groups = nil end -- Clear if empty

    return item_table
end

-- Requests and shows updated list of catalog entries
function OPDSBrowser:updateCatalog(item_url, paths_updated, no_cache, restore_page)
    if self._refresh_worker then
        self._refresh_worker:cancel()
    end
    self._nav_seq = (self._nav_seq or 0) + 1
    local fresh = no_cache or (self._stale_catalogs and self._stale_catalogs[item_url]) or false
    local menu_table = self:genItemTableFromURL(item_url, fresh)
    if #menu_table > 0 or self.facet_groups or self.search_url then
        if self._stale_catalogs then
            self._stale_catalogs[item_url] = nil
        end
        if not paths_updated then
            if #self.paths > 0 then
                self.paths[#self.paths].page = self.page
            end
            table.insert(self.paths, {
                url   = item_url,
                title = self.catalog_title,
            })
        end
        local itemnumber
        if #menu_table > 0 and restore_page and restore_page > 1 and not (fresh and isHistoryUrl(item_url)) then
            itemnumber = (restore_page - 1) * (self.perpage or 10) + 1
        end
        self:switchItemTable(self.catalog_title, menu_table, itemnumber)

        self:setTitleBarLeftIcon("appbar.menu")
        self.onLeftButtonTap = function()
            self:showCatalogMenu()
        end

        if self.page_num <= 1 then
            -- Request more content, but don't change the page
            self:onNextPage(true)
        end
    end
end

function OPDSBrowser:markCatalogsStale(extra_url)
    self._stale_catalogs = self._stale_catalogs or {}
    if type(self.paths) == "table" then
        for _, p in ipairs(self.paths) do
            if p and p.url then
                self._stale_catalogs[p.url] = true
            end
        end
    end
    if extra_url then
        self._stale_catalogs[extra_url] = true
        if self._watched_catalogs then
            self._watched_catalogs[extra_url] = true
        end
    end
end

function OPDSBrowser:makeStreamCloseCallback()
    self:markCatalogsStale()
    local watched = {}
    if type(self.paths) == "table" then
        for _, p in ipairs(self.paths) do
            if p and p.url then watched[p.url] = true end
        end
    end
    self._watched_catalogs = watched
    self._reading_gen = (self._reading_gen or 0) + 1
    local gen = self._reading_gen
    return function()
        self:refreshAfterReading(gen, watched)
    end
end

function OPDSBrowser:applyRefreshedFeed(item_url, feed, timing)
    local key = item_url .. "\0" .. (self.root_catalog_username or "")
        .. "\0" .. (self.root_catalog_password or "")
    if #feed + #key + 256 <= 8 * 1024 * 1024 then
        CatalogCache:insert(key, { feed = feed }, #feed + #key + 256)
    end
    local catalog = parseFeedBody(feed)
    if not catalog then return false end

    local old_title, old_facets, old_search = self.catalog_title, self.facet_groups, self.search_url
    local gen_ok, menu_table
    if catalog.is_opds2 then
        gen_ok, menu_table = pcall(self.genItemTableFromCatalog2, self, catalog, item_url)
    else
        gen_ok, menu_table = pcall(self.genItemTableFromCatalog, self, catalog, item_url)
    end
    if not gen_ok or not menu_table or (#menu_table == 0 and not self.facet_groups and not self.search_url) then
        self.catalog_title, self.facet_groups, self.search_url = old_title, old_facets, old_search
        return false
    end

    if self._stale_catalogs then
        self._stale_catalogs[item_url] = nil
    end
    local itemnumber
    if not isHistoryUrl(item_url) and (self.page or 1) > 1 then
        itemnumber = (self.page - 1) * (self.perpage or 10) + 1
    end
    self:switchItemTable(self.catalog_title, menu_table, itemnumber)

    self:setTitleBarLeftIcon("appbar.menu")
    self.onLeftButtonTap = function()
        self:showCatalogMenu()
    end
    logger.info(string.format("OPDS: refreshed catalog %s (%d item(s)) in %d ms",
        item_url, #menu_table, timing and timing.total_ms or 0))
    return true
end

function OPDSBrowser:refreshAfterReading(gen, watched)
    if gen ~= self._reading_gen then return end
    if not UIManager:isWidgetShown(self) or UIManager:getTopmostVisibleWidget() ~= self then return end
    local current = self.paths and self.paths[#self.paths]
    local expected_url = current and current.url
    if not expected_url then return end
    if not ((watched and watched[expected_url])
            or (self._stale_catalogs and self._stale_catalogs[expected_url])) then
        return
    end
    if not NetworkMgr:isConnected() then return end

    local expected_seq = self._nav_seq or 0
    local username = self.root_catalog_username
    local password = self.root_catalog_password
    local accept = self.opds20_feed
    local Worker = require("opdsforcomic_worker")
    if not self._refresh_worker or self._refresh_worker.closed then
        self._refresh_worker = Worker:new{
            now = browserNow,
            timeout = 15,
            max_bytes = 8 * 1024 * 1024,
        }
    else
        self._refresh_worker:cancel()
    end
    local function canApply()
        if gen ~= self._reading_gen or (self._nav_seq or 0) ~= expected_seq then return false end
        if not UIManager:isWidgetShown(self) or UIManager:getTopmostVisibleWidget() ~= self then return false end
        local cur = self.paths and self.paths[#self.paths]
        return cur and cur.url == expected_url
    end
    local launched, reason = self._refresh_worker:start(0, function()
        if not require("ui/network/manager"):isConnected() then return nil, "offline" end
        local sink = {}
        socketutil:set_timeout(FEED_BLOCK_TIMEOUT, 12)
        local ok, result, code = pcall(http.request, {
            url      = expected_url,
            method   = "GET",
            headers  = {
                ["Accept-Encoding"] = "identity",
                ["Accept"] = accept,
            },
            sink     = socketutil.table_sink(sink),
            user     = username,
            password = password,
        })
        socketutil:reset_timeout()
        if ok and result and code == 200 then
            local xml = table.concat(sink)
            if xml ~= "" then return xml end
            return nil, "empty feed"
        end
        return nil, tostring(code or result or "request failed")
    end, function(feed, err, timing)
        if not feed then
            logger.dbg(string.format("OPDS: background refresh skipped for %s: %s",
                expected_url, tostring(err)))
            return
        end
        if not canApply() then return end
        self:applyRefreshedFeed(expected_url, feed, timing)
    end)
    if not launched then
        if reason == "unsupported" then
            local ok, feed = pcall(self.fetchFeed, self, expected_url, false, nil, true)
            if ok and feed and canApply() then
                self:applyRefreshedFeed(expected_url, feed)
            end
        else
            logger.dbg(string.format("OPDS: background refresh not started for %s: %s",
                expected_url, tostring(reason)))
        end
    end
end

-- Requests and adds more catalog entries to fill out the page
function OPDSBrowser:appendCatalog(item_url)
    if self._refresh_worker then
        self._refresh_worker:cancel()
    end
    self._nav_seq = (self._nav_seq or 0) + 1
    local menu_table = self:genItemTableFromURL(item_url)
    if #menu_table > 0 then
        for __, item in ipairs(menu_table) do
            table.insert(self.item_table, item)
        end
        self.item_table.hrefs = menu_table.hrefs
        self:switchItemTable(self.catalog_title, self.item_table, -1)
        return true
    end
end

-- Shows dialog to search in catalog
function OPDSBrowser:searchCatalog(item_url)
    local dialog
    dialog = InputDialog:new{
        title = _("Search OPDS catalog"),
        -- @translators: This is an input hint for something to search for in an OPDS catalog, namely a famous author everyone knows. It probably doesn't need to be localized, but this is just here in case another name or book title would be more appropriate outside of a European context.
        input_hint = _("Alexandre Dumas"),
        description = _("%s in url will be replaced by your input"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(dialog)
                        self.catalog_title = _("Search results")
                        local search_str = util.urlEncode(dialog:getInputText())
                        -- Use function replacement to avoid % being treated as capture refs
                        item_url = item_url:gsub("%%s", function() return search_str end)
                        self:updateCatalog(item_url)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Shows dialog to download / stream a book
function OPDSBrowser:showDownloads(item)
    local acquisitions = item.acquisitions
    local filename, filename_orig = self:getFileName(item)

    local function createTitle(path, file) -- title for ButtonDialog
        return T(_("Download folder:\n%1\n\nDownload filename:\n%2\n\nDownload file type:"),
            BD.dirpath(path), file or _("<server filename>"))
    end

    local buttons = {} -- buttons for ButtonDialog
    local stream_buttons -- page stream buttons
    local download_buttons = {} -- file type download buttons
    for i, acquisition in ipairs(acquisitions) do -- filter out unsupported file types
        if acquisition.count then
            stream_buttons = {
                {
                    {
                        -- @translators "Stream" here refers to being able to read documents from an OPDS server without downloading them completely, on a page by page basis.
                        text = "\u{23EE} " .. _("Page stream"), -- prepend BLACK LEFT-POINTING DOUBLE TRIANGLE WITH BAR
                        callback = function()
                            if self.makeStreamCloseCallback then
                                OPDSPSE._next_on_close = self:makeStreamCloseCallback()
                            end
                            OPDSPSE:streamPages(acquisition.href, acquisition.count, false, self.root_catalog_username, self.root_catalog_password)
                            UIManager:close(self.download_dialog)
                        end,
                    },
                    {
                        -- @translators "Stream" here refers to being able to read documents from an OPDS server without downloading them completely, on a page by page basis.
                        text = _("Stream from page") .. " \u{23E9}", -- append BLACK RIGHT-POINTING DOUBLE TRIANGLE
                        callback = function()
                            if self.makeStreamCloseCallback then
                                OPDSPSE._next_on_close = self:makeStreamCloseCallback()
                            end
                            OPDSPSE:streamPages(acquisition.href, acquisition.count, true, self.root_catalog_username, self.root_catalog_password)
                            UIManager:close(self.download_dialog)
                        end,
                    },
                },
            }

            if acquisition.last_read then
                table.insert(stream_buttons, {
                    {
                        -- @translators "Stream" here refers to being able to read documents from an OPDS server without downloading them completely, on a page by page basis.
                        text = "\u{25B6} " .. _("Resume stream from page") .. " " .. acquisition.last_read, -- prepend BLACK RIGHT-POINTING TRIANGLE
                        callback = function()
                            if self.makeStreamCloseCallback then
                                OPDSPSE._next_on_close = self:makeStreamCloseCallback()
                            end
                            OPDSPSE:streamPages(acquisition.href, acquisition.count, false, self.root_catalog_username, self.root_catalog_password, acquisition.last_read)
                            UIManager:close(self.download_dialog)
                        end,
                    },
                })
            end
        elseif acquisition.type == "borrow" then
            table.insert(download_buttons, {
                text = _("Borrow"),
                enabled = false,
            })
        else
            local filetype = self.getFiletype(acquisition)
            if filetype then -- supported file type
                local text = url.unescape(acquisition.title or string.upper(filetype))
                table.insert(download_buttons, {
                    text = text .. "\u{2B07}", -- append DOWNWARDS BLACK ARROW
                    callback = function()
                        UIManager:close(self.download_dialog)
                        local local_path = self:getLocalDownloadPath(filename, filetype, acquisition.href)
                        self:checkDownloadFile(local_path, acquisition.href, self.root_catalog_username, self.root_catalog_password, self.file_downloaded_callback)
                    end,
                    hold_callback = function()
                        UIManager:close(self.download_dialog)
                        table.insert(self.downloads, {
                            file     = self:getLocalDownloadPath(filename, filetype, acquisition.href),
                            url      = acquisition.href,
                            info     = type(item.content) == "string" and util.htmlToPlainTextIfHtml(item.content) or "",
                            catalog  = self.root_catalog_title,
                            username = self.root_catalog_username,
                            password = self.root_catalog_password,
                        })
                        self._manager.updated = true
                        Notification:notify(_("Book added to download list"), Notification.SOURCE_OTHER)
                    end,
                })
            end
        end
    end

    local buttons_nb = #download_buttons
    if buttons_nb > 0 then
        if buttons_nb == 1 then -- one wide button
            table.insert(buttons, download_buttons)
        else
            if buttons_nb % 2 == 1 then -- we need even number of buttons
                table.insert(download_buttons, {text = ""})
            end
            for i = 1, buttons_nb, 2 do -- two buttons in a row
                table.insert(buttons, {download_buttons[i], download_buttons[i+1]})
            end
        end
        table.insert(buttons, {}) -- separator
    end
    if stream_buttons then
        for _, button_list in ipairs(stream_buttons) do
            table.insert(buttons, button_list)
        end
        table.insert(buttons, {}) -- separator
    end
    table.insert(buttons, { -- action buttons
        {
            text = _("Choose folder"),
            callback = function()
                require("ui/downloadmgr"):new{
                    onConfirm = function(path)
                        logger.dbg("Download folder set to", path)
                        self._manager.ui.folder_shortcuts:updateShortcut("download_dir", path)
                        G_reader_settings:saveSetting("download_dir", path)
                        self.download_dialog:setTitle(createTitle(path, filename))
                    end,
                }:chooseDir(self:getCurrentDownloadDir())
            end,
        },
        {
            text = _("Change filename"),
            callback = function()
                local dialog
                dialog = InputDialog:new{
                    title = _("Enter filename"),
                    input = filename or filename_orig,
                    input_hint = filename_orig,
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dialog)
                                end,
                            },
                            {
                                text = _("Set filename"),
                                is_enter_default = true,
                                callback = function()
                                    filename = dialog:getInputValue()
                                    if filename == "" then
                                        filename = filename_orig
                                    end
                                    UIManager:close(dialog)
                                    self.download_dialog:setTitle(createTitle(self:getCurrentDownloadDir(), filename))
                                end,
                            },
                        }
                    },
                }
                UIManager:show(dialog)
                dialog:onShowKeyboard()
            end,
        },
    })
    local cover_link = item.image or item.thumbnail
    table.insert(buttons, {
        {
            text = _("Book cover"),
            enabled = cover_link and true or false,
            callback = function()
                OPDSPSE:streamPages(cover_link, 1, false, self.root_catalog_username, self.root_catalog_password)
            end,
        },
        {
            text = _("Book information"),
            enabled = type(item.content) == "string",
            callback = function()
                UIManager:show(TextViewer:new{
                    title = item.text,
                    title_multilines = true,
                    text = util.htmlToPlainTextIfHtml(item.content),
                    text_type = "book_info",
                })
            end,
        },
    })

    self.download_dialog = ButtonDialog:new{
        title = createTitle(self:getCurrentDownloadDir(), filename),
        buttons = buttons,
    }
    UIManager:show(self.download_dialog)
end

-- Helper function to get the filetype from an acquisitions table
function OPDSBrowser.getFiletype(link)
    local filetype = util.getFileNameSuffix(link.href)
    if not DocumentRegistry:hasProvider("dummy." .. filetype) then
        filetype = nil
    end
    if not filetype and DocumentRegistry:hasProvider(nil, link.type) then
        filetype = DocumentRegistry:mimeToExt(link.type)
    end
    return filetype
end

-- Returns user selected or last opened folder
function OPDSBrowser:getCurrentDownloadDir()
    if self.sync then
        return self.settings.sync_dir
    else
        return G_reader_settings:readSetting("download_dir") or G_reader_settings:readSetting("lastdir")
    end
end

function OPDSBrowser:getLocalDownloadPath(filename, filetype, remote_url)
    local download_dir = self:getCurrentDownloadDir()
    filename = filename and filename .. "." .. filetype:lower() or self:getServerFileName(remote_url, filetype)
    filename = util.getSafeFilename(filename, download_dir)
    filename = (download_dir ~= "/" and download_dir or "") .. '/' .. filename
    return filename
end

-- Downloads a book (with "File already exists" dialog)
function OPDSBrowser:checkDownloadFile(local_path, remote_url, username, password, caller_callback)
    local function download()
        UIManager:scheduleIn(1, function()
            self:downloadFile(local_path, remote_url, username, password, caller_callback)
        end)
        UIManager:show(InfoMessage:new{
            text = _("Downloading…"),
            timeout = 1,
        })
    end
    if lfs.attributes(local_path) then
        UIManager:show(ConfirmBox:new{
            text = T(_("The file %1 already exists. Do you want to overwrite it?"), BD.filepath(local_path)),
            ok_text = _("Overwrite"),
            ok_callback = function()
                download()
            end,
        })
    else
        download()
    end
end

function OPDSBrowser:downloadFile(local_path, remote_url, username, password, caller_callback)
    logger.dbg("Downloading file", local_path, "from", remote_url)
    local code, headers, status
    local parsed = url.parse(remote_url)
    -- Same directory keeps rename atomic on the Kobo filesystem. A failed or
    -- cancelled transfer must never replace an existing complete download.
    local partial_path = local_path .. ".opdsforcomic.part"
    if parsed and (parsed.scheme == "http" or parsed.scheme == "https") then
        local handle, open_err = io.open(partial_path, "wb")
        if handle then
            -- Whole books routinely take longer than one minute. Preserve the
            -- per-read deadline and cancellation without imposing a body limit.
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, -1)
            local ok, result
            ok, result, code, headers, status = pcall(http.request, {
                url      = remote_url,
                headers  = { ["Accept-Encoding"] = "identity" },
                sink     = socketutil.file_sink(handle),
                user     = username,
                password = password,
            })
            socketutil:reset_timeout()
            -- The sink normally closes it; exceptions may leave it open.
            pcall(handle.close, handle)
            if not ok then code, headers, status = nil, nil, tostring(result) end
        else
            status = open_err
        end
    else
        status = T(_("Invalid protocol:\n%1"), parsed and parsed.scheme or "")
    end
    if code == 200 then
        local attr = lfs.attributes(partial_path)
        local expected = headers and tonumber(headers["content-length"])
        if attr and attr.size > 0 and (not expected or attr.size == expected) then
            local renamed, rename_err = os.rename(partial_path, local_path)
            if renamed then
                logger.dbg("File downloaded to", local_path)
                if caller_callback then caller_callback(local_path) end
                return true
            end
            status = rename_err
        else
            status = _("Incomplete download")
        end
    end
    util.removeFile(partial_path)
    if code == 302 and remote_url:match("^https") and headers and headers.location
        and headers.location:match("^http[^s]") then
        UIManager:show(InfoMessage:new{
            text = T(_("Insecure HTTPS → HTTP downgrade attempted by redirect from:\n\n'%1'\n\nto\n\n'%2'.\n\nPlease inform the server administrator that many clients disallow this because it could be a downgrade attack."), BD.url(remote_url), BD.url(headers.location)),
            icon = "notice-warning",
        })
    else
        logger.dbg("OPDSBrowser:downloadFile: Request failed:", status or code)
        logger.dbg("OPDSBrowser:downloadFile: Response headers:", headers)
        UIManager:show(InfoMessage:new {
            text = T(_("Could not save file to:\n%1\n%2"),
                BD.filepath(local_path),
                status or code or "network unreachable"),
        })
    end
end

-- Menu action on item tap (Download a book / Show subcatalog / Search in catalog)
function OPDSBrowser:onMenuSelect(item)
    if item.acquisitions and item.acquisitions[1] then -- book
        logger.dbg("Downloads available:", item)
        self:showDownloads(item)
    else -- catalog or Search item
        -- Suwayomi fast path: a chapter entry points at a one-item metadata
        -- feed. Open the reader directly instead of showing that page plus
        -- the download dialog (two extra taps per chapter). The URL shape
        -- (/api/opds/v1.2/series/N/chapter/M/metadata) is Suwayomi-specific,
        -- so no server switch is involved: no other OPDS server produces
        -- links under the /api/opds/v1.2/ prefix.
        if self.isSuwayomiChapterEntry(item) then
            return self:openSuwayomiChapter(item)
        end
        if #self.paths == 0 then -- root list
            if item.idx == 1 then
                if #self.downloads > 0 then
                    self:showDownloadList()
                end
                return true
            end
            self.root_catalog_title     = item.text
            self.root_catalog_username  = item.username
            self.root_catalog_password  = item.password
            self.root_catalog_raw_names = item.raw_names
        end
        local connect_callback
        if item.searchable then
            connect_callback = function()
                self:searchCatalog(item.url)
            end
        else
            self.catalog_title = item.text or self.catalog_title or self.root_catalog_title
            connect_callback = function()
                self:updateCatalog(item.url)
            end
        end
        NetworkMgr:runWhenConnected(connect_callback)
    end
    return true
end

-- Suwayomi fast path: a chapter entry points at a one-item metadata feed
-- whose only acquisition is the page stream. Fetch it, extract the stream,
-- and open the reader directly, skipping the two extra taps (metadata page,
-- download dialog) the generic path would cost.
--
-- The chapter's stream URL carries {pageNumber} as a literal placeholder and
-- the server records progress server-side (updateProgress=true).

-- Chapter-level entry? Only Suwayomi produces links under the
-- /api/opds/v1.2/series/N/chapter/M/metadata shape, so this doubles as the
-- server gate: Komga and the standard OPDS servers never match.
function OPDSBrowser.isSuwayomiChapterEntry(item)
    return type(item) == "table"
        and item.url
        and item.url:match("/api/opds/v1%.2/series/%d+/chapter/%d+/metadata") and true or false
end

function OPDSBrowser:openSuwayomiChapter(item)
    local open_opts = self._next_chapter_opts
    self._next_chapter_opts = nil
    NetworkMgr:runWhenConnected(function()
        local ok, catalog = pcall(self.parseFeed, self, item.url, true, true)
        if not ok or not catalog then
            logger.info(string.format(
                "Suwayomi chapter: metadata feed failed, falling back to %s", item.url))
            self.catalog_title = item.text or self.catalog_title
            self:updateCatalog(item.url)
            return
        end
        local title, facets, search = self.catalog_title, self.facet_groups, self.search_url
        local gen_ok, menu_table = pcall(self.genItemTableFromCatalog, self, catalog, item.url)
        self.catalog_title, self.facet_groups, self.search_url = title, facets, search
        local entry = gen_ok and menu_table and menu_table[1]
        local acq
        if entry and entry.acquisitions then
            for _, candidate in ipairs(entry.acquisitions) do
                if candidate.count then acq = candidate; break end
            end
        end
        if acq and acq.count then
            local source = "page one"
            local last_page_read
            local choose_page = open_opts and open_opts.choose_page or false
            if open_opts and (open_opts.from_start or open_opts.choose_page) then
                source = open_opts.choose_page and "choose page" or "forced page one"
            else
                last_page_read = acq.last_read
                if last_page_read then
                    source = "pse:lastRead"
                else
                    last_page_read = self.suwayomiProgressFromItem(item)
                    if last_page_read then source = "history summary" end
                end
            end
            logger.info(string.format(
                "Suwayomi chapter: streaming %d pages, resume index=%s (from %s)",
                acq.count, tostring(last_page_read or 0), source))
            local nav = self:suwayomiChapterNav(item)
            if self.makeStreamCloseCallback then
                OPDSPSE._next_on_close = self:makeStreamCloseCallback()
            end
            OPDSPSE:streamPages(acq.href, acq.count, choose_page,
                self.root_catalog_username, self.root_catalog_password, last_page_read, nav)
        else
            -- Feed shape changed; show it as a subcatalog rather than failing.
            self.catalog_title = item.text or self.catalog_title
            self:updateCatalog(item.url)
        end
    end)
    return true
end

-- What the reader can reach without coming back to the chapter list first.
--
-- The list to navigate is the series' own chapter list. Which list that is
-- depends on where the chapter was tapped, and the difference matters:
--
--   * Tapped in the series' chapter list -- the common case, and the cheap
--     one. It needs no request: Menu hands onMenuSelect the very table stored
--     in item_table (menu.lua:1322), so at this moment self.item_table *is*
--     the chapter list the chapter was tapped from, in the server's own order
--     -- which is also the order the reader just looked at.
--   * Tapped in History, or in any other feed that lists chapters of several
--     series. There the neighbours in the list are neighbours in *time*, not
--     in the series: the entry above may be a chapter of another manga, or the
--     same series' chapter 3 three weeks later. Offering those as the previous
--     and next chapter is worse than offering nothing, so the series' chapter
--     list is fetched instead. See suwayomiSeriesChapters.
--
-- Which of the two it is is settled by the feed the list came from, not by a
-- guess: item_table.hrefs.self is that feed's own <link rel="self">, so
-- comparing it with the series this chapter belongs to answers it exactly. The
-- default is deliberately "fetch": a missing hrefs, a feed shape we have not
-- seen, a server that names things differently all end in one extra request
-- rather than in labels that are confidently wrong.
--
-- The chapter is located by table identity inside one list, and by URL across
-- two -- the entries of a fetched feed are freshly parsed tables, so identity
-- cannot match them against the tapped item. (item.idx cannot be used at all:
-- menu.lua:1085 sets it only on the items it has *displayed*, "index is valid
-- only for items that have been displayed", so on a list longer than one
-- screen most entries have idx == nil, and it would name a position that
-- depends on how far the reader happened to scroll.)
--
-- Filtered to chapters here, in the browser, rather than in the reader: the
-- reader then needs no opinion about URL shapes, and the chapter-URL pattern
-- stays in the one place it already was. It also drops the navigation rows a
-- feed may interleave with its chapters -- they carry no stream to open.
--
-- Returns nil when the position cannot be established, which leaves the reader
-- with exactly the read-only behaviour it had before: no chooser, no boundary
-- offer.
function OPDSBrowser:suwayomiChapterNav(item)
    if type(item) ~= "table" or type(item.url) ~= "string" then return nil end
    -- /api/opds/v1.2/series/943/chapter/11/metadata -> /api/opds/v1.2/series/943
    local series_base = item.url:match("^(.-)/chapter/%d+/metadata")
    if not series_base then return nil end

    local list = self.item_table
    local chapters, index = {}, nil
    if type(list) == "table" then
        for _, entry in ipairs(list) do
            if self.isSuwayomiChapterEntry(entry) then
                table.insert(chapters, entry)
                if entry == item then index = #chapters end
            end
        end
    end

    local hrefs = type(list) == "table" and list.hrefs
    local self_url = type(hrefs) == "table" and hrefs.self or nil
    local on_screen = self_url ~= nil
        and self_url:sub(1, #series_base) == series_base
        and self_url:find("/chapters", #series_base + 1, true) ~= nil
    -- Whether the list being navigated is the one the browser already has.
    -- Remembered rather than tested twice, because the same answer decides both
    -- whether to fetch and whether "back to the chapter list" has anything to
    -- open.
    local list_is_on_screen = on_screen and index ~= nil

    local query = item.url:match("/chapter/%d+/metadata(.*)$") or ""
    local canonical_series_url = series_base .. "/chapters" .. query
    local series_url = self_url
    if not series_url or series_url:match("[?&]pageNumber=") or series_url:match("[?&]page=") then
        series_url = canonical_series_url
    end
    local title = self.catalog_title
    if not list_is_on_screen then
        -- The query string is carried over: this chapter came from the same
        -- server with the same parameters, so ask for its series the same way.
        series_url = canonical_series_url
        local fetched, at, feed_title = self:suwayomiSeriesChapters(item, series_url)
        if not fetched then return nil end
        chapters, index, title = fetched, at, feed_title
    end

    -- Re-opening a chapter is precisely what a tap on the chapter list does, so
    -- the reader calls back into the same path rather than keeping a second copy
    -- of the metadata fetch, the stream extraction and the resume rules.
    local open = function(entry)
        return self:openSuwayomiChapter(entry)
    end

    -- "Back to the chapter list" means closing the reader and nothing else
    -- exactly when the browser is already showing that list -- the case the
    -- button was written for, a chapter tapped in the series' own chapter list.
    -- It is not that case when the chapter was tapped somewhere else, History
    -- above all: there the browser holds a list of other books, and closing the
    -- reader lands on it, under a button that says it returns to the chapters.
    -- The list then has to be *opened* -- and opening it is the browser's own
    -- business: the item table that goes on screen, the title bar, the facet
    -- menu and the path the back button returns to are all its own. So the
    -- reader is handed the action rather than a URL to call updateCatalog with
    -- itself. Left nil in the case that needs nothing.
    local show_list
    if not list_is_on_screen then
        show_list = function()
            -- The name of the list the reader is about to see. The browser
            -- normally takes it from the row that was tapped, and there is no
            -- row here, so it is the feed's own title -- for a series chapter
            -- feed, the name of the series. Kept as a fallback for a feed that
            -- carries none.
            self.catalog_title = title or self.catalog_title
            self:updateCatalog(series_url)
            if self.markCatalogsStale then
                self:markCatalogsStale(series_url)
            end
        end
    end

    if list_is_on_screen then
        -- Seed the navigation cache from the already displayed catalog. Further
        -- pages are fetched only when the chooser needs neighbours past its end.
        local cache = self:suwayomiSeriesCache(series_url)
        if cache[series_url] and cache[series_url].seed_list == list then
            local loaded, at = self:suwayomiSeriesChapters(item, series_url)
            if loaded then chapters, index = loaded, at end
        else
            cache[series_url] = {
                chapters = chapters, title = title, next_url = hrefs.next, pages = 1,
                checked_at = os.time(), accessed_at = os.time(), seed_list = list,
            }
        end
    end
    local nav = { chapters = chapters, index = index, open = open, show_list = show_list }
    nav.ensure_neighbors = function(span)
        local loaded, at = self:suwayomiSeriesChapters(item, series_url, span)
        if loaded then nav.chapters, nav.index = loaded, at end
    end
    return nav
end

-- The chapters of `item`'s series, straight from the server's own chapter feed.
--
-- Only for the case where the list on screen cannot be trusted as that feed
-- (History above all), because it costs requests: the feed itself plus its
-- parsing. Kept per series for the rest of the session, so stepping through
-- several chapters of one series pays for it once, and switching chapters with
-- the chooser open costs nothing.
--
-- A series feed is paginated -- 100 chapters a page, with rel="next" -- so the
-- chapter being read may not be on the first page. The walk follows rel="next"
-- until it has the chapter in hand, which for a series of a few hundred
-- chapters is one or two extra requests, and it keeps what it read and where it
-- stopped, so the next chapter of the same series resumes the walk instead of
-- repeating it. Past SERIES_PAGE_LIMIT it stops and answers "no navigation":
-- better than a request per page while the reader waits on a tap.
--
-- Silent on failure, unlike genItemTableFromURL: nothing the reader did asked
-- for this feed, so it must not put an error in front of the page they are
-- reading. A nil here costs chapter navigation for this chapter and nothing
-- else -- which is exactly what every chapter had before the feature existed.
local SERIES_PAGE_LIMIT = 10

-- Bound long reading sessions and isolate navigation after account changes.
function OPDSBrowser:suwayomiSeriesCache(series_url)
    local auth = (self.root_catalog_username or "") .. "\0" .. (self.root_catalog_password or "")
    if self.suwayomi_series_auth ~= auth then
        self.suwayomi_series_cache = {}
        self.suwayomi_series_auth = auth
    end
    local cache = self.suwayomi_series_cache
    local size, oldest, oldest_at = 0
    for key, entry in pairs(cache) do
        size = size + 1
        if key ~= series_url and (not oldest or (entry.accessed_at or 0) < oldest_at) then
            oldest, oldest_at = key, entry.accessed_at or 0
        end
    end
    if not cache[series_url] and size >= 12 and oldest then cache[oldest] = nil end
    return cache
end

function OPDSBrowser:suwayomiSeriesChapters(item, series_url, neighbors)
    local cache = self:suwayomiSeriesCache(series_url)
    local series = cache[series_url]
    local timestamp = os.time()
    local previous, previous_index
    if series then
        for index, entry in ipairs(series.chapters) do
            if entry.url == item.url then previous_index = index; break end
        end
        local age = timestamp - (series.checked_at or 0)
        local terminal = not series.next_url and previous_index
            and #series.chapters - previous_index < (neighbors or 0)
        if age >= 300 or (terminal and age >= 30) then
            previous = series
            -- Retry is throttled even on failure, while the old navigation stays usable.
            previous.checked_at = timestamp
            series = nil
        end
    end
    if not series then
        series = { chapters = {}, next_url = series_url, pages = 0, checked_at = timestamp,
            seed_list = previous and previous.seed_list }
    end
    series.accessed_at = timestamp
    local failed = false
    local found_index
    while true do
        -- What is already in hand, before asking for more: this is the common
        -- case on every visit after the first, because the walk stops as soon
        -- as it has the chapter and leaves the rest of the series unread.
        for index, entry in ipairs(series.chapters) do
            if entry.url == item.url then
                found_index = index
                break
            end
        end
        if found_index and (#series.chapters - found_index >= (neighbors or 0)
            or not series.next_url or series.pages >= SERIES_PAGE_LIMIT) then
            cache[series_url] = series
            return series.chapters, found_index, series.title
        end
        if not series.next_url or series.pages >= SERIES_PAGE_LIMIT then break end

        local url = series.next_url
        series.visited = series.visited or {}
        if series.visited[url] then break end
        local ok, catalog = pcall(self.parseFeed, self, url, true)
        -- A failure ends the walk but keeps what was already read, and leaves
        -- the page to be asked for again rather than remembered as empty.
        if not ok or not catalog then
            failed = true
            logger.info(string.format("Suwayomi series: chapter feed failed at %s", url))
            break
        end
        -- The feed's own title, kept for the reader's way back to this list:
        -- the browser names a list after the row that was tapped, and the list
        -- opened *from the reader* has no row behind it to be named after. For
        -- a series chapter feed this is the series. Suwayomi sends a plain-text
        -- <title> and the parser hands that over as a string; a feed that sends
        -- something else (or nothing) simply leaves it unset, and the caller
        -- falls back to the title already on screen.
        if not series.title then
            local feed = catalog.feed or catalog
            local feed_title = feed and feed.title
            if type(feed_title) == "string" and feed_title ~= "" then
                series.title = feed_title
            end
        end
        -- genItemTableFromCatalog also writes the browser's own title, facets
        -- and search URL. The browser is still open underneath the reader and
        -- has to be handed back exactly as it was left, so those are put back.
        local title, facets, search = self.catalog_title, self.facet_groups, self.search_url
        local generated, menu_table = pcall(self.genItemTableFromCatalog, self, catalog, url)
        self.catalog_title, self.facet_groups, self.search_url = title, facets, search
        if not generated then failed = true; break end
        local known = {}
        for _, entry in ipairs(series.chapters) do known[entry.url] = true end
        for _, entry in ipairs(menu_table) do
            if self.isSuwayomiChapterEntry(entry) and not known[entry.url] then
                table.insert(series.chapters, entry)
                known[entry.url] = true
            end
        end
        -- The one success line here, and it is deliberate: without it a wrong
        -- chapter list on the device leaves no trace at all, so "the chooser
        -- showed two rows again" cannot be told apart from "the fetched list is
        -- short" by reading the log. This says the fetch happened, how much came
        -- back and from where. It costs nothing: logger is already an upvalue of
        -- this function, so the 60-upvalue ceiling is untouched.
        logger.info(string.format(
            "Suwayomi series: fetched %d chapter(s), %d page(s) so far, from %s",
            #series.chapters, series.pages + 1, url))
        series.pages = series.pages + 1
        series.visited[url] = true
        local hrefs = menu_table.hrefs
        series.next_url = type(hrefs) == "table" and hrefs.next or nil
    end
    if failed and previous and previous_index then
        previous.accessed_at = timestamp
        return previous.chapters, previous_index, previous.title
    end
    cache[series_url] = series
    if found_index then return series.chapters, found_index, series.title end
    -- Not in anything that was read, for one of two different reasons, and the
    -- log has to tell them apart.
    if series.next_url then
        logger.info(string.format("Suwayomi series: %s is beyond the %d page(s) read of %s",
            item.url, series.pages, series_url))
    else
        logger.info(string.format("Suwayomi series: %s is not in %s", item.url, series_url))
    end
    return nil
end

-- Fallback resume source: the History feed annotates each entry with
-- "Progress: N of M" in its <summary>, which the parser hands over as
-- item.content. Returns N, or nil when there is none -- the chapter listing
-- carries no such text, and "Progress: 0" means unread, so both are page one.
-- The number is the server's own progress semantics and is passed through
-- unchanged, exactly as the generic path passes acquisition.last_read.
function OPDSBrowser.suwayomiProgressFromItem(item)
    if type(item) ~= "table" then return nil end
    local content = type(item.content) == "string" and item.content or nil
    if not content then return nil end
    local progress = content:match("Progress:%s*(%d+)")
    if not progress then return nil end
    local n = tonumber(progress)
    if n and n > 0 then return n end
    return nil
end

-- Menu action on item long-press (dialog Edit / Delete catalog)
function OPDSBrowser:onMenuHold(item)
    if #self.paths > 0 then
        if type(item) ~= "table" then return true end
        local function showDetails()
            local info = type(item.content) == "string" and util.htmlToPlainTextIfHtml(item.content) or ""
            local body = item.text or ""
            if info ~= "" then
                body = body ~= "" and (body .. "\n\n" .. info) or info
            end
            if body == "" then return end
            UIManager:show(TextViewer:new{
                title = item.title or item.text or _("Information"),
                text = body,
            })
        end
        if self.isSuwayomiChapterEntry(item) then
            local series_base = item.url:match("^(.-)/chapter/%d+/metadata")
            local query = item.url:match("/chapter/%d+/metadata(.*)$") or ""
            local series_url = series_base and (series_base .. "/chapters" .. query) or nil
            local dialog
            local buttons = {}
            local row1 = {}
            if series_url then
                table.insert(row1, {
                    icon = "appbar.filebrowser",
                    no_vertical_sep = true,
                    callback = function()
                        UIManager:close(dialog)
                        NetworkMgr:runWhenConnected(function()
                            local raw_title = item.title or item.text
                            local clean_title = type(raw_title) == "string"
                                and (raw_title:match("^(.-):%s*%d") or raw_title)
                                or self.catalog_title
                            self.catalog_title = clean_title
                            self:updateCatalog(series_url)
                        end)
                    end,
                })
            end
            table.insert(row1, {
                icon = "chevron.first",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    self._next_chapter_opts = { from_start = true }
                    self:openSuwayomiChapter(item)
                end,
            })
            table.insert(row1, {
                icon = "appbar.navigation",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    self._next_chapter_opts = { choose_page = true }
                    self:openSuwayomiChapter(item)
                end,
            })
            table.insert(row1, {
                icon = "info",
                no_vertical_sep = true,
                callback = function()
                    UIManager:close(dialog)
                    showDetails()
                end,
            })
            table.insert(buttons, row1)
            dialog = ButtonDialog:new{
                title = item.text,
                title_align = "center",
                width_factor = 0.78,
                use_info_style = false,
                buttons = buttons,
            }
            UIManager:show(dialog)
            return true
        end
        showDetails()
        return true
    end
    if item.idx == 1 then return true end -- Downloads item
    local dialog
    dialog = ButtonDialog:new{
        title = item.text,
        title_align = "center",
        buttons = {
            {
                {
                    text = _("Force sync"),
                    callback = function()
                        UIManager:close(dialog)
                        NetworkMgr:runWhenConnected(function()
                            self.sync_force = true
                            self:checkSyncDownload(item.idx)
                        end)
                    end,
                },
                {
                    text = _("Sync"),
                    callback = function()
                        UIManager:close(dialog)
                        NetworkMgr:runWhenConnected(function()
                            self.sync_force = false
                            self:checkSyncDownload(item.idx)
                        end)
                    end,
                },
            },
            {},
            {
                {
                    text = _("Delete"),
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Delete OPDS catalog?"),
                            ok_text = _("Delete"),
                            ok_callback = function()
                                UIManager:close(dialog)
                                self:deleteCatalog(item)
                            end,
                        })
                    end,
                },
                {
                    text = _("Edit"),
                    callback = function()
                        UIManager:close(dialog)
                        self:addEditCatalog(item)
                    end,
                },
            },
            {
                {
                    text = L("Create shortcut", "创建快捷方式"),
                    callback = function()
                        UIManager:close(dialog)
                        self:createShortcut({ server = item.text, default_name = item.text })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    return true
end

-- Menu action on return-arrow tap (go to one-level upper catalog)
function OPDSBrowser:onReturn()
    if self._refresh_worker then
        self._refresh_worker:cancel()
    end
    self._nav_seq = (self._nav_seq or 0) + 1
    table.remove(self.paths)
    local path = self.paths[#self.paths]
    if path then
        -- return to last path
        self.catalog_title = path.title
        self:updateCatalog(path.url, true, nil, path.page)
    else
        -- return to root path, we simply reinit opdsbrowser
        self:init()
    end
    return true
end

-- Menu action on return-arrow long-press (return to root path)
function OPDSBrowser:onHoldReturn()
    self:init()
    return true
end

-- Menu action on next-page chevron tap (request and show more catalog entries)
function OPDSBrowser:onNextPage(fill_only)
    -- self.page_num comes from menu.lua
    local page_num = self.page_num
    -- fetch more entries until we fill out one page or reach the end
    while page_num == self.page_num do
        local hrefs = self.item_table.hrefs
        if hrefs and hrefs.next then
            if not self:appendCatalog(hrefs.next) then
                break  -- reach end of paging
            end
        else
            break
        end
    end
    if not fill_only then
        -- We also *do* want to paginate, so call the base class.
        Menu.onNextPage(self)
    end
    return true
end

function OPDSBrowser:showDownloadList()
    self.download_list = Menu:new{
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = self.showDownloadListItemDialog,
        _manager = self,
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = self.showDownloadListMenu
    }
    self.download_list.close_callback = function()
        UIManager:close(self.download_list)
        self.download_list = nil
        if self.download_list_updated then
            self.download_list_updated = nil
            self.item_table[1].mandatory = #self.downloads
            self:updateItems(1, true)
        end
    end
    self:updateDownloadListItemTable()
    UIManager:show(self.download_list)
end

function OPDSBrowser:showDownloadListMenu()
    local dialog
    dialog = ButtonDialog:new{
        buttons = {
            {{
                    text = _("Download all"),
                    callback = function()
                        UIManager:close(dialog)
                        self._manager:confirmDownloadDownloadList()
                    end,
                    align = "left",
            }},
            {{
                    text = _("Remove all"),
                    callback = function()
                        UIManager:close(dialog)
                        self._manager:confirmClearDownloadList()
                    end,
                    align = "left",
            }},
        },
        shrink_unneeded_width = true,
        anchor = function()
            return self.title_bar.left_button.image.dimen
        end,
    }
    UIManager:show(dialog)
end

function OPDSBrowser:updateDownloadListItemTable(item_table)
    if item_table == nil then
        item_table = {}
        for i, item in ipairs(self.downloads) do
            item_table[i] = {
                text      = item.file:gsub(".*/", ""),
                mandatory = item.catalog,
            }
        end
    end
    local title = T(_("Downloads (%1)"), #item_table)
    self.download_list:switchItemTable(title, item_table)
end

function OPDSBrowser:confirmDownloadDownloadList()
    UIManager:show(ConfirmBox:new{
        text = _("Download all books?\nExisting files will be overwritten."),
        ok_text = _("Download"),
        ok_callback = function()
            NetworkMgr:runWhenConnected(function()
                Trapper:wrap(function()
                    self:downloadDownloadList()
                end)
            end)
        end,
    })
end

function OPDSBrowser:confirmClearDownloadList()
    UIManager:show(ConfirmBox:new{
        text = _("Remove all downloads?"),
        ok_text = _("Remove"),
        ok_callback = function()
            for i in ipairs(self.downloads) do
                self.downloads[i] = nil
            end
            self.download_list_updated = true
            self._manager.updated = true
            self.download_list:close_callback()
        end,
    })
end

function OPDSBrowser:showDownloadListItemDialog(item)
    local dl_item = self._manager.downloads[item.idx]
    local textviewer
    local function remove_item()
        textviewer:onClose()
        table.remove(self._manager.downloads, item.idx)
        table.remove(self.item_table, item.idx)
        self._manager:updateDownloadListItemTable(self.item_table)
        self._manager.download_list_updated = true
        self._manager._manager.updated = true
    end
    local buttons_table = {
        {
            {
                text = _("Remove"),
                callback = function()
                    remove_item()
                end,
            },
            {
                text = _("Download"),
                callback = function()
                    local function file_downloaded_callback(local_path)
                        remove_item()
                        self._manager.file_downloaded_callback(local_path)
                    end
                    NetworkMgr:runWhenConnected(function()
                        self._manager:checkDownloadFile(dl_item.file, dl_item.url, dl_item.username, dl_item.password, file_downloaded_callback)
                    end)
                end,
            },
        },
        {}, -- separator
        {
            {
                text = _("Remove all"),
                callback = function()
                    textviewer:onClose()
                    self._manager:confirmClearDownloadList()
                end,
            },
            {
                text = _("Download all"),
                callback = function()
                    textviewer:onClose()
                    self._manager:confirmDownloadDownloadList()
                end,
            },
        },
    }
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local text = table.concat({
        TextBoxWidget.PTF_HEADER,
        TextBoxWidget.PTF_BOLD_START, _("Folder"), TextBoxWidget.PTF_BOLD_END, "\n",
        util.splitFilePathName(dl_item.file), "\n", "\n",
        TextBoxWidget.PTF_BOLD_START, _("File"), TextBoxWidget.PTF_BOLD_END, "\n",
        item.text, "\n", "\n",
        TextBoxWidget.PTF_BOLD_START, _("Description"), TextBoxWidget.PTF_BOLD_END, "\n",
        dl_item.info,
    })
    textviewer = TextViewer:new{
        title = dl_item.catalog,
        text = text,
        text_type = "book_info",
        buttons_table = buttons_table,
    }
    UIManager:show(textviewer)
    return true
end

-- Download whole download list
function OPDSBrowser:downloadDownloadList()
    local info = InfoMessage:new{ text = _("Downloading… (tap to cancel)") }
    UIManager:show(info)
    UIManager:forceRePaint()
    local completed, downloaded = Trapper:dismissableRunInSubprocess(function()
        local dl = {}
        for _, item in ipairs(self.downloads) do
            if self:downloadFile(item.file, item.url, item.username, item.password) then
                dl[item.file] = true
            end
        end
        return dl
    end, info)
    if completed then
        UIManager:close(info)
    end
    local dl_count = #self.downloads
    for i = dl_count, 1, -1 do
        local item = self.downloads[i]
        if downloaded and downloaded[item.file] then
            table.remove(self.downloads, i)
        elseif not completed then
            -- File existence is not proof that this task completed: it could
            -- be an older download. Keep unconfirmed jobs queued on cancellation.
            util.removeFile(item.file .. ".opdsforcomic.part")
        end
    end
    dl_count = dl_count - #self.downloads
    if dl_count > 0 then
        self:updateDownloadListItemTable()
        self.download_list_updated = true
        self._manager.updated = true
        UIManager:show(InfoMessage:new{ text = T(N_("1 book downloaded", "%1 books downloaded", dl_count), dl_count) })
    end
end

function OPDSBrowser:setMaxSyncDownload()
    local current_max_dl = self.settings.sync_max_dl or 50
    local spin = SpinWidget:new{
        title_text = "Set maximum sync size",
        info_text = "Set the max number of books to download at a time",
        value = current_max_dl,
        value_min = 0,
        value_max = 1000,
        value_step = 10,
        value_hold_step = 50,
        default_value = 50,
        wrap = true,
        ok_text = "Save",
        callback = function(spin)
            self.settings.sync_max_dl = spin.value
            self._manager.updated = true
        end,
    }
    UIManager:show(spin)
end

function OPDSBrowser:setSyncDir()
    local force_chooser_dir
    if Device:isAndroid() then
        force_chooser_dir = Device.home_dir
    end

    require("ui/downloadmgr"):new{
        onConfirm = function(inbox)
            logger.info("set opds sync folder", inbox)
            self.settings.sync_dir = inbox
            self._manager.updated = true
        end,
    }:chooseDir(force_chooser_dir)
end

-- Set string for desired filetypes
function OPDSBrowser:setSyncFiletypes(filetype_list)
    local input = self.settings.filetypes
    local dialog
    dialog = InputDialog:new{
        title = _("File types to sync"),
        description = _("A comma separated list of desired filetypes"),
        input_hint = _("epub, mobi"),
        input = input,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local str = dialog:getInputText()
                        self.settings.filetypes = str ~= "" and str or nil
                        self._manager.updated = true
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Helper function to get filename and set nil if using raw names
function OPDSBrowser:getFileName(item)
    local filename = item.title
    if item.author then
        filename = item.author .. " - " .. filename
    end
    local filename_orig = filename
    if self.root_catalog_raw_names then
        filename = nil
    end
    return util.replaceAllInvalidChars(filename), util.replaceAllInvalidChars(filename_orig)
end

function OPDSBrowser:updateFieldInCatalog(item, name, value)
    item[name] = value
    self._manager.updated = true
end

function OPDSBrowser:checkSyncDownload(idx)
    if self.settings.sync_dir then
        self.sync = true
        local info = InfoMessage:new{
            text = _("Synchronizing lists…"),
        }
        UIManager:show(info)
        UIManager:forceRePaint()
        if idx then
            self:fillPendingSyncs(self.servers[idx-1]) -- First item is "Downloads"
        else
            for _, item in ipairs(self.servers) do
                if item.sync then
                    self:fillPendingSyncs(item)
                end
            end
        end
        UIManager:close(info)
        if #self.pending_syncs > 0 then
            Trapper:wrap(function()
                self:downloadPendingSyncs()
            end)
        else
            UIManager:show(InfoMessage:new{
                text = _("Up to date!"),
            })
        end
        self.sync = false
    else
        UIManager:show(InfoMessage:new{
            text = _("Please choose a folder for sync downloads first"),
        })
    end
end

-- Add entries to self.pending_syncs
function OPDSBrowser:fillPendingSyncs(server)
    self.root_catalog_password  = server.password
    self.root_catalog_raw_names = server.raw_names
    self.root_catalog_username  = server.username
    self.root_catalog_title     = server.title
    self.sync_server            = server
    self.sync_server_list       = self.sync_server_list or {}
    self.sync_max_dl            = self.settings.sync_max_dl or 50

    local file_list
    local file_str = self.settings.filetypes
    local new_last_download = nil
    local dl_count = 1
    if file_str then
        file_list = {}
        for filetype in util.gsplit(file_str, ",") do
            file_list[util.trim(filetype)] = true
        end
    end
    local sync_list = self:getSyncDownloadList()
    if sync_list then
        for i, entry in ipairs(sync_list) do
            -- for project gutenberg
            local sub_table = {}
            local item
            if entry.url then
                sub_table = self:getSyncDownloadList(entry.url)
            end
            if #sub_table > 0 then
                -- The first element seems to be most compatible. Second element has most options
                item = sub_table[2] or sub_table[1]
            else
                item = entry
            end
            for j, link in ipairs(item.acquisitions) do
                -- Only save first link in case of several file types
                if i == 1 and j == 1 then
                    new_last_download = link.href
                end
                local filetype = self.getFiletype(link)
                if filetype then
                    if not file_str or file_list and file_list[filetype] then
                        local filename = self:getFileName(entry)
                        local download_path = self:getLocalDownloadPath(filename, filetype, link.href)
                        if dl_count <= self.sync_max_dl then -- Append only max_dl entries... may still have sync backlog
                            table.insert(self.pending_syncs, {
                                file = download_path,
                                url = link.href,
                                username = self.root_catalog_username,
                                password = self.root_catalog_password,
                                catalog = server.url,
                            })
                            dl_count = dl_count + 1
                        end
                        break
                    end
                end
            end
        end
    end
    self.sync_server_list[server.url] = true
    if new_last_download then
        logger.dbg("Updating opds last download for server", server.title, "to", new_last_download)
        self:updateFieldInCatalog(server, "last_download", new_last_download)
    end

end

-- Get list of books to download bigger than sync_max_dl
function OPDSBrowser:getSyncDownloadList(url_arg)
    local sync_table = {}
    local fetch_url = url_arg or self.sync_server.url
    local sub_table
    local up_to_date = false
    while #sync_table < self.sync_max_dl and not up_to_date do
        sub_table = self:genItemTableFromURL(fetch_url)
        -- timeout
        if #sub_table == 0 then
            return sync_table
        end
        local count = 1
        local acquisitions_empty = false
        -- For project gutenberg
        while #sub_table[count].acquisitions == 0 do
            if sub_table[count].url and util.stringEndsWith(sub_table[count].url, ".opds") then
                acquisitions_empty = true
                break
            end
            if count == #sub_table then
                return sync_table
            end
            count = count + 1
        end
        -- First entry in table is the newest
        -- If already downloaded, return
        local first_href
        if acquisitions_empty then
            first_href = sub_table[count].url
        else
            first_href = sub_table[1].acquisitions[1].href
        end
        if first_href == self.sync_server.last_download and not self.sync_force then
            return nil
        end
        local href
        for i, entry in ipairs(sub_table) do
            if acquisitions_empty then
                if i >= count then
                    href = entry.url
                else
                    href = nil
                end
            else
                href = entry.acquisitions[1].href
            end
            if href then
                if href == self.sync_server.last_download and not self.sync_force then
                    up_to_date = true
                    break
                else
                    table.insert(sync_table, entry)
                end
            end
        end
        if not sub_table.hrefs.next then
            break
        end
        fetch_url = sub_table.hrefs.next
    end
    return sync_table
end

-- Download pending syncs list
function OPDSBrowser:downloadPendingSyncs()
    local dl_list = self.pending_syncs
    local function dismissable_download()
        local info = InfoMessage:new{ text = _("Downloading… (tap to cancel)") }
        UIManager:show(info)
        UIManager:forceRePaint()
        local completed, downloaded, duplicate_list = Trapper:dismissableRunInSubprocess(function()
            local dl = {}
            local dupe_list = {}
            for _, item in ipairs(dl_list) do
                if self.sync_server_list[item.catalog] then
                    if lfs.attributes(item.file) and not self.sync_force then
                        table.insert(dupe_list, item)
                    else
                        if self:downloadFile(item.file, item.url, item.username, item.password) then
                            dl[item.file] = true
                        end
                    end
                end
            end
            return dl, dupe_list
        end, info)

        if completed then
            UIManager:close(info)
        end
        local dl_count = 0
        local dl_size = #dl_list
        local duplicates = {}
        for _, item in ipairs(duplicate_list or {}) do duplicates[item.file] = true end
        for i = dl_size, 1, -1 do
            local item = dl_list[i]
            if downloaded and downloaded[item.file] then
                dl_count = dl_count + 1
                table.remove(dl_list, i)
            elseif duplicates[item.file] then
                table.remove(dl_list, i)
            elseif not completed then
                util.removeFile(item.file .. ".opdsforcomic.part")
            end
        end
        local duplicate_count = duplicate_list and #duplicate_list or 0
        -- Make downloaded count timeout if there's a duplicate file prompt
        local timeout = nil
        if duplicate_count > 0 then
            timeout = 3
        end
        if dl_count > 0 then
            UIManager:show(InfoMessage:new{ text = T(N_("1 book downloaded", "%1 books downloaded", dl_count), dl_count), timeout = timeout,})
        end
        self._manager.updated = true
        return duplicate_list
    end

    local duplicate_list = dismissable_download()

    if duplicate_list and #duplicate_list > 0 then
        local textviewer
        local duplicate_files = { _("These files are already on the device:") }
        for _, entry in ipairs(duplicate_list) do
            table.insert(duplicate_files, entry.file)
        end
        local text = table.concat(duplicate_files, "\n")
        textviewer = TextViewer:new{
            title = _("Duplicate files"),
            text = text,
            buttons_table = {
                {
                    {
                        text = _("Do nothing"),
                        callback = function()
                            textviewer:onClose()
                        end
                    },
                    {
                        text = _("Overwrite"),
                        callback = function()
                            self.sync_force = true
                            textviewer:onClose()
                            for _, entry in ipairs(duplicate_list) do
                                table.insert(dl_list, entry)
                            end
                            Trapper:wrap(function()
                                dismissable_download()
                            end)
                        end
                    },
                    {
                        text = _("Download copies"),
                        callback = function()
                            self.sync_force = true
                            textviewer:onClose()
                            local copy_download_dir, original_dir, copies_dir, copy_download_path
                            copies_dir = "copies"
                            original_dir = util.splitFilePathName(duplicate_list[1].file)
                            copy_download_dir = original_dir .. copies_dir .. "/"
                            util.makePath(copy_download_dir)
                            for _, entry in ipairs(duplicate_list) do
                                local _, file_name = util.splitFilePathName(entry.file)
                                copy_download_path = copy_download_dir .. file_name
                                entry.file = copy_download_path
                                table.insert(dl_list, entry)
                            end
                            Trapper:wrap(function()
                                dismissable_download()
                            end)
                        end
                    },
                },
            },
        }
        UIManager:show(textviewer)
    end
end
return OPDSBrowser
