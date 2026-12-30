package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function()
    return { open = helper.connect }
end

local LibraryDB = require("weread.lib.library_db")
local SyncStatus = require("weread.lib.sync_status")

local unique = os.tmpname()
os.remove(unique)
local values = { account = {}, books = {} }
local book_reads = 0
local settings = {
    data_dir = "/tmp",
    get = function(_self, key, default)
        if key == "books" then book_reads = book_reads + 1 end
        local value = values[key]
        return value == nil and default or value
    end,
}
local db = LibraryDB:new(settings)
local plugin = { settings = settings, library_db = db }

local second_settings = {
    data_dir = settings.data_dir,
    get = settings.get,
}
local second_db = LibraryDB:new(second_settings)
local second_plugin = { settings = second_settings, library_db = second_db }

local signed_out = SyncStatus.get(plugin)
assert(signed_out.state == "signed_out" and not signed_out.signed_in
    and not signed_out.available, "signed-out state was not explicit")

values.account = { user_vid = unique .. "-alice" }
local alice_path = db:databasePath()
assert(SyncStatus.get(second_plugin).state == "idle",
    "FileManager-side initial cache was not primed")
assert(book_reads == 1, "initial status did not cache the progress summary")
assert(db:enqueueReadTime("book-a", 480, {}))
local cross_host = SyncStatus.get(second_plugin)
assert(cross_host.pending_seconds == 480,
    "Reader-side enqueue did not invalidate FileManager-side cached status")
assert(book_reads == 1, "reading-time enqueue reloaded every book")
local annotations = {}
local changed = {}
for i = 1, 2 do
    annotations[i] = {
        id = "note-" .. i, page = "p" .. i, text = "mark " .. i,
        drawer = "lighten",
        _weread_upload = { bookId = "book-a", chapterUid = 1, range = "1-2" },
    }
    changed["ko:note-" .. i] = true
end
assert(db:putLocalAnnotationSnapshot("book-a", "/books/a.epub", annotations, {
    changed = changed,
}))
assert(SyncStatus.get(plugin).pending_annotations == 2
    and book_reads == 1, "annotation enqueue reloaded every book")
values.books = {
    ["book-a"] = {
        title = "Alpha",
        pending_upload_account = values.account.user_vid,
        pending_upload_position = { percent = 45 },
    },
}
SyncStatus.invalidateProgress(settings)
local pending = SyncStatus.get(plugin)
assert(pending.state == "pending" and pending.pending_seconds == 480
    and pending.pending_annotations == 2 and pending.pending_progress == 1,
    "combined pending counts were incomplete")
assert(book_reads == 2, "progress invalidation did not perform exactly one rescan")
local groups = SyncStatus.reviewBooks(plugin, pending)
assert(#groups == 1 and groups[1].title == "Alpha" and groups[1].seconds == 480
    and groups[1].segments == 16 and groups[1].annotations == 2 and groups[1].progress)
assert(db:saveManualSyncResult("service_unreachable", 1000)
    and second_db:lastManualSyncResult().reason == "service_unreachable")
assert(db:saveManualSyncResult("authentication_required", 1000)
    and second_db:lastManualSyncResult().reason == "authentication_required"
    and second_db:lastManualSyncResult().at == 1000)
assert(not db:saveManualSyncResult("credentials in a raw response", 1001))

values.books["book-a"].pending_upload_blocked = true
SyncStatus.invalidate(settings)
local conflict = SyncStatus.get(plugin)
assert(conflict.state == "conflict" and conflict.conflict_count == 1
    and conflict.conflicts[1].title == "Alpha",
    "progress conflict did not take display priority")

local time = assert(db:claimReadTime("spec"))
assert(db:quarantineReadTime(time, "ambiguous"))
values.books["book-a"] = nil
SyncStatus.invalidate(settings)
local unknown = SyncStatus.get(plugin)
assert(unknown.state == "pending" and unknown.unknown_seconds == 30
    and unknown.pending_seconds == 450 and unknown.review_time_count == 1,
    "ambiguous server write hid the still-actionable queue")

values.account = { user_vid = unique .. "-bob" }
values.books = {}
SyncStatus.invalidate(settings)
local bob_path = db:databasePath()
assert(db:enqueueReadTime("book-b", 60, {}))
local first = assert(db:claimReadTime("spec"))
local forged = {}
for key, value in pairs(first) do forged[key] = value end
forged.claim_token = "wrong-token"
assert(not db:ackReadTime(forged) and db:readTimeStatus().pending == 60,
    "conditional reading-time ACK reported a non-existent affected row")
assert(db:readTimeReceipts().count == 0,
    "failed acknowledgement created a receipt")
assert(db:ackReadTime(first))
local first_receipt = db:readTimeReceipts()
assert(first_receipt.count == 1 and first_receipt.seconds == 30
    and first_receipt.last_time, "first confirmed report was not persisted")
local reads_before_partial_ack = book_reads
assert(not SyncStatus.noteAck(plugin, 1234),
    "one item acknowledgement marked an unfinished batch complete")
assert(book_reads == reads_before_partial_ack,
    "partial reading-time ACK rescanned every book")
assert(SyncStatus.get(plugin).last_confirmed_at == nil,
    "unfinished batch exposed a success timestamp")
local second = assert(db:claimReadTime("spec"))
assert(db:ackReadTime(second))
local receipts = db:readTimeReceipts()
assert(receipts.count == 2 and receipts.seconds == 60
    and receipts.last_time >= first_receipt.last_time,
    "account-local report receipts were incomplete")
assert(SyncStatus.noteAck(plugin, 1235), "complete acknowledged batch was not recorded")
assert(book_reads == reads_before_partial_ack + 1,
    "final ACK did not perform exactly one necessary progress rescan")
local synced = SyncStatus.get(plugin)
assert(synced.state == "synced" and synced.last_confirmed_at == 1235,
    "confirmed timestamp was not persisted")
assert(book_reads == reads_before_partial_ack + 1,
    "display refresh after final ACK rescanned every book")

local one_mark = {{
    id = "claim-check", page = "p", text = "mark", drawer = "lighten",
    _weread_upload = { bookId = "book-b", chapterUid = 1, range = "1-2" },
}}
assert(db:putLocalAnnotationSnapshot("book-b", "/books/b.epub", one_mark, {
    changed = { ["ko:claim-check"] = true },
}))
local annotation_claim = assert(db:claimLocalAnnotationWork("spec"))
local wrong_claim = {}
for key, value in pairs(annotation_claim) do wrong_claim[key] = value end
wrong_claim.claim_token = "wrong-token"
assert(not db:updateLocalAnnotationWork(wrong_claim, { sync_state = "synced" }),
    "conditional annotation ACK reported a non-existent affected row")
assert(db:localAnnotationStatus().inflight == 1,
    "failed annotation ACK changed the claimed row")
assert(db:updateLocalAnnotationWork(annotation_claim, { sync_state = "synced" }),
    "matching annotation claim was not updated")

values.account = {}
SyncStatus.invalidateAccount(settings)
assert(SyncStatus.get(plugin).state == "signed_out",
    "account reset left the mounted status on the previous account")
values.account = { user_vid = unique .. "-alice" }
SyncStatus.invalidateAccount(settings)
assert(SyncStatus.get(plugin).last_confirmed_at == nil,
    "confirmed timestamp leaked into another account")
values.account = { user_vid = unique .. "-bob" }
SyncStatus.invalidate(settings)
assert(SyncStatus.get(plugin).last_confirmed_at == 1235,
    "confirmed timestamp did not survive an account switch")
SyncStatus.invalidate(second_settings)
assert(SyncStatus.get(second_plugin).last_confirmed_at == 1235,
    "second host instance did not reload the account confirmation")

local storage_ready = false
local recovering_plugin = {
    settings = {
        data_dir = "/broken",
        get = settings.get,
    },
    library_db = { accountKey = function() return "broken" end,
        offlineStatus = function() return { available = storage_ready } end },
}
local unavailable = SyncStatus.get(recovering_plugin)
assert(unavailable.state == "unavailable" and unavailable.signed_in,
    "storage failure was confused with signed-out state")
storage_ready = true
assert(SyncStatus.get(recovering_plugin).state == "idle",
    "a temporary SQLite lock was cached after storage became readable")

local function fixed_settings(user_vid)
    local own = { account = { user_vid = user_vid }, books = {} }
    return {
        data_dir = "/tmp",
        get = function(_self, key, default)
            local value = own[key]
            return value == nil and default or value
        end,
    }
end
local stale_settings = fixed_settings(unique .. "-stale-reader")
local current_settings = fixed_settings(unique .. "-current-filemanager")
local stale_db = LibraryDB:new(stale_settings)
local current_db = LibraryDB:new(current_settings)
local stale_path, current_path = stale_db:databasePath(), current_db:databasePath()
assert(current_db:enqueueReadTime("current", 30, {}))
assert(SyncStatus.noteAck({ settings = stale_settings, library_db = stale_db }, 9999))
local current_status = SyncStatus.get({
    settings = current_settings, library_db = current_db,
})
assert(current_status.state == "pending" and current_status.last_confirmed_at == nil,
    "late acknowledgement from an old account replaced the active account status")

local review_settings = fixed_settings(unique .. "-review")
local review_db = LibraryDB:new(review_settings)
local review_path = review_db:databasePath()
local queued_ok, exact_id = review_db:enqueueReadTime("short-book", 14, {})
assert(queued_ok and exact_id, "short reading time did not return its durable id")
local exact = assert(review_db:claimReadTime("review", exact_id))
assert(exact.id == exact_id and exact.elapsed_seconds == 14,
    "exact online claim selected another queue item")
assert(review_db:rejectReadTime(exact,
    "server_rejected; response_body={token=secret}"))
local rejected = review_db:offlineStatus()
assert(rejected.rejected_seconds == 14 and rejected.pending_seconds == 0
    and #rejected.review_records == 1
    and not rejected.review_records[1].reason:find("response_body", 1, true),
    "explicit rejection was blocking or persisted a raw response")
assert(review_db:readTimeReceipts().count == 0,
    "rejected reading time was counted as confirmed")
local shown = rejected.review_records[1]
local review_materializations = 0
local original_list_review = review_db.listReadTimeReview
review_db.listReadTimeReview = function(self)
    review_materializations = review_materializations + 1
    return original_list_review(self)
end
local review_plugin = { settings = review_settings, library_db = review_db }
SyncStatus.invalidate(review_settings)
local compact_review = SyncStatus.get(review_plugin)
assert(compact_review.review_time_count == 1 and review_materializations == 0,
    "homepage status materialized every held reading-time record")
local on_demand_review = SyncStatus.reviewRecords(review_plugin, compact_review)
assert(#on_demand_review == 1 and on_demand_review[1].book_id == "short-book"
    and on_demand_review[1].database_path == review_path
    and review_materializations == 1,
    "review records were not materialized exactly when the detail view requested them")
local wrong_review_status = {}
for key, value in pairs(compact_review) do wrong_review_status[key] = value end
wrong_review_status.account_key = "another-account"
assert(#SyncStatus.reviewRecords(review_plugin, wrong_review_status) == 0
    and review_materializations == 1,
    "a stale account status materialized another account's review records")
assert(not db:retryReadTimeReview(shown) and not db:dismissReadTimeReview(shown), "stale login can edit another account")
assert(review_db:retryReadTimeReview(shown))
local retried = assert(review_db:claimReadTime("review", exact_id))
assert(review_db:quarantineReadTime(retried, "lost_reply"))
assert(review_db:offlineStatus().unknown_seconds == 14,
    "explicit retry did not retain ambiguous outcome for review")
assert(not review_db:dismissReadTimeReview(shown), "stale rejected dialog dismissed an unknown row")
assert(review_db:dismissReadTimeReview(review_db:listReadTimeReview()[1])
    and #review_db:listReadTimeReview() == 0,
    "mark handled did not remove exactly the reviewed row")

local _, live_id = review_db:enqueueReadTime("live", 60, {}, {max_chunk_seconds=60})
local reserved = assert(review_db:claimReadTime("reader", live_id))
assert(reserved.elapsed_seconds == 60 and review_db:releaseReadTimeClaim(reserved))
local half = assert(review_db:claimReadTime("replay"))
assert(half.elapsed_seconds == 30 and review_db:ackReadTime(half))
assert(review_db:offlineStatus().pending_seconds == 30)
local other = assert(review_db:claimReadTime("replay"))
assert(other.elapsed_seconds == 30 and review_db:ackReadTime(other))

-- A status read from another KOReader host can overlap a receipt transaction.
-- It must see the last commit, even while a writer holds the WAL write lock.
local writer = assert(review_db:open())
writer:exec("BEGIN IMMEDIATE")
writer:exec("UPDATE sync_status_meta SET value=99999 WHERE name='read_time_receipt_seconds'")
assert(LibraryDB:new(review_settings):readTimeReceipts().seconds == 60)
writer:exec("ROLLBACK")
writer:close()

local order_settings = fixed_settings(unique .. "-review-order")
local order_db = LibraryDB:new(order_settings)
local order_path = order_db:databasePath()
local _, first_order_id = order_db:enqueueReadTime("first", 11, {})
local _, second_order_id = order_db:enqueueReadTime("second", 12, {})
assert(order_db:quarantineReadTime(assert(order_db:claimReadTime("order", first_order_id)), "first"))
assert(order_db:quarantineReadTime(assert(order_db:claimReadTime("order", second_order_id)), "second"))
local order_plugin = { settings = order_settings, library_db = order_db }
local ordered = SyncStatus.reviewRecords(order_plugin, SyncStatus.get(order_plugin))
assert(#ordered == 2 and ordered[1].id == first_order_id and ordered[2].id == second_order_id
    and ordered[1].database_path == order_path and ordered[2].database_path == order_path,
    "lazy review detail changed queue order or discarded database ownership")

-- The mounted homepage status must cache only its compact summary. Real book
-- records can contain chapter/article payloads large enough to dominate a
-- 512 MiB Kindle, and the status cache must not keep an obsolete books table
-- alive after its owner replaces that table.
local heavy_values = {
    account = { user_vid = unique .. "-heavy" },
    books = {},
}
heavy_values.books.heavy = { title = "Heavy", mp_articles = { string.rep("x", 512 * 1024) } }
local weak_heavy = setmetatable({ heavy_values.books.heavy }, { __mode = "v" })
local heavy_settings = {
    data_dir = "/heavy",
    cache_dir = "/tmp/heavy",
    get = function(_self, key, default)
        local value = heavy_values[key]
        return value == nil and default or value
    end,
}
local heavy_plugin = {
    settings = heavy_settings,
    library_db = {
        accountKey = function() return "heavy" end,
        offlineStatus = function() return { available = true, annotations = {} } end,
    },
}
assert(SyncStatus.get(heavy_plugin).state == "idle")

-- Rejected annotations surface as review status for user inspection and
-- populate SyncStatus.reviewBooks with the owning book, reason and excerpt.
local rejected_ann_plugin = {
    settings = heavy_settings,
    library_db = {
        accountKey = function() return "heavy-rejected" end,
        offlineStatus = function()
            return { available = true, annotations = { rejected = 2 } }
        end,
        listPendingSyncBooks = function() return {} end,
        listAnnotationReview = function()
            return {
                {
                    local_id = "ko:r1", book_id = "book-rej", sync_state = "rejected",
                    reason = "rejected", text = "Highlighted excerpt", note = "My note",
                },
            }
        end,
    },
}
SyncStatus.invalidate(heavy_settings)
local rejected_ann_status = SyncStatus.get(rejected_ann_plugin)
assert(rejected_ann_status.state == "review"
    and rejected_ann_status.rejected_annotations == 2,
    "rejected annotations did not surface as review status")
local rejected_books = SyncStatus.reviewBooks(rejected_ann_plugin, rejected_ann_status)
assert(#rejected_books == 1 and rejected_books[1].book_id == "book-rej"
    and #rejected_books[1].review_annotations == 1
    and rejected_books[1].review_annotations[1].note == "My note",
    "rejected annotations did not appear in SyncStatus.reviewBooks")
SyncStatus.invalidate(heavy_settings)
assert(SyncStatus.get(heavy_plugin).state == "idle")
heavy_values.books = {}
collectgarbage("collect")
collectgarbage("collect")
assert(weak_heavy[1] == nil, "homepage status cache retained an obsolete heavyweight book record")
SyncStatus.invalidateAccount(heavy_settings)

for _, path in ipairs({ alice_path, bob_path, stale_path, current_path, review_path, order_path }) do
    os.remove(path)
    os.remove(path .. "-wal")
    os.remove(path .. "-shm")
end
helper.cleanup()
print("sync_status_spec: combined queues, conflicts, unknowns, account isolation and acknowledgements passed")
