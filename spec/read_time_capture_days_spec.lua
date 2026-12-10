package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function()
    return { open = helper.connect }
end

local LibraryDB = require("weread.lib.library_db")
local unique = os.tmpname()
os.remove(unique)
local account = { user_vid = unique .. "-capture-days" }
local settings = {
    data_dir = "/tmp",
    get = function(_self, key, default)
        if key == "account" then return account end
        if key == "read_report" then
            return { enabled = true, mode = "auto", interval_seconds = 30 }
        end
        return default
    end,
    is_cookie_configured = function() return true end,
}
local db = LibraryDB:new(settings)
local paths = { db:databasePath() }
-- 2026-11-30 23:59:50 in China.
local before_midnight = 1796054390
local midnight = before_midnight + 10

-- A short morning session can share a wire chunk with the afternoon one.
-- Reopening the database must preserve the gap as well as the date.
assert(db:stageOnlineReadTime("apart", 10, {}, 30, false, false, midnight + 3600))
local _, apart_id = db:stageOnlineReadTime("apart", 20, {}, 30, true, false, midnight + 36000)
local separate = assert(LibraryDB:new(settings):claimReadTime("reader", apart_id))
local intervals = require("json").decode(separate.capture_segments)
assert(#intervals == 2 and intervals[1].captured_at == midnight + 3600
    and intervals[1].seconds == 10 and intervals[2].captured_at == midnight + 36000
    and intervals[2].seconds == 20, "two sessions separated by hours became one continuous span")
assert(db:ackReadTime(separate, midnight + 36020))
local captured_days = assert(db:readingTimeRecordedDays(midnight, midnight))
assert(captured_days["2026-12-01"] == 30, "confirming an upload erased measured reading time")
-- A new account starts with no reconstructed history. Measured intervals
-- survive dismissal/receipts and do not multiply on a retry or a tail flush.
local separate_account = account
account = { user_vid = unique .. "-recorded" }
paths[#paths + 1] = db:databasePath()
assert(next(db:readingTimeRecordedDays(before_midnight, midnight)) == nil)
assert(db:enqueueOfflineReadTime("fixture", 40, {}, before_midnight))
assert(db:enqueueOfflineReadTime("fixture", 20, {}, midnight + 30))
assert(db:stageOnlineReadTime("fixture", 6, {}, 30, false, false, midnight + 3600))
assert(db:stageOnlineReadTime("fixture", 0, {}, 30, true, true, midnight + 3606))
local recorded = assert(LibraryDB:new(settings):readingTimeRecordedDays(before_midnight, midnight))
assert(recorded["2026-11-30"] == 10 and recorded["2026-12-01"] == 56)
local measured_db = assert(db:open())
local ranges = measured_db:prepare([[
    SELECT started_at, ended_at FROM read_time_intervals ORDER BY started_at
]])
for _, expected in ipairs({
        {before_midnight, midnight}, {midnight, midnight + 50}, {midnight + 3600, midnight + 3606}}) do
    local range = ranges:step()
    assert(tonumber(range[1]) == expected[1] and tonumber(range[2]) == expected[2])
end
assert(not ranges:step(), "a continuous reading session grew a row for each tick")
ranges:close()
measured_db:exec([[CREATE TRIGGER refuse_outbox BEFORE INSERT ON read_time_outbox
    BEGIN SELECT RAISE(ABORT, 'fixture'); END]])
measured_db:close()
assert(not db:enqueueOfflineReadTime("fixture", 30, {}, midnight + 3606))
assert(db:readingTimeRecordedDays(midnight, midnight)["2026-12-01"] == 56,
    "a failed queue write kept a partial reading interval")
account = separate_account

-- Upgrading the shipped v5 schema must leave its queued and receipted time
-- intact without inventing a timeline for already delivered activity.
account = { user_vid = unique .. "-v5" }
paths[#paths + 1] = db:databasePath()
assert(db:enqueueReadTime("legacy-v5", 11, {}, {}))
local old_db = assert(db:open())
old_db:exec("DROP TABLE read_time_intervals")
old_db:exec([[INSERT INTO read_time_receipt_days VALUES ('2026-12-01','2026-11-30','legacy-v5',0,90)]])
old_db:exec("PRAGMA user_version=5")
old_db:close()
local upgraded = LibraryDB:new(settings)
assert(next(upgraded:readingTimeRecordedDays(before_midnight, midnight)) == nil)
assert(upgraded:nextReadTime().elapsed_seconds == 11
    and upgraded:readingTimeReceiptDays(before_midnight, "captured", midnight)[1].replay_seconds == 90)
assert(upgraded:enqueueOfflineReadTime("legacy-v5", 5, {}, midnight + 60))
assert(upgraded:readingTimeRecordedDays(before_midnight, midnight)["2026-12-01"] == 5)
account = separate_account

-- One offline capture spanning midnight keeps the ordinary 30-second wire
-- chunk, while its local provenance still splits ten seconds before midnight
-- and thirty after it.
assert(db:enqueueOfflineReadTime("offline", 40, {}, before_midnight))
local raw = assert(db:open())
local stmt = raw:prepare([[
    SELECT elapsed_seconds, created_at FROM read_time_outbox
     WHERE book_id='offline' ORDER BY id
]])
local first, second = stmt:reset():step(), stmt:step()
local offline_enqueued_at = tonumber(first[2])
assert(tonumber(first[1]) == 30 and offline_enqueued_at > 0
    and tonumber(second[1]) == 10 and tonumber(second[2]) == offline_enqueued_at
    and not stmt:step(), "offline wire chunking changed at China midnight")
stmt:close()
raw:close()
local retry = assert(db:claimReadTime("retry"))
assert(retry.elapsed_seconds == 30 and retry.created_at == offline_enqueued_at)
assert(db:releaseReadTimeClaim(retry))
retry = assert(db:claimReadTime("retry"))
assert(retry.created_at == offline_enqueued_at
    and db:ackReadTime(retry, midnight + 60),
    "retry changed the original capture date")
local after_midnight = assert(db:claimReadTime("retry"))
assert(after_midnight.elapsed_seconds == 10 and after_midnight.created_at == offline_enqueued_at
    and db:ackReadTime(after_midnight, midnight + 60))
raw = assert(db:open())
stmt = raw:prepare([[
    SELECT captured_day, replay_seconds FROM read_time_receipt_days
     WHERE book_id='offline' ORDER BY captured_day
]])
first, second = stmt:reset():step(), stmt:step()
assert(first[1] == "2026-11-30" and tonumber(first[2]) == 10
    and second[1] == "2026-12-01" and tonumber(second[2]) == 30,
    "ACK ledger did not preserve both sides of China midnight")
stmt:close()
raw:close()

-- A sub-interval online tail survives restart with its original provenance.
-- Five seconds before midnight and 25 after it remain one normal 30-second
-- request; only the ACK ledger splits that receipt across the two days.
assert(db:stageOnlineReadTime("online", 5, {}, 30, false, false, midnight - 5))
local reopened = LibraryDB:new(settings)
assert(reopened:onlineReadTail("online") == 5)
local ok, mixed_id = reopened:stageOnlineReadTime(
    "online", 25, {}, 30, true, false, midnight)
assert(ok and mixed_id and reopened:onlineReadTail("online") == 0)
local recovery = LibraryDB:new(settings)
assert(recovery:recoverStaleReadTimeClaims(os.time() - 1)
    and recovery:nextLiveReadTime("online") == mixed_id,
    "fresh live row was mistaken for an orphan because reading occurred earlier")
local mixed = assert(reopened:claimReadTime("reader", mixed_id))
assert(mixed._fresh_online and mixed.elapsed_seconds == 30
    and mixed.created_at > 0,
    "cross-midnight tail changed the normal online request cadence")
raw = assert(reopened:open())
raw:exec([[CREATE TRIGGER fail_mixed_day BEFORE INSERT ON read_time_receipt_days
    WHEN NEW.book_id='online' AND NEW.captured_day='2026-12-01'
    BEGIN SELECT RAISE(ABORT,'fixture'); END]])
raw:close()
assert(not reopened:ackReadTime(mixed, midnight + 25),
    "partly written mixed-day ACK was accepted")
raw = assert(reopened:open())
stmt = raw:prepare("SELECT count(*) FROM read_time_receipt_days WHERE book_id='online'")
assert(tonumber(stmt:reset():step()[1]) == 0,
    "failed mixed-day ACK committed only one capture day")
stmt:close()
raw:exec("DROP TRIGGER fail_mixed_day")
raw:close()
assert(reopened:ackReadTime(mixed, midnight + 25))
raw = assert(reopened:open())
stmt = raw:prepare([[
    SELECT captured_day, online_seconds FROM read_time_receipt_days
     WHERE book_id='online' ORDER BY captured_day
]])
first, second = stmt:reset():step(), stmt:step()
assert(first[1] == "2026-11-30" and tonumber(first[2]) == 5
    and second[1] == "2026-12-01" and tonumber(second[2]) == 25
    and not stmt:step(), "one online ACK did not settle both capture days")
stmt:close()
raw:close()

-- A 60-second live row crossing midnight keeps one request while online. If
-- it later becomes replay work, the existing 30-second split must divide the
-- provenance too, and a retry must retain that exact division.
local ok60, live60_id = reopened:stageOnlineReadTime(
    "split60", 60, {}, 60, true, false, before_midnight)
assert(ok60 and reopened:releaseLiveReadTime(live60_id))
local split_first = assert(reopened:claimReadTime("replay"))
local split_enqueued_at = split_first.created_at
assert(split_first.elapsed_seconds == 30 and split_enqueued_at > 0)
assert(reopened:releaseReadTimeClaim(split_first))
split_first = assert(reopened:claimReadTime("replay"))
assert(split_first.created_at == split_enqueued_at
    and reopened:ackReadTime(split_first, midnight + 80))
local split_second = assert(reopened:claimReadTime("replay"))
assert(split_second.elapsed_seconds == 30 and split_second.created_at == split_enqueued_at
    and reopened:ackReadTime(split_second, midnight + 80))
raw = assert(reopened:open())
stmt = raw:prepare([[
    SELECT captured_day, replay_seconds FROM read_time_receipt_days
     WHERE book_id='split60' ORDER BY captured_day
]])
first, second = stmt:reset():step(), stmt:step()
assert(first[1] == "2026-11-30" and tonumber(first[2]) == 10
    and second[1] == "2026-12-01" and tonumber(second[2]) == 50,
    "replay split or retry changed cross-midnight provenance")
stmt:close()
raw:close()

-- A v4 tail has no timestamp. Migration keeps those seconds explicitly
-- unknown while the new 23 seconds retain their known day in the same request.
raw = assert(reopened:open())
raw:exec("DROP TABLE read_time_online_tail")
raw:exec([[CREATE TABLE read_time_online_tail (
    book_id TEXT PRIMARY KEY,
    elapsed_seconds INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID]])
raw:exec("INSERT INTO read_time_online_tail VALUES ('legacy',7)")
raw:exec("PRAGMA user_version=4")
raw:close()
local migrated = LibraryDB:new(settings)
assert(migrated:onlineReadTail("legacy") == 7)
local migrated_ok, migrated_id = migrated:stageOnlineReadTime(
    "legacy", 23, {}, 30, true, false, midnight + 100)
assert(migrated_ok and migrated_id and migrated:onlineReadTail("legacy") == 0)
local legacy = assert(migrated:claimReadTime("reader", migrated_id))
assert(legacy.elapsed_seconds == 30 and migrated:ackReadTime(legacy, midnight + 123))
raw = assert(migrated:open())
stmt = raw:prepare([[
    SELECT captured_day, online_seconds FROM read_time_receipt_days
     WHERE book_id='legacy' ORDER BY captured_day
]])
first, second = stmt:reset():step(), stmt:step()
assert(first[1] == "" and tonumber(first[2]) == 7
    and second[1] == "2026-12-01" and tonumber(second[2]) == 23,
    "legacy unknown tail was fabricated or new capture provenance was lost")
stmt:close()
raw:close()

-- Callers that do not provide provenance are recorded as unknown rather than
-- assigning a future chunk time from the moment the database write runs.
local unknown_ok, unknown_id = migrated:enqueueReadTime("unknown", 12, {})
raw = assert(migrated:open())
raw:exec("UPDATE read_time_outbox SET capture_segments='malformed' WHERE id=" .. unknown_id)
raw:close()
local unknown = assert(unknown_ok and migrated:claimReadTime("replay", unknown_id))
assert(migrated:ackReadTime(unknown, midnight + 140))
raw = assert(migrated:open())
stmt = raw:prepare("SELECT captured_day FROM read_time_receipt_days WHERE book_id='unknown'")
assert(stmt:reset():step()[1] == "", "legacy caller invented a capture day")
stmt:close()
raw:close()

-- ReadReport converts its monotonic interval to a wall-clock start exactly
-- once and passes that provenance to the durable offline writer.
package.loaded["weread.lib.logger"].scoped = function()
    return package.loaded["weread.lib.logger"]
end
local ReadReport = require("weread.lib.read_report")
local captured
local report = ReadReport:new{
    settings = settings,
    client = {},
    library_db = {
        recoverStaleReadTimeClaims = function() end,
        accountKey = function() return "account" end,
        enqueueReadTime = function() return false end,
        enqueueOfflineReadTime = function(_self, book_id, seconds, _position, captured_at)
            captured = { book_id = book_id, seconds = seconds, captured_at = captured_at }
            return true, 1
        end,
    },
    scheduler = { scheduleIn = function() end, unschedule = function() end },
    get_document = function() return {} end,
    detect_book = function() return "report" end,
    position_provider = function() return {} end,
    is_online = function() return false end,
    now = function() return midnight + 50 end,
    active_now = function() return 200 end,
}
report.current_book_id = "report"
report.current_book_source = "current_document"
report.last_accounted_at = 180
report.clock_account_key = "account"
report.clock_account_bound = true
assert(report:_capture_active_time() == 20
    and captured.book_id == "report" and captured.seconds == 20
    and captured.captured_at == midnight + 30,
    "reporter did not preserve the wall-clock start of a monotonic interval")

for _, path in ipairs(paths) do
    for _, suffix in ipairs({ "", "-wal", "-shm" }) do os.remove(path .. suffix) end
end
helper.cleanup()
print("read_time_capture_days_spec: midnight split, durable tail migration and capture provenance passed")
