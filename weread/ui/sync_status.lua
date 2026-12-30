local PluginUtil = require("weread.lib.plugin_util")
local ReadStats = require("weread.lib.read_stats")
local SyncStatus = require("weread.lib.sync_status")
local _ = PluginUtil.tr
local T = PluginUtil.T

local M = {}
local addStatusText
local DAY_SECONDS = 24 * 60 * 60

local function confirmedTime(timestamp)
    local date = os.date("%Y-%m-%d", timestamp)
    if date == os.date("%Y-%m-%d") then
        return T(_("Today at %1"), os.date("%H:%M", timestamp))
    end
    return os.date("%Y-%m-%d %H:%M", timestamp)
end

local function summary(status)
    if status.state == "signed_out" then return _("Not logged in") end
    if status.state == "unavailable" then return _("Sync status unavailable") end
    if status.state == "conflict" then
        return T(_("Progress conflicts: %1"), status.conflict_count)
    end
    if status.state == "unknown" then return _("Records need verification") end
    if status.state == "review" then return _("Records need review") end
    if status.state == "pending" then
        local parts = {}
        if status.pending_seconds >= 60 then
            parts[#parts + 1] = T(_("%1 min"), math.floor(status.pending_seconds / 60))
        elseif status.pending_seconds > 0 then
            parts[#parts + 1] = T(_("%1 s"), status.pending_seconds)
        end
        if status.pending_annotations > 0 then
            parts[#parts + 1] = T(_("annotations: %1"), status.pending_annotations)
        end
        if status.pending_progress > 0 then
            parts[#parts + 1] = T(_("book progress: %1"), status.pending_progress)
        end
        local review_count = (status.review_time_count or 0)
            + (status.unknown_annotations or 0)
            + (status.rejected_annotations or 0)
        if review_count > 0 then
            parts[#parts + 1] = T(_("to review: %1"), review_count)
        end
        return T(_("Pending %1"), table.concat(parts, " · "))
    end
    if status.state == "synced" then
        return T(_("Synced · %1"), confirmedTime(status.last_confirmed_at))
    end
    return _("Nothing pending")
end

function M:getOfflineSyncStatusText()
    return T(_("WeRead  %1"), summary(SyncStatus.get(self)))
end

local result_messages = {
    uploaded = "Sync complete. WeRead returned success receipts for all pending records.",
    empty = "No records are waiting to upload.",
    matched = "Reading progress matches WeRead. Nothing to upload.",
    offline = "Offline. Pending records stay on this device.",
    unreachable = "Could not reach WeRead. Check your connection and login, then try again.",
    authentication_required = "WeRead declined this login. Open Saved account in the WeRead menu to scan again.",
    service_unreachable = "The WeRead connection failed or timed out. Your records are saved.",
    service_busy = "WeRead is temporarily unavailable or limiting requests. Your records are saved.",
    response_rejected = "WeRead responded but declined the progress request.",
    response_unrecognized = "WeRead responded without recognizable reading progress.",
    probe_low_memory = "KOReader had too little memory to run the connection check.",
    probe_timeout = "The background connection check timed out.",
    probe_worker_unavailable = "KOReader could not start the background connection check.",
    probe_worker_failed = "The background connection check did not finish.",
    unconfirmed = "WeRead did not confirm the upload.",
    receipt_not_saved = "WeRead replied successfully, but this Kindle could not save the receipt. Check the record before retrying.",
    progress_failed = "Could not sync reading progress with WeRead.",
    choice_stale = "Progress changed while choosing. Your selection was not applied; sync again to check.",
    unknown = "The upload result is uncertain. Check these records in WeRead before retrying.",
    conflict = "Sync paused. Choose which reading progress to keep to continue.",
    pending = "Pending records are saved. Open Review records for details by book.",
    partial = "Part of the upload received success receipts. The remaining records are listed below.",
    locate_annotations = "The remaining annotations need a location. Review records shows the book and reason.",
    annotation_catalog_login = "WeRead asked for a valid login to load the chapter catalog. Your annotations are saved.",
    annotation_catalog_unavailable = "WeRead could not provide the chapter catalog. Your annotations are saved for retry.",
    login_renewed = "WeRead renewed the login. Pending records will be tried again.",
    time_position_pending = "Reading time is saved. The book's current cloud position could not be confirmed.",
    uploaded_with_review = "New uploads received success receipts. Some earlier records still need review.",
    review = "Some records need review before they can be handled.",
    unavailable = "Sync status unavailable",
}

function M:showManualSyncResult(reason, status)
    if reason == "started" then
        local Notification = require("ui/widget/notification")
        Notification:notify(_("Syncing with WeRead…"), Notification.SOURCE_ALWAYS_SHOW)
        return
    end
    status = status or SyncStatus.get(self)
    local message = _(result_messages[reason] or result_messages.pending)
    if (status.newly_confirmed_seconds or 0) > 0 then
        message = message .. "\n" .. T(_("Reading-time success receipts during this sync: %1 s"), status.newly_confirmed_seconds)
    end
    if status.available and (status.state == "pending" or status.state == "unknown" or status.state == "conflict") then
        if status.pending_seconds > 0 and self.settings:get("read_report", {}).enabled ~= true then
            message = message .. "\n" .. _("Reading time reporting is turned off.")
        end
        if status.pending_annotations > 0 and self.settings:get("sync", {}).upload_annotations == false then
            message = message .. "\n" .. _("Annotation uploading is turned off.")
        end
        if status.state == "pending" or status.state == "conflict" then
            message = message .. "\n" .. summary(status)
        end
    end
    local review_count = (status.review_time_count or 0)
        + (status.unknown_annotations or 0)
        + (status.rejected_annotations or 0)
    if review_count > 0 then
        message = message .. "\n" .. T(_("Records waiting for review: %1"), review_count)
    end
    if (status.unlocated_annotations or 0) > 0 then
        message = message .. "\n" .. T(_("%1 annotations still need a text location."), status.unlocated_annotations)
    end
    self:showInfo(message)
end

local function lastAttemptText(db)
    local last = db and db.lastManualSyncResult and db:lastManualSyncResult()
    if last and last.at and result_messages[last.reason] then
        return T(_("Last manual sync (%1): %2"), confirmedTime(last.at), _(result_messages[last.reason]))
    end
end

local function lastReceiptText(db)
    local receipts = db:readTimeReceipts()
    if receipts.last_time then
        return T(_("Last reading-time receipt: %1"), confirmedTime(receipts.last_time))
    end
end

local function details(status, db)
    if not status.available then return summary(status) end
    local lines = {}
    if status.state ~= "pending" then
        lines = { summary(status), "" }
    end
    lines[#lines + 1] = T(_("Reading time pending: %1 s"), status.pending_seconds)
    lines[#lines + 1] = T(_("Highlights and notes pending: %1"), status.pending_annotations)
    if (status.unlocated_annotations or 0) > 0 then
        lines[#lines + 1] = T(_("%1 annotations need a text location. See Review records for the reason."), status.unlocated_annotations)
    end
    lines[#lines + 1] = T(_("Books with progress pending: %1"), status.pending_progress)
    for _i, book in ipairs(status.conflicts) do
        lines[#lines + 1] = T(_("Progress conflict: %1"), book.title or book.book_id)
    end
    if #status.conflicts > 0 then
        lines[#lines + 1] = _("Select Upload now to choose which progress to keep.")
    end
    if status.unknown_seconds > 0 or status.unknown_annotations > 0 then
        lines[#lines + 1] = T(_("Unconfirmed by WeRead: %1 s, %2 annotations"),
            status.unknown_seconds, status.unknown_annotations)
        lines[#lines + 1] = _("Check these records in WeRead.")
    end
    if (status.rejected_seconds or 0) > 0 or (status.rejected_annotations or 0) > 0 then
        if (status.rejected_seconds or 0) > 0 then
            lines[#lines + 1] = T(_("Rejected reading time: %1 s"), status.rejected_seconds)
        end
        if (status.rejected_annotations or 0) > 0 then
            lines[#lines + 1] = T(_("Rejected annotations: %1"), status.rejected_annotations)
        end
        lines[#lines + 1] = _("Rejected records will not block newer uploads.")
    end
    if db and (status.pending_seconds or 0) > 0 then
        local receipt = lastReceiptText(db)
        if receipt then lines[#lines + 1] = receipt end
    end
    if status.last_confirmed_at and status.state ~= "synced" then
        lines[#lines + 1] = T(_("Last fully confirmed: %1"), confirmedTime(status.last_confirmed_at))
    end
    local last = lastAttemptText(db)
    if last then lines[#lines + 1] = last end
    return table.concat(lines, "\n")
end

local function duration(seconds)
    seconds = math.max(0, math.floor(tonumber(seconds) or 0))
    if seconds < 60 then return T(_("%1 s"), seconds) end
    local hours = math.floor(seconds / 3600)
    local minutes = math.floor(seconds % 3600 / 60)
    local parts = {}
    if hours > 0 then parts[#parts + 1] = T(_("%1 h"), hours) end
    if minutes > 0 then parts[#parts + 1] = T(_("%1 min"), minutes) end
    if seconds % 60 > 0 then parts[#parts + 1] = T(_("%1 s"), seconds % 60) end
    return table.concat(parts, " ")
end

local function recentDays(now)
    local days, months = {}, {}
    for offset = 6, 0, -1 do
        local timestamp = now - offset * DAY_SECONDS
        local day = ReadStats.cst_fmt("%Y-%m-%d", timestamp)
        local month = ReadStats.cst_fmt("%Y-%m", timestamp)
        days[#days + 1] = { day = day, month = month }
        months[month] = ReadStats.period_start("monthly", timestamp)
    end
    local ordered_months = {}
    for month, base_time in pairs(months) do
        ordered_months[#ordered_months + 1] = { month = month, base_time = base_time }
    end
    table.sort(ordered_months, function(left, right) return left.base_time < right.base_time end)
    return days, ordered_months
end

local function receiptMap(rows)
    local mapped = {}
    for _i, row in ipairs(type(rows) == "table" and rows or {}) do
        local day = type(row.day) == "string" and row.day or nil
        if day then
            mapped[day] = {
                online_seconds = math.max(0, tonumber(row.online_seconds) or 0),
                replay_seconds = math.max(0, tonumber(row.replay_seconds) or 0),
            }
        end
    end
    return mapped
end

local function cloudDays(client, months)
    local values, month_state = {}, {}
    for _i, item in ipairs(months) do
        local ok, raw = pcall(client.get_read_stats, client, "monthly", item.base_time)
        local errcode = type(raw) == "table" and tonumber(raw.errcode) or nil
        local base_time = type(raw) == "table" and tonumber(raw.baseTime) or nil
        if not ok or type(raw) ~= "table" or (errcode and errcode ~= 0)
            or not base_time or base_time ~= base_time
            or math.abs(base_time) == math.huge
            or ReadStats.cst_fmt("%Y-%m", base_time) ~= item.month then
            month_state[item.month] = "failed"
        elseif type(raw.readTimes) ~= "table" then
            month_state[item.month] = "missing"
        else
            local month_values, valid = {}, true
            for key, seconds in pairs(raw.readTimes) do
                local timestamp = tonumber(key)
                local value = tonumber(seconds)
                if not timestamp or timestamp ~= timestamp or math.abs(timestamp) == math.huge
                    or timestamp <= 0 or timestamp % 1 ~= 0
                    or not value or value ~= value or math.abs(value) == math.huge
                    or value < 0
                    or ReadStats.cst_fmt("%Y-%m", timestamp) ~= item.month then
                    valid = false
                    break
                else
                    local day = ReadStats.cst_fmt("%Y-%m-%d", timestamp)
                    month_values[day] = (month_values[day] or 0) + value
                end
            end
            month_state[item.month] = valid and "available" or "failed"
            if valid then
                for day, value in pairs(month_values) do values[day] = value end
            end
        end
    end
    return values, month_state
end

local function reconciliationText(days, measured, recorded, received, cloud_values, month_state, api_available)
    local recorded_by_day, received_by_day = receiptMap(recorded), receiptMap(received)
    local lines = {
        _("Kindle measures reading time before upload. Recorded intervals are available from this update onward. Dates use Beijing time."),
        _("Older records use the queue date. Seconds with no known recording date appear only under receipts."),
        _("WeRead reports one daily total for all your devices. Compare it before and after an upload to see the change."),
        "",
    }
    for _i, item in ipairs(days) do
        local captured = recorded_by_day[item.day]
        local captured_text = captured and duration(captured.online_seconds + captured.replay_seconds) or "—"
        local local_row = received_by_day[item.day]
        local local_text
        if local_row then
            local total = local_row.online_seconds + local_row.replay_seconds
            local_text = T(_("local receipt %1 (online %2, replay %3)"),
                duration(total), duration(local_row.online_seconds), duration(local_row.replay_seconds))
        else
            local_text = received and _("no local receipt this day") or _("local receipts unavailable")
        end
        local cloud_text
        if not api_available then
            cloud_text = _("cloud statistics need the official API key")
        elseif month_state[item.month] == "failed" then
            cloud_text = _("cloud statistics unavailable")
        elseif cloud_values[item.day] ~= nil then
            cloud_text = T(_("cloud all-device %1"), duration(cloud_values[item.day]))
        else
            cloud_text = _("cloud daily detail unavailable")
        end
        lines[#lines + 1] = T(_("%1  Receipts by reading day %2 · %3"), item.day, captured_text, cloud_text)
        if measured and measured[item.day] then
            local_text = T(_("Kindle measured %1"), duration(measured[item.day])) .. " · " .. local_text
        end
        lines[#lines + 1] = local_text
    end
    return table.concat(lines, "\n")
end

function M:showReadingTimeReconciliation(now, latest)
    local account_key = self.library_db and self.library_db:accountKey()
    if not account_key then
        self:showInfo(_("Reading-time comparison is unavailable while signed out."))
        return false
    end
    now = tonumber(now) or os.time()
    latest = latest or now
    local days, months = recentDays(now)
    local since = now - 6 * DAY_SECONDS
    local measured = self.library_db:readingTimeRecordedDays(since, now)
    local recorded = self.library_db:readingTimeReceiptDays(since, "captured", now)
    local received = self.library_db:readingTimeReceiptDays(since, "received", now)
    local api_available = self.settings:is_api_configured()
    local function show(cloud_values, month_state)
        if self.library_db:accountKey() ~= account_key then return end
        local UIManager = require("ui/uimanager")
        local dialog
        local function changeWeek(offset)
            UIManager:close(dialog)
            if self.library_db:accountKey() == account_key then
                self:showReadingTimeReconciliation(now + offset * 7 * DAY_SECONDS, latest)
            end
        end
        dialog = require("ui/widget/buttondialog"):new{
            title = _("Reading-time comparison"),
            use_info_style = false,
            width_factor = 0.88,
            buttons = {{
                { id = "close", text = _("Close"), callback = function() UIManager:close(dialog) end },
                { id = "previous_week", text = _("Previous 7 days"), callback = function() changeWeek(-1) end },
                { id = "next_week", text = _("Next 7 days"), enabled = now < latest,
                    callback = function() if now < latest then changeWeek(1) end end },
            }},
        }
        addStatusText(dialog, reconciliationText(
            days, measured, recorded, received, cloud_values, month_state, api_available))
        UIManager:show(dialog)
    end
    if not api_available then
        show({}, {})
        return true
    end
    self:showBusy(_("Loading cloud reading time..."))
    local started = self:runOnlineTask(_("Compare cloud reading time"), function()
        if self.library_db:accountKey() ~= account_key then
            self:closeBusy()
            return
        end
        local values, state = cloudDays(self.client, months)
        self:closeBusy()
        show(values, state)
    end, nil, {
        is_connected = function() return true end,
        silent_offline = true,
    })
    if not started then
        self:closeBusy()
        local unavailable = {}
        for _, month in ipairs(months) do unavailable[month.month] = "failed" end
        show({}, unavailable)
    end
    return started
end

local function reviewText(record, index, total)
    local state = record.reason == "receipt_not_saved" and _("WeRead returned a success receipt")
        or record.state == "unknown"
        and _("WeRead reply was not received") or _("WeRead rejected this record")
    local when = record.created_at and record.created_at > 0
        and os.date("%Y-%m-%d %H:%M", record.created_at) or _("Unknown time")
    return table.concat({
        T(_("Record %1 of %2"), index, total),
        T(_("Book: %1"), record.title or record.book_id),
        T(_("Reading time: %1 s"), record.elapsed_seconds or 0),
        T(_("Recorded at: %1"), when),
        T(_("Status: %1"), state),
        T(_("Reason: %1"), record.reason == "receipt_not_saved" and _("The receipt could not be saved on this Kindle.")
            or record.reason or _("Unknown")),
    }, "\n")
end

local function addReviewText(dialog, text)
    local width = dialog:getAddedWidgetAvailableWidth()
    local face = require("ui/font"):getFace("cfont", 20)
    local measurement = require("ui/widget/textboxwidget"):new{
        text = text, width = width, face = face, auto_para_direction = true,
    }
    local height = math.min(measurement:getSize().h,
        math.floor(require("device").screen:getHeight() * 0.38))
    measurement:free()
    local body = require("ui/widget/scrolltextwidget"):new{
        text = text, width = width, face = face, auto_para_direction = true,
        height = height, dialog = dialog,
    }
    body.not_focusable = true
    dialog:addWidget(body)
    return body
end

function M:showReadTimeReview(records, index)
    local database_mode = records == nil and self.library_db
        and type(self.library_db.readTimeReviewPage) == "function"
    local review_status = database_mode and SyncStatus.get(self) or nil
    local account_key = database_mode and review_status.account_key or nil
    local record, total
    local function loadPage(cursor_id, direction)
        if self.library_db:accountKey() ~= account_key then return false end
        local selected, position, count = self.library_db:readTimeReviewPage(
            cursor_id, direction)
        if not selected then return false end
        if record and record.book_id == selected.book_id then
            selected.title = record.title
        else
            selected = SyncStatus.reviewRecord(self, review_status, selected)
            if not selected then return false end
        end
        record, index, total = selected, position, count
        return true
    end
    if database_mode then
        if not review_status.available or not loadPage(nil, "first") then
            self:showInfo(_("No reading-time records need review."))
            return
        end
    else
        if records == nil then
            records = SyncStatus.reviewRecords(self, SyncStatus.get(self))
        end
        index = math.max(1, math.min(tonumber(index) or 1, #records))
        record, total = records[index], #records
    end
    if not record then
        self:showInfo(_("No reading-time records need review."))
        return
    end
    local UIManager = require("ui/uimanager")
    local dialog
    local body
    local render
    local function accountChanged()
        if not database_mode or self.library_db:accountKey() == account_key then
            return false
        end
        UIManager:close(dialog)
        self:showInfo(_("The record changed before it could be updated. Reopen sync status."))
        return true
    end
    local function move(direction)
        if accountChanged() then return end
        if database_mode then
            if not loadPage(record.id, direction) then return end
        elseif direction == "previous" then
            index = index - 1
            record = records[index]
        else
            index = index + 1
            record = records[index]
        end
        render()
    end
    local function confirmAction(kind)
        local retry = kind == "retry"
        local warning = retry
            and _("Retrying may add the same reading time twice if WeRead received the earlier request. Continue only after checking WeRead.")
            or _("Marking this handled removes it from the local review list without uploading it. Continue?")
        local confirm
        confirm = require("ui/widget/confirmbox"):new{
            text = warning,
            ok_text = retry and _("Retry anyway") or _("Mark handled"),
            keep_dialog_open = true, -- Close before opening the next screen.
            ok_callback = self:safeCallback(retry and _("Retry anyway") or _("Mark handled"), function()
                UIManager:close(confirm)
                local ok
                if retry then
                    ok = self.library_db:retryReadTimeReview(record)
                else
                    ok = self.library_db:dismissReadTimeReview(record)
                end
                if not ok then
                    self:showInfo(_("The record changed before it could be updated. Reopen sync status."))
                    return
                end
                SyncStatus.invalidateOffline(self.settings)
                if retry then
                    UIManager:close(dialog)
                    self:syncOfflineNow()
                elseif database_mode then
                    local removed_id = record.id
                    if loadPage(removed_id, "next")
                        or loadPage(removed_id, "previous") then
                        render()
                    else
                        UIManager:close(dialog)
                        self:showInfo(_("No reading-time records need review."))
                    end
                else
                    for row_index, row in ipairs(records) do
                        if row == record then
                            table.remove(records, row_index)
                            index = math.min(index, #records)
                            break
                        end
                    end
                    if #records == 0 then
                        UIManager:close(dialog)
                        self:showInfo(_("No reading-time records need review."))
                    else
                        render()
                    end
                end
            end),
        }
        UIManager:show(confirm)
    end
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Reading-time review"),
        use_info_style = false,
        width_factor = 0.86,
        buttons = {
            {
                { id = "previous", text = _("Previous"), enabled = index > 1,
                    callback = function() move("previous") end },
                { id = "next", text = _("Next"), enabled = index < total,
                    callback = function() move("next") end },
            },
            {
                { id = "close", text = _("Close"), callback = function() UIManager:close(dialog) end },
                { id = "handled", text = _("Mark handled"), callback = function() confirmAction("dismiss") end },
                { id = "retry", text = _("Retry anyway"), callback = function() confirmAction("retry") end },
            },
        },
    }
    body = addReviewText(dialog, reviewText(record, index, total))
    render = function()
        if not database_mode then
            record, total = records[index], #records
        end
        body.text = reviewText(record, index, total)
        body.text_widget:setText(body.text)
        body:resetScroll()
        body:updateScrollBar()
        dialog:getButtonById("previous"):enableDisable(index > 1)
        dialog:getButtonById("next"):enableDisable(index < total)
        UIManager:setDirty(dialog, "ui")
    end
    render()
    UIManager:show(dialog)
end

local location_reasons = {
    missing_source = "The chapter source text is missing.",
    missing_source_version = "The source edition could not be verified.",
    unmapped_document = "The local file could not be matched to its WeRead edition.",
    unmapped_chapter = "The original chapter could not be identified.",
    ambiguous_chapter = "More than one chapter matches.",
    ambiguous_selection = "The selection could not be matched uniquely.",
    cross_chapter_selection = "The selection spans multiple chapters.",
    missing_selection = "The saved selection is incomplete.",
    position_pending = "A verified text location is not available yet.",
}

local annotation_review_reasons = {
    rejected = "WeRead rejected this annotation.",
    unknown = "WeRead reply was not received.",
    interrupted_inflight = "Sync was interrupted before WeRead replied.",
    worker_no_result = "Background upload ended without a response.",
    legacy_missing_remote_id = "Older sync record is missing its WeRead ID.",
    legacy_replacement_unverified = "Older replacement could not be verified automatically.",
    legacy_remote_payload_unverified = "Older edited note is missing historical WeRead deletion coordinates.",
    legacy_split_ambiguous = "Older resize records could not be paired automatically.",
    missing_remote_payload = "Stored WeRead coordinates for remote deletion are missing.",
    remote_id_unknown = "The WeRead cloud ID for this annotation is unknown.",
    unlinked_remote_modified = "This annotation was changed after an unlinked cloud confirmation or ignore.",
}

local function annotationOperationInfo(record)
    local reason = tostring(record.reason or "")
    local state = tostring(record.sync_state or "")
    local present = record.present ~= false
    local has_remote = tostring(record.remote_id or "") ~= ""
    local has_replacement = tostring(record.replacement_id or "") ~= ""
    if reason == "legacy_remote_payload_unverified"
        or reason == "legacy_replacement_unverified"
        or reason == "legacy_split_ambiguous"
        or reason == "legacy_missing_remote_id" then
        local retry_label = has_replacement and _("Retry removing old version")
            or (not present and _("Retry delete"))
            or _("Retry upload")
        return {
            action_label = _("Historical record needs verification"),
            retry_label = retry_label,
            retry_warning = _("Retry syncing this historical record with WeRead now? Check WeRead first before continuing."),
        }
    end
    if state == "replace_delete_unknown" or has_replacement then
        return {
            action_label = _("Waiting to remove previous cloud version"),
            retry_label = _("Retry removing old version"),
            retry_warning = _("Retry deleting the previous version in WeRead? Continue only after checking whether the older copy still exists."),
        }
    end
    if state == "delete_unknown" or not present then
        return {
            action_label = has_remote
                and _("Waiting to delete cloud annotation")
                or _("Local deletion could not be linked to a WeRead ID"),
            retry_label = _("Retry delete"),
            retry_warning = _("Retry deleting this annotation in WeRead now? Continue only after checking WeRead."),
        }
    end
    if has_remote then
        return {
            action_label = state == "rejected"
                and _("Updating cloud annotation failed")
                or _("Update result unconfirmed"),
            retry_label = _("Retry update"),
            retry_warning = _("Retry uploading the updated annotation to WeRead now? Check WeRead first to avoid duplicates."),
        }
    end
    return {
        action_label = state == "rejected"
            and _("Uploading new annotation failed")
            or _("Upload result unconfirmed"),
        retry_label = _("Retry upload"),
        retry_warning = _("Retry uploading this annotation to WeRead now? Check WeRead first to avoid duplicates."),
    }
end

local function annotationReviewSummary(record)
    local label = record.sync_state == "rejected"
        and _("Rejected annotation") or _("Unconfirmed annotation")
    local reason = _(annotation_review_reasons[record.reason] or record.reason or "unknown")
    local snippet = (type(record.note) == "string" and record.note ~= "") and record.note
        or (type(record.text) == "string" and record.text ~= "") and record.text or ""
    if snippet ~= "" then
        return T(_("%1 (%2): %3"), label, reason, snippet)
    end
    return T(_("%1: %2"), label, reason)
end

local function annotationReviewDetail(record, index, total)
    local status_label = record.sync_state == "rejected"
        and _("Rejected annotation") or _("Unconfirmed annotation")
    local op = annotationOperationInfo(record)
    local reason = _(annotation_review_reasons[record.reason] or record.reason or "unknown")
    local lines = {
        T(_("Record %1 of %2"), index, total),
        T(_("Book: %1"), record.title or record.book_id),
        T(_("Status: %1"), status_label),
        T(_("Pending action: %1"), op.action_label),
        T(_("Reason: %1"), reason),
    }
    if type(record.text) == "string" and record.text ~= "" then
        lines[#lines + 1] = T(_("Highlight: %1"), record.text)
    end
    if type(record.note) == "string" and record.note ~= "" then
        lines[#lines + 1] = T(_("Note: %1"), record.note)
    end
    return table.concat(lines, "\n")
end

function M:showAnnotationReview(records, index)
    local database_mode = records == nil and self.library_db
        and type(self.library_db.annotationReviewPage) == "function"
    local status = SyncStatus.get(self)
    local account_key = database_mode and status.account_key
        or (self.library_db and self.library_db:accountKey())
    local titles = {}
    local function attachTitle(item)
        if not item then return nil end
        local id = tostring(item.book_id or "")
        if item.title and item.title ~= "" then
            titles[id] = item.title
            return item
        end
        if titles[id] == nil then
            if status.available and SyncStatus.reviewRecord(self, status, item) then
                titles[id] = item.title
            else
                titles[id] = id
                item.title = id
            end
        else
            item.title = titles[id]
        end
        return item
    end
    local record, total
    local function loadPage(cursor, direction)
        if not self.library_db or self.library_db:accountKey() ~= account_key then
            return false
        end
        local selected, position, count = self.library_db:annotationReviewPage(
            cursor, direction)
        if not selected then return false end
        attachTitle(selected)
        record, index, total = selected, position, count
        return true
    end
    if database_mode then
        if not status.available or not loadPage(nil, "first") then
            self:showInfo(_("No annotation records need review."))
            return
        end
    else
        if records == nil then
            if not status.available or not self.library_db
                or type(self.library_db.listAnnotationReview) ~= "function" then
                self:showInfo(_("No annotation records need review."))
                return
            end
            records = self.library_db:listAnnotationReview()
            for _, item in ipairs(records) do
                attachTitle(item)
            end
        end
        if type(records) ~= "table" or #records == 0 then
            self:showInfo(_("No annotation records need review."))
            return
        end
        index = math.max(1, math.min(tonumber(index) or 1, #records))
        record, total = attachTitle(records[index]), #records
    end
    if not record then
        self:showInfo(_("No annotation records need review."))
        return
    end
    local UIManager = require("ui/uimanager")
    local dialog
    local body
    local render
    local function accountChanged()
        if not self.library_db or self.library_db:accountKey() == account_key then
            return false
        end
        UIManager:close(dialog)
        self:showInfo(_("The record changed before it could be updated. Reopen sync status."))
        return true
    end
    local function move(direction)
        if accountChanged() then return end
        if database_mode then
            local cursor = {
                updated_at = record.updated_at,
                book_id = record.book_id,
                local_id = record.local_id,
            }
            if not loadPage(cursor, direction) then return end
        elseif direction == "previous" then
            index = math.max(1, index - 1)
            record = attachTitle(records[index])
        else
            index = math.min(#records, index + 1)
            record = attachTitle(records[index])
        end
        render()
    end
    local function confirmAction(action)
        if accountChanged() then return end
        local op = annotationOperationInfo(record)
        local snippet = (type(record.note) == "string" and record.note ~= "") and record.note
            or (type(record.text) == "string" and record.text ~= "") and record.text
            or tostring(record.local_id or "")
        local header = T(_("Book: %1"), record.title or record.book_id)
            .. "\n" .. snippet .. "\n\n"
        local warning, ok_text
        if action == "confirm" then
            warning = header .. _("Mark this annotation as confirmed in WeRead without uploading or deleting again?")
            ok_text = _("Confirmed in WeRead")
        elseif action == "retry" then
            warning = header .. op.retry_warning
            ok_text = op.retry_label
        else
            warning = header .. _("Remove this annotation from the review list without modifying WeRead? Your local copy stays on this device.")
            ok_text = _("Ignore")
        end
        local confirm
        confirm = require("ui/widget/confirmbox"):new{
            text = warning,
            ok_text = ok_text,
            keep_dialog_open = true,
            ok_callback = self:safeCallback(ok_text, function()
                UIManager:close(confirm)
                if accountChanged() then return end
                local ok, err
                if action == "confirm" then
                    ok, err = self.library_db:confirmAnnotationReview(record)
                elseif action == "retry" then
                    ok, err = self.library_db:retryAnnotationReview(record)
                else
                    ok, err = self.library_db:dismissAnnotationReview(record)
                end
                if not ok then
                    if err == "missing_remote_payload" then
                        self:showInfo(_("Stored WeRead coordinates for remote deletion are missing. Check this annotation in WeRead, then mark it confirmed or ignore it."))
                    elseif err == "missing_remote_id" then
                        self:showInfo(_("This annotation is missing its WeRead ID, so automatic deletion cannot run. Delete it in WeRead if present, then mark it confirmed or ignore it."))
                    elseif err == "missing_remote_kind" then
                        self:showInfo(_("The WeRead annotation type for this older record is unknown. Check it in WeRead, then mark it confirmed or ignore it."))
                    else
                        self:showInfo(_("The record changed before it could be updated. Reopen sync status."))
                    end
                    return
                end
                SyncStatus.invalidateOffline(self.settings)
                if action == "retry" then
                    UIManager:close(dialog)
                    self:syncOfflineNow()
                    return
                end
                if database_mode then
                    local removed_cursor = {
                        updated_at = record.updated_at,
                        book_id = record.book_id,
                        local_id = record.local_id,
                    }
                    if loadPage(removed_cursor, "next")
                        or loadPage(removed_cursor, "previous") then
                        render()
                    else
                        UIManager:close(dialog)
                        self:showInfo(_("No annotation records need review."))
                    end
                else
                    table.remove(records, index)
                    if #records == 0 then
                        UIManager:close(dialog)
                        self:showInfo(_("No annotation records need review."))
                    else
                        index = math.min(index, #records)
                        record, total = attachTitle(records[index]), #records
                        render()
                    end
                end
            end),
        }
        UIManager:show(confirm)
    end
    local initial_op = annotationOperationInfo(record)
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Annotation review"),
        use_info_style = false,
        width_factor = 0.86,
        buttons = {
            {
                { id = "previous", text = _("Previous"), enabled = index > 1,
                    callback = function() move("previous") end },
                { id = "next", text = _("Next"), enabled = index < total,
                    callback = function() move("next") end },
            },
            {
                { id = "confirm", text = _("Confirmed in WeRead"),
                    callback = function() confirmAction("confirm") end },
                { id = "retry", text = initial_op.retry_label,
                    callback = function() confirmAction("retry") end },
            },
            {
                { id = "close", text = _("Close"),
                    callback = function() UIManager:close(dialog) end },
                { id = "dismiss", text = _("Ignore"),
                    callback = function() confirmAction("dismiss") end },
            },
        },
    }
    body = addReviewText(dialog, annotationReviewDetail(record, index, total))
    render = function()
        if not database_mode then
            record, total = attachTitle(records[index]), #records
        end
        local op = annotationOperationInfo(record)
        body.text = annotationReviewDetail(record, index, total)
        body.text_widget:setText(body.text)
        body:resetScroll()
        body:updateScrollBar()
        dialog:getButtonById("previous"):enableDisable(index > 1)
        dialog:getButtonById("next"):enableDisable(index < total)
        local retry_btn = dialog:getButtonById("retry")
        if retry_btn then
            if type(retry_btn.setText) == "function" then
                retry_btn:setText(op.retry_label, retry_btn.width)
            else
                retry_btn.text = op.retry_label
            end
        end
        UIManager:setDirty(dialog, "ui")
    end
    render()
    UIManager:show(dialog)
end

local function hasRecords(status)
    return status.state == "pending" or status.state == "conflict"
        or status.state == "unknown" or status.state == "review"
end

function M:showPendingSyncReview()
    local status = SyncStatus.get(self)
    if not hasRecords(status) then
        self:showInfo(summary(status))
        return
    end
    local held = status.review_time_count or 0
    if held > 0 and (status.pending_seconds or 0) == 0 and (status.pending_annotations or 0) == 0
        and (status.pending_progress or 0) == 0 and (status.unknown_annotations or 0) == 0
        and (status.rejected_annotations or 0) == 0 then
        self:showReadTimeReview(nil, 1)
        return
    end
    local lines = {}
    for _i, book in ipairs(SyncStatus.reviewBooks(self, status)) do
        if #lines > 0 then lines[#lines + 1] = "" end
        lines[#lines + 1] = T(_("Book: %1"), book.title)
        if (book.seconds or 0) > 0 then
            lines[#lines + 1] = T(_("Reading time: %1 s in %2 queued segments"), book.seconds, book.segments)
        end
        if book.progress then lines[#lines + 1] = _("Reading progress is pending for this book.") end
        if (book.annotations or 0) > 0 then
            lines[#lines + 1] = T(_("Highlights and notes pending: %1"), book.annotations)
        end
        for _j, issue in ipairs(book.issues or {}) do
            lines[#lines + 1] = T(_("%1 annotations without a location: %2"),
                issue.count, _(location_reasons[issue.reason] or location_reasons.position_pending))
            local file = issue.document_path and issue.document_path:match("([^/]+)$")
            if file then lines[#lines + 1] = T(_("Original file: %1"), file) end
        end
        for _j, record in ipairs(book.review_annotations or {}) do
            lines[#lines + 1] = annotationReviewSummary(record)
        end
        local extra_reviews = (book.review_annotation_count or #(book.review_annotations or {}))
            - #(book.review_annotations or {})
        if extra_reviews > 0 then
            lines[#lines + 1] = T(_("… and %1 more annotations to review in this book."), extra_reviews)
        end
    end
    if (status.unknown_annotations or 0) > 0 then
        lines[#lines + 1] = T(_("WeRead has not confirmed %1 annotations. Check them in WeRead."), status.unknown_annotations)
    end
    if (status.rejected_annotations or 0) > 0 then
        lines[#lines + 1] = T(_("WeRead rejected %1 annotations. Edit or remove them to retry."), status.rejected_annotations)
    end
    if (status.pending_seconds or 0) > 0 then
        lines[#lines + 1] = lastReceiptText(self.library_db)
            or _("No reading-time receipt has been recorded for this account yet.")
    end
    if held > 0 then lines[#lines + 1] = T(_("Records waiting for review: %1"), held) end
    if #lines == 0 then lines[1] = summary(status) end
    local UIManager = require("ui/uimanager")
    local dialog
    local actions = {{ id = "close", text = _("Close"), callback = function() UIManager:close(dialog) end }}
    if held > 0 then
        actions[#actions + 1] = { id = "review_time", text = _("Review reading time"), callback = function()
            UIManager:close(dialog)
            self:showReadTimeReview()
        end }
    end
    local held_annotations = (status.unknown_annotations or 0) + (status.rejected_annotations or 0)
    if held_annotations > 0 then
        actions[#actions + 1] = { id = "review_annotations", text = _("Review annotations"), callback = function()
            UIManager:close(dialog)
            self:showAnnotationReview()
        end }
    end
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Pending sync records"), use_info_style = false, width_factor = 0.86, buttons = { actions },
    }
    addStatusText(dialog, table.concat(lines, "\n"))
    UIManager:show(dialog)
end

addStatusText = function(dialog, text)
    local width = dialog:getAddedWidgetAvailableWidth()
    local face = require("ui/font"):getFace("cfont", 20)
    local body = require("ui/widget/textboxwidget"):new{
        text = text, width = width, face = face, auto_para_direction = true,
    }
    -- Long book titles and multiple progress conflicts can wrap onto many lines.
    local limit = math.floor(require("device").screen:getHeight() * 0.45)
    if body:getSize().h > limit then
        body:free()
        body = require("ui/widget/scrolltextwidget"):new{
            text = text, width = width, face = face, auto_para_direction = true,
            height = limit, dialog = dialog,
        }
    end
    body.not_focusable = true
    dialog:addWidget(body)
end

function M:showOfflineSyncStatus()
    local UIManager = require("ui/uimanager")
    local status = SyncStatus.get(self)
    local dialog
    local buttons = {{
        {
            id = "close", text = _("Close"),
            callback = function() UIManager:close(dialog) end,
        },
        {
            id = "upload", text = _("Upload now"), enabled = status.signed_in,
            callback = self:safeCallback(_("Upload now"), function()
                UIManager:close(dialog)
                self:syncOfflineNow()
            end),
        },
    }}
    local comparison_actions = {}
    if hasRecords(status) then
        comparison_actions[#comparison_actions + 1] = {
            id = "review", text = _("Review records"),
            callback = function()
                UIManager:close(dialog)
                self:showPendingSyncReview()
            end,
        }
    end
    if status.signed_in then
        comparison_actions[#comparison_actions + 1] = {
            id = "reconcile_time", text = _("Compare cloud reading time"),
            callback = function()
                UIManager:close(dialog)
                self:showReadingTimeReconciliation()
            end,
        }
    end
    if #comparison_actions > 0 then table.insert(buttons, 1, comparison_actions) end
    dialog = require("ui/widget/buttondialog"):new{
        title = _("WeRead sync status"),
        use_info_style = false,
        width_factor = 0.82,
        buttons = buttons,
    }
    addStatusText(dialog, details(status, self.library_db))
    UIManager:show(dialog)
end

return M
