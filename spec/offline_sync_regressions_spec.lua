-- Multi-module integration regressions wiring the real OfflineSync,
-- ProgressSync, ReadReport, OfflineAnnotations, SyncStatus and SQLite
-- LibraryDB together to verify cross-module races and state transitions.
package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function()
    return { open = helper.connect }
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

helper.cleanup()
print("offline_sync_regressions_spec: real multi-module offline sync regressions passed")
