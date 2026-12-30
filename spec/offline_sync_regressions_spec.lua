-- Multi-module integration regressions wiring the real OfflineSync,
-- ProgressSync, ReadReport, OfflineAnnotations, SyncStatus and SQLite
-- LibraryDB together to verify cross-module races and state transitions.
package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function()
    return { open = helper.connect }
end
package.preload["ui/uimanager"] = function()
    return { scheduleIn = function() end, unschedule = function() end }
end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(v) return v end,
        T = function(v) return v end,
        display_error = tostring,
        file_exists = function() return false end,
        log_error = tostring,
    }
end
package.preload["weread.lib.logger"] = function()
    local noop = function() end
    return {
        info = noop, warn = noop, err = noop, debug = noop,
        scoped = function()
            return { info = noop, warn = noop, err = noop, debug = noop }
        end,
    }
end
package.preload["weread.lib.content"] = function()
    return {
        ensure_reader_state = function(_client, book)
            book.psvts = book.psvts or "psvts-1"
            book.pclts = book.pclts or "pclts-1"
            book.token = book.token or "token-1"
        end,
        load_catalog_cache = function() return nil end,
        save_catalog_cache = function() return true end,
        fetch_catalog = function()
            return { { chapterUid = 10, chapterIdx = 1, wordCount = 1000, title = "Ch 1" } }
        end,
        first_readable_chapter = function(chapters) return chapters and chapters[1] end,
    }
end

local LibraryDB = require("weread.lib.library_db")
local OfflineAnnotations = require("weread.lib.offline_annotations")
local OfflineSync = require("weread.lib.offline_sync")
local ProgressSync = require("weread.lib.progress_sync")
local ReadReport = require("weread.lib.read_report")
local SyncStatus = require("weread.lib.sync_status")

local chapters = {
    { chapterUid = 10, chapterIdx = 1, wordCount = 1000, title = "Ch 1" },
}

local function make_env(name)
    local unique = os.tmpname()
    os.remove(unique)
    local now = 1700000000
    local active_now = 100
    local online = true
    local current_book = "book_a"
    local current_page = 28
    local doc = {
        file = "/cache/book_a.epub",
        getCurrentPage = function() return current_page end,
        getPageCount = function() return 100 end,
    }
    local values = {
        account = { user_vid = unique .. "-" .. name },
        cookies = { wr_skey = "skey-1", wr_vid = "vid-1" },
        api_key = "",
        wr_ticket = "",
        wr_wrpa = "",
        sync = {
            heartbeat_minutes = 10,
            upload_annotations = true,
            pull_on_open = true,
            upload_on_close = true,
            ask_on_conflict = true,
        },
        read_report = {
            enabled = true,
            mode = "auto",
            interval_seconds = 30,
            report_on_open = true,
        },
        books = {
            book_a = { book_id = "book_a", title = "Book A" },
            book_b = { book_id = "book_b", title = "Book B" },
            book_c = { book_id = "book_c", title = "Book C" },
        },
    }
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            local value = values[key]
            return value == nil and default or value
        end,
        set = function(_self, key, value)
            values[key] = value
        end,
        flush = function() end,
        is_cookie_configured = function() return true end,
        is_api_configured = function() return false end,
    }
    local db = LibraryDB:new(settings)
    local db_path = db:databasePath()
    db:putChapters("book_a", chapters)
    db:putChapters("book_b", chapters)
    db:putChapters("book_c", chapters)

    local tasks = {}
    local scheduler = {
        scheduleIn = function(_self, delay, fn)
            tasks[#tasks + 1] = { due = active_now + (tonumber(delay) or 0), fn = fn }
        end,
        unschedule = function(_self, fn)
            for i = #tasks, 1, -1 do
                if tasks[i].fn == fn then table.remove(tasks, i) end
            end
        end,
    }
    local function drain(limit)
        limit = limit or 60
        local ran = 0
        while #tasks > 0 do
            local best_i, best_due
            for i, item in ipairs(tasks) do
                if item.due <= active_now + 2 and (not best_due or item.due < best_due) then
                    best_i, best_due = i, item.due
                end
            end
            if not best_i then break end
            if best_due > active_now then
                local step = best_due - active_now
                active_now = best_due
                now = now + step
            end
            ran = ran + 1
            assert(ran <= limit, "scheduler did not quiesce in " .. name)
            local item = table.remove(tasks, best_i)
            item.fn()
        end
    end

    local remotes = {
        book_a = { bookId = "book_a", progress = 20, chapterUid = 10, chapterIdx = 1, chapterOffset = 200, updateTime = 10 },
        book_b = { bookId = "book_b", progress = 28, chapterUid = 10, chapterIdx = 1, chapterOffset = 280, updateTime = 10 },
        book_c = { bookId = "book_c", progress = 60, chapterUid = 10, chapterIdx = 1, chapterOffset = 600, updateTime = 10 },
    }
    local sent_reads = {}
    local deferred_upload
    local manual_notices = {}
    local choices = {}
    local progress_notices = {}
    local jump_ok = true

    local client = {
        settings = settings,
        probe_sync = function(_self, book_id)
            return online and remotes[book_id] ~= nil,
                online and "verified" or "service_unreachable"
        end,
        get_web_progress = function(_self, book_id)
            if not online then error("timeout") end
            return remotes[book_id]
        end,
        report_read = function(_self, payload)
            sent_reads[#sent_reads + 1] = payload
            return { succ = 1, synckey = "sk" }, 200
        end,
        add_bookmark = function() return "bm-1" end,
        add_private_review = function() return "rev-1" end,
        remove_bookmark = function() return true end,
        remove_private_review = function() return true end,
    }

    local plugin = {
        settings = settings,
        library_db = db,
        client = client,
        isNetworkConnected = function() return online end,
        isWifiEnabledForSync = function() return online end,
        showManualSyncResult = function(_self, reason)
            manual_notices[#manual_notices + 1] = reason
        end,
    }
    local probe_worker = {
        available = function() return false end,
    }
    plugin.offline_sync = OfflineSync:new(plugin, scheduler, probe_worker, function()
        return active_now
    end)
    plugin.read_report = ReadReport:new{
        gate = function(kind, context) return plugin.offline_sync:gate(kind, context) end,
        request_sync = function(reason, context) return plugin.offline_sync:request(reason, context) end,
        settings = settings,
        client = client,
        library_db = db,
        scheduler = scheduler,
        get_document = function() return doc end,
        detect_book = function() return current_book end,
        position_provider = function(book_id)
            return plugin.progress_sync:position_for_report(book_id)
        end,
        capture_position_provider = function(book_id)
            return plugin.progress_sync:position_for_capture(book_id)
        end,
        on_live_position_ack = function(book_id, sent_position, account_key)
            return plugin.progress_sync:on_live_position_ack(book_id, sent_position, account_key)
        end,
        is_online = function() return plugin.offline_sync:isConnected() end,
        subprocess = false,
        now = function() return now end,
        active_now = function() return active_now end,
    }
    plugin.progress_sync = ProgressSync:new{
        request_sync = function(reason, context) return plugin.offline_sync:request(reason, context) end,
        settings = settings,
        library_db = db,
        client = client,
        scheduler = scheduler,
        get_document = function() return doc end,
        detect_book = function() return current_book end,
        get_book = function(book_id) return values.books[book_id] end,
        get_chapters = function() return chapters end,
        get_file_context = function() return 1, chapters[1], true end,
        run_online = function(kind, fn)
            if deferred_upload == true
                and (kind == "progress_reconcile" or kind == "progress_upload") then
                deferred_upload = fn
                return true
            end
            fn()
            return true
        end,
        upload_position = function(book_id, position, elapsed)
            return plugin.read_report:upload_position(book_id, position, elapsed)
        end,
        goto_fraction = function()
            if not jump_ok then return false, "jump_failed" end
            return true
        end,
        open_chapter = function() return true end,
        is_online = function() return plugin.offline_sync:isConnected() end,
        on_choice = function(context) choices[#choices + 1] = context end,
        notify = function(code, data)
            progress_notices[#progress_notices + 1] = code
            plugin.offline_sync:handlesProgressNotice(code)
            return data
        end,
        now = function() return now end,
    }
    plugin._offlineAnnotationCoordinator = function() return nil end

    local function cleanup()
        plugin.offline_sync:deactivate()
        SyncStatus.invalidateAccount(settings)
        os.remove(db_path)
        os.remove(db_path .. "-wal")
        os.remove(db_path .. "-shm")
    end

    return {
        plugin = plugin, db = db, values = values, settings = settings,
        remotes = remotes, sent_reads = sent_reads, choices = choices,
        manual_notices = manual_notices, progress_notices = progress_notices,
        drain = drain, cleanup = cleanup,
        set_online = function(v) online = v end,
        set_book = function(b, p) current_book = b; if p then current_page = p end end,
        set_page = function(p) current_page = p end,
        set_jump_ok = function(v) jump_ok = v end,
        advance = function(sec) now = now + sec; active_now = active_now + sec end,
        hold_next_upload = function() deferred_upload = true end,
        run_held_upload = function()
            local fn = assert(type(deferred_upload) == "function" and deferred_upload)
            deferred_upload = nil
            fn()
        end,
    }
end

-- 1. Same-book mid-upload page turn (28% -> 35%): stale 28% ACK must not clear
-- dirty flag, so closing the book still captures and queues 35%.
do
    local env = make_env("same-book-turn")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    env.values.books.book_a.last_confirmed_account = account_id
    env.values.books.book_a.last_confirmed_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 200, percent = 20,
    }
    env.values.books.book_a.last_confirmed_remote_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 200, percent = 20,
    }
    p.offline_sync:activate()
    env.advance(1)
    env.drain()

    -- Open offline at 20%, turn to 28%, capture pending upload.
    env.set_page(20)
    env.set_online(false)
    p.progress_sync:on_reader_ready()
    env.advance(1)
    env.drain()
    env.set_page(28)
    p.progress_sync:on_page_update()
    assert(p.progress_sync:capture_for_reconnect())

    -- Reconnect and start uploading 28%, holding the upload in flight.
    env.set_online(true)
    env.hold_next_upload()
    p.offline_sync:request("network_connected")
    env.advance(1)
    env.drain()

    -- While 28% is still in flight, user continues reading to 35%.
    env.set_page(35)
    p.progress_sync:on_page_update()
    assert(p.progress_sync.dirty == true and p.progress_sync.local_position.percent == 35)

    -- 28% upload completes and receives ACK.
    env.run_held_upload()
    assert(p.progress_sync.verified == true,
        "reconciled upload did not mark open book verified")
    assert(p.progress_sync.dirty == true,
        "stale 28% ACK cleared dirty flag after user already turned to 35%")

    -- Closing the book while offline must still save 35% to pending_upload_position.
    env.set_online(false)
    p.progress_sync:on_close_document()
    assert(env.values.books.book_a.pending_upload_position
        and env.values.books.book_a.pending_upload_position.percent == 35,
        "35% reading progress was lost on close after stale 28% ACK")
    env.cleanup()
end

-- 2. Real OfflineSync + real ProgressSync: reading Book B while Book A and Book C
-- both have deferred conflicts. One manual sync inside Book B pulls Book B, then
-- prompts Book A, then prompts Book C, and finishes cleanly.
do
    local env = make_env("multi-book-conflicts")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    env.set_book("book_b", 28)
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 100, percent = 10, captured_at = 1,
    }
    env.values.books.book_a.pending_upload_blocked = true
    env.values.books.book_a.pending_upload_prompted = true
    env.values.books.book_c.pending_upload_account = account_id
    env.values.books.book_c.pending_upload_position = {
        book_id = "book_c", chapter_uid = 10, chapter_offset = 150, percent = 15, captured_at = 2,
    }
    env.values.books.book_c.pending_upload_blocked = true
    env.values.books.book_c.pending_upload_prompted = true
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.advance(1)
    env.drain()
    assert(p.offline_sync:startManual("book_b"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 1 and env.choices[1].book_id == "book_a",
        "manual sync inside book_b failed to reopen deferred conflict on book_a")
    assert(env.choices[1].use_remote())
    env.advance(1)
    env.drain()
    assert(#env.choices == 2 and env.choices[2].book_id == "book_c",
        "resolving book_a did not continue to deferred conflict on book_c")
    assert(env.choices[2].use_remote())
    env.advance(1)
    env.drain()
    assert(env.values.books.book_a.pending_upload_position == nil
        and env.values.books.book_c.pending_upload_position == nil,
        "deferred conflicts were not cleared")
    assert(env.manual_notices[#env.manual_notices] == "matched",
        "manual sync did not finish cleanly after resolving all conflicts: "
            .. tostring(env.manual_notices[#env.manual_notices]))
    env.cleanup()
end

-- 3. Real OfflineSync + real ProgressSync + real ReadReport:
-- (a) use_remote() failure releases awaiting_choice and unblocks manual sync + gate;
-- (b) deferred conflict hands live_pending read time straight to visible pending.
do
    local env = make_env("conflict-failure-and-live-handoff")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    env.set_book("book_a", 10)
    env.remotes.book_a = {
        bookId = "book_a", progress = 60, chapterUid = 10,
        chapterIdx = 1, chapterOffset = 600, updateTime = 20,
    }
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 100, percent = 10, captured_at = 1,
    }
    env.values.books.book_a.pending_upload_blocked = true
    env.values.books.book_a.pending_upload_prompted = true
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.advance(1)
    env.drain()
    env.set_jump_ok(false)
    assert(p.offline_sync:startManual("book_a"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 1 and p.progress_sync:awaiting_choice("book_a"))
    assert(env.choices[1].use_remote() == false, "failing jump should return false")
    assert(not p.progress_sync:awaiting_choice(),
        "failed use_remote leaked awaiting_choice")
    env.advance(1)
    env.drain()
    assert(env.manual_notices[#env.manual_notices] == "progress_failed",
        "manual sync did not terminate after failed use_remote: "
            .. tostring(env.manual_notices[#env.manual_notices]))

    -- Second manual sync tap must work (not silently wedged).
    env.set_jump_ok(true)
    assert(p.offline_sync:startManual("book_a"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 2, "second manual sync was wedged after failed use_remote")
    assert(env.choices[2].later())
    env.advance(1)
    env.drain()
    assert(env.manual_notices[#env.manual_notices] == "conflict")

    -- Reading online for 30s while conflict is deferred must NOT hide time in live_pending.
    assert(p.read_report:start("reader_ready"))
    env.advance(30)
    assert(not p.read_report:_precheck(),
        "live tick should not bypass a deferred conflict on the same book")
    local snap = SyncStatus.get(p)
    assert(snap.pending_seconds == 30 and not env.db:nextLiveReadTime("book_a"),
        "online reading during a deferred conflict stayed hidden in live_pending: "
            .. tostring(snap.pending_seconds))
    env.cleanup()
end

-- 4. Real OfflineAnnotations + SQLite: 3 consecutive snapshots after deleting an
-- unknown annotation never flip to delete_pending or lose the DB row.
do
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-ann-int" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local db = LibraryDB:new(settings)
    local path = db:databasePath()
    local active_task
    local worker = {
        busy = function() return active_task ~= nil end,
        start = function(_self, opts) active_task = opts; return true, {} end,
    }
    local deletes_sent = 0
    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_bookmark = function() return nil, "unknown" end,
            remove_bookmark = function() deletes_sent = deletes_sent + 1; return false, "rejected" end,
        },
        worker = worker,
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = {
            resolve = function(_doc, _book, ann)
                return { bookId = "book", chapterUid = 1, range = ann.id, markText = ann.text }
            end,
        },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return { file = "/book.epub" } end,
        get_book = function() return { book_id = "book" } end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
    }
    local anns = { { id = "u1", page = "p1", text = "lost reply", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain() and active_task)
    local task = active_task; active_task = nil
    local ok, val = pcall(task.task, { checkCancelled = function() end })
    task.on_done({ ok = ok, value = val })
    assert(db:localAnnotationStatus().unknown == 1)

    -- Delete locally and trigger 3 consecutive snapshots.
    anns = {}
    for _ = 1, 3 do
        assert(coord:capture("book", "/book.epub", anns, nil))
        assert(not coord:drain(), "delete_unknown must not start a remote delete")
    end
    assert(deletes_sent == 0 and db:localAnnotationStatus().delete_unknown == 1,
        "repeated snapshots dropped or replayed delete_unknown row")

    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end

-- 5. P0-1: Manual background ReadReport across 10 FileManager -> ReaderUI ->
-- CloseDocument cycles never double-counts reading time, leaks timers, or pins
-- old FileManager/ReaderUI plugin instances in memory.
do
    local ReaderLifecycle = require("weread.lib.reader_lifecycle")
    local unique = os.tmpname()
    os.remove(unique)
    local now = 1700010000
    local active_now = 1000
    local values = {
        account = { user_vid = unique .. "-manual-bg" },
        cookies = { wr_skey = "skey-1", wr_vid = "vid-1" },
        api_key = "",
        wr_ticket = "",
        wr_wrpa = "",
        sync = { heartbeat_minutes = 10, upload_annotations = true },
        read_report = {
            enabled = true,
            mode = "manual",
            book_id = "manual-book",
            book_title = "Manual Book",
            interval_seconds = 30,
            report_on_open = false,
        },
        books = {
            ["manual-book"] = { book_id = "manual-book", title = "Manual Book" },
        },
    }
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            local value = values[key]
            return value == nil and default or value
        end,
        set = function(_self, key, value) values[key] = value end,
        flush = function() end,
        is_cookie_configured = function() return true end,
        is_api_configured = function() return false end,
    }
    local db = LibraryDB:new(settings)
    local db_path = db:databasePath()
    local tasks = {}
    local scheduler = {
        scheduleIn = function(_self, delay, fn)
            tasks[#tasks + 1] = { due = active_now + (tonumber(delay) or 0), fn = fn }
        end,
        unschedule = function(_self, fn)
            for i = #tasks, 1, -1 do
                if tasks[i].fn == fn then table.remove(tasks, i) end
            end
        end,
    }
    local function run_due()
        local ran = 0
        while true do
            local best_i, best_due
            for i, item in ipairs(tasks) do
                if item.due <= active_now and (not best_due or item.due < best_due) then
                    best_i, best_due = i, item.due
                end
            end
            if not best_i then break end
            ran = ran + 1
            assert(ran <= 100, "manual background scheduler did not quiesce")
            local item = table.remove(tasks, best_i)
            item.fn()
        end
    end
    local function make_surface(has_document)
        local doc = has_document and { file = "/cache/manual.epub" } or nil
        local plugin = {
            ui = { document = doc },
            settings = settings,
            library_db = db,
            client = { settings = settings, probe_sync = function() return false, "offline" end },
            isNetworkConnected = function() return false end,
            isWifiEnabledForSync = function() return false end,
            showManualSyncResult = function() end,
            progress_sync = {
                has_offline_movement = function() return false end,
                has_pending = function() return false, { actionable = 0, pending = 0, conflicts = 0 } end,
                has_pending_for_book = function() return false end,
                capture_for_reconnect = function() end,
                awaiting_choice = function() return false end,
            },
            _offlineAnnotationCoordinator = function() return nil end,
        }
        plugin.offline_sync = OfflineSync:new(
            plugin, scheduler, { available = function() return false end },
            function() return active_now end)
        plugin.read_report = ReadReport:new{
            gate = function(kind, context) return plugin.offline_sync:gate(kind, context) end,
            request_sync = function(reason, context) return plugin.offline_sync:request(reason, context) end,
            settings = settings,
            client = plugin.client,
            library_db = db,
            scheduler = scheduler,
            get_document = function() return doc end,
            detect_book = function() return has_document and "manual-book" or nil end,
            is_online = function() return plugin.offline_sync:isConnected() end,
            is_active = function() return plugin.offline_sync:isActive() end,
            subprocess = false,
            now = function() return now end,
            active_now = function() return active_now end,
        }
        return plugin
    end

    local weak_fm = setmetatable({}, { __mode = "v" })
    local weak_reader = setmetatable({}, { __mode = "v" })
    for cycle = 1, 10 do
        do
            local fm = make_surface(false)
            weak_fm[cycle] = fm
            fm.offline_sync:activate()
            if fm.offline_sync:isActive() then
                fm.read_report:maybe_start("plugin_start")
            end

            local reader = make_surface(true)
            weak_reader[cycle] = reader
            reader.offline_sync:activate()
            reader.read_report:on_reader_ready()
            assert(fm.read_report.task == nil,
                "old FileManager ReadReport timer stayed active after ReaderUI takeover")

            for _ = 1, 3 do
                now = now + 30
                active_now = active_now + 30
                run_due()
            end

            reader.read_report:on_close_document({ handoff = true })
            reader.offline_sync:deactivate()
        end
        collectgarbage("collect")
        collectgarbage("collect")
    end

    local status = db:offlineStatus()
    assert(status.pending_seconds == 900,
        "10x90s manual background cycles queued wrong total seconds: "
            .. tostring(status.pending_seconds))
    assert(#tasks == 0,
        "leaked scheduled tasks remained after closing all surfaces: " .. tostring(#tasks))
    for cycle = 1, 10 do
        assert(weak_fm[cycle] == nil,
            "FileManager plugin instance leaked on cycle " .. tostring(cycle))
        assert(weak_reader[cycle] == nil,
            "ReaderUI plugin instance leaked on cycle " .. tostring(cycle))
    end

    -- FileManager close widget releases active coordinator and background timer.
    local fm_close = make_surface(false)
    fm_close.offline_sync:activate()
    assert(fm_close.read_report.task ~= nil)
    ReaderLifecycle.onCloseWidget(fm_close)
    assert(not fm_close.offline_sync:isActive() and fm_close.read_report.task == nil
        and #tasks == 0,
        "FileManager onCloseWidget did not stop coordinator and background timer")

    SyncStatus.invalidateAccount(settings)
    os.remove(db_path)
    os.remove(db_path .. "-wal")
    os.remove(db_path .. "-shm")
end

-- 6. P0-2 & P0-3: Annotation unknown creation stays quarantined across
-- snapshots, and edits/kind-reversions during replace_delete_pending are
-- synced accurately to WeRead using the real created remote_kind.
do
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-ann-p0" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local db = LibraryDB:new(settings)
    local path = db:databasePath()
    local active_task
    local worker = {
        busy = function() return active_task ~= nil end,
        start = function(_self, opts) active_task = opts; return true, {} end,
    }
    local cloud_bookmarks = {}
    local cloud_reviews = {}
    local bm_seq, rev_seq = 0, 0
    local create_review_calls = 0
    local remove_bm_fail = false
    local create_review_unknown = false
    local wrong_delete_calls = 0
    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_bookmark = function(_self, payload)
                bm_seq = bm_seq + 1
                local id = "bm-" .. bm_seq
                cloud_bookmarks[id] = payload.markText
                return id
            end,
            add_private_review = function(_self, payload)
                create_review_calls = create_review_calls + 1
                rev_seq = rev_seq + 1
                local id = "rev-" .. rev_seq
                cloud_reviews[id] = payload.content
                if create_review_unknown then
                    return nil, "unknown"
                end
                return id
            end,
            remove_bookmark = function(_self, id)
                if remove_bm_fail then return false, "rejected" end
                if not cloud_bookmarks[id] then wrong_delete_calls = wrong_delete_calls + 1 end
                cloud_bookmarks[id] = nil
                return true
            end,
            remove_private_review = function(_self, id)
                if not cloud_reviews[id] then wrong_delete_calls = wrong_delete_calls + 1 end
                cloud_reviews[id] = nil
                return true
            end,
        },
        worker = worker,
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = {
            resolve = function(_doc, _book, ann)
                return { bookId = "book", chapterUid = 1, range = ann.id, markText = ann.text }
            end,
        },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return { file = "/book.epub" } end,
        get_book = function() return { book_id = "book" } end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
    }
    local function finish_task()
        local task = assert(active_task)
        active_task = nil
        local ok, val = pcall(task.task, { checkCancelled = function() end })
        task.on_done({ ok = ok, value = val })
    end
    local function expire_backoff()
        local raw = assert(db:open())
        raw:exec("UPDATE local_annotation_outbox SET last_attempt_at=0")
        raw:close()
    end

    -- P0-2: Highlight -> thought creation loses reply (unknown). Identical
    -- snapshot refreshes must never flip back to delete_pending or duplicate.
    local anns = { { id = "p02", page = "p1", text = "lost create", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().synced == 1)

    create_review_unknown = true
    anns[1].note = "thought v1"
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain())
    finish_task()
    assert(create_review_calls == 1 and db:localAnnotationStatus().unknown == 1,
        "lost review create did not enter unknown")
    create_review_unknown = false
    for _ = 1, 3 do
        assert(coord:capture("book", "/book.epub", anns, nil))
        assert(not coord:drain(),
            "identical snapshot re-queued unknown thought replacement")
    end
    assert(create_review_calls == 1 and db:localAnnotationStatus().unknown == 1
        and db:localAnnotationStatus().delete_pending == nil,
        "unknown thought replacement was duplicated after snapshot refresh")

    -- P0-3A: Highlight -> thought "first", delete old bm fails -> edit to
    -- "revised" during replace_delete_pending -> retry delete succeeds -> must
    -- upload "revised" and remove "first".
    anns[2] = { id = "p03a", page = "p2", text = "edit during retry", drawer = "lighten" }
    assert(coord:capture("book", "/book.epub", anns, { anns[2] }))
    assert(coord:drain())
    finish_task()

    remove_bm_fail = true
    anns[2].note = "first"
    assert(coord:capture("book", "/book.epub", anns, { anns[2] }))
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().replace_delete_pending == 1)

    anns[2].note = "revised"
    assert(coord:capture("book", "/book.epub", anns, { anns[2] }))
    assert(db:localAnnotationStatus().replace_delete_pending == 1)

    remove_bm_fail = false
    expire_backoff()
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().update_pending == 1,
        "edit made during replace_delete_pending was silently marked synced")
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().update_pending == nil
        and db:localAnnotationStatus().synced == 1,
        "revised thought did not finish syncing")
    local live_reviews = {}
    for id, content in pairs(cloud_reviews) do
        if id ~= "rev-1" then live_reviews[id] = content end
    end
    local rev_count, rev_content = 0, nil
    for _, content in pairs(live_reviews) do
        rev_count = rev_count + 1
        rev_content = content
    end
    assert(rev_count == 1 and rev_content == "revised",
        "WeRead cloud did not converge to the single revised thought: "
            .. tostring(rev_count) .. "/" .. tostring(rev_content))

    -- P0-3B: Highlight -> thought "temp", delete old bm fails -> revert back to
    -- highlight during replace_delete_pending -> retry delete succeeds -> must
    -- record remote_kind='thought' and remove_private_review on the temp thought.
    anns[3] = { id = "p03b", page = "p3", text = "revert kind", drawer = "lighten" }
    assert(coord:capture("book", "/book.epub", anns, { anns[3] }))
    assert(coord:drain())
    finish_task()

    remove_bm_fail = true
    anns[3].note = "temp thought"
    assert(coord:capture("book", "/book.epub", anns, { anns[3] }))
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().replace_delete_pending == 1)

    anns[3].note = nil
    assert(coord:capture("book", "/book.epub", anns, { anns[3] }))
    remove_bm_fail = false
    expire_backoff()
    assert(coord:drain())
    finish_task()
    assert(db:localAnnotationStatus().update_pending == 1,
        "reverting thought to highlight during replace_delete_pending was lost")
    assert(coord:drain())
    finish_task()
    assert(wrong_delete_calls == 0,
        "reverted replacement called remove endpoint for wrong remote_kind")
    assert(db:localAnnotationStatus().synced == 2,
        "reverted highlight did not finish syncing")

    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end

-- 7. P0-4: Upgrading a v1.8.15 (schema v6) database containing corrupted
-- annotation rows repairs them without empty-ID deletes or duplicate creates.
do
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v6-upgrade" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local probe_db = LibraryDB:new(settings)
    local db_path = probe_db:databasePath()
    local raw = assert(helper.connect(db_path))
    raw:exec([[
        CREATE TABLE local_annotation_snapshots (
            book_id       TEXT NOT NULL,
            document_path TEXT NOT NULL,
            payload       TEXT NOT NULL,
            updated_at    INTEGER NOT NULL,
            sync_state    TEXT NOT NULL DEFAULT 'local_pending',
            PRIMARY KEY (book_id, document_path)
        ) WITHOUT ROWID;
        CREATE TABLE local_annotation_outbox (
            local_id        TEXT PRIMARY KEY,
            book_id         TEXT NOT NULL,
            document_path   TEXT NOT NULL,
            kind            TEXT NOT NULL,
            payload         TEXT NOT NULL,
            upload_payload  TEXT NOT NULL DEFAULT '',
            present         INTEGER NOT NULL DEFAULT 1,
            sync_state      TEXT NOT NULL,
            remote_id       TEXT NOT NULL DEFAULT '',
            remote_kind     TEXT NOT NULL DEFAULT '',
            replacement_id  TEXT NOT NULL DEFAULT '',
            created_at      INTEGER NOT NULL,
            updated_at      INTEGER NOT NULL,
            last_attempt_at INTEGER NOT NULL DEFAULT 0,
            last_error      TEXT NOT NULL DEFAULT '',
            claim_token     TEXT NOT NULL DEFAULT '',
            claimed_at      INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO local_annotation_outbox
            (local_id, book_id, document_path, kind, payload, upload_payload,
             present, sync_state, remote_id, remote_kind, replacement_id,
             created_at, updated_at)
        VALUES
            ('legacy-empty-del', 'book', '/b.epub', 'highlight', '{"text":"a"}', '{"range":"1"}',
             0, 'delete_pending', '', 'highlight', '', 1, 1),
            ('legacy-replace', 'book', '/b.epub', 'thought', '{"text":"b","note":"n"}', '{"range":"2"}',
             1, 'delete_pending', 'bm-old', 'highlight', 'rev-old', 1, 2),
            ('legacy-replace-orphan', 'book', '/b.epub', 'thought', '{"text":"c","note":"n"}', '{"range":"3"}',
             1, 'delete_pending', '', 'highlight', 'rev-orphan', 1, 3),
            ('legacy-del-unknown', 'book', '/b.epub', 'highlight', '{"text":"d"}', '{"range":"4"}',
             0, 'delete_unknown', '', 'highlight', '', 1, 4);
        PRAGMA user_version = 6;
    ]])
    raw:close()

    local db = LibraryDB:new(settings)
    local counts = db:localAnnotationStatus()
    assert(counts.delete_unknown == 2,
        "legacy empty-id delete_pending was not quarantined to delete_unknown")
    assert(counts.replace_delete_pending == 1,
        "legacy downgraded replacement was not repaired to replace_delete_pending")
    assert(counts.replace_delete_unknown == 1,
        "legacy replacement without remote_id was not repaired to replace_delete_unknown")
    assert(counts.delete_pending == nil,
        "corrupted delete_pending rows remained after v7 migration")

    local empty_deletes, created_reviews, deleted_ids = 0, 0, {}
    local active_task
    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_private_review = function() created_reviews = created_reviews + 1; return "dup" end,
            remove_bookmark = function(_self, id)
                if id == "" then empty_deletes = empty_deletes + 1 end
                deleted_ids[#deleted_ids + 1] = id
                return true
            end,
        },
        worker = {
            busy = function() return active_task ~= nil end,
            start = function(_self, opts) active_task = opts; return true, {} end,
        },
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = { resolve = function() return nil, "unused" end },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return nil end,
        get_book = function() return nil end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
    }
    assert(coord:drain() and active_task)
    local task = active_task; active_task = nil
    local ok, val = pcall(task.task, { checkCancelled = function() end })
    task.on_done({ ok = ok, value = val })
    assert(not coord:drain(), "quarantined legacy rows kept replaying")
    assert(empty_deletes == 0 and created_reviews == 0
        and #deleted_ids == 1 and deleted_ids[1] == "bm-old",
        "v8 migration did not perform clean single replace_delete on bm-old")
    -- P0-1: Legacy pre-v1.8.17 replacements lack replacement_kind/hash, so
    -- after deleting bm-old they must enter 'unknown' for verification rather
    -- than blindly marking possibly-edited local text as synced.
    assert(db:localAnnotationStatus().synced == nil
        and db:localAnnotationStatus().unknown == 1
        and db:localAnnotationStatus().delete_unknown == 2
        and db:localAnnotationStatus().replace_delete_unknown == 1)
    local legacy_reviews = db:listAnnotationReview()
    local saw_legacy_unverified = false
    for _, item in ipairs(legacy_reviews) do
        if item.local_id == "legacy-replace"
            and item.reason == "legacy_replacement_unverified" then
            saw_legacy_unverified = true
        end
    end
    assert(saw_legacy_unverified,
        "legacy replacement without replacement_hash was not flagged in review list")

    os.remove(db_path)
    os.remove(db_path .. "-wal")
    os.remove(db_path .. "-shm")
end

-- 8. P1-1 / P1-3: Live position ACK clears pending conflict while choice
-- dialog is open. Stale 'later' finishes manual sync immediately; stale
-- 'use_remote'/'keep_local' on the open book immediately re-pulls and presents
-- a valid fresh choice instead of falsely reporting 'uploaded'; offline stale
-- 'use_remote' finishes with 'choice_stale' instead of 'uploaded'.
for _, button in ipairs({ "use_remote", "keep_local", "later" }) do
    local env = make_env("stale-choice-" .. button)
    local p = env.plugin
    local account_id = env.values.account.user_vid
    local pending_pos = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 500, percent = 50, captured_at = 1,
    }
    env.set_book("book_a", 50)
    env.remotes.book_a = {
        bookId = "book_a", progress = 70, chapterUid = 10,
        chapterIdx = 1, chapterOffset = 700, updateTime = 20,
    }
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = pending_pos
    env.values.books.book_a.pending_upload_blocked = true
    env.values.books.book_a.pending_upload_prompted = true
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.advance(1)
    env.drain()
    assert(p.offline_sync:startManual("book_a"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 1 and p.progress_sync:awaiting_choice("book_a"))

    -- In-flight 30s online ACK arrives and clears pending_upload_position.
    p.progress_sync:on_live_position_ack("book_a", pending_pos, env.db:accountKey())
    assert(env.values.books.book_a.pending_upload_position == nil)

    local notices_before = #env.manual_notices
    assert(env.choices[1][button]() == false,
        "stale " .. button .. " unexpectedly returned true")
    assert(not p.progress_sync:awaiting_choice(),
        "stale " .. button .. " left awaiting_choice set")
    env.drain()

    if button == "later" then
        assert(#env.manual_notices > notices_before,
            "stale later did not wake OfflineSync to finish manual sync")
        local started_count = #env.manual_notices
        assert(p.offline_sync:startManual("book_a"))
        env.drain()
        assert(#env.choices == 2 and env.manual_notices[started_count + 1] == "started",
            "follow-up manual sync stayed wedged after stale later")
        assert(env.choices[2].use_remote())
        env.drain()
        assert(#env.manual_notices >= started_count + 2)
    else
        -- Action button must NOT falsely finish with 'uploaded' while 50% vs 70%
        -- remains unresolved: it re-pulls immediately and opens a valid choice.
        assert(#env.manual_notices == notices_before,
            "stale " .. button .. " falsely terminated manual sync without rechecking")
        assert(#env.choices == 2 and p.progress_sync:awaiting_choice("book_a"),
            "stale " .. button .. " did not re-pull and present a fresh valid choice")
        assert(env.choices[2].use_remote() == true,
            "fresh choice after stale " .. button .. " failed to apply remote progress")
        env.drain()
        assert(#env.manual_notices == notices_before + 1
            and env.manual_notices[#env.manual_notices] == "matched",
            "manual sync did not finish cleanly after resolving fresh choice")
    end
    env.cleanup()
end

-- Closed-book stale use_remote reports choice_stale (never 'uploaded') and allows retry.
do
    local env = make_env("stale-choice-closed-book")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    local pending_pos = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 500, percent = 50, captured_at = 1,
    }
    env.set_book("book_a", 50)
    env.remotes.book_a = {
        bookId = "book_a", progress = 70, chapterUid = 10,
        chapterIdx = 1, chapterOffset = 700, updateTime = 20,
    }
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = pending_pos
    env.values.books.book_a.pending_upload_blocked = true
    env.values.books.book_a.pending_upload_prompted = true
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.advance(1)
    env.drain()
    assert(p.offline_sync:startManual("book_a"))
    env.advance(1)
    env.drain()
    p.progress_sync:on_live_position_ack("book_a", pending_pos, env.db:accountKey())
    env.set_book("book_b", 28)
    assert(env.choices[1].use_remote() == false)
    env.drain()
    assert(env.manual_notices[#env.manual_notices] == "choice_stale",
        "closed-book stale use_remote did not report choice_stale: "
            .. tostring(env.manual_notices[#env.manual_notices]))
    env.cleanup()
end

-- 9. P1-2: Multi-book conflicts where Book A is deferred with "Later" still
-- proceed to Book C in the same manual sync; next manual sync prompts A again.
do
    local env = make_env("per-book-later")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    env.set_book("book_b", 28)
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 100, percent = 10, captured_at = 1,
    }
    env.values.books.book_a.pending_upload_blocked = true
    env.values.books.book_a.pending_upload_prompted = true
    env.values.books.book_c.pending_upload_account = account_id
    env.values.books.book_c.pending_upload_position = {
        book_id = "book_c", chapter_uid = 10, chapter_offset = 150, percent = 15, captured_at = 2,
    }
    env.values.books.book_c.pending_upload_blocked = true
    env.values.books.book_c.pending_upload_prompted = true
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.advance(1)
    env.drain()
    assert(p.offline_sync:startManual("book_b"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 1 and env.choices[1].book_id == "book_a")
    assert(env.choices[1].later())
    env.advance(1)
    env.drain()
    assert(#env.choices == 2 and env.choices[2].book_id == "book_c",
        "choosing Later on book_a blocked book_c in the same manual sync")
    assert(env.choices[2].use_remote())
    env.advance(1)
    env.drain()
    assert(env.values.books.book_c.pending_upload_position == nil
        and env.values.books.book_a.pending_upload_position ~= nil)
    assert(env.manual_notices[#env.manual_notices] == "conflict",
        "manual sync did not report remaining deferred conflict: "
            .. tostring(env.manual_notices[#env.manual_notices]))

    -- Next manual sync prompts book_a again.
    assert(p.offline_sync:startManual("book_b"))
    env.advance(1)
    env.drain()
    assert(#env.choices == 3 and env.choices[3].book_id == "book_a",
        "next manual sync did not revisit previously deferred book_a")
    env.cleanup()
end

-- 10. P1-5: Live reading-time slice captured while progress reconciliation is
-- comparing (progress_pending) is immediately released to visible pending_seconds
-- as soon as reconciliation detects a conflict.
do
    local env = make_env("live-pending-on-conflict")
    local p = env.plugin
    local account_id = env.values.account.user_vid
    env.set_book("book_a", 10)
    env.remotes.book_a = {
        bookId = "book_a", progress = 60, chapterUid = 10,
        chapterIdx = 1, chapterOffset = 600, updateTime = 20,
    }
    env.values.books.book_a.pending_upload_account = account_id
    env.values.books.book_a.pending_upload_position = {
        book_id = "book_a", chapter_uid = 10, chapter_offset = 100, percent = 10, captured_at = 1,
    }
    env.values.books.book_a.pending_upload_blocked = false
    SyncStatus.invalidate(env.settings)

    p.offline_sync:activate()
    env.hold_next_upload()
    env.advance(1)
    env.drain()

    -- Reconcile is in flight (not yet blocked). Live 30s tick stays live_pending.
    assert(p.read_report:start("reader_ready"))
    env.advance(30)
    assert(not p.read_report:_precheck())
    assert(env.db:nextLiveReadTime("book_a") ~= nil
        and SyncStatus.get(p).pending_seconds == 0,
        "precondition: slice should begin as live_pending while reconcile runs")

    -- Reconcile finishes and discovers a conflict -> immediately hands off.
    env.run_held_upload()
    assert(#env.choices == 1)
    local snap = SyncStatus.get(p)
    assert(snap.pending_seconds == 30 and env.db:nextLiveReadTime("book_a") == nil,
        "discovering progress conflict left live_pending reading time hidden: "
            .. tostring(snap.pending_seconds))
    env.cleanup()
end

-- 11. v1.8.17 audit P0-2, P0-3, P0-4 & P1-1:
-- (a) P0-2: After 3x rejection of replace_delete_pending, deleting locally
--     cleans up BOTH old bm and new rv1 (no cloud orphan); editing to v2
--     cleans up old bm and then uploads v2 (no stuck rejected row).
-- (b) P0-3: Editing a synced highlight/thought to an ambiguous selection clears
--     upload_payload, and then deleting locally STILL deletes remote bm/rv
--     using preserved remote_payload (no stuck unlocated delete_pending).
-- (c) P0-4: Editing selection to ambiguous_selection while inflight OR during
--     replace_delete_pending invalidates upload_payload and never sends stale
--     coordinates to WeRead.
-- (d) P1-1: Rejection count is version-bound (v1 rejected 2x -> edit v2 ->
--     v2 rejected 1x stays pending; inflight v1 3rd rejection after local edit
--     to v2 or local delete never freezes v2 or leaves a deleted row in review).
do
    local unique = os.tmpname()
    os.remove(unique)
    local books_table = { book = { book_id = "book", title = "Audit Book" } }
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v1818-ann" } end
            if key == "sync" then return { upload_annotations = true } end
            if key == "books" then return books_table end
            return default
        end,
    }
    local db = LibraryDB:new(settings)
    local path = db:databasePath()
    local active_task
    local worker = {
        busy = function() return active_task ~= nil end,
        start = function(_self, opts) active_task = opts; return true, {} end,
    }
    local cloud_bm, cloud_rv = {}, {}
    local bm_seq, rv_seq = 0, 0
    local remove_bm_fail = false
    local create_bm_fail = false
    local submitted_bm, submitted_rv = {}, {}
    local ambig_ids = {}

    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_bookmark = function(_self, payload)
                submitted_bm[#submitted_bm + 1] = payload
                if create_bm_fail then return nil, "rejected" end
                bm_seq = bm_seq + 1
                local id = "bm-" .. bm_seq
                cloud_bm[id] = { text = payload.markText, range = payload.range }
                return id
            end,
            add_private_review = function(_self, payload)
                submitted_rv[#submitted_rv + 1] = payload
                rv_seq = rv_seq + 1
                local id = "rv-" .. rv_seq
                cloud_rv[id] = {
                    content = payload.content,
                    text = payload.markText,
                    range = payload.range,
                }
                return id
            end,
            remove_bookmark = function(_self, id)
                if remove_bm_fail then return false, "rejected" end
                assert(cloud_bm[id], "unexpected remove_bookmark for " .. tostring(id))
                cloud_bm[id] = nil
                return true
            end,
            remove_private_review = function(_self, id, ctx)
                assert(cloud_rv[id], "unexpected remove_private_review for " .. tostring(id))
                assert(ctx and ctx.chapterUid and ctx.range,
                    "remove_private_review missing remote_payload coordinates")
                cloud_rv[id] = nil
                return true
            end,
        },
        worker = worker,
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = {
            resolve = function(_doc, _book, ann)
                if ambig_ids[ann.id] then return nil, "ambiguous_selection" end
                return {
                    bookId = "book",
                    chapterUid = 1,
                    chapterIdx = 1,
                    range = ann.range or "33-40",
                    markText = ann.text,
                    bookVersion = 1,
                }
            end,
        },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return { file = "/book.epub" } end,
        get_book = function() return books_table.book end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
    }
    local function finish_task()
        local task = assert(active_task)
        active_task = nil
        local ok, val = pcall(task.task, { checkCancelled = function() end })
        task.on_done({ ok = ok, value = val })
    end
    local function expire_backoff()
        local raw = assert(db:open())
        raw:exec("UPDATE local_annotation_outbox SET last_attempt_at=0")
        raw:close()
    end
    local function count_map(tbl)
        local n = 0
        for _ in pairs(tbl) do n = n + 1 end
        return n
    end

    -- P0-2A: Reject replace_delete 3x -> delete locally -> service recovers ->
    -- deletes BOTH bm-1 AND rv-1 (zero cloud orphans).
    local anns = { { id = "p02a", page = "p1", text = "水&光", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain()); finish_task()
    remove_bm_fail = true
    anns[1].note = "v1"
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain()); finish_task()
    for _ = 1, 3 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    assert(db:localAnnotationStatus().rejected == 1)
    -- Review books must list the book & rejected annotation (P1-1 UI check).
    local review_plugin = { settings = settings, library_db = db }
    SyncStatus.invalidate(settings)
    local st = SyncStatus.get(review_plugin)
    local rbooks = SyncStatus.reviewBooks(review_plugin, st)
    assert(st.state == "review" and st.rejected_annotations == 1
        and #rbooks == 1 and rbooks[1].book_id == "book"
        and #rbooks[1].review_annotations == 1
        and rbooks[1].review_annotations[1].note == "v1",
        "rejected annotation missing from SyncStatus.reviewBooks")
    -- Delete locally, recover service, drain completely.
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    remove_bm_fail = false
    expire_backoff()
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 0,
        "deleting rejected replace_delete_pending left cloud orphan")
    assert(next(db:localAnnotationStatus()) == nil,
        "outbox row remained after cleaning both bm and rv")

    -- P0-2B: Reject replace_delete 3x -> edit to v2 -> service recovers ->
    -- deletes old bm, then replaces rv1 with rv2 ("v2").
    anns = { { id = "p02b", page = "p2", text = "水&光", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain()); finish_task()
    remove_bm_fail = true
    anns[1].note = "v1"
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain()); finish_task()
    for _ = 1, 3 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    assert(db:localAnnotationStatus().rejected == 1)
    anns[1].note = "v2"
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    remove_bm_fail = false
    expire_backoff()
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 1)
    local _, only_rv = next(cloud_rv)
    assert(only_rv.content == "v2" and db:localAnnotationStatus().synced == 1,
        "editing rejected replace_delete_pending did not sync v2")
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 0)

    -- P0-3: Edit synced highlight & thought to ambiguous_selection -> delete
    -- both locally -> both delete remotely via preserved remote_payload.
    anns = {
        { id = "p03-bm", page = "p3", text = "水&光", range = "33-40", drawer = "lighten" },
        { id = "p03-rv", page = "p4", text = "水&光", note = "n", range = "50-57", drawer = "lighten" },
    }
    assert(coord:capture("book", "/book.epub", anns, anns))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 1 and count_map(cloud_rv) == 1)
    ambig_ids["p03-bm"], ambig_ids["p03-rv"] = true, true
    anns[1].text, anns[2].text = "水", "水"
    assert(coord:capture("book", "/book.epub", anns, anns))
    assert(not coord:drain(), "ambiguous edits should not upload stale payloads")
    assert(db:offlineStatus(false).unlocated_annotations == 2)
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    assert(db:offlineStatus(false).unlocated_annotations == 0,
        "deleted annotations were still counted as unlocated")
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 0
        and next(db:localAnnotationStatus()) == nil,
        "deleted annotations after localization failure stayed stuck in outbox")
    ambig_ids["p03-bm"], ambig_ids["p03-rv"] = nil, nil

    -- P0-4A: Edit selection to ambiguous_selection while create is inflight ->
    -- stale coordinates must never be reused for the edited selection.
    anns = { { id = "p04a", page = "p5", text = "水&光", range = "33-40", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, anns))
    assert(coord:drain() and active_task)
    ambig_ids["p04a"] = true
    anns[1].text = "水"
    assert(coord:capture("book", "/book.epub", anns, anns))
    finish_task()
    assert(db:localAnnotationStatus().update_pending == 1
        and not coord:drain(),
        "inflight edit with ambiguous_selection reused stale upload_payload")
    local unloc4a = db:listUnlocatedAnnotations()
    assert(#unloc4a == 1 and unloc4a[1].reason == "ambiguous_selection",
        "inflight ambiguous_selection lost diagnostic reason")
    ambig_ids["p04a"] = nil
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end

    -- P0-4B: Edit selection to ambiguous_selection while replace_delete_pending ->
    -- delete old bm succeeds, row transitions to unlocated update_pending (no stale upload).
    anns = { { id = "p04b", page = "p6", text = "水&光", range = "33-40", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, anns))
    while coord:drain() do finish_task() end
    remove_bm_fail = true
    anns[1].note = "note1"
    assert(coord:capture("book", "/book.epub", anns, anns))
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().replace_delete_pending == 1)
    ambig_ids["p04b"] = true
    anns[1].text = "水"
    assert(coord:capture("book", "/book.epub", anns, anns))
    remove_bm_fail = false
    expire_backoff()
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().update_pending == 1
        and not coord:drain(),
        "replace_delete_pending edit with ambiguous_selection reused stale upload_payload")
    local unloc4b = db:listUnlocatedAnnotations()
    assert(#unloc4b == 1 and unloc4b[1].reason == "ambiguous_selection")
    ambig_ids["p04b"] = nil
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end

    -- P1-1: Version-bound rejection budget & inflight edit/delete during 3rd rejection.
    create_bm_fail = true
    anns = { { id = "p11-edit", page = "p7", text = "v1", drawer = "lighten" } }
    assert(coord:capture("book", "/book.epub", anns, anns))
    for _ = 1, 2 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    -- Edit v1 -> v2 after 2 rejections; 1 rejection of v2 must NOT freeze it.
    anns[1].text = "v2"
    assert(coord:capture("book", "/book.epub", anns, anns))
    expire_backoff()
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().local_only == 1
        and db:localAnnotationStatus().rejected == nil,
        "v1 rejection count carried over to v2")
    -- Start 3rd attempt of v2 (after 2nd rejection), edit to v3 while inflight ->
    -- v2's 3rd rejection must NOT freeze v3!
    expire_backoff()
    assert(coord:drain()); finish_task()
    expire_backoff()
    assert(coord:drain() and active_task)
    anns[1].text = "v3"
    assert(coord:capture("book", "/book.epub", anns, anns))
    finish_task()
    assert(db:localAnnotationStatus().local_only == 1
        and db:localAnnotationStatus().rejected == nil,
        "stale 3rd rejection of v2 froze newer local version v3")
    create_bm_fail = false
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().synced == 1
        and submitted_bm[#submitted_bm].markText == "v3",
        "v3 did not upload cleanly after stale v2 rejection")

    -- Inflight 3rd rejection after local delete removes the row cleanly.
    create_bm_fail = true
    anns[2] = { id = "p11-del", page = "p8", text = "drop-me", drawer = "lighten" }
    assert(coord:capture("book", "/book.epub", anns, { anns[2] }))
    for _ = 1, 2 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    expire_backoff()
    assert(coord:drain() and active_task)
    table.remove(anns, 2)
    assert(coord:capture("book", "/book.epub", anns, {}))
    finish_task()
    assert(db:localAnnotationStatus().rejected == nil
        and db:localAnnotationStatus().local_only == nil,
        "locally deleted annotation remained in rejected review after 3rd failure")
    create_bm_fail = false

    SyncStatus.invalidateAccount(settings)
    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end

-- 12. v1.8.18 audit: Native KOReader annotations (no id/uuid, using page/pos0/
-- pos1/pageno/datetime/drawer/note) + reflow immunity + same-ID guard +
-- remote_content_hash + replace_delete_pending inflight rejection races +
-- legacy v7 coordinate safety + review reason preservation & resolution actions.
do
    local unique = os.tmpname()
    os.remove(unique)
    local books_table = { book = { book_id = "book", title = "Native Audit Book" } }
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-native-v1819" } end
            if key == "sync" then return { upload_annotations = true } end
            if key == "books" then return books_table end
            return default
        end,
    }
    local db = LibraryDB:new(settings)
    local path = db:databasePath()
    local active_task
    local worker = {
        busy = function() return active_task ~= nil end,
        start = function(_self, opts) active_task = opts; return true, {} end,
    }
    local cloud_bm, cloud_rv = {}, {}
    local bm_seq, rv_seq = 0, 0
    local ops = {}
    local fail_review_create = false
    local fail_bm_remove = false
    local dedup_review_id = nil
    local ambig_pos0 = {}

    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_bookmark = function(_self, payload)
                bm_seq = bm_seq + 1
                local id = "bm-" .. bm_seq
                cloud_bm[id] = { text = payload.markText, range = payload.range }
                ops[#ops + 1] = "ADD_BM:" .. id .. ":" .. tostring(payload.range)
                return id
            end,
            add_private_review = function(_self, payload)
                if fail_review_create then
                    ops[#ops + 1] = "REJECT_RV:" .. tostring(payload.range)
                    return nil, "rejected"
                end
                local id = dedup_review_id
                if not id then
                    rv_seq = rv_seq + 1
                    id = "rv-" .. rv_seq
                end
                cloud_rv[id] = {
                    content = payload.content,
                    text = payload.markText,
                    range = payload.range,
                }
                ops[#ops + 1] = "ADD_RV:" .. id .. ":" .. tostring(payload.range)
                return id
            end,
            remove_bookmark = function(_self, id)
                if fail_bm_remove then
                    ops[#ops + 1] = "REJECT_DEL_BM:" .. tostring(id)
                    return false, "rejected"
                end
                assert(cloud_bm[id], "unexpected remove_bookmark for " .. tostring(id))
                cloud_bm[id] = nil
                ops[#ops + 1] = "DEL_BM:" .. tostring(id)
                return true
            end,
            remove_private_review = function(_self, id, ctx)
                assert(cloud_rv[id], "unexpected remove_private_review for " .. tostring(id))
                assert(ctx and ctx.range == cloud_rv[id].range,
                    "remove_private_review used wrong historical range: got "
                        .. tostring(ctx and ctx.range) .. " want " .. tostring(cloud_rv[id].range))
                cloud_rv[id] = nil
                ops[#ops + 1] = "DEL_RV:" .. tostring(id) .. ":" .. tostring(ctx.range)
                return true
            end,
        },
        worker = worker,
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = {
            resolve = function(_doc, _book, ann)
                if ambig_pos0[ann.pos0] then return nil, "ambiguous_selection" end
                local range = ann.pos1:match("(%d+)$") == "40" and "33-40" or "33-34"
                if ann.pos0:match("p%[(%d+)%]") then
                    local idx = ann.pos0:match("p%[(%d+)%]")
                    range = idx .. "0-" .. idx .. "5"
                end
                return {
                    bookId = "book",
                    chapterUid = 1,
                    chapterIdx = 1,
                    range = range,
                    markText = ann.text,
                    bookVersion = 1,
                }
            end,
        },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return { file = "/book.epub" } end,
        get_book = function() return books_table.book end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
    }
    local function finish_task()
        local task = assert(active_task)
        active_task = nil
        local ok, val = pcall(task.task, { checkCancelled = function() end })
        task.on_done({ ok = ok, value = val })
    end
    local function expire_backoff()
        local raw = assert(db:open())
        raw:exec("UPDATE local_annotation_outbox SET last_attempt_at=0")
        raw:close()
    end
    local function count_map(tbl)
        local n = 0
        for _ in pairs(tbl) do n = n + 1 end
        return n
    end
    local function clone_ann(a)
        local c = {}
        for k, v in pairs(a) do c[k] = v end
        return c
    end

    -- P0-1A: Native KOReader highlight (NO id/uuid) resized via
    -- AnnotationsModified({ new_item, old_item }) creates rv-2 BEFORE deleting rv-1.
    local native1 = {
        page = "/body/DocFragment[1]/body/p[1]/text().33",
        pageno = 13,
        pos0 = "/body/DocFragment[1]/body/p[1]/text().33",
        pos1 = "/body/DocFragment[1]/body/p[1]/text().40",
        text = "水&光",
        note = "native v1",
        datetime = "2026-12-30 10:00:01",
        drawer = "lighten",
    }
    local anns = { native1 }
    assert(coord:capture("book", "/book.epub", anns, { native1 }))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 1)

    ops = {}
    local old1 = clone_ann(native1)
    native1.pos1 = "/body/DocFragment[1]/body/p[1]/text().34"
    native1.text = "水"
    native1.datetime_updated = "2026-12-30 10:00:05"
    assert(coord:capture("book", "/book.epub", anns, { native1, old1 }))
    while coord:drain() do finish_task() end
    assert(#ops == 2 and ops[1]:match("^ADD_RV:rv%-2:") and ops[2]:match("^DEL_RV:rv%-1:"),
        "native resize deleted old cloud review before creating new one: "
            .. table.concat(ops, " -> "))
    assert(count_map(cloud_rv) == 1 and cloud_rv["rv-2"].text == "水")

    -- P0-1B: Native resize with localization failure must NOT delete rv-2.
    ops = {}
    local old2 = clone_ann(native1)
    native1.pos0 = "/body/DocFragment[1]/body/p[99]/text().0"
    native1.page = native1.pos0
    native1.pos1 = "/body/DocFragment[1]/body/p[99]/text().2"
    ambig_pos0[native1.pos0] = true
    assert(coord:capture("book", "/book.epub", anns, { native1, old2 }))
    assert(not coord:drain(), "ambiguous native resize still queued a write")
    assert(#ops == 0 and cloud_rv["rv-2"] ~= nil,
        "ambiguous native resize prematurely deleted existing cloud review")

    -- P0-1C: Native resize where new CREATE is rejected 3x must NOT delete rv-2.
    ambig_pos0[native1.pos0] = nil
    fail_review_create = true
    local old3 = clone_ann(native1)
    native1.pos0 = "/body/DocFragment[1]/body/p[1]/text().33"
    native1.page = native1.pos0
    native1.pos1 = "/body/DocFragment[1]/body/p[1]/text().40"
    native1.text = "水&光"
    assert(coord:capture("book", "/book.epub", anns, { native1, old3 }))
    for _ = 1, 3 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    assert(cloud_rv["rv-2"] ~= nil and db:localAnnotationStatus().rejected == 1,
        "rejected native resize deleted existing cloud review rv-2")
    fail_review_create = false
    -- Clean up native1 via review retry + delete.
    assert(db:retryAnnotationReview(db:listAnnotationReview()[1]))
    while coord:drain() do finish_task() end
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 0)

    -- P0-1D: Resize native thought WHILE first create is inflight and new
    -- selection fails localization -> rv-4 stays on WeRead (never deleted!).
    local inflight_native = {
        page = "/body/DocFragment[1]/body/p[2]/text().33",
        pageno = 13,
        pos0 = "/body/DocFragment[1]/body/p[2]/text().33",
        pos1 = "/body/DocFragment[1]/body/p[2]/text().40",
        text = "水&光",
        note = "first inflight",
        datetime = "2026-12-30 10:01:00",
        drawer = "lighten",
    }
    anns = { inflight_native }
    assert(coord:capture("book", "/book.epub", anns, { inflight_native }))
    assert(coord:drain() and active_task)
    local old_inflight = clone_ann(inflight_native)
    inflight_native.pos0 = "/body/DocFragment[1]/body/p[98]/text().0"
    inflight_native.page = inflight_native.pos0
    inflight_native.pos1 = "/body/DocFragment[1]/body/p[98]/text().2"
    inflight_native.text = "水"
    ambig_pos0[inflight_native.pos0] = true
    assert(coord:capture("book", "/book.epub", anns, { inflight_native, old_inflight }))
    finish_task()
    assert(db:localAnnotationStatus().update_pending == 1
        and db:localAnnotationStatus().delete_pending == nil
        and not coord:drain() and count_map(cloud_rv) == 1,
        "inflight native resize with ambiguous_selection deleted cloud review")
    ambig_pos0[inflight_native.pos0] = nil
    anns = {}
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 0)

    -- P0-2A: 20 synced native notes change ONLY pageno (13 -> 21) + local style
    -- on reflow -> MUST produce 0 write requests!
    anns = {}
    for i = 1, 20 do
        anns[i] = {
            page = "/body/DocFragment[1]/body/p[" .. i .. "]/text().0",
            pageno = 13,
            pos0 = "/body/DocFragment[1]/body/p[" .. i .. "]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[" .. i .. "]/text().5",
            text = "句" .. i,
            note = "笔记" .. i,
            datetime = string.format("2026-12-30 11:00:%02d", i),
            drawer = "lighten",
            color = "gray",
        }
    end
    assert(coord:capture("book", "/book.epub", anns, anns))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 20 and db:localAnnotationStatus().synced == 20)
    ops = {}
    for i = 1, 20 do
        anns[i].pageno = 21
        anns[i].color = "yellow"
        anns[i].drawer = "underscore"
        anns[i].datetime_updated = "2026-12-30 11:05:00"
    end
    assert(coord:capture("book", "/book.epub", anns, nil))
    assert(not coord:drain() and #ops == 0,
        "reflow pageno change triggered cloud writes: " .. tostring(#ops))

    -- P0-2B: Same remote ID deduplication guard — if WeRead returns the exact
    -- same reviewId during replacement, never issue remove_private_review on it.
    local target_id
    for id, v in pairs(cloud_rv) do
        if v.content == "笔记1" then target_id = id; break end
    end
    assert(target_id)
    dedup_review_id = target_id
    ops = {}
    anns[1].note = "笔记1-dedup"
    assert(coord:capture("book", "/book.epub", anns, { anns[1] }))
    assert(coord:drain()); finish_task()
    dedup_review_id = nil
    assert(#ops == 1 and ops[1]:match("^ADD_RV:" .. target_id:gsub("%-", "%%-"))
        and cloud_rv[target_id] ~= nil,
        "same-ID dedup replacement deleted the only cloud review")

    -- P0-3: Offline edit v1 -> v2, then delete/restore selection twice ->
    -- remote_content_hash proves cloud still has v1, so v2 MUST still upload!
    anns = { anns[2] }
    assert(coord:capture("book", "/book.epub", anns, {}))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 1)
    local p03_note = anns[1]
    p03_note.note = "note-v2"
    assert(coord:capture("book", "/book.epub", { p03_note }, { p03_note }))
    -- Repeat absent -> restored twice without syncing.
    for _ = 1, 2 do
        assert(coord:capture("book", "/book.epub", {}, {}))
        assert(coord:capture("book", "/book.epub", { p03_note }, { p03_note }))
    end
    assert(db:localAnnotationStatus().update_pending == 1
        and db:localAnnotationStatus().synced == nil,
        "repeated offline delete/restore reverted unuploaded v2 back to synced")
    while coord:drain() do finish_task() end
    local _, p03_cloud = next(cloud_rv)
    assert(p03_cloud and p03_cloud.content == "note-v2",
        "v2 was never sent to WeRead after repeated delete/restore")
    assert(coord:capture("book", "/book.epub", {}, {}))
    while coord:drain() do finish_task() end
    assert(count_map(cloud_rv) == 0)

    -- P1-1: Edit AND delete during inflight 3rd rejection of replace_delete_pending.
    -- Subcase A (edit during 3rd inflight rejection):
    local r1 = {
        page = "/body/DocFragment[1]/body/p[5]/text().0",
        pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[5]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[5]/text().5",
        text = "r1",
        datetime = "2026-12-30 12:00:01",
        drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { r1 }, { r1 }))
    assert(coord:drain()); finish_task()
    fail_bm_remove = true
    r1.note = "v1"
    assert(coord:capture("book", "/book.epub", { r1 }, { r1 }))
    assert(coord:drain()); finish_task() -- creates rv, enters replace_delete_pending
    for _ = 1, 2 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    expire_backoff()
    assert(coord:drain() and active_task) -- 3rd rejection inflight
    r1.note = "v2"
    assert(coord:capture("book", "/book.epub", { r1 }, { r1 }))
    finish_task()
    assert(db:localAnnotationStatus().replace_delete_pending == 1
        and db:localAnnotationStatus().rejected == nil,
        "edit during 3rd inflight replace_delete rejection froze row in rejected")
    fail_bm_remove = false
    while coord:drain() do finish_task() end
    local _, r1_cloud = next(cloud_rv)
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 1
        and r1_cloud.content == "v2",
        "v2 did not sync after edit during 3rd inflight replace_delete rejection")
    assert(coord:capture("book", "/book.epub", {}, {}))
    while coord:drain() do finish_task() end

    -- Subcase B (delete during 3rd inflight rejection):
    local r2 = {
        page = "/body/DocFragment[1]/body/p[6]/text().0",
        pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[6]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[6]/text().5",
        text = "r2",
        datetime = "2026-12-30 12:00:02",
        drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { r2 }, { r2 }))
    assert(coord:drain()); finish_task()
    fail_bm_remove = true
    r2.note = "v1"
    assert(coord:capture("book", "/book.epub", { r2 }, { r2 }))
    assert(coord:drain()); finish_task()
    for _ = 1, 2 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    expire_backoff()
    assert(coord:drain() and active_task) -- 3rd rejection inflight
    assert(coord:capture("book", "/book.epub", {}, {})) -- deleted locally while inflight!
    finish_task()
    assert(db:localAnnotationStatus().replace_delete_pending == 1
        and db:localAnnotationStatus().rejected == nil,
        "delete during 3rd inflight replace_delete rejection froze row in rejected")
    fail_bm_remove = false
    while coord:drain() do finish_task() end
    assert(count_map(cloud_bm) == 0 and count_map(cloud_rv) == 0
        and next(db:localAnnotationStatus()) == nil,
        "deleting during 3rd inflight replace_delete rejection left cloud orphans")

    SyncStatus.invalidateAccount(settings)
    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end

-- 13. v1.8.18 audit P1-2 & P2-1: Legacy v7 modified thoughts are NOT backfilled
-- with modified upload_payload as historical review/delete coordinates, and
-- re-localization never overwrites review diagnosis reasons; review actions
-- (confirm, retry, dismiss) close the loop safely.
do
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v7-coords" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local probe_db = LibraryDB:new(settings)
    local db_path = probe_db:databasePath()
    local raw = assert(helper.connect(db_path))
    raw:exec([[
        CREATE TABLE local_annotation_snapshots (
            book_id       TEXT NOT NULL,
            document_path TEXT NOT NULL,
            payload       TEXT NOT NULL,
            updated_at    INTEGER NOT NULL,
            sync_state    TEXT NOT NULL DEFAULT 'local_pending',
            PRIMARY KEY (book_id, document_path)
        ) WITHOUT ROWID;
        CREATE TABLE local_annotation_outbox (
            local_id         TEXT PRIMARY KEY,
            book_id          TEXT NOT NULL,
            document_path    TEXT NOT NULL,
            kind             TEXT NOT NULL,
            payload          TEXT NOT NULL,
            upload_payload   TEXT NOT NULL DEFAULT '',
            present          INTEGER NOT NULL DEFAULT 1,
            sync_state       TEXT NOT NULL,
            remote_id        TEXT NOT NULL DEFAULT '',
            remote_kind      TEXT NOT NULL DEFAULT '',
            replacement_id   TEXT NOT NULL DEFAULT '',
            replacement_kind TEXT NOT NULL DEFAULT '',
            replacement_hash TEXT NOT NULL DEFAULT '',
            reject_count     INTEGER NOT NULL DEFAULT 0,
            created_at       INTEGER NOT NULL,
            updated_at       INTEGER NOT NULL,
            last_attempt_at  INTEGER NOT NULL DEFAULT 0,
            last_error       TEXT NOT NULL DEFAULT '',
            claim_token      TEXT NOT NULL DEFAULT '',
            claimed_at       INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO local_annotation_outbox
            (local_id, book_id, document_path, kind, payload, upload_payload,
             present, sync_state, remote_id, remote_kind, replacement_id,
             replacement_kind, replacement_hash, created_at, updated_at, last_error)
        VALUES
            ('ko:v7-synced', 'book', '/b.epub', 'thought',
             '{["drawer"]="lighten",["id"]="v7-synced",["kind"]="thought",["note"]="n1",["page"]="p1",["text"]="t1"}',
             '{["bookId"]="book",["chapterUid"]=1,["markText"]="t1",["range"]="10-14"}',
             1, 'synced', 'rv-sync', 'thought', '', '', '', 1, 1, ''),
            ('ko:v7-edited', 'book', '/b.epub', 'thought',
             '{["drawer"]="lighten",["id"]="v7-edited",["kind"]="thought",["note"]="n2",["page"]="p2",["text"]="t2"}',
             '{["bookId"]="book",["chapterUid"]=1,["markText"]="t2",["range"]="80-83"}',
             1, 'update_pending', 'rv-old', 'thought', '', '', '', 1, 2, ''),
            ('ko:v7-unverified', 'book', '/b.epub', 'thought',
             '{["drawer"]="lighten",["id"]="v7-unverified",["kind"]="thought",["note"]="n3",["page"]="p3",["text"]="t3"}',
             '{["bookId"]="book",["chapterUid"]=1,["markText"]="t3",["range"]="20-25"}',
             1, 'unknown', 'rv-unk', '', '', '', '', 1, 3, 'legacy_replacement_unverified');
        PRAGMA user_version = 7;
    ]])
    raw:close()

    local db = LibraryDB:new(settings)
    local counts = db:localAnnotationStatus()
    assert(counts.synced == 1 and counts.unknown == 2
        and counts.update_pending == nil,
        "legacy v7 modified thought was not quarantined to prevent wrong delete coords")
    assert(db:nextLocalAnnotationWork() == nil,
        "legacy v7 modified thought remained runnable with fabricated remote_payload")

    -- P2-1A: Re-capturing snapshot with valid upload_payload must preserve
    -- legacy_replacement_unverified and legacy_remote_payload_unverified.
    assert(db:putLocalAnnotationSnapshot("book", "/b.epub", {
        {
            id = "v7-synced", page = "p1", text = "t1", note = "n1", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "10-14", markText = "t1" },
        },
        {
            id = "v7-edited", page = "p2", text = "t2", note = "n2", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "80-83", markText = "t2" },
        },
        {
            id = "v7-unverified", page = "p3", text = "t3", note = "n3", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "20-25", markText = "t3" },
        },
    }, {}))
    local reviews = db:listAnnotationReview()
    local reasons = {}
    for _, item in ipairs(reviews) do reasons[item.local_id] = item.reason end
    assert(reasons["ko:v7-unverified"] == "legacy_replacement_unverified",
        "re-localization overwrote legacy_replacement_unverified: "
            .. tostring(reasons["ko:v7-unverified"]))
    assert(reasons["ko:v7-edited"] == "legacy_remote_payload_unverified",
        "re-localization overwrote legacy_remote_payload_unverified: "
            .. tostring(reasons["ko:v7-edited"]))

    -- P2-1B: Retry on thought missing remote_payload refuses safely; confirm &
    -- dismiss close out review records cleanly.
    local edited_rec, unverified_rec
    for _, item in ipairs(reviews) do
        if item.local_id == "ko:v7-edited" then edited_rec = item end
        if item.local_id == "ko:v7-unverified" then unverified_rec = item end
    end
    local retry_ok, retry_err = db:retryAnnotationReview(edited_rec)
    assert(not retry_ok and retry_err == "missing_remote_payload",
        "retryAnnotationReview allowed thought missing remote_payload")
    assert(db:confirmAnnotationReview(unverified_rec))
    assert(db:dismissAnnotationReview(edited_rec))
    assert(#db:listAnnotationReview() == 0
        and db:localAnnotationStatus().synced == 2
        and db:localAnnotationStatus().ignored == 1)
    -- Re-capturing full snapshot after dismiss must keep ignored quiet.
    assert(db:putLocalAnnotationSnapshot("book", "/b.epub", {
        {
            id = "v7-synced", page = "p1", text = "t1", note = "n1", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "10-14", markText = "t1" },
        },
        {
            id = "v7-edited", page = "p2", text = "t2", note = "n2", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "80-83", markText = "t2" },
        },
        {
            id = "v7-unverified", page = "p3", text = "t3", note = "n3", drawer = "lighten",
            _weread_upload = { bookId = "book", chapterUid = 1, range = "20-25", markText = "t3" },
        },
    }, {}))
    assert(db:localAnnotationStatus().ignored == 1
        and db:nextLocalAnnotationWork() == nil,
        "dismissed legacy annotation re-queued on full snapshot reopen")

    os.remove(db_path)
    os.remove(db_path .. "-wal")
    os.remove(db_path .. "-shm")
end

-- 14. v1.8.19 audit P0-1, P0-2 (A/B/C), P0-4, P1-2: Full post-review lifecycle
-- (confirm/ignore/retry -> close/reopen/full snapshot -> reconnect -> edit/delete)
-- and offline edit-and-revert deduplication.
do
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v20-lifecycle" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local db = LibraryDB:new(settings)
    local path = db:databasePath()

    local cloud_bm, cloud_rv = {}, {}
    local seq, empty_deletes = 0, 0
    local create_rv_calls, remove_rv_calls, remove_bm_calls = 0, 0, 0
    local lose_rv_reply, reject_rv_create = false, false
    local active_task
    local function count_map(map)
        local n = 0
        for _ in pairs(map) do n = n + 1 end
        return n
    end
    local function clear_map(map)
        for k in pairs(map) do map[k] = nil end
    end
    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_bookmark = function(_self, payload)
                seq = seq + 1
                local id = "bm" .. seq
                cloud_bm[id] = { range = payload.range, markText = payload.markText }
                return id
            end,
            remove_bookmark = function(_self, id)
                remove_bm_calls = remove_bm_calls + 1
                if tostring(id or "") == "" then empty_deletes = empty_deletes + 1; return false, "rejected" end
                cloud_bm[id] = nil
                return true
            end,
            add_private_review = function(_self, payload)
                create_rv_calls = create_rv_calls + 1
                if reject_rv_create then return nil, "rejected" end
                seq = seq + 1
                local id = "rv" .. seq
                cloud_rv[id] = { content = payload.content, range = payload.range }
                if lose_rv_reply then return nil, "unknown" end
                return id
            end,
            remove_private_review = function(_self, id)
                remove_rv_calls = remove_rv_calls + 1
                if tostring(id or "") == "" then empty_deletes = empty_deletes + 1; return false, "rejected" end
                cloud_rv[id] = nil
                return true
            end,
        },
        worker = {
            busy = function() return active_task ~= nil end,
            start = function(_self, opts) active_task = opts; return true, {} end,
        },
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = {
            resolve = function(_doc, _book, item)
                if item.text == "水" then return nil, "ambiguous_selection" end
                return {
                    bookId = "book", chapterUid = 1,
                    range = item.text == "水&光" and "33-40" or "10-14",
                    markText = item.text or "",
                }
            end,
        },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return { file = "/book.epub" } end,
        get_book = function() return { book_id = "book", title = "Lifecycle Book" } end,
        get_store = function() return {} end,
        get_annotations = function() return {} end,
        get_session = function() return 1 end,
        now = function() return os.time() end,
    }
    local function finish_task()
        assert(active_task)
        local t = active_task
        active_task = nil
        local ok, val = pcall(t.task, { checkCancelled = function() end })
        t.on_done({ ok = ok, value = val })
    end
    local function expire_backoff()
        local raw = assert(helper.connect(path))
        raw:exec("UPDATE local_annotation_outbox SET last_attempt_at=0")
        raw:close()
    end

    -- P0-1A: highlight bm1 -> thought rv1 (reply lost -> unknown) -> Ignore ->
    -- close/reopen/full snapshot/reconnect MUST produce 0 writes & 0 duplicates.
    local a1 = {
        page = "/body/DocFragment[1]/body/p[1]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[1]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[1]/text().8",
        text = "水&光", datetime = "2026-12-30 14:00:01", drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { a1 }, { a1 }))
    assert(coord:drain()); finish_task()
    assert(count_map(cloud_bm) == 1 and count_map(cloud_rv) == 0)

    a1.note = "note-v1"
    lose_rv_reply = true
    assert(coord:capture("book", "/book.epub", { a1 }, { a1 }))
    assert(coord:drain()); finish_task()
    lose_rv_reply = false
    assert(db:localAnnotationStatus().unknown == 1 and count_map(cloud_rv) == 1)

    local rev1 = assert(db:listAnnotationReview()[1])
    assert(db:dismissAnnotationReview(rev1))
    assert(#db:listAnnotationReview() == 0 and db:localAnnotationStatus().ignored == 1)

    -- Simulate book close + reopen + full snapshot + reconnect + manual drain.
    local rv_before = create_rv_calls
    assert(coord:capture("book", "/book.epub", { a1 }, {}))
    assert(coord:capture("book", "/book.epub", { a1 }, {}))
    assert(not coord:drain() and create_rv_calls == rv_before
        and count_map(cloud_rv) == 1 and db:localAnnotationStatus().ignored == 1,
        "ignored thought re-queued or created duplicate on book reopen")
    -- Also check rejected create -> Ignore -> reopen produces 0 writes, then
    -- a real subsequent edit DOES re-queue and sync.
    assert(coord:capture("book", "/book.epub", {}, {})) -- moves to delete_unknown
    local del_ign = assert(db:listAnnotationReview()[1])
    assert(db:dismissAnnotationReview(del_ign))
    clear_map(cloud_bm)
    clear_map(cloud_rv)

    local a_rej = {
        page = "/body/DocFragment[1]/body/p[2]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[2]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[2]/text().8",
        text = "水&光", note = "rej-v1", datetime = "2026-12-30 14:00:02", drawer = "lighten",
    }
    reject_rv_create = true
    assert(coord:capture("book", "/book.epub", { a_rej }, { a_rej }))
    for _ = 1, 3 do
        expire_backoff()
        assert(coord:drain()); finish_task()
    end
    reject_rv_create = false
    assert(db:localAnnotationStatus().rejected == 1)
    assert(db:dismissAnnotationReview(assert(db:listAnnotationReview()[1])))
    rv_before = create_rv_calls
    assert(coord:capture("book", "/book.epub", { a_rej }, {}))
    assert(not coord:drain() and create_rv_calls == rv_before
        and db:localAnnotationStatus().ignored == 1,
        "ignored rejected annotation re-uploaded on reopen without edit")
    a_rej.note = "rej-v2"
    assert(coord:capture("book", "/book.epub", { a_rej }, { a_rej }))
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().synced == 1 and count_map(cloud_rv) == 1,
        "real edit after ignoring rejected create did not upload")
    assert(coord:capture("book", "/book.epub", {}, {}))
    while coord:drain() do finish_task() end
    clear_map(cloud_bm)
    clear_map(cloud_rv)

    -- P0-1B: highlight bm1 -> thought rv1 (reply lost -> unknown) -> Confirm ->
    -- becomes confirmed_unlinked -> reopen/snapshot/reconnect = 0 writes & 0 dups.
    local a2 = {
        page = "/body/DocFragment[1]/body/p[3]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[3]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[3]/text().8",
        text = "水&光", datetime = "2026-12-30 14:00:03", drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { a2 }, { a2 }))
    assert(coord:drain()); finish_task()
    a2.note = "confirm-v1"
    lose_rv_reply = true
    assert(coord:capture("book", "/book.epub", { a2 }, { a2 }))
    assert(coord:drain()); finish_task()
    lose_rv_reply = false
    assert(db:confirmAnnotationReview(assert(db:listAnnotationReview()[1])))
    assert(db:localAnnotationStatus().confirmed_unlinked == 1
        and #db:listAnnotationReview() == 0)
    rv_before = create_rv_calls
    assert(coord:capture("book", "/book.epub", { a2 }, {}))
    assert(not coord:drain() and create_rv_calls == rv_before
        and count_map(cloud_rv) == 1,
        "confirmed highlight->thought with unknown rv ID duplicated on reopen")
    assert(coord:capture("book", "/book.epub", {}, {}))
    assert(db:localAnnotationStatus().delete_unknown == 1)
    assert(db:dismissAnnotationReview(assert(db:listAnnotationReview()[1])))
    clear_map(cloud_bm)
    clear_map(cloud_rv)

    -- P0-2A & P0-2B & P0-2C: Brand-new create reply lost (remote_id = '')
    local a3 = {
        page = "/body/DocFragment[1]/body/p[4]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[4]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[4]/text().8",
        text = "水&光", note = "p02-v1", datetime = "2026-12-30 14:00:04", drawer = "lighten",
    }
    lose_rv_reply = true
    assert(coord:capture("book", "/book.epub", { a3 }, { a3 }))
    assert(coord:drain()); finish_task()
    lose_rv_reply = false
    assert(db:localAnnotationStatus().unknown == 1 and count_map(cloud_rv) == 1)
    -- Confirm without remote_id -> confirmed_unlinked
    assert(db:confirmAnnotationReview(assert(db:listAnnotationReview()[1])))
    assert(db:localAnnotationStatus().confirmed_unlinked == 1)
    -- Reopen -> 0 writes
    rv_before = create_rv_calls
    assert(coord:capture("book", "/book.epub", { a3 }, {}))
    assert(not coord:drain() and create_rv_calls == rv_before)
    -- Scenario A: Edit v1 -> v2 -> enters unknown (unlinked_remote_modified),
    -- 0 empty-ID deletes, never stuck in unrunnable replace_delete_pending.
    a3.note = "p02-v2"
    assert(coord:capture("book", "/book.epub", { a3 }, { a3 }))
    assert(not coord:drain() and empty_deletes == 0
        and db:localAnnotationStatus().unknown == 1
        and db:localAnnotationStatus().replace_delete_pending == nil)
    local mod_rev = assert(db:listAnnotationReview()[1])
    assert(mod_rev.reason == "unlinked_remote_modified",
        "expected unlinked_remote_modified, got " .. tostring(mod_rev.reason))
    -- User confirms again -> confirmed_unlinked -> Scenario B: local delete ->
    -- transitions to delete_unknown (row preserved, NEVER silently dropped!).
    assert(db:confirmAnnotationReview(mod_rev))
    assert(db:localAnnotationStatus().confirmed_unlinked == 1)
    assert(coord:capture("book", "/book.epub", {}, {}))
    assert(db:localAnnotationStatus().delete_unknown == 1
        and #db:listAnnotationReview() == 1 and empty_deletes == 0,
        "deleting confirmed_unlinked annotation silently dropped local tracking row")
    -- Scenario C: Clicking Retry on empty-ID delete_unknown MUST refuse with
    -- missing_remote_id and keep the row in delete_unknown!
    local del_rev = assert(db:listAnnotationReview()[1])
    local r_ok, r_err = db:retryAnnotationReview(del_rev)
    assert(not r_ok and r_err == "missing_remote_id"
        and db:localAnnotationStatus().delete_unknown == 1
        and #db:listAnnotationReview() == 1,
        "retryAnnotationReview deleted empty-ID delete_unknown row instead of refusing")
    assert(db:confirmAnnotationReview(del_rev))
    assert(next(db:localAnnotationStatus()) == nil)
    clear_map(cloud_rv)

    -- P0-4: Stale review dialog rejected when local content changes while state
    -- remains 'unknown'.
    local a4 = {
        page = "/body/DocFragment[1]/body/p[5]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[5]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[5]/text().8",
        text = "水&光", note = "v1", datetime = "2026-12-30 14:00:05", drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { a4 }, { a4 }))
    assert(coord:drain()); finish_task()
    a4.note = "v2"
    lose_rv_reply = true
    assert(coord:capture("book", "/book.epub", { a4 }, { a4 }))
    assert(coord:drain()); finish_task()
    lose_rv_reply = false
    local stale_rec = assert(db:listAnnotationReview()[1])
    assert(stale_rec.sync_state == "unknown" and stale_rec.note == "v2")
    -- Local annotation updated to v3 while review dialog still displays v2.
    a4.note = "v3"
    assert(coord:capture("book", "/book.epub", { a4 }, { a4 }))
    local c_ok, c_err = db:confirmAnnotationReview(stale_rec)
    local rt_ok, rt_err = db:retryAnnotationReview(stale_rec)
    local d_ok, d_err = db:dismissAnnotationReview(stale_rec)
    assert(not c_ok and c_err == "state_changed"
        and not rt_ok and rt_err == "state_changed"
        and not d_ok and d_err == "state_changed"
        and db:localAnnotationStatus().unknown == 1,
        "stale review record showing v2 confirmed/acted on newer local v3")
    local fresh_rec = assert(db:listAnnotationReview()[1])
    assert(fresh_rec.note == "v3" and db:dismissAnnotationReview(fresh_rec))
    assert(coord:capture("book", "/book.epub", {}, {}))
    assert(db:dismissAnnotationReview(assert(db:listAnnotationReview()[1])))
    clear_map(cloud_rv)

    -- P1-2: Offline edit-and-revert deduplication (note v1->v2->v1 AND native
    -- selection resize 水&光 -> 水 -> 水&光) must yield 0 creates & 0 deletes.
    local a5 = {
        page = "/body/DocFragment[1]/body/p[6]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[6]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[6]/text().8",
        text = "水&光", note = "orig-v1", datetime = "2026-12-30 14:00:06", drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { a5 }, { a5 }))
    assert(coord:drain()); finish_task()
    assert(db:localAnnotationStatus().synced == 1)

    local creates_before, deletes_before = create_rv_calls, remove_rv_calls
    a5.note = "temp-v2"
    assert(coord:capture("book", "/book.epub", { a5 }, { a5 }))
    assert(db:localAnnotationStatus().update_pending == 1)
    a5.note = "orig-v1"
    assert(coord:capture("book", "/book.epub", { a5 }, { a5 }))
    assert(db:localAnnotationStatus().synced == 1
        and db:pendingOfflineBook(false, true) == nil
        and not coord:drain()
        and create_rv_calls == creates_before
        and remove_rv_calls == deletes_before,
        "offline note edit v1->v2->v1 still produced write requests")

    -- Resize 水&光 -> 水 (ambiguous!) -> 水&光 (restored): 0 creates & 0 deletes.
    local a5_short = {
        page = "/body/DocFragment[1]/body/p[6]/text().0", pageno = 1,
        pos0 = "/body/DocFragment[1]/body/p[6]/text().0",
        pos1 = "/body/DocFragment[1]/body/p[6]/text().2",
        text = "水", note = "orig-v1", datetime = "2026-12-30 14:00:06", drawer = "lighten",
    }
    assert(coord:capture("book", "/book.epub", { a5_short }, { a5_short },
        { { new_item = a5_short, old_item = a5 } }))
    assert(db:localAnnotationStatus().update_pending == 1)
    assert(coord:capture("book", "/book.epub", { a5 }, { a5 },
        { { new_item = a5, old_item = a5_short } }))
    assert(db:localAnnotationStatus().synced == 1
        and db:pendingOfflineBook(false, true) == nil
        and not coord:drain()
        and create_rv_calls == creates_before
        and remove_rv_calls == deletes_before,
        "offline selection resize and restore still produced write requests")

    -- Belt-and-suspenders: claimLocalAnnotationWork cancels redundant update_pending.
    local raw = assert(helper.connect(path))
    raw:exec("UPDATE local_annotation_outbox SET sync_state='update_pending', last_attempt_at=0")
    raw:close()
    assert(db:claimLocalAnnotationWork("test") == nil
        and db:localAnnotationStatus().synced == 1,
        "claimLocalAnnotationWork did not cancel redundant no-op update_pending")
    assert(empty_deletes == 0 and remove_bm_calls >= 0)

    SyncStatus.invalidateAccount(settings)
    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end

-- 15. v1.8.19 audit P0-3, P1-1 (A & B), P2-2: Real cross-version v1.8.18 (v8)
-- and v1.8.19 (v9) -> v10 upgrades (pre-split native resize merge, poisoned
-- remote_payload quarantine, legacy replacement_hash conversion) + 200-record
-- cursor pagination & summary.
do
    local Crypto = require("weread.lib.crypto")
    local unique = os.tmpname()
    os.remove(unique)
    local settings = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v8-upgrade" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local probe_db = LibraryDB:new(settings)
    local db_path = probe_db:databasePath()

    local function seed_v8_schema(raw)
        raw:exec([[
            CREATE TABLE local_annotation_snapshots (
                book_id       TEXT NOT NULL,
                document_path TEXT NOT NULL,
                payload       TEXT NOT NULL,
                updated_at    INTEGER NOT NULL,
                sync_state    TEXT NOT NULL DEFAULT 'local_pending',
                PRIMARY KEY (book_id, document_path)
            ) WITHOUT ROWID;
            CREATE TABLE local_annotation_outbox (
                local_id            TEXT PRIMARY KEY,
                book_id             TEXT NOT NULL,
                document_path       TEXT NOT NULL,
                kind                TEXT NOT NULL,
                payload             TEXT NOT NULL,
                upload_payload      TEXT NOT NULL DEFAULT '',
                remote_payload      TEXT NOT NULL DEFAULT '',
                present             INTEGER NOT NULL DEFAULT 1,
                sync_state          TEXT NOT NULL,
                remote_id           TEXT NOT NULL DEFAULT '',
                remote_kind         TEXT NOT NULL DEFAULT '',
                replacement_id      TEXT NOT NULL DEFAULT '',
                replacement_kind    TEXT NOT NULL DEFAULT '',
                replacement_hash    TEXT NOT NULL DEFAULT '',
                replacement_payload TEXT NOT NULL DEFAULT '',
                reject_count        INTEGER NOT NULL DEFAULT 0,
                reject_hash         TEXT NOT NULL DEFAULT '',
                created_at          INTEGER NOT NULL,
                updated_at          INTEGER NOT NULL,
                last_attempt_at     INTEGER NOT NULL DEFAULT 0,
                last_error          TEXT NOT NULL DEFAULT '',
                claim_token         TEXT NOT NULL DEFAULT '',
                claimed_at          INTEGER NOT NULL DEFAULT 0
            );
        ]])
    end

    -- Compute exact v1.8.18 legacy hash (includes pageno, color, datetime, local_id).
    local function v18_canonical(v)
        if type(v) ~= "table" then return type(v) .. ":" .. tostring(v) end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local parts = {}
        for _, k in ipairs(keys) do
            parts[#parts + 1] = v18_canonical(k) .. "=" .. v18_canonical(v[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    local function v18_hash(kind, tbl)
        local sem = {}
        for k, v in pairs(tbl) do
            if k ~= "upload" and k ~= "upload_error" then sem[k] = v end
        end
        return Crypto.sha256_hex(kind .. "\31" .. v18_canonical(sem)):sub(1, 32)
    end

    local json = require("json")
    local raw = assert(helper.connect(db_path))
    seed_v8_schema(raw)
    local ins = raw:prepare([[
        INSERT INTO local_annotation_outbox
            (local_id, book_id, document_path, kind, payload, upload_payload,
             remote_payload, present, sync_state, remote_id, remote_kind,
             replacement_id, replacement_kind, replacement_hash,
             replacement_payload, created_at, updated_at, last_error)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    ]])
    -- P0-3 Scenario 1: v1.8.18 split resize where new selection failed localization.
    ins:reset():bind(
        "ko:split1-old", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[1]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[1]/text().8", text = "水&光",
            note = "s1", datetime = "2026-12-30 09:00:01", drawer = "lighten", kind = "thought" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        0, "delete_pending", "rv-s1", "thought", "", "", "", "", 1, 1, ""
    ):step()
    ins:reset():bind(
        "ko:split1-new", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[1]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[1]/text().2", text = "水",
            note = "s1", datetime = "2026-12-30 09:00:01", drawer = "lighten", kind = "thought" }),
        "", "", 1, "local_only", "", "", "", "", "", "", 1, 2, "ambiguous_selection"
    ):step()
    -- P0-3 Scenario 2: v1.8.18 split resize where new creation will be rejected 3x.
    ins:reset():bind(
        "ko:split2-old", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[2]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[2]/text().8", text = "水&光",
            note = "s2-rej", datetime = "2026-12-30 09:00:02", drawer = "lighten", kind = "thought" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        0, "delete_pending", "rv-s2", "thought", "", "", "", "", 1, 3, ""
    ):step()
    ins:reset():bind(
        "ko:split2-new", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[2]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[2]/text().2", text = "水",
            note = "s2-rej", datetime = "2026-12-30 09:00:02", drawer = "lighten", kind = "thought" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-34", markText = "水" }),
        "", 1, "local_only", "", "", "", "", "", "", 1, 4, ""
    ):step()
    -- P0-3 Scenario 3: v1.8.18 split resize where new creation succeeds (ADD -> DEL).
    ins:reset():bind(
        "ko:split3-old", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[3]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[3]/text().8", text = "水&光",
            note = "s3-ok", datetime = "2026-12-30 09:00:03", drawer = "lighten", kind = "thought" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-40", markText = "水&光" }),
        0, "delete_pending", "rv-s3", "thought", "", "", "", "", 1, 5, ""
    ):step()
    ins:reset():bind(
        "ko:split3-new", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[3]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[3]/text().2", text = "水",
            note = "s3-ok", datetime = "2026-12-30 09:00:03", drawer = "lighten", kind = "thought" }),
        json.encode({ bookId = "book", chapterUid = 1, range = "33-34", markText = "水" }),
        "", 1, "local_only", "", "", "", "", "", "", 1, 6, ""
    ):step()
    -- P0-3 Scenario 4: Ambiguous 2-old + 1-new same datetime -> quarantine old rows.
    for i = 1, 2 do
        ins:reset():bind(
            "ko:split4-old-" .. i, "book", "/b.epub", "thought",
            json.encode({ pos0 = "/body/DocFragment[1]/body/p[4]/text()." .. i,
                pos1 = "/body/DocFragment[1]/body/p[4]/text().9", text = "abc",
                note = "amb" .. i, datetime = "2026-12-30 09:00:04", drawer = "lighten", kind = "thought" }),
            json.encode({ bookId = "book", chapterUid = 1, range = "1-9", markText = "abc" }),
            json.encode({ bookId = "book", chapterUid = 1, range = "1-9", markText = "abc" }),
            0, "delete_pending", "rv-s4-" .. i, "thought", "", "", "", "", 1, 6 + i, ""
        ):step()
    end
    ins:reset():bind(
        "ko:split4-new", "book", "/b.epub", "thought",
        json.encode({ pos0 = "/body/DocFragment[1]/body/p[4]/text().0",
            pos1 = "/body/DocFragment[1]/body/p[4]/text().3", text = "a",
            note = "amb", datetime = "2026-12-30 09:00:04", drawer = "lighten", kind = "thought" }),
        "", "", 1, "local_only", "", "", "", "", "", "", 1, 9, "ambiguous_selection"
    ):step()
    -- P1-1A: v1.8.17 -> v1.8.18 poisoned remote_payload (update_pending & re-edited replace).
    local poisoned_80 = json.encode({ bookId = "book", chapterUid = 1, range = "80-83", markText = "new" })
    ins:reset():bind(
        "ko:p11a-upd", "book", "/b.epub", "thought",
        json.encode({ id = "p11a-upd", text = "new", note = "n2", drawer = "lighten", kind = "thought" }),
        poisoned_80, poisoned_80, 1, "update_pending", "rv-p11a-1", "thought",
        "", "", "", "", 1, 10, ""
    ):step()
    local poisoned_90 = json.encode({ bookId = "book", chapterUid = 1, range = "90-95", markText = "newer" })
    ins:reset():bind(
        "ko:p11a-rep", "book", "/b.epub", "thought",
        json.encode({ id = "p11a-rep", text = "newer", note = "n3", drawer = "lighten", kind = "thought" }),
        poisoned_90, poisoned_90, 1, "replace_delete_pending", "rv-p11a-2", "thought",
        "rv-p11a-2-rep", "thought", "stale-v18-hash-from-80-83", poisoned_90, 1, 11, ""
    ):step()
    -- P1-1B: v1.8.18 unedited replace_delete_pending with legacy v18 replacement_hash.
    local rep_unedited_tbl = {
        id = "p11b-unedited", page = "p1", pageno = 13, color = "yellow",
        text = "old", note = "v2-same", datetime = "2026-12-30 08:00:00",
        drawer = "lighten", kind = "thought", local_id = "ko:p11b-unedited",
    }
    local rep_unedited_payload = json.encode({ bookId = "book", chapterUid = 1, range = "40-44", markText = "old" })
    ins:reset():bind(
        "ko:p11b-unedited", "book", "/b.epub", "thought",
        json.encode(rep_unedited_tbl), rep_unedited_payload, rep_unedited_payload,
        1, "replace_delete_pending", "rv-p11b-old", "thought",
        "rv-p11b-new", "thought", v18_hash("thought", rep_unedited_tbl),
        rep_unedited_payload, 1, 12, ""
    ):step()
    ins:close()
    raw:exec("PRAGMA user_version = 8")
    raw:close()

    local db = LibraryDB:new(settings)
    local req_log, active_task = {}, nil
    local coord = OfflineAnnotations:new{
        library_db = db,
        settings = settings,
        client = {
            add_private_review = function(_self, payload)
                if payload.content == "s2-rej" then
                    req_log[#req_log + 1] = "REJECT:" .. payload.content
                    return nil, "rejected"
                end
                req_log[#req_log + 1] = "ADD:" .. payload.content .. ":" .. payload.range
                return "rv-created-" .. #req_log
            end,
            remove_private_review = function(_self, id, payload)
                req_log[#req_log + 1] = "DEL:" .. tostring(id) .. ":" .. tostring(payload and payload.range or "")
                return true
            end,
        },
        worker = {
            busy = function() return active_task ~= nil end,
            start = function(_self, opts) active_task = opts; return true, {} end,
        },
        scheduler = { scheduleIn = function() end, unschedule = function() end },
        resolver = { resolve = function() return nil, "unused" end },
        is_online = function() return true end,
        request_sync = function() end,
        get_document = function() return nil end,
        get_book = function() return nil end,
        get_store = function() return {} end,
        now = function() return os.time() end,
    }
    local function finish_task()
        assert(active_task)
        local t = active_task
        active_task = nil
        local ok, val = pcall(t.task, { checkCancelled = function() end })
        t.on_done({ ok = ok, value = val })
    end
    for _ = 1, 10 do
        local h = assert(helper.connect(db_path))
        h:exec("UPDATE local_annotation_outbox SET last_attempt_at=0")
        h:close()
        if not coord:drain() then break end
        finish_task()
    end

    local joined = table.concat(req_log, " ")
    -- P0-3 assertions:
    assert(not joined:find("DEL:rv-s1", 1, true),
        "P0-3 Scenario 1 deleted cloud original rv-s1 despite localization failure: " .. joined)
    assert(not joined:find("DEL:rv-s2", 1, true),
        "P0-3 Scenario 2 deleted cloud original rv-s2 despite 3x create rejection: " .. joined)
    local add_s3 = assert(joined:find("ADD:s3-ok:33-34", 1, true),
        "P0-3 Scenario 3 did not create resized note: " .. joined)
    local del_s3 = assert(joined:find("DEL:rv-s3:33-40", 1, true),
        "P0-3 Scenario 3 did not delete old rv-s3 with original range 33-40: " .. joined)
    assert(add_s3 < del_s3,
        "P0-3 Scenario 3 deleted old rv-s3 BEFORE creating resized version: " .. joined)
    assert(not joined:find("DEL:rv-s4", 1, true),
        "P0-3 Scenario 4 deleted ambiguous split originals: " .. joined)
    -- P1-1A assertions:
    assert(not joined:find("DEL:rv-p11a", 1, true),
        "P1-1A sent poisoned v1.8.18 delete coordinates: " .. joined)
    -- P1-1B assertions:
    assert(joined:find("DEL:rv-p11b-old:40-44", 1, true)
        and not joined:find("ADD:v2-same", 1, true)
        and not joined:find("DEL:rv-p11b-new", 1, true),
        "P1-1B unedited v1.8.18 replacement duplicated create/delete after upgrade: " .. joined)

    -- Verify review reasons for quarantined rows.
    local reviews = db:listAnnotationReview()
    local by_id = {}
    for _, r in ipairs(reviews) do by_id[r.local_id] = r end
    assert(by_id["ko:p11a-upd"] and by_id["ko:p11a-upd"].reason == "legacy_remote_payload_unverified")
    assert(by_id["ko:p11a-rep"] and by_id["ko:p11a-rep"].reason == "legacy_remote_payload_unverified")
    assert(by_id["ko:split4-old-1"] and by_id["ko:split4-old-1"].reason == "legacy_split_ambiguous")
    assert(by_id["ko:split4-old-2"] and by_id["ko:split4-old-2"].reason == "legacy_split_ambiguous")
    assert(by_id["ko:split2-new"] and by_id["ko:split2-new"].sync_state == "rejected")

    -- P2-2: Verify SQLite cursor pagination & summary on 200 review records.
    local bulk = assert(helper.connect(db_path))
    bulk:exec("DELETE FROM local_annotation_outbox")
    bulk:exec("BEGIN")
    local bins = bulk:prepare([[
        INSERT INTO local_annotation_outbox
            (local_id, book_id, document_path, kind, payload, upload_payload,
             present, sync_state, remote_id, remote_kind, created_at, updated_at, last_error)
        VALUES (?,?,?,?,?,?,1,'unknown','','',?,?, 'unknown')
    ]])
    for i = 1, 200 do
        bins:reset():bind(
            string.format("ko:bulk-%03d", i), "book-200", "/b200.epub", "thought",
            json.encode({ text = "t" .. i, note = "n" .. i, drawer = "lighten", kind = "thought" }),
            "", i, 1000 + i
        ):step()
    end
    bins:close()
    bulk:exec("COMMIT")
    bulk:close()

    local summary = db:listAnnotationReviewSummary(3)
    assert(#summary == 1 and summary[1].book_id == "book-200"
        and summary[1].total == 200 and #summary[1].records == 3
        and summary[1].records[1].local_id == "ko:bulk-200",
        "listAnnotationReviewSummary did not cap preview rows while reporting total=200")
    local r1, pos1, tot1 = db:annotationReviewPage(nil, "first")
    assert(r1 and r1.local_id == "ko:bulk-200" and pos1 == 1 and tot1 == 200)
    local r2, pos2, tot2 = db:annotationReviewPage(r1, "next")
    assert(r2 and r2.local_id == "ko:bulk-199" and pos2 == 2 and tot2 == 200)
    local r1_back, pos1_back = db:annotationReviewPage(r2, "previous")
    assert(r1_back and r1_back.local_id == "ko:bulk-200" and pos1_back == 1)
    assert(db:dismissAnnotationReview(r2))
    local r3, pos3, tot3 = db:annotationReviewPage(r2, "next")
    assert(r3 and r3.local_id == "ko:bulk-198" and pos3 == 2 and tot3 == 199,
        "cursor pagination after dismissing middle record returned wrong successor")

    SyncStatus.invalidateAccount(settings)
    os.remove(db_path)
    os.remove(db_path .. "-wal")
    os.remove(db_path .. "-shm")

    -- P1-1A 3-hop path: v1.8.17 -> v1.8.18 -> v1.8.19 (Schema v9) -> v1.8.20 (v10)
    -- quarantines poisoned remote_payload (remote_content_hash == '') while
    -- keeping a healthy v1.8.19 edited thought (remote_content_hash ~= '') runnable.
    local settings_v9 = {
        data_dir = "/tmp",
        get = function(_self, key, default)
            if key == "account" then return { user_vid = unique .. "-v9-upgrade" } end
            if key == "sync" then return { upload_annotations = true } end
            return default
        end,
    }
    local probe_v9 = LibraryDB:new(settings_v9)
    local path_v9 = probe_v9:databasePath()
    local raw_v9 = assert(helper.connect(path_v9))
    seed_v8_schema(raw_v9)
    raw_v9:exec("ALTER TABLE local_annotation_outbox ADD COLUMN remote_content_hash TEXT NOT NULL DEFAULT ''")
    local ins_v9 = raw_v9:prepare([[
        INSERT INTO local_annotation_outbox
            (local_id, book_id, document_path, kind, payload, upload_payload,
             remote_payload, remote_content_hash, present, sync_state, remote_id,
             remote_kind, created_at, updated_at, last_error)
        VALUES (?,?,?,?,?,?,?,?,1,'update_pending',?, 'thought', 1, ?, '')
    ]])
    ins_v9:reset():bind(
        "ko:v9-poisoned", "book", "/b.epub", "thought",
        json.encode({ id = "v9-poisoned", text = "new", note = "n2", drawer = "lighten", kind = "thought" }),
        poisoned_80, poisoned_80, "", "rv-v9-bad", 1
    ):step()
    ins_v9:reset():bind(
        "ko:v9-healthy", "book", "/b.epub", "thought",
        json.encode({ id = "v9-healthy", text = "same", note = "n2", drawer = "lighten", kind = "thought" }),
        poisoned_80, poisoned_80, "verified-v19-hash-v1", "rv-v9-ok", 2
    ):step()
    ins_v9:close()
    raw_v9:exec("PRAGMA user_version = 9")
    raw_v9:close()

    local db_v9 = LibraryDB:new(settings_v9)
    local st_v9 = db_v9:localAnnotationStatus()
    assert(st_v9.unknown == 1 and st_v9.update_pending == 1,
        "v9->v10 upgrade failed to quarantine poisoned v1.8.18 row or broke healthy v1.8.19 row")
    local rev_v9 = db_v9:listAnnotationReview()
    assert(#rev_v9 == 1 and rev_v9[1].local_id == "ko:v9-poisoned"
        and rev_v9[1].reason == "legacy_remote_payload_unverified")
    local work_v9 = db_v9:nextLocalAnnotationWork()
    assert(work_v9 and work_v9.local_id == "ko:v9-healthy")

    SyncStatus.invalidateAccount(settings_v9)
    os.remove(path_v9)
    os.remove(path_v9 .. "-wal")
    os.remove(path_v9 .. "-shm")
end

helper.cleanup()
print("offline_sync_regressions_spec: real multi-module offline sync regressions passed")
