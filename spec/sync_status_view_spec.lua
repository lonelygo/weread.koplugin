package.path = "./?.lua;" .. package.path

package.loaded.gettext = { current_lang = "zh_CN" }
local I18n = require("weread.lib.i18n")
package.loaded["weread.lib.plugin_util"] = {
    tr = I18n.tr,
    T = function(template, ...)
        local values = { ... }
        return (template:gsub("%%(%d+)", function(n) return tostring(values[tonumber(n)]) end))
    end,
}
local status
local review_books = {}
local review_list_calls = 0
local review_title_reads = 0
package.loaded["weread.lib.sync_status"] = {
    get = function() return status end,
    invalidateOffline = function() end,
    reviewBooks = function() return review_books end,
    reviewRecords = function()
        review_list_calls = review_list_calls + 1
        return status.review_records or {}
    end,
    reviewRecord = function(_plugin, _status, record)
        if not record then return end
        review_title_reads = review_title_reads + 1
        record.title = record.title or ("Book " .. tostring(record.book_id))
        return record
    end,
}
local opened
local windows = {}
package.loaded["ui/uimanager"] = {
    show = function(_, viewer)
        windows[#windows + 1] = viewer
        opened = viewer
    end,
    close = function(_, viewer)
        local found
        for index = #windows, 1, -1 do
            if windows[index] == viewer then found = index; break end
        end
        assert(found, "closing a dialog outside the window stack")
        table.remove(windows, found)
        opened = windows[#windows]
    end,
    setDirty = function() end,
}
package.loaded.device = { screen = { getHeight = function() return 800 end } }
package.loaded["ui/font"] = { getFace = function() return {} end }
package.loaded["ui/widget/buttondialog"] = {
    new = function(_, options)
        options.getAddedWidgetAvailableWidth = function() return 450 end
        options.addWidget = function(dialog, body) dialog.body = body end
        options.getButtonById = function(dialog, id)
            for _, row in ipairs(dialog.buttons) do
                for _, button in ipairs(row) do
                    if button.id == id then
                        button.enableDisable = function(self, enabled) self.enabled = enabled end
                        return button
                    end
                end
            end
        end
        return options
    end,
}
package.loaded["ui/widget/confirmbox"] = {
    new = function(_, options)
        options.pressOK = function(self)
            self.ok_callback()
            if not self.keep_dialog_open then
                package.loaded["ui/uimanager"]:close(self)
            end
        end
        return options
    end,
}
package.loaded["ui/widget/textboxwidget"] = {
    new = function(_, options)
        options.getSize = function() return { h = 120 } end
        options.free = function() end
        return options
    end,
}
package.loaded["ui/widget/scrolltextwidget"] = {
    new = function(_, options)
        options.text_widget = {
            setText = function(_, text) options.text = text end,
        }
        options.resetScroll = function() end
        options.updateScrollBar = function() end
        return options
    end,
}
local view = require("weread.ui.sync_status")
local uploads = 0
local shown_message
view.settings = { get = function(_self, _key, default) return default end }
view.settings.is_api_configured = function() return true end
local retry_ids, handled_ids = {}, {}
local account_key = "account-a"
view.library_db = {
    accountKey = function() return account_key end,
    readingTimeRecordedDays = function(_, since, through)
        assert(through - since == 6 * 86400)
        return { ["2026-11-27"] = 75 }
    end,
    readingTimeReceiptDays = function(_, since, basis, through)
        assert(through - since == 6 * 86400, "comparison must read only the displayed seven dates")
        if basis == "captured" then
            return {
                { day = "2026-11-27", online_seconds = 0, replay_seconds = 30 },
                { day = "2026-12-01", online_seconds = 60, replay_seconds = 30 },
            }
        end
        assert(basis == "received")
        return {
            { day = "2026-11-28", online_seconds = 30, replay_seconds = 0 },
            { day = "2026-12-01", online_seconds = 60, replay_seconds = 30 },
        }
    end,
    readTimeReceipts = function() return { count = 0 } end,
    retryReadTimeReview = function(_self, record)
        local id = record.id
        retry_ids[#retry_ids + 1] = id
        return true
    end,
    dismissReadTimeReview = function(_self, record)
        local id = record.id
        handled_ids[#handled_ids + 1] = id
        for index, row in ipairs(status.review_records) do
            if row.id == id then table.remove(status.review_records, index); break end
        end
        status.review_time_count = #status.review_records
        return true
    end,
}
local ReadStats = require("weread.lib.read_stats")
local fixed_now = os.time{ year = 2026, month = 12, day = 2, hour = 12 }
local november = ReadStats.period_start("monthly", fixed_now - 2 * 86400)
local december = ReadStats.period_start("monthly", fixed_now)
local read_stats_requests = 0
view.client = {
    get_read_stats = function(_self, _mode, base_time)
        read_stats_requests = read_stats_requests + 1
        if ReadStats.cst_fmt("%Y-%m", base_time) == "2026-11" then
            return { errcode = 0, baseTime = november,
                readTimes = { [november + 27 * 86400] = 0 } }
        end
        return { errcode = 0, baseTime = december, readTimes = { [december] = 90 } }
    end,
}
view.safeCallback = function(_, _label, callback) return callback end
view.showInfo = function(_, message) shown_message = message end
local busy = false
view.showBusy = function() busy = true end
view.closeBusy = function() busy = false end
view.runOnlineTask = function(_, _label, callback) callback(); return true end
view.syncOfflineNow = function()
    assert(not opened, "dismiss details before opening any progress choice")
    uploads = uploads + 1
end

status = { state = "signed_out", signed_in = false }
assert(view:getOfflineSyncStatusText() == "微信读书　未登录")
view:showOfflineSyncStatus()
assert(opened.buttons[1][2].enabled == false)
status = { state = "unavailable", signed_in = true }
view:showOfflineSyncStatus()
assert(opened.body.text == "暂时无法读取同步状态")

status = {
    state = "pending", available = true, signed_in = true, pending_seconds = 480, pending_annotations = 2,
    pending_progress = 0, conflicts = {}, unknown_seconds = 0, unknown_annotations = 0,
}
windows, opened = {}, nil
assert(view:getOfflineSyncStatusText() == "微信读书　待传 8 分钟 · 2 条标注")
view:showOfflineSyncStatus()
assert(opened.title == "微信读书同步状态" and opened.body.text:find("480 秒", 1, true))
assert(opened.body.text:find("待传划线和笔记：2 条", 1, true))
assert(opened.buttons[1][1].text == "核对记录"
    and opened.buttons[1][2].text == "核对云端时长"
    and opened.buttons[2][1].text == "关闭"
    and opened.buttons[2][2].text == "立即上传" and #opened.buttons == 2)
opened.buttons[2][1].callback()
assert(not opened and uploads == 0)
view:showOfflineSyncStatus()
assert(opened.buttons[2][2].enabled)
opened.buttons[2][2].callback()
assert(not opened and uploads == 1)

view:showReadingTimeReconciliation(fixed_now)
assert(not busy and opened.title == "阅读时长入账核对")
assert(opened.body.text:find("2026-11-27　按阅读日获回执 30 秒", 1, true)
    and opened.body.text:find("本机计时 1 分钟 15 秒", 1, true)
    and opened.body.text:find("2026-11-28　按阅读日获回执 — · 云端全设备 0 秒\n本机回执 30 秒", 1, true),
    "Friday reading appeared under the Saturday upload date")
assert(opened.body.text:find("2026-11-28", 1, true)
    and opened.body.text:find("本机回执 30 秒", 1, true)
    and opened.body.text:find("云端全设备 0 秒", 1, true),
    "a success receipt was incorrectly presented as cloud credit")
assert(opened.body.text:find("2026-12-01", 1, true)
    and opened.body.text:find("在线 1 分钟，补传 30 秒", 1, true)
    and opened.body.text:find("云端全设备 1 分钟", 1, true),
    "month-boundary receipt comparison is incomplete")
assert(opened.body.text:find("2026-12-02", 1, true)
    and opened.body.text:find("云端无可用日明细", 1, true)
    and opened.body.text:find("按天统计所有设备的时长", 1, true),
    "sparse cloud data was shown as a proven zero or exact attribution")
assert(opened.buttons[1][3].enabled == false)
opened.buttons[1][2].callback()
assert(#windows == 1 and opened.body.text:find("2026-11-25", 1, true)
    and not opened.body.text:find("2026-12-02", 1, true) and opened.buttons[1][3].enabled)
opened.buttons[1][3].callback()
assert(#windows == 1 and opened.body.text:find("2026-12-02", 1, true))
opened.buttons[1][1].callback()

local deferred
view.runOnlineTask = function(_, _label, callback) deferred = callback; return true end
view:showReadingTimeReconciliation(fixed_now)
assert(busy and deferred, "comparison did not defer the network read")
local requests_before_switch = read_stats_requests
account_key = "account-b"
deferred()
assert(not busy and not opened and read_stats_requests == requests_before_switch,
    "old account issued a cloud request or displayed results after account switch")
account_key = "account-a"
view.runOnlineTask = function(_, _label, callback) callback(); return true end
view.client.get_read_stats = function() error("HTTP 500 private-token-material") end
view:showReadingTimeReconciliation(fixed_now)
assert(opened.body.text:find("云端统计读取失败", 1, true)
    and not opened.body.text:find("private-token-material", 1, true)
    and not opened.body.text:find("扫码", 1, true),
    "cloud failure leaked raw details or asked for a QR code")
opened.buttons[1][1].callback()
view.client.get_read_stats = function(_self, _mode, base_time)
    if ReadStats.cst_fmt("%Y-%m", base_time) == "2026-11" then
        return { errcode = 0, baseTime = november,
            readTimes = { [november + 27 * 86400] = 0 } }
    end
    return { errcode = 0, baseTime = december, readTimes = { [december] = 90 } }
end

local invalid_cloud_replies = {
    { errcode = 9, baseTime = december, readTimes = { [december] = 0 } },
    { errcode = 0, baseTime = november, readTimes = { [december] = 0 } },
    { errcode = 0, baseTime = december, readTimes = { [december] = -30 } },
    { errcode = 0, baseTime = december, readTimes = { [december] = 0 / 0 } },
    { errcode = 0, baseTime = december, readTimes = { invalid = 30 } },
    { errcode = 0, baseTime = december, readTimes = { [november] = 30 } },
}
for _i, invalid in ipairs(invalid_cloud_replies) do
    view.client.get_read_stats = function(_self, _mode, base_time)
        if ReadStats.cst_fmt("%Y-%m", base_time) == "2026-11" then
            return { errcode = 0, baseTime = november, readTimes = {} }
        end
        return invalid
    end
    view:showReadingTimeReconciliation(fixed_now)
    assert(opened.body.text:find("2026-12-01", 1, true)
        and opened.body.text:find("云端统计读取失败", 1, true)
        and not opened.body.text:find("云端全设备", 1, true),
        "invalid cloud period or bucket was accepted")
    opened.buttons[1][1].callback()
end

status.pending_seconds, status.pending_progress, status.unlocated_annotations = 1930, 1, 2
review_books = {{ title = "山谷来信", seconds = 1930, segments = 65, annotations = 2, progress = true,
    issues = {{ count = 2, reason = "missing_source", document_path = "/books/one/offline.epub" }} }}
view.library_db.lastManualSyncResult = function()
    return { at = os.time(), reason = "authentication_required" }
end
view.library_db.readTimeReceipts = function() return { count = 2, last_time = os.time() } end
view:showOfflineSyncStatus()
assert(opened.body.text:find("最近一次时长回执", 1, true))
assert(opened.body.text:find("上次手动同步", 1, true) and opened.body.text:find("登录凭据未获接受", 1, true))
opened.buttons[1][1].callback()
assert(opened.title == "待传记录明细" and opened.body.text:find("1930 秒，共 65 段", 1, true))
assert(opened.body.text:find("山谷来信", 1, true) and opened.body.text:find("原文索引", 1, true)
    and opened.body.text:find("offline.epub", 1, true) and not opened.body.text:find("/books", 1, true))
assert(#opened.buttons[1] == 1, "pending or unlocated items must not offer discard or blind resend")
opened.buttons[1][1].callback()

status.pending_seconds, status.pending_annotations, status.pending_progress = 0, 0, 1
assert(view:getOfflineSyncStatusText() == "微信读书　待传 1 本书的进度")
status.pending_seconds = 25
assert(view:getOfflineSyncStatusText():find("25 秒", 1, true))
status.state, status.conflict_count = "conflict", 1
status.conflicts = { { title = "山谷来信" } }
status.unknown_seconds, status.unknown_annotations = 30, 2
status.rejected_seconds, status.review_time_count = 14, 2
status.review_records = {
    { id = 1, book_id = "a", title = "山谷来信", elapsed_seconds = 30,
        created_at = os.time(), state = "unknown", reason = "lost_reply" },
    { id = 2, book_id = "b", title = "海边的夜晚", elapsed_seconds = 14,
        created_at = os.time(), state = "rejected", reason = "server_rejected" },
}
assert(view:getOfflineSyncStatusText() == "微信读书　1 本书需选择进度")
view:showOfflineSyncStatus()
assert(opened.body.text:find("《山谷来信》", 1, true) and opened.body.text:find("30 秒时长，2 条标注", 1, true))
assert(opened.body.text:find("点「立即上传」选择要保留的进度", 1, true))
assert(opened.body.text:find("已拒绝的时长：14 秒", 1, true))
package.loaded["ui/uimanager"]:close(opened)
status.state = "unknown"
assert(view:getOfflineSyncStatusText() == "微信读书　有记录待核对")
view:showOfflineSyncStatus()
assert(opened.buttons[1][1].text == "核对记录"
    and opened.buttons[1][2].text == "核对云端时长" and #opened.buttons == 2)
opened.buttons[1][1].callback()
assert(opened.title == "待传记录明细")
opened.buttons[1][2].callback()
assert(opened.title == "阅读时长记录核对"
    and opened.body.text:find("书籍：山谷来信", 1, true)
    and opened.body.text:find("30 秒", 1, true))
local review_dialog = opened
opened.buttons[1][2].callback()
assert(opened == review_dialog and opened.body.text:find("书籍：海边的夜晚", 1, true),
    "review navigation rebuilt the dialog instead of reusing its rendered body")
opened.buttons[1][1].callback()
assert(opened == review_dialog and opened.body.text:find("书籍：山谷来信", 1, true))
assert(opened.buttons[2][2].text == "标记已处理"
    and opened.buttons[2][3].text == "仍然重试")
opened.buttons[2][3].callback()
assert(opened.text:find("可能重复增加阅读时长", 1, true))
opened:pressOK()
assert(retry_ids[1] == 1 and uploads == 2,
    "explicit ambiguous retry did not schedule the selected record")
view:showOfflineSyncStatus()
opened.buttons[1][1].callback()
opened.buttons[1][2].callback()
review_dialog = opened
opened.buttons[2][2].callback()
assert(opened.text:find("不会上传", 1, true))
opened:pressOK()
assert(handled_ids[1] == 1 and status.review_records[1].id == 2,
    "mark handled removed the wrong review record")
assert(opened == review_dialog and opened.body.text:find("书籍：海边的夜晚", 1, true),
    "mark handled rebuilt the review dialog or left its deleted record visible")

local page_calls, removed = 0, {}
view.library_db.readTimeReviewPage = function(_self, cursor, direction)
    page_calls = page_calls + 1
    local id
    if direction == "first" then id = 1
    elseif direction == "next" then id = cursor + 1
    elseif direction == "previous" then id = cursor - 1
    else id = cursor end
    while removed[id] do id = direction == "previous" and id - 1 or id + 1 end
    if id < 1 or id > 1001 then return nil end
    local position = id
    for removed_id in pairs(removed) do
        if removed_id <= id then position = position - 1 end
    end
    return { database_path = "mock", id = id, book_id = tostring(id <= 2 and 1 or id),
        elapsed_seconds = 30, created_at = os.time(), state = "unknown", reason = "timeout" },
        position, 1001 - (removed[2] and 1 or 0)
end
view.library_db.dismissReadTimeReview = function(_self, record)
    removed[record.id] = true
    return true
end
status.account_key, status.available = account_key, true
local list_calls_before_page = review_list_calls
local titles_before_page = review_title_reads
view:showReadTimeReview()
local paged_dialog = opened
assert(page_calls == 1 and review_list_calls == list_calls_before_page
    and opened.body.text:find("第 1 条，共 1001 条", 1, true),
    "opening a large review queue materialized the full record list")
opened.buttons[1][2].callback()
assert(opened == paged_dialog and page_calls == 2
    and opened.body.text:find("第 2 条，共 1001 条", 1, true))
assert(review_title_reads == titles_before_page + 1,
    "every consecutive record for the same book reloaded its metadata")
opened.buttons[2][2].callback()
opened:pressOK()
assert(opened == paged_dialog and page_calls == 3
    and opened.body.text:find("第 2 条，共 1000 条", 1, true)
    and opened.body.text:find("书籍：Book 3", 1, true),
    "deleting the current page skipped its successor or rebuilt the dialog")
account_key = "account-b"
opened.buttons[1][1].callback()
assert(opened ~= paged_dialog and shown_message:find("记录状态已经变化", 1, true),
    "an account switch left the previous account's review dialog active")
account_key = "account-a"
view:showManualSyncResult("uploaded_with_review", status)
assert(shown_message:find("新记录已收到成功回包", 1, true)
    and shown_message:find("待核对记录：3 条", 1, true),
    "mixed manual result hid confirmed or held work")
status.newly_confirmed_seconds = 30
view:showManualSyncResult("partial", status)
assert(shown_message:find("部分记录已收到成功回包", 1, true)
    and shown_message:find("收到成功回包的时长　30 秒", 1, true))
package.loaded.gettext.current_lang = "en"
view:showManualSyncResult("partial", status)
assert(shown_message:find("Reading%-time success receipts during this sync: 30 s")
    and not shown_message:find("confirmed during", 1, true),
    "English fallback still described a request receipt as cloud credit")
package.loaded.gettext.current_lang = "zh_CN"
status.state, status.pending_seconds, status.pending_annotations = "review", 0, 0
status.pending_progress, status.unknown_seconds, status.unknown_annotations = 0, 0, 0
status.rejected_annotations = 1
status.review_time_count = 0
assert(view:getOfflineSyncStatusText() == "微信读书　有记录需处理")
review_books = {
    {
        book_id = "b-rej",
        title = "三体",
        issues = {},
        review_annotations = {
            {
                sync_state = "rejected",
                reason = "rejected",
                text = "给岁月以文明",
                note = "测试批注",
            },
        },
    },
}
view:showPendingSyncReview()
assert(opened and opened.body.text:find("书籍：三体", 1, true)
    and opened.body.text:find("已拒绝标注", 1, true)
    and opened.body.text:find("微信读书拒绝了该标注", 1, true)
    and opened.body.text:find("测试批注", 1, true),
    "pending review view did not render rejected annotation book, reason and excerpt")
local review_ann_btn = opened:getButtonById("review_annotations")
assert(review_ann_btn, "pending review view missing Review annotations action button")
local ann_confirmed, ann_dismissed = 0, 0
view.library_db.listAnnotationReview = function()
    return {
        {
            local_id = "ko:r1", book_id = "b-rej", title = "三体",
            sync_state = "rejected", reason = "rejected",
            text = "给岁月以文明", note = "测试批注",
        },
        {
            local_id = "ko:u1", book_id = "b-rej", title = "三体",
            sync_state = "unknown", reason = "legacy_replacement_unverified",
            text = "弱小和无知不是生存的障碍", note = "",
        },
    }
end
view.library_db.confirmAnnotationReview = function() ann_confirmed = ann_confirmed + 1; return true end
view.library_db.dismissAnnotationReview = function() ann_dismissed = ann_dismissed + 1; return true end
review_ann_btn.callback()
assert(opened and opened.title == "核对标注记录"
    and opened.body.text:find("三体", 1, true)
    and opened.body.text:find("待处理操作：上传新标注失败", 1, true)
    and opened.body.text:find("测试批注", 1, true)
    and opened:getButtonById("retry").text == "重试上传",
    "annotation review dialog did not render book, pending action, excerpt and action-specific retry button")
opened:getButtonById("confirm").callback()
assert(opened.text:find("三体", 1, true) and opened.text:find("测试批注", 1, true),
    "confirm annotation review prompt omitted book or excerpt")
opened:pressOK()
assert(ann_confirmed == 1 and opened.body.text:find("弱小和无知不是生存的障碍", 1, true)
    and opened.body.text:find("待处理操作：历史记录需要核对", 1, true),
    "confirming first review annotation did not advance to second record")
opened:getButtonById("dismiss").callback()
opened:pressOK()
assert(ann_dismissed == 1 and shown_message:find("没有需要核对的标注记录", 1, true),
    "dismissing final review annotation did not close cleanly")

-- P2-1 & P2-2: Cursor-paginated annotation review across 200 same-book records
-- with cached book titles and operation-specific retry labels/errors.
local ann_list_calls, ann_page_calls = 0, 0
local ann_removed = {}
view.library_db.listAnnotationReview = function()
    ann_list_calls = ann_list_calls + 1
    return {}
end
local paged_ann_rows = {
    [1] = {
        local_id = "ko:del-ok", book_id = "book-200", present = false,
        sync_state = "delete_unknown", remote_id = "rv-1", remote_kind = "thought",
        reason = "unknown", updated_at = 2000, text = "已删划线", note = "已删想法",
    },
    [2] = {
        local_id = "ko:del-noid", book_id = "book-200", present = false,
        sync_state = "delete_unknown", remote_id = "", remote_kind = "",
        reason = "remote_id_unknown", updated_at = 1999, text = "缺ID划线", note = "缺ID想法",
    },
    [3] = {
        local_id = "ko:rep-clean", book_id = "book-200", present = true,
        sync_state = "replace_delete_unknown", remote_id = "bm-1", remote_kind = "highlight",
        replacement_id = "rv-2", reason = "unknown", updated_at = 1998,
        text = "替换划线", note = "替换想法",
    },
}
for i = 4, 200 do
    paged_ann_rows[i] = {
        local_id = string.format("ko:p-%03d", i), book_id = "book-200", present = true,
        sync_state = "rejected", remote_id = "rv-" .. i, remote_kind = "thought",
        reason = "rejected", updated_at = 2001 - i, text = "原文" .. i, note = "想法" .. i,
    }
end
view.library_db.annotationReviewPage = function(_self, cursor, direction)
    ann_page_calls = ann_page_calls + 1
    local idx
    if direction == "first" then
        idx = 1
    else
        local cur_idx = 2001 - cursor.updated_at
        idx = direction == "next" and (cur_idx + 1) or (cur_idx - 1)
    end
    while paged_ann_rows[idx] and ann_removed[paged_ann_rows[idx].local_id] do
        idx = direction == "previous" and (idx - 1) or (idx + 1)
    end
    local picked = paged_ann_rows[idx]
    if not picked then return nil end
    local pos, tot = 0, 0
    for i = 1, 200 do
        if not ann_removed[paged_ann_rows[i].local_id] then
            tot = tot + 1
            if i <= idx then pos = tot end
        end
    end
    local copy = {}
    for k, v in pairs(picked) do copy[k] = v end
    return copy, pos, tot
end
view.library_db.retryAnnotationReview = function(_self, record)
    if record.remote_id == "" and record.present == false then
        return false, "missing_remote_id"
    end
    return true
end
view.library_db.dismissAnnotationReview = function(_self, record)
    ann_removed[record.local_id] = true
    return true
end
local titles_before_ann = review_title_reads
status.account_key, status.available = account_key, true
view:showAnnotationReview()
local ann_dialog = opened
assert(ann_page_calls == 1 and ann_list_calls == 0
    and review_title_reads == titles_before_ann + 1
    and opened.body.text:find("第 1 条，共 200 条", 1, true)
    and opened.body.text:find("待处理操作：等待删除云端记录", 1, true)
    and opened:getButtonById("retry").text == "重试删除",
    "paged annotation review did not avoid full list or show delete pending action")
opened:getButtonById("retry").callback()
assert(opened.text:find("重试删除该条标注", 1, true)
    and not opened.text:find("避免重复创建", 1, true),
    "delete retry prompt misleadingly warned about duplicate creation")
package.loaded["ui/uimanager"]:close(opened)
-- Page 2: missing remote ID deletion refuses cleanly without closing dialog.
opened:getButtonById("next").callback()
assert(opened == ann_dialog and ann_page_calls == 2
    and review_title_reads == titles_before_ann + 1
    and opened.body.text:find("第 2 条，共 200 条", 1, true)
    and opened.body.text:find("缺少云端 ID 无法自动删除", 1, true),
    "same-book page 2 reloaded book title or failed to render missing-ID delete action")
local uploads_before_noid = uploads
opened:getButtonById("retry").callback()
opened:pressOK()
assert(shown_message:find("缺少微信读书远端 ID", 1, true)
    and uploads == uploads_before_noid,
    "missing_remote_id retry did not show clear error or triggered sync")
-- Page 3: replace_delete_unknown shows removing old version action & retry label.
ann_dialog:getButtonById("next").callback()
assert(ann_dialog.body.text:find("等待清理旧版本", 1, true)
    and ann_dialog:getButtonById("retry").text == "重试清理旧版本"
    and review_title_reads == titles_before_ann + 1,
    "replace_delete_unknown did not update retry label or reused title cache")
-- Page 4: rejected update shows update action & retry label.
ann_dialog:getButtonById("next").callback()
assert(ann_dialog.body.text:find("更新云端标注失败", 1, true)
    and ann_dialog:getButtonById("retry").text == "重试更新"
    and review_title_reads == titles_before_ann + 1,
    "rejected update did not show update pending action or reused title cache")
-- Dismiss page 4 -> advances to page 5 (now 4 of 199) in place without rebuilding.
ann_dialog:getButtonById("dismiss").callback()
opened:pressOK()
assert(opened == ann_dialog and opened.body.text:find("第 4 条，共 199 条", 1, true)
    and opened.body.text:find("原文5", 1, true),
    "dismissing paged annotation did not advance in place")
ann_dialog:getButtonById("close").callback()
view.library_db.annotationReviewPage = nil

view:showManualSyncResult("choice_stale", status)
assert(shown_message:find("本次选择未执行", 1, true),
    "choice_stale manual sync message was missing or misleading")
status.state = "idle"
assert(view:getOfflineSyncStatusText() == "微信读书　暂无待传记录")
status.state, status.last_confirmed_at = "synced", os.time()
assert(view:getOfflineSyncStatusText():find("已同步 · 今天 ", 1, true))
status.last_confirmed_at = os.time{year = 2017, month = 3, day = 6, hour = 12, min = 15}
assert(view:getOfflineSyncStatusText():find("2017-03-06 12:15", 1, true))
print("sync_status_view_spec: account summary, seconds, progress, conflicts, receipts and details passed")
