package.path = "./?.lua;" .. package.path

package.preload["weread.lib.content"] = function() return {} end
package.preload["weread.lib.logger"] = function()
    return { scoped = function() return {} end }
end
package.preload["weread.lib.protocol"] = function()
    return {
        is_success_response = function(value) return value and value.succ == 1 end,
        classify_response_error = function(value)
            local code = type(value) == "table"
                and tonumber(value.errCode or value.errcode or value.code) or nil
            if code == -2010 or code == -2012 then return "authentication" end
            if code and code ~= 0 then return "rejected" end
            if type(value) == "table" and value.succ ~= nil
                and tonumber(value.succ) ~= 1 then return "rejected" end
        end,
    }
end

local ReadReport = require("weread.lib.read_report")
local online = false
local queued
local captures = {}
local acked
local quarantined
local released
local gate_releases = {}
local gate_contexts = {}
local sync_requests = {}
local scheduled_delays = {}
local scheduled_callback
local library_db = {
    enqueueReadTime = function(_self, book_id, seconds, position)
        queued = { id = 1, book_id = book_id, elapsed_seconds = seconds,
            position = position, claim_token = "claim", database_path = "/test" }
        captures[#captures + 1] = queued
        return true
    end,
    nextReadTime = function()
        return online and queued or nil
    end,
    pendingOfflineBook = function() return queued and queued.book_id or nil end,
    claimReadTime = function() return online and queued or nil end,
    ackReadTime = function(_self, item)
        acked = item.id
        return true
    end,
    quarantineReadTime = function(_self, item, err)
        quarantined = { item.id, err }
    end,
    releaseReadTimeClaim = function(_self, item) released = item.id end,
}
local settings = {
    get = function(_self, key)
        if key == "read_report" then
            return { enabled = true, mode = "auto", interval_seconds = 60 }
        end
        if key == "books" then return { book = { title = "Book" } } end
        return {}
    end,
    is_cookie_configured = function() return true end,
}
local clock = 160
local wall_clock = 1000
local document = { file = "/book.epub" }
local report = ReadReport:new{
    settings = settings,
    client = {},
    library_db = library_db,
    scheduler = {
        scheduleIn = function(_self, delay, callback)
            scheduled_delays[#scheduled_delays + 1] = delay
            scheduled_callback = callback
        end,
        unschedule = function() end,
    },
    get_document = function() return document end,
    detect_book = function() return "book" end,
    position_provider = function()
        return { book_id = "book", percent = 25 }, nil, true
    end,
    is_online = function() return online end,
    gate = function(kind, context)
        assert(kind == "weread_read_write", "unexpected read-report gate kind")
        gate_contexts[#gate_contexts + 1] = context
        if not online then return false, "offline" end
        return true, function(outcome)
            gate_releases[#gate_releases + 1] = {
                operation = context.operation, outcome = outcome,
            }
        end
    end,
    request_sync = function(reason, context)
        sync_requests[#sync_requests + 1] = {
            reason = reason, book_id = context.book_id,
        }
    end,
    subprocess = false,
    now = function() return wall_clock end,
    active_now = function() return clock end,
}
report.current_book_id = "book"
report.last_accounted_at = 100
wall_clock = 999999

assert(not report:_precheck(), "offline report precheck unexpectedly used the network")
assert(queued and queued.elapsed_seconds == 60 and queued.position.percent == 25,
    "monotonic reading interval was corrupted by a wall-clock jump")
assert(#sync_requests >= 1 and sync_requests[1].reason == "read_time_captured",
    "durable reading time did not request a coordinated replay")
local denied_request_count = #sync_requests
assert(not report:_precheck(), "repeated offline precheck unexpectedly passed")
assert(#sync_requests == denied_request_count,
    "unchanged gate denial created a coordinator wake loop")
document = nil
clock = 220
report.last_accounted_at = 160
assert(report:_capture_active_time() == 0 and #captures == 1,
    "file-manager offline replay accumulated fake reading time")
document = { file = "/book.epub" }
clock = 160

online = true
queued.book_id = "queued-book"
local proceed, book_id, position, item = report:_precheck()
assert(proceed and book_id == "queued-book" and position == nil
    and item.position.percent == 25 and item.elapsed_seconds == 60,
    "reconnect did not select the oldest persisted reading-time item")
assert(gate_contexts[#gate_contexts].book_id == "queued-book",
    "read-time gate used the unrelated foreground book instead of the claimed queue book")

assert(report:_apply_queued_outcome(item, { accepted = true, write_started_at = clock }))
assert(acked == 1 and quarantined == nil,
    "accepted replay was not acknowledged exactly once")
assert(#gate_releases == 1 and gate_releases[1].operation == "reading_time",
    "read-time gate lease was not held through the completed request")
report.task = function() end
assert(report:drain())
assert(scheduled_delays[#scheduled_delays] == 1,
    "a fast ACK must schedule the next historical start in one second")
local schedules = #scheduled_delays
assert(report:drain(true) and #scheduled_delays == schedules,
    "another manual tap duplicated the pending replay callback")
clock = clock + 0.99
scheduled_callback()
local remaining = scheduled_delays[#scheduled_delays]
assert(#scheduled_delays == schedules + 1 and remaining > 0 and remaining < 0.02,
    "a slightly early scheduler callback dropped the rest of the queue")
clock = clock + 0.51
report.replay_task = nil
assert(report:drain() and scheduled_delays[#scheduled_delays] == 0,
    "a slow ACK unnecessarily slept for another full interval")
report.replay_task = nil
report.task = nil

acked = nil
assert(not report:_apply_queued_outcome(item, {
    accepted = false, error_kind = "transport", error = "connection reset",
}))
assert(acked == nil and quarantined[1] == 1,
    "ambiguous replay was deleted or left eligible for blind retry")

wall_clock = wall_clock + 31
local proceed_before_context = report:_precheck(true)
assert(proceed_before_context, "context-failure replay was not admitted")
assert(not report:_apply_queued_outcome(queued, {
    accepted = false, write_attempted = false,
    error_kind = "context", error = "reader init failed",
}))
assert(released == 1,
    "request that failed before its first write did not return to pending")

local saved_ensure_context = report.ensure_context
local saved_send = report._send
report.ensure_context = function()
    return { book_id = "queued-book", chapter_uid = 1 }
end
report._send = function()
    error("enter request failed")
end
local before_write = report:_run_pipeline("queued-book", { allow_renewal = false })
assert(before_write.error_kind == "transport"
    and before_write.write_attempted == false,
    "enter/init failure was misclassified as an ambiguous reading-time write")
report._send = function(_self, _book_id, _book, _position, _elapsed, on_write)
    on_write()
    error("time request failed")
end
local during_write = report:_run_pipeline("queued-book", { allow_renewal = false })
assert(during_write.error_kind == "transport"
    and during_write.write_attempted == true,
    "ambiguous reading-time request was incorrectly made replayable")
for _, reply in ipairs({
    { { succ = 1 }, 200, true },
    { { data = { synckey = "1234" } }, 200, true },
    { { succ = 0, synckey = "1234" }, 200, false },
    { { errCode = -1, data = { succ = 1 } }, 200, false },
    { { succ = 1, data = { errcode = -2 } }, 200, false },
    { { succ = 1 }, 503, false },
    { {}, 200, false },
}) do
    report._send = function() return reply[1], reply[2] end
    local received = report:_run_pipeline("queued-book", { allow_renewal = false })
    assert(received.accepted == reply[3], "incorrectly interpreted a reading-time receipt")
end
report.ensure_context = saved_ensure_context
report._send = saved_send

local pipeline_options
local saved_run_pipeline = report._run_pipeline
report._run_pipeline = function(_self, _book_id, options)
    pipeline_options = options
    return { accepted = true }
end
report.manual_replay_tick = true
assert(report:report_once())
assert(pipeline_options.force_context == true and pipeline_options.position == nil,
    "reading-time replay reused an offline position that could regress cloud progress")
report._run_pipeline = saved_run_pipeline

local original_detect = report.detect_book
report.detect_book = function() return nil end -- An ordinary EPUB is open.
local target, _, source = report:resolve_target()
assert(target == "queued-book" and source == "offline_queue")
report.current_book_source = source
report.last_accounted_at = clock - 30
assert(report:_capture_active_time() == 0, "replay billed a local EPUB to the queued WeRead book")
report.detect_book = original_detect
report.current_book_source = "current_document"
report.task = function() end
local captured = #captures
assert(report:drain(true))
assert(#captures == captured and report.last_accounted_at == clock - 30,
    "a manual replay slice created a new slice or dropped the active clock")
report.replay_task = nil
assert(report:_capture_active_time() == 30, "reading during replay must still be counted")
report.task = nil

local claims_before_busy = 0
library_db.claimReadTime = function()
    claims_before_busy = claims_before_busy + 1
    return queued
end
report.job = { pid = 1 }
report:_tick(report.generation, report.task)
assert(claims_before_busy == 0,
    "busy read report claimed another durable item before the active job finished")

-- A subprocess can be terminated while it is refreshing context or while the
-- elapsed-time POST is in flight. The parent must wait until the child is
-- reaped before inspecting the write marker, otherwise the child could start
-- the request after the claim had already been made replayable.
local original_ensure_context = report.ensure_context
local original_send = report._send
local original_flush = settings.flush
local original_update_auth = settings.update_auth
local original_scheduler = report.scheduler
local process
local finish_on_terminate = true
report.subprocess = {
    run = function(child)
        process = { done = false }
        process.coroutine = coroutine.create(function() child(77, 88) end)
        local ok, stage = coroutine.resume(process.coroutine)
        assert(ok, stage)
        process.stage = stage
        return 77, 88
    end,
    write_all = function() error("blocked child unexpectedly completed") end,
    is_done = function() return process.done end,
    terminate = function()
        process.terminate_requested = true
        process.done = finish_on_terminate
    end,
    read_size = function() return 0 end,
    read_all = function() return "" end,
}

released = nil
quarantined = nil
gate_releases = {}
report.ensure_context = function()
    coroutine.yield("context_pending")
end
report.task = function() end
assert(report:_start_job("queued-book", false, report.generation, report.task,
    nil, queued.elapsed_seconds, queued, function(outcome)
        gate_releases[#gate_releases + 1] = { outcome = outcome }
    end))
local before_write_job = report.job
assert(process.stage == "context_pending", "fixture did not stop before its write")
report:stop("suspend")
assert(released == queued.id and quarantined == nil,
    "terminated context refresh did not return its unsent claim to pending")
assert(gate_releases[#gate_releases].outcome.write_attempted == false,
    "terminated context refresh was reported as an attempted elapsed-time POST")
assert(io.open(before_write_job.write_marker, "rb") == nil,
    "pre-write subprocess marker was not cleaned up")

released = nil
quarantined = nil
gate_releases = {}
report.ensure_context = function()
    return { book_id = "queued-book", chapter_uid = 1 }
end
report._send = function(_self, _book_id, _book, _position, _elapsed, on_write)
    on_write()
    coroutine.yield("elapsed_post_pending")
end
report.task = function() end
assert(report:_start_job("queued-book", false, report.generation, report.task,
    nil, queued.elapsed_seconds, queued, function(outcome)
        gate_releases[#gate_releases + 1] = { outcome = outcome }
    end))
local during_write_job = report.job
assert(process.stage == "elapsed_post_pending",
    "fixture did not stop after starting its elapsed-time POST")
wall_clock = during_write_job.started_at + 181
report:_poll_job(during_write_job, report.generation, report.task)
assert(released == nil and quarantined
    and quarantined[1] == queued.id and quarantined[2] == "report_abandoned",
    "timed-out elapsed-time POST remained eligible for a blind retry")
assert(gate_releases[#gate_releases].outcome.write_attempted == true,
    "timed-out elapsed-time POST lost its durable started marker")
assert(io.open(during_write_job.write_marker, "rb") == nil,
    "post-write subprocess marker was not cleaned up")

-- A termination request is asynchronous. Simulate the child reaching the
-- write boundary after terminate() was called but before waitpid reports it
-- dead. The claim must remain untouched until that final state is known.
released = nil
quarantined = nil
gate_releases = {}
local collected = {}
report.scheduler = {
    scheduleIn = function(_self, _delay, callback)
        collected[#collected + 1] = callback
    end,
    unschedule = function() end,
}
report.ensure_context = function()
    return coroutine.yield("context_pending_during_termination")
end
report.task = function() end
finish_on_terminate = false
assert(report:_start_job("queued-book", false, report.generation, report.task,
    nil, queued.elapsed_seconds, queued, function(outcome)
        gate_releases[#gate_releases + 1] = { outcome = outcome }
    end))
local racing_job = report.job
collected = {}
report:_abandon_job(racing_job)
assert(process.terminate_requested and released == nil and quarantined == nil,
    "claim was finalized before the terminated child was reaped")
local resumed, stage = coroutine.resume(
    process.coroutine, { book_id = "queued-book", chapter_uid = 1 })
assert(resumed and stage == "elapsed_post_pending",
    "termination race did not reach the elapsed-time write boundary")
process.done = true
assert(#collected == 1, "terminated child was not scheduled for collection")
collected[1]()
assert(released == nil and quarantined and quarantined[1] == queued.id,
    "write started during termination race was incorrectly made replayable")
assert(gate_releases[#gate_releases].outcome.write_attempted == true,
    "termination race did not preserve its write-started evidence")
assert(io.open(racing_job.write_marker, "rb") == nil,
    "termination-race subprocess marker was not cleaned up")

-- Closing can race with the next poll after the child has already written its
-- definitive result. Consume that result before terminating, otherwise a real
-- ACK would be replaced by an unnecessary unknown row.
acked = nil
local terminated_after_reply = false
local saved_decode = report._decode_outcome
report._decode_outcome = function()
    return { accepted = true, write_attempted = true }
end
report.subprocess = {
    is_done = function() return false end,
    read_size = function() return 24 end,
    read_all = function() return "encoded accepted outcome" end,
    terminate = function() terminated_after_reply = true end,
}
queued._network_lease = function() end
local completed_job = {
    pid = 91, read_fd = 92, book_id = "queued-book", queued = queued,
    gate_lease = queued._network_lease, write_marker = os.tmpname(),
}
local marker = assert(io.open(completed_job.write_marker, "wb"))
marker:write("reading-time-write-started\n")
marker:close()
report.job = completed_job
assert(report:_abandon_job(completed_job) and acked == queued.id,
    "completed child ACK was not salvaged during close")
assert(not terminated_after_reply and io.open(completed_job.write_marker, "rb") == nil,
    "completed child was terminated or left its write marker behind")
report._decode_outcome = saved_decode

report.ensure_context = original_ensure_context
report._send = original_send
report.scheduler = original_scheduler
settings.flush = original_flush
settings.update_auth = original_update_auth

-- Fix #7B: upload_position releases its gate lease even if _run_pipeline throws,
-- and preserves non-busy gate denial kinds instead of folding them into "busy".
do
    local lease_released = 0
    local gate_denial
    local saved_gate = report.gate
    local saved_pipeline = report._run_pipeline
    report.subprocess = false
    report.job = nil
    report.network_lease = nil
    report.gate = function()
        if gate_denial then return false, gate_denial end
        return true, function() lease_released = lease_released + 1 end
    end
    gate_denial = "offline"
    local up_ok, up_err = report:upload_position("queued-book", { percent = 10 }, 0)
    assert(not up_ok and up_err.error_kind == "offline",
        "offline upload_position gate denial was misclassified as " .. tostring(up_err.error_kind))
    gate_denial = "rate_limited"
    up_ok, up_err = report:upload_position("queued-book", { percent = 10 }, 0)
    assert(not up_ok and up_err.error_kind == "rate_limited",
        "rate_limited upload_position gate denial was misclassified as " .. tostring(up_err.error_kind))
    gate_denial = "probe_needed"
    up_ok, up_err = report:upload_position("queued-book", { percent = 10 }, 0)
    assert(not up_ok and up_err.error_kind == "busy",
        "probe_needed upload_position gate denial should defer as busy")
    gate_denial = nil
    report._run_pipeline = function() error("unexpected pipeline crash") end
    up_ok, up_err = report:upload_position("queued-book", { percent = 10 }, 0)
    assert(not up_ok and up_err.error_kind == "task"
        and report.network_lease == nil and lease_released == 1,
        "upload_position leaked its network gate lease on pipeline error")

    -- Fix #7C: _schedule_replay inline fallback quarantines unexpected pipeline
    -- errors instead of marking write_attempted=false and re-queuing blindly.
    quarantined = nil
    released = nil
    report.task = function() end
    report.replay_task = nil
    report.next_replay_at = 0
    local inline_replay_cb
    report.scheduler = {
        scheduleIn = function(_self, _delay, fn) inline_replay_cb = fn end,
        unschedule = function() end,
    }
    assert(report:_schedule_replay(report.generation, 0) and inline_replay_cb)
    inline_replay_cb()
    assert(quarantined and quarantined[1] == queued.id and released == nil,
        "inline replay fallback re-queued an unexpected error instead of quarantining it")

    report.task = nil
    report.replay_task = nil
    report.gate = saved_gate
    report._run_pipeline = saved_pipeline
    report.scheduler = original_scheduler
end

print("read_report_offline_spec: offline capture, reconnect replay, ack and ambiguity quarantine passed")
