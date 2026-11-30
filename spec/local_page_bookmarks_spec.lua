package.path = "./?.lua;./?/init.lua;" .. package.path

local helper = require("spec.helpers.annotation_test_store")
package.preload["lua-ljsqlite3/init"] = function()
    return { open = helper.connect }
end

local LibraryDB = require("weread.lib.library_db")
local OfflineAnnotations = require("weread.lib.offline_annotations")

local unique = os.tmpname()
os.remove(unique)
local account = unique
local settings = {
    data_dir = "/tmp",
    get = function(_self, key, default)
        if key == "account" then return { user_vid = account } end
        if key == "sync" then return { upload_annotations = true } end
        return default
    end,
}
local db = LibraryDB:new(settings)
local paths = { db:databasePath() }
local annotations = {}
local resolver_calls, sync_requests = 0, 0
local coordinator = OfflineAnnotations:new {
    library_db = db,
    settings = settings,
    client = {},
    worker = { busy = function() return false end },
    scheduler = { scheduleIn = function() end },
    resolver = {
        resolve = function(_document, _book, annotation)
            resolver_calls = resolver_calls + 1
            if annotation.id == "incomplete-highlight" then
                return nil, "missing_selection"
            end
            return {
                bookId = "book", chapterUid = 7, chapterIdx = 2,
                bookVersion = 11, range = "1-4", markText = annotation.text,
            }
        end,
    },
    request_sync = function() sync_requests = sync_requests + 1 end,
    get_document = function() return { file = "/book.epub" } end,
    get_book = function() return { book_id = "book" } end,
    get_store = function() return {} end,
}

-- A KOReader dog-ear has a page marker but no selection endpoints. It remains
-- in the local snapshot without entering source lookup or the upload queue.
local dog_ear = {
    id = "dog-ear", page = "/body/DocFragment[55].0", pageno = 55,
    text = "Page 55", datetime = "2026-11-28 00:14:00",
}
annotations[1] = dog_ear
assert(coordinator:capture("book", "/book.epub", annotations, { dog_ear }))
assert(resolver_calls == 0 and sync_requests == 0,
    "local page bookmark entered source lookup or requested upload")
local status = db:localAnnotationStatus()
assert(status.local_bookmark == 1 and not status.local_only)
assert(not db:hasPendingOfflineWork(false, true)
    and not db:nextLocalAnnotationWork()
    and #db:listUnlocatedAnnotations() == 0
    and #db:listPendingSyncBooks() == 0,
    "local page bookmark remained visible as pending upload work")
local snapshot = assert(db:getLocalAnnotationSnapshot("book", "/book.epub"))
assert(#snapshot.annotations == 1 and snapshot.annotations[1].id == "dog-ear",
    "local page bookmark was removed from the KOReader snapshot")

-- Reusing the explicit KOReader ID for a real selection is an edit, not a
-- page bookmark. It becomes uploadable through the verified range contract.
local edited = {
    id = "dog-ear", drawer = "lighten",
    pos0 = "/body/DocFragment[55]/body/p[1].0",
    pos1 = "/body/DocFragment[55]/body/p[1].4", text = "edited text",
}
annotations[1] = edited
assert(coordinator:capture("book", "/book.epub", annotations, { edited }))
status = db:localAnnotationStatus()
local edited_work = assert(db:nextLocalAnnotationWork())
assert(status.local_only == 1 and not status.local_bookmark
    and edited_work.local_id == "ko:dog-ear"
    and edited_work.upload.range == "1-4",
    "same-ID page bookmark edit did not become a genuine uploadable mark")

annotations = {}
assert(coordinator:capture("book", "/book.epub", annotations, nil))
assert(next(db:localAnnotationStatus()) == nil,
    "removed unsubmitted edit remained in the local outbox")

-- A full historical baseline must not auto-enrol an unrelated selection just
-- because an old page bookmark happened to reuse its ID.
local historical_page = {
    id = "historical", page = "/body/DocFragment[54].0", pageno = 54,
    text = "Page 54",
}
annotations[1] = historical_page
assert(coordinator:capture("book", "/book.epub", annotations, { historical_page }))
annotations[1] = {
    id = "historical", drawer = "lighten",
    pos0 = "/body/DocFragment[54]/body/p[1].0",
    pos1 = "/body/DocFragment[54]/body/p[1].4", text = "historical text",
}
assert(coordinator:capture("book", "/book.epub", annotations, nil))
status = db:localAnnotationStatus()
assert(status.local_existing == 1 and not db:hasPendingOfflineWork(false, true),
    "historical same-ID selection was silently enrolled for upload")

-- A highlighter row with incomplete endpoints still needs attention. The
-- drawer field distinguishes it from a page bookmark.
local incomplete = {
    id = "incomplete-highlight", drawer = "lighten",
    page = "/body/DocFragment[55].0", text = "selected text",
}
annotations[2] = incomplete
assert(coordinator:capture("book", "/book.epub", annotations, { incomplete }))
status = db:localAnnotationStatus()
assert(resolver_calls == 3 and sync_requests == 1
    and status.local_existing == 1 and status.local_only == 1,
    "incomplete genuine highlight was hidden as a local page bookmark")
local issues = db:listUnlocatedAnnotations()
assert(#issues == 1 and issues[1].reason == "missing_selection"
    and issues[1].count == 1)

-- A complete highlight remains uploadable through the existing contract.
local complete = {
    id = "complete-highlight", drawer = "lighten",
    pos0 = "/body/DocFragment[55]/body/p[1].0",
    pos1 = "/body/DocFragment[55]/body/p[1].4", text = "text",
}
annotations[3] = complete
assert(coordinator:capture("book", "/book.epub", annotations, { complete }))
local work = assert(db:nextLocalAnnotationWork())
assert(work.local_id == "ko:complete-highlight"
    and work.upload.bookId == "book" and work.upload.range == "1-4")

-- Reproduce v3 rows in a clean account. Only a valid, never-attempted native
-- page bookmark is reclassified. Anchored selections, malformed payloads,
-- prior attempts and any remote relation remain visible in their old states.
account = unique .. "-migration"
paths[#paths + 1] = db:databasePath()
assert(next(db:localAnnotationStatus()) == nil)
local handle = assert(db:open())
local json = require("json")
local insert = handle:prepare([[
    INSERT INTO local_annotation_outbox
        (local_id,book_id,document_path,kind,payload,upload_payload,present,
         sync_state,remote_id,remote_kind,replacement_id,created_at,updated_at,
         last_attempt_at,last_error,claim_token,claimed_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
]])
local function seed(id, payload, state, remote_id, remote_kind,
        replacement_id, last_attempt_at, upload_payload, document_path)
    insert:reset():bind(id, "book", document_path or "/book.epub", "bookmark", payload,
        upload_payload or "", 1, state or "local_only", remote_id or "",
        remote_kind or "", replacement_id or "", 1, 1,
        last_attempt_at or 0, "missing_selection", "", 0):step()
end
seed("ko:legacy-page", json.encode(dog_ear))
seed("ko:anchored", json.encode({
    page = "/body/DocFragment[55].0",
    pos0 = "/body/DocFragment[55]/body/p[1].0",
    pos1 = "/body/DocFragment[55]/body/p[1].4",
}))
seed("ko:malformed", "not a payload", nil, nil, nil, nil, nil, nil,
    "/malformed.epub")
seed("ko:attempted", json.encode(dog_ear), "local_only", "", "", "", 9,
    nil, "/attempted.epub")
seed("ko:related", json.encode(dog_ear), "local_only", "", "highlight", "",
    0, nil, "/related.epub")
seed("ko:remote", json.encode(dog_ear), "synced", "remote-1", "bookmark")
seed("ko:unknown", json.encode(dog_ear), "unknown", "", "", "", 1)
seed("ko:tombstone", json.encode(dog_ear), "delete_pending",
    "remote-2", "bookmark", "", 1, "{}")
insert:close()
handle:exec("PRAGMA user_version=3")
handle:close()

status = db:localAnnotationStatus()
assert(status.local_bookmark == 1 and status.synced == 1
    and status.unknown == 1 and status.delete_pending == 1
    and status.local_only == 4,
    "v3 migration hid or changed remote/uncertain annotation state: "
        .. table.concat({ tostring(status.local_bookmark), tostring(status.synced),
            tostring(status.unknown), tostring(status.delete_pending),
            tostring(status.local_only) }, "/"))
local legacy_issues, legacy_issue_count = db:listUnlocatedAnnotations(), 0
for _, issue in ipairs(legacy_issues) do legacy_issue_count = legacy_issue_count + issue.count end
assert(legacy_issue_count == 4,
    "migration hid anchored, malformed, attempted or related legacy rows")

-- A future snapshot cannot launder malformed history, a prior attempt or a
-- remote relation into the quiet local-bookmark state.
for _, guarded in ipairs({
    { id = "malformed", path = "/malformed.epub" },
    { id = "attempted", path = "/attempted.epub" },
    { id = "related", path = "/related.epub" },
}) do
    local current = {
        id = guarded.id, page = "/body/DocFragment[55].0", pageno = 55,
        text = "Page 55",
    }
    assert(coordinator:capture("book", guarded.path, { current }, { current }))
    assert(coordinator:capture("book", guarded.path, { current }, { current }))
end
status = db:localAnnotationStatus()
assert(status.local_bookmark == 1 and status.local_only == 4,
    "future snapshots hid a malformed, attempted or remotely related row")

for _, path in ipairs(paths) do
    for _, suffix in ipairs({ "", "-wal", "-shm" }) do os.remove(path .. suffix) end
end
helper.cleanup()
print("local_page_bookmarks_spec: local-only page bookmarks and safe v3 migration passed")
