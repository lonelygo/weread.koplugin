package.path = "./?.lua;" .. package.path

package.preload["weread.lib.position_mapper"] = function()
    return {
        same_position = function(a, b)
            return a and b and a.percent == b.percent
        end,
        compare = function(local_position, remote)
            if local_position.chapter_uid ~= remote.chapter_uid
                and math.abs(local_position.percent - remote.percent) <= 2 then
                return "different"
            end
            if math.abs(local_position.percent - remote.percent) <= 2 then
                return "same"
            end
            return local_position.percent > remote.percent
                and "local_ahead" or "remote_ahead"
        end,
    }
end
package.preload["weread.lib.logger"] = function()
    return { scoped = function() return {} end }
end

local ProgressSync = require("weread.lib.progress_sync")
local books = { book = { book_id = "book" } }
local account = { user_vid = "100" }
local online = false
local uploads = {}
local scheduled = {}
local settings = {
    get = function(_self, key, default)
        if key == "books" then return books end
        if key == "account" then return account end
        if key == "sync" then return { upload_on_close = true } end
        return default
    end,
    set = function(_self, key, value)
        if key == "books" then books = value end
    end,
    flush = function() end,
}

local sync = setmetatable({
    settings = settings,
    scheduler = {
        scheduleIn = function(_self, _delay, fn)
            scheduled[#scheduled + 1] = fn
        end,
    },
    is_online = function() return online end,
    run_online = function(_kind, fn) fn(); return true end,
    upload_position = function(book_id, position, elapsed)
        uploads[#uploads + 1] = { book_id, position.percent, elapsed }
        return true, {}
    end,
    now = function() return 100 end,
    get_book = function() return { book_id = "book" } end,
    get_chapters = function() return { { chapterUid = 1 } } end,
    state = "idle",
}, ProgressSync)
sync._fetch_remote = function() return { percent = 10, chapter_uid = 1 } end
books.book.last_confirmed_account = "100"
books.book.last_confirmed_position = { percent = 10, chapter_uid = 1 }
books.book.last_confirmed_remote_position = { percent = 10, chapter_uid = 1 }

local position = { book_id = "book", percent = 42, captured_at = 99 }
assert(not sync:_upload_snapshot(position, "offline_close", false))
assert(books.book.pending_upload_position.percent == 42
    and books.book.pending_upload_account == "100",
    "offline position was not persisted with account ownership")

account = { user_vid = "200" }
online = true
assert(not sync:on_network_connected() and #uploads == 0,
    "a different account uploaded the pending position")

account = { user_vid = "100" }
assert(sync:on_network_connected() and #uploads == 1,
    "network restoration did not upload the owned pending position")
assert(books.book.pending_upload_position == nil
    and books.book.pending_upload_account == nil,
    "accepted progress upload did not clear the pending record")

online = false
uploads = {}
local behind = { book_id = "book", percent = 20, captured_at = 101 }
assert(not sync:_upload_snapshot(behind, "offline_close", false))
sync._fetch_remote = function() return { percent = 30, chapter_uid = 1 } end
online = true
assert(sync:on_network_connected() and #uploads == 0,
    "reconnect overwrote a newer remote/mobile position")
assert(books.book.pending_upload_blocked == true
    and books.book.last_sync_error == "offline_progress_conflict",
    "newer remote position did not hold the offline snapshot for review")

local function coordinator_fixture(initial_books, remotes, options)
    options = options or {}
    local values = {
        account = { user_vid = "100" },
        books = initial_books,
        sync = { upload_on_close = true },
    }
    local queue = {}
    local callbacks = {}
    local choices = {}
    local sent = {}
    local opens = 0
    local local_settings = {
        get = function(_self, key, default) return values[key] or default end,
        set = function(_self, key, value) values[key] = value end,
        flush = function() end,
    }
    local service = setmetatable({
        settings = local_settings,
        scheduler = {
            scheduleIn = function(_self, _delay, fn) queue[#queue + 1] = fn end,
        },
        is_online = function() return true end,
        run_online = options.run_online or function(_kind, fn) fn(); return true end,
        upload_position = function(book_id, snapshot)
            sent[#sent + 1] = { book_id = book_id, percent = snapshot.percent }
            return true, { accepted = true }
        end,
        get_book = function(book_id)
            return { book_id = book_id, title = "Title " .. book_id }
        end,
        get_chapters = function() return { { chapterUid = 1 } } end,
        detect_book = options.detect_book or function() return nil end,
        get_document = options.get_document or function() return nil end,
        open_chapter = function() opens = opens + 1; return true end,
        goto_fraction = function() return true end,
        on_choice = function(context)
            choices[#choices + 1] = context
        end,
        notify = function() end,
        now = function() return 1000 end,
        state = "idle",
    }, ProgressSync)
    if options.without_ui then service.on_choice = nil end
    service._fetch_remote = function(_self, book_id)
        return remotes[book_id]
    end
    local function drain(limit)
        limit = limit or 20
        local count = 0
        while #queue > 0 do
            count = count + 1
            assert(count <= limit, "coordinator scheduler did not quiesce")
            table.remove(queue, 1)()
        end
    end
    return service, values, choices, sent, queue, drain,
        function() return opens end, callbacks
end

do
    local service, values, choices, sent, _, drain, open_count =
        coordinator_fixture({
            a = {
                book_id = "a",
                pending_upload_position = {
                    book_id = "a", chapter_uid = 1, percent = 20, captured_at = 1,
                },
                pending_upload_account = "100",
            },
            b = {
                book_id = "b",
                pending_upload_position = {
                    book_id = "b", chapter_uid = 1, percent = 80, captured_at = 2,
                },
                pending_upload_account = "100",
                last_confirmed_account = "100",
                last_confirmed_position = { chapter_uid = 1, percent = 10 },
                last_confirmed_remote_position = { chapter_uid = 1, percent = 10 },
            },
        }, {
            a = { chapter_uid = 1, percent = 40 },
            b = { chapter_uid = 1, percent = 10 },
        })
    local pending, summary = service:has_pending()
    assert(pending and summary.pending == 2 and summary.book_id == "a",
        "has_pending did not expose the oldest owned book")
    assert(service:reconcile_pending() and #choices == 1,
        "remote-ahead offline progress did not request one choice")
    assert(service:awaiting_choice("a"),
        "visible conflict was not exposed to the same-book gate")
    assert(values.books.a.pending_upload_blocked == true,
        "conflict was not persisted")
    service:on_network_connected()
    assert(#choices == 1, "the same conflict prompted more than once")
    drain()
    assert(#sent == 1 and sent[1].book_id == "b",
        "a deferred conflict prevented an unrelated snapshot from uploading")
    assert(choices[1].use_remote(), "closed-book cloud choice was rejected")
    drain()
    assert(not service:awaiting_choice("a"),
        "resolved conflict kept the same-book gate closed")
    assert(values.books.a.pending_upload_position == nil,
        "cloud choice did not clear the exact closed-book snapshot")
    assert(values.books.a.pending_remote_position.percent == 40
        and values.books.a.pending_remote_account == "100",
        "closed-book cloud choice was not saved for the next open")
    assert(open_count() == 0,
        "cloud choice force-opened a closed book")
end

do
    local service, values, choices, _, _, drain = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 10, captured_at = 1,
            },
            pending_upload_account = "100",
        },
        b = {
            book_id = "b",
            pending_upload_position = {
                book_id = "b", chapter_uid = 1, percent = 20, captured_at = 2,
            },
            pending_upload_account = "100",
        },
    }, {
        a = { chapter_uid = 1, percent = 40 },
        b = { chapter_uid = 1, percent = 50 },
    })
    service:reconcile_pending()
    drain()
    assert(#choices == 1 and service:awaiting_choice("a"),
        "a second book stacked another progress dialog")
    assert(values.books.b.pending_upload_blocked == true,
        "the hidden second conflict was not persisted")
    assert(choices[1].use_remote(), "first queued cloud choice failed")
    drain()
    assert(#choices == 2 and service:awaiting_choice("b"),
        "the next persisted conflict was not shown after the first resolved")
end


do
    local service, values, choices, sent, _, drain = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 20, captured_at = 1,
            },
            pending_upload_account = "100",
        },
    }, { a = { chapter_uid = 1, percent = 40 } })
    service:reconcile_pending()
    assert(choices[1].later() and not service:awaiting_choice("a"),
        "Later did not release the live choice gate")
    drain()
    assert(#choices == 1 and values.books.a.pending_upload_blocked == true,
        "automatic retry reopened a deferred conflict")
    service:reconcile_pending(nil, { manual = true })
    assert(#choices == 2,
        "manual reconciliation could not reopen a persisted conflict")
    assert(choices[2].keep_local(), "manual local choice was rejected")
    drain()
    assert(#sent == 1 and values.books.a.pending_upload_position == nil,
        "local choice did not upload and clear its snapshot")
end

do
    local service, values, choices, sent = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 20, captured_at = 1,
            },
            pending_upload_account = "100",
        },
    }, { a = { chapter_uid = 1, percent = 40 } }, { without_ui = true })
    service:reconcile_pending()
    assert(#choices == 0 and #sent == 0
        and values.books.a.pending_upload_position.percent == 20,
        "headless conflict silently selected or discarded a position")
end

do
    local service, values, choices, sent, _, drain = coordinator_fixture({
        a = { book_id = "a", pending_upload_account = "100",
            pending_upload_position = { book_id = "a", chapter_uid = 1, percent = 20, captured_at = 1 } },
    }, { a = { chapter_uid = 1, percent = 80 } })
    values.sync.ask_on_conflict = false
    service:reconcile_pending()
    drain()
    assert(#choices == 0 and #sent == 1 and values.books.a.pending_upload_position == nil,
        "automatic keep-local preference was ignored after an offline conflict")
end

do
    local online_callbacks = {}
    local service, values = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 80, captured_at = 1,
            },
            pending_upload_account = "100",
        },
    }, { a = { chapter_uid = 1, percent = 10 } }, {
        run_online = function(_kind, fn)
            online_callbacks[#online_callbacks + 1] = fn
            return true
        end,
    })
    assert(service:reconcile_pending(), "delayed reconcile did not start")
    service:_save_pending({
        book_id = "a", chapter_uid = 1, percent = 90, captured_at = 2,
    }, "newer_close")
    online_callbacks[1]()
    assert(values.books.a.pending_upload_position.percent == 90,
        "an old comparison callback cleared a newer snapshot")
end

do
    local online_callbacks = {}
    local service, values = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 80, captured_at = 1,
            },
            pending_upload_account = "100",
            pending_upload_decision = "local",
        },
    }, { a = { chapter_uid = 1, percent = 10 } }, {
        run_online = function(_kind, fn)
            online_callbacks[#online_callbacks + 1] = fn
            return true
        end,
    })
    assert(service:reconcile_pending(), "delayed confirmed upload did not start")
    service:_save_pending({
        book_id = "a", chapter_uid = 1, percent = 95, captured_at = 3,
    }, "latest_close")
    online_callbacks[1]()
    assert(values.books.a.pending_upload_position.percent == 95,
        "an accepted old upload cleared a newer snapshot")
end

-- Fix #1A: Uploading Book B in the background must not clear dirty/verified on open Book A.
do
    local service, values, _, sent, _, drain = coordinator_fixture({
        a = { book_id = "a" },
        b = {
            book_id = "b",
            pending_upload_position = {
                book_id = "b", chapter_uid = 1, percent = 60, captured_at = 1,
            },
            pending_upload_account = "100",
            last_confirmed_account = "100",
            last_confirmed_position = { chapter_uid = 1, percent = 20 },
            last_confirmed_remote_position = { chapter_uid = 1, percent = 20 },
        },
    }, {
        b = { chapter_uid = 1, percent = 20 },
    }, {
        detect_book = function() return "a" end,
        get_document = function() return { file = "/books/a.epub" } end,
    })
    service.current_book_id = "a"
    service.local_position = { book_id = "a", chapter_uid = 1, percent = 35 }
    service.dirty = true
    service.verified = false
    service.state = "unverified"
    assert(service:reconcile_pending(), "background reconcile for book b did not start")
    drain()
    assert(#sent == 1 and sent[1].book_id == "b", "book b did not upload")
    assert(values.books.b.pending_upload_position == nil, "book b pending not cleared")
    assert(service.dirty == true, "uploading book b cleared dirty flag of open book a")
    assert(service.verified == false and service.state == "unverified",
        "uploading book b corrupted open book a verification state")
end

-- Fix #1B: Reconciling the currently open book (via upload or aligned match) marks it verified.
do
    local current_pos = { book_id = "a", chapter_uid = 1, percent = 45 }
    local service, values, _, sent, _, drain = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 45, captured_at = 1,
            },
            pending_upload_account = "100",
            last_confirmed_account = "100",
            last_confirmed_position = { chapter_uid = 1, percent = 20 },
            last_confirmed_remote_position = { chapter_uid = 1, percent = 20 },
        },
    }, {
        a = { chapter_uid = 1, percent = 20 },
    }, {
        detect_book = function() return "a" end,
        get_document = function() return { file = "/books/a.epub" } end,
    })
    service.current_book_id = "a"
    service.local_position = current_pos
    service.dirty = true
    service.verified = false
    service.capture_local = function() return current_pos end
    assert(service:reconcile_pending())
    drain()
    assert(#sent == 1 and values.books.a.pending_upload_position == nil)
    assert(service.verified == true and service.dirty == false,
        "reconciled upload did not verify the currently open book")
    local report_pos, report_err = service:position_for_report("a")
    assert(report_pos and report_pos.percent == 45 and report_err == nil,
        "position_for_report stayed unverified after reconnect upload")

    -- Aligned match on open book also verifies it.
    values.books.a.pending_upload_position = {
        book_id = "a", chapter_uid = 1, percent = 45, captured_at = 2,
    }
    values.books.a.pending_upload_account = "100"
    service.verified = false
    service.dirty = true
    service._fetch_remote = function() return { chapter_uid = 1, percent = 45 } end
    assert(service:reconcile_pending())
    drain()
    assert(service.verified == true and service.dirty == false,
        "aligned reconnect match did not verify the currently open book")
end

-- Fix #2: Failing use_remote() (offline or jump_failed) must release awaiting_choice_book_id.
do
    local notices = {}
    local is_online = true
    local service, values, choices = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 20, captured_at = 1,
            },
            pending_upload_account = "100",
        },
    }, {
        a = { chapter_uid = 1, percent = 50 },
    }, {
        detect_book = function() return "a" end,
        get_document = function() return { file = "/books/a.epub" } end,
    })
    service.is_online = function() return is_online end
    service.notify = function(code) notices[#notices + 1] = code end
    service:reconcile_pending()
    assert(#choices == 1 and service:awaiting_choice("a"))

    is_online = false
    assert(choices[1].use_remote() == false, "offline use_remote should return false")
    assert(not service:awaiting_choice("a") and not service:awaiting_choice(),
        "offline use_remote leaked awaiting_choice_book_id")
    assert(notices[#notices] == "offline", "offline use_remote did not notify")

    -- Now online, but jump fails on open book.
    is_online = true
    service.capture_local = function()
        return { book_id = "a", chapter_uid = 1, percent = 20 }, nil, {
            book_id = "a", book = values.books.a, chapters = { { chapterUid = 1 } },
            is_full_book = true, path = "/books/a.epub",
        }
    end
    service._apply_remote = function() return false, "jump_failed" end
    service:reconcile_pending(nil, { manual = true })
    assert(#choices == 2 and service:awaiting_choice("a"))
    assert(choices[2].use_remote() == false, "failed jump use_remote should return false")
    assert(not service:awaiting_choice("a") and not service:awaiting_choice(),
        "failed jump use_remote leaked awaiting_choice_book_id")
    assert(notices[#notices] == "jump_failed", "failed jump did not notify")
end

-- Fix #3A: Two previously deferred conflicts both reopen across resume_conflicts.
do
    local service, values, choices, _, _, drain = coordinator_fixture({
        a = {
            book_id = "a",
            pending_upload_position = {
                book_id = "a", chapter_uid = 1, percent = 10, captured_at = 1,
            },
            pending_upload_account = "100",
            pending_upload_blocked = true,
            pending_upload_prompted = true,
        },
        b = {
            book_id = "b",
            pending_upload_position = {
                book_id = "b", chapter_uid = 1, percent = 20, captured_at = 2,
            },
            pending_upload_account = "100",
            pending_upload_blocked = true,
            pending_upload_prompted = true,
        },
    }, {
        a = { chapter_uid = 1, percent = 40 },
        b = { chapter_uid = 1, percent = 50 },
    })
    service:reconcile_pending(nil, { manual = true })
    drain()
    assert(#choices == 1 and choices[1].book_id == "a" and service:awaiting_choice("a"),
        "manual sync did not open first deferred conflict")
    assert(choices[1].use_remote(), "first deferred conflict resolution failed")
    drain()
    assert(#choices == 2 and choices[2].book_id == "b" and service:awaiting_choice("b"),
        "resume_conflicts failed to reopen the second deferred conflict")
    assert(choices[2].use_remote(), "second deferred conflict resolution failed")
    drain()
    assert(values.books.a.pending_upload_position == nil
        and values.books.b.pending_upload_position == nil,
        "both deferred conflicts should be cleared")
end

print("progress_offline_retry_spec: offline persistence, account isolation and reconnect upload passed")
