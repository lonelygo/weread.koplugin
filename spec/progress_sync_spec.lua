-- Unit tests for weread/lib/progress_sync.lua.
-- Run from the repo root with:
--   lua spec/progress_sync_spec.lua

package.path = "./?.lua;" .. package.path
local ProgressSync = require("weread.lib.progress_sync")

local failures, checks = 0, 0
local current_test

local function eq(got, want, label)
    checks = checks + 1
    if got ~= want then
        failures = failures + 1
        print(string.format("FAIL [%s] %s: got %s, want %s",
            current_test, label, tostring(got), tostring(want)))
    end
end

local function test(name, fn)
    current_test = name
    fn()
end

-- Mirrors PULL_RETRY_DELAY_SECONDS in weread/lib/progress_sync.lua.
local PULL_RETRY_DELAY_SECONDS = 15

local chapters = {
    { chapterUid = 11, chapterIdx = 1, wordCount = 100 },
    { chapterUid = 22, chapterIdx = 2, wordCount = 300 },
    { chapterUid = 33, chapterIdx = 3, wordCount = 600 },
}

local function fixture(remote, options)
    options = options or {}
    local document = {
        file = "/cache/book/full.epub",
        page = 25,
        getCurrentPage = function(self) return self.page end,
        getPageCount = function() return 100 end,
    }
    local book = {
        book_id = "book",
        title = "Book",
        summary = "Book",
        cached_file = document.file,
        cached_chapters = {
            ["11"] = document.file,
            ["22"] = document.file,
            ["33"] = document.file,
        },
    }
    local values = {
        account = { user_vid = "100" },
        sync = {
            pull_on_open = true,
            upload_on_close = true,
            ask_on_conflict = true,
        },
        books = { book = book },
    }
    local settings = {
        get = function(_self, key, default)
            return values[key] or default
        end,
        set = function(_self, key, value)
            values[key] = value
        end,
        flush = function() end,
        is_api_configured = function() return true end,
        is_cookie_configured = function() return true end,
    }
    local queue = {}
    local scheduler = {
        scheduleIn = function(_self, delay, callback)
            queue[#queue + 1] = { delay = delay, callback = callback }
        end,
    }
    local choices = {}
    local uploads = {}
    local jumps = {}
    local jump_contexts = {}
    local notifications = {}
    local client = {
        get_progress = function()
            return { book = options.gateway_remote or remote }
        end,
        get_web_progress = function()
            return options.web_remote or remote
        end,
    }
    local sync = ProgressSync:new{
        settings = settings,
        library_db = options.library_db,
        client = client,
        scheduler = scheduler,
        get_document = function() return document end,
        detect_book = function() return "book" end,
        get_book = function() return book end,
        get_chapters = options.get_chapters or function() return chapters end,
        refresh_catalog = options.refresh_catalog,
        get_file_context = options.get_file_context or function()
            return nil, nil, true
        end,
        run_online = options.run_online or function(_kind, callback)
            callback()
            return true
        end,
        request_sync = options.request_sync,
        upload_position = function(_book_id, position, elapsed)
            uploads[#uploads + 1] = position
            eq(elapsed, 0, "progress upload has zero reading time")
            return true, { accepted = true }
        end,
        goto_fraction = function(fraction, navigation_context)
            jumps[#jumps + 1] = fraction
            jump_contexts[#jump_contexts + 1] = navigation_context
            document.page = math.floor(fraction * 100 + 0.5)
            return true
        end,
        open_chapter = function() return true end,
        on_choice = function(context)
            choices[#choices + 1] = context
        end,
        notify = function(code, data)
            notifications[#notifications + 1] = { code = code, data = data }
        end,
        is_online = options.is_online,
        now = options.now,
    }
    local function step()
        local entry = table.remove(queue, 1)
        if not entry then return false end
        entry.callback()
        return true
    end
    local function drain()
        local count = 0
        while #queue > 0 do
            count = count + 1
            assert(count < 20, "scheduler did not quiesce")
            step()
        end
    end
    return {
        sync = sync,
        document = document,
        values = values,
        choices = choices,
        uploads = uploads,
        jumps = jumps,
        jump_contexts = jump_contexts,
        notifications = notifications,
        queue = queue,
        step = step,
        drain = drain,
    }
end

test("request_sync delegates to the root coordinator when injected", function()
    local requested
    local completion = function() end
    local f = fixture({}, {
        request_sync = function(reason, context, done)
            requested = { reason = reason, context = context, done = done }
            return true
        end,
    })
    eq(f.sync:request_sync("manual_sync", {
        book_id = "book",
        manual = true,
    }, completion), true, "coordinator accepted request")
    eq(requested.reason, "manual_sync", "request reason delegated")
    eq(requested.context.book_id, "book", "request book delegated")
    eq(requested.context.manual, true, "manual intent delegated")
    eq(requested.done, completion, "completion callback delegated")
    eq(#f.queue, 0, "delegated request bypasses local probe scheduling")
end)

test("page turns reuse word counts and document changes rebuild them", function()
    local word_reads = 0
    local function chapter(uid, words)
        return setmetatable({ chapterUid = uid }, { __index = function(_, key)
            if key == "wordCount" then
                word_reads = word_reads + 1
                return words
            end
        end })
    end
    local catalog = {}
    for index = 1, 5000 do catalog[index] = chapter(index, 10) end
    local f = fixture(nil, { get_chapters = function() return catalog end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    eq(word_reads, 5000, "opening builds one word-count catalog")
    for page = 26, 80 do
        f.document.page = page
        f.sync:on_page_update()
    end
    eq(word_reads, 5000, "page turns do not reread chapter word counts")
    eq(f.sync.local_position.chapter_uid, 4001, "page turn chapter")
    eq(f.sync.local_position.chapter_offset, 0, "page turn offset")

    catalog = { chapter(44, 200), chapter(55, 800) }
    f.document.page = 50
    f.sync.detect_book = function() return "other" end
    local position = assert(f.sync:capture_local())
    eq(word_reads, 5002, "changed book rebuilds catalog even at the same path")
    eq(position.book_id, "other", "fresh book detection is preserved")
    eq(position.chapter_uid, 55, "new book chapter")
    eq(position.chapter_offset, 300, "new book offset")

    f.document.file = "/cache/other/chapter.epub"
    f.sync.get_file_context = function() return 1, catalog[1], false end
    position = assert(f.sync:capture_local())
    eq(word_reads, 5004, "changed file rebuilds catalog")
    eq(position.chapter_uid, 44, "single chapter file")
    eq(position.chapter_offset, 100, "single chapter offset")
    eq(position.percent, 10, "single chapter overall progress")
    f.sync:on_close_document()
    eq(f.sync.document_context, nil, "close releases the document catalog")
    f.sync:on_reader_ready()
    f.drain()
    eq(word_reads, 5006, "reopen rebuilds catalog")
end)

test("matching open progress verifies the reporting gate", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "session verified")
    eq(#f.choices, 0, "no conflict dialog")
    local position, reason, applies = f.sync:position_for_report("book")
    eq(applies, true, "provider applies")
    eq(reason, nil, "no gate reason")
    eq(position.chapter_uid, 22, "live chapter")
    eq(position.chapter_offset, 150, "live offset")
end)

test("stale secondary cloud source does not prompt when selected cloud matches local", function()
    local current = {
        bookId = "book", progress = 25, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 150, updateTime = 20,
    }
    local f = fixture(current, {
        web_remote = current,
        gateway_remote = {
            bookId = "book", progress = 0, chapterUid = 11,
            chapterIdx = 1, chapterOffset = 0, updateTime = 10,
        },
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 0, "stale secondary source is not a user conflict")
    eq(f.sync:status().verified, true, "matching selected source verifies")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 150,
        "common physical position is remembered")
end)

test("nearby progress within two percent is treated as aligned", function()
    local f = fixture({
        bookId = "book",
        progress = 26.9,
        chapterUid = 22,
        chapterIdx = 2,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "nearby position verifies")
    eq(#f.choices, 0, "nearby position does not prompt")
end)

test("same physical anchor wins even when displayed percent projection differs", function()
    local f = fixture({
        bookId = "book", progress = 23.8, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 150, updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "physical position verifies")
    eq(#f.choices, 0, "percent projection does not create a conflict")
end)

test("material physical movement within two percent is not silently aligned", function()
    local f = fixture({
        bookId = "book", progress = 26.9, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 169, updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "different chapter offset requires a decision")
end)

test("local-ahead open without an account-scoped baseline prompts", function()
    local f = fixture({
        bookId = "book", progress = 0, chapterUid = 11,
        chapterIdx = 1, chapterOffset = 0, updateTime = 10,
    })
    f.values.books.book.last_uploaded_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "legacy upload does not authorize overwriting cloud")
    eq(#f.uploads, 0, "cloud is untouched before the decision")
end)

test("resolved local and cloud page-quantization pair does not re-prompt", function()
    local f = fixture({
        bookId = "book", progress = 25, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 160, updateTime = 10,
    }, {
        library_db = { accountKey = function() return "account-hash" end },
    })
    f.values.books.book.last_confirmed_account = "100"
    f.values.books.book.last_confirmed_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.values.books.book.last_confirmed_remote_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 160,
    }
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 0, "unchanged resolved pair does not prompt")
    eq(#f.uploads, 0, "page quantization does not overwrite cloud")
    eq(f.sync:status().verified, true, "resolved pair verifies")

    local first = assert(f.sync:position_for_report("book"))
    eq(first.chapter_offset, 160,
        "idle live report preserves the chosen cloud anchor")
    eq(first.raw_node, nil, "raw cloud response is not copied to the outbox")
    eq(first.sources, nil, "cloud source diagnostics are not copied to the outbox")
    eq(first.conflict, nil, "cloud conflict metadata is not copied to the outbox")
    eq(f.sync:on_live_position_ack("book", first, "account-hash"), true,
        "first idle live report is acknowledged")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 150,
        "first idle ACK preserves local page quantization")
    eq(f.values.books.book.last_confirmed_remote_position.chapter_offset, 160,
        "first idle ACK preserves the chosen cloud anchor")

    local second = assert(f.sync:position_for_report("book"))
    eq(second.chapter_offset, 160,
        "second idle live report still uses the chosen cloud anchor")
    f.document.page = 50
    f.sync:on_page_update()
    eq(f.sync.dirty, true, "newer page turn is dirty before the old ACK")
    eq(f.sync:on_live_position_ack("book", second, "account-hash"), true,
        "second idle live report is acknowledged")
    eq(f.sync.dirty, true, "old idle ACK does not clear the newer page turn")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 150,
        "old idle ACK keeps the local side of the pair")
    eq(f.values.books.book.last_confirmed_remote_position.chapter_offset, 160,
        "old idle ACK keeps the cloud side of the pair")

    local moved = assert(f.sync:position_for_report("book"))
    eq(moved.chapter_offset, 100,
        "genuine local movement reports its fresh local anchor")
    eq(moved._confirmed_remote_proxy, nil,
        "fresh local movement is not marked as a cloud proxy")
    eq(f.sync:on_live_position_ack("book", moved, "account-hash"), true,
        "fresh local movement is acknowledged")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 100,
        "fresh local ACK advances the local baseline")
    eq(f.values.books.book.last_confirmed_remote_position.chapter_offset, 100,
        "fresh local ACK advances the cloud baseline")
    eq(f.sync.dirty, false, "fresh local ACK clears its own dirty position")
end)

test("missing confirmed cloud offset never becomes a real zero", function()
    local f = fixture({
        bookId = "book", progress = 25, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 150, updateTime = 10,
    })
    f.values.books.book.last_confirmed_account = "100"
    f.values.books.book.last_confirmed_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.values.books.book.last_confirmed_remote_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 0, has_chapter_offset = false,
    }
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    f.sync.verified = true
    local reported = assert(f.sync:position_for_report("book"))
    eq(reported.chapter_offset, 150,
        "missing cloud offset falls back to the real local position")
    eq(reported._confirmed_remote_proxy, nil,
        "missing cloud offset is never marked as an authoritative anchor")
end)

test("unresolved conflict blocks reports and local choice uploads", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "conflict dialog requested")
    local position, reason, applies = f.sync:position_for_report("book")
    eq(position, nil, "position withheld")
    eq(reason, "progress_unverified", "gate reason")
    eq(applies, true, "provider applies")
    local captured, capture_reason, capture_applies =
        f.sync:position_for_capture("book")
    eq(capture_reason, nil, "local-only capture has no gate error")
    eq(capture_applies, true, "local-only capture applies to the current book")
    eq(captured.chapter_uid, 22, "local-only capture keeps the real chapter")
    eq(captured.chapter_offset, 150, "local-only capture keeps the real offset")
    local wrong, _, wrong_applies = f.sync:position_for_capture("other")
    eq(wrong, nil, "local-only capture rejects another book")
    eq(wrong_applies, false, "another book is outside the capture provider")
    f.choices[1].keep_local()
    eq(f.sync:status().verified, true, "local choice verifies")
    eq(#f.uploads, 1, "local choice uploads immediately")
    eq(f.uploads[1].chapter_offset, 150, "uploaded immutable position")
end)

test("other-device backwards movement prompts against confirmed baseline", function()
    local f = fixture({
        bookId = "book", progress = 0, chapterUid = 11,
        chapterIdx = 1, chapterOffset = 0, updateTime = 20,
    })
    f.values.books.book.last_confirmed_account = "100"
    f.values.books.book.last_confirmed_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "cloud rewind asks which position to keep")
    f.choices[1].use_remote()
    f.drain()
    eq(f.sync:status().verified, true, "cloud rewind is applied")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 0,
        "chosen rewind becomes the common baseline")
end)

test("offline-only local advance uploads when cloud stayed at baseline", function()
    local f = fixture({
        bookId = "book", progress = 25, chapterUid = 22,
        chapterIdx = 2, chapterOffset = 150, updateTime = 20,
    })
    f.values.books.book.last_confirmed_account = "100"
    f.values.books.book.last_confirmed_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 0, "unchanged cloud does not block local-only advance")
    eq(#f.uploads, 1, "local-only advance is uploaded")
    eq(f.uploads[1].percent, 50, "advanced position is immutable")
end)

test("two-way divergence prompts even when local is numerically ahead", function()
    local f = fixture({
        bookId = "book", progress = 0, chapterUid = 11,
        chapterIdx = 1, chapterOffset = 0, updateTime = 20,
    })
    f.values.books.book.last_confirmed_account = "100"
    f.values.books.book.last_confirmed_position = {
        book_id = "book", percent = 25, chapter_uid = 22,
        chapter_idx = 2, chapter_offset = 150,
    }
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "both changed sides require a choice")
end)

test("page change uploads once on close", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 50
    f.sync:on_page_update()
    eq(f.sync:status().dirty, true, "page change marks dirty")
    f.sync:on_close_document()
    eq(#f.uploads, 1, "close uploads once")
    eq(f.uploads[1].percent, 50, "close uploads current percent")
    eq(f.uploads[1].chapter_uid, 33, "close uploads current chapter")
    eq(f.values.books.book.pending_upload_position, nil,
        "successful upload clears pending snapshot")
end)

test("reconnect capture persists an open dirty page exactly once", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 40
    f.sync:on_page_update()
    local saved, reason = f.sync:capture_for_reconnect()
    eq(saved, true, "dirty open page captured")
    eq(reason, "captured", "first capture reason")
    local identity = f.values.books.book.pending_upload_id
    saved, reason = f.sync:capture_for_reconnect()
    eq(saved, true, "same page remains pending")
    eq(reason, "already_pending", "same page is not enqueued again")
    eq(f.values.books.book.pending_upload_id, identity,
        "same pending page keeps its conflict identity")
end)

test("reconnect dedupe ignores unscoped legacy upload positions", function()
    local online = false
    local f = fixture({}, { is_online = function() return online end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    local position = assert(f.sync:capture_local())
    local state = f.values.books.book
    state.last_uploaded_position = position
    state.last_confirmed_account = "100"
    state.last_confirmed_position = {
        book_id = "book", percent = 50, chapter_uid = 33,
        chapter_idx = 3, chapter_offset = 100,
    }
    state.last_confirmed_remote_position = state.last_confirmed_position
    f.sync.dirty = true
    f.sync:_note_offline_movement(position)
    local saved, reason = f.sync:capture_for_reconnect()
    eq(saved, true, "legacy upload cannot suppress a genuine rewind")
    eq(reason, "captured", "rewind is staged")
    eq(state.pending_upload_position.chapter_offset, position.chapter_offset,
        "current rewind replaces the legacy location")
    eq(f.sync:has_offline_movement(), false,
        "staged rewind clears transient movement")
end)

test("round trip to confirmed local position clears transient movement", function()
    local online = false
    local f = fixture({}, { is_online = function() return online end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    local position = assert(f.sync:capture_local())
    local state = f.values.books.book
    state.last_confirmed_account = "100"
    state.last_confirmed_position = position
    state.last_confirmed_remote_position = position
    f.sync.dirty = true
    f.sync:_note_offline_movement(position)
    local saved, reason = f.sync:capture_for_reconnect()
    eq(saved, false, "confirmed round trip needs no queue")
    eq(reason, "already_synced", "confirmed baseline is the dedupe source")
    eq(state.pending_upload_position, nil, "round trip creates no pending data")
    eq(f.sync:has_offline_movement(), false,
        "confirmed round trip clears transient movement")
    eq(f.sync.dirty, false, "confirmed round trip clears dirty state")
end)

test("returning to confirmed position supersedes a distinct newer pending", function()
    local online = false
    local f = fixture({}, { is_online = function() return online end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    local position_a = assert(f.sync:capture_local())
    local position_b = {
        book_id = "book", percent = 50, chapter_uid = 33,
        chapter_idx = 3, chapter_offset = 100, captured_at = 2,
    }
    local state = f.values.books.book
    state.last_confirmed_account = "100"
    state.last_confirmed_position = position_a
    state.last_confirmed_remote_position = position_a
    assert(f.sync:_save_pending(position_b, "offline_forward"))
    local old_identity = state.pending_upload_id
    f.sync.dirty = true
    f.sync:_note_offline_movement(position_a)
    local saved, reason = f.sync:capture_for_reconnect()
    eq(saved, true, "return position supersedes the distinct pending snapshot")
    eq(reason, "captured", "return position is staged, not deduped")
    eq(state.pending_upload_position.chapter_offset, position_a.chapter_offset,
        "latest local position replaces the older pending position")
    eq(state.pending_upload_id == old_identity, false,
        "superseding position gets a new identity")
    eq(f.sync:has_offline_movement(), false,
        "superseding snapshot clears transient movement")
end)

test("close uses confirmed baseline but never drops a distinct pending", function()
    local online = false
    local f = fixture({}, { is_online = function() return online end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    local position_a = assert(f.sync:capture_local())
    local state = f.values.books.book
    state.last_confirmed_account = "100"
    state.last_confirmed_position = position_a
    state.last_confirmed_remote_position = position_a
    f.sync.dirty = true
    f.sync:on_close_document()
    eq(state.pending_upload_position, nil,
        "closing at confirmed position creates no snapshot")

    f.sync:on_reader_ready()
    f.drain()
    local position_b = {
        book_id = "book", percent = 50, chapter_uid = 33,
        chapter_idx = 3, chapter_offset = 100, captured_at = 2,
    }
    assert(f.sync:_save_pending(position_b, "offline_forward"))
    f.sync.dirty = true
    f.sync:on_close_document()
    eq(state.pending_upload_position.chapter_offset, position_a.chapter_offset,
        "close replaces distinct pending with the latest return position")
end)

test("deferred close upload survives reader generation change", function()
    local callbacks = {}
    local f = fixture({}, {
        run_online = function(_kind, callback)
            callbacks[#callbacks + 1] = callback
            return true
        end,
    })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    f.sync.verified = true
    f.document.page = 40
    f.sync:on_page_update()
    f.sync:on_close_document()
    eq(#callbacks, 1, "close upload is staged")
    callbacks[1]()
    eq(#f.uploads, 1, "close upload completes after document generation changes")
end)

test("offline movement is scoped and clears when its snapshot is staged", function()
    local online = true
    local f = fixture({}, { is_online = function() return online end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 40
    online = false
    f.sync:on_page_update()
    eq(f.sync:has_offline_movement(), true, "offline page turn is observable")
    local saved = f.sync:capture_for_reconnect()
    eq(saved, true, "offline movement is durably staged")
    eq(f.sync:has_offline_movement(), false, "staged movement is no longer transient")
    eq(f.sync:has_pending_for_book("book"), true, "pending lookup is account scoped")
    f.values.account = { user_vid = "other" }
    eq(f.sync:has_pending_for_book("book"), false, "pending lookup rejects another login")
end)

test("live position ACK commits only its exact account and snapshot", function()
    local f = fixture({}, {
        library_db = { accountKey = function() return "account-hash" end },
    })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    local sent = assert(f.sync:capture_local())
    f.sync.dirty = true
    f.sync:_save_pending(sent, "captured_before_ack")
    eq(f.sync:on_live_position_ack("book", sent, "wrong"), false,
        "wrong login cannot commit a baseline")
    f.values.account = {}
    eq(f.sync:on_live_position_ack("book", sent, "account-hash"), false,
        "missing login cannot commit a baseline")
    f.values.account = { user_vid = "100" }
    eq(f.sync:on_live_position_ack("book", sent, "account-hash"), true,
        "matching live ACK commits the baseline")
    eq(f.values.books.book.pending_upload_position, nil,
        "obsolete matching pending snapshot is cleared")
    eq(f.values.books.book.last_confirmed_position.chapter_offset, 150,
        "sent position becomes the common baseline")
    eq(f.sync.dirty, false, "matching live ACK clears the current dirty flag")

    f.document.page = 50
    f.sync:on_page_update()
    eq(f.sync.dirty, true, "later page turn is dirty")
    eq(f.sync:on_live_position_ack("book", sent, "account-hash"), true,
        "late ACK is still recorded")
    eq(f.sync.dirty, true, "late ACK cannot clear a newer local page")
end)

test("account handoff invalidates old choices and delayed uploads", function()
    local callbacks = {}
    local f = fixture({
        bookId = "book", progress = 50, chapterUid = 33,
        chapterIdx = 3, chapterOffset = 100, updateTime = 10,
    }, {
        run_online = function(_kind, callback)
            callbacks[#callbacks + 1] = callback
            return true
        end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#callbacks, 1, "opening pull was staged")
    callbacks[1]()
    f.drain()
    eq(#f.choices, 1, "old account choice is visible")
    local choice = f.choices[1]
    eq(f.sync:on_account_changed("wrong"), false,
        "mismatched handoff is rejected")
    eq(f.sync:on_account_changed("100"), true,
        "old account handoff is accepted")
    f.values.account = { user_vid = "200" }
    eq(choice.keep_local(), false, "old choice cannot upload as new account")
    eq(choice.use_remote(), false, "old choice cannot jump as new account")
    eq(#f.uploads, 0, "old choice made no request")

    f.values.account = { user_vid = "100" }
    f.sync:on_reader_ready()
    f.drain()
    local position = assert(f.sync:capture_local())
    f.sync.verified = true
    eq(f.sync:_upload_snapshot(position, "account_handoff", false), true,
        "old account upload was staged")
    local delayed_upload = callbacks[#callbacks]
    eq(f.sync:on_account_changed("100"), true,
        "upload owner handoff is accepted")
    f.values.account = { user_vid = "200" }
    delayed_upload()
    eq(#f.uploads, 0, "delayed old upload did not use new credentials")
end)

test("account handoff invalidates delayed post-jump verification", function()
    local f = fixture({
        bookId = "book", progress = 50, chapterUid = 33,
        chapterIdx = 3, chapterOffset = 100, updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "cloud choice is available")
    eq(f.choices[1].use_remote(), true, "cloud choice starts the jump")
    eq(f.sync:on_account_changed("100"), true,
        "jump owner handoff is accepted")
    f.values.account = { user_vid = "200" }
    f.drain()
    eq(f.values.books.book.last_confirmed_account, "100",
        "old post-jump callback did not verify the new account")
    eq(f.sync:status().verified, false,
        "new account remains unverified until reader initialization")
end)

test("reconnect capture respects disabled automatic progress upload", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.values.sync.upload_on_close = false
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 40
    f.sync:on_page_update()
    local saved, reason = f.sync:capture_for_reconnect()
    eq(saved, false, "disabled automatic upload does not capture")
    eq(reason, "upload_disabled", "disabled capture reason")
    eq(f.values.books.book.pending_upload_position, nil,
        "disabled automatic upload does not create a queue")
end)

test("remote choice jumps and verifies before reporting", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    f.drain()
    eq(#f.jumps, 1, "one jump")
    eq(f.jumps[1], 0.5, "jump fraction")
    eq(f.jump_contexts[1].book_id, "book", "jump receives reader context")
    eq(f.sync:status().verified, true, "remote choice verifies")
    local position = f.sync:position_for_report("book")
    eq(position.percent, 50, "report sees jumped position")
end)

test("closed-book cloud choice is applied on the next matching open", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.values.books.book.pending_remote_position = {
        book_id = "book",
        percent = 50,
        chapter_uid = 33,
        chapter_offset = 100,
    }
    f.values.books.book.pending_remote_account = "100"
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.jumps, 1, "saved cloud decision jumps once")
    eq(f.jumps[1], 0.5, "saved cloud fraction")
    eq(f.values.books.book.pending_remote_position, nil,
        "successful saved cloud decision is consumed")
end)

test("busy read report is retried with the immutable snapshot", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    local attempts = 0
    local uploaded
    f.sync.upload_position = function(_book_id, position)
        attempts = attempts + 1
        if attempts == 1 then
            return false, { error = "busy", error_kind = "busy" }
        end
        uploaded = position
        return true, { accepted = true }
    end
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].keep_local()
    -- Mutating the live page must not change the already captured retry.
    f.document.page = 75
    f.drain()
    eq(attempts, 2, "busy upload retried")
    eq(uploaded.percent, 25, "retry uses immutable position")
    eq(f.values.books.book.pending_upload_position, nil,
        "retry success clears pending snapshot")
end)

test("suspend captures movement even without a page event", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 40
    f.sync:on_suspend()
    eq(#f.uploads, 1, "suspend uploads captured movement")
    eq(f.uploads[1].percent, 40, "suspend uses current page")
end)

test("single chapter cloud choice waits for target chapter then jumps", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    local current_chapter = chapters[1]
    local requested_chapter
    f.sync.get_file_context = function()
        return 1, current_chapter, false
    end
    f.sync.open_chapter = function(_book, chapter)
        requested_chapter = chapter
        return true
    end
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "chapter conflict requested")
    f.choices[1].use_remote()
    eq(requested_chapter.chapterUid, 22, "target chapter requested")
    eq(f.sync:status().verified, false, "reporting remains gated")
    eq(f.sync:status().state, "switching_chapter", "waiting for open")

    -- Simulate the downloader opening the requested single-chapter EPUB.
    current_chapter = chapters[2]
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "target chapter verifies")
    eq(f.jumps[#f.jumps], 0.5, "target chapter offset applied")
end)

test("cancelling target chapter download clears the pending jump", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync.get_file_context = function()
        return 1, chapters[1], false
    end
    f.sync.open_chapter = function() return true end
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    eq(f.values.books.book.pending_remote_position.chapter_uid, 22,
        "deferred cross-chapter cloud choice persisted pending_remote_position")
    eq(f.sync:cancel_pending_jump("cancelled"), true, "pending cancelled")
    eq(f.values.books.book.pending_remote_position, nil,
        "cancelling target chapter download did not clear persisted pending_remote_position")
    eq(f.sync:status().state, "unverified", "returns to safe state")
    eq(f.sync:status().verified, false, "reporting stays gated")
end)

test("repeated cross-chapter reload failures stop looping and notify jump_failed", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    local reloads = 0
    f.sync.get_file_context = function()
        return 1, chapters[1], false
    end
    f.sync.open_chapter = function()
        reloads = reloads + 1
        return true
    end
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    eq(reloads, 1, "initial chapter switch requested reload once")
    eq(f.values.books.book.pending_remote_position.chapter_uid, 22,
        "pending_remote_position saved for cross-chapter jump")

    -- Simulate reopens that stay on chapter 1 (e.g. missing TOC XPointer).
    for _ = 1, 2 do
        f.sync.pending_jump = nil
        f.sync:on_reader_ready()
        f.drain()
    end
    eq(reloads, 2, "failed cross-chapter jump exceeded bounded reload cap")
    eq(f.values.books.book.pending_remote_position, nil,
        "persisted pending_remote_position was not cleared after repeated jump failure")
    eq(f.values.books.book.last_sync_error, "target_chapter_jump_failed",
        "jump failure error was not persisted")
    local saw_jump_failed = false
    for _, item in ipairs(f.notifications) do
        if item.code == "jump_failed" then saw_jump_failed = true end
    end
    eq(saw_jump_failed, true, "jump_failed notification was not emitted")
    -- Additional reopens no longer trigger reloads.
    for _ = 1, 2 do
        f.sync.pending_jump = nil
        f.sync:on_reader_ready()
        f.drain()
    end
    eq(reloads, 2, "subsequent reopens resumed chapter reload loop")
end)

test("failed cross-chapter jump preserves local dirty page turns made during open delay", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync.get_file_context = function()
        return 1, chapters[1], false
    end
    f.sync.open_chapter = function() return true end
    -- Persist a pending cross-chapter jump already at the reload cap.
    f.values.books.book.pending_remote_account = "100"
    f.values.books.book.pending_remote_position = {
        book_id = "book",
        chapter_uid = 22,
        chapter_idx = 2,
        chapter_offset = 150,
        percent = 25,
    }
    f.values.books.book.pending_remote_attempts = 1
    f.document.page = 25
    f.sync:on_reader_ready()
    -- Within the 0.6s open delay, the user turns to page 32.
    f.document.page = 32
    f.sync:on_page_update()
    eq(f.sync:status().dirty, true, "page turn before open delay sets dirty")

    -- Open delay fires, detects jump retry cap, and calls fail_pending_jump.
    f.drain()
    eq(f.sync:status().dirty, true,
        "fail_pending_jump cleared dirty flag from user page turn")
    eq(f.values.books.book.pending_remote_position, nil,
        "expired pending_remote_position was cleared")

    -- Closing offline must still preserve page 32 in pending_upload_position.
    f.sync.is_online = function() return false end
    f.sync:on_close_document()
    eq(f.values.books.book.pending_upload_position ~= nil
        and f.values.books.book.pending_upload_position.chapter_offset, 32,
        "page turn made before jump failure was lost on offline close")
end)

test("cancelling or failing async cross-chapter download restores dirty page turn", function()
    for _, reason in ipairs({
        "target_chapter_download_cancelled",
        "target_chapter_download_unavailable",
        "download_failed",
    }) do
        local f = fixture({
            bookId = "book",
            progress = 75,
            chapterUid = 22,
            chapterIdx = 2,
            chapterOffset = 150,
            updateTime = 10,
        })
        f.sync.get_file_context = function()
            return 1, chapters[1], false
        end
        f.sync.open_chapter = function() return true end
        f.values.books.book.pending_remote_account = "100"
        f.values.books.book.pending_remote_position = {
            book_id = "book",
            chapter_uid = 22,
            chapter_idx = 2,
            chapter_offset = 150,
            percent = 75,
        }
        f.values.books.book.pending_remote_attempts = 0
        f.document.page = 25
        f.sync:on_reader_ready()
        -- User turns to page 32 inside the 0.6s open delay before open_chapter runs.
        f.document.page = 32
        f.sync:on_page_update()
        f.drain()
        eq(f.sync:status().state, "switching_chapter",
            "pending jump did not start chapter switch (" .. reason .. ")")
        -- Async download is cancelled, busy, or fails.
        eq(f.sync:cancel_pending_jump(reason), true,
            "cancel_pending_jump failed for " .. reason)
        eq(f.sync:status().dirty, true,
            "cancel_pending_jump did not restore dirty for " .. reason)
        f.sync.is_online = function() return false end
        f.sync:on_close_document()
        eq(f.values.books.book.pending_upload_position ~= nil
            and f.values.books.book.pending_upload_position.chapter_offset, 32,
            "page 32 lost after async cross-chapter cancel: " .. reason)
    end
end)

test("automatic hooks stay disabled when flags are absent", function()
    local f = fixture({
        bookId = "book",
        progress = 75,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 300,
        updateTime = 10,
    })
    f.values.sync = {}
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().state, "unverified", "open does not pull by default")
    eq(#f.choices, 0, "open does not prompt by default")

    f.sync.verified = true
    f.sync.dirty = true
    f.sync:on_close_document()
    eq(#f.uploads, 0, "close does not upload by default")
end)

test("manual sync refreshes a missing catalog inside the online task", function()
    local available_chapters
    local refresh_count = 0
    local online_count = 0
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    }, {
        get_chapters = function() return available_chapters end,
        refresh_catalog = function(book_id)
            eq(book_id, "book", "refresh receives current book")
            refresh_count = refresh_count + 1
            available_chapters = chapters
            return chapters
        end,
        run_online = function(_kind, callback)
            online_count = online_count + 1
            callback()
            return true
        end,
    })
    eq(f.sync:sync_now(), true, "manual sync starts")
    eq(refresh_count, 1, "catalog refreshed once")
    eq(online_count, 1, "catalog and progress share one online task")
    eq(f.sync:status().verified, true, "refreshed catalog completes sync")
    eq(#f.notifications, 1, "aligned manual sync notifies once")
    eq(f.notifications[1].code, "already_synced", "sync result notified")
end)

test("automatic open never refreshes a missing catalog", function()
    local refresh_count = 0
    local f = fixture({}, {
        get_chapters = function() return nil end,
        refresh_catalog = function()
            refresh_count = refresh_count + 1
            return chapters
        end,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(refresh_count, 0, "automatic path stays offline")
    eq(f.sync:status().state, "unsafe", "missing catalog degrades safely")
end)

test("offline manual catalog refresh reports offline instead of raw reason", function()
    local refresh_count = 0
    local f = fixture({}, {
        get_chapters = function() return nil end,
        refresh_catalog = function()
            refresh_count = refresh_count + 1
            return chapters
        end,
        is_online = function() return false end,
    })
    eq(f.sync:sync_now(), false, "offline sync does not start")
    eq(refresh_count, 0, "offline path does not refresh")
    eq(#f.notifications, 1, "offline failure notifies once")
    eq(f.notifications[1].code, "offline", "offline message is explicit")
end)

test("offline automatic pull schedules a delayed retry", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    f.sync:on_reader_ready()
    -- Wi-Fi is usually still settling when the open delay expires.
    f.step()
    eq(f.sync:status().state, "offline", "automatic pull records offline")
    eq(#f.queue, 1, "offline automatic pull queues one retry")
    eq(f.queue[1].delay, PULL_RETRY_DELAY_SECONDS, "retry waits for the link")
    eq(#f.notifications, 0, "automatic retry stays silent")
end)

test("automatic pull retries stop at the attempt limit", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "first retry queued")
    f.step()
    eq(#f.queue, 1, "second retry queued")
    f.step()
    eq(#f.queue, 1, "third retry queued")
    f.step()
    eq(#f.queue, 0, "retries stop at the limit")
    eq(f.sync:status().verified, false, "exhausted retries stay gated")
end)

test("offline manual sync never schedules a retry", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    eq(f.sync:sync_now(), false, "offline manual sync does not start")
    eq(#f.queue, 0, "manual path leaves the queue empty")
    eq(#f.notifications, 1, "manual offline notifies once")
    eq(f.notifications[1].code, "offline", "offline message is explicit")
end)

test("retries queued for a closed book never pull again", function()
    local online_checks = 0
    local f = fixture({}, {
        is_online = function()
            online_checks = online_checks + 1
            return false
        end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "retry queued for the open book")
    f.sync:on_close_document()
    f.step()
    eq(online_checks, 1, "stale retry never reaches the offline check")
    eq(#f.queue, 0, "stale retry does not queue another attempt")
end)

test("a queued retry verifies once the link comes back", function()
    local online = false
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    }, {
        is_online = function() return online end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(f.sync:status().verified, false, "offline open leaves the gate closed")
    online = true
    f.drain()
    eq(f.sync:status().verified, true, "retry verifies the reporting gate")
    eq(#f.choices, 0, "no conflict dialog")
    eq(#f.notifications, 0, "automatic retry stays silent")
    local position, reason = f.sync:position_for_report("book")
    eq(reason, nil, "no gate reason")
    eq(position.chapter_uid, 22, "live chapter")
end)

test("automatic pull retries when the online task cannot start", function()
    local run_options
    local f = fixture({}, {
        is_online = function() return true end,
        run_online = function(_kind, _callback, options)
            run_options = options
            return false
        end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(f.sync:status().state, "offline", "failed online task records offline")
    eq(#f.queue, 1, "failed automatic online task queues one retry")
    eq(f.queue[1].delay, PULL_RETRY_DELAY_SECONDS, "retry remains delayed")
    eq(run_options.silent_offline, true, "automatic preflight stays silent")
    eq(#f.notifications, 0, "automatic start failure does not notify")
end)

test("queued automatic retry does not duplicate a manual conflict", function()
    local online = false
    local f = fixture({
        bookId = "book",
        progress = 80,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 500,
        updateTime = 10,
    }, {
        is_online = function() return online end,
    })
    f.sync:on_reader_ready()
    f.step()
    online = true
    f.sync:sync_now()
    eq(#f.choices, 1, "manual sync opens one conflict")
    f.drain()
    eq(#f.choices, 1, "stale automatic retry does not reopen conflict")
    eq(#f.queue, 0, "stale retry and completion wake chains end")
end)

test("a fresh automatic pull replaces an older retry chain", function()
    local now = 0
    local f = fixture({}, {
        is_online = function() return false end,
        now = function() return now end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "open queues the first retry chain")
    f.sync:on_suspend()
    now = 5 * 60
    f.sync:on_resume()
    eq(#f.queue, 2, "resume queues its replacement chain")
    f.step()
    eq(#f.queue, 1, "stale chain does not schedule another retry")
    f.step()
    eq(#f.queue, 1, "replacement chain remains active")
end)

test("incremental aggregate recalculates chapter and local fraction", function()
    local chapter_index = 1
    local fractions = { 0.5, 0.5 }
    local f = fixture({}, {
        get_file_context = function()
            local chapter = chapters[chapter_index]
            return chapter_index, chapter, false, {
                incremental = true,
                chapter_fraction = fractions[chapter_index],
            }
        end,
    })
    local first = assert(f.sync:capture_local())
    eq(first.chapter_uid, 11, "first aggregate chapter")
    eq(first.chapter_offset, 50, "first aggregate chapter offset")
    chapter_index = 2
    local second = assert(f.sync:capture_local())
    eq(second.chapter_uid, 22, "same-path chapter context refreshed")
    eq(second.chapter_offset, 150, "second aggregate chapter offset")
end)

print(string.format(
    "progress_sync_spec: %d checks, %d failure(s)", checks, failures))
os.exit(failures == 0 and 0 or 1)
