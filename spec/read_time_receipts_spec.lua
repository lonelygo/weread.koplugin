package.path = "./?.lua;./?/init.lua;" .. package.path
local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function() return { open = helper.connect } end
local LibraryDB = require("weread.lib.library_db")
local unique = os.tmpname()
os.remove(unique)
local account = unique .. "-a"
local settings = {
    data_dir = "/tmp",
    get = function(_, key, default)
        if key == "account" then return { user_vid = account } end
        return default
    end,
}
local db = LibraryDB:new(settings)
local paths = { db:databasePath() }
-- 15:59:50 UTC on Nov 30: a reading segment queued just before midnight in China.
local before_midnight = 1796054390
assert(db:enqueueOfflineReadTime("flight-book", 20, {}))
local handle = assert(db:open())
local original_day = handle:prepare("UPDATE read_time_outbox SET created_at=?, capture_segments=''")
original_day:reset():bind(before_midnight):step()
original_day:close()
handle:exec("DROP TABLE read_time_receipt_days")
handle:exec("INSERT INTO sync_status_meta (name,value) VALUES ('read_time_receipt_seconds',500)")
handle:exec("PRAGMA user_version=2")
handle:close()
assert(#db:readingTimeReceiptDays(0) == 0, "migration invented receipt dates for legacy totals")
assert(db:readTimeReceipts().seconds == 500 and db:readTimeStatus().pending == 20)

local clock = before_midnight + 30
local replay = assert(db:claimReadTime("flight"))
account = unique .. "-b"
paths[#paths + 1] = db:databasePath()
assert(not db:ackReadTime(replay) and #db:readingTimeReceiptDays(0) == 0)
account = unique .. "-a"
assert(db:ackReadTime(replay, clock) and not db:ackReadTime(replay, clock), "ACK must apply exactly once")
local _, id = db:stageOnlineReadTime("another-book", 30, {}, 30, true)
local live = assert(db:claimReadTime("reader", assert(id)))

-- Fail the new receipt insert after deleting the claim. The original row and
-- lifetime counters must survive until both updates can commit together.
handle = assert(db:open())
handle:exec([[CREATE TRIGGER fail_receipt BEFORE INSERT ON read_time_receipt_days
    BEGIN SELECT RAISE(ABORT,'fixture'); END]])
handle:close()
assert(not db:ackReadTime(live, clock) and db:readTimeReceipts().seconds == 520)
handle = assert(db:open())
handle:exec("DROP TRIGGER fail_receipt")
handle:close()
assert(db:ackReadTime(live, clock))
local days = db:readingTimeReceiptDays(before_midnight)
assert(#days == 1 and days[1].day == "2026-12-01"
    and days[1].online_seconds == 30 and days[1].replay_seconds == 20)
local capture_days = db:readingTimeReceiptDays(before_midnight, "captured", before_midnight)
assert(#capture_days == 1 and capture_days[1].day == "2026-11-30"
    and capture_days[1].replay_seconds == 20,
    "the Nov 30 capture disappeared when the Dec 1 receipt is outside the displayed week")
local received_before_midnight = db:readingTimeReceiptDays(before_midnight, "received", before_midnight)
assert(#received_before_midnight == 0, "received-day filter counted a later receipt")
assert(db:readTimeReceipts().seconds == 550)
handle = assert(db:open())
local stmt = handle:prepare("SELECT captured_day FROM read_time_receipt_days WHERE book_id='flight-book'")
assert(stmt:reset():step()[1] == "2026-11-30", "late receipt lost the original capture date")
stmt:close()
handle:close()
for _, path in ipairs(paths) do
    for _, suffix in ipairs({ "", "-wal", "-shm" }) do os.remove(path .. suffix) end
end
helper.cleanup()
print("read_time_receipts_spec: v2 migration, UTC+8 midnight, atomic ACK and login isolation passed")
