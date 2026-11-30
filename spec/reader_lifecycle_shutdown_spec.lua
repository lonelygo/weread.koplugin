package.path = "./?.lua;" .. package.path

package.preload["weread.lib.content"] = function() return {} end
package.preload["weread.lib.logger"] = function()
    return { scoped = function() return {} end }
end
package.preload["weread.lib.protocol"] = function()
    return { is_mp_book = function() return false end }
end
package.preload["weread.lib.annotation_chapters"] = function()
    return { recoverDescriptor = function() return nil, false end }
end
package.preload["ui/uimanager"] = function() return {} end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(value) return value end,
        T = function(value) return value end,
        display_error = tostring,
        file_exists = function() return false end,
        log_error = tostring,
    }
end

local Lifecycle = require("weread.lib.reader_lifecycle")
local ReadReport = require("weread.lib.read_report")

local report_calls = { capture = 0, stop = 0, start = 0 }
local handoff_report = setmetatable({
    _capture_active_time = function()
        report_calls.capture = report_calls.capture + 1
    end,
    _config = function()
        return { enabled = true, mode = "auto", report_on_open = true }
    end,
    stop = function(self, reason)
        report_calls.stop = report_calls.stop + 1
        self.stop_reason = reason
    end,
    maybe_start = function()
        report_calls.start = report_calls.start + 1
    end,
    library_db = { nextReadTime = function() return { id = 1 } end },
    current_book_id = "book",
    current_book_title = "Book",
    current_book_source = "current_document",
}, { __index = ReadReport })
handoff_report:on_close_document({
    handoff = true,
    reason = "reader_closed_handoff",
})
assert(report_calls.capture == 1 and report_calls.stop == 1
    and report_calls.start == 0,
    "reader handoff must capture once, stop once and never arm old-host replay")
assert(handoff_report.current_book_id == nil
    and handoff_report.stop_reason == "reader_closed_handoff",
    "reader handoff must clear closed-document ownership")

local manual_calls = { stop = 0, start = 0 }
local manual_report = setmetatable({
    _capture_active_time = function() end,
    _config = function()
        return { enabled = true, mode = "manual", report_on_open = false }
    end,
    stop = function() manual_calls.stop = manual_calls.stop + 1 end,
    maybe_start = function(_, reason)
        if reason == "document_closed_background" then
            manual_calls.start = manual_calls.start + 1
        end
    end,
}, { __index = ReadReport })
manual_report:on_close_document()
assert(manual_calls.stop == 0 and manual_calls.start == 1,
    "non-handoff callers must preserve legacy manual background reporting")

local events = {}
local function note(value)
    events[#events + 1] = value
end

local old_reader_task
local read_report = {
    on_close_document = function(self)
        note("read_close")
        -- ReadReport may start an offline replay task after it has captured the
        -- final foreground interval. That task must not keep this ReaderUI
        -- plugin alive after ownership moves back to FileManager.
        self.task = function() return "old_reader" end
        old_reader_task = self.task
        self:stop("reader_closed_handoff")
    end,
    stop = function(self, reason)
        note("read_stop:" .. tostring(reason))
        self.task = nil
    end,
}

local activations = 0
package.loaded["apps/filemanager/filemanager"] = {
    instance = {
        weread = {
            offline_sync = {
                activate = function()
                    activations = activations + 1
                end,
            },
        },
    },
}

local host = setmetatable({
    _reader_session_gen = 4,
    ui = {},
    progress_sync = { on_close_document = function() note("progress_close") end },
    _captureLocalAnnotationSnapshot = function() note("annotation_capture") end,
    read_report = read_report,
    downloader = { cancelPrefetch = function(_, reason) note("prefetch:" .. reason) end },
    offline_annotations = {
        source_repair_pending = {},
        live_book = "book",
        live_account = "account",
        _cancel_retry = function() note("annotation_retry_cancel") end,
        _cancel_source_retry = function() note("source_retry_cancel") end,
    },
    _teardownThoughtInterception = function() end,
    _teardownXPointerOverlayPrototype = function() end,
    _removeReaderHighlightTapGuard = function() end,
    _removeNativeAnnotationGuard = function() end,
    offline_sync = {
        deactivate = function() note("sync_deactivate"); return true end,
    },
}, { __index = Lifecycle })

host:onCloseDocument()
assert(old_reader_task ~= nil, "test fixture did not model a replay task")
assert(read_report.task == nil,
    "closing ReaderUI must stop the old reader's replay task after final capture")
assert(activations == 1,
    "FileManager must take ownership of the durable queue after reader close")
assert(host.offline_annotations.source_repair_pending == nil
    and host.offline_annotations.live_book == nil
    and host.offline_annotations.live_account == nil,
    "reader-bound annotation retries must not retain the closed document session")
local close_events = table.concat(events, ",")
local read_close_at = assert(close_events:find("read_close", 1, true))
local read_stop_at = assert(close_events:find(
    "read_stop:reader_closed_handoff", 1, true))
local sync_deactivate_at = assert(close_events:find("sync_deactivate", 1, true))
assert(read_close_at < read_stop_at and read_stop_at < sync_deactivate_at,
    "final capture must precede reader task teardown and queue handoff")

-- Repeated open/close/settle regression: model UIManager as the only external
-- owner of each replay closure and prove that no closed Reader host remains
-- reachable after the handoff task is unscheduled.
local scheduled = {}
local weak_hosts = setmetatable({}, { __mode = "v" })
for index = 1, 200 do
    local owner
    local report = {
        on_close_document = function(self)
            self.task = function() return owner end
            scheduled[index] = self.task
            self:stop()
        end,
        stop = function(self)
            scheduled[index] = nil
            self.task = nil
        end,
    }
    local repeated_host = setmetatable({
        ui = {},
        progress_sync = { on_close_document = function() end },
        _captureLocalAnnotationSnapshot = function() end,
        read_report = report,
        downloader = { cancelPrefetch = function() end },
        _teardownThoughtInterception = function() end,
        _teardownXPointerOverlayPrototype = function() end,
        _removeReaderHighlightTapGuard = function() end,
        _removeNativeAnnotationGuard = function() end,
        offline_sync = { deactivate = function() return false end },
    }, { __index = Lifecycle })
    owner = repeated_host
    weak_hosts[index] = repeated_host
    repeated_host:onCloseDocument()
end
collectgarbage("collect")
collectgarbage("collect")
assert(next(scheduled) == nil,
    "repeated reader close must leave no scheduled replay closures")
assert(next(weak_hosts) == nil,
    "repeated reader close must allow every old Reader host to be collected")

local shutdown_events = {}
local function shutdown_note(value)
    shutdown_events[#shutdown_events + 1] = value
end
local shutdown_report = {
    stop = function(_, reason) shutdown_note("read_stop:" .. reason) end,
}
shutdown_report.on_close_document = function(self, options)
    shutdown_note("read_close")
    self:stop(options.reason)
end
local shutdown_host = setmetatable({
    _reader_session_gen = 7,
    ui = { document = {} },
    progress_sync = {
        on_close_document = function() shutdown_note("progress_close") end,
    },
    _captureLocalAnnotationSnapshot = function()
        shutdown_note("annotation_capture")
    end,
    read_report = shutdown_report,
    qr_login = { cancel = function() shutdown_note("qr_cancel") end },
    downloader = {
        cancelPrefetch = function(_, reason) shutdown_note("prefetch:" .. reason) end,
    },
    _cancelUnifiedAnnotationSync = function() shutdown_note("annotation_cancel") end,
    _teardownThoughtInterception = function() end,
    _teardownXPointerOverlayPrototype = function() end,
    _removeReaderHighlightTapGuard = function() end,
    _removeNativeAnnotationGuard = function() end,
    offline_annotations = {
        _cancel_retry = function() shutdown_note("annotation_retry_cancel") end,
        _cancel_source_retry = function() shutdown_note("source_retry_cancel") end,
    },
    prefetch_worker = {
        cancel = function(_, request, reason)
            assert(request == nil)
            shutdown_note("prefetch_worker:" .. reason)
        end,
    },
    offline_sync = {
        deactivate = function() shutdown_note("sync_deactivate") end,
        worker = {
            cancel = function(_, request, reason)
                assert(request == nil)
                shutdown_note("probe_worker:" .. reason)
            end,
        },
    },
}, { __index = Lifecycle })

assert(shutdown_host:onRestart() == false,
    "plugin cleanup must not consume KOReader's Restart event")
assert(shutdown_host._reader_session_gen == 8,
    "restart must invalidate reader-bound delayed callbacks")
shutdown_host:onCloseDocument()
assert(shutdown_host:onExit() == false,
    "plugin cleanup must not consume KOReader's Exit event")
local once = table.concat(shutdown_events, ",")
assert(select(2, once:gsub("read_close", "")) == 1,
    "restart/exit cleanup must be idempotent and must not double-bill time")
assert(select(2, once:gsub("progress_close", "")) == 1
    and select(2, once:gsub("annotation_capture", "")) == 1,
    "restart plus CloseDocument must persist progress and annotations once")
assert(once:find("read_close,read_stop:restart", 1, true),
    "restart must capture foreground time before stopping read reporting")
assert(once:find("qr_cancel", 1, true)
    and once:find("prefetch_worker:restart", 1, true)
    and once:find("probe_worker:restart", 1, true)
    and once:find("sync_deactivate", 1, true),
    "restart must release plugin-owned dialogs, workers and scheduler ownership")
assert(activations == 1,
    "CloseDocument after process shutdown must not reactivate FileManager")

print("reader_lifecycle_shutdown_spec: reader handoff and process teardown passed")
