-- SQLite-backed offline index for shelf entries, book details, and catalogs.
-- Downloaded EPUB/HTML files remain in the ordinary cache directory; this
-- database only stores small, queryable metadata needed to browse offline.

local logger = require("weread.lib.logger")
local Crypto = require("weread.lib.crypto")

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

local LibraryDB = {}
LibraryDB.__index = LibraryDB
local SCHEMA_VERSION = 10
local CST_OFFSET_SECONDS = 8 * 60 * 60
-- Shared by every LibraryDB object in this KOReader process. Rows carrying a
-- different token came from a crashed/restarted process and can be recovered
-- immediately without waiting for the same book to be reopened.
local PROCESS_ID = (tostring({}) .. tostring(os.time())):gsub("[^%w]", "")

local function status_changed(self)
    local ok, SyncStatus = pcall(require, "weread.lib.sync_status")
    if ok then SyncStatus.invalidateOffline(self.settings) end
end

local function getSQ3()
    local ok, SQ3 = pcall(require, "lua-ljsqlite3/init")
    return ok and SQ3 or nil
end

local function encode(value)
    if not ok_json then return nil, "JSON module is not available" end
    local ok, result = pcall(function()
        return json.encode and json.encode(value) or json:encode(value)
    end)
    return ok and result or nil, ok and nil or result
end

local function decode(value)
    if type(value) ~= "string" or value == "" or not ok_json then return nil end
    local ok, result = pcall(function()
        return json.decode and json.decode(value) or json:decode(value)
    end)
    return ok and type(result) == "table" and result or nil
end

local function local_page_bookmark(item)
    if type(item) ~= "table" then return false end
    local page = item.page
    local pageno = item.pageno
    local has_page = (type(page) == "string" or type(page) == "number")
        and tostring(page) ~= ""
    local has_pageno = (type(pageno) == "string" or type(pageno) == "number")
        and tostring(pageno) ~= ""
    local no_drawer = item.drawer == nil or item.drawer == false
    local no_start = item.pos0 == nil or tostring(item.pos0) == ""
    local no_end = item.pos1 == nil or tostring(item.pos1) == ""
    return (has_page or has_pageno) and no_drawer and no_start and no_end
end

local function close_statement(stmt)
    if stmt then pcall(function() stmt:close() end) end
end

local function changed_rows(db)
    local stmt = db:prepare("SELECT changes()")
    local row = stmt:reset():step()
    close_statement(stmt)
    return row and tonumber(row[1]) or 0
end

local function capture_day(timestamp)
    return math.floor((math.floor(timestamp) + CST_OFFSET_SECONDS) / 86400)
end

local function finite_number(value, default)
    local number = tonumber(value)
    if not number or number ~= number or math.abs(number) == math.huge then
        return default
    end
    return number
end

local function capture_parts(timestamp, elapsed_seconds)
    local parts = {}
    local cursor = math.floor(finite_number(timestamp, os.time()))
    local remaining = math.max(0, math.floor(finite_number(elapsed_seconds, 0)))
    while remaining > 0 do
        local boundary = (capture_day(cursor) + 1) * 86400 - CST_OFFSET_SECONDS
        local seconds = math.min(remaining, math.max(1, boundary - cursor))
        parts[#parts + 1] = { captured_at = cursor, seconds = seconds }
        cursor = cursor + seconds
        remaining = remaining - seconds
    end
    return parts
end

local function append_capture_segment(segments, captured_at, seconds)
    seconds = math.max(0, math.floor(finite_number(seconds, 0)))
    if seconds <= 0 then return end
    captured_at = math.floor(finite_number(captured_at, 0))
    if captured_at <= 0 then captured_at = 0 end
    local previous = segments[#segments]
    local adjacent = previous and ((previous.captured_at == 0 and captured_at == 0)
        or (previous.captured_at > 0 and previous.captured_at + previous.seconds == captured_at
            and capture_day(previous.captured_at) == capture_day(captured_at)))
    if adjacent then
        previous.seconds = previous.seconds + seconds
    else
        segments[#segments + 1] = { captured_at = captured_at, seconds = seconds }
    end
end

local function new_capture_segments(captured_at, seconds)
    local segments = {}
    if finite_number(captured_at, 0) > 0 then
        for _, part in ipairs(capture_parts(captured_at, seconds)) do
            append_capture_segment(segments, part.captured_at, part.seconds)
        end
    else
        append_capture_segment(segments, 0, seconds)
    end
    return segments
end

local function stored_capture_segments(payload, seconds, legacy_captured_at)
    local has_payload = type(payload) == "string" and payload ~= ""
    local decoded = has_payload and decode(payload) or nil
    local segments, total = {}, 0
    if type(decoded) == "table" then
        for _, segment in ipairs(decoded) do
            local part = type(segment) == "table"
                and math.max(0, math.floor(finite_number(segment.seconds, 0))) or 0
            if part > 0 then
                append_capture_segment(segments, segment.captured_at, part)
                total = total + part
            end
        end
    end
    seconds = math.max(0, math.floor(finite_number(seconds, 0)))
    if total ~= seconds then
        segments = {}
        append_capture_segment(segments, has_payload and 0 or legacy_captured_at, seconds)
    end
    return segments
end

local function take_capture_segments(segments, seconds)
    local taken, remaining = {}, {}
    local needed = math.max(0, math.floor(finite_number(seconds, 0)))
    for _, segment in ipairs(segments) do
        local available = math.max(0, math.floor(finite_number(segment.seconds, 0)))
        if needed > 0 then
            local used = math.min(needed, available)
            append_capture_segment(taken, segment.captured_at, used)
            if available > used then
                local remainder_at = finite_number(segment.captured_at, 0)
                if remainder_at > 0 then remainder_at = remainder_at + used end
                append_capture_segment(remaining, remainder_at, available - used)
            end
            needed = needed - used
        else
            append_capture_segment(remaining, segment.captured_at, available)
        end
    end
    return taken, remaining
end

local function safe_queue_reason(value)
    -- Reasons may originate in a web error containing private text, cookies
    -- or a response body. Persist only protocol codes and known local causes.
    local text = tostring(value or "")
    local http_status = text:match("http=(%d%d%d)") or text:match("HTTP (%d%d%d)")
    local error_code = text:match("error_code=(%-?%d+)") or text:match("err[Cc]ode=(%-?%d+)")
    local parts = {}
    if http_status then parts[#parts + 1] = "HTTP " .. http_status end
    if error_code then parts[#parts + 1] = "errCode=" .. error_code:sub(1, 16) end
    if #parts > 0 then return table.concat(parts, ", ") end
    for _, reason in ipairs({ "interrupted_claim", "report_abandoned", "server_rejected", "missing_result", "timeout", "receipt_not_saved" }) do
        if text:find(reason, 1, true) then return reason end
    end
    return "unknown"
end

function LibraryDB:new(settings)
    local data_dir = settings.data_dir or settings.cache_dir or "."
    return setmetatable({
        settings = settings,
        data_dir = data_dir,
    }, self)
end

-- The hash keeps the user VID out of filenames while giving each login a
-- stable database that can be reused when the user switches back.
function LibraryDB:accountKey()
    local account = self.settings:get("account", {})
    local vid = type(account) == "table" and tostring(account.user_vid or "") or ""
    if self.cached_vid ~= vid then
        self.cached_account_key = vid ~= ""
            and Crypto.sha256_hex("weread-library:" .. vid):sub(1, 20) or nil
        self.cached_vid = vid
    end
    return self.cached_account_key
end

function LibraryDB:databasePath()
    local account_key = self:accountKey()
    if not account_key then return nil end
    return self.data_dir .. "/library-" .. account_key .. ".db"
end

local function addMissingColumns(db, name, definitions)
    local stmt = db:prepare("PRAGMA table_info(" .. name .. ")")
    local row, present = stmt:reset():step(), {}
    while row do
        present[row[2]] = true
        row = stmt:step()
    end
    close_statement(stmt)
    for column, definition in pairs(definitions) do
        if not present[column] then
            db:exec("ALTER TABLE " .. name .. " ADD COLUMN " .. column .. " " .. definition)
        end
    end
end

local function annotation_scalar(value)
    local kind = type(value)
    if kind == "string" or kind == "number" or kind == "boolean" then
        return value
    end
end

local function annotation_copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = annotation_copy(item) end
    return result
end

local function canonical(value)
    if type(value) ~= "table" then
        return type(value) .. ":" .. tostring(value)
    end
    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = canonical(key) .. "=" .. canonical(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function annotation_kind(item)
    if type(item) == "table" and item.drawer ~= nil and item.drawer ~= false then
        return tostring(item.note or ""):match("^%s*$")
            and "highlight" or "thought"
    end
    return "bookmark"
end

-- Compare only fields that affect WeRead cloud records. Reflowable layout
-- page numbers (pageno), timestamps, and local highlight styles/colors must
-- never trigger cloud delete-and-recreate storms.
local function annotation_semantic(value)
    if type(value) ~= "table" then return {} end
    local result = {
        kind = value.kind or annotation_kind(value),
        text = value.text,
        text_orig = value.text_orig,
        note = value.note,
        pos0 = value.pos0,
        pos1 = value.pos1,
        xpointer = value.xpointer,
    }
    if type(value.page) == "string" and value.page ~= "" then
        result.page = value.page
    end
    return result
end

local function annotation_content_hash(kind, value)
    return Crypto.sha256_hex(
        tostring(kind or "") .. "\31" .. canonical(annotation_semantic(value))
    ):sub(1, 32)
end

-- Exact pre-v1.8.19 semantic hash (excluded only upload and upload_error).
-- Used strictly during Schema v10 migration to convert unedited v1.8.18
-- replacement_hash values without triggering a redundant delete-and-recreate.
local function legacy_v18_annotation_semantic(value)
    local result = {}
    for key, item in pairs(type(value) == "table" and value or {}) do
        if key ~= "upload" and key ~= "upload_error" then
            result[key] = item
        end
    end
    return result
end

local function legacy_v18_content_hash(kind, value)
    return Crypto.sha256_hex(
        tostring(kind or "") .. "\31" .. canonical(legacy_v18_annotation_semantic(value))
    ):sub(1, 32)
end

local function annotation_doc_fragment(item)
    if type(item) ~= "table" then return nil end
    for _, key in ipairs({ "pos0", "pos1", "page", "xpointer" }) do
        local v = item[key]
        if type(v) == "string" then
            local idx = v:match("/DocFragment%[(%d+)%]")
            if idx then return idx end
        end
    end
    return nil
end

local function legacy_split_positions_related(old_item, new_item)
    if type(old_item) ~= "table" or type(new_item) ~= "table" then return false end
    local old_df = annotation_doc_fragment(old_item)
    local new_df = annotation_doc_fragment(new_item)
    if old_df and new_df then
        return old_df == new_df
    end
    if old_item.pos0 ~= nil and old_item.pos0 == new_item.pos0 then return true end
    if old_item.pos1 ~= nil and old_item.pos1 == new_item.pos1 then return true end
    if old_item.page ~= nil and tostring(old_item.page) ~= ""
        and old_item.page == new_item.page then return true end
    if old_item.xpointer ~= nil and tostring(old_item.xpointer) ~= ""
        and old_item.xpointer == new_item.xpointer then return true end
    local old_text = tostring(old_item.text or "")
    local new_text = tostring(new_item.text or "")
    if old_text ~= "" and new_text ~= ""
        and (old_text:find(new_text, 1, true) or new_text:find(old_text, 1, true)) then
        return true
    end
    local old_note = tostring(old_item.note or "")
    local new_note = tostring(new_item.note or "")
    return old_note ~= "" and old_note == new_note
end

local function annotation_explicit_id(item)
    if type(item) ~= "table" then return nil end
    for _, key in ipairs({ "id", "uuid", "annotation_id", "annotationId" }) do
        local value = annotation_scalar(item[key])
        if value ~= nil and tostring(value) ~= "" then
            return tostring(value)
        end
    end
    return nil
end

local function repair_legacy_annotation_outbox(db, from_version)
    from_version = tonumber(from_version) or 0
    addMissingColumns(db, "local_annotation_outbox", {
        remote_payload = "TEXT NOT NULL DEFAULT ''",
        remote_content_hash = "TEXT NOT NULL DEFAULT ''",
        replacement_kind = "TEXT NOT NULL DEFAULT ''",
        replacement_hash = "TEXT NOT NULL DEFAULT ''",
        replacement_payload = "TEXT NOT NULL DEFAULT ''",
        reject_count = "INTEGER NOT NULL DEFAULT 0",
        reject_hash = "TEXT NOT NULL DEFAULT ''",
    })
    db:exec([[
        CREATE INDEX IF NOT EXISTS local_annotation_review_order
            ON local_annotation_outbox(sync_state, updated_at DESC, book_id, local_id)
    ]])
    if from_version < 10 then
        -- Convert pre-v1.8.19 replacement_hash values computed with the older
        -- full-table hash so unedited in-progress replacements finish cleanly
        -- without triggering a duplicate create-and-delete.
        local hash_stmt = db:prepare([[
            SELECT local_id, kind, payload, replacement_kind, replacement_hash
              FROM local_annotation_outbox
             WHERE replacement_id<>'' AND replacement_hash<>''
        ]])
        local hash_update = db:prepare([[
            UPDATE local_annotation_outbox SET replacement_hash=? WHERE local_id=?
        ]])
        local hrow = hash_stmt:reset():step()
        while hrow do
            local parsed = decode(hrow[3])
            local r_kind = tostring(hrow[4] or "")
            local r_hash = tostring(hrow[5] or "")
            local effective_kind = r_kind ~= "" and r_kind or tostring(hrow[2])
            if parsed and r_hash ~= "" then
                local new_hash = annotation_content_hash(effective_kind, parsed)
                if r_hash ~= new_hash
                    and r_hash == legacy_v18_content_hash(effective_kind, parsed) then
                    hash_update:reset():bind(new_hash, tostring(hrow[1])):step()
                end
            end
            hrow = hash_stmt:step()
        end
        close_statement(hash_stmt)
        close_statement(hash_update)

        -- Re-pair native KOReader highlight resizes that v1.8.18 (or earlier)
        -- saved as two separate rows (old delete_pending + new local_only /
        -- local_existing sharing book_id, document_path, and datetime). Merge
        -- unambiguous 1-to-1 pairs into a single replacement row so the old
        -- cloud copy is never deleted before the resized version is created;
        -- quarantine ambiguous multi-matches instead of deleting blindly.
        local old_groups, new_groups = {}, {}
        local split_stmt = db:prepare([[
            SELECT local_id, book_id, document_path, kind, payload, present,
                   sync_state, remote_id, remote_kind, remote_payload,
                   remote_content_hash, upload_payload, last_error
              FROM local_annotation_outbox
             WHERE replacement_id=''
               AND (
                   (present=0 AND sync_state='delete_pending' AND remote_id<>'')
                   OR (present=1 AND sync_state IN ('local_only', 'local_existing')
                       AND remote_id='')
               )
        ]])
        local srow = split_stmt:reset():step()
        while srow do
            local parsed = decode(srow[5])
            local dt = type(parsed) == "table" and not annotation_explicit_id(parsed)
                and tostring(parsed.datetime or "") or ""
            if dt ~= "" then
                local group_key = table.concat({
                    tostring(srow[2]), tostring(srow[3]), dt,
                }, "\31")
                local entry = {
                    local_id = tostring(srow[1]),
                    kind = tostring(srow[4]),
                    parsed = parsed,
                    present = tonumber(srow[6]) == 1,
                    sync_state = tostring(srow[7]),
                    remote_id = tostring(srow[8] or ""),
                    remote_kind = tostring(srow[9] or ""),
                    remote_payload = tostring(srow[10] or ""),
                    remote_content_hash = tostring(srow[11] or ""),
                    upload_payload = tostring(srow[12] or ""),
                    last_error = tostring(srow[13] or ""),
                }
                if not entry.present then
                    old_groups[group_key] = old_groups[group_key] or {}
                    old_groups[group_key][#old_groups[group_key] + 1] = entry
                else
                    new_groups[group_key] = new_groups[group_key] or {}
                    new_groups[group_key][#new_groups[group_key] + 1] = entry
                end
            end
            srow = split_stmt:step()
        end
        close_statement(split_stmt)

        local merge_update = db:prepare([[
            UPDATE local_annotation_outbox
               SET sync_state=?, remote_id=?, remote_kind=?, remote_payload=?,
                   remote_content_hash=?, last_error=?,
                   reject_count=0, reject_hash='', last_attempt_at=0,
                   claim_token='', claimed_at=0
             WHERE local_id=?
        ]])
        local merge_delete = db:prepare([[
            DELETE FROM local_annotation_outbox WHERE local_id=?
        ]])
        local split_quarantine = db:prepare([[
            UPDATE local_annotation_outbox
               SET sync_state='delete_unknown',
                   last_error='legacy_split_ambiguous',
                   claim_token='', claimed_at=0
             WHERE local_id=?
        ]])
        for group_key, olds in pairs(old_groups) do
            local news = new_groups[group_key]
            if news and #news > 0 then
                if #olds == 1 and #news == 1
                    and legacy_split_positions_related(olds[1].parsed, news[1].parsed) then
                    local old_e, new_e = olds[1], news[1]
                    local r_payload = old_e.remote_payload
                    if r_payload == "" and old_e.upload_payload ~= "" then
                        r_payload = old_e.upload_payload
                    end
                    local r_hash = old_e.remote_content_hash
                    if r_hash == "" then
                        r_hash = annotation_content_hash(old_e.kind, old_e.parsed)
                    end
                    local next_state, next_err
                    if old_e.remote_kind == "thought" and r_payload == "" then
                        next_state = "unknown"
                        next_err = "legacy_remote_payload_unverified"
                    elseif old_e.remote_kind ~= "" and old_e.remote_kind ~= new_e.kind then
                        next_state = "delete_pending"
                        next_err = new_e.last_error
                    else
                        next_state = "update_pending"
                        next_err = new_e.last_error
                    end
                    merge_update:reset():bind(
                        next_state, old_e.remote_id, old_e.remote_kind,
                        r_payload, r_hash, tostring(next_err or ""), new_e.local_id
                    ):step()
                    merge_delete:reset():bind(old_e.local_id):step()
                else
                    for _, old_e in ipairs(olds) do
                        split_quarantine:reset():bind(old_e.local_id):step()
                    end
                end
            end
        end
        close_statement(merge_update)
        close_statement(merge_delete)
        close_statement(split_quarantine)

        -- Schema v8 (v1.8.18) unconditionally copied upload_payload into
        -- remote_payload and replacement_payload even on pre-v1.8.18 modified
        -- thoughts. Clear those unverified copies when upgrading from v8/v9
        -- (rows created in v1.8.19+ or merged above carry remote_content_hash).
        if from_version >= 8 then
            db:exec([[
                UPDATE local_annotation_outbox
                   SET remote_payload=''
                 WHERE remote_id<>'' AND remote_kind='thought'
                   AND remote_content_hash=''
                   AND remote_payload<>'' AND remote_payload=upload_payload
                   AND sync_state IN ('update_pending', 'delete_pending')
            ]])
            local v8_rep_stmt = db:prepare([[
                SELECT local_id, kind, payload, upload_payload,
                       remote_kind, remote_payload,
                       replacement_kind, replacement_hash, replacement_payload
                  FROM local_annotation_outbox
                 WHERE replacement_id<>'' AND remote_content_hash=''
                   AND sync_state='replace_delete_pending'
            ]])
            local v8_rep_clear = db:prepare([[
                UPDATE local_annotation_outbox
                   SET remote_payload=?, replacement_payload=?
                 WHERE local_id=?
            ]])
            local v8_row = v8_rep_stmt:reset():step()
            while v8_row do
                local parsed = decode(v8_row[3])
                local cur_hash = parsed
                    and annotation_content_hash(tostring(v8_row[2]), parsed) or ""
                local r_hash = tostring(v8_row[8] or "")
                if r_hash == "" or r_hash ~= cur_hash then
                    local upload_raw = tostring(v8_row[4] or "")
                    local rem_payload = tostring(v8_row[6] or "")
                    local rep_payload = tostring(v8_row[9] or "")
                    local changed = false
                    if tostring(v8_row[5] or "") == "thought"
                        and rem_payload ~= "" and rem_payload == upload_raw then
                        rem_payload = ""
                        changed = true
                    end
                    if tostring(v8_row[7] or "") == "thought"
                        and rep_payload ~= "" and rep_payload == upload_raw then
                        rep_payload = ""
                        changed = true
                    end
                    if changed then
                        v8_rep_clear:reset():bind(
                            rem_payload, rep_payload, tostring(v8_row[1])
                        ):step()
                    end
                end
                v8_row = v8_rep_stmt:step()
            end
            close_statement(v8_rep_stmt)
            close_statement(v8_rep_clear)
        end
    end
    -- Backfill remote_payload only when upload_payload provably reflects the
    -- confirmed remote item (synced rows, or bookmarks whose removeBookmark
    -- endpoint only requires bookmarkId). Never copy an edited thought's new
    -- upload_payload as historical review/delete coordinates.
    db:exec([[
        UPDATE local_annotation_outbox
           SET remote_payload=upload_payload
         WHERE remote_id<>'' AND remote_payload=''
           AND upload_payload IS NOT NULL AND upload_payload<>''
           AND (sync_state='synced' OR remote_kind<>'thought')
    ]])
    -- Backfill replacement_payload when the replacement is not a thought, or
    -- when its recorded replacement_hash still matches the current local row.
    local rep_stmt = db:prepare([[
        SELECT local_id, kind, payload, upload_payload, replacement_kind, replacement_hash
          FROM local_annotation_outbox
         WHERE replacement_id<>'' AND replacement_payload=''
           AND upload_payload IS NOT NULL AND upload_payload<>''
    ]])
    local rep_update = db:prepare([[
        UPDATE local_annotation_outbox SET replacement_payload=? WHERE local_id=?
    ]])
    local rep_row = rep_stmt:reset():step()
    while rep_row do
        local r_kind = tostring(rep_row[5] or "")
        local r_hash = tostring(rep_row[6] or "")
        local parsed = decode(rep_row[3])
        local cur_hash = parsed and annotation_content_hash(tostring(rep_row[2]), parsed) or ""
        if r_kind ~= "thought" or (r_hash ~= "" and r_hash == cur_hash) then
            rep_update:reset():bind(tostring(rep_row[4]), tostring(rep_row[1])):step()
        end
        rep_row = rep_stmt:step()
    end
    close_statement(rep_stmt)
    close_statement(rep_update)

    -- Backfill remote_content_hash for synced rows so future offline
    -- delete/restore cycles can verify whether local edits match WeRead.
    local sync_stmt = db:prepare([[
        SELECT local_id, kind, payload
          FROM local_annotation_outbox
         WHERE sync_state='synced' AND remote_id<>'' AND remote_content_hash=''
    ]])
    local sync_update = db:prepare([[
        UPDATE local_annotation_outbox SET remote_content_hash=? WHERE local_id=?
    ]])
    local sync_row = sync_stmt:reset():step()
    while sync_row do
        local parsed = decode(sync_row[3])
        if parsed then
            local hash = annotation_content_hash(tostring(sync_row[2]), parsed)
            sync_update:reset():bind(hash, tostring(sync_row[1])):step()
        end
        sync_row = sync_stmt:step()
    end
    close_statement(sync_stmt)
    close_statement(sync_update)

    -- Older versions could flip delete_unknown rows back to delete_pending
    -- with an empty remote_id, or downgrade replace_delete_pending rows back
    -- to delete_pending after replacement_id was already created remotely.
    db:exec([[
        UPDATE local_annotation_outbox
           SET sync_state='replace_delete_pending',
               claim_token='', claimed_at=0
         WHERE replacement_id<>'' AND remote_id<>''
           AND sync_state IN ('delete_pending', 'update_pending', 'local_only')
    ]])
    db:exec([[
        UPDATE local_annotation_outbox
           SET sync_state='replace_delete_unknown',
               claim_token='', claimed_at=0
         WHERE replacement_id<>'' AND remote_id=''
           AND sync_state IN ('delete_pending', 'update_pending', 'local_only')
    ]])
    db:exec([[
        UPDATE local_annotation_outbox
           SET sync_state=CASE WHEN present=0 THEN 'delete_unknown' ELSE 'unknown' END,
               last_error=CASE
                   WHEN last_error IS NULL OR last_error='' THEN 'legacy_missing_remote_id'
                   ELSE last_error
               END,
               claim_token='', claimed_at=0
         WHERE sync_state='delete_pending' AND remote_id='' AND replacement_id=''
    ]])
    -- Legacy pre-v1.8.18 modified thoughts lack verified historical
    -- remote_payload coordinates for review/delete. Quarantine them for user
    -- review rather than sending modified selection coordinates to WeRead.
    db:exec([[
        UPDATE local_annotation_outbox
           SET sync_state=CASE
                   WHEN replacement_id<>'' THEN 'replace_delete_unknown'
                   WHEN present=0 THEN 'delete_unknown'
                   ELSE 'unknown'
               END,
               last_error=CASE
                   WHEN last_error IS NULL OR last_error='' THEN 'legacy_remote_payload_unverified'
                   ELSE last_error
               END,
               claim_token='', claimed_at=0
         WHERE remote_id<>'' AND remote_kind='thought'
           AND (remote_payload IS NULL OR remote_payload='')
           AND sync_state IN ('update_pending', 'delete_pending', 'replace_delete_pending')
    ]])
end

function LibraryDB:open()
    local path = self:databasePath()
    if not path then
        logger.info("library_db skipped without an identified account")
        return nil
    end
    local SQ3 = getSQ3()
    if not SQ3 then
        logger.warn("library_db lua-ljsqlite3 unavailable")
        return nil
    end
    local ok, db = pcall(SQ3.open, path)
    if not ok or not db then
        logger.warn("library_db open failed:", path, db)
        return nil
    end
    local schema_ok, schema_err = pcall(function()
        -- The reader, FileManager and their workers open separate handles.
        -- A status read must not try to change the journal mode or migrate
        -- the schema while another handle is committing a receipt.
        db:exec("PRAGMA busy_timeout=750")
        db:exec("PRAGMA synchronous=NORMAL")
        local stmt = db:prepare("PRAGMA user_version")
        local version = tonumber(stmt:reset():step()[1]) or 0
        close_statement(stmt)
        if version >= SCHEMA_VERSION then return end
        db:exec("PRAGMA journal_mode=WAL")
        db:exec("BEGIN IMMEDIATE")
        db:exec([[
            CREATE TABLE IF NOT EXISTS read_time_intervals (
                id INTEGER PRIMARY KEY,
                reading_day INTEGER NOT NULL,
                book_id TEXT NOT NULL,
                started_at INTEGER NOT NULL,
                ended_at INTEGER NOT NULL CHECK (ended_at > started_at)
            )
        ]])
        db:exec("CREATE INDEX IF NOT EXISTS read_interval_end ON read_time_intervals(reading_day, book_id, ended_at)")
        if version >= 5 then
            repair_legacy_annotation_outbox(db, version)
            db:exec("PRAGMA user_version=" .. SCHEMA_VERSION)
            db:exec("COMMIT")
            return
        end
        db:exec([[
            CREATE TABLE IF NOT EXISTS books (
                book_id           TEXT PRIMARY KEY,
                kind              TEXT NOT NULL DEFAULT 'book',
                payload           TEXT NOT NULL,
                on_shelf          INTEGER NOT NULL DEFAULT 0,
                shelf_position    INTEGER,
                shelf_updated_at  INTEGER,
                detail_updated_at INTEGER,
                detail_payload    TEXT
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS chapters (
                book_id      TEXT NOT NULL,
                chapter_uid  TEXT NOT NULL,
                position     INTEGER NOT NULL,
                payload      TEXT NOT NULL,
                updated_at   INTEGER NOT NULL,
                PRIMARY KEY (book_id, chapter_uid)
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS shelf_state (
                name TEXT PRIMARY KEY,
                payload TEXT NOT NULL
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS read_time_outbox (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                book_id         TEXT NOT NULL,
                elapsed_seconds INTEGER NOT NULL,
                retry_after     INTEGER NOT NULL DEFAULT 0,
                position_payload TEXT,
                created_at      INTEGER NOT NULL,
                state           TEXT NOT NULL DEFAULT 'pending',
                last_error      TEXT,
                claim_token     TEXT NOT NULL DEFAULT '',
                claimed_at      INTEGER NOT NULL DEFAULT 0
                , capture_segments TEXT NOT NULL DEFAULT ''
            )
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS read_time_online_tail (
                book_id         TEXT PRIMARY KEY,
                elapsed_seconds INTEGER NOT NULL DEFAULT 0,
                capture_segments TEXT NOT NULL DEFAULT ''
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS local_annotation_snapshots (
                book_id       TEXT NOT NULL,
                document_path TEXT NOT NULL,
                payload       TEXT NOT NULL,
                updated_at    INTEGER NOT NULL,
                sync_state    TEXT NOT NULL DEFAULT 'local_pending',
                PRIMARY KEY (book_id, document_path)
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS local_annotation_outbox (
                local_id            TEXT PRIMARY KEY,
                book_id             TEXT NOT NULL,
                document_path       TEXT NOT NULL,
                kind                TEXT NOT NULL,
                payload             TEXT NOT NULL,
                upload_payload      TEXT,
                remote_payload      TEXT NOT NULL DEFAULT '',
                remote_content_hash TEXT NOT NULL DEFAULT '',
                present             INTEGER NOT NULL DEFAULT 1,
                sync_state          TEXT NOT NULL DEFAULT 'local_only',
                remote_id           TEXT NOT NULL DEFAULT '',
                remote_kind         TEXT NOT NULL DEFAULT '',
                replacement_id      TEXT NOT NULL DEFAULT '',
                replacement_kind    TEXT NOT NULL DEFAULT '',
                replacement_hash    TEXT NOT NULL DEFAULT '',
                replacement_payload TEXT NOT NULL DEFAULT '',
                reject_count        INTEGER NOT NULL DEFAULT 0,
                reject_hash         TEXT NOT NULL DEFAULT '',
                created_at          INTEGER NOT NULL,
                updated_at          INTEGER NOT NULL,
                last_attempt_at     INTEGER NOT NULL DEFAULT 0,
                last_error          TEXT
                , claim_token       TEXT NOT NULL DEFAULT ''
                , claimed_at        INTEGER NOT NULL DEFAULT 0
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS sync_status_meta (
                name TEXT PRIMARY KEY,
                value INTEGER NOT NULL
            ) WITHOUT ROWID
        ]])
        -- Keep evidence after a successful POST leaves the retry queue. The
        -- server's reading statistics come from a separate read-only API.
        db:exec([[
            CREATE TABLE IF NOT EXISTS read_time_receipt_days (
                received_day   TEXT NOT NULL,
                captured_day   TEXT NOT NULL,
                book_id        TEXT NOT NULL,
                online_seconds INTEGER NOT NULL DEFAULT 0,
                replay_seconds INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (received_day, captured_day, book_id)
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS last_manual_sync (
                id INTEGER PRIMARY KEY CHECK (id=1),
                reason TEXT NOT NULL,
                attempted_at INTEGER NOT NULL
            )
        ]])
        addMissingColumns(db, "books", { detail_payload = "TEXT" })
        addMissingColumns(db, "read_time_outbox", {
            claim_token = "TEXT NOT NULL DEFAULT ''", claimed_at = "INTEGER NOT NULL DEFAULT 0",
            retry_after = "INTEGER NOT NULL DEFAULT 0",
            capture_segments = "TEXT NOT NULL DEFAULT ''",
        })
        addMissingColumns(db, "read_time_online_tail", {
            capture_segments = "TEXT NOT NULL DEFAULT ''",
        })
        addMissingColumns(db, "local_annotation_outbox", {
            claim_token = "TEXT NOT NULL DEFAULT ''", claimed_at = "INTEGER NOT NULL DEFAULT 0",
            replacement_id = "TEXT NOT NULL DEFAULT ''",
        })
        repair_legacy_annotation_outbox(db, version)
        -- KOReader page bookmarks are local navigation markers. Older builds
        -- classified them as uploadable annotations even though they have no
        -- selected range and can never satisfy WeRead's highlight contract.
        -- Reclassify only rows that provably never reached a write attempt.
        -- Remote identities, tombstones and ambiguous writes keep their exact
        -- state so the migration cannot hide or replay uncertain mutations.
        db:exec([[
            CREATE TEMP TABLE weread_local_bookmark_migration (
                local_id TEXT PRIMARY KEY
            ) WITHOUT ROWID
        ]])
        local legacy_pages = db:prepare([[
            SELECT local_id, payload FROM local_annotation_outbox
             WHERE kind='bookmark'
               AND sync_state IN ('local_only','local_existing')
               AND remote_id='' AND remote_kind='' AND replacement_id=''
               AND (upload_payload IS NULL OR upload_payload='')
               AND last_attempt_at=0
        ]])
        local remember_page = db:prepare([[
            INSERT OR IGNORE INTO weread_local_bookmark_migration (local_id)
            VALUES (?)
        ]])
        local legacy_page = legacy_pages:reset():step()
        while legacy_page do
            if local_page_bookmark(decode(legacy_page[2])) then
                remember_page:reset():bind(tostring(legacy_page[1])):step()
            end
            legacy_page = legacy_pages:step()
        end
        close_statement(legacy_pages)
        close_statement(remember_page)
        db:exec([[
            UPDATE local_annotation_outbox
               SET sync_state='local_bookmark', last_error='',
                   claim_token='', claimed_at=0
             WHERE local_id IN (
                SELECT local_id FROM weread_local_bookmark_migration
             )
        ]])
        db:exec("DROP TABLE weread_local_bookmark_migration")
        db:exec("CREATE INDEX IF NOT EXISTS chapters_position ON chapters(book_id, position)")
        db:exec("CREATE INDEX IF NOT EXISTS read_time_pending ON read_time_outbox(state, id)")
        db:exec([[
            CREATE INDEX IF NOT EXISTS local_annotation_pending
                ON local_annotation_outbox(sync_state, updated_at)
        ]])
        db:exec("PRAGMA user_version=" .. SCHEMA_VERSION)
        db:exec("COMMIT")
    end)
    if not schema_ok then
        pcall(function() db:exec("ROLLBACK") end)
        logger.warn("library_db schema init failed:", schema_err)
        pcall(function() db:close() end)
        return nil
    end
    return db
end

-- Sub-interval connected time stays out of the offline outbox. It survives a
-- close/reopen or restart without making Home claim that offline work exists.
function LibraryDB:onlineReadTail(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return 0 end
    local db = self:open()
    if not db then return 0 end
    local stmt
    local seconds = 0
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT elapsed_seconds FROM read_time_online_tail WHERE book_id=?
        ]])
        local row = stmt:reset():bind(book_id):step()
        seconds = row and tonumber(row[1]) or 0
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and math.max(0, seconds) or 0
end

-- Keep the measured timeline independently of delivery. An interval can be
-- extended only by a measurement starting exactly at its end on the same day.
local function record_intervals(db, book_id, segments)
    if not segments[1] or segments[1].captured_at <= 0 then return end
    local stmt = db:prepare([[
        INSERT INTO read_time_intervals(id, reading_day, book_id, started_at, ended_at)
        VALUES ((SELECT id FROM read_time_intervals
                  WHERE reading_day=? AND book_id=? AND ended_at=? ORDER BY id DESC LIMIT 1),
                ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET ended_at=excluded.ended_at
    ]])
    local ok, err = pcall(function()
        for _, segment in ipairs(segments) do
            local start = segment.captured_at
            local day = capture_day(start)
            stmt:reset():bind(day, book_id, start, day, book_id, start, start + segment.seconds):step()
        end
    end)
    close_statement(stmt)
    if not ok then error(err, 0) end
end

local function write_carried_read_time(self, book_id, elapsed, position, options)
    options = options or {}
    local interval = math.max(1, math.floor(tonumber(options.interval) or 30))
    local captured_at = tonumber(options.captured_at)
    local position_payload, encode_err = encode(position or {})
    if not position_payload then
        logger.warn("library_db carried read time encode failed:", encode_err)
        return false
    end
    local db = self:open()
    if not db then return false end
    local stmt
    local transaction_open = false
    local first_id
    local queued_at = os.time()
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        stmt = db:prepare([[
            SELECT elapsed_seconds, capture_segments
              FROM read_time_online_tail WHERE book_id=?
        ]])
        local row = stmt:reset():bind(book_id):step()
        local carried = row and math.max(0, tonumber(row[1]) or 0) or 0
        local segments = stored_capture_segments(row and row[2], carried, 0)
        local measured = new_capture_segments(captured_at, elapsed)
        record_intervals(db, book_id, measured)
        for _, segment in ipairs(measured) do
            append_capture_segment(segments, segment.captured_at, segment.seconds)
        end
        local total = carried + elapsed
        close_statement(stmt)
        stmt = nil
        stmt = db:prepare("DELETE FROM read_time_online_tail WHERE book_id=?")
        stmt:reset():bind(book_id):step()
        close_statement(stmt)
        stmt = nil
        if options.handoff_due == true or options.offline == true then
            stmt = db:prepare([[
                SELECT id FROM read_time_outbox
                 WHERE book_id=? AND state='live_pending' ORDER BY id LIMIT 1
            ]])
            local live_row = stmt:reset():bind(book_id):step()
            first_id = live_row and tonumber(live_row[1]) or first_id
            close_statement(stmt)
            stmt = db:prepare([[
                UPDATE read_time_outbox
                   SET state='pending', claim_token='', claimed_at=0
                 WHERE book_id=? AND state='live_pending'
            ]])
            stmt:reset():bind(book_id):step()
            close_statement(stmt)
            stmt = nil
        end
        local deliver = options.offline == true and total
            or options.flush == true and math.floor(total / interval) * interval or 0
        local remainder = total - deliver
        if deliver > 0 then
            stmt = db:prepare([[
                INSERT INTO read_time_outbox
                    (book_id, elapsed_seconds, position_payload, created_at,
                     state, claim_token, capture_segments)
                VALUES (?, ?, ?, ?, ?, ?, ?)
            ]])
            local chunk = options.offline == true and 30 or math.min(60, interval)
            while deliver > 0 do
                local seconds = math.min(chunk, deliver)
                local row_segments
                row_segments, segments = take_capture_segments(segments, seconds)
                local segment_payload = assert(encode(row_segments))
                local state = (options.offline == true
                    or options.handoff_due == true) and "pending" or "live_pending"
                stmt:reset():bind(book_id, seconds, position_payload, queued_at, state,
                    state == "live_pending" and PROCESS_ID or "", segment_payload):step()
                if not first_id then
                    local id_stmt = db:prepare("SELECT last_insert_rowid()")
                    local id_row = id_stmt:reset():step()
                    first_id = id_row and tonumber(id_row[1]) or nil
                    close_statement(id_stmt)
                end
                deliver = deliver - seconds
            end
            close_statement(stmt)
            stmt = nil
        end
        if remainder > 0 then
            local tail_payload = assert(encode(segments))
            stmt = db:prepare([[
                INSERT INTO read_time_online_tail
                    (book_id, elapsed_seconds, capture_segments)
                VALUES (?, ?, ?)
                ON CONFLICT(book_id) DO UPDATE SET
                    elapsed_seconds=excluded.elapsed_seconds,
                    capture_segments=excluded.capture_segments
            ]])
            stmt:reset():bind(book_id, remainder, tail_payload):step()
            close_statement(stmt)
            stmt = nil
        end
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db carried read time write failed:", err)
    elseif first_id and (options.offline == true
            or options.handoff_due == true) then status_changed(self) end
    return ok, ok and first_id or nil
end

-- Add active connected seconds to the private tail. A normal timer tick sets
-- flush=true and reserves complete intervals as hidden live rows. Close and
-- suspend hand full intervals to replay while retaining only the short tail.
function LibraryDB:stageOnlineReadTime(book_id, elapsed_seconds, position,
        interval_seconds, flush, handoff_due, captured_at)
    book_id = tostring(book_id or "")
    local elapsed = math.max(0, math.floor(tonumber(elapsed_seconds) or 0))
    if book_id == "" or (elapsed <= 0 and flush ~= true) then return false end
    return write_carried_read_time(self, book_id, elapsed, position, {
        interval = interval_seconds,
        flush = flush == true,
        handoff_due = handoff_due == true,
        captured_at = captured_at,
    })
end

-- A real offline boundary converts the private tail and newly elapsed time to
-- the existing replay queue atomically.
function LibraryDB:enqueueOfflineReadTime(book_id, elapsed_seconds, position, captured_at)
    book_id = tostring(book_id or "")
    local elapsed = math.max(0, math.floor(tonumber(elapsed_seconds) or 0))
    if book_id == "" then return false end
    return write_carried_read_time(self, book_id, elapsed, position, {
        offline = true,
        captured_at = captured_at,
    })
end

function LibraryDB:nextLiveReadTime(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return nil end
    local db = self:open()
    if not db then return nil end
    local stmt
    local id
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT id FROM read_time_outbox
             WHERE book_id=? AND state='live_pending' ORDER BY id LIMIT 1
        ]])
        local row = stmt:reset():bind(book_id):step()
        id = row and tonumber(row[1]) or nil
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and id or nil
end

function LibraryDB:releaseLiveReadTime(id)
    local db = self:open()
    if not db then return false end
    local stmt
    local affected = 0
    local ok = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='pending', claim_token='', claimed_at=0, retry_after=0
             WHERE id=? AND state='live_pending'
        ]])
        stmt:reset():bind(tonumber(id)):step()
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if ok and affected == 1 then status_changed(self) end
    return ok and affected == 1
end

function LibraryDB:releaseLiveReadTimeForBook(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return false, 0 end
    local db = self:open()
    if not db then return false, 0 end
    local stmt
    local affected = 0
    local ok = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='pending', claim_token='', claimed_at=0, retry_after=0
             WHERE book_id=? AND state='live_pending'
        ]])
        stmt:reset():bind(book_id):step()
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if ok and affected > 0 then status_changed(self) end
    return ok and affected > 0, affected
end

-- Offline replay uses 30-second slices. A normal connected report may
-- reserve the full user-selected interval in one row, retaining the same WAL.
function LibraryDB:enqueueReadTime(book_id, elapsed_seconds, position, options)
    book_id = tostring(book_id or "")
    local remaining = math.floor(tonumber(elapsed_seconds) or 0)
    if book_id == "" or remaining <= 0 then return false end
    local limit = math.max(1, math.min(60, math.floor(tonumber(options and options.max_chunk_seconds) or 30)))
    local segments = new_capture_segments(options and options.captured_at, remaining)
    local position_payload, encode_err = encode(position or {})
    if not position_payload then
        logger.warn("library_db read time encode failed:", encode_err)
        return false
    end
    local db = self:open()
    if not db then return false end
    local transaction_open = false
    local stmt
    local first_id
    local queued_at = os.time()
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        record_intervals(db, book_id, segments)
        stmt = db:prepare([[
            INSERT INTO read_time_outbox
                (book_id, elapsed_seconds, position_payload, created_at, state,
                 capture_segments)
            VALUES (?, ?, ?, ?, 'pending', ?)
        ]])
        while remaining > 0 do
            local seconds = math.min(limit, remaining)
            local row_segments
            row_segments, segments = take_capture_segments(segments, seconds)
            local segment_payload = assert(encode(row_segments))
            stmt:reset():bind(book_id, seconds, position_payload, queued_at,
                segment_payload):step()
            if not first_id then
                local id_stmt = db:prepare("SELECT last_insert_rowid()")
                local id_row = id_stmt:reset():step()
                first_id = id_row and tonumber(id_row[1]) or nil
                close_statement(id_stmt)
            end
            remaining = remaining - seconds
        end
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time write failed:", err)
    else status_changed(self) end
    return ok, ok and first_id or nil
end

function LibraryDB:nextReadTime()
    local db = self:open()
    if not db then return nil end
    local stmt
    local item
    local ok, err = pcall(function()
        stmt = db:prepare([[
            SELECT id, book_id, elapsed_seconds, position_payload, created_at,
                   capture_segments
              FROM read_time_outbox
             WHERE state='pending' AND retry_after<=strftime('%s','now')
             ORDER BY id LIMIT 1
        ]])
        local row = stmt:reset():step()
        if row then
            item = {
                id = tonumber(row[1]),
                book_id = tostring(row[2]),
                elapsed_seconds = tonumber(row[3]) or 0,
                position = decode(row[4]) or {},
                created_at = tonumber(row[5]) or 0,
                capture_segments = row[6],
            }
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time read failed:", err) end
    return ok and item or nil
end

function LibraryDB:claimReadTime(owner, exact_id, refreshed_position, live_only)
    local path = self:databasePath()
    local account_key = self:accountKey()
    local db = self:open()
    if not db then return nil end
    local token = table.concat({ PROCESS_ID, tostring(owner or "reader"),
        tostring(os.time()), tostring(math.random(100000, 999999)) }, ":")
    local refreshed_payload
    if type(refreshed_position) == "table" and next(refreshed_position) ~= nil then
        refreshed_payload = encode(refreshed_position)
    end
    local stmt
    local item
    local transaction_open = false
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        if exact_id ~= nil then
            stmt = db:prepare([[
                SELECT id, book_id, elapsed_seconds, position_payload, created_at,
                       state, capture_segments
                  FROM read_time_outbox
                 WHERE id=? AND state IN ('pending','live_pending') LIMIT 1
            ]])
            stmt:reset():bind(tonumber(exact_id))
        else
            stmt = db:prepare([[
                SELECT id, book_id, elapsed_seconds, position_payload, created_at,
                       state, capture_segments
                  FROM read_time_outbox
                 WHERE state='pending' AND retry_after<=strftime('%s','now') ORDER BY id LIMIT 1
            ]])
            stmt:reset()
        end
        local row = stmt:step()
        close_statement(stmt)
        stmt = nil
        if row and (not live_only or row[6] == "live_pending") then
            local seconds = tonumber(row[3]) or 0
            local live = tostring(row[6] or "") == "live_pending"
            local position_payload = live and refreshed_payload or nil
            position_payload = position_payload or row[4]
            local segments = stored_capture_segments(row[7], seconds, row[5])
            if not exact_id and seconds > 30 then
                -- A 60-second live reservation may have gone offline before
                -- its first POST. Replay that untouched duration in 30s slices.
                local first_segments, remainder_segments = take_capture_segments(segments, 30)
                stmt = db:prepare([[
                    INSERT INTO read_time_outbox
                        (book_id, elapsed_seconds, position_payload, created_at,
                         state, capture_segments)
                    VALUES (?, ?, ?, ?, 'pending', ?)
                ]])
                local remainder_payload = assert(encode(remainder_segments))
                stmt:reset():bind(row[2], seconds - 30, row[4], row[5],
                    remainder_payload):step()
                close_statement(stmt)
                seconds = 30
                segments = first_segments
            end
            local segment_payload = assert(encode(segments))
            stmt = db:prepare([[
                UPDATE read_time_outbox
                   SET state=?, claim_token=?, claimed_at=?, elapsed_seconds=?,
                       position_payload=?, capture_segments=?
                 WHERE id=? AND state=?
            ]])
            stmt:reset():bind(live and "live_claimed" or "claimed",
                token, os.time(), seconds, position_payload, segment_payload,
                tonumber(row[1]),
                live and "live_pending" or "pending"):step()
            if changed_rows(db) == 1 then
                item = {
                    id = tonumber(row[1]), book_id = tostring(row[2]),
                    elapsed_seconds = seconds,
                    position = decode(position_payload) or {},
                    created_at = tonumber(row[5]) or 0,
                    capture_segments = segment_payload,
                    claim_token = token, database_path = path,
                    account_key = account_key,
                    _fresh_online = live or nil,
                }
            end
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time claim failed:", err) end
    return ok and item or nil
end

local function claim_database(self, item)
    if type(item) ~= "table" or item.database_path ~= self:databasePath() then
        return nil
    end
    return self:open()
end

function LibraryDB:ackReadTime(item, received_at)
    local db = claim_database(self, item)
    if not db then return false end
    local stmt
    local transaction_open = false
    local affected = 0
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        stmt = db:prepare([[
            DELETE FROM read_time_outbox
             WHERE id=? AND state IN ('claimed','live_claimed')
               AND claim_token=? AND book_id=? AND elapsed_seconds=?
        ]])
        stmt:reset():bind(tonumber(item.id), tostring(item.claim_token), item.book_id, item.elapsed_seconds):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
        if affected == 1 and (tonumber(item.elapsed_seconds) or 0) > 0 then
            local received = received_at or os.time()
            local seconds = math.floor(tonumber(item.elapsed_seconds))
            local segments = stored_capture_segments(
                item.capture_segments, seconds, item.created_at)
            local cst_date = require("weread.lib.read_stats").cst_fmt
            stmt = db:prepare([[
                INSERT INTO read_time_receipt_days
                    (received_day, captured_day, book_id, online_seconds, replay_seconds)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(received_day, captured_day, book_id) DO UPDATE SET
                    online_seconds=online_seconds+excluded.online_seconds,
                    replay_seconds=replay_seconds+excluded.replay_seconds
            ]])
            for _, segment in ipairs(segments) do
                local captured = tonumber(segment.captured_at) or 0
                local segment_seconds = math.floor(tonumber(segment.seconds) or 0)
                stmt:reset():bind(cst_date("%Y-%m-%d", received),
                    captured > 0 and cst_date("%Y-%m-%d", captured) or "",
                    item.book_id, item._fresh_online and segment_seconds or 0,
                    item._fresh_online and 0 or segment_seconds):step()
            end
            close_statement(stmt)
            stmt = db:prepare([[
                INSERT INTO sync_status_meta (name, value) VALUES (?, ?)
                ON CONFLICT(name) DO UPDATE SET value=value+excluded.value
            ]])
            stmt:reset():bind("read_time_receipt_count", 1):step()
            stmt:reset():bind("read_time_receipt_seconds", seconds):step()
            close_statement(stmt)
            stmt = db:prepare([[
                INSERT INTO sync_status_meta (name, value) VALUES ('read_time_receipt_last', ?)
                ON CONFLICT(name) DO UPDATE SET value=excluded.value
            ]])
            stmt:reset():bind(received):step()
            close_statement(stmt)
            stmt = nil
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time ack failed:", err)
    elseif affected == 1 then status_changed(self) end
    return ok and affected == 1
end

function LibraryDB:readingTimeRecordedDays(since_ts, through_ts)
    local db = self:open()
    if not db then return nil end
    local stmt, days = nil, {}
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT reading_day, SUM(ended_at - started_at) FROM read_time_intervals
             WHERE reading_day BETWEEN ? AND ? GROUP BY reading_day
        ]])
        local row = stmt:reset():bind(capture_day(since_ts), capture_day(through_ts)):step()
        while row do
            local day = os.date("!%Y-%m-%d", tonumber(row[1]) * 86400)
            days[day] = tonumber(row[2])
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and days or nil
end

-- No backfill from the v2 lifetime counters: they contain no daily breakdown.
function LibraryDB:readingTimeReceiptDays(since_ts, basis, through_ts)
    local db = self:open()
    if not db then return nil end
    local stmt, days = nil, {}
    local ok = pcall(function()
        local cst_fmt = require("weread.lib.read_stats").cst_fmt
        local day_column = basis == "captured" and "captured_day" or "received_day"
        stmt = db:prepare(([[
            SELECT %s AS day, SUM(online_seconds), SUM(replay_seconds)
              FROM read_time_receipt_days WHERE %s BETWEEN ? AND ?
             GROUP BY day ORDER BY day
        ]]):format(day_column, day_column))
        local row = stmt:reset():bind(cst_fmt("%Y-%m-%d", since_ts),
            through_ts and cst_fmt("%Y-%m-%d", through_ts) or "9999-12-31"):step()
        while row do
            days[#days + 1] = { day = row[1], online_seconds = tonumber(row[2]),
                replay_seconds = tonumber(row[3]) }
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and days or nil
end

function LibraryDB:readTimeReceipts()
    local result = { count = 0, seconds = 0, last_time = nil }
    local db = self:open()
    if not db then return result end
    local stmt
    local ok, err = pcall(function()
        stmt = db:prepare([[
            SELECT name, value FROM sync_status_meta
             WHERE name IN ('read_time_receipt_count',
                 'read_time_receipt_seconds', 'read_time_receipt_last')
        ]])
        local row = stmt:reset():step()
        while row do
            local name, value = tostring(row[1]), tonumber(row[2]) or 0
            if name == "read_time_receipt_count" then result.count = value
            elseif name == "read_time_receipt_seconds" then result.seconds = value
            elseif name == "read_time_receipt_last" then result.last_time = value end
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time receipts failed:", err) end
    return result
end

-- An ambiguous write may already have reached the server. Quarantine it rather
-- than replaying blindly and double-counting reading time.
function LibraryDB:quarantineReadTime(item, err)
    local db = claim_database(self, item)
    if not db then return false end
    local stmt
    local affected = 0
    local ok, write_err = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='unknown', last_error=?, claim_token='', claimed_at=0
             WHERE id=? AND state IN ('claimed','live_claimed') AND claim_token=?
        ]])
        stmt:reset():bind(safe_queue_reason(err), tonumber(item.id),
            tostring(item.claim_token)):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time quarantine failed:", write_err)
    elseif affected == 1 then status_changed(self) end
    return ok and affected == 1
end

-- A decoded WeRead response can explicitly reject one slot. It is safe to
-- move that row out of the replay lane because no response was lost. Keeping
-- it for review makes the missing time visible without blocking newer rows.
function LibraryDB:rejectReadTime(item, err)
    local db = claim_database(self, item)
    if not db then return false end
    local stmt
    local affected = 0
    local ok, write_err = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='rejected', last_error=?, claim_token='', claimed_at=0
             WHERE id=? AND state IN ('claimed','live_claimed') AND claim_token=?
        ]])
        stmt:reset():bind(safe_queue_reason(err or "server_rejected"),
            tonumber(item.id), tostring(item.claim_token)):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time rejection failed:", write_err)
    elseif affected == 1 then status_changed(self) end
    return ok and affected == 1
end

local function review_record(row, database_path)
    return {
        database_path = database_path, id = tonumber(row[1]), book_id = tostring(row[2]),
        elapsed_seconds = tonumber(row[3]) or 0,
        created_at = tonumber(row[4]) or 0,
        state = tostring(row[5]), reason = safe_queue_reason(row[6]),
    }
end

function LibraryDB:readTimeReviewPage(cursor_id, direction)
    direction = direction or "first"
    local condition, order
    if direction == "first" then
        condition, order = "", "ASC"
    elseif direction == "exact" then
        condition, order = "AND id=?", "ASC"
    elseif direction == "next" then
        condition, order = "AND id>?", "ASC"
    elseif direction == "previous" then
        condition, order = "AND id<?", "DESC"
    else
        return nil
    end
    if direction ~= "first" and tonumber(cursor_id) == nil then return nil end
    local db = self:open()
    if not db then return nil end
    local stmt
    local database_path = self:databasePath()
    local record, position, total
    local ok, err = pcall(function()
        stmt = db:prepare(([=[
            WITH selected AS (
                SELECT id, book_id, elapsed_seconds, created_at, state, last_error
                  FROM read_time_outbox
                 WHERE state IN ('unknown','rejected') %s
                 ORDER BY id %s LIMIT 1
            )
            SELECT selected.*,
                   (SELECT COUNT(*) FROM read_time_outbox queue
                     WHERE queue.state IN ('unknown','rejected')
                       AND queue.id<=selected.id),
                   (SELECT COUNT(*) FROM read_time_outbox queue
                     WHERE queue.state IN ('unknown','rejected'))
              FROM selected
        ]=]):format(condition, order))
        local query = stmt:reset()
        if direction ~= "first" then query:bind(math.floor(tonumber(cursor_id))) end
        local row = query:step()
        if row then
            record = review_record(row, database_path)
            position, total = tonumber(row[7]) or 1, tonumber(row[8]) or 1
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db read time review page failed:", err)
        return nil
    end
    return record, position, total
end

function LibraryDB:listReadTimeReview()
    local db = self:open()
    if not db then return {} end
    local stmt
    local rows = {}
    local database_path = self:databasePath()
    local ok, err = pcall(function()
        stmt = db:prepare([[
            SELECT id, book_id, elapsed_seconds, created_at, state, last_error
              FROM read_time_outbox
             WHERE state IN ('unknown','rejected') ORDER BY id
        ]])
        local row = stmt:reset():step()
        while row do
            rows[#rows + 1] = review_record(row, database_path)
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db read time review read failed:", err)
        return {}
    end
    return rows
end

local function update_review_row(self, record, operation)
    if type(record) ~= "table" or (record.state ~= "unknown" and record.state ~= "rejected") then
        return false
    end
    local db = claim_database(self, record)
    if not db then return false end
    local stmt
    local affected = 0
    local ok, err = pcall(function()
        if operation == "retry" then
            stmt = db:prepare([[
                UPDATE read_time_outbox
                   SET state='pending', last_error=NULL, claim_token='', claimed_at=0, retry_after=0
                 WHERE id=? AND state=? AND book_id=?
            ]])
        else
            stmt = db:prepare([[
                DELETE FROM read_time_outbox
                 WHERE id=? AND state=? AND book_id=?
            ]])
        end
        stmt:reset():bind(record.id, record.state, record.book_id):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db read time review update failed:", err)
    elseif affected == 1 then status_changed(self) end
    return ok and affected == 1
end

function LibraryDB:retryReadTimeReview(record)
    return update_review_row(self, record, "retry")
end

function LibraryDB:dismissReadTimeReview(record)
    return update_review_row(self, record, "dismiss")
end

function LibraryDB:releaseReadTimeClaim(item, retry_delay)
    local db = claim_database(self, item)
    if not db then return false end
    local stmt
    local affected = 0
    local ok = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='pending', claim_token='', claimed_at=0, retry_after=?
             WHERE id=? AND state IN ('claimed','live_claimed') AND claim_token=?
        ]])
        local after = retry_delay and (os.time() + retry_delay) or 0
        stmt:reset():bind(after, tonumber(item.id), tostring(item.claim_token)):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if ok and affected == 1 then status_changed(self) end
    return ok and affected == 1
end

-- A failed progress comparison is scoped to one book. Delay only that book's
-- historical time so another book's already-safe work can continue. Exact-ID
-- live claims intentionally ignore this delay.
function LibraryDB:deferPendingReadTimeForBook(book_id, retry_delay)
    book_id = tostring(book_id or "")
    if book_id == "" then return false, 0 end
    local db = self:open()
    if not db then return false, 0 end
    local stmt
    local affected = 0
    local ok, err = pcall(function()
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET retry_after=MAX(retry_after, ?)
             WHERE book_id=? AND state='pending'
        ]])
        local after = os.time() + math.max(1,
            math.floor(tonumber(retry_delay) or 1))
        stmt:reset():bind(after, book_id):step()
        close_statement(stmt)
        stmt = nil
        affected = changed_rows(db)
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db read time defer failed:", err)
        return false, 0
    end
    return true, affected
end

function LibraryDB:offlineStatus(include_review)
    local db = self:open()
    if not db then return { available = false, annotations = {} } end
    local result = {
        available = true, pending_seconds = 0, unknown_seconds = 0,
        rejected_seconds = 0, review_records = {}, review_time_count = 0,
        annotations = {}, last_confirmed_at = nil,
    }
    local time_stmt, annotation_stmt, meta_stmt
    local ok, err = pcall(function()
        time_stmt = db:prepare([[
            SELECT state, COALESCE(SUM(elapsed_seconds), 0), COUNT(*)
              FROM read_time_outbox GROUP BY state
        ]])
        local row = time_stmt:reset():step()
        while row do
            local state, seconds = tostring(row[1]), tonumber(row[2]) or 0
            if state == "pending" or state == "claimed" then
                result.pending_seconds = result.pending_seconds + seconds
            elseif state == "unknown" then
                result.unknown_seconds = result.unknown_seconds + seconds
            elseif state == "rejected" then
                result.rejected_seconds = result.rejected_seconds + seconds
            end
            if state == "unknown" or state == "rejected" then
                result.review_time_count = result.review_time_count + (tonumber(row[3]) or 0)
            end
            row = time_stmt:step()
        end
        annotation_stmt = db:prepare([[
            SELECT sync_state, COUNT(*),
                   SUM(CASE
                       WHEN present=1
                            AND sync_state IN ('local_only','update_pending','delete_pending')
                            AND (upload_payload IS NULL OR upload_payload='')
                       THEN 1 ELSE 0
                   END)
              FROM local_annotation_outbox
             GROUP BY sync_state
        ]])
        row = annotation_stmt:reset():step()
        while row do
            local state = tostring(row[1])
            result.annotations[state] = tonumber(row[2]) or 0
            result.unlocated_annotations = (result.unlocated_annotations or 0) + (tonumber(row[3]) or 0)
            row = annotation_stmt:step()
        end
        meta_stmt = db:prepare([[
            SELECT value FROM sync_status_meta WHERE name='last_confirmed_at'
        ]])
        row = meta_stmt:reset():step()
        result.last_confirmed_at = row and tonumber(row[1]) or nil
    end)
    close_statement(time_stmt)
    close_statement(annotation_stmt)
    close_statement(meta_stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db offline status read failed:", err)
        return { available = false, annotations = {} }
    end
    if include_review ~= false and result.review_time_count > 0 then
        result.review_records = self:listReadTimeReview()
    end
    return result
end

function LibraryDB:saveManualSyncResult(reason, timestamp)
    if type(reason) ~= "string" or not reason:match("^[a-z_]+$") or #reason > 48 then return false end
    local db = self:open()
    if not db then return false end
    local stmt
    local ok = pcall(function()
        stmt = db:prepare("INSERT OR REPLACE INTO last_manual_sync (id,reason,attempted_at) VALUES (1,?,?)")
        stmt:reset():bind(reason, math.floor(tonumber(timestamp) or os.time())):step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok
end

function LibraryDB:lastManualSyncResult()
    local db = self:open()
    if not db then return nil end
    local stmt, result
    local ok = pcall(function()
        stmt = db:prepare("SELECT reason, attempted_at FROM last_manual_sync WHERE id=1")
        local row = stmt:reset():step()
        if row then result = { reason = row[1], at = tonumber(row[2]) } end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and result or nil
end

-- Only the record-details dialog needs per-book counts. Keep the homepage
-- heartbeat independent of how many books and segments are queued.
function LibraryDB:listPendingSyncBooks()
    local db = self:open()
    if not db then return {} end
    local stmt, books = nil, {}
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT book_id, SUM(seconds), SUM(segments), SUM(marks) FROM (
                SELECT book_id, SUM(elapsed_seconds) AS seconds, COUNT(*) AS segments, 0 AS marks
                  FROM read_time_outbox WHERE state IN ('pending','claimed') GROUP BY book_id
                UNION ALL
                SELECT book_id, 0, 0, COUNT(*) FROM local_annotation_outbox
                 WHERE sync_state IN ('local_only','update_pending','delete_pending','replace_delete_pending','inflight')
                 GROUP BY book_id
            ) GROUP BY book_id ORDER BY book_id
        ]])
        local row = stmt:reset():step()
        while row do
            books[#books + 1] = {
                book_id = tostring(row[1]), seconds = tonumber(row[2]) or 0,
                segments = tonumber(row[3]) or 0, annotations = tonumber(row[4]) or 0,
            }
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and books or {}
end

function LibraryDB:setSyncLastConfirmedAt(timestamp)
    local db = self:open()
    if not db then return false end
    local stmt
    local ok, err = pcall(function()
        stmt = db:prepare([[
            INSERT INTO sync_status_meta (name, value)
            VALUES ('last_confirmed_at', ?)
            ON CONFLICT(name) DO UPDATE SET value=excluded.value
        ]])
        stmt:reset():bind(math.floor(tonumber(timestamp) or os.time())):step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db sync timestamp write failed:", err)
    else status_changed(self) end
    return ok
end

-- The reading-time and progress writers share WeRead's book/read service.
-- Persist only an explicit server throttle so a KOReader restart cannot turn
-- one 429 response into an immediate burst from the remaining outbox.
function LibraryDB:setReadWriteRetryAfter(timestamp)
    timestamp = math.max(0, math.floor(tonumber(timestamp) or 0))
    local db = self:open()
    if not db then return false end
    local stmt
    local ok, err = pcall(function()
        stmt = db:prepare([[
            INSERT INTO sync_status_meta (name, value)
            VALUES ('read_write_retry_after', ?)
            ON CONFLICT(name) DO UPDATE SET value=MAX(value, excluded.value)
        ]])
        stmt:reset():bind(timestamp):step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db read-write retry timestamp failed:", err)
    end
    return ok
end

function LibraryDB:readWriteRetryAfter()
    local db = self:open()
    if not db then return 0 end
    local stmt, timestamp
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT value FROM sync_status_meta
             WHERE name='read_write_retry_after'
        ]])
        local row = stmt:reset():step()
        timestamp = row and tonumber(row[1]) or 0
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and timestamp or 0
end

function LibraryDB:recoverStaleReadTimeClaims(cutoff)
    local db = self:open()
    if not db then return false end
    local stmt
    local affected = 0
    local ok = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='pending', claim_token='', claimed_at=0
             WHERE state='live_pending'
               AND (claim_token<>? OR created_at<=?)
        ]])
        stmt:reset():bind(PROCESS_ID, tonumber(cutoff) or 0):step()
        affected = affected + changed_rows(db)
        close_statement(stmt)
        stmt = nil
        stmt = db:prepare([[
            UPDATE read_time_outbox
               SET state='unknown', last_error='interrupted_claim',
                   claim_token='', claimed_at=0
             WHERE state IN ('claimed','live_claimed')
               AND (substr(claim_token,1,?)<>? OR claimed_at<=?)
        ]])
        stmt:reset():bind(#PROCESS_ID, PROCESS_ID, tonumber(cutoff) or 0):step()
        affected = affected + changed_rows(db)
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
    end)
    close_statement(stmt)
    if not ok then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if ok and affected > 0 then status_changed(self) end
    return ok
end

function LibraryDB:readTimeStatus()
    local db = self:open()
    if not db then return { pending = 0, unknown = 0, rejected = 0 } end
    local stmt
    local status = { pending = 0, unknown = 0, rejected = 0 }
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT state, COALESCE(SUM(elapsed_seconds), 0)
              FROM read_time_outbox GROUP BY state
        ]])
        local row = stmt:reset():step()
        while row do
            local state = tostring(row[1])
            local seconds = tonumber(row[2]) or 0
            if state == "pending" or state == "claimed" then
                status.pending = status.pending + seconds
            elseif state == "unknown" then
                status.unknown = status.unknown + seconds
            elseif state == "rejected" then
                status.rejected = status.rejected + seconds
            end
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and status or { pending = 0, unknown = 0, rejected = 0 }
end

-- Return the first book that has replayable offline work.  This intentionally
-- excludes unknown writes: they may already have reached WeRead and must not
-- be used to trigger a blind retry.  The query only reads indexed queue
-- columns and does not decode payloads, so the coordinator can call it before
-- deciding whether a network probe is worthwhile.
local ANNOTATION_OUTBOX_RUNNABLE_WHERE = [[
    (
        (
            sync_state IN ('local_only', 'update_pending')
            OR (sync_state='delete_pending' AND present=1)
        )
        AND upload_payload IS NOT NULL AND upload_payload<>''
        AND (
            remote_id='' OR (
                remote_kind<>''
                AND (
                    remote_kind<>'thought'
                    OR (remote_payload IS NOT NULL AND remote_payload<>'')
                )
            )
        )
    )
    OR (
        (
            (sync_state='delete_pending' AND present=0)
            OR sync_state='replace_delete_pending'
        )
        AND remote_id<>''
        AND remote_kind<>''
        AND (
            remote_kind<>'thought'
            OR (remote_payload IS NOT NULL AND remote_payload<>'')
        )
    )
]]

function LibraryDB:pendingOfflineBook(include_time, include_annotations)
    include_time = include_time ~= false
    include_annotations = include_annotations ~= false
    if not include_time and not include_annotations then return nil end

    local queries = {}
    if include_time then
        queries[#queries + 1] = [[
            SELECT book_id, 0 AS work_order, id AS item_order
              FROM read_time_outbox
             WHERE state='pending' AND retry_after<=strftime('%s','now')
        ]]
    end
    if include_annotations then
        queries[#queries + 1] = [[
            SELECT book_id, 1 AS work_order, updated_at AS item_order
              FROM local_annotation_outbox
             WHERE (]] .. ANNOTATION_OUTBOX_RUNNABLE_WHERE .. [[)
               AND (last_attempt_at=0 OR last_attempt_at<=strftime('%s','now')-60)
        ]]
    end

    local db = self:open()
    if not db then return nil end
    local stmt
    local book_id
    local ok, err = pcall(function()
        stmt = db:prepare("SELECT book_id FROM ("
            .. table.concat(queries, " UNION ALL ")
            .. ") ORDER BY work_order, item_order LIMIT 1")
        local row = stmt:reset():step()
        if row then book_id = tostring(row[1]) end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db pending work query failed:", err) end
    return ok and book_id or nil
end

function LibraryDB:hasPendingOfflineWork(include_time, include_annotations)
    return self:pendingOfflineBook(include_time, include_annotations) ~= nil
end

local function annotation_local_id(book_id, document_path, item)
    local explicit = annotation_explicit_id(item)
    if explicit then
        return "ko:" .. explicit
    end
    local base = table.concat({
        tostring(book_id or ""),
        tostring(document_path or ""),
        tostring(item.page or item.pageno or ""),
        tostring(item.pos0 or item.start or ""),
        tostring(item.pos1 or item["end"] or ""),
        tostring(item.xpointer or ""),
        tostring(item.datetime or item.date or ""),
    }, "\31")
    return "ko:" .. Crypto.sha256_hex(base):sub(1, 32)
end

local function compact_annotations(book_id, document_path, annotations)
    local output = {}
    for _, item in ipairs(type(annotations) == "table" and annotations or {}) do
        if type(item) == "table" then
            local row = {}
            for _, key in ipairs({
                "id", "uuid", "page", "pageno", "pos0", "pos1", "xpointer",
                "text", "text_orig", "note", "datetime", "datetime_updated",
                "drawer", "color",
            }) do
                local value = annotation_scalar(item[key])
                if value ~= nil then row[key] = value end
            end
            row.local_id = annotation_local_id(book_id, document_path, item)
            row.kind = annotation_kind(item)
            if type(item._weread_upload) == "table" then
                row.upload = annotation_copy(item._weread_upload)
            end
            if item._weread_upload_error ~= nil then
                row.upload_error = tostring(item._weread_upload_error)
            end
            output[#output + 1] = row
        end
    end
    return output
end

LibraryDB.annotationLocalId = annotation_local_id
LibraryDB.compactLocalAnnotations = compact_annotations
LibraryDB.isLocalPageBookmark = local_page_bookmark

-- Save the complete native KOReader annotation snapshot. An empty snapshot is
-- meaningful because it records deletion of the last local mark. Upload stays
-- pending until a private WeRead write contract can be verified.
function LibraryDB:putLocalAnnotationSnapshot(book_id, document_path, annotations, options)
    options = type(options) == "table" and options or {}
    book_id = tostring(book_id or "")
    document_path = tostring(document_path or "")
    if book_id == "" or document_path == "" then return false end
    local compact = compact_annotations(book_id, document_path, annotations)
    local payload, encode_err = encode(compact)
    if not payload then
        logger.warn("library_db annotation snapshot encode failed:", encode_err)
        return false
    end
    local db = self:open()
    if not db then return false end
    local stmt
    local transaction_open = false
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        stmt = db:prepare([[
            INSERT INTO local_annotation_snapshots
                (book_id, document_path, payload, updated_at, sync_state)
            VALUES (?, ?, ?, ?, 'local_pending')
            ON CONFLICT(book_id, document_path) DO UPDATE SET
                payload=excluded.payload,
                updated_at=excluded.updated_at,
                sync_state='local_pending'
        ]])
        stmt:reset():bind(book_id, document_path, payload, os.time()):step()
        close_statement(stmt)
        stmt = nil

        local existing = {}
        stmt = db:prepare([[
            SELECT local_id, kind, payload, upload_payload, present,
                   sync_state, remote_id, remote_kind, created_at,
                   replacement_id, last_attempt_at, last_error, updated_at,
                   replacement_kind, replacement_hash, reject_count,
                   remote_payload, replacement_payload, reject_hash,
                   remote_content_hash
              FROM local_annotation_outbox
             WHERE book_id=? AND document_path=?
        ]])
        local row = stmt:reset():bind(book_id, document_path):step()
        while row do
            existing[tostring(row[1])] = {
                kind = tostring(row[2]),
                payload = tostring(row[3]),
                upload_payload = row[4] and tostring(row[4]) or nil,
                present = tonumber(row[5]) == 1,
                sync_state = tostring(row[6]),
                remote_id = tostring(row[7] or ""),
                remote_kind = tostring(row[8] or ""),
                created_at = tonumber(row[9]) or os.time(),
                replacement_id = tostring(row[10] or ""),
                last_attempt_at = tonumber(row[11]) or 0,
                last_error = tostring(row[12] or ""),
                updated_at = tonumber(row[13]) or 0,
                replacement_kind = tostring(row[14] or ""),
                replacement_hash = tostring(row[15] or ""),
                reject_count = tonumber(row[16]) or 0,
                remote_payload = tostring(row[17] or ""),
                replacement_payload = tostring(row[18] or ""),
                reject_hash = tostring(row[19] or ""),
                remote_content_hash = tostring(row[20] or ""),
            }
            row = stmt:step()
        end
        close_statement(stmt)
        stmt = nil

        -- Native KOReader highlights lack a fixed UUID; adjusting a selection
        -- changes pos0/pos1 and therefore its synthetic local_id. Carry the
        -- existing outbox row (remote_id, remote_payload, inflight claim, etc.)
        -- over to the new local_id before upserting so a resize is treated as
        -- an in-place replacement rather than delete-old + create-new.
        local compact_by_id = {}
        for _, annotation in ipairs(compact) do
            compact_by_id[annotation.local_id] = annotation
        end
        local matched_renames = {}
        local claimed_old = {}
        if type(options.renames) == "table" then
            for new_id, old_id in pairs(options.renames) do
                new_id = tostring(new_id or "")
                old_id = tostring(old_id or "")
                if new_id ~= "" and old_id ~= "" and new_id ~= old_id
                    and compact_by_id[new_id] and existing[old_id]
                    and not existing[new_id] and not compact_by_id[old_id]
                    and not claimed_old[old_id] then
                    matched_renames[new_id] = old_id
                    claimed_old[old_id] = true
                end
            end
        end
        local missing_by_dt = {}
        for old_id, previous in pairs(existing) do
            if not compact_by_id[old_id] and not claimed_old[old_id]
                and previous.present then
                local parsed = decode(previous.payload)
                local dt = type(parsed) == "table" and not annotation_explicit_id(parsed)
                    and tostring(parsed.datetime or "") or ""
                if dt ~= "" then
                    missing_by_dt[dt] = missing_by_dt[dt] or {}
                    missing_by_dt[dt][#missing_by_dt[dt] + 1] = old_id
                end
            end
        end
        local added_by_dt = {}
        for _, annotation in ipairs(compact) do
            local new_id = annotation.local_id
            if not existing[new_id] and not matched_renames[new_id]
                and not annotation_explicit_id(annotation) then
                local dt = tostring(annotation.datetime or "")
                if dt ~= "" then
                    added_by_dt[dt] = added_by_dt[dt] or {}
                    added_by_dt[dt][#added_by_dt[dt] + 1] = new_id
                end
            end
        end
        for dt, added_ids in pairs(added_by_dt) do
            local missing_ids = missing_by_dt[dt]
            if #added_ids == 1 and missing_ids and #missing_ids == 1 then
                local new_id, old_id = added_ids[1], missing_ids[1]
                if not existing[new_id] and existing[old_id]
                    and not claimed_old[old_id] then
                    matched_renames[new_id] = old_id
                    claimed_old[old_id] = true
                end
            end
        end
        if next(matched_renames) ~= nil then
            local rename_stmt = db:prepare([[
                UPDATE local_annotation_outbox SET local_id=? WHERE local_id=?
            ]])
            for new_id, old_id in pairs(matched_renames) do
                rename_stmt:reset():bind(new_id, old_id):step()
                existing[new_id] = existing[old_id]
                existing[old_id] = nil
            end
            close_statement(rename_stmt)
        end

        local seen = {}
        local upsert = db:prepare([[
            INSERT INTO local_annotation_outbox
                (local_id, book_id, document_path, kind, payload,
                 upload_payload, present, sync_state, remote_id, remote_kind,
                 created_at, updated_at, last_error,
                 last_attempt_at, reject_count, reject_hash)
            VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, '')
            ON CONFLICT(local_id) DO UPDATE SET
                book_id=excluded.book_id,
                document_path=excluded.document_path,
                kind=excluded.kind,
                payload=excluded.payload,
                upload_payload=excluded.upload_payload,
                present=1,
                sync_state=excluded.sync_state,
                remote_id=excluded.remote_id,
                remote_kind=excluded.remote_kind,
                updated_at=excluded.updated_at,
                last_attempt_at=CASE
                    WHEN excluded.last_attempt_at = -1 THEN 0
                    ELSE local_annotation_outbox.last_attempt_at
                END,
                reject_count=CASE
                    WHEN excluded.reject_count = -1 THEN 0
                    ELSE local_annotation_outbox.reject_count
                END,
                reject_hash=CASE
                    WHEN excluded.reject_count = -1 THEN ''
                    ELSE local_annotation_outbox.reject_hash
                END,
                last_error=excluded.last_error
        ]])
        local now = os.time()
        for _, annotation in ipairs(compact) do
            local local_id = annotation.local_id
            local previous = existing[local_id]
            local item_payload, item_err = encode(annotation)
            if not item_payload then error(item_err) end
            local upload_payload = annotation.upload and encode(annotation.upload) or ""
            local changed = type(options.changed) == "table"
                and options.changed[local_id] == true
            local state = previous and previous.sync_state
                or (changed and "local_only" or "local_existing")
            local remote_id = previous and previous.remote_id or ""
            local remote_kind = previous and previous.remote_kind or ""
            local last_error = annotation.upload_error

            local page_bookmark = local_page_bookmark(annotation)
            local previous_upload = previous and previous.upload_payload or ""
            local previous_annotation = previous and decode(previous.payload)
            local can_stay_local = not previous
                or (local_page_bookmark(previous_annotation)
                    and remote_id == "" and previous_upload == ""
                    and previous.remote_kind == ""
                    and previous.replacement_id == ""
                    and previous.last_attempt_at == 0
                    and previous.last_error ~= "invalid_local_payload"
                    and (state == "local_only" or state == "local_existing"
                        or state == "local_bookmark"))
            if page_bookmark and can_stay_local then
                state = "local_bookmark"
                last_error = nil
            elseif page_bookmark and previous
                and (not previous_annotation
                    or previous.last_error == "invalid_local_payload") then
                last_error = "invalid_local_payload"
            elseif previous and state == "local_bookmark" then
                state = changed and "local_only" or "local_existing"
            end

            local semantic_changed = previous ~= nil
                and canonical(annotation_semantic(previous_annotation))
                    ~= canonical(annotation_semantic(annotation))
            -- Keep inflight claims, replace-delete queues, manual dispositions
            -- (ignored / confirmed_unlinked), and every ambiguous quarantine
            -- state intact so an ordinary snapshot refresh can never re-queue
            -- an unconfirmed write or duplicate a created replacement.
            local preserve_state = state == "inflight"
                or state == "replace_delete_pending"
                or state == "replace_delete_unknown"
                or state == "unknown"
                or state == "delete_unknown"
                or (state == "rejected" and not semantic_changed)
                or (state == "ignored" and not semantic_changed)
                or (state == "confirmed_unlinked" and not semantic_changed)
            local forced_error = nil
            local restore_remote_upload = nil
            if previous and state ~= "local_bookmark" and not preserve_state then
                if state == "confirmed_unlinked" and semantic_changed then
                    state = "unknown"
                    forced_error = "unlinked_remote_modified"
                elseif state == "ignored" and semantic_changed then
                    if previous.last_error == "ignored_unverified" then
                        state = previous.replacement_id ~= ""
                            and "replace_delete_unknown" or "unknown"
                        forced_error = "unlinked_remote_modified"
                    elseif previous.replacement_id ~= "" then
                        if remote_id ~= "" and remote_kind ~= ""
                            and (remote_kind ~= "thought"
                                or previous.remote_payload ~= "") then
                            state = "replace_delete_pending"
                        else
                            state = "replace_delete_unknown"
                            forced_error = remote_id == "" and "remote_id_unknown"
                                or "missing_remote_payload"
                        end
                    elseif remote_id ~= "" and remote_kind == "thought"
                        and previous.remote_payload == "" then
                        state = "unknown"
                        forced_error = "missing_remote_payload"
                    elseif remote_id ~= "" and remote_kind ~= ""
                        and remote_kind ~= annotation.kind then
                        state = "delete_pending"
                    else
                        state = remote_id ~= "" and "update_pending" or "local_only"
                    end
                elseif state == "rejected" and semantic_changed then
                    if previous.replacement_id ~= "" then
                        state = remote_id ~= "" and "replace_delete_pending"
                            or "replace_delete_unknown"
                    else
                        state = remote_id ~= "" and "update_pending" or "local_only"
                    end
                elseif remote_id ~= "" and remote_kind ~= ""
                    and remote_kind ~= annotation.kind then
                    state = "delete_pending"
                elseif semantic_changed then
                    if state == "local_existing" and changed then
                        state = "local_only"
                    elseif state == "synced" then
                        state = "update_pending"
                    elseif state == "delete_pending" then
                        state = remote_id ~= "" and "update_pending" or "local_only"
                    end
                elseif state == "delete_pending" then
                    if remote_id ~= "" then
                        local current_hash = annotation_content_hash(
                            annotation.kind, annotation)
                        if previous.remote_content_hash ~= ""
                            and previous.remote_content_hash == current_hash
                            and (remote_kind == "" or remote_kind == annotation.kind) then
                            state = "synced"
                            forced_error = ""
                        else
                            state = "update_pending"
                        end
                    else
                        state = "local_only"
                    end
                elseif state == "synced" and remote_id ~= ""
                    and previous.remote_content_hash ~= "" then
                    local current_hash = annotation_content_hash(
                        annotation.kind, annotation)
                    if current_hash ~= previous.remote_content_hash then
                        state = "update_pending"
                    end
                end
                -- If offline edits or selection resizes end up matching the
                -- confirmed remote version again (and no replacement cleanup
                -- is pending), cancel the redundant replace and return to synced.
                if (state == "update_pending" or state == "delete_pending")
                    and remote_id ~= "" and previous.replacement_id == ""
                    and previous.remote_content_hash ~= ""
                    and (remote_kind == "" or remote_kind == annotation.kind) then
                    local current_hash = annotation_content_hash(
                        annotation.kind, annotation)
                    if current_hash == previous.remote_content_hash then
                        state = "synced"
                        forced_error = ""
                        if upload_payload == "" and previous.remote_payload ~= "" then
                            restore_remote_upload = previous.remote_payload
                        end
                    end
                end
            end
            -- Distinguish "not re-resolved during a partial capture" from an
            -- explicit localization failure. Because remote_payload and
            -- replacement_payload are stored separately, upload_payload belongs
            -- strictly to the current local selection and must be invalidated
            -- even while an older request is inflight or replace_delete_pending.
            local clear_upload = annotation.upload_error ~= nil
                and state ~= "local_bookmark"
                and (semantic_changed
                    or state == "local_only"
                    or state == "update_pending"
                    or state == "inflight"
                    or state == "replace_delete_pending"
                    or (state == "delete_pending" and remote_id ~= ""
                        and remote_kind ~= annotation.kind))
            local stored_upload = upload_payload
            if stored_upload == "" and restore_remote_upload then
                stored_upload = restore_remote_upload
            elseif stored_upload == "" and not clear_upload then
                stored_upload = previous_upload
            end
            -- Never let a successful re-localization wipe the network/migration
            -- failure reason or manual disposition on a review/ignored row.
            local keep_review_error = previous ~= nil
                and (state == "unknown" or state == "delete_unknown"
                    or state == "replace_delete_unknown" or state == "rejected"
                    or state == "ignored" or state == "confirmed_unlinked")
                and previous.last_error ~= ""
            if forced_error ~= nil then
                last_error = forced_error
            elseif keep_review_error then
                last_error = previous.last_error
            elseif upload_payload ~= "" then
                last_error = ""
            elseif last_error == nil and previous and state ~= "local_bookmark"
                and previous.last_error ~= "" then
                last_error = previous.last_error
            end
            if stored_upload == ""
                and (state == "local_only" or state == "update_pending") then
                last_error = last_error or "position_pending"
            end
            local row_updated_at = now
            if previous and (previous.sync_state == "inflight" or preserve_state) then
                if semantic_changed or previous.kind ~= annotation.kind then
                    row_updated_at = math.max(now, previous.updated_at + 1)
                else
                    row_updated_at = previous.updated_at
                end
            elseif previous and not semantic_changed
                and state == previous.sync_state
                and stored_upload == previous_upload and previous.present then
                row_updated_at = previous.updated_at
            end
            local state_changed = previous ~= nil and state ~= previous.sync_state
            local reset_attempt = (state_changed or (semantic_changed and not page_bookmark))
                and state ~= "inflight"
            local reset_reject = state_changed or (semantic_changed and not page_bookmark)
            upsert:reset():bind(
                local_id, book_id, document_path, annotation.kind,
                item_payload, stored_upload, state, remote_id, remote_kind,
                previous and previous.created_at or now, row_updated_at,
                tostring(last_error or ""),
                reset_attempt and -1 or 0,
                reset_reject and -1 or 0
            ):step()
            seen[local_id] = true
        end
        close_statement(upsert)

        local mark_inflight_absent = db:prepare([[
            UPDATE local_annotation_outbox
               SET present=0, updated_at=?
             WHERE local_id=?
        ]])
        local keep_absent_state = db:prepare([[
            UPDATE local_annotation_outbox
               SET present=0
             WHERE local_id=? AND present<>0
        ]])
        local update_missing = db:prepare([[
            UPDATE local_annotation_outbox
               SET present=0, sync_state=?, updated_at=?,
                   last_attempt_at=0, reject_count=0, reject_hash=''
             WHERE local_id=?
        ]])
        local update_missing_with_error = db:prepare([[
            UPDATE local_annotation_outbox
               SET present=0, sync_state=?, updated_at=?,
                   last_attempt_at=0, reject_count=0, reject_hash='',
                   last_error=?
             WHERE local_id=?
        ]])
        local delete_local = db:prepare([[
            DELETE FROM local_annotation_outbox WHERE local_id=?
        ]])
        for local_id, previous in pairs(existing) do
            if not seen[local_id] then
                local prev_state = previous.sync_state
                if prev_state == "inflight" then
                    mark_inflight_absent:reset():bind(
                        math.max(now, previous.updated_at + 1), local_id):step()
                elseif prev_state == "delete_unknown"
                    or prev_state == "replace_delete_unknown"
                    or prev_state == "replace_delete_pending"
                    or (prev_state == "rejected" and not previous.present)
                    or (prev_state == "delete_pending" and not previous.present) then
                    keep_absent_state:reset():bind(local_id):step()
                elseif prev_state == "confirmed_unlinked" then
                    local delete_err = previous.last_error ~= ""
                        and previous.last_error or "remote_id_unknown"
                    update_missing_with_error:reset():bind(
                        "delete_unknown", now, delete_err, local_id):step()
                elseif prev_state == "ignored"
                    and previous.last_error == "ignored_unverified" then
                    local next_state = previous.replacement_id ~= ""
                        and "replace_delete_unknown" or "delete_unknown"
                    local delete_err = previous.remote_id == ""
                        and "remote_id_unknown" or "unknown"
                    update_missing_with_error:reset():bind(
                        next_state, now, delete_err, local_id):step()
                elseif previous.replacement_id ~= "" then
                    local next_state = previous.remote_id ~= ""
                        and "replace_delete_pending" or "replace_delete_unknown"
                    update_missing:reset():bind(next_state, now, local_id):step()
                elseif prev_state == "unknown" then
                    update_missing:reset():bind("delete_unknown", now, local_id):step()
                elseif previous.remote_id == "" then
                    delete_local:reset():bind(local_id):step()
                elseif previous.remote_kind == "thought"
                    and previous.remote_payload == "" then
                    update_missing_with_error:reset():bind(
                        "delete_unknown", now, "missing_remote_payload", local_id):step()
                else
                    update_missing:reset():bind("delete_pending", now, local_id):step()
                end
            end
        end
        close_statement(mark_inflight_absent)
        close_statement(keep_absent_state)
        close_statement(update_missing)
        close_statement(update_missing_with_error)
        close_statement(delete_local)
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db annotation snapshot write failed:", err)
    else status_changed(self) end
    return ok
end

function LibraryDB:getLocalAnnotationSnapshot(book_id, document_path)
    local db = self:open()
    if not db then return nil end
    local stmt
    local snapshot
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT payload, updated_at, sync_state
              FROM local_annotation_snapshots
             WHERE book_id=? AND document_path=?
        ]])
        local row = stmt:reset():bind(tostring(book_id or ""),
            tostring(document_path or "")):step()
        if row then
            snapshot = {
                annotations = decode(row[1]) or {},
                updated_at = tonumber(row[2]) or 0,
                sync_state = tostring(row[3] or ""),
            }
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and snapshot or nil
end

local function annotation_outbox_row(row)
    if not row then return nil end
    local kind = tostring(row[4])
    local annotation = decode(row[5]) or {}
    local upload_raw = row[6] and tostring(row[6]) or ""
    local remote_payload_raw = row[20] and tostring(row[20]) or ""
    local replacement_payload_raw = row[21] and tostring(row[21]) or ""
    return {
        local_id = tostring(row[1]),
        book_id = tostring(row[2]),
        document_path = tostring(row[3]),
        kind = kind,
        annotation = annotation,
        content_hash = annotation_content_hash(kind, annotation),
        upload = decode(upload_raw),
        upload_raw = upload_raw,
        present = tonumber(row[7]) == 1,
        sync_state = tostring(row[8]),
        remote_id = tostring(row[9] or ""),
        remote_kind = tostring(row[10] or ""),
        replacement_id = tostring(row[11] or ""),
        updated_at = tonumber(row[12]) or 0,
        last_attempt_at = tonumber(row[13]) or 0,
        last_error = tostring(row[14] or ""),
        claim_token = tostring(row[15] or ""),
        claimed_at = tonumber(row[16]) or 0,
        replacement_kind = tostring(row[17] or ""),
        replacement_hash = tostring(row[18] or ""),
        reject_count = tonumber(row[19]) or 0,
        remote_payload = decode(remote_payload_raw),
        remote_payload_raw = remote_payload_raw,
        replacement_payload = decode(replacement_payload_raw),
        replacement_payload_raw = replacement_payload_raw,
        reject_hash = tostring(row[22] or ""),
        remote_content_hash = tostring(row[23] or ""),
    }
end

local ANNOTATION_OUTBOX_COLUMNS = [[
    local_id, book_id, document_path, kind, payload, upload_payload,
    present, sync_state, remote_id, remote_kind, replacement_id,
    updated_at, last_attempt_at, last_error, claim_token, claimed_at,
    replacement_kind, replacement_hash, reject_count,
    remote_payload, replacement_payload, reject_hash, remote_content_hash
]]

function LibraryDB:nextLocalAnnotationWork()
    local db = self:open()
    if not db then return nil end
    local stmt
    local item
    local ok, err = pcall(function()
        stmt = db:prepare("SELECT " .. ANNOTATION_OUTBOX_COLUMNS .. [[
            FROM local_annotation_outbox
            WHERE (]] .. ANNOTATION_OUTBOX_RUNNABLE_WHERE .. [[)
              AND (last_attempt_at=0 OR last_attempt_at<=?)
            ORDER BY updated_at, local_id LIMIT 1
        ]])
        item = annotation_outbox_row(
            stmt:reset():bind(os.time() - 60):step())
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db annotation outbox read failed:", err) end
    return ok and item or nil
end

function LibraryDB:claimLocalAnnotationWork(owner, book_id)
    local path = self:databasePath()
    local db = self:open()
    if not db then return nil end
    local token = table.concat({ tostring(owner or "annotations"), tostring(os.time()),
        tostring(math.random(100000, 999999)) }, ":")
    local stmt
    local item
    local noop_cleared = false
    local transaction_open = false
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        local now = os.time()
        while true do
            stmt = db:prepare("SELECT " .. ANNOTATION_OUTBOX_COLUMNS .. [[
                FROM local_annotation_outbox
                WHERE (]] .. ANNOTATION_OUTBOX_RUNNABLE_WHERE .. [[)
                  AND (last_attempt_at=0 OR last_attempt_at<=?)
                  AND (?='' OR book_id=?)
                ORDER BY updated_at, local_id LIMIT 1
            ]])
            item = annotation_outbox_row(
                stmt:reset():bind(now - 60, book_id or "", book_id or ""):step())
            close_statement(stmt)
            stmt = nil
            if not item then break end
            -- Cancel redundant update/replace tasks if the local annotation
            -- already matches the confirmed remote version and no old-version
            -- cleanup is pending.
            if item.present
                and (item.sync_state == "update_pending"
                    or item.sync_state == "delete_pending")
                and item.remote_id ~= ""
                and item.replacement_id == ""
                and item.remote_content_hash ~= ""
                and item.remote_content_hash == item.content_hash
                and (item.remote_kind == "" or item.remote_kind == item.kind) then
                local noop_stmt = db:prepare([[
                    UPDATE local_annotation_outbox
                       SET sync_state='synced', last_error='',
                           reject_count=0, reject_hash='',
                           claim_token='', claimed_at=0
                     WHERE local_id=? AND sync_state=?
                ]])
                noop_stmt:reset():bind(item.local_id, item.sync_state):step()
                close_statement(noop_stmt)
                noop_cleared = true
                item = nil
            else
                break
            end
        end
        if item then
            item.original_state = item.sync_state
            item.claim_token = token
            item.database_path = path
            stmt = db:prepare([[
                UPDATE local_annotation_outbox
                   SET sync_state='inflight', claim_token=?, claimed_at=?,
                       last_attempt_at=?
                 WHERE local_id=? AND sync_state=?
            ]])
            stmt:reset():bind(token, now, now, item.local_id,
                item.original_state):step()
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db annotation claim failed:", err)
    elseif noop_cleared then status_changed(self) end
    return ok and item or nil
end

function LibraryDB:recoverLocalAnnotationInflight(cutoff)
    local db = self:open()
    if not db then return false end
    local affected = 0
    local ok, err = pcall(function()
        local stmt = db:prepare([[
            UPDATE local_annotation_outbox
               SET sync_state=CASE
                       WHEN replacement_id<>'' THEN 'replace_delete_unknown'
                       WHEN present=0 THEN 'delete_unknown'
                       ELSE 'unknown'
                   END,
                   last_error='interrupted_inflight',
                   claim_token='', claimed_at=0
             WHERE sync_state='inflight' AND claimed_at<=?
        ]])
        stmt:reset():bind(tonumber(cutoff) or 0):step()
        stmt:close()
        affected = changed_rows(db)
    end)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db annotation inflight recovery failed:", err)
    elseif affected > 0 then status_changed(self) end
    return ok
end

function LibraryDB:updateLocalAnnotationWork(local_id, patch)
    patch = type(patch) == "table" and patch or {}
    local claim = type(local_id) == "table" and local_id or nil
    local id = claim and claim.local_id or local_id
    local db = claim and claim_database(self, claim) or self:open()
    if not db then return false end
    local current_stmt
    local write_stmt
    local transaction_open = false
    local updated = false
    local final_state = nil
    local superseded = false
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        -- A native highlight resized while inflight keeps its claim_token even
        -- when its synthetic local_id is renamed in place. Look up inflight
        -- claims by claim_token first so completion always updates the right row.
        if claim and tostring(claim.claim_token or "") ~= "" then
            current_stmt = db:prepare("SELECT " .. ANNOTATION_OUTBOX_COLUMNS
                .. " FROM local_annotation_outbox WHERE claim_token=? AND sync_state='inflight'")
            current_stmt:reset():bind(tostring(claim.claim_token))
        else
            current_stmt = db:prepare("SELECT " .. ANNOTATION_OUTBOX_COLUMNS
                .. " FROM local_annotation_outbox WHERE local_id=?")
            current_stmt:reset():bind(tostring(id or ""))
        end
        local current = annotation_outbox_row(current_stmt:step())
        close_statement(current_stmt)
        current_stmt = nil
        if not current then
            db:exec("COMMIT")
            transaction_open = false
            return
        end
        if claim and (current.sync_state ~= "inflight"
            or current.claim_token ~= claim.claim_token) then
            db:exec("COMMIT")
            transaction_open = false
            return
        end
        local state = patch.sync_state or current.sync_state
        local remote_id = patch.remote_id
        if remote_id == nil then remote_id = current.remote_id end
        local remote_kind = patch.remote_kind
        if remote_kind == nil then remote_kind = current.remote_kind end
        local remote_payload = patch.remote_payload
        if remote_payload == nil then remote_payload = current.remote_payload_raw end
        local remote_content_hash = patch.remote_content_hash
        if remote_content_hash == nil then
            remote_content_hash = current.remote_content_hash
        end
        local replacement_id = patch.replacement_id
        if replacement_id == nil then replacement_id = current.replacement_id end
        local replacement_kind = patch.replacement_kind
        if replacement_kind == nil then replacement_kind = current.replacement_kind end
        local replacement_hash = patch.replacement_hash
        if replacement_hash == nil then replacement_hash = current.replacement_hash end
        local replacement_payload = patch.replacement_payload
        if replacement_payload == nil then
            replacement_payload = current.replacement_payload_raw
        end
        local reject_count = patch.reject_count
        if reject_count == nil then reject_count = current.reject_count end
        local reject_hash = patch.reject_hash
        if reject_hash == nil then reject_hash = current.reject_hash end
        local last_error = patch.last_error
        if last_error == nil then last_error = "" end
        local present = patch.present
        if present == nil then present = current.present end
        local should_delete = patch.delete == true
        local attempt_at = tonumber(patch.last_attempt_at) or os.time()
        -- Never drop a row that still tracks a second live cloud object.
        if should_delete and replacement_id ~= "" then
            should_delete = false
            remote_id = replacement_id
            remote_kind = replacement_kind
            remote_payload = replacement_payload ~= "" and replacement_payload or remote_payload
            remote_content_hash = replacement_hash
            replacement_id = ""
            replacement_kind = ""
            replacement_hash = ""
            replacement_payload = ""
            reject_count = 0
            reject_hash = ""
            attempt_at = 0
            if remote_kind == "" then
                state = present and "unknown" or "delete_unknown"
                last_error = "legacy_replacement_unverified"
            else
                state = present and "update_pending" or "delete_pending"
            end
        end
        if claim then
            local submitted_hash = patch.submitted_hash or claim.content_hash
            local content_changed = (submitted_hash ~= nil and submitted_hash ~= ""
                and current.content_hash ~= submitted_hash)
                or current.updated_at > (claim.updated_at or 0)
            if should_delete and present then
                -- Re-appeared locally while its remote deletion was inflight.
                should_delete = false
                state = "local_only"
                remote_id = ""
                remote_kind = ""
                remote_payload = ""
                remote_content_hash = ""
                replacement_id = ""
                replacement_kind = ""
                replacement_hash = ""
                replacement_payload = ""
                reject_count = 0
                reject_hash = ""
                attempt_at = 0
            elseif not should_delete and not present then
                -- Deleted locally while the worker request was inflight.
                if state == "synced" then
                    if remote_id ~= "" then
                        state = "delete_pending"
                        reject_count = 0
                        reject_hash = ""
                        attempt_at = 0
                    else
                        should_delete = true
                    end
                elseif state == "unknown" then
                    state = "delete_unknown"
                elseif state == "local_only" and remote_id == "" and replacement_id == "" then
                    should_delete = true
                elseif state == "update_pending" and remote_id ~= "" then
                    state = replacement_id ~= "" and "replace_delete_pending"
                        or "delete_pending"
                    reject_count = 0
                    reject_hash = ""
                    attempt_at = 0
                elseif state == "rejected" and claim.present then
                    -- The user deleted this annotation while its write/replace
                    -- was inflight and then rejected. Clean up remote objects
                    -- (or drop an uncreated local item) instead of freezing.
                    if replacement_id ~= "" then
                        state = remote_id ~= "" and "replace_delete_pending"
                            or "replace_delete_unknown"
                        reject_count = 0
                        reject_hash = ""
                        attempt_at = 0
                        superseded = true
                    elseif remote_id == "" then
                        should_delete = true
                        superseded = true
                    else
                        state = "delete_pending"
                        reject_count = 0
                        reject_hash = ""
                        attempt_at = 0
                        superseded = true
                    end
                end
            elseif not should_delete and present and state == "synced"
                and content_changed then
                -- Edited (or kind-changed) locally while upload or replace_delete
                -- was pending/inflight; keep actual remote_id/remote_kind and
                -- immediately schedule replacement for the newest local version.
                state = "update_pending"
                reject_count = 0
                reject_hash = ""
                attempt_at = 0
                if current.upload_raw == "" then
                    last_error = current.last_error ~= "" and current.last_error
                        or "position_pending"
                end
            elseif not should_delete and present and patch.rejected_attempt == true
                and content_changed
                and claim.present then
                -- A rejection receipt for an older content version arrived
                -- after the user had already edited the annotation. Re-queue
                -- the newest local version with a clean retry budget.
                if replacement_id ~= "" then
                    state = remote_id ~= "" and "replace_delete_pending"
                        or "replace_delete_unknown"
                else
                    state = remote_id ~= "" and "update_pending" or "local_only"
                end
                reject_count = 0
                reject_hash = ""
                attempt_at = 0
                superseded = true
                if current.upload_raw == "" then
                    last_error = current.last_error ~= "" and current.last_error
                        or "position_pending"
                else
                    last_error = ""
                end
            end
        end
        if should_delete then
            if claim then
                write_stmt = db:prepare([[
                    DELETE FROM local_annotation_outbox
                     WHERE local_id=? AND claim_token=? AND sync_state='inflight'
                ]])
                write_stmt:reset():bind(current.local_id, claim.claim_token):step()
            else
                write_stmt = db:prepare([[
                    DELETE FROM local_annotation_outbox WHERE local_id=?
                ]])
                write_stmt:reset():bind(current.local_id):step()
            end
            close_statement(write_stmt)
            write_stmt = nil
            updated = changed_rows(db) == 1
            if updated then final_state = "deleted" end
        else
            local sql = [[
                UPDATE local_annotation_outbox
                   SET present=?, sync_state=?, remote_id=?, remote_kind=?,
                       remote_payload=?, remote_content_hash=?,
                       replacement_id=?, replacement_kind=?,
                       replacement_hash=?, replacement_payload=?,
                       reject_count=?, reject_hash=?, last_attempt_at=?,
                       last_error=?, claim_token='', claimed_at=0
                 WHERE local_id=?
            ]]
            if claim then
                sql = sql .. " AND claim_token=? AND sync_state='inflight'"
            end
            write_stmt = db:prepare(sql)
            if claim then
                write_stmt:reset():bind(
                    present and 1 or 0,
                    tostring(state), tostring(remote_id or ""),
                    tostring(remote_kind or ""),
                    tostring(remote_payload or ""),
                    tostring(remote_content_hash or ""),
                    tostring(replacement_id or ""),
                    tostring(replacement_kind or ""),
                    tostring(replacement_hash or ""),
                    tostring(replacement_payload or ""),
                    tonumber(reject_count) or 0,
                    tostring(reject_hash or ""),
                    attempt_at,
                    tostring(last_error or ""), current.local_id,
                    claim.claim_token
                ):step()
            else
                write_stmt:reset():bind(
                    present and 1 or 0,
                    tostring(state), tostring(remote_id or ""),
                    tostring(remote_kind or ""),
                    tostring(remote_payload or ""),
                    tostring(remote_content_hash or ""),
                    tostring(replacement_id or ""),
                    tostring(replacement_kind or ""),
                    tostring(replacement_hash or ""),
                    tostring(replacement_payload or ""),
                    tonumber(reject_count) or 0,
                    tostring(reject_hash or ""),
                    attempt_at,
                    tostring(last_error or ""), current.local_id
                ):step()
            end
            close_statement(write_stmt)
            write_stmt = nil
            updated = changed_rows(db) == 1
            if updated then final_state = tostring(state) end
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(current_stmt)
    close_statement(write_stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db annotation outbox update failed:", err)
    elseif updated then status_changed(self) end
    return ok and updated, final_state, superseded
end

function LibraryDB:localAnnotationStatus()
    local db = self:open()
    if not db then return {} end
    local stmt
    local counts = {}
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT sync_state, COUNT(*) FROM local_annotation_outbox
             GROUP BY sync_state
        ]])
        local row = stmt:reset():step()
        while row do
            counts[tostring(row[1])] = tonumber(row[2]) or 0
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and counts or {}
end

local function truncate_utf8(value, max_chars)
    value = tostring(value or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if value == "" then return "" end
    local count, cut = 0, nil
    for pos in value:gmatch("()[%z\1-\127\194-\244][\128-\191]*") do
        count = count + 1
        if count > max_chars then
            cut = pos - 1
            break
        end
    end
    if not cut then return value end
    return value:sub(1, cut) .. "…"
end

local function safe_annotation_reason(value, state)
    value = tostring(value or "")
    if value:match("^[%w_%-]+$") and #value <= 48 then
        return value
    end
    return state == "rejected" and "rejected" or "unknown"
end

local ANNOTATION_REVIEW_STATES_SQL =
    "('rejected', 'unknown', 'delete_unknown', 'replace_delete_unknown')"

local ANNOTATION_REVIEW_COLUMNS = [[
    local_id, book_id, document_path, kind, payload,
    present, sync_state, remote_id, remote_kind, replacement_id,
    last_error, updated_at, remote_payload, replacement_kind,
    replacement_hash, replacement_payload, remote_content_hash, upload_payload
]]

local function annotation_review_record(row, db_path)
    if not row then return nil end
    local kind = tostring(row[4])
    local state = tostring(row[7])
    local parsed = decode(row[5]) or {}
    return {
        local_id = tostring(row[1]),
        book_id = tostring(row[2]),
        document_path = tostring(row[3]),
        kind = kind,
        present = tonumber(row[6]) == 1,
        sync_state = state,
        remote_id = tostring(row[8] or ""),
        remote_kind = tostring(row[9] or ""),
        replacement_id = tostring(row[10] or ""),
        reason = safe_annotation_reason(row[11], state),
        updated_at = tonumber(row[12]) or 0,
        has_remote_payload = tostring(row[13] or "") ~= "",
        replacement_kind = tostring(row[14] or ""),
        replacement_hash = tostring(row[15] or ""),
        has_replacement_payload = tostring(row[16] or "") ~= "",
        remote_content_hash = tostring(row[17] or ""),
        has_upload_payload = tostring(row[18] or "") ~= "",
        content_hash = annotation_content_hash(kind, parsed),
        text = truncate_utf8(parsed.text, 48),
        note = truncate_utf8(parsed.note, 48),
        database_path = db_path,
    }
end

function LibraryDB:annotationReviewPage(cursor, direction)
    direction = direction or "first"
    local condition, order
    if direction == "first" then
        condition = ""
        order = "updated_at DESC, book_id ASC, local_id ASC"
    elseif direction == "next" then
        condition = [[
            AND (updated_at < ?
                 OR (updated_at = ? AND (book_id > ?
                     OR (book_id = ? AND local_id > ?))))
        ]]
        order = "updated_at DESC, book_id ASC, local_id ASC"
    elseif direction == "previous" then
        condition = [[
            AND (updated_at > ?
                 OR (updated_at = ? AND (book_id < ?
                     OR (book_id = ? AND local_id < ?))))
        ]]
        order = "updated_at ASC, book_id DESC, local_id DESC"
    else
        return nil
    end
    if direction ~= "first" and (type(cursor) ~= "table"
        or tonumber(cursor.updated_at) == nil
        or tostring(cursor.local_id or "") == "") then
        return nil
    end
    local db_path = self:databasePath()
    local db = self:open()
    if not db then return nil end
    local stmt
    local record, position, total
    local ok, err = pcall(function()
        stmt = db:prepare(([=[
            WITH selected AS (
                SELECT %s
                  FROM local_annotation_outbox
                 WHERE sync_state IN %s %s
                 ORDER BY %s LIMIT 1
            )
            SELECT selected.*,
                   (SELECT COUNT(*) FROM local_annotation_outbox q
                     WHERE q.sync_state IN %s
                       AND (q.updated_at > selected.updated_at
                            OR (q.updated_at = selected.updated_at
                                AND (q.book_id < selected.book_id
                                     OR (q.book_id = selected.book_id
                                         AND q.local_id <= selected.local_id))))),
                   (SELECT COUNT(*) FROM local_annotation_outbox q
                     WHERE q.sync_state IN %s)
              FROM selected
        ]=]):format(
            ANNOTATION_REVIEW_COLUMNS, ANNOTATION_REVIEW_STATES_SQL, condition, order,
            ANNOTATION_REVIEW_STATES_SQL, ANNOTATION_REVIEW_STATES_SQL
        ))
        local query = stmt:reset()
        if direction ~= "first" then
            local ts = math.floor(tonumber(cursor.updated_at))
            local bid = tostring(cursor.book_id or "")
            local lid = tostring(cursor.local_id or "")
            query:bind(ts, ts, bid, bid, lid)
        end
        local row = query:step()
        if row then
            record = annotation_review_record(row, db_path)
            position, total = tonumber(row[19]) or 1, tonumber(row[20]) or 1
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db annotation review page failed:", err)
        return nil
    end
    return record, position, total
end

function LibraryDB:listAnnotationReviewSummary(limit_per_book)
    limit_per_book = math.max(1, math.floor(tonumber(limit_per_book) or 3))
    local db_path = self:databasePath()
    local db = self:open()
    if not db then return {} end
    local group_stmt, sample_stmt
    local groups = {}
    local ok, err = pcall(function()
        group_stmt = db:prepare([[
            SELECT book_id, COUNT(*)
              FROM local_annotation_outbox
             WHERE sync_state IN ]] .. ANNOTATION_REVIEW_STATES_SQL .. [[
             GROUP BY book_id
             ORDER BY book_id
        ]])
        local grow = group_stmt:reset():step()
        while grow do
            groups[#groups + 1] = {
                book_id = tostring(grow[1]),
                total = tonumber(grow[2]) or 0,
                records = {},
            }
            grow = group_stmt:step()
        end
        close_statement(group_stmt)
        group_stmt = nil
        if #groups > 0 then
            sample_stmt = db:prepare("SELECT " .. ANNOTATION_REVIEW_COLUMNS .. [[
                FROM local_annotation_outbox
               WHERE book_id=? AND sync_state IN ]] .. ANNOTATION_REVIEW_STATES_SQL .. [[
               ORDER BY updated_at DESC, local_id ASC
               LIMIT ?
            ]])
            for _, group in ipairs(groups) do
                local srow = sample_stmt:reset():bind(group.book_id, limit_per_book):step()
                while srow do
                    group.records[#group.records + 1] = annotation_review_record(srow, db_path)
                    srow = sample_stmt:step()
                end
            end
        end
    end)
    close_statement(group_stmt)
    close_statement(sample_stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db annotation review summary failed:", err)
        return {}
    end
    return groups
end

function LibraryDB:listAnnotationReview()
    local db_path = self:databasePath()
    local db = self:open()
    if not db then return {} end
    local stmt
    local items = {}
    local ok, err = pcall(function()
        stmt = db:prepare("SELECT " .. ANNOTATION_REVIEW_COLUMNS .. [[
            FROM local_annotation_outbox
           WHERE sync_state IN ]] .. ANNOTATION_REVIEW_STATES_SQL .. [[
           ORDER BY updated_at DESC, book_id ASC, local_id ASC
        ]])
        local row = stmt:reset():step()
        while row do
            items[#items + 1] = annotation_review_record(row, db_path)
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db annotation review query failed:", err)
        return {}
    end
    return items
end

local function update_annotation_review(self, record, action)
    if type(record) ~= "table" or tostring(record.local_id or "") == ""
        or tostring(record.sync_state or "") == "" then
        return false, "invalid_record"
    end
    local path = self:databasePath()
    if not path or (record.database_path and record.database_path ~= path) then
        return false, "account_changed"
    end
    local db = self:open()
    if not db then return false, "db_unavailable" end
    local read_stmt, write_stmt
    local transaction_open = false
    local updated = false
    local fail_reason
    local ok, err = pcall(function()
        db:exec("BEGIN IMMEDIATE")
        transaction_open = true
        read_stmt = db:prepare("SELECT " .. ANNOTATION_OUTBOX_COLUMNS
            .. " FROM local_annotation_outbox WHERE local_id=?")
        local current = annotation_outbox_row(
            read_stmt:reset():bind(tostring(record.local_id)):step())
        close_statement(read_stmt)
        read_stmt = nil
        local stale = not current
            or current.sync_state ~= record.sync_state
            or (record.content_hash ~= nil and current.content_hash ~= record.content_hash)
            or (record.updated_at ~= nil and current.updated_at ~= record.updated_at)
            or (record.present ~= nil and current.present ~= record.present)
            or (record.kind ~= nil and current.kind ~= record.kind)
            or (record.remote_id ~= nil and current.remote_id ~= record.remote_id)
            or (record.remote_kind ~= nil and current.remote_kind ~= record.remote_kind)
            or (record.replacement_id ~= nil and current.replacement_id ~= record.replacement_id)
        if stale then
            fail_reason = "state_changed"
            db:exec("COMMIT")
            transaction_open = false
            return
        end
        if action == "confirm" then
            if current.sync_state == "delete_unknown" or not current.present then
                write_stmt = db:prepare([[
                    DELETE FROM local_annotation_outbox
                     WHERE local_id=? AND sync_state=?
                ]])
                write_stmt:reset():bind(current.local_id, current.sync_state):step()
            else
                -- Promote to 'synced' only when a verified cloud ID matches the
                -- current local annotation kind/version (and thought delete
                -- coordinates). Otherwise mark 'confirmed_unlinked' so reopening
                -- never duplicates it and later edits/deletes never issue empty-
                -- ID or wrong-ID remote requests.
                local verified = false
                local remote_id = current.remote_id
                local remote_kind = current.remote_kind
                local remote_payload = current.remote_payload_raw
                local unlinked_reason = "remote_id_unknown"
                if current.replacement_id ~= "" then
                    local rep_payload = current.replacement_payload_raw
                    if current.replacement_kind == current.kind
                        and current.replacement_hash ~= ""
                        and current.replacement_hash == current.content_hash
                        and (current.kind ~= "thought" or rep_payload ~= "") then
                        verified = true
                        remote_id = current.replacement_id
                        remote_kind = current.kind
                        remote_payload = rep_payload ~= "" and rep_payload
                            or current.upload_raw
                    else
                        unlinked_reason = (current.kind == "thought" and rep_payload == "")
                            and "missing_remote_payload" or "remote_id_unknown"
                    end
                elseif current.remote_id ~= "" then
                    if current.last_error == "legacy_replacement_unverified" then
                        local candidate_payload = current.remote_payload_raw ~= ""
                            and current.remote_payload_raw or current.upload_raw
                        if current.kind ~= "thought" or candidate_payload ~= "" then
                            verified = true
                            remote_id = current.remote_id
                            remote_kind = current.kind
                            remote_payload = candidate_payload
                        else
                            unlinked_reason = "missing_remote_payload"
                        end
                    elseif current.remote_kind == current.kind
                        and current.remote_content_hash ~= ""
                        and current.remote_content_hash == current.content_hash
                        and (current.kind ~= "thought"
                            or current.remote_payload_raw ~= "") then
                        verified = true
                    elseif current.remote_kind == "thought"
                        and current.remote_payload_raw == "" then
                        unlinked_reason = "missing_remote_payload"
                    end
                end
                if verified then
                    write_stmt = db:prepare([[
                        UPDATE local_annotation_outbox
                           SET sync_state='synced', remote_id=?, remote_kind=?,
                               remote_payload=?, remote_content_hash=?,
                               replacement_id='', replacement_kind='',
                               replacement_hash='', replacement_payload='',
                               reject_count=0, reject_hash='',
                               last_attempt_at=0, last_error='',
                               claim_token='', claimed_at=0
                         WHERE local_id=? AND sync_state=?
                    ]])
                    write_stmt:reset():bind(
                        tostring(remote_id or ""), tostring(remote_kind or ""),
                        tostring(remote_payload or ""), tostring(current.content_hash or ""),
                        current.local_id, current.sync_state
                    ):step()
                else
                    write_stmt = db:prepare([[
                        UPDATE local_annotation_outbox
                           SET sync_state='confirmed_unlinked',
                               remote_content_hash=?,
                               reject_count=0, reject_hash='',
                               last_attempt_at=0, last_error=?,
                               claim_token='', claimed_at=0
                         WHERE local_id=? AND sync_state=?
                    ]])
                    write_stmt:reset():bind(
                        tostring(current.content_hash or ""),
                        unlinked_reason,
                        current.local_id, current.sync_state
                    ):step()
                end
            end
        elseif action == "retry" then
            local next_state
            if current.replacement_id ~= "" then
                if current.remote_id == "" then
                    fail_reason = "missing_remote_id"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_kind == "" then
                    fail_reason = "missing_remote_kind"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_kind == "thought" and current.remote_payload_raw == "" then
                    fail_reason = "missing_remote_payload"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                next_state = "replace_delete_pending"
            elseif not current.present then
                if current.remote_id == "" then
                    fail_reason = "missing_remote_id"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_kind == "" then
                    fail_reason = "missing_remote_kind"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_kind == "thought" and current.remote_payload_raw == "" then
                    fail_reason = "missing_remote_payload"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                next_state = "delete_pending"
            else
                if current.remote_id ~= "" and current.remote_kind == "" then
                    fail_reason = "missing_remote_kind"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_id ~= "" and current.remote_kind == "thought"
                    and current.remote_payload_raw == "" then
                    fail_reason = "missing_remote_payload"
                    db:exec("COMMIT")
                    transaction_open = false
                    return
                end
                if current.remote_id ~= "" and current.remote_kind ~= current.kind then
                    next_state = "delete_pending"
                else
                    next_state = current.remote_id ~= "" and "update_pending" or "local_only"
                end
            end
            if next_state then
                local next_error = current.upload_raw == "" and current.present
                    and "position_pending" or ""
                write_stmt = db:prepare([[
                    UPDATE local_annotation_outbox
                       SET sync_state=?, reject_count=0, reject_hash='',
                           last_attempt_at=0, last_error=?,
                           claim_token='', claimed_at=0
                     WHERE local_id=? AND sync_state=?
                ]])
                write_stmt:reset():bind(
                    next_state, next_error, current.local_id, current.sync_state
                ):step()
            end
        elseif action == "dismiss" then
            if not current.present then
                write_stmt = db:prepare([[
                    DELETE FROM local_annotation_outbox
                     WHERE local_id=? AND sync_state=?
                ]])
                write_stmt:reset():bind(current.local_id, current.sync_state):step()
            else
                local ignored_reason = current.sync_state == "rejected"
                    and "ignored_rejected" or "ignored_unverified"
                write_stmt = db:prepare([[
                    UPDATE local_annotation_outbox
                       SET sync_state='ignored',
                           reject_count=0, reject_hash='',
                           last_attempt_at=0, last_error=?,
                           claim_token='', claimed_at=0
                     WHERE local_id=? AND sync_state=?
                ]])
                write_stmt:reset():bind(
                    ignored_reason, current.local_id, current.sync_state
                ):step()
            end
        end
        if write_stmt then
            updated = changed_rows(db) == 1
            close_statement(write_stmt)
            write_stmt = nil
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(read_stmt)
    close_statement(write_stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db annotation review update failed:", err)
        return false, tostring(err)
    end
    if updated then status_changed(self) end
    return updated, fail_reason
end

function LibraryDB:confirmAnnotationReview(record)
    return update_annotation_review(self, record, "confirm")
end

function LibraryDB:retryAnnotationReview(record)
    return update_annotation_review(self, record, "retry")
end

function LibraryDB:dismissAnnotationReview(record)
    return update_annotation_review(self, record, "dismiss")
end

-- List annotations that are meant to upload but still lack verified WeRead
-- source coordinates. Paths remain internal so callers can map them to the
-- corresponding saved book without exposing annotation payloads.
function LibraryDB:listUnlocatedAnnotations()
    local db = self:open()
    if not db then return {} end
    local stmt
    local issues = {}
    local ok, err = pcall(function()
        stmt = db:prepare([[
            SELECT book_id, document_path,
                   CASE
                     WHEN last_error IN (
                       'missing_source','missing_source_version',
                       'unmapped_document','unmapped_chapter',
                       'ambiguous_chapter','ambiguous_selection',
                       'cross_chapter_selection','missing_selection'
                     ) THEN last_error
                     ELSE 'position_pending'
                   END AS safe_reason,
                   COUNT(*), MAX(updated_at)
              FROM local_annotation_outbox
             WHERE present=1
               AND sync_state IN ('local_only','update_pending','delete_pending')
               AND (upload_payload IS NULL OR upload_payload='')
             GROUP BY book_id, document_path, safe_reason
             ORDER BY MAX(updated_at) DESC, book_id, document_path, safe_reason
        ]])
        local row = stmt:reset():step()
        while row do
            issues[#issues + 1] = {
                book_id = tostring(row[1]),
                document_path = tostring(row[2]),
                reason = tostring(row[3]),
                count = tonumber(row[4]) or 0,
                updated_at = tonumber(row[5]) or 0,
            }
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db unlocated annotation query failed:", err)
        return {}
    end
    return issues
end

function LibraryDB:localAnnotationRepairIds(book_id, document_path)
    local db = self:open()
    if not db then return {} end
    local stmt
    local ids = {}
    local ok, err = pcall(function()
        stmt = db:prepare([[
            SELECT local_id FROM local_annotation_outbox
             WHERE book_id=? AND document_path=? AND present=1
               AND sync_state IN ('local_only','update_pending','delete_pending')
               AND (upload_payload IS NULL OR upload_payload='')
        ]])
        local row = stmt:reset():bind(tostring(book_id or ""),
            tostring(document_path or "")):step()
        while row do
            ids[tostring(row[1])] = true
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then
        logger.warn("library_db annotation repair query failed:", err)
        return {}
    end
    return ids
end

function LibraryDB:cacheShelf(books, archives)
    if type(books) ~= "table" then return false end
    local db = self:open()
    if not db then return false end
    local transaction_open = false
    local stmt
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        db:exec("UPDATE books SET on_shelf=0, shelf_position=NULL")
        stmt = db:prepare([[
            INSERT INTO books
                (book_id, kind, payload, on_shelf, shelf_position, shelf_updated_at)
            VALUES (?, ?, ?, 1, ?, ?)
            ON CONFLICT(book_id) DO UPDATE SET
                kind=excluded.kind,
                payload=excluded.payload,
                on_shelf=1,
                shelf_position=excluded.shelf_position,
                shelf_updated_at=excluded.shelf_updated_at
        ]])
        local now = os.time()
        for position, book in ipairs(books) do
            local book_id = book.book_id or book.bookId
            local payload, encode_err = encode(book)
            if book_id and payload then
                local kind = tostring(book_id):match("^MP_WXS_") and "mp" or "book"
                stmt:reset():bind(tostring(book_id), kind, payload, position, now):step()
            elseif encode_err then
                error(encode_err)
            end
        end
        close_statement(stmt)
        stmt = nil
        -- Keep groups and their membership in the same snapshot as the books.
        if archives ~= nil then
            local payload, encode_err = encode(archives)
            if not payload then error(encode_err) end
            stmt = db:prepare([[
                INSERT INTO shelf_state (name, payload) VALUES ('archives', ?)
                ON CONFLICT(name) DO UPDATE SET payload=excluded.payload
            ]])
            stmt:reset():bind(payload):step()
            close_statement(stmt)
            stmt = nil
        end
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db shelf write failed:", err) end
    return ok
end

function LibraryDB:getShelfArchives()
    local db = self:open()
    if not db then return nil end
    local stmt, archives
    local ok = pcall(function()
        stmt = db:prepare("SELECT payload FROM shelf_state WHERE name='archives'")
        local row = stmt:reset():step()
        archives = row and decode(row[1]) or nil
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and archives or nil
end

function LibraryDB:getShelf()
    local db = self:open()
    if not db then return nil end
    local books = {}
    local ok, stmt = pcall(function()
        return db:prepare([[
            SELECT payload FROM books
            WHERE on_shelf=1
            ORDER BY shelf_position, book_id
        ]])
    end)
    if ok and stmt then
        local row = stmt:reset():step()
        while row do
            local book = decode(row[1])
            if book then books[#books + 1] = book end
            row = stmt:step()
        end
    end
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and books or nil
end

function LibraryDB:putBook(book)
    if type(book) ~= "table" then return false end
    local book_id = book.book_id or book.bookId
    local payload = encode(book)
    if not book_id or not payload then return false end
    local db = self:open()
    if not db then return false end
    local stmt
    local ok, err = pcall(function()
        stmt = db:prepare([[
            INSERT INTO books
                (book_id, kind, payload, detail_payload, detail_updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(book_id) DO UPDATE SET
                kind=excluded.kind,
                detail_payload=excluded.detail_payload,
                detail_updated_at=excluded.detail_updated_at
        ]])
        local kind = tostring(book_id):match("^MP_WXS_") and "mp" or "book"
        stmt:reset():bind(tostring(book_id), kind, payload, payload, os.time()):step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db book write failed:", err) end
    return ok
end

function LibraryDB:getBook(book_id)
    if not book_id then return nil end
    local db = self:open()
    if not db then return nil end
    local stmt
    local result
    local ok = pcall(function()
        stmt = db:prepare("SELECT COALESCE(detail_payload, payload) FROM books WHERE book_id=?")
        local row = stmt:reset():bind(tostring(book_id)):step()
        result = row and decode(row[1]) or nil
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and result or nil
end

function LibraryDB:putChapters(book_id, chapters)
    if not book_id or type(chapters) ~= "table" then return false end
    local db = self:open()
    if not db then return false end
    local transaction_open = false
    local stmt
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        local delete_stmt = db:prepare("DELETE FROM chapters WHERE book_id=?")
        delete_stmt:reset():bind(tostring(book_id)):step()
        delete_stmt:close()
        stmt = db:prepare([[
            INSERT INTO chapters (book_id, chapter_uid, position, payload, updated_at)
            VALUES (?, ?, ?, ?, ?)
        ]])
        local now = os.time()
        for position, chapter in ipairs(chapters) do
            local uid = chapter.chapterUid or chapter.chapterId or position
            local payload, encode_err = encode(chapter)
            if payload then
                stmt:reset():bind(tostring(book_id), tostring(uid), position, payload, now):step()
            else
                error(encode_err)
            end
        end
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db catalog write failed:", err) end
    return ok
end

function LibraryDB:getChapters(book_id)
    if not book_id then return nil end
    local db = self:open()
    if not db then return nil end
    local chapters = {}
    local stmt
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT payload FROM chapters WHERE book_id=? ORDER BY position
        ]])
        local row = stmt:reset():bind(tostring(book_id)):step()
        while row do
            local chapter = decode(row[1])
            if chapter then chapters[#chapters + 1] = chapter end
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and #chapters > 0 and chapters or nil
end

return LibraryDB
