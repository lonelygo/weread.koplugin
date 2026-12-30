-- KOReader constructs a new plugin for both ReaderUI and FileManager. Only the
-- visible instance may start work; a write already sent keeps its lease until
-- its own completion, even across a screen change.
local Sync = {}
Sync.__index = Sync
local WorkerSettings = require("weread.lib.worker_settings")
local has_socket, socket = pcall(require, "socket")

local active
local read_writer
local annotation_writer
-- FileManager and ReaderUI can trade places while an acknowledged write is
-- returning. Only an explicit tap subscribes the current login to a result.
local manual
local last_probe_renewal
local read_write_limits = {}
local BOOK_RETRY_SECONDS = 15
local CONTEXT_RETRY_SECONDS = 60
local PROBE_RENEWAL_COOLDOWN_SECONDS = 10 * 60
local DEFAULT_RATE_LIMIT_SECONDS = 60
local MAX_RATE_LIMIT_SECONDS = 365 * 24 * 60 * 60
local MAX_RATE_LIMIT_TIMER_SECONDS = 60 * 60

local connection_checks = {
    heartbeat = true, network_connected = true, resume = true, manual_sync = true,
}

local function probe_with_optional_renewal(client, book_id, allow_renewal,
        capture_auth)
    local verified, reason, auth_code = client:probe_sync(book_id)
    local value = {
        ok = verified == true,
        reason = reason,
        auth_code = auth_code,
    }
    if verified or reason ~= "authentication_required"
        or tonumber(auth_code) ~= -2012 or not allow_renewal then
        return value
    end

    local auth_result
    if capture_auth and client.settings then
        auth_result = WorkerSettings.capture(client.settings)
    end
    local renewed, renewed_reason, details = client:renew_probe_sync(book_id)
    details = type(details) == "table" and details or {}
    value.ok = renewed == true
    value.reason = renewed_reason
    value.auth_code = details.auth_code
    value.renew_attempted = details.renew_attempted == true
    value.auth_renewed = details.auth_renewed == true
    if auth_result then value.auth = auth_result() end
    return value
end

function Sync.new(class, plugin, scheduler, probe_worker, now)
    local self = setmetatable({
        plugin = plugin, scheduler = scheduler, worker = probe_worker,
        now = now or (has_socket and socket.gettime) or os.time, generation = 0,
    }, class)
    self.heartbeat = function()
        if active ~= self or self.paused then return end
        self:reschedule_heartbeat()
        self:request("heartbeat")
    end
    self.run = function()
        self.due = nil
        if active == self and not self.paused then self:_run() end
    end
    self.book_retry = function()
        self.book_retry_due = nil
        if active == self and not self.paused then self:_schedule() end
    end
    self.read_retry = function()
        self.read_retry_due = nil
        if active == self and not self.paused then self:_schedule() end
    end
    return self
end

function Sync:interval_seconds()
    local minutes = tonumber(self.plugin.settings:get("sync", {}).heartbeat_minutes) or 10
    return 60 * math.max(1, math.min(60, math.floor(minutes)))
end

function Sync:reschedule_heartbeat()
    self.scheduler:unschedule(self.heartbeat)
    if active == self and not self.paused then
        self.scheduler:scheduleIn(self:interval_seconds(), self.heartbeat)
    end
end

function Sync:_invalidate()
    self.generation = self.generation + 1
    self.verified_account, self.verified_until, self.probe_failed = nil, nil, nil
    self.verified_dir, self.check_radio, self.refresh_probe = nil, nil, nil
    self.allow_data = false
    self.stage, self.stage_account, self.rerun = nil, nil, nil
end

function Sync:pause()
    self.paused = true
    self:_invalidate()
    self.scheduler:unschedule(self.heartbeat)
    self.scheduler:unschedule(self.run)
    self.scheduler:unschedule(self.book_retry)
    self.scheduler:unschedule(self.read_retry)
    self.due = nil
    self.book_retry_due = nil
    self.read_retry_due = nil
end

function Sync:isActive()
    return active == self and not self.paused
end

function Sync:deactivate()
    -- Capture and stop the plugin's reading-time clock while this coordinator
    -- still knows its online state so an old FileManager/ReaderUI instance
    -- never keeps ticking or stays pinned in UIManager after handoff.
    local rr = self.plugin and self.plugin.read_report
    if rr and type(rr.on_coordinator_deactivated) == "function" then
        pcall(rr.on_coordinator_deactivated, rr)
    end
    local updater = self.plugin and self.plugin.updater
    if updater and type(updater.cancel_auto_check) == "function" then
        pcall(updater.cancel_auto_check, updater)
    end
    self:pause()
    if active ~= self then return false end
    active = nil
    return true
end

function Sync:activate()
    if active == self then return true end
    -- KOReader may construct a FileManager behind a still-open ReaderUI.
    -- Only the reader's CloseDocument handoff transfers that active session.
    if active and active.plugin.ui and active.plugin.ui.document
        and self.plugin.ui and not self.plugin.ui.document then return false end
    if active then active:deactivate() end
    active = self
    self.paused = false
    self:reschedule_heartbeat()
    self:request("startup", { delay = 1 })
    local rr = self.plugin and self.plugin.read_report
    local settings = self.plugin and self.plugin.settings
    local config = settings and type(settings.get) == "function"
        and settings:get("read_report") or nil
    if rr and type(rr.maybe_start) == "function"
        and type(config) == "table" and config.enabled
        and config.mode == "manual"
        and tostring(config.book_id or "") ~= ""
        and config.report_on_open == false then
        pcall(rr.maybe_start, rr, "coordinator_activated")
    end
    return true
end

function Sync:resume()
    if active ~= self then return end
    self.paused = false
    self:reschedule_heartbeat()
    self:request("resume")
end

function Sync:disconnected()
    self:_invalidate()
    if active == self and not self.paused then
        self.plugin.progress_sync:capture_for_reconnect()
    end
    if self:_manualAttempt() then
        manual.failure = "offline"
        self:_schedule()
    end
end

function Sync:_manualAttempt()
    if active ~= self or not manual then return end
    local db = self.plugin.library_db
    if manual.account ~= db:accountKey() or manual.data_dir ~= db.data_dir then
        manual = nil
    end
    return manual
end

function Sync:startManual(book_id)
    local db = self.plugin.library_db
    local account = db:accountKey()
    if not account then return false end
    -- SimpleUI's Home card belongs to FileManager even if ReaderUI currently
    -- holds the coordinator. Forward only the explicit tap for the same login.
    if active ~= self then
        local other = active and active.plugin.library_db
        if other and other.data_dir == db.data_dir and other:accountKey() == account then
            return active:startManual(book_id)
        end
        return false
    end
    if self.paused then return false end
    if self:_manualAttempt() then return true end
    manual = {
        account = account,
        data_dir = db.data_dir,
        reopen_conflicts = true,
        deferred_books = {},
    }
    if db.readTimeReceipts then
        manual.start_seconds = db:readTimeReceipts().seconds
    end
    self.plugin.read_report:capture_for_manual()
    self.plugin:showManualSyncResult("started")
    return self:request("manual_sync", {
        manual = true, pull_current = book_id ~= nil, book_id = book_id,
    })
end

-- A position comparison or an old last-confirmed timestamp is not a receipt
-- for this tap. Only the write lease below records an accepted HTTP mutation.
function Sync:_finishManual(reason)
    local attempt = self:_manualAttempt()
    if not attempt or self.paused or read_writer or annotation_writer then return end
    local progress = self.plugin.progress_sync
    if progress.pulling or progress.uploading or progress.reconciling or progress:awaiting_choice() then return end
    local repairs = self.plugin.offline_annotations
    local repair_status = repairs and repairs.sourceRepairStatus and repairs:sourceRepairStatus()
    if repair_status == "running" and not (reason or attempt.failure) then return end
    local snapshot = require("weread.lib.sync_status").get(self.plugin)
    local db = self.plugin.library_db
    if attempt.start_seconds and db.readTimeReceipts then
        snapshot.newly_confirmed_seconds = math.max(0, (db:readTimeReceipts().seconds or 0) - attempt.start_seconds)
    end
    reason = reason or attempt.failure
    local held = (snapshot.unknown_seconds or 0) > 0 or (snapshot.unknown_annotations or 0) > 0
        or (snapshot.rejected_seconds or 0) > 0 or (snapshot.rejected_annotations or 0) > 0
    if not snapshot.available then reason = "unavailable"
    elseif not reason then
        if snapshot.state == "conflict" then reason = "conflict"
        elseif held and attempt.accepted then reason = "uploaded_with_review"
        elseif snapshot.state == "pending" and (snapshot.unlocated_annotations or 0) > 0
            and snapshot.pending_annotations == snapshot.unlocated_annotations
            and (snapshot.pending_seconds or 0) == 0 and (snapshot.pending_progress or 0) == 0 then
            reason = repair_status or "locate_annotations"
        elseif snapshot.state == "pending" then reason = attempt.row_reason or (attempt.accepted and "partial" or "pending")
        elseif (snapshot.rejected_seconds or 0) > 0 or (snapshot.rejected_annotations or 0) > 0 then reason = "review"
        elseif held then reason = "unknown"
        elseif attempt.accepted then reason = "uploaded"
        elseif attempt.matched then reason = "matched"
        else reason = "empty" end
    end
    manual = nil
    if self.explicit and self.explicit.manual then self.explicit = nil end
    if db.saveManualSyncResult then db:saveManualSyncResult(reason, os.time()) end
    self.plugin:showManualSyncResult(reason, snapshot)
end

-- Keep the progress choice interactive. Its ordinary per-position result is
-- superseded by the account-wide result while a manual sync is in progress.
function Sync:handlesProgressNotice(code)
    local attempt = self:_manualAttempt()
    if not attempt then return false end
    if code == "already_synced" or code == "remote_applied" then
        attempt.matched = true
    elseif code ~= "upload_success" and code ~= "local_kept" then
        attempt.failure = code == "offline" and "offline" or "progress_failed"
    end
    self:_schedule()
    return true
end

function Sync:_schedule(delay)
    if active ~= self or self.paused then return end
    delay = math.max(0, tonumber(delay) or 0.1)
    local due = self.now() + delay
    if self.due and self.due <= due then return end
    self.scheduler:unschedule(self.run)
    self.due = due
    self.scheduler:scheduleIn(delay, self.run)
end

function Sync:_schedule_book_retry(delay)
    if active ~= self or self.paused then return end
    delay = math.max(0, tonumber(delay) or BOOK_RETRY_SECONDS)
    local due = self.now() + delay
    if self.book_retry_due and self.book_retry_due <= due then return end
    self.scheduler:unschedule(self.book_retry)
    self.book_retry_due = due
    self.scheduler:scheduleIn(delay, self.book_retry)
end

local function read_limit_key(data_dir, account)
    return tostring(data_dir or "") .. "\31" .. tostring(account or "")
end

function Sync:_readWriteRetryAfter(account)
    local db = self.plugin.library_db
    local key = read_limit_key(db.data_dir, account)
    if self.read_limit_key ~= key then
        self.read_limit_key = key
        local persisted = type(db.readWriteRetryAfter) == "function"
            and tonumber(db:readWriteRetryAfter()) or 0
        persisted = math.min(persisted or 0,
            self.now() + MAX_RATE_LIMIT_SECONDS)
        read_write_limits[key] = math.max(
            tonumber(read_write_limits[key]) or 0, persisted or 0)
    end
    local deadline = tonumber(read_write_limits[key]) or 0
    return deadline > self.now() and deadline or 0
end

function Sync:_scheduleReadRetry(deadline)
    if active ~= self or self.paused then return end
    local delay = math.max(0.1, math.min(MAX_RATE_LIMIT_TIMER_SECONDS,
        (tonumber(deadline) or 0) - self.now()))
    local due = self.now() + delay
    if self.read_retry_due and self.read_retry_due <= due then return end
    self.scheduler:unschedule(self.read_retry)
    self.read_retry_due = due
    self.scheduler:scheduleIn(delay, self.read_retry)
end

function Sync:_setReadWriteRateLimit(account, delay)
    delay = math.max(1, math.min(MAX_RATE_LIMIT_SECONDS,
        math.floor(tonumber(delay) or DEFAULT_RATE_LIMIT_SECONDS)))
    local db = self.plugin.library_db
    local key = read_limit_key(db.data_dir, account)
    local deadline = math.max(self.now() + delay,
        tonumber(read_write_limits[key]) or 0)
    read_write_limits[key] = deadline
    self.read_limit_key = key
    if type(db.setReadWriteRetryAfter) == "function" then
        db:setReadWriteRetryAfter(math.ceil(deadline))
    end
    self:_scheduleReadRetry(deadline)
    return deadline
end

function Sync:request(reason, context)
    if active ~= self or self.paused then return false end
    context = context or {}
    if self.stage and self.stage_account ~= self.plugin.library_db:accountKey() then
        self:_invalidate()
    end
    if reason == "login_completed" or reason == "account_cleared" then
        self:_invalidate()
        self.recheck = true
    end
    if reason == "manual_sync" or reason == "login_completed" then
        local repairs = self.plugin.offline_annotations
        if repairs and repairs.retrySourceNow then repairs:retrySourceNow() end
    end
    if reason == "annotation_captured" and context.live and self:isConnected() then
        -- A newly edited note uses its own endpoint and is independent of
        -- read-time receipts and cloud-position choices. Keep its durable row
        -- until the normal writer returns the remote mark or review ID.
        local annotations = self.plugin:_offlineAnnotationCoordinator()
        if annotations then annotations:drain(context.book_id) end
    end
    if reason == "progress_pull_failed" then
        self.verified_until = nil
        self.allow_data = false
        self.probe_failed = self.plugin.library_db:accountKey()
    end
    if reason == "remote_choice_finished" and self:_manualAttempt() then manual.matched = true end
    if reason == "choice_stale_unapplied" and self:_manualAttempt() then
        manual.failure = "choice_stale"
    end
    if reason == "conflict_deferred" and self:_manualAttempt() then
        local deferred_book = tostring(context.book_id or "")
        if deferred_book ~= "" then
            manual.deferred_books = manual.deferred_books or {}
            manual.deferred_books[deferred_book] = true
        else
            manual.reopen_conflicts = false
        end
    end
    if reason == "manual_sync" then
        self.plugin.progress_sync:capture_for_reconnect()
    end
    if connection_checks[reason] then
        self.recheck = true
        self.probe_failed = nil
        self.check_radio = true
        -- Preserve recent service receipts on an idle heartbeat. A fresh
        -- probe is useful only once we have found actual work to send.
        if not self.stage then self.refresh_probe = true end
    end
    if context.manual or context.pull_current or context.resume_conflicts then
        self.explicit = {
            manual = context.manual, pull_current = context.pull_current,
            resume_conflicts = context.resume_conflicts,
            book_id = context.book_id, account = self.plugin.library_db:accountKey(),
        }
    end
    if self.stage then self.rerun = true else self:_schedule(context.delay) end
    return true
end

function Sync:_verified(account)
    return active == self and not self.paused and account and account == self.verified_account
        and self.verified_dir == self.plugin.library_db.data_dir and self.verified_until
        and self.now() < self.verified_until
end

function Sync:_confirmConnection(account)
    self.verified_account = account
    self.verified_dir = self.plugin.library_db.data_dir
    self.verified_until = self.now() + math.min(60, self:interval_seconds())
    self.probe_failed = nil
end

-- Only consult local state here. This is also called on the UI thread by the
-- progress, time and annotation writers after the coordinator's service probe.
function Sync:isConnected()
    if active ~= self or self.paused then return false end
    return self:_verified(self.plugin.library_db:accountKey()) or self.plugin:isNetworkConnected()
end

function Sync:_probeRenewalAllowed(account, fingerprint)
    local last = last_probe_renewal
    return not last or last.account ~= account or last.fingerprint ~= fingerprint
        or last.data_dir ~= self.plugin.library_db.data_dir
        or self.now() - last.at >= PROBE_RENEWAL_COOLDOWN_SECONDS
end

function Sync:_noteProbeRenewal(account, fingerprint, failure_reason)
    last_probe_renewal = {
        at = self.now(), account = account, fingerprint = fingerprint,
        data_dir = self.plugin.library_db.data_dir, failure_reason = failure_reason,
    }
end

function Sync:_finish()
    self.stage = nil
    if self.rerun then
        self.rerun = nil
        self:_schedule()
    end
end

function Sync:_run()
    if self.stage then return end
    local plugin = self.plugin
    local account = plugin.library_db:accountKey()
    local attempt = self:_manualAttempt()
    if not account then self.explicit = nil; return end
    if self.explicit and self.explicit.account ~= account then self.explicit = nil end
    local progress = plugin.progress_sync
    if self.check_radio and progress:has_offline_movement() then
        progress:capture_for_reconnect()
    end
    if attempt and attempt.failure then
        self:_finishManual()
        attempt = self:_manualAttempt()
        if attempt or self.probe_failed == account then return end
    end
    -- A user tap may always try the bounded WeRead GET. Only scheduled
    -- connectivity checks may do so in the background on a radio with no
    -- reported link. Capturing a page turn never turns Wi-Fi on or polls it.
    local check_radio, refresh_probe = self.check_radio, self.refresh_probe
    self.check_radio, self.refresh_probe = nil, nil
    if not attempt and not self:isConnected()
        and not (check_radio and plugin:isWifiEnabledForSync()) then return end
    local settings = plugin.settings
    local with_time = settings:get("read_report", {}).enabled == true
    local with_annotations = settings:get("sync", {}).upload_annotations ~= false
    local explicit = self.explicit or {}
    local carry_conflicts = attempt and attempt.reopen_conflicts == true
        and not explicit.book_id
    local skip_books = attempt and attempt.deferred_books or nil
    if carry_conflicts or (skip_books and next(skip_books) ~= nil) then
        explicit = {
            manual = explicit.manual,
            pull_current = explicit.pull_current,
            resume_conflicts = explicit.resume_conflicts or carry_conflicts,
            book_id = explicit.book_id,
            account = explicit.account,
            skip_books = skip_books,
        }
    end
    explicit.retry_now = self.recheck
    local _, summary = progress:has_pending(explicit)
    local queued_book = plugin.library_db:pendingOfflineBook(with_time, with_annotations)
    local position_book
    local skipped_summary = skip_books and summary.book_id
        and skip_books[tostring(summary.book_id)] == true
    if summary.actionable > 0
        or ((explicit.manual or explicit.resume_conflicts) and not skipped_summary) then
        position_book = summary.book_id
    end
    local read_retry_after = self:_readWriteRetryAfter(account)
    if read_retry_after > 0 then
        -- A restarted coordinator may have only a single deferred row. Its
        -- database retry time hides it from the runnable-book query until due.
        self:_scheduleReadRetry(read_retry_after)
        local pending_time = with_time and plugin.library_db:pendingOfflineBook(true, false)
        if not pending_time and attempt and with_time and plugin.library_db.readTimeStatus then
            pending_time = plugin.library_db:readTimeStatus().pending > 0
        end
        if pending_time or summary.actionable > 0 then
            local note_book = with_annotations and plugin.library_db:pendingOfflineBook(false, true)
            if note_book and (refresh_probe or not self:_verified(account)) then
                if self.probe_failed ~= account then self:_probe(account, note_book) end
                return
            end
            local annotations = note_book and plugin:_offlineAnnotationCoordinator()
            if annotations then self.allow_data = true end
            local scheduled = annotations and annotations:drain() or false
            if attempt then
                attempt.failure = "service_busy"
                if not scheduled then self:_finishManual() end
            end
            return
        end
    end
    local repairs = with_annotations and plugin.offline_annotations
    local repair_book = repairs and repairs:pendingSourceBook()
    local book_id = explicit.book_id or position_book or queued_book or repair_book
    if not book_id or book_id == "" then
        self.explicit, self.recheck = nil, nil
        self:_finishManual()
        return
    end
    if refresh_probe or not self:_verified(account) then
        if self.probe_failed ~= account then self:_probe(account, book_id) end
        return
    end

    self.stage, self.stage_account = "progress", account
    self.explicit, self.recheck = nil, nil
    self.allow_data = false
    local generation = self.generation
    progress:reconcile_pending(function(result)
        if active ~= self or self.paused or generation ~= self.generation then return end
        if plugin.library_db:accountKey() ~= account then
            self:_invalidate()
            self:_schedule()
            return
        end
        self:_finish()
        -- A position write uses the same endpoint as a time report. Wait for
        -- its completion (which requests another pass) before starting time.
        local status = result and result.status
        local current = self:_manualAttempt()
        if current and status == "synced" then current.matched = true end
        if current and status == "conflict" and result.choice_required ~= true then
            current.reopen_conflicts = false
        end
        if status == "error" or (status == "deferred" and result.reason == "online_task_unavailable") then
            local failed_book = tostring(result and result.book_id or book_id or "")
            if failed_book ~= ""
                and type(plugin.library_db.deferPendingReadTimeForBook) == "function" then
                plugin.library_db:deferPendingReadTimeForBook(
                    failed_book, BOOK_RETRY_SECONDS)
            end
            if current then
                current.failure = "progress_failed"
            end
            -- The service probe was already confirmed. A catalog or
            -- book-position failure must not revoke the whole account.
            -- Located annotations use an independent endpoint and may proceed;
            -- this book's time remains delayed until progress is safe.
            self.allow_data = true
            self.time_needs_reconcile = nil
            local annotations = plugin:_offlineAnnotationCoordinator()
            local scheduled = with_annotations and annotations
                and annotations:drain() or false
            if current and not scheduled then self:_finishManual() end
            -- The immediate rerun may still process another book. Keep a
            -- separate delayed wakeup for this row's retry window rather
            -- than letting that earlier pass consume the only timer.
            self:_schedule()
            self:_schedule_book_retry(BOOK_RETRY_SECONDS)
            return
        end
        if status == "uploading" or status == "pulling" or status == "stale"
            or (status == "deferred" and result.reason == "busy") then return end
        self.allow_data = true
        self.time_needs_reconcile = nil
        local scheduled
        if with_time and queued_book then
            scheduled = plugin.read_report:drain(current ~= nil)
        end
        if with_annotations and (queued_book or repair_book) then
            local annotations = plugin:_offlineAnnotationCoordinator()
            if annotations then scheduled = annotations:drain() or scheduled end
        end
        if current and not scheduled and not self.due then self:_finishManual() end
    end, explicit)
end

function Sync:_probe(account, book_id)
    self.verified_until = nil
    self.allow_data = false
    self.stage, self.stage_account = "probe", account
    local generation = self.generation
    local data_dir = self.plugin.library_db.data_dir
    local complete = false
    local inline_fallback_attempted = false
    local client = self.plugin.client
    local auth_fingerprint = WorkerSettings.fingerprint(
        self.plugin.settings)
    local allow_renewal = self:_probeRenewalAllowed(account, auth_fingerprint)
    local previous_failure = not allow_renewal and last_probe_renewal.failure_reason
    local function inline_probe(can_renew)
        return probe_with_optional_renewal(
            client, book_id, can_renew == true, false)
    end
    local function local_failure_reason(reason)
        if reason == "low_memory" then return "probe_low_memory" end
        if reason == "worker_timeout" then return "probe_timeout" end
        if reason == "worker_unavailable" or reason == "worker_no_result" then
            return "probe_worker_unavailable"
        end
        return "probe_worker_failed"
    end
    local function finish(result, inline)
        if complete then return end
        -- A late callback belongs to the account and generation captured when
        -- the worker started. Never run its inline fallback (especially
        -- renewal) against a newly logged-in account or a replacement UI.
        if active ~= self or self.paused or self.generation ~= generation then
            return
        end
        if self.plugin.library_db:accountKey() ~= account
            or self.plugin.library_db.data_dir ~= data_dir
            or (not inline and WorkerSettings.fingerprint(self.plugin.settings) ~= auth_fingerprint) then
            complete = true
            self:_invalidate()
            self:_schedule()
            return
        end
        if not (result and result.ok)
            and self:_manualAttempt()
            and not inline_fallback_attempted then
            -- A timed-out/no-result child may already have sent renewal or be
            -- waiting on its verification GET. The bounded fallback remains
            -- read-only in that case. Renewal is safe only when no child ever
            -- started (low memory, unavailable runner, launch failure).
            local error_code = result and result.error
            local child_never_started = result and result.not_started == true
                or error_code == "low_memory"
                or error_code == "worker_unavailable"
            inline_fallback_attempted = true
            local ok, value = pcall(inline_probe,
                allow_renewal and child_never_started)
            result = {
                ok = ok,
                value = ok and value or {
                    ok = false,
                    reason = local_failure_reason(result and result.error),
                },
            }
        end
        complete = true
        self.stage = nil
        local value = result and result.ok and result.value or nil
        local renew_attempted = type(value) == "table"
            and value.renew_attempted == true
        local verified = value == true
            or (type(value) == "table" and value.ok == true)
        local failure_reason = type(value) == "table" and value.reason or nil
        local auth_merge_failed = false
        if type(value) == "table" and type(value.auth) == "table" then
            if not WorkerSettings.merge(
                self.plugin.settings, auth_fingerprint, value.auth) then
                verified = false
                failure_reason = "authentication_required"
                auth_merge_failed = true
            end
            value.auth = nil
        end
        if renew_attempted then
            self:_noteProbeRenewal(account,
                auth_merge_failed and auth_fingerprint
                    or WorkerSettings.fingerprint(self.plugin.settings), not verified and failure_reason or nil)
        elseif previous_failure and failure_reason == "authentication_required"
            and tonumber(value.auth_code) == -2012 then
            -- A cooldown defers renewal; the repeated access-cookie expiry
            -- says nothing new about why the last renewal did not finish.
            failure_reason = previous_failure
        end
        if verified then
            self:_confirmConnection(account)
            self.rerun = nil
            self:_schedule(0)
        else
            self.verified_account = nil
            -- A reconnect can arrive while the worker is still returning an
            -- older failure. Consume that newer check once, including for a
            -- waiting tap. A capture alone cannot trigger another probe.
            if self.rerun and self.check_radio then
                self.rerun = nil
                self:_schedule(0)
                return
            end
            self.probe_failed = account
            local attempt = self:_manualAttempt()
            if attempt then
                if failure_reason then
                    attempt.failure = failure_reason
                elseif result and result.ok then
                    attempt.failure = "response_unrecognized"
                else
                    attempt.failure = local_failure_reason(
                        result and result.error)
                end
                self:_finishManual()
            end
        end
    end
    if not self.worker:available() then
        -- Some ports have no subprocess runner. Use the same bounded read.
        local ok, value = pcall(inline_probe, allow_renewal)
        finish({ ok = ok, value = ok and value or {
            ok = false, reason = "service_unreachable",
        } }, true)
        return
    end
    local started, reason = self.worker:start{
        -- At most three bounded requests: initial GET, renewal POST, and the
        -- mandatory verification GET (6 s each plus fork/file overhead).
        kind = "sync_probe", timeout = 24,
        task = function(context)
            context.checkCancelled()
            return probe_with_optional_renewal(
                client, book_id, allow_renewal, true)
        end,
        on_done = finish,
    }
    if not started and not complete then
        if reason == "worker_busy" then
            self.stage = nil
            self.check_radio = true
            self:_schedule(1)
        else
            finish({ ok = false, error = reason, not_started = true })
        end
    end
end

function Sync:gate(kind, context)
    if active ~= self or self.paused then return false, "inactive" end
    local account = self.plugin.library_db:accountKey()
    if not account then return false, "authentication_required" end
    if not self:isConnected() then return false, "offline" end
    local is_read = kind == "weread_read_write"
    local live_time = is_read and context.operation == "live_reading_time"
    local live = live_time
        or (not is_read and context.operation == "live_annotation")
    if is_read then
        local read_retry_after = self:_readWriteRetryAfter(account)
        if read_retry_after > 0 then
            self:_scheduleReadRetry(read_retry_after)
            return false, "rate_limited"
        end
    end
    -- A fresh online mutation checks the service itself. Historical time
    -- shares the progress endpoint and still goes through reconnect comparison.
    if not live and not self:_verified(account) then return false, "probe_needed" end
    if not live and not (is_read and context.operation == "progress") and not self.allow_data then
        return false, "progress_pending"
    end
    if (is_read and read_writer) or (not is_read and annotation_writer) then
        return false, "writer_busy"
    end
    if is_read and context.operation ~= "progress" then
        local progress = self.plugin.progress_sync
        if live_time then
            -- The first normal tick can beat KOReader's NetworkConnected
            -- event. Settle this book's offline position before a live time
            -- POST is allowed to carry a local position to the server.
            if progress:has_offline_movement() then
                progress:capture_for_reconnect()
                self.probe_failed = nil
            end
            if progress:has_pending_for_book(context.book_id) then
                local blocked = type(progress.has_blocked_pending_for_book) == "function"
                    and progress:has_blocked_pending_for_book(context.book_id)
                self:_schedule()
                return false, blocked and "progress_conflict" or "progress_pending"
            end
        end
        if (not live and self.time_needs_reconcile) or self.stage == "progress"
            or progress.uploading or progress.reconciling or progress.pulling
            or (progress.awaiting_choice and progress:awaiting_choice(context.book_id)) then
            return false, "progress_pending"
        end
    end
    local token = {}
    local generation, data_dir = self.generation, self.plugin.library_db.data_dir
    if is_read then read_writer = token else annotation_writer = token end
    return true, function(outcome)
        if is_read and read_writer == token then read_writer = nil
        elseif not is_read and annotation_writer == token then annotation_writer = nil
        else return end
        local same_account = active and active.plugin.library_db:accountKey() == account
            and active.plugin.library_db.data_dir == data_dir
        if not same_account or not outcome then
            if active then active:_schedule() end
            return
        end
        local error_kind = outcome.error_kind
        local time_row = is_read and context.operation ~= "progress"
        -- The reporter can arm the next historical slice directly on receipt.
        -- Reconcile any local position captured during this write before its
        -- successor acquires the gate, including when the queue changes books.
        if time_row then active.time_needs_reconcile = true end
        if is_read and error_kind == "rate_limited" then
            active:_setReadWriteRateLimit(account, outcome.retry_after)
        elseif time_row and error_kind == "context" then
            active:_schedule_book_retry(
                tonumber(outcome.retry_after) or CONTEXT_RETRY_SECONDS)
        end
        local ambiguous = (time_row or not is_read) and outcome.write_attempted == true
            and (error_kind == "transport" or error_kind == "unknown"
                or error_kind == "job" or error_kind == "task")
        local held_row = ambiguous
            or (time_row and (error_kind == "rejected" or error_kind == "context"))
            or (not is_read and outcome.rejected_held == true)
        local attempt = active:_manualAttempt()
        if attempt then
            if outcome.accepted == true then
                attempt.accepted = true
            elseif error_kind == "receipt_not_saved" then
                attempt.failure = "receipt_not_saved"
            elseif time_row and error_kind == "context" then
                attempt.row_reason = "time_position_pending"
            elseif error_kind == "authentication" then
                attempt.failure = outcome.auth_renewed and "login_renewed"
                    or outcome.renewal_failure_reason or "authentication_required"
            elseif error_kind == "rate_limited" then
                attempt.failure = "service_busy"
            elseif error_kind == "transport" and outcome.write_attempted == false then
                attempt.failure = "service_unreachable"
            elseif not held_row and error_kind ~= "empty_queue"
                and error_kind ~= "queue_changed"
                and error_kind ~= "position_unavailable" then
                attempt.failure = "unconfirmed"
            end
        end
        if outcome.accepted == true then
            if active == self and not self.paused and generation == self.generation then
                self:_confirmConnection(account)
            elseif active ~= self and not active.paused and not active:_verified(account) then
                -- The visible surface needs its own probe to continue a
                -- transfer whose previous write finished during handoff.
                active.check_radio, active.probe_failed = true, nil
            end
        elseif error_kind == "transport" or error_kind == "authentication"
            or (not time_row and error_kind == "context") then
            -- A failed live write left this book's position unconfirmed.
            -- A delayed callback from another reader must not capture here.
            if live_time and active == self and not self.paused and self.generation == generation
                and tostring(active.plugin.progress_sync.current_book_id or "") == tostring(context.book_id) then
                active.plugin.progress_sync:capture_for_reconnect()
            end
            active:_invalidate()
            -- An uncertain POST is held individually. Probe before replaying
            -- the next item, so a single lost reply doesn't stall the account.
            if not ambiguous and not outcome.auth_renewed then active.probe_failed = account end
        end
        if active then active:_schedule() end
    end
end

return Sync
