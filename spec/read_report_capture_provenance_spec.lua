-- Integration coverage for the local-only position stored with offline time.
package.path = "./?.lua;" .. package.path

package.preload["weread.lib.content"] = function() return {} end
package.preload["weread.lib.logger"] = function()
    return { scoped = function() return {} end }
end
package.preload["weread.lib.protocol"] = function()
    return {
        is_success_response = function(value)
            return type(value) == "table" and value.succ == 1
        end,
        classify_response_error = function() end,
    }
end

local ProgressSync = require("weread.lib.progress_sync")
local ReadReport = require("weread.lib.read_report")

local document = {
    file = "/cache/book/full.epub",
    page = 25,
    getCurrentPage = function(self) return self.page end,
    getPageCount = function() return 100 end,
}
local chapters = {
    { chapterUid = 11, chapterIdx = 1, wordCount = 100 },
    { chapterUid = 22, chapterIdx = 2, wordCount = 300 },
    { chapterUid = 33, chapterIdx = 3, wordCount = 600 },
}
local book = {
    book_id = "book", title = "Book", summary = "Book",
    cached_file = document.file,
}
local settings = {
    get = function(_self, key, default)
        if key == "account" then return { user_vid = "fixture" } end
        if key == "sync" then
            return { pull_on_open = true, upload_on_close = false }
        end
        if key == "read_report" then
            return { enabled = true, mode = "auto", interval_seconds = 30,
                report_on_open = true }
        end
        if key == "books" then return { book = book } end
        return default
    end,
    set = function() end,
    flush = function() end,
    is_api_configured = function() return true end,
    is_cookie_configured = function() return true end,
}
local scheduled = {}
local scheduler = {
    scheduleIn = function(_self, _delay, callback)
        scheduled[#scheduled + 1] = callback
    end,
    unschedule = function() end,
}
local progress = ProgressSync:new{
    settings = settings,
    client = {},
    scheduler = scheduler,
    get_document = function() return document end,
    detect_book = function() return "book" end,
    get_book = function() return book end,
    get_chapters = function() return chapters end,
    get_file_context = function() return nil, nil, true end,
    run_online = function() return false end,
    upload_position = function() return false end,
    goto_fraction = function() return false end,
    open_chapter = function() return false end,
    is_online = function() return false end,
    now = function() return 1000 end,
}
progress:on_reader_ready()
assert(progress.verified == false, "offline reader unexpectedly opened the report gate")
local withheld, reason = progress:position_for_report("book")
assert(withheld == nil and reason == "progress_unverified",
    "unverified online report position was exposed")
local local_only = assert(progress:position_for_capture("book"))
assert(local_only.book_id == "book" and local_only.chapter_uid == 22
    and local_only.chapter_offset == 150,
    "local-only capture did not map the real open document position")
local wrong, _, applies = progress:position_for_capture("other")
assert(wrong == nil and applies == false,
    "local-only capture crossed the current document's book identity")

local active_clock = 100
local online = false
local rows = {}
local function append(kind, book_id, seconds, position)
    rows[#rows + 1] = {
        id = #rows + 1, kind = kind, book_id = book_id,
        elapsed_seconds = seconds, position = position or {},
        database_path = "/fixture", claim_token = "fixture",
    }
    return true, rows[#rows].id
end
local library_db = {
    enqueueOfflineReadTime = function(_self, id, seconds, position)
        return append("offline", id, seconds, position)
    end,
    enqueueReadTime = function(_self, id, seconds, position)
        return append("fallback", id, seconds, position)
    end,
    stageOnlineReadTime = function(_self, id, seconds, position)
        return append("online", id, seconds, position)
    end,
    recoverStaleReadTimeClaims = function() return true end,
    hasPendingOfflineWork = function()
        for _, row in ipairs(rows) do
            if row.kind == "offline" then return true end
        end
        return false
    end,
    pendingOfflineBook = function() return "book" end,
    claimReadTime = function()
        for _, row in ipairs(rows) do
            if row.kind == "offline" then return row end
        end
    end,
    nextReadTime = function() return nil end,
}
local report = ReadReport:new{
    settings = settings,
    client = {},
    library_db = library_db,
    scheduler = scheduler,
    get_document = function() return document end,
    detect_book = function() return "book" end,
    position_provider = function(id) return progress:position_for_report(id) end,
    capture_position_provider = function(id)
        return progress:position_for_capture(id)
    end,
    is_online = function() return online end,
    gate = function() return true, function() end end,
    request_sync = function() end,
    subprocess = false,
    now = function() return 1000 end,
    active_now = function() return active_clock end,
}
report.current_book_id = "book"
report.current_book_source = "current_document"
report.last_accounted_at = 70
assert(report:_capture_active_time() == 30)
assert(rows[1].kind == "offline" and rows[1].position.chapter_uid == 22
    and rows[1].position.chapter_offset == 150,
    "offline opening persisted an empty position")

-- A verified live report may intentionally retain the cloud anchor while the
-- rendered page has not changed. Durable offline provenance must replace it
-- with the physical point captured from the document.
book.last_confirmed_account = "fixture"
book.last_confirmed_position = local_only
book.last_confirmed_remote_position = {
    book_id = "book", chapter_uid = 22, chapter_idx = 2,
    chapter_offset = 175, percent = 27.5, has_chapter_offset = true,
}
progress.verified = true
progress.dirty = false
progress.local_position = local_only
local held_cloud = assert(progress:position_for_report("book"))
assert(held_cloud._confirmed_remote_proxy and held_cloud.chapter_offset == 175,
    "fixture did not reproduce the held cloud report anchor")
active_clock = 105
assert(report:_capture_active_time(held_cloud, { force_offline = true }) == 5)
assert(rows[2].position.chapter_offset == 150
    and rows[2].position._confirmed_remote_proxy == nil,
    "durable boundary persisted the held cloud anchor as local provenance")

-- ReaderLifecycle closes progress first. The time reporter must still capture
-- the document position from the live document instead of the cleared gate.
active_clock = 122
progress:on_close_document()
report:on_close_document({ handoff = true, reason = "fixture_close" })
assert(rows[3].kind == "offline" and rows[3].elapsed_seconds == 17
    and rows[3].position.chapter_uid == 22
    and rows[3].position.chapter_offset == 150,
    "close tail persisted an empty position after progress teardown")

-- Stored provenance is diagnostic only. Historical replay still refreshes
-- the cloud context and never forwards the old local position.
online = true
local proceed, replay_book, replay_position, replay_row = report:_precheck(true)
assert(proceed and replay_book == "book" and replay_position == nil
    and replay_row.position.chapter_offset == 150,
    "replay forwarded or discarded the captured local provenance")

-- A connected unverified reader must retain the existing online gate. The
-- capture-only provider is limited to durable/offline lifecycle boundaries.
progress:on_reader_ready()
local online_report = ReadReport:new{
    settings = settings,
    client = {},
    library_db = library_db,
    scheduler = scheduler,
    get_document = function() return document end,
    detect_book = function() return "book" end,
    position_provider = function(id) return progress:position_for_report(id) end,
    capture_position_provider = function(id)
        return progress:position_for_capture(id)
    end,
    is_online = function() return true end,
    subprocess = false,
    active_now = function() return active_clock end,
}
online_report.current_book_id = "book"
online_report.current_book_source = "current_document"
online_report.last_accounted_at = active_clock
active_clock = active_clock + 30
assert(online_report:_capture_active_time() == 30)
assert(rows[#rows].kind == "online" and next(rows[#rows].position) == nil,
    "capture-only position bypassed the verified online report gate")

print("read_report_capture_provenance_spec: offline open, close and replay boundaries passed")
