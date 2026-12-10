package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function() return { open = helper.connect } end
local LibraryDB = require("weread.lib.library_db")

local unique = os.tmpname()
os.remove(unique)
local account = { user_vid = unique .. "-review-page" }
local settings = {
    data_dir = "/tmp",
    get = function() return account end,
}
local db = LibraryDB:new(settings)
local initial_vid = account.user_vid
local crypto = require("weread.lib.crypto")
local hash = crypto.sha256_hex
local hashes = 0
crypto.sha256_hex = function(input)
    hashes = hashes + 1
    return hash(input)
end
local initial_key = db:accountKey()
assert(db:accountKey() == initial_key and hashes == 1,
    "an unchanged login recomputed its digest for every review operation")
account.user_vid = nil
assert(db:accountKey() == nil, "signed-out review reused a previous account")
account.user_vid = initial_vid .. "-new"
assert(db:accountKey() ~= initial_key, "mutating the account table reused the old digest")
account.user_vid = initial_vid
assert(db:accountKey() == initial_key)
crypto.sha256_hex = hash
local path = db:databasePath()
local connection = assert(db:open())
connection:exec("BEGIN")
local insert = connection:prepare([[
    INSERT INTO read_time_outbox
        (book_id, elapsed_seconds, created_at, state, last_error)
    VALUES (?, ?, ?, ?, ?)
]])
for index = 1, 1205 do
    insert:reset():bind("book-" .. tostring(index), 30 + index % 10,
        1700000000 + index, index % 2 == 0 and "unknown" or "rejected",
        index % 2 == 0 and "timeout" or "server_rejected"):step()
end
insert:close()
connection:exec("COMMIT")
connection:close()

local first, position, total = db:readTimeReviewPage(nil, "first")
assert(first and first.id == 1 and first.book_id == "book-1"
    and position == 1 and total == 1205,
    "large review queue did not return only its first ordered record")
local middle, middle_position, middle_total = db:readTimeReviewPage(700, "exact")
assert(middle and middle.id == 700 and middle_position == 700 and middle_total == 1205)
local previous = db:readTimeReviewPage(700, "previous")
local next_record = db:readTimeReviewPage(700, "next")
assert(previous and previous.id == 699 and next_record and next_record.id == 701,
    "cursor navigation changed review order")
assert(not db:readTimeReviewPage(1, "previous")
    and not db:readTimeReviewPage(1205, "next"),
    "review cursor crossed a queue boundary")

assert(db:dismissReadTimeReview(middle), "current record could not be removed")
local after_delete, after_position, after_total = db:readTimeReviewPage(700, "next")
assert(after_delete and after_delete.id == 701
    and after_position == 700 and after_total == 1204,
    "deleting the current row skipped its successor or kept the old position")

connection = assert(db:open())
connection:exec([[
    INSERT INTO read_time_outbox
        (book_id, elapsed_seconds, created_at, state, last_error)
    VALUES ('concurrent', 31, 1800000000, 'unknown', 'timeout')
]])
connection:close()
local concurrent, concurrent_position, concurrent_total = db:readTimeReviewPage(1205, "next")
assert(concurrent and concurrent.id == 1206
    and concurrent_position == 1205 and concurrent_total == 1205,
    "a concurrently appended review row was hidden from cursor navigation")

local stale = assert(db:readTimeReviewPage(701, "exact"))
connection = assert(db:open())
connection:exec("UPDATE read_time_outbox SET state='pending' WHERE id=701")
connection:close()
assert(not db:dismissReadTimeReview(stale),
    "stale review state deleted a row changed by another coordinator")

account = { user_vid = unique .. "-other-account" }
assert(not db:readTimeReviewPage(nil, "first")
    and not db:retryReadTimeReview(first),
    "review cursor or mutation crossed an account database")
account = { user_vid = unique .. "-review-page" }
local restored = assert(db:readTimeReviewPage(1, "exact"))
assert(restored.database_path == path and restored.reason == "server_rejected",
    "review page discarded ownership or sanitized reason")

local other_path
account = { user_vid = unique .. "-other-account" }
other_path = db:databasePath()
for _, file in ipairs({ path, other_path }) do
    os.remove(file); os.remove(file .. "-wal"); os.remove(file .. "-shm")
end
helper.cleanup()
print("read_time_review_page_spec: 1205-row cursor, deletion, concurrency and account isolation passed")
