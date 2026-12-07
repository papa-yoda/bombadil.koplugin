local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local sha = require("ffi/sha2")
local ffiutil = require("ffi/util")
local socketutil = require("socketutil")
local util = require("util")

local Plugin = WidgetContainer:extend{ name = "readingtracker" }
local bundled_server = nil
local SETTINGS_KEY = "readingtracker_plugin"
local POLL_SECONDS = 60
local SYNC_TRIGGERS = {
    { key = "startup", text = "When the plugin starts", default = true, delay = 3 },
    { key = "resume", text = "When KOReader wakes", default = true, delay = 3 },
    { key = "network", text = "When the network connects", default = true, delay = 2 },
    { key = "annotations", text = "When annotations change", default = true, delay = 3 },
    { key = "periodic", text = "Every minute while awake", default = true, delay = POLL_SECONDS },
    { key = "close_document", text = "When a book closes", default = false },
    { key = "suspend", text = "When KOReader suspends", default = false },
}
local worker_running = false

local function request(server, token, path, method, data, sink, accept)
    local secure = server:sub(1, 8) == "https://"
    local transport = require(secure and "ssl.https" or "socket.http")
    local chunks = {}
    local headers = { Accept = accept or (sink and "application/octet-stream, application/epub+zip, application/vnd.comicbook+zip" or "application/json") }
    local body = data and json.encode(data)
    if token then headers.Authorization = "Bearer " .. token end
    if body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body)
    end

    socketutil:set_timeout(5, sink and 90 or 15)
    local called, ok, status = pcall(transport.request, {
        url = server .. path,
        method = method or "GET",
        headers = headers,
        source = body and ltn12.source.string(body) or nil,
        sink = sink or ltn12.sink.table(chunks),
        redirect = false,
        verify = secure and "peer" or nil,
        capath = secure and "/etc/ssl/certs" or nil,
        cafile = secure and lfs.attributes("/etc/ssl/certs/ca-certificates.crt")
            and "/etc/ssl/certs/ca-certificates.crt" or nil,
    })
    socketutil:reset_timeout()
    if not called or not ok then return nil end
    local value
    if not sink then
        local decoded, result = pcall(json.decode, table.concat(chunks))
        if decoded then value = result end
    end
    return tonumber(status), value
end

local function matches_file(path, delivery)
    if lfs.attributes(path, "size") ~= delivery.size_bytes then return false end
    local file = io.open(path, "rb")
    if not file then return false end
    local hash = sha.sha256()
    for chunk in function() return file:read(65536) end do hash(chunk) end
    file:close()
    return hash() == delivery.sha256
end

local function save_delivery(config, delivery)
    local folder = config.folder
    if not folder or not folder:match("^/") then return nil end
    if lfs.attributes(folder, "mode") ~= "directory" then
        lfs.mkdir(folder)
        if lfs.attributes(folder, "mode") ~= "directory" then return nil end
    end
    local filename = delivery.filename:gsub("[%c/\\:*?\"<>|]", "_")
    local extension = (delivery.fmt == "cbz") and ".cbz" or ".epub"
    if filename:sub(-#extension):lower() ~= extension then filename = filename .. extension end
    local path = folder .. "/" .. filename
    if matches_file(path, delivery) then return path end
    if lfs.symlinkattributes(path) then
        path = folder .. "/" .. filename:sub(1, -#extension - 1) .. "-" .. delivery.ebook_id:sub(1, 12) .. extension
        if matches_file(path, delivery) then return path end
        if lfs.symlinkattributes(path) then return nil end
    end

    local temp = path .. ".readingtracker-part"
    local file = io.open(temp, "wb")
    if not file then return nil end
    local write_ok = true
    local code = request(config.server, config.token, "/deliveries/" .. delivery.id, "GET", nil, function(chunk)
        if chunk and not file:write(chunk) then
            write_ok = false
            return nil, "Could not write ebook"
        end
        return 1
    end)
    local closed = file:close()
    if code == 200 and write_ok and closed and matches_file(temp, delivery)
            and not lfs.symlinkattributes(path) and os.rename(temp, path) then
        return path
    end
    os.remove(temp)
end

local function create_notes_root(folder)
    local mode = lfs.attributes(folder, "mode")
    if mode then return mode == "directory" end
    local parent = folder:match("^(.*)/[^/]+$")
    return parent and create_notes_root(parent ~= "" and parent or "/")
        and (lfs.mkdir(folder) or lfs.attributes(folder, "mode") == "directory")
end

local function note_path(folder, relative, create)
    local path = folder
    if create and not create_notes_root(folder) then return nil end
    if type(relative) ~= "string" or not relative:match("%.md$")
            or relative:match("^/") or relative:find("//", 1, true) then return nil end
    for part, slash in relative:gmatch("([^/]+)(/?)") do
        if part == "." or part == ".." or part:find('[%c\\:*?"<>|]') then return nil end
        path = path .. "/" .. part
        local mode = lfs.symlinkattributes(path, "mode")
        if slash == "/" then
            if not mode and create then
                lfs.mkdir(path)
                mode = lfs.symlinkattributes(path, "mode")
            end
            if mode and mode ~= "directory" then return nil end
        elseif mode and mode ~= "file" then
            return nil
        end
    end
    return path
end

local function prune_empty_parents(root, path)
    if lfs.symlinkattributes(root, "mode") ~= "directory" then return end
    local prefix = root .. "/"
    local parent = path:match("^(.*)/[^/]+$")
    while parent and parent:sub(1, #prefix) == prefix do
        local mode = lfs.symlinkattributes(parent, "mode")
        if mode and (mode ~= "directory" or not lfs.rmdir(parent)) then return end
        parent = parent:match("^(.*)/[^/]+$")
    end
end

local function save_note(config, path, entry, previous)
    local temporary
    for attempt = 1, 8 do
        local candidate = path .. ".readingtracker-" .. os.time() .. "-" .. attempt
        if lfs.mkdir(candidate) then
            temporary = candidate
            break
        end
    end
    if not temporary then return false end
    local part = temporary .. "/note"
    local file = io.open(part, "wb")
    local saved = false
    if file then
        local write_ok = true
        local code = request(config.server, config.token, "/notes/" .. entry.id, "GET", nil, function(chunk)
            if chunk and not file:write(chunk) then
                write_ok = false
                return nil, "Could not write note"
            end
            return 1
        end, "text/markdown")
        local closed = file:close()
        local mode = lfs.symlinkattributes(path, "mode")
        local safe = not mode or (mode == "file" and previous and matches_file(path, previous))
        saved = code == 200 and write_ok and closed and safe
            and matches_file(part, entry) and os.rename(part, path)
    end
    os.remove(part)
    lfs.rmdir(temporary)
    return saved
end

local function sync_notes(config, result)
    local code, manifest = request(config.server, config.token, "/notes")
    if code ~= 200 or type(manifest) ~= "table" or type(manifest.notes) ~= "table" then
        return "Could not load exported notes. Check Markdown export sync in Bombadil."
    end
    if manifest.enabled ~= true then return end
    if not config.notes_folder then return "Choose a Notes folder on this reader." end

    local previous = ((config.notes_copies or {})[config.server] or {})[config.notes_folder] or {}
    local copies, desired = {}, {}
    for relative, entry in pairs(previous) do copies[relative] = entry end
    for _, entry in ipairs(manifest.notes) do
        if type(entry) ~= "table" or not note_path(config.notes_folder, entry.path, false)
                or type(entry.id) ~= "string" or not entry.id:match("^[0-9a-f]+$") or #entry.id ~= 64
                or type(entry.sha256) ~= "string" or not entry.sha256:match("^[0-9a-f]+$") or #entry.sha256 ~= 64
                or type(entry.size_bytes) ~= "number" or entry.size_bytes < 0 or desired[entry.path] then
            return "The note manifest contains an invalid or obstructed path."
        end
        desired[entry.path] = true
    end

    local error_message
    result.notes_copies, result.notes_downloaded = copies, 0
    for _, entry in ipairs(manifest.notes) do
        local relative = entry.path
        local path = note_path(config.notes_folder, relative, true)
        local prior = copies[relative]
        local mode = path and lfs.symlinkattributes(path, "mode")
        if mode == "file" and matches_file(path, entry) then
            copies[relative] = entry
        elseif path and (not mode or (mode == "file" and prior and matches_file(path, prior)))
                and save_note(config, path, entry, prior) then
            copies[relative] = entry
            result.notes_downloaded = result.notes_downloaded + 1
        else
            error_message = error_message or ("Could not update note: " .. relative)
        end
    end
    if error_message then return error_message end

    for relative, entry in pairs(previous) do
        if not desired[relative] then
            local path = note_path(config.notes_folder, relative, false)
            local mode = path and lfs.symlinkattributes(path, "mode")
            if path and (not mode or (mode == "file" and matches_file(path, entry) and os.remove(path))) then
                prune_empty_parents(config.notes_folder, path)
                copies[relative] = nil
            else
                error_message = error_message or ("Kept an edited or obstructed note: " .. relative)
            end
        end
    end
    return error_message
end

local function annotation_key(entry)
    local function position_key(pos)
        if type(pos) == "table" then return { "point", pos.x, pos.y } end
        return { type(pos), pos or false }
    end
    return json.encode({ position_key(entry.pos0), position_key(entry.pos1), entry.datetime or false })
end

local function previous_annotations(encoded)
    if not encoded then return {} end
    local ok, annotations = pcall(json.decode, encoded)
    return ok and type(annotations) == "table" and annotations or {}
end

local function sync(config, pending, downloads, uploads, notes)
    local code, state = request(config.server, config.token, "/sync?cbz=true")
    if code == 401 then return { revoked = true, error = "Reader disconnected. Pair again." } end
    if code ~= 200 or type(state) ~= "table" then
        return { error = code and ("Sync request returned HTTP " .. code) or "Reading Tracker could not be reached." }
    end

    local result = { documents = {}, sent = {}, highlight_uploads = state.highlight_uploads }
    if downloads then
        for _, delivery in ipairs(state.deliveries or {}) do
            local path = save_delivery(config, delivery)
            if path then
                local status = request(config.server, config.token, "/deliveries/" .. delivery.id .. "/received", "POST")
                if status == 204 then
                    result.documents[path] = delivery.ebook_id
                else
                    result.error = result.error or "Could not confirm ebook delivery."
                end
            else
                result.error = result.error or "Could not save an ebook. Check the download folder and connection."
            end
        end
    end

    if uploads and next(pending) and not state.highlight_uploads then
        result.error = result.error or "Highlight uploads are disabled for this reader."
    elseif uploads and state.highlight_uploads then
        for document, snapshot in pairs(pending) do
            local present, removed = {}, {}
            for _, entry in ipairs(snapshot.annotations) do present[annotation_key(entry)] = true end
            for _, entry in ipairs(previous_annotations((config.snapshots or {})[document])) do
                if not present[annotation_key(entry)] then
                    removed[#removed + 1] = { pos0 = entry.pos0, pos1 = entry.pos1, datetime = entry.datetime }
                end
            end
            local function send_batches(field, entries)
                for first = 1, #entries, 50 do
                    local batch = {}
                    for i = first, math.min(first + 49, #entries) do batch[#batch + 1] = entries[i] end
                    local status, response = request(config.server, config.token, "/highlights", "POST", {
                        document = document, ebook_id = snapshot.ebook_id, filename = snapshot.filename,
                        [field] = batch,
                    })
                    if status ~= 200 then
                        local detail = type(response) == "table" and response.detail
                        result.error = result.error or (type(detail) == "string" and detail
                            or (status and ("Highlight sync returned HTTP " .. status) or "Highlight sync lost its connection."))
                        return false
                    end
                end
                return true
            end
            if #removed > 0 and not state.highlight_deletions then
                result.error = result.error or "Update Reading Tracker to sync highlight deletions."
            elseif send_batches("annotations", snapshot.annotations) and send_batches("removed", removed) then
                result.sent[#result.sent + 1] = document
            end
        end
    end
    if notes then
        local note_error = sync_notes(config, result)
        result.error = result.error or note_error
    end
    return result
end

local function read_config()
    return G_reader_settings:readSetting(SETTINGS_KEY, {})
end

local function save_config(config)
    G_reader_settings:saveSetting(SETTINGS_KEY, config)
    G_reader_settings:flush()
end

local function trigger_enabled(config, trigger, transfer)
    if transfer == "notes" and not config.sync_notes then return false end
    local triggers = config.sync_triggers or {}
    local value = (triggers[transfer] or {})[trigger.key]
    if value ~= nil then return value end
    local legacy = triggers[trigger.key]
    if transfer ~= "notes" and legacy ~= nil then return legacy end
    return trigger.default
end

local function any_trigger_enabled(config, trigger)
    return trigger_enabled(config, trigger, "downloads") or trigger_enabled(config, trigger, "uploads")
        or trigger_enabled(config, trigger, "notes")
end

local function count_entries(entries)
    local count = 0
    for _ in pairs(entries or {}) do count = count + 1 end
    return count
end

local function record_sync(config, label, result)
    local history = config.sync_history or {}
    local entry = {
        time = os.time(), trigger = label, error = result.error,
        downloads = count_entries(result.documents), uploads = #(result.sent or {}),
        notes = result.notes_downloaded or 0,
    }
    config.sync_history = history
    table.insert(history, 1, entry)
    if #history > 5 then table.remove(history) end
    if not entry.error then config.last_sync_success = entry.time end
    save_config(config)
end

local function default_folder()
    local home = G_reader_settings:readSetting("home_dir") or G_reader_settings:readSetting("lastdir")
    if home and home:match("^/") then return home:gsub("/+$", "") .. "/Reading Tracker" end
    local data = DataStorage:getDataDir()
    return data:match("^/") and data .. "/Reading Tracker" or lfs.currentdir() .. "/Reading Tracker"
end

local function notify(message)
    UIManager:show(InfoMessage:new{ text = message, timeout = 4 })
end

local function background(task, callback)
    if worker_running then return false end
    worker_running = true
    local pid, fd = ffiutil.runInSubProcess(function(_, write_fd)
        local success, value = pcall(task)
        ffiutil.writeToFD(write_fd, json.encode(success and value or { offline = true }), true)
    end, true)
    if not pid then
        worker_running = false
        callback({ offline = true })
        return true
    end

    local function collect()
        if not ffiutil.isSubProcessDone(pid) then UIManager:scheduleIn(1, collect) end
    end
    local function check()
        local done = ffiutil.isSubProcessDone(pid)
        if not done and ffiutil.getNonBlockingReadSize(fd) == 0 then
            UIManager:scheduleIn(0.25, check)
            return
        end
        local raw = ffiutil.readAllFromFD(fd)
        if not done then UIManager:scheduleIn(1, collect) end
        worker_running = false
        local ok, value = pcall(json.decode, raw)
        callback(ok and value or { offline = true })
    end
    UIManager:scheduleIn(0.25, check)
    return true
end

function Plugin:init()
    self.ui.menu:registerToMainMenu(self)
    self.sync_triggers = {}
    self.sync_tasks = {}
    for _, trigger in ipairs(SYNC_TRIGGERS) do
        local key = trigger.key
        self.sync_triggers[key] = trigger
        if trigger.delay then
            self.sync_tasks[key] = function()
                self:runTrigger(key)
                if key == "periodic" then self:scheduleTrigger(key) end
            end
        end
    end
    self:scheduleTrigger("startup")
    self:scheduleTrigger("periodic")
end

function Plugin:runTrigger(key)
    if self.closed then return end
    local config = read_config()
    local trigger = self.sync_triggers[key]
    local downloads = trigger_enabled(config, trigger, "downloads")
    local uploads = trigger_enabled(config, trigger, "uploads")
    local notes = trigger_enabled(config, trigger, "notes")
    if downloads or uploads or notes then self:syncNow(false, trigger.text, downloads, uploads, notes) end
end

function Plugin:scheduleTrigger(key, delay)
    local task = self.sync_tasks[key]
    local trigger = self.sync_triggers[key]
    UIManager:unschedule(task)
    if not self.closed and not self.suspended and any_trigger_enabled(read_config(), trigger) then
        UIManager:scheduleIn(delay or trigger.delay, task)
    end
end

function Plugin:cancelScheduledSyncs()
    for _, task in pairs(self.sync_tasks) do
        UIManager:unschedule(task)
    end
end

function Plugin:onResume()
    self.suspended = false
    self:scheduleTrigger("resume")
    self:scheduleTrigger("periodic")
end

function Plugin:onNetworkConnected()
    self:scheduleTrigger("network")
end

function Plugin:onSuspend()
    self.suspended = true
    self:captureHighlights()
    self:cancelScheduledSyncs()
    self:runTrigger("suspend")
end

function Plugin:onAnnotationsModified()
    self:captureHighlights()
    self:scheduleTrigger("annotations")
end

function Plugin:onCloseDocument()
    self:captureHighlights()
    self:runTrigger("close_document")
end

function Plugin:onCloseWidget()
    self.closed = true
    self:cancelScheduledSyncs()
end

function Plugin:captureHighlights()
    local config = read_config()
    if not config.token or config.highlight_uploads == false then return end
    local path = self.ui.document and self.ui.document.file
    local items = self.ui.annotation and self.ui.annotation.annotations
    if not path or not items then return end
    self.document_hashes = self.document_hashes or {}
    if not self.document_hashes[path] then self.document_hashes[path] = util.partialMD5(path) end
    local document = self.document_hashes[path]
    if type(document) ~= "string" or not document:match("^%x+$") or #document ~= 32 then return end

    local function position(value)
        if type(value) == "string" or type(value) == "number" then return value end
        if type(value) == "table" and type(value.x) == "number" and type(value.y) == "number" then
            return { x = value.x, y = value.y }
        end
    end
    local annotations = {}
    for _, item in ipairs(items) do
        local pos0 = position(item.pos0)
        if type(item.text) == "string" and item.text:match("%S") and pos0 then
            annotations[#annotations + 1] = {
                pos0 = pos0, pos1 = position(item.pos1),
                datetime = item.datetime, text = item.text, note = item.note,
                chapter = item.chapter, pageno = tonumber(item.pageno),
            }
        end
    end
    local encoded = json.encode(annotations)
    config.snapshots = config.snapshots or {}
    config.pending = config.pending or {}
    local pending = config.pending[document]
    if pending and pending.encoded == encoded then return end
    if not pending and (config.snapshots[document] == encoded
            or (#annotations == 0 and not config.snapshots[document])) then return end
    config.pending[document] = {
        encoded = encoded, annotations = annotations,
        ebook_id = (config.documents or {})[path], filename = path:match("([^/]+)$"),
    }
    save_config(config)
end

function Plugin:syncNow(manual, label, downloads, uploads, notes)
    if manual then label, downloads, uploads = "Manual sync", true, true end
    if worker_running then
        if manual then notify("Reading Tracker sync is already in progress.") end
        return
    end
    local config = read_config()
    if not config.token then
        if manual then notify("Pair this reader first.") end
        return
    end
    notes = config.sync_notes and (manual or notes)
    if uploads then self:captureHighlights() end
    if not NetworkMgr:isConnected() then
        record_sync(read_config(), label, { error = "Wi-Fi is disconnected." })
        if manual then notify("Connect to Wi-Fi and try again.") end
        return
    end

    config = read_config()
    local pending = {}
    for document, snapshot in pairs(config.pending or {}) do pending[document] = snapshot end
    if uploads and next(pending) then
        -- A request may reach the server before its response is lost. Keep those identities
        -- so a newer snapshot can still remove them, even after restarting the plugin.
        config.snapshots = config.snapshots or {}
        for document, snapshot in pairs(pending) do
            local attempted = previous_annotations(config.snapshots[document])
            local known = {}
            for _, entry in ipairs(attempted) do known[annotation_key(entry)] = true end
            for _, entry in ipairs(snapshot.annotations) do
                local key = annotation_key(entry)
                if not known[key] then
                    attempted[#attempted + 1] = entry
                    known[key] = true
                end
            end
            config.snapshots[document] = json.encode(attempted)
        end
        save_config(config)
    end
    background(function() return sync(config, pending, downloads, uploads, notes) end, function(result)
        local current = read_config()
        if current.token ~= config.token then return end
        if result.revoked then
            current.token = nil
            notify("Reading Tracker disconnected this reader. Pair again in the plugin menu.")
        elseif result.offline then
            result.error = "Reading Tracker could not be reached."
        elseif result.highlight_uploads ~= nil then
            current.highlight_uploads = result.highlight_uploads
            current.documents = current.documents or {}
            current.pending = current.pending or {}
            current.snapshots = current.snapshots or {}
            for path, id in pairs(result.documents or {}) do
                current.documents[path] = id
            end
            for _, document in ipairs(result.sent or {}) do
                if pending[document] then
                    current.snapshots[document] = pending[document].encoded
                    if current.pending[document] and current.pending[document].encoded == pending[document].encoded then
                        current.pending[document] = nil
                    end
                end
            end
        end
        if result.notes_copies then
            current.notes_copies = current.notes_copies or {}
            current.notes_copies[config.server] = current.notes_copies[config.server] or {}
            current.notes_copies[config.server][config.notes_folder] = result.notes_copies
        end
        record_sync(current, label, result)
        if manual and not result.revoked then notify(result.error or "Reading Tracker sync finished.") end
    end)
end

local function prompt(title, hint, initial, on_save)
    local dialog
    dialog = InputDialog:new{
        title = title, input = initial or "", input_hint = hint,
        buttons = {{
            { text = "Cancel", callback = function() UIManager:close(dialog) end },
            { text = "Continue", is_enter_default = true, callback = function()
                local value = dialog:getInputText():match("^%s*(.-)%s*$")
                UIManager:close(dialog)
                on_save(value)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:finishPairing(server, token, name)
    local config = read_config()
    config.server, config.token, config.name = server, token, name
    config.folder = config.folder or default_folder()
    config.documents, config.pending, config.snapshots = {}, {}, {}
    config.highlight_uploads = nil
    config.sync_history, config.last_sync_success = nil, nil
    save_config(config)
    notify("Paired with Reading Tracker.")
    self:scheduleTrigger("startup", 1)
end

function Plugin:requestPairing(server)
    local previous = read_config()
    if previous.token then
        notify("This reader is already paired.")
        return
    end
    server = server or bundled_server or previous.server
    if not server then
        prompt("Reading Tracker server URL", "http://server:port/api/koreader", nil, function(address)
            address = address:gsub("/+$", "")
            if not address:match("^https?://[^/%s@?#]+/api/koreader$") then
                notify("Enter the plugin server URL shown in Reading Tracker.")
                return
            end
            self:requestPairing(address)
        end)
        return
    end
    if not NetworkMgr:isConnected() then
        notify("Connect to Wi-Fi before pairing.")
        return
    end
    if self.pairing_message then
        UIManager:close(self.pairing_message)
        self.pairing_message = nil
    end
    self.pairing_attempt = nil
    local name = previous.name or "KOReader"
    if not background(function()
        local status, result = request(server, nil, "/pairing-requests", "POST", { name = name })
        return { status = status, data = result }
    end, function(result)
        if self.closed then return end
        local data = result.data
        if result.status ~= 201 or not data or not data.id or not data.secret or not data.code then
            notify(data and type(data.detail) == "string" and data.detail
                or "Could not reach Reading Tracker. Check Wi-Fi and the plugin server address.")
            return
        end
        self.pairing_attempt = data.id
        local deadline = os.time() + 600
        self.pairing_message = InfoMessage:new{
            text = "Pairing code: " .. data.code .. "\n\nIn Reading Tracker, open Settings → KOReader → Pair reader, then find and approve this code.",
        }
        UIManager:show(self.pairing_message)
        local function check()
            if self.closed or self.pairing_attempt ~= data.id then return end
            local function finish(message)
                self.pairing_attempt = nil
                if self.pairing_message then UIManager:close(self.pairing_message) end
                self.pairing_message = nil
                if message then notify(message) end
            end
            if os.time() >= deadline then
                finish("Pairing expired. Start again from the Reading Tracker menu.")
                return
            end
            if not background(function()
                local status, state = request(server, data.secret, "/pairing-requests/" .. data.id)
                return { status = status, approved = state and state.approved }
            end, function(state)
                if self.closed or self.pairing_attempt ~= data.id then return end
                if state.approved then
                    finish()
                    self:finishPairing(server, data.secret, name)
                elseif state.status == 404 then
                    finish("Pairing expired. Start again from the Reading Tracker menu.")
                else
                    UIManager:scheduleIn(4, check)
                end
            end) then UIManager:scheduleIn(4, check) end
        end
        UIManager:scheduleIn(2, check)
    end) then notify("A sync is in progress. Try again in a moment.") end
end

function Plugin:pairWithCode()
    local previous = read_config()
    prompt("Reading Tracker server URL", "http://server:port/api/koreader", bundled_server or previous.server, function(server)
        server = server:gsub("/+$", "")
        if not server:match("^https?://[^/%s@?#]+/api/koreader$") then
            notify("Enter the plugin server URL shown in Reading Tracker.")
            return
        end
        prompt("Name this reader", "For example, Kobo", previous.name, function(name)
            if name == "" then return end
            prompt("Pairing code", "Get a code from Reading Tracker", nil, function(code)
                if not NetworkMgr:isConnected() then
                    notify("Connect to Wi-Fi before pairing.")
                    return
                end
                if not background(function()
                    local status, response = request(server, nil, "/pair", "POST", { code = code, name = name })
                    return { status = status, token = response and response.token, detail = response and response.detail }
                end, function(result)
                    if result.status ~= 201 or not result.token then
                        notify(type(result.detail) == "string" and result.detail or "Could not pair with Reading Tracker.")
                        return
                    end
                    self:finishPairing(server, result.token, name)
                end) then notify("A sync is in progress. Try again in a moment.") end
            end)
        end)
    end)
end

local function sync_time(timestamp)
    return timestamp and os.date("%Y-%m-%d %H:%M", timestamp) or "Never"
end

function Plugin:triggerMenu(transfer)
    local items = {}
    for _, trigger in ipairs(SYNC_TRIGGERS) do
        local option = trigger
        items[#items + 1] = {
            text = option.text,
            keep_menu_open = true,
            checked_func = function() return trigger_enabled(read_config(), option, transfer) end,
            callback = function()
                local config = read_config()
                local enabled = not trigger_enabled(config, option, transfer)
                config.sync_triggers = config.sync_triggers or {}
                config.sync_triggers[transfer] = config.sync_triggers[transfer] or {}
                config.sync_triggers[transfer][option.key] = enabled
                save_config(config)
                if option.key == "periodic" then
                    self:scheduleTrigger("periodic")
                elseif not any_trigger_enabled(config, option) and self.sync_tasks[option.key] then
                    UIManager:unschedule(self.sync_tasks[option.key])
                end
            end,
        }
    end
    return items
end

function Plugin:statusMenu()
    local items = {
        { text_func = function()
            return "Last successful sync: " .. sync_time(read_config().last_sync_success)
        end },
        { text_func = function()
            return "Books with pending highlights: " .. count_entries(read_config().pending)
        end },
        { text = "Retry sync", separator = true, callback = function() self:syncNow(true) end },
    }
    for _, entry in ipairs(read_config().sync_history or {}) do
        local attempt = entry
        items[#items + 1] = {
            text = sync_time(attempt.time) .. " · " .. attempt.trigger .. (attempt.error and " (failed)" or ""),
            keep_menu_open = true,
            callback = function()
                local details = string.format("Ebooks received: %d\nHighlight sets synced: %d\nNotes received: %d",
                    attempt.downloads, attempt.uploads, attempt.notes or 0)
                if attempt.error then details = details .. "\n" .. attempt.error end
                UIManager:show(InfoMessage:new{ text = details })
            end,
        }
    end
    return items
end

function Plugin:addToMainMenu(menu_items)
    menu_items.readingtracker = {
        text = "Reading Tracker", sorting_hint = "tools",
        sub_item_table = {
            { text = "Pair reader", callback = function() self:requestPairing() end },
            { text = "Pair with a typed code", callback = function() self:pairWithCode() end },
            { text = "Sync now", callback = function() self:syncNow(true) end },
            { text = "Sync status", sub_item_table_func = function() return self:statusMenu() end },
            { text = "Sync triggers", sub_item_table = {
                { text = "Ebook downloads", sub_item_table = self:triggerMenu("downloads") },
                { text = "Highlight uploads", sub_item_table = self:triggerMenu("uploads") },
                { text = "Notes", enabled_func = function() return read_config().sync_notes == true end,
                    sub_item_table = self:triggerMenu("notes") },
            } },
            { text = "Sync Notes", keep_menu_open = true,
                checked_func = function() return read_config().sync_notes == true end,
                callback = function()
                    local config = read_config()
                    config.sync_notes = not config.sync_notes
                    config.notes_folder = config.notes_folder or (default_folder() .. "/Notes")
                    save_config(config)
                    self:scheduleTrigger("periodic")
                    if config.sync_notes then self:scheduleTrigger("startup", 1) end
                end },
            { text = "Notes folder", callback = function()
                local config = read_config()
                prompt("Notes folder", "/path/to/folder", config.notes_folder or (default_folder() .. "/Notes"), function(folder)
                    if not folder:match("^/.+") or folder:find("[%c]") then
                        notify("Enter a full folder path on this reader.")
                        return
                    end
                    local current = read_config()
                    current.notes_folder = folder:gsub("/+$", "")
                    save_config(current)
                end)
            end },
            { text = "Set download folder", callback = function()
                prompt("Download folder", "/path/to/folder", read_config().folder or default_folder(), function(folder)
                    if not folder:match("^/.+") then
                        notify("Enter a full folder path on this reader.")
                        return
                    end
                    local config = read_config()
                    config.folder = folder:gsub("/+$", "")
                    save_config(config)
                end)
            end },
        },
    }
end

return Plugin
