package.path = "./?.lua;" .. package.path

local existing_paths = {}
local catalog_save_count = 0
local function empty_module() return {} end
package.preload["weread.lib.book_reviews"] = function()
    return { format_date = function() return "" end }
end
package.preload["weread.ui.book_reviews_view"] = empty_module
package.preload["ui/widget/buttondialog"] = empty_module
local shown_confirm
package.preload["ui/widget/confirmbox"] = function()
    return {
        new = function(_self, opts)
            shown_confirm = opts
            return opts
        end,
    }
end
package.preload["ui/widget/infomessage"] = empty_module
package.preload["ui/widget/inputdialog"] = empty_module
package.preload["ui/widget/progressbardialog"] = empty_module
package.preload["ui/widget/textviewer"] = empty_module
package.preload["ui/uimanager"] = function()
    return {
        scheduleIn = function(_self, _delay, callback) callback() end,
        show = function() end,
        close = function() end,
    }
end
package.preload["weread.lib.logger"] = function()
    return { info = function() end, warn = function() end, err = function() end }
end
package.preload["weread.lib.protocol"] = function()
    return { is_mp_book = function() return false end }
end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(text) return text end,
        T = function(text, ...) return text end,
        log_error = tostring,
        display_error = tostring,
        file_exists = function(path) return existing_paths[path] == true end,
    }
end

local fetched_chapters = { { chapterUid = 7, title = "Cached chapter" } }
package.preload["weread.lib.content"] = function()
    return {
        ensure_reader_state = function() end,
        fetch_catalog = function() return fetched_chapters end,
        catalog_cache_path = function() return "/cache/42/catalog.json" end,
        save_catalog_cache = function()
            catalog_save_count = catalog_save_count + 1
            return true
        end,
        load_catalog_cache = function() return nil end,
        incremental_reader_path = function() return "/cache/offline.epub" end,
        activate_chapter_epub = function(_settings, book, chapter)
            book.incremental_reader_file = "/cache/offline.epub"
            book.active_chapter_uid = tostring(chapter.chapterUid)
            local bundled = {}
            for _, item in ipairs(book.chapters or {}) do
                if book.cached_chapters
                    and existing_paths[book.cached_chapters[tostring(item.chapterUid)]] then
                    bundled[#bundled + 1] = { chapterUid = item.chapterUid }
                end
            end
            book.annotation_documents = book.annotation_documents or {}
            book.annotation_documents[book.incremental_reader_file] = {
                chapters = bundled, clean = true,
            }
            return book.incremental_reader_file
        end,
    }
end

local Library = require("weread.ui.library")
local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local books = {}
local db_detail
local written_book
local written_chapters
local db_chapters
local auto_refresh
local shown_book
local opened_path
local single_download_options
local single_download_refreshed = false
local host = {
    settings = {
        get = function(_self, key, default)
            if key == "books" then return books end
            return default
        end,
        set = function(_self, key, value)
            if key == "books" then books = value end
        end,
        flush = function() end,
    },
    library_db = {
        accountKey = function() return "account-a" end,
        getBook = function() return db_detail end,
        putBook = function(_self, book) written_book = book return true end,
        getChapters = function() return db_chapters end,
        putChapters = function(_self, _book_id, chapters)
            written_chapters = chapters
            return true
        end,
    },
    refreshBookRecord = function(_self, book, _old, options)
        auto_refresh = options and options.automatic and book
    end,
    showBookMenu = function(_self, book) shown_book = book end,
    getFullBookCachePath = function(_self, book) return book.full_path end,
    openFile = function(_self, path) opened_path = path end,
    confirmAndDownloadChapters = function(_self, _book, _chapters, _suffix, options)
        single_download_options = options
    end,
    showInfo = function() end,
    requireLogin = function() return true end,
    runOnlineTask = function(_self, _label, callback) callback() return true end,
    showBusy = function() end,
    closeBusy = function() end,
    safeCallback = function(_self, _label, fn) return fn end,
    client = {},
    ui = {},
    closeWeReadUI = function() end,
}
for key, value in pairs(Library) do
    if host[key] == nil then host[key] = value end
end

host:showBookRecord({ bookId = "42", title = "First open" })
expect(auto_refresh and auto_refresh.book_id == "42",
    "first open without a detail snapshot did not auto-refresh")
expect(written_book and written_book.title == "First open",
    "first-open basic metadata was not written to SQLite")

auto_refresh, shown_book = nil, nil
db_detail = { book_id = "42", title = "Cached", detail_updated_at = 123 }
host:showBookRecord({ bookId = "42", title = "Shelf title" })
expect(shown_book and not auto_refresh,
    "cached detail unexpectedly triggered an automatic refresh")

local callback_chapters
host:loadChapters({ book_id = "42", title = "Catalog" }, function(chapters)
    callback_chapters = chapters
end, true)
expect(written_chapters == fetched_chapters,
    "fetched chapter catalog was not written to SQLite")
expect(callback_chapters == fetched_chapters,
    "chapter callback did not receive the fetched catalog")

db_chapters = { { chapterUid = 8, title = "Database chapter" } }
callback_chapters = nil
local db_book = { book_id = "42", title = "Database catalog" }
host:loadChapters(db_book, function(chapters)
    callback_chapters = chapters
end)
expect(callback_chapters == db_chapters and db_book.chapters == db_chapters,
    "SQLite chapter hit was not returned")
expect(catalog_save_count == 2,
    "SQLite chapter hit did not backfill missing catalog.json")

local partial = {
    book_id = "42",
    chapter_uid = 3,
    chapters = {
        { chapterUid = 1 }, { chapterUid = 2 }, { chapterUid = 3 },
        { chapterUid = 4 }, { chapterUid = 5 },
    },
    cached_chapters = { ["2"] = "/cache/2.epub", ["4"] = "/cache/4.epub" },
}
existing_paths["/cache/2.epub"] = true
existing_paths["/cache/4.epub"] = true
host:openBookForReading(partial)
expect(opened_path == "/cache/offline.epub"
        and partial.active_chapter_uid == "2",
    "equal-distance cached chapter did not prefer the preceding chapter")

partial.chapter_uid = 4
host:openBookForReading(partial)
expect(opened_path == "/cache/offline.epub"
        and partial.active_chapter_uid == "4",
    "exact cached progress chapter was not selected")

local jumps = {}
host.ui.document = {
    file = "/cache/offline.epub",
    getToc = function()
        return { { xpointer = "chapter-2" }, { xpointer = "chapter-4" } }
    end,
}
host.ui.rolling = {
    onGotoXPointer = function(_self, xpointer) jumps[#jumps + 1] = xpointer end,
}
host.ui.reloadDocument = function(self, after_close, _seamless, after_open)
    after_close()
    after_open(self)
end
expect(host:openCachedChapter(partial, partial.chapters[2], "/cache/2.epub")
        and host:openCachedChapter(partial, partial.chapters[4], "/cache/4.epub")
        and host:openCachedChapter(partial, partial.chapters[2], "/cache/2.epub"),
    "cached aggregate did not support 2 -> 4 -> 2 reloads")
expect(table.concat(jumps, ",") == "chapter-2,chapter-4,chapter-2",
    "aggregate reload did not restore the requested chapter anchor")
expect(partial.incremental_reader_file == "/cache/offline.epub",
    "aggregate reload changed the stable reader path")

-- Fix #5: Cloud progress jump to a cached chapter stays inside the incremental
-- EPUB instead of opening the raw single-chapter cache file directly.
jumps = {}
opened_path = nil
expect(host:openProgressTargetChapter(partial, partial.chapters[4]) == true,
    "openProgressTargetChapter did not open cached chapter")
expect(opened_path == nil and table.concat(jumps, ",") == "chapter-4"
        and partial.active_chapter_uid == "4",
    "openProgressTargetChapter bypassed incremental chapter activation")
host.ui.document = nil
expect(host:openProgressTargetChapter(partial, partial.chapters[2]) == true,
    "openProgressTargetChapter did not open incremental reader from closed state")
expect(opened_path == "/cache/offline.epub" and partial.active_chapter_uid == "2",
    "openProgressTargetChapter opened raw chapter cache instead of incremental EPUB")

-- P1-4A: Busy downloader returning false cancels pending cross-chapter jump
-- immediately (and auth failure returning false after on_complete cancels only once).
local cancel_reasons = {}
host.progress_sync = {
    cancel_pending_jump = function(_self, reason)
        cancel_reasons[#cancel_reasons + 1] = reason
        return true
    end,
}
host.downloader = {
    start = function() return false end,
}
shown_confirm = nil
expect(host:openProgressTargetChapter(partial, partial.chapters[3]) == true,
    "uncached progress target chapter did not show confirmation")
assert(shown_confirm and shown_confirm.ok_callback)
shown_confirm.ok_callback()
expect(#cancel_reasons == 1
        and cancel_reasons[1] == "target_chapter_download_unavailable",
    "busy downloader start failure left pending jump active")

cancel_reasons = {}
host.downloader = {
    start = function(_self, _book, _chapters, _suffix, opts)
        opts.on_complete(false, "authentication_required")
        return false
    end,
}
shown_confirm = nil
expect(host:openProgressTargetChapter(partial, partial.chapters[3]) == true)
shown_confirm.ok_callback()
expect(#cancel_reasons == 1 and cancel_reasons[1] == "authentication_required",
    "sync on_complete + return false double-cancelled pending jump")

-- P1-4B: Missing TOC XPointer after incremental reload fails cleanly instead
-- of silently succeeding and causing a reload loop.
local failed_jumps = {}
host.progress_sync.fail_pending_jump = function(_self, book_id, reason, uid)
    failed_jumps[#failed_jumps + 1] = { book_id = book_id, reason = reason, uid = uid }
    return true
end
host.ui.document = {
    file = "/cache/offline.epub",
    getToc = function() return { { xpointer = "chapter-2" } } end,
}
local sync_ok, sync_err = host:openProgressTargetChapter(partial, partial.chapters[4])
expect(sync_ok == false and sync_err == "target_chapter_jump_failed",
    "missing XPointer after sync reload did not return target_chapter_jump_failed")

local deferred_after_open
host.ui.reloadDocument = function(self, after_close, _seamless, after_open)
    after_close()
    deferred_after_open = function() after_open(self) end
end
expect(host:openProgressTargetChapter(partial, partial.chapters[4]) == true)
deferred_after_open()
expect(#failed_jumps == 1 and failed_jumps[1].reason == "target_chapter_jump_failed",
    "missing XPointer after async reload did not call fail_pending_jump")
host.ui.reloadDocument = function(self, after_close, _seamless, after_open)
    after_close()
    after_open(self)
end
host.ui.document = nil

partial.full_path = "/cache/full.epub"
existing_paths[partial.full_path] = true
host:openBookForReading(partial)
expect(opened_path == partial.full_path,
    "complete cached book did not take priority over chapter caches")

host:downloadChapterAndRead(partial, partial.chapters[3], function()
    single_download_refreshed = true
end)
expect(single_download_options and single_download_options.single_chapter == true,
    "single chapter download keeps single-chapter mode")
single_download_options.on_complete(true, "/cache/3.epub")
expect(single_download_refreshed,
    "single chapter completion did not notify the chapter list")

print(("library_cache_flow_spec: %d checks"):format(checks))
