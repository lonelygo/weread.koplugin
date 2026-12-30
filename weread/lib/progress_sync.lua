local BookStore = require("weread.lib.book_store")
local PositionMapper = require("weread.lib.position_mapper")
local RemoteProgress = require("weread.lib.remote_progress")

local logger = require("weread.lib.logger").scoped("ProgressSync")

local ProgressSync = {}
ProgressSync.__index = ProgressSync

local OPEN_DELAY_SECONDS = 0.6
local RESUME_RECHECK_SECONDS = 5 * 60
local PULL_RETRY_DELAY_SECONDS = 15
local PULL_MAX_RETRIES = 3
local RECONCILE_RETRY_SECONDS = 15
local SAME_THRESHOLD_PERCENT = 2
local SOURCE_CONFLICT_THRESHOLD_PERCENT = 2
local MAX_SAVED_REMOTE_RELOAD_ATTEMPTS = 1

local function log(level, ...)
    if type(logger[level]) == "function" then
        logger[level](...)
    end
end

local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = copy(item) end
    return result
end

local function is_mp_book(book_id)
    return tostring(book_id or ""):sub(1, 7) == "MP_WXS_"
end

local function document_path(document)
    if not document then return nil end
    return document.file
        or (type(document.getFilePath) == "function" and document:getFilePath())
end

local function position_identity(account_id, book_id, position)
    position = type(position) == "table" and position or {}
    return table.concat({
        tostring(account_id or ""),
        tostring(book_id or position.book_id or ""),
        tostring(position.captured_at or ""),
        tostring(position.chapter_uid or ""),
        tostring(position.chapter_index or ""),
        tostring(position.chapter_offset or ""),
        tostring(position.percent or ""),
    }, "|")
end

local function positions_match(left, right)
    return PositionMapper.same_position(left, right)
end

local function has_physical_position(position)
    if type(PositionMapper.has_physical_position) == "function" then
        return PositionMapper.has_physical_position(position)
    end
    return type(position) == "table"
        and position.has_chapter_offset ~= false
        and position.chapter_uid ~= nil
        and position.chapter_offset ~= nil
end

local function positions_aligned(left, right, threshold)
    if positions_match(left, right) then return true end
    if has_physical_position(left) and has_physical_position(right) then
        return false
    end
    local left_uid = type(left) == "table" and left.chapter_uid or nil
    local right_uid = type(right) == "table" and right.chapter_uid or nil
    if left_uid ~= nil and right_uid ~= nil
        and tostring(left_uid) ~= tostring(right_uid) then
        return false
    end
    return math.abs((tonumber(left and left.percent) or 0)
        - (tonumber(right and right.percent) or 0))
        <= math.max(0, tonumber(threshold) or SAME_THRESHOLD_PERCENT)
end

local function live_report_position(book_id, local_position, remote_position)
    local position = {
        book_id = tostring(book_id or remote_position.book_id or ""),
        percent = tonumber(remote_position.percent or remote_position.progress) or 0,
        chapter_uid = remote_position.chapter_uid,
        chapter_idx = tonumber(remote_position.chapter_idx) or 0,
        chapter_offset = tonumber(remote_position.chapter_offset),
        summary = tostring(local_position.summary or ""),
        captured_at = local_position.captured_at,
        has_chapter_offset = true,
        safe = true,
    }
    position._confirmed_remote_proxy = true
    return position
end

function ProgressSync:new(options)
    options = options or {}
    assert(options.settings, "progress sync settings are required")
    assert(options.client, "progress sync client is required")
    assert(options.scheduler, "progress sync scheduler is required")
    assert(type(options.get_document) == "function", "get_document callback is required")
    assert(type(options.detect_book) == "function", "detect_book callback is required")
    assert(type(options.get_book) == "function", "get_book callback is required")
    assert(type(options.get_chapters) == "function", "get_chapters callback is required")
    assert(type(options.get_file_context) == "function", "get_file_context callback is required")
    assert(type(options.run_online) == "function", "run_online callback is required")
    assert(type(options.upload_position) == "function", "upload_position callback is required")
    assert(type(options.goto_fraction) == "function", "goto_fraction callback is required")
    assert(type(options.open_chapter) == "function", "open_chapter callback is required")

    local object = {
        settings = options.settings,
        library_db = options.library_db,
        client = options.client,
        scheduler = options.scheduler,
        get_document = options.get_document,
        get_footer = options.get_footer,
        detect_book = options.detect_book,
        get_book = options.get_book,
        get_chapters = options.get_chapters,
        refresh_catalog = options.refresh_catalog,
        get_file_context = options.get_file_context,
        run_online = options.run_online,
        request_sync_callback = options.request_sync,
        upload_position = options.upload_position,
        goto_fraction = options.goto_fraction,
        open_chapter = options.open_chapter,
        is_online = options.is_online or function() return true end,
        on_choice = options.on_choice,
        notify = options.notify or function() end,
        now = options.now or os.time,
        state = "idle",
        generation = 0,
        pull_retry_token = 0,
        dirty = false,
        verified = false,
        sync_request_token = 0,
    }
    return setmetatable(object, self)
end

function ProgressSync:_config()
    return self.settings:get("sync", {})
end

function ProgressSync:_account_id()
    local account = self.settings:get("account", {})
    return type(account) == "table" and tostring(account.user_vid or "") or ""
end

function ProgressSync:_account_key()
    if self.library_db and type(self.library_db.accountKey) == "function" then
        return self.library_db:accountKey()
    end
    return self:_account_id()
end

function ProgressSync:_confirmed_positions(book)
    if type(book) ~= "table" then return nil end
    local account_id = self:_account_id()
    if account_id == "" then return nil end
    if type(book.last_confirmed_position) == "table"
        and tostring(book.last_confirmed_account or "") == account_id then
        return book.last_confirmed_position,
            type(book.last_confirmed_remote_position) == "table"
                and book.last_confirmed_remote_position
                or book.last_confirmed_position
    end
end

function ProgressSync:_remember_confirmed(book_id, local_position, remote_position)
    if type(local_position) ~= "table" or type(remote_position) ~= "table" then
        return false
    end
    local account_id = self:_account_id()
    if account_id == "" then return false end
    return self:_persist(book_id, {
        last_confirmed_position = local_position,
        last_confirmed_remote_position = remote_position,
        last_confirmed_account = account_id,
    })
end

-- Determine which side moved since the last position that both KOReader and
-- WeRead explicitly confirmed. This makes backwards movement on another
-- device visible while an offline-only local advance can continue silently.
function ProgressSync:_position_changes(book, local_position, remote)
    local local_baseline, remote_baseline = self:_confirmed_positions(book)
    if not local_baseline then return nil end
    return {
        local_baseline = local_baseline,
        remote_baseline = remote_baseline,
        local_changed = not positions_match(local_position, local_baseline),
        remote_changed = not positions_match(remote, remote_baseline),
    }
end

function ProgressSync:_matches_confirmed_pair(book, local_position, remote)
    local changes = self:_position_changes(book, local_position, remote)
    return changes ~= nil
        and not changes.local_changed
        and not changes.remote_changed
end

function ProgressSync:_requires_choice(book, local_position, remote)
    if positions_match(local_position, remote) then return false end
    if self:_config().ask_on_conflict == false then return false end
    local changes = self:_position_changes(book, local_position, remote)
    if changes then
        -- The cloud moved either forwards or backwards. Ask unless the local
        -- side reached exactly the same physical place.
        return changes.remote_changed
    end
    -- Without an account-scoped common point there is no safe direction to
    -- overwrite: a numerically lower cloud position may be a deliberate
    -- rewind on another device.
    return true
end

function ProgressSync:_note_offline_movement(position)
    if type(position) ~= "table" or self.is_online() then return end
    self.offline_movement = {
        generation = self.generation,
        account = self:_account_id(),
        book_id = tostring(position.book_id or self.current_book_id or ""),
        position = copy(position),
    }
end

function ProgressSync:_clear_offline_movement(book_id, position)
    local movement = self.offline_movement
    if not movement or tostring(movement.book_id) ~= tostring(book_id or "") then return end
    if position and not positions_match(movement.position, position) then return end
    self.offline_movement = nil
end

function ProgressSync:has_offline_movement()
    local movement = self.offline_movement
    return movement ~= nil
        and movement.generation == self.generation
        and movement.account == self:_account_id()
        and movement.book_id ~= ""
        and movement.book_id == tostring(self.current_book_id or "")
end

function ProgressSync:_pending_identity(book_id, book)
    if type(book) ~= "table" or type(book.pending_upload_position) ~= "table" then
        return nil
    end
    return tostring(book.pending_upload_id or position_identity(
        book.pending_upload_account,
        book_id,
        book.pending_upload_position
    ))
end

function ProgressSync:_pending_matches(book_id, identity)
    local book = BookStore.getReading(self.settings, book_id)
    return type(book) == "table"
        and tostring(book.pending_upload_account or "") == self:_account_id()
        and self:_pending_identity(book_id, book) == tostring(identity or "")
end

function ProgressSync:_clear_pending_if_matches(book_id, identity, patch)
    if not self:_pending_matches(book_id, identity) then return false end
    patch = copy(patch or {})
    patch.pending_upload_position = false
    patch.pending_upload_reason = false
    patch.pending_upload_account = false
    patch.pending_upload_id = false
    patch.pending_upload_blocked = false
    patch.pending_upload_remote = false
    patch.pending_upload_conflict_id = false
    patch.pending_upload_prompted = false
    patch.pending_upload_decision = false
    patch.pending_upload_retry_after = false
    return self:_persist(book_id, patch)
end

function ProgressSync:_note_sync_ack()
    require("weread.lib.sync_status").noteAck({
        settings = self.settings,
        library_db = self.library_db,
    }, self.now())
end

-- A successful live reading-time write normally carries its exact local
-- position. A confirmed cloud proxy preserves the already-resolved local/cloud
-- pair instead of collapsing KOReader page quantization back into the cloud.
function ProgressSync:on_live_position_ack(book_id, sent_position, account_key)
    book_id = tostring(book_id or "")
    local expected_account = tostring(self:_account_key() or "")
    local account_id = self:_account_id()
    if book_id == "" or type(sent_position) ~= "table"
        or account_id == ""
        or expected_account == ""
        or tostring(account_key or "") ~= expected_account then
        return false
    end
    local book = BookStore.getReading(self.settings, book_id)
    if type(book) ~= "table" then return false end
    if sent_position._confirmed_remote_proxy == true then
        local confirmed_local, confirmed_remote = self:_confirmed_positions(book)
        if confirmed_local and confirmed_remote
            and positions_match(confirmed_remote, sent_position) then
            local clean_remote = live_report_position(
                book_id, sent_position, sent_position)
            clean_remote._confirmed_remote_proxy = nil
            self:_persist(book_id, {
                last_confirmed_position = confirmed_local,
                last_confirmed_remote_position = clean_remote,
                last_confirmed_account = account_id,
                last_remote_position = clean_remote,
            })
            if tostring(self.current_book_id or "") == book_id
                and positions_match(self.local_position, confirmed_local) then
                self.dirty = false
            end
        end
        return true
    end
    local patch = {
        last_confirmed_position = sent_position,
        last_confirmed_remote_position = sent_position,
        last_confirmed_account = account_id,
        last_remote_position = sent_position,
    }
    local pending_identity = self:_pending_identity(book_id, book)
    if pending_identity and positions_match(book.pending_upload_position, sent_position) then
        if not self:_clear_pending_if_matches(book_id, pending_identity, patch) then return false end
    else
        self:_persist(book_id, patch)
    end
    if tostring(self.current_book_id or "") == book_id
        and positions_match(self.local_position, sent_position) then
        self.dirty = false
    end
    self:_clear_offline_movement(book_id, sent_position)
    return true
end

function ProgressSync:_save_pending(position, reason)
    if type(position) ~= "table" then return nil end
    local book_id = tostring(position.book_id or self.current_book_id or "")
    local account_id = self:_account_id()
    if book_id == "" or account_id == "" then return nil end
    local identity = position_identity(account_id, book_id, position)
    local previous = BookStore.getReading(self.settings, book_id)
    local previous_identity = self:_pending_identity(book_id, previous)
    if previous_identity
        and tostring(previous.pending_upload_account or "") == account_id
        and PositionMapper.same_position(previous.pending_upload_position, position) then
        return previous_identity, book_id
    end
    local patch = {
        pending_upload_position = position,
        pending_upload_reason = reason or "unspecified",
        pending_upload_account = account_id,
        pending_upload_id = identity,
    }
    if previous_identity ~= identity then
        if self.awaiting_choice_book_id == book_id then
            self.awaiting_choice_book_id = nil
        end
        patch.pending_upload_blocked = false
        patch.pending_upload_remote = false
        patch.pending_upload_conflict_id = false
        patch.pending_upload_prompted = false
        patch.pending_upload_decision = false
        patch.pending_upload_retry_after = false
        patch.last_sync_error = false
    end
    self:_persist(book_id, patch)
    self:_clear_offline_movement(book_id, position)
    return identity, book_id
end

function ProgressSync:_snapshot_dedupe(book_id, position)
    local book = BookStore.getReading(self.settings, book_id)
    if type(book) ~= "table" then return "changed" end
    local owned_pending = type(book.pending_upload_position) == "table"
        and tostring(book.pending_upload_account or "") == self:_account_id()
    if owned_pending and positions_match(book.pending_upload_position, position) then
        self:_clear_offline_movement(book_id, position)
        return "pending", self:_pending_identity(book_id, book)
    end
    -- A distinct pending snapshot is newer local evidence and must be replaced
    -- even when the user has since returned to the last confirmed position.
    if owned_pending then return "changed" end
    local confirmed_local = self:_confirmed_positions(book)
    if confirmed_local and positions_match(confirmed_local, position) then
        self.dirty = false
        self:_clear_offline_movement(book_id, position)
        return "confirmed"
    end
    return "changed"
end

function ProgressSync:capture_for_reconnect()
    if self:_config().upload_on_close ~= true then
        return false, "upload_disabled"
    end
    if not self.dirty then return false, "unchanged" end
    local position, reason = self:capture_local()
    if not position then return false, reason end
    local book_id = tostring(position.book_id or "")
    local dedupe = self:_snapshot_dedupe(book_id, position)
    if dedupe == "pending" then return true, "already_pending" end
    if dedupe == "confirmed" then return false, "already_synced" end
    local identity = self:_save_pending(position, "network_reconnect")
    if not identity then return false, "snapshot_not_saved" end
    return true, "captured"
end

function ProgressSync:_persist(book_id, patch)
    book_id = tostring(book_id or "")
    if book_id == "" or type(patch) ~= "table" then return false end
    local book = BookStore.getReading(self.settings, book_id) or { book_id = book_id }
    for key, value in pairs(patch) do
        if value == false then
            book[key] = nil
        else
            book[key] = copy(value)
        end
    end
    BookStore.putReading(self.settings, book_id, book, true)
    self.settings:flush()
    for key in pairs(patch) do
        if tostring(key):match("^pending_upload_") then
            require("weread.lib.sync_status").invalidateProgress(self.settings)
            break
        end
    end
    return true
end

function ProgressSync:_local_fraction()
    local document = self.get_document()
    if not document then return nil end

    local footer = self.get_footer and self.get_footer()
    local footer_value = footer and tonumber(footer.percent_finished)
    if footer_value then
        if footer_value > 1 then footer_value = footer_value / 100 end
        return math.max(0, math.min(1, footer_value))
    end

    local page
    if type(document.getCurrentPage) == "function" then
        local ok, value = pcall(document.getCurrentPage, document)
        if ok then page = tonumber(value) end
    end
    if not page and type(document.getPageNumber) == "function" then
        local ok, value = pcall(document.getPageNumber, document)
        if ok then page = tonumber(value) end
    end
    local total
    if type(document.getPageCount) == "function" then
        local ok, value = pcall(document.getPageCount, document)
        if ok then total = tonumber(value) end
    end
    if page and total and total > 0 then
        return math.max(0, math.min(1, page / total))
    end
    local current_pos = tonumber(document.current_pos)
    local doc_height = tonumber(document.info and document.info.doc_height)
        or tonumber(document.doc_height)
    if current_pos and doc_height and doc_height > 0 then
        return math.max(0, math.min(1, current_pos / doc_height))
    end
    return nil
end

function ProgressSync:capture_local()
    local book_id = self.detect_book()
    if not book_id or is_mp_book(book_id) then
        return nil, "document_not_weread"
    end
    book_id = tostring(book_id)
    local document = self.get_document()
    local path = document_path(document)
    if not document or not path then return nil, "document_unavailable" end
    local cached = self.document_context
    local book
    local chapters
    local current_chapter
    local is_full_book
    local file_context
    if cached and cached.book_id == book_id and cached.path == path then
        book = cached.book
        chapters = cached.chapters
        current_chapter = cached.current_chapter
        is_full_book = cached.is_full_book
        file_context = cached.file_context
        if file_context and file_context.incremental then
            local _index
            _index, current_chapter, is_full_book, file_context =
                self.get_file_context(book, path)
            cached.current_chapter = current_chapter
            cached.is_full_book = is_full_book == true
            cached.file_context = file_context
        end
    else
        book = self.get_book(book_id)
        if type(book) ~= "table" then return nil, "book_not_found" end
        chapters = self.get_chapters(book)
        if type(chapters) ~= "table" or #chapters == 0 then
            return nil, "catalog_unavailable"
        end
        local _index
        _index, current_chapter, is_full_book, file_context =
            self.get_file_context(book, path)
        self.document_context = {
            book_id = book_id,
            book = book,
            chapters = chapters,
            position_catalog = PositionMapper.catalog(chapters),
            current_chapter = current_chapter,
            is_full_book = is_full_book == true,
            file_context = file_context,
            path = path,
        }
        cached = self.document_context
    end
    local fraction = file_context and file_context.chapter_fraction
        or self:_local_fraction()
    if fraction == nil then return nil, "position_unavailable" end
    local position, reason = PositionMapper.local_to_remote(
        chapters,
        fraction,
        {
            catalog = cached.position_catalog,
            is_full_book = is_full_book == true,
            current_chapter_uid = current_chapter
                and (current_chapter.chapterUid or current_chapter.chapterId),
            summary = book.summary or book.title or "",
        }
    )
    if not position then return nil, reason end
    position.book_id = book_id
    position.captured_at = self.now()
    position.current_chapter_uid = current_chapter
        and (current_chapter.chapterUid or current_chapter.chapterId)
    position.is_full_book = is_full_book == true
    return position, nil, {
        book_id = book_id,
        book = book,
        chapters = chapters,
        current_chapter = current_chapter,
        is_full_book = is_full_book == true,
        path = path,
    }
end

function ProgressSync:_mark_verified(book_id, reason, local_position, remote)
    local jumping_to_remote = reason == "remote_selected"
        or reason == "remote_chapter_applied"
    local live_moved = not jumping_to_remote
        and tostring(self.current_book_id or "") == tostring(book_id)
        and type(self.local_position) == "table"
        and not positions_match(self.local_position, local_position)
    self.current_book_id = tostring(book_id)
    self.verified = true
    self.verified_at = self.now()
    self.verified_reason = reason
    if not live_moved then
        self.local_position = copy(local_position)
    else
        self.dirty = true
    end
    self.remote_position = copy(remote)
    self.state = "verified"
    self:_persist(book_id, {
        verified_at = self.verified_at,
        verified_source = reason,
        last_local_position = local_position,
        last_remote_position = remote,
        last_sync_error = false,
    })
    if positions_aligned(local_position, remote, SAME_THRESHOLD_PERCENT) then
        self:_remember_confirmed(book_id, local_position, remote)
    end
    log("info", "verified:",
        "book=", tostring(book_id),
        "reason=", tostring(reason),
        "local=", tostring(local_position and local_position.percent or "-"),
        "remote=", tostring(remote and remote.percent or "-"))
end

function ProgressSync:_mark_reconciled_current(book_id, position, remote, reason)
    if tostring(self.current_book_id or "") == tostring(book_id) then
        self.verified = true
        self.verified_at = self.now()
        self.verified_reason = reason
        self.remote_position = copy(remote)
        self.state = "verified"
        if not self.local_position
            or positions_match(self.local_position, position) then
            self.dirty = false
        end
        self:_clear_offline_movement(book_id, position)
    elseif not self.current_book_id then
        self.state = "verified"
    end
end

function ProgressSync:_clear_verified(reason)
    self.verified = false
    self.verified_at = nil
    self.verified_reason = reason
    if self.current_book_id then
        self:_persist(self.current_book_id, {
            verified_at = false,
            verified_source = reason or "cleared",
        })
    end
end

function ProgressSync:_fetch_remote(book_id, chapters)
    return RemoteProgress.fetch(
        self.client, self.settings, book_id, chapters)
end

function ProgressSync:_apply_remote(remote, context, options)
    options = options or {}
    local target, reason = PositionMapper.remote_to_local(
        context.chapters,
        remote,
        {
            is_full_book = context.is_full_book,
            current_chapter_uid = context.current_chapter
                and (context.current_chapter.chapterUid
                    or context.current_chapter.chapterId),
        }
    )
    if not target then return false, reason end

    if target.requires_chapter_open then
        local previous_dirty = self.dirty
        self:_clear_verified("switching_chapter")
        self.dirty = false
        self.pending_jump = {
            book_id = context.book_id,
            account_id = self:_account_id(),
            chapter_uid = target.chapter
                and (target.chapter.chapterUid or target.chapter.chapterId),
            fraction = target.fraction,
            remote = copy(remote),
            notify = options.manual == true,
            previous_dirty = previous_dirty == true,
        }
        self.state = "switching_chapter"
        local open_ok, opened, open_error = pcall(
            self.open_chapter, context.book, target.chapter)
        if not open_ok or opened == false then
            self.pending_jump = nil
            self.dirty = self.dirty or previous_dirty == true
            self.state = "error"
            return false, (open_ok and open_error or opened)
                or "target_chapter_unavailable"
        end
        return true
    end
    local ok, err = self.goto_fraction(target.fraction, context)
    if not ok then return false, err or "jump_failed" end
    self.dirty = false
    self:_mark_verified(
        context.book_id,
        "remote_selected",
        remote,
        remote
    )
    if options.manual then
        self.notify("remote_applied", { position = remote })
    end
    local generation = self.generation
    local account_id = self:_account_id()
    self.scheduler:scheduleIn(0.15, function()
        if generation ~= self.generation or account_id ~= self:_account_id() then
            return
        end
        local position = self:capture_local()
        if position then
            self.local_position = position
            self.dirty = false
            self:_persist(context.book_id, {
                last_local_position = position,
            })
            self:_remember_confirmed(context.book_id, position, remote)
        end
    end)
    return true
end

function ProgressSync:_upload_snapshot(position, reason, show_result, options)
    options = options or {}
    if type(position) ~= "table" then return false end
    local book_id = tostring(position.book_id or self.current_book_id or "")
    if book_id == "" then return false end
    local identity = options.identity
    if not identity then
        identity, book_id = self:_save_pending(position, reason)
    end
    if not identity then return false end
    if options.confirmed_local and self:_pending_matches(book_id, identity) then
        self:_persist(book_id, { pending_upload_decision = "local" })
    end
    local operation_account = self:_account_id()
    local function operation_current(token)
        return operation_account == self:_account_id()
            and (token == nil or token == self.upload_token)
    end
    local function finish(result, token)
        if not operation_current(token) then return end
        if type(options.done) == "function" then options.done(result) end
    end
    local function set_state(value)
        if tostring(self.current_book_id or "") == tostring(book_id)
            or not self.current_book_id then
            self.state = value
        end
    end
    if self.uploading then
        self:request_sync("upload_busy")
        finish({ status = "deferred", book_id = book_id, reason = "busy" })
        return false
    end
    if not self.is_online() then
        set_state("offline")
        if show_result then self.notify("offline", {}) end
        finish({ status = "deferred", book_id = book_id, reason = "offline" })
        return false
    end
    local fresh_snapshot = self.request_sync_callback and not options.confirmed_local
    if (fresh_snapshot or not self.verified) and reason ~= "network_restored" then
        set_state("pending_reconcile")
        self:request_sync("snapshot_saved")
        finish({ status = "deferred", book_id = book_id,
            reason = "needs_reconcile" })
        return false
    end
    self.upload_token = (self.upload_token or 0) + 1
    local upload_token = self.upload_token
    self.uploading = true
    set_state("uploading")
    local attempt
    attempt = function()
        if not operation_current(upload_token) then return end
        if not self:_pending_matches(book_id, identity) then
            self.uploading = false
            finish({ status = "stale", book_id = book_id }, upload_token)
            self:request_sync("stale_upload")
            return
        end
        local ok, accepted, outcome = pcall(
            self.upload_position,
            book_id,
            copy(position),
            0
        )
        if not operation_current(upload_token) then return end
        if ok and not accepted and type(outcome) == "table"
            and outcome.error_kind == "busy" then
            self.uploading = false
            set_state("pending_reconcile")
            finish({ status = "deferred", book_id = book_id, reason = "busy" },
                upload_token)
            self:request_sync("progress_endpoint_busy", {
                delay = RECONCILE_RETRY_SECONDS,
            })
            return
        end
        self.uploading = false
        if ok and accepted then
            local cleared = self:_clear_pending_if_matches(book_id, identity, {
                last_local_position = position,
                last_uploaded_position = position,
                last_remote_position = position,
                last_confirmed_position = position,
                last_confirmed_remote_position = position,
                last_confirmed_account = self:_account_id(),
                verified_at = self.now(),
                verified_source = "upload_accepted",
                last_upload_at = self.now(),
                last_sync_error = false,
            })
            if cleared then
                self:_mark_reconciled_current(
                    book_id, position, position, "upload_accepted")
                self.last_uploaded_position = copy(position)
                self:_note_sync_ack()
            else
                set_state("pending_reconcile")
            end
            log("info", "upload accepted:",
                "book=", book_id,
                "percent=", tostring(position.percent),
                "reason=", tostring(reason))
            if show_result and cleared then
                self.notify("upload_success", { position = position })
            end
            finish({ status = cleared and "uploaded" or "stale",
                book_id = book_id }, upload_token)
            self:request_sync("upload_finished")
            return
        end
        local error_message = ok and type(outcome) == "table"
            and outcome.error or outcome
        set_state("error")
        if self:_pending_matches(book_id, identity) then
            self:_persist(book_id, {
                last_sync_error = tostring(error_message or "upload_failed"),
            })
        end
        log("warn", "upload failed:", tostring(error_message))
        if show_result then
            self.notify("upload_failed", {
                error = tostring(error_message or "upload_failed"),
            })
        end
        finish({ status = "error", book_id = book_id,
            error = tostring(error_message or "upload_failed") }, upload_token)
        if self.is_online() then
            self:request_sync("upload_failed", { delay = 30 })
        end
    end
    local started
    if options.inside_online then
        attempt()
        started = true
    else
        started = self.run_online("progress_upload", attempt)
    end
    if not started and operation_current(upload_token) then
        self.uploading = false
        set_state("offline")
        finish({ status = "deferred", book_id = book_id,
            reason = "online_task_unavailable" }, upload_token)
        self:request_sync("upload_start_failed", {
            delay = RECONCILE_RETRY_SECONDS,
        })
    end
    return started == true
end

function ProgressSync:_keep_local(local_position, remote, options)
    options = options or {}
    self.dirty = not PositionMapper.same_position(local_position, remote)
    self:_mark_verified(
        local_position.book_id,
        "local_selected",
        local_position,
        remote
    )
    if options.upload_now then
        self:_upload_snapshot(local_position, options.reason, true, {
            confirmed_local = true,
        })
    elseif options.manual then
        self.notify("local_kept", { position = local_position })
    end
end

function ProgressSync:_resolve(local_position, remote, context, options)
    options = options or {}
    local progress_state = BookStore.getReading(self.settings, context.book_id) or context.book
    local live_moved = tostring(self.current_book_id or "") == tostring(context.book_id)
        and type(self.local_position) == "table"
        and not positions_match(self.local_position, local_position)
    if not live_moved then
        self.local_position = copy(local_position)
    end
    self.remote_position = copy(remote)
    local comparison = PositionMapper.compare(
        local_position,
        remote,
        SAME_THRESHOLD_PERCENT
    )

    local aligned = positions_match(local_position, remote)
        or (positions_aligned(local_position, remote, SAME_THRESHOLD_PERCENT)
            and remote.conflict ~= true)
    if aligned then
        if not live_moved then self.dirty = false end
        self:_mark_verified(
            context.book_id,
            "positions_match",
            local_position,
            remote
        )
        if options.manual then
            self.notify("already_synced", { position = local_position })
        end
        return
    end

    if self:_matches_confirmed_pair(progress_state, local_position, remote) then
        if not live_moved then self.dirty = false end
        self:_mark_verified(
            context.book_id,
            "confirmed_pair_unchanged",
            local_position,
            remote
        )
        return
    end

    local conflict = self:_requires_choice(
        progress_state, local_position, remote)
    if conflict then
        local identity, book_id = self:_save_pending(
            local_position,
            options.manual and "manual_conflict" or "open_conflict"
        )
        if identity then
            self:_present_pending_conflict({
                book_id = book_id,
                position = copy(local_position),
                identity = identity,
            }, remote, comparison)
        end
        return
    end

    self:_keep_local(local_position, remote, {
        manual = options.manual,
        upload_now = true,
        reason = "local_ahead",
    })
end

function ProgressSync:_schedule_pull_retry(options, retry_token)
    local attempt = (options.retry or 0) + 1
    if attempt > PULL_MAX_RETRIES then
        log("warn", "pull retries exhausted:",
            "book=", tostring(self.current_book_id))
        return false
    end
    local generation = self.generation
    self.scheduler:scheduleIn(PULL_RETRY_DELAY_SECONDS, function()
        if generation ~= self.generation then return end
        if retry_token ~= self.pull_retry_token then return end
        if self.verified or self.pulling then return end
        if self.state == "awaiting_choice" then return end
        self:_pull({
            manual = false,
            retry = attempt,
            retry_token = retry_token,
        })
    end)
    log("info", "pull retry scheduled:",
        "book=", tostring(self.current_book_id),
        "attempt=", tostring(attempt),
        "delay=", tostring(PULL_RETRY_DELAY_SECONDS))
    return true
end

function ProgressSync:_pull(options)
    options = options or {}
    if self.pulling then return false end
    local retry_token = options.retry_token
    if retry_token == nil then
        self.pull_retry_token = self.pull_retry_token + 1
        retry_token = self.pull_retry_token
    elseif retry_token ~= self.pull_retry_token then
        return false
    end
    local local_position, reason, context = self:capture_local()
    if not local_position then
        if not (options.manual == true
            and reason == "catalog_unavailable"
            and type(self.refresh_catalog) == "function") then
            if options.manual then
                self.notify("local_unavailable", { error = reason })
            end
            return false
        end
    end
    if not self.settings:is_api_configured()
        and not self.settings:is_cookie_configured() then
        if options.manual then self.notify("authentication_required", {}) end
        return false
    end
    if options.known_offline == true or not self.is_online() then
        self.state = "offline"
        if options.manual then
            self.notify("offline", {})
        else
            self:_schedule_pull_retry(options, retry_token)
        end
        return false
    end

    local generation = self.generation
    local account_id = self:_account_id()
    self.pulling = true
    self.state = "pulling"
    local started = self.run_online("progress_pull", function()
        if generation ~= self.generation or account_id ~= self:_account_id() then
            return
        end
        if not local_position then
            local book_id = tostring(self.detect_book() or "")
            local refresh_ok, refreshed, refresh_error = pcall(
                self.refresh_catalog, book_id)
            if not refresh_ok then
                refresh_error = refreshed
                refreshed = nil
            end
            self.document_context = nil
            local_position, reason, context = self:capture_local()
            if not local_position then
                if generation ~= self.generation
                    or account_id ~= self:_account_id() then return end
                self.pulling = false
                self.state = "error"
                self.notify("local_unavailable", {
                    error = refresh_error or reason,
                })
                return
            end
            if type(refreshed) ~= "table" or #refreshed == 0 then
                log("warn", "catalog refresh returned no chapters for:", book_id)
            end
        end
        local remote, pull_error = self:_fetch_remote(
            context.book_id,
            context.chapters
        )
        if generation ~= self.generation
            or account_id ~= self:_account_id()
            or tostring(self.detect_book() or "") ~= context.book_id then
            return
        end
        self.pulling = false
        if not remote then
            self.state = "error"
            self:_persist(context.book_id, {
                last_pull_at = self.now(),
                last_sync_error = tostring(pull_error),
            })
            if options.manual then
                self.notify("pull_failed", { error = tostring(pull_error) })
            end
            self:request_sync("progress_pull_failed", {
                book_id = context.book_id,
            })
            return
        end
        self:_persist(context.book_id, {
            last_pull_at = self.now(),
            last_sync_error = false,
        })
        self:_resolve(local_position, remote, context, options)
        self:request_sync("progress_pull_finished", {
            book_id = context.book_id,
        })
    end, { silent_offline = true })
    if not started then
        self.pulling = false
        self.state = "offline"
        if options.manual then
            self.notify("offline", {})
        else
            self:_schedule_pull_retry(options, retry_token)
        end
    end
    return started == true
end

function ProgressSync:_apply_pending_jump(book_id)
    local pending = self.pending_jump
    if not pending or tostring(pending.book_id) ~= tostring(book_id) then
        return false
    end
    if tostring(pending.account_id or "") ~= self:_account_id() then
        self.pending_jump = nil
        return false
    end
    local _, _, context = self:capture_local()
    if not context or not context.current_chapter
        or tostring(context.current_chapter.chapterUid or context.current_chapter.chapterId)
            ~= tostring(pending.chapter_uid) then
        return false
    end
    self.pending_jump = nil
    local ok, err = self.goto_fraction(pending.fraction, context)
    if not ok then
        self.state = "error"
        self.notify("jump_failed", { error = err })
        return true
    end
    self.dirty = false
    self:_mark_verified(
        book_id,
        "remote_chapter_applied",
        pending.remote,
        pending.remote
    )
    if pending.notify then
        self.notify("remote_applied", { position = pending.remote })
    end
    self:_persist(book_id, {
        pending_remote_position = false,
        pending_remote_account = false,
        pending_remote_selected_at = false,
        pending_remote_attempts = false,
    })
    local generation = self.generation
    local account_id = self:_account_id()
    self.scheduler:scheduleIn(0.15, function()
        if generation ~= self.generation or account_id ~= self:_account_id() then
            return
        end
        local position = self:capture_local()
        if position then
            self.local_position = position
            self:_persist(book_id, { last_local_position = position })
            self:_remember_confirmed(book_id, position, pending.remote)
        end
    end)
    return true
end

function ProgressSync:_apply_saved_remote(context)
    if type(context) ~= "table" then return false end
    local state = BookStore.getReading(self.settings, context.book_id)
    local remote = type(state) == "table" and state.pending_remote_position or nil
    if type(remote) ~= "table"
        or tostring(state.pending_remote_account or "") ~= self:_account_id() then
        return false
    end
    local target, map_reason = PositionMapper.remote_to_local(
        context.chapters,
        remote,
        {
            is_full_book = context.is_full_book,
            current_chapter_uid = context.current_chapter
                and (context.current_chapter.chapterUid
                    or context.current_chapter.chapterId),
        }
    )
    if not target then
        self:_persist(context.book_id, {
            last_sync_error = tostring(map_reason or "jump_failed"),
        })
        return false
    end
    local attempts = tonumber(state.pending_remote_attempts) or 0
    if target.requires_chapter_open
        and attempts >= MAX_SAVED_REMOTE_RELOAD_ATTEMPTS then
        self:fail_pending_jump(context.book_id, "target_chapter_jump_failed")
        return true
    end
    if target.requires_chapter_open then
        self:_persist(context.book_id, {
            pending_remote_attempts = attempts + 1,
        })
    end
    local ok, reason = self:_apply_remote(remote, context, { manual = false })
    if not ok then
        if reason == "target_chapter_jump_failed" then
            self:fail_pending_jump(context.book_id, reason)
            return true
        else
            self:_persist(context.book_id, {
                last_sync_error = tostring(reason or "jump_failed"),
            })
        end
        return false
    end
    if not self.pending_jump then
        self:_persist(context.book_id, {
            pending_remote_position = false,
            pending_remote_account = false,
            pending_remote_selected_at = false,
            pending_remote_attempts = false,
            last_sync_error = false,
        })
    end
    return true
end

function ProgressSync:fail_pending_jump(book_id, reason, expected_chapter_uid)
    book_id = tostring(book_id or (self.pending_jump and self.pending_jump.book_id) or "")
    if book_id == "" then return false end
    local account_id = self:_account_id()
    local pending_match = self.pending_jump
        and tostring(self.pending_jump.book_id) == book_id
        and (expected_chapter_uid == nil
            or tostring(self.pending_jump.chapter_uid or "") == tostring(expected_chapter_uid))
    local state = BookStore.getReading(self.settings, book_id)
    local saved_remote = type(state) == "table"
        and tostring(state.pending_remote_account or "") == account_id
        and type(state.pending_remote_position) == "table"
        and state.pending_remote_position or nil
    local saved_match = saved_remote ~= nil
        and (expected_chapter_uid == nil
            or tostring(saved_remote.chapter_uid or "") == tostring(expected_chapter_uid))
    if not pending_match and not saved_match then
        return false
    end
    local err = tostring(reason or "target_chapter_jump_failed")
    local restored_dirty = false
    if pending_match then
        restored_dirty = self.pending_jump.previous_dirty == true
        self.pending_jump = nil
    end
    if restored_dirty then
        self.dirty = true
    end
    self.state = "error"
    self:_persist(book_id, {
        pending_remote_position = false,
        pending_remote_account = false,
        pending_remote_selected_at = false,
        pending_remote_attempts = false,
        last_sync_error = err,
    })
    self:_clear_verified(err)
    self.notify("jump_failed", { error = err })
    return true
end

function ProgressSync:cancel_pending_jump(reason)
    if not self.pending_jump then return false end
    local pending = self.pending_jump
    local book_id = pending.book_id
    self.pending_jump = nil
    if pending.previous_dirty == true then
        self.dirty = true
    end
    self.state = "unverified"
    if book_id then
        local state = BookStore.getReading(self.settings, book_id)
        if type(state) == "table"
            and tostring(state.pending_remote_account or "") == self:_account_id()
            and type(state.pending_remote_position) == "table" then
            self:_persist(book_id, {
                pending_remote_position = false,
                pending_remote_account = false,
                pending_remote_selected_at = false,
                pending_remote_attempts = false,
            })
        end
    end
    self:_clear_verified(tostring(reason or "pending_jump_cancelled"))
    return true
end

-- Call before replacing or clearing account settings. Every foreground and
-- delayed callback created for the old login becomes stale; on_reader_ready
-- may establish the new account's state after credentials are saved.
function ProgressSync:on_account_changed(expected_account_id)
    local current_account = self:_account_id()
    if expected_account_id ~= nil
        and tostring(expected_account_id) ~= current_account then
        return false
    end
    self.generation = self.generation + 1
    self.pull_retry_token = (self.pull_retry_token or 0) + 1
    self.sync_request_token = (self.sync_request_token or 0) + 1
    self.upload_token = (self.upload_token or 0) + 1
    self.reconcile_token = (self.reconcile_token or 0) + 1
    self.sync_callbacks = {}
    self.explicit_sync_request = nil
    self.awaiting_choice_book_id = nil
    self.pending_jump = nil
    self.offline_movement = nil
    self.current_book_id = nil
    self.local_position = nil
    self.remote_position = nil
    self.document_context = nil
    self.verified = false
    self.dirty = false
    self.pulling = false
    self.uploading = false
    self.reconciling = false
    self.reconnect_checking = false
    self.state = "account_changed"
    return true
end

function ProgressSync:on_reader_ready()
    self.generation = self.generation + 1
    local generation = self.generation
    self.current_book_id = nil
    self.local_position = nil
    self.remote_position = nil
    self.document_context = nil
    self.verified = false
    self.dirty = false
    self.offline_movement = nil
    self.state = "waiting"

    -- Establish a position baseline as soon as ReaderReady fires. Without
    -- this, a quick first page turn inside OPEN_DELAY_SECONDS becomes the
    -- delayed baseline and is never marked dirty.
    local immediate_book_id = self.detect_book()
    if immediate_book_id and not is_mp_book(immediate_book_id) then
        self.current_book_id = tostring(immediate_book_id)
        local initial_position = self:capture_local()
        if initial_position then
            self.local_position = initial_position
            self:_persist(self.current_book_id, {
                last_local_position = initial_position,
            })
        end
    end

    self.scheduler:scheduleIn(OPEN_DELAY_SECONDS, function()
        if generation ~= self.generation then return end
        local book_id = self.detect_book()
        if not book_id or is_mp_book(book_id) then
            self.state = "unsupported"
            return
        end
        book_id = tostring(book_id)
        self.current_book_id = book_id
        if self:_apply_pending_jump(book_id) then return end

        local local_position, reason, context = self:capture_local()
        if not local_position then
            self.state = "unsafe"
            log("warn", "local position unavailable:", tostring(reason))
            return
        end
        if self.local_position
            and not PositionMapper.same_position(local_position, self.local_position) then
            self.dirty = true
        end
        self.local_position = local_position
        self:_persist(book_id, { last_local_position = local_position })
        if self:_apply_saved_remote(context) then return end
        if self:_config().pull_on_open ~= true then
            self.state = "unverified"
            return
        end
        self:request_sync("book_open", {
            book_id = book_id,
            pull_current = true,
            immediate = true,
        })
    end)
end

function ProgressSync:on_page_update()
    if not self.current_book_id then return end
    local position = self:capture_local()
    if not position then return end
    if self.local_position
        and not PositionMapper.same_position(position, self.local_position) then
        self.dirty = true
        self:_note_offline_movement(position)
    end
    self.local_position = position
end

function ProgressSync:on_close_document()
    local position = self:capture_local() or self.local_position
    if position and self:_config().upload_on_close == true then
        if not self.local_position
            or not PositionMapper.same_position(position, self.local_position) then
            self.dirty = true
        end
        -- Always preserve a dirty close snapshot. Unverified snapshots are
        -- reconciled against the cloud before upload, even if link state still
        -- appears online while the document is closing.
        if self.dirty then
            local book_id = tostring(position.book_id or self.current_book_id or "")
            local dedupe, identity = self:_snapshot_dedupe(book_id, position)
            if dedupe ~= "confirmed" then
                self:_upload_snapshot(position, "document_close", false, {
                    identity = dedupe == "pending" and identity or nil,
                })
            end
        end
    end
    if position and self:_config().upload_on_close ~= true then
        self:_persist(position.book_id, { last_local_position = position })
    end
    self.generation = self.generation + 1
    self.awaiting_choice_book_id = nil
    self.current_book_id = nil
    self.verified = false
    self.local_position = nil
    self.remote_position = nil
    self.document_context = nil
    self.offline_movement = nil
end

function ProgressSync:on_suspend()
    self.suspended_at = self.now()
    local position = self:capture_local() or self.local_position
    if position and self.local_position
        and not PositionMapper.same_position(position, self.local_position) then
        self.dirty = true
        self:_note_offline_movement(position)
    end
    if position and self.dirty
        and self:_config().upload_on_close == true then
        local book_id = tostring(position.book_id or self.current_book_id or "")
        local dedupe, identity = self:_snapshot_dedupe(book_id, position)
        if dedupe ~= "confirmed" then
            self:_upload_snapshot(position, "suspend", false, {
                identity = dedupe == "pending" and identity or nil,
            })
        end
    end
end

function ProgressSync:on_resume()
    local slept = self.suspended_at and self.now() - self.suspended_at or 0
    self.suspended_at = nil
    if slept >= RESUME_RECHECK_SECONDS
        and self:_config().pull_on_open == true then
        self:_clear_verified("resume_recheck")
        self:request_sync("resume_recheck", {
            book_id = tostring(self.detect_book() or ""),
            pull_current = true,
            immediate = true,
        })
    end
end

function ProgressSync:_pending_candidates(options)
    options = options or {}
    local skip_books = type(options.skip_books) == "table" and options.skip_books or nil
    local account_id = self:_account_id()
    local candidates = {}
    local summary = { pending = 0, conflicts = 0, actionable = 0 }
    if account_id == "" then return candidates, summary end
    for book_id, book in pairs(BookStore.pendingProgress(self.settings, options.book_id)) do
        local position = type(book) == "table" and book.pending_upload_position or nil
        if type(position) == "table"
            and tostring(book.pending_upload_account or "") == account_id
            and (not options.book_id
                or tostring(options.book_id) == tostring(book_id)) then
            summary.pending = summary.pending + 1
            local captured_at = tonumber(position.captured_at) or math.huge
            if not summary.book_id or captured_at < summary.captured_at then
                summary.book_id = tostring(book_id)
                summary.captured_at = captured_at
            end
            if book.pending_upload_blocked == true then
                summary.conflicts = summary.conflicts + 1
            end
            local skipped = skip_books and skip_books[tostring(book_id)] == true
            local reopen_conflicts = not self.awaiting_choice_book_id
                and (options.manual or options.resume_conflicts)
            local unshown = not self.awaiting_choice_book_id and book.pending_upload_prompted ~= true
            if not skipped
                and (book.pending_upload_blocked ~= true or reopen_conflicts or unshown)
                and (options.retry_now or (tonumber(book.pending_upload_retry_after) or 0) <= self.now()) then
                local candidate = {
                    book_id = tostring(book_id),
                    position = copy(position),
                    reason = book.pending_upload_reason,
                    decision = book.pending_upload_decision,
                    identity = self:_pending_identity(book_id, book),
                    captured_at = captured_at,
                }
                candidate.position.book_id = candidate.position.book_id
                    or candidate.book_id
                candidates[#candidates + 1] = candidate
                summary.actionable = summary.actionable + 1
            end
        end
    end
    table.sort(candidates, function(left, right)
        if left.captured_at == right.captured_at then
            return left.book_id < right.book_id
        end
        return left.captured_at < right.captured_at
    end)
    summary.book_id = candidates[1] and candidates[1].book_id or summary.book_id
    summary.captured_at = nil
    return candidates, summary
end

function ProgressSync:has_pending(options)
    local _, summary = self:_pending_candidates(options)
    return summary.pending > 0, summary
end

function ProgressSync:has_pending_for_book(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return false end
    return next(BookStore.pendingProgress(self.settings, book_id)) ~= nil
end

function ProgressSync:has_blocked_pending_for_book(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return false end
    for _key, state in pairs(BookStore.pendingProgress(self.settings, book_id)) do
        if type(state) == "table" and state.pending_upload_blocked == true then
            return true
        end
    end
    return false
end

function ProgressSync:can_write_progress()
    if self.uploading or self.reconciling or self.pulling then
        return false, "busy"
    end
    if not self.is_online() then return false, "offline" end
    if self:_account_id() == "" then return false, "account_unavailable" end
    return true
end

function ProgressSync:awaiting_choice(book_id)
    if not self.awaiting_choice_book_id then return false end
    return book_id == nil
        or tostring(book_id) == tostring(self.awaiting_choice_book_id)
end

function ProgressSync:request_sync(reason, options, done)
    if type(options) == "function" then
        done, options = options, {}
    else
        options = type(options) == "table" and options or {}
    end
    if type(self.request_sync_callback) == "function" then
        local ok, result = pcall(
            self.request_sync_callback,
            tostring(reason or "progress_sync"),
            copy(options),
            done
        )
        if not ok then
            log("warn", "progress sync request callback failed:", tostring(result))
            return false
        end
        return result ~= false
    end
    if options.book_id or options.manual or options.pull_current
        or options.resume_conflicts then
        self.explicit_sync_request = {
            book_id = options.book_id and tostring(options.book_id) or nil,
            manual = options.manual == true,
            pull_current = options.pull_current == true,
            resume_conflicts = options.resume_conflicts == true,
        }
    end
    self.sync_callbacks = self.sync_callbacks or {}
    if type(done) == "function" then
        self.sync_callbacks[#self.sync_callbacks + 1] = done
    end
    self.sync_request_token = (self.sync_request_token or 0) + 1
    local token = self.sync_request_token
    local function run()
        if token ~= self.sync_request_token then return end
        local callbacks = self.sync_callbacks or {}
        self.sync_callbacks = {}
        local explicit = self.explicit_sync_request or {}
        self.explicit_sync_request = nil
        return self:reconcile_pending(function(result)
            for _, callback in ipairs(callbacks) do callback(result) end
        end, {
            reason = reason,
            book_id = explicit.book_id,
            manual = explicit.manual,
            pull_current = explicit.pull_current,
            resume_conflicts = explicit.resume_conflicts,
        })
    end
    if options.immediate then
        return run()
    else
        self.scheduler:scheduleIn(
            math.max(0, tonumber(options.delay) or 0), run)
    end
    return true
end

function ProgressSync:_present_pending_conflict(candidate, remote, relation)
    if not self:_pending_matches(candidate.book_id, candidate.identity) then
        return false
    end
    local book = self.get_book(candidate.book_id) or { book_id = candidate.book_id }
    if self:awaiting_choice(candidate.book_id) then return true, false end
    local can_show = type(self.on_choice) == "function" and not self.awaiting_choice_book_id
    self:_persist(candidate.book_id, {
        pending_upload_blocked = true,
        pending_upload_remote = remote,
        pending_upload_conflict_id = candidate.identity,
        pending_upload_prompted = can_show or type(self.on_choice) ~= "function",
        last_sync_error = "offline_progress_conflict",
    })
    -- Any online reading-time slices that arrived while progress reconciliation
    -- was still comparing against the cloud can no longer ride on the live
    -- writer. Hand them to the durable offline queue so home status reflects
    -- them immediately.
    if self.library_db and type(self.library_db.releaseLiveReadTimeForBook) == "function" then
        self.library_db:releaseLiveReadTimeForBook(candidate.book_id)
    end
    self.state = "conflict"

    local resolved = false
    local function release_choice()
        if self.awaiting_choice_book_id == candidate.book_id then
            self.awaiting_choice_book_id = nil
        end
    end
    local function current()
        return not resolved
            and self:_pending_matches(candidate.book_id, candidate.identity)
    end
    local function continue_sync(reason, resume_conflicts, deferred_book_id)
        resolved = true
        release_choice()
        self:request_sync(reason, {
            book_id = deferred_book_id,
            resume_conflicts = resume_conflicts == true,
        })
    end
    local function stale_choice(recheck_action)
        resolved = true
        release_choice()
        if recheck_action then
            local open_book = tostring(self.detect_book() or "")
            if open_book == candidate.book_id and self.get_document()
                and self.is_online() then
                self:request_sync("choice_stale_recheck", {
                    book_id = candidate.book_id,
                    manual = true,
                    pull_current = true,
                    delay = 0,
                })
                return false
            end
            self:request_sync("choice_stale_unapplied", { delay = 0 })
            return false
        end
        self:request_sync("choice_stale", { delay = 0 })
        return false
    end
    local context = {
        book_id = candidate.book_id,
        book_title = book.title or book.summary or candidate.book_id,
        local_position = copy(candidate.position),
        remote_position = copy(remote),
        source_conflict = remote.conflict == true,
        relation = relation,
        keep_local = function()
            if not current() then
                return stale_choice(true)
            end
            self:_persist(candidate.book_id, {
                pending_upload_blocked = false,
                pending_upload_remote = false,
                pending_upload_conflict_id = false,
                pending_upload_prompted = false,
                pending_upload_decision = "local",
                last_sync_error = false,
            })
            resolved = true
            release_choice()
            if tostring(self.detect_book() or "") == candidate.book_id then
                local live_moved = tostring(self.current_book_id or "") == candidate.book_id
                    and type(self.local_position) == "table"
                    and not positions_match(self.local_position, candidate.position)
                self.dirty = live_moved or not PositionMapper.same_position(
                    candidate.position, remote)
                self:_mark_verified(
                    candidate.book_id,
                    "local_selected",
                    candidate.position,
                    remote
                )
            end
            self:_upload_snapshot(candidate.position, "network_restored", true, {
                identity = candidate.identity,
                confirmed_local = true,
                done = function()
                    self:request_sync("local_choice_finished", {
                        resume_conflicts = true,
                    })
                end,
            })
            return true
        end,
        use_remote = function()
            if not current() then
                return stale_choice(true)
            end
            release_choice()
            if not self.is_online() then
                self.notify("offline", {})
                self:request_sync("remote_choice_offline", {
                    delay = RECONCILE_RETRY_SECONDS,
                })
                return false
            end
            local current_book_id = tostring(self.detect_book() or "")
            local applied_to_open_book = false
            if current_book_id == candidate.book_id and self.get_document() then
                local _, _, open_context = self:capture_local()
                if not open_context then
                    self.notify("local_unavailable", {
                        error = "document_unavailable",
                    })
                    self:request_sync("remote_choice_failed")
                    return false
                end
                local ok, apply_reason = self:_apply_remote(remote, open_context, {
                    manual = true,
                })
                if not ok then
                    self:_persist(candidate.book_id, {
                        last_sync_error = tostring(apply_reason or "jump_failed"),
                    })
                    self.notify("jump_failed", {
                        error = tostring(apply_reason or "jump_failed"),
                    })
                    self:request_sync("remote_choice_failed")
                    return false
                end
                applied_to_open_book = self.pending_jump == nil
            end
            local remote_patch = {
                last_remote_position = remote,
                last_confirmed_position = remote,
                last_confirmed_remote_position = remote,
                last_confirmed_account = self:_account_id(),
                last_sync_error = false,
            }
            if applied_to_open_book then
                remote_patch.pending_remote_position = false
                remote_patch.pending_remote_account = false
                remote_patch.pending_remote_selected_at = false
                remote_patch.pending_remote_attempts = false
            else
                remote_patch.pending_remote_position = remote
                remote_patch.pending_remote_account = self:_account_id()
                remote_patch.pending_remote_selected_at = self.now()
                remote_patch.pending_remote_attempts = 0
            end
            local cleared = self:_clear_pending_if_matches(
                candidate.book_id,
                candidate.identity,
                remote_patch
            )
            if not cleared then
                if applied_to_open_book then
                    continue_sync("remote_choice_finished", true)
                    return true
                end
                return stale_choice(true)
            end
            self:_note_sync_ack()
            continue_sync("remote_choice_finished", true)
            return true
        end,
        later = function()
            if not current() then
                return stale_choice(false)
            end
            continue_sync("conflict_deferred", false, candidate.book_id)
            return true
        end,
    }
    if can_show then
        self.awaiting_choice_book_id = candidate.book_id
        local ok, error_message = pcall(self.on_choice, context)
        if not ok then
            self.awaiting_choice_book_id = nil
            log("warn", "progress choice dialog failed:", tostring(error_message))
        end
    end
    log("warn", "offline progress held for conflict:",
        "book=", candidate.book_id,
        "relation=", relation)
    return true, can_show
end

function ProgressSync:reconcile_pending(done, options)
    options = options or {}
    if self.uploading or self.reconciling or self.pulling then
        if type(done) == "function" then
            done({ status = "deferred", reason = "busy" })
        end
        return false
    end
    self.reconcile_token = (self.reconcile_token or 0) + 1
    local reconcile_token = self.reconcile_token
    local operation_account = self:_account_id()
    local function operation_current()
        return reconcile_token == self.reconcile_token
            and operation_account == self:_account_id()
    end
    local finished = false
    local function finish(result)
        if finished then return end
        finished = true
        if not operation_current() then return end
        self.reconciling = false
        self.reconnect_checking = false
        if type(done) == "function" then done(result) end
    end
    if not self.is_online() then
        local pending = self:has_pending({ book_id = options.book_id })
        if not pending and (options.manual == true or options.pull_current == true) then
            finish({ status = "deferred", reason = "offline" })
            return self:_pull({
                manual = options.manual == true,
                known_offline = true,
            })
        end
        finish({ status = "deferred", reason = "offline" })
        return false
    end
    local candidates, summary = self:_pending_candidates({
        book_id = options.book_id,
        manual = options.manual,
        resume_conflicts = options.resume_conflicts,
        retry_now = options.retry_now,
        skip_books = options.skip_books,
    })
    local selected = candidates[1]
    if not selected then
        local requested_book = tostring(options.book_id or "")
        local current_book = type(self.detect_book) == "function"
            and tostring(self.detect_book() or "") or ""
        local current_skipped = type(options.skip_books) == "table"
            and options.skip_books[current_book] == true
        if (options.manual == true or options.pull_current == true)
            and current_book ~= ""
            and not current_skipped
            and (requested_book == "" or requested_book == current_book) then
            finish({ status = "pulling", book_id = current_book })
            return self:_pull({ manual = options.manual == true })
        end
        finish({ status = summary.pending > 0 and "deferred" or "idle",
            reason = summary.conflicts > 0 and "conflict_pending" or nil,
            summary = summary })
        return false
    end
    if selected.decision == "local" then
        self.reconciling = true
        self.reconnect_checking = true
        return self:_upload_snapshot(
            selected.position,
            "network_restored",
            false,
            {
                identity = selected.identity,
                confirmed_local = true,
                done = finish,
            }
        )
    end
    local book = self.get_book(selected.book_id)
    local progress_state = BookStore.getReading(self.settings, selected.book_id)
    local chapters = type(book) == "table" and self.get_chapters(book) or nil
    if type(chapters) ~= "table" or #chapters == 0 then
        self:_persist(selected.book_id, {
            last_sync_error = "catalog_unavailable",
            pending_upload_retry_after = self.now() + RECONCILE_RETRY_SECONDS,
        })
        finish({ status = "error", book_id = selected.book_id,
            error = "catalog_unavailable" })
        self:request_sync("catalog_unavailable", {
            delay = RECONCILE_RETRY_SECONDS,
        })
        return false
    end

    self.reconciling = true
    self.reconnect_checking = true
    local started = self.run_online("progress_reconcile", function()
        if not operation_current() then return end
        local remote, fetch_error = self:_fetch_remote(selected.book_id, chapters)
        if not operation_current() then return end
        if not self:_pending_matches(selected.book_id, selected.identity) then
            finish({ status = "stale", book_id = selected.book_id })
            self:request_sync("stale_reconcile")
            return
        end
        if not remote then
            self:_persist(selected.book_id, {
                last_sync_error = tostring(fetch_error or "remote_unavailable"),
                pending_upload_retry_after = self.now() + RECONCILE_RETRY_SECONDS,
            })
            finish({ status = "error", book_id = selected.book_id,
                error = tostring(fetch_error or "remote_unavailable") })
            self:request_sync("remote_unavailable", {
                delay = RECONCILE_RETRY_SECONDS,
            })
            return
        end
        local relation = PositionMapper.compare(selected.position, remote,
            SOURCE_CONFLICT_THRESHOLD_PERCENT)
        local aligned = positions_match(selected.position, remote)
            or (positions_aligned(selected.position, remote,
                    SOURCE_CONFLICT_THRESHOLD_PERCENT)
                and remote.conflict ~= true)
        if aligned then
            local cleared = self:_clear_pending_if_matches(selected.book_id, selected.identity, {
                last_local_position = selected.position,
                last_remote_position = remote,
                last_confirmed_position = selected.position,
                last_confirmed_remote_position = remote,
                last_confirmed_account = self:_account_id(),
                verified_at = self.now(),
                verified_source = "positions_match",
                last_sync_error = false,
            })
            if cleared then
                self:_mark_reconciled_current(
                    selected.book_id, selected.position, remote, "positions_match")
                self:_note_sync_ack()
            end
            finish({ status = "synced", book_id = selected.book_id })
            self:request_sync("matching_progress_finished")
            return
        end
        if self:_matches_confirmed_pair(
            progress_state, selected.position, remote) then
            local cleared = self:_clear_pending_if_matches(
                selected.book_id, selected.identity, {
                    last_local_position = selected.position,
                    last_remote_position = remote,
                    verified_at = self.now(),
                    verified_source = "confirmed_pair_unchanged",
                    last_sync_error = false,
                })
            if cleared then
                self:_mark_reconciled_current(
                    selected.book_id, selected.position, remote,
                    "confirmed_pair_unchanged")
                self:_note_sync_ack()
            end
            finish({ status = "synced", book_id = selected.book_id })
            self:request_sync("confirmed_pair_unchanged")
            return
        end
        if self:_requires_choice(progress_state, selected.position, remote) then
            local _, shown = self:_present_pending_conflict(
                selected, remote, relation)
            finish({ status = "conflict", book_id = selected.book_id,
                choice_required = shown == true })
            self:request_sync("continue_after_conflict")
            return
        end

        self:_persist(selected.book_id, {
            pending_upload_decision = "local",
            last_sync_error = false,
        })
        self:_upload_snapshot(selected.position, "network_restored", false, {
            identity = selected.identity,
            confirmed_local = true,
            inside_online = true,
            done = finish,
        })
    end)
    if not started then
        finish({ status = "deferred", book_id = selected.book_id,
            reason = "online_task_unavailable" })
        self:request_sync("reconcile_start_failed", {
            delay = RECONCILE_RETRY_SECONDS,
        })
    end
    return started == true
end

function ProgressSync:on_network_connected(done)
    return self:request_sync("network_connected", {
        immediate = true,
    }, done)
end

function ProgressSync:sync_now()
    local book_id = self.detect_book()
    if not book_id or is_mp_book(book_id) then return false end
    if not self.is_online() then
        self.state = "offline"
        self.notify("offline", {})
        return false
    end
    return self:request_sync("manual_sync", {
        book_id = tostring(book_id),
        manual = true,
        pull_current = true,
        immediate = true,
    })
end

-- Capture provenance for durable time rows without opening the online report
-- gate. The document identity must still match the requested WeRead book.
function ProgressSync:position_for_capture(book_id)
    local current = self.detect_book()
    if not current or tostring(current) ~= tostring(book_id)
        or is_mp_book(book_id) then
        return nil, nil, false
    end
    local position, reason = self:capture_local()
    if not position then
        return nil, reason or "position_unavailable", true
    end
    return position, nil, true
end

function ProgressSync:position_for_report(book_id)
    local current = self.detect_book()
    if not current or tostring(current) ~= tostring(book_id)
        or is_mp_book(book_id) then
        return nil, nil, false
    end
    if not self.verified then
        return nil, "progress_unverified", true
    end
    local position, reason = self:capture_local()
    if not position then
        return nil, reason or "position_unavailable", true
    end
    if self.local_position
        and not PositionMapper.same_position(position, self.local_position) then
        self.dirty = true
    end
    self.local_position = position
    if not self.dirty then
        local book = BookStore.getReading(self.settings, book_id)
        local confirmed_local, confirmed_remote = self:_confirmed_positions(book)
        if confirmed_local and confirmed_remote
            and positions_match(position, confirmed_local)
            and not positions_match(confirmed_local, confirmed_remote)
            and has_physical_position(confirmed_remote) then
            local selected = live_report_position(
                book_id, position, confirmed_remote)
            return selected, nil, true
        end
    end
    return position, nil, true
end

function ProgressSync:status()
    return {
        state = self.state,
        book_id = self.current_book_id,
        verified = self.verified,
        dirty = self.dirty,
        pulling = self.pulling == true,
        uploading = self.uploading == true,
        local_position = copy(self.local_position),
        remote_position = copy(self.remote_position),
    }
end

return ProgressSync
