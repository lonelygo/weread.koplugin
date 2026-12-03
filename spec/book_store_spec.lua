package.path = "./?.lua;./?/init.lua;" .. package.path

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local encoded_values = {}
local encoded_index = 0
local function deepcopy(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for key, item in pairs(value) do copy[key] = deepcopy(item) end
    return copy
end

package.preload["json"] = function()
    return {
        encode = function(value)
            encoded_index = encoded_index + 1
            local token = "json-fixture-" .. tostring(encoded_index)
            encoded_values[token] = deepcopy(value)
            return token
        end,
        decode = function(token)
            assert(encoded_values[token], "unknown JSON fixture token")
            return deepcopy(encoded_values[token])
        end,
    }
end

local BookStore = require("weread.lib.book_store")
local root = os.tmpname() .. "-weread-book-store"
os.remove(root)
local settings = { cache_dir = root }

local ok, index = BookStore.save(settings, "book/42", {
    book_id = "book/42",
    title = "Fixture book",
    author = "Fixture author",
    progress = 37,
    chapter_uid = 9,
    last_confirmed_account = "reader",
    last_confirmed_position = { chapter_uid = 9, chapter_offset = 180 },
    last_confirmed_remote_position = { chapter_uid = 9, chapter_offset = 183 },
    mp_articles = { { title = "Fixture article" } },
    chapters = { { chapterUid = 9 } },
})
expect(ok == true, "split book save failed")
expect(index.cache_dir == root .. "/book_42",
    "book id was not sanitized for the cache directory")
expect(BookStore.is_minimal_index({ ["book/42"] = index }),
    "saved index was not minimal")
expect(not BookStore.is_minimal_index({
    ["book/42"] = { cache_dir = index.cache_dir, title = "legacy" },
}), "legacy inline metadata was accepted as a minimal index")

local function exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

expect(exists(index.cache_dir .. "/metadata.json"),
    "metadata file was not written")
expect(exists(index.cache_dir .. "/reading_state.json"),
    "reading-state file was not written")
expect(exists(index.cache_dir .. "/articles.json"),
    "article file was not written")

local loaded = BookStore.load(settings, "book/42", index)
expect(loaded.title == "Fixture book" and loaded.author == "Fixture author",
    "metadata did not round-trip")
expect(loaded.progress == 37 and loaded.chapter_uid == 9,
    "reading state did not round-trip")
expect(loaded.last_confirmed_account == "reader"
    and loaded.last_confirmed_position.chapter_offset == 180
    and loaded.last_confirmed_remote_position.chapter_offset == 183,
    "reopening a book must preserve both sides of a resolved position")
expect(loaded.mp_articles[1].title == "Fixture article",
    "article data did not round-trip")
expect(loaded.chapters == nil,
    "large chapter catalog should not be stored in the book record")
expect(loaded.cache_dir == index.cache_dir,
    "resolved cache directory did not round-trip")

ok, index = BookStore.save(settings, "book/42", {
    book_id = "book/42",
    title = "Metadata only",
    cache_dir = index.cache_dir,
})
expect(ok == true, "metadata-only update failed")
expect(not exists(index.cache_dir .. "/reading_state.json")
    and not exists(index.cache_dir .. "/articles.json"),
    "stale split files were not removed")
loaded = BookStore.load(settings, "book/42", index)
expect(loaded.title == "Metadata only"
    and loaded.progress == nil and loaded.mp_articles == nil,
    "removed split state reappeared after reload")

-- A previously released version split the owner and position across files.
local account = "bob"
settings.get = function(_, key) if key == "account" then return { user_vid = account } end end
local fake_json = require("json")
local function write(path, value)
    local file = assert(io.open(index.cache_dir .. "/" .. path, "wb"))
    assert(file:write(fake_json.encode(value)))
    file:close()
end
write("metadata.json", { book_id = "book/42", pending_upload_account = "alice",
    pending_upload_id = "first", pending_upload_blocked = true })
write("reading_state.json", { pending_upload_position = { percent = 15 } })
loaded = BookStore.load(settings, "book/42", index)
expect(not loaded.pending_upload_position, "legacy pending position leaked across logins")
-- showBookRecord() retains only cache fields on account change.
expect(BookStore.save(settings, "book/42", { cache_dir = index.cache_dir }), "shelf update failed")
loaded = BookStore.load(settings, "book/42", index)
loaded.pending_upload_position, loaded.pending_upload_account = { percent = 8 }, account
expect(BookStore.save(settings, "book/42", loaded, true), "new account's position was not saved")
account = "alice"
loaded = BookStore.load(settings, "book/42", index)
expect(loaded.pending_upload_position.percent == 15 and loaded.pending_upload_id == "first"
    and loaded.pending_upload_blocked, "account switch lost original conflict identity or position")
local stale_shelf_book = deepcopy(loaded)
loaded.pending_upload_position, loaded.pending_upload_account = nil, nil
loaded.pending_upload_blocked, loaded.pending_upload_id = nil, nil
expect(BookStore.save(settings, "book/42", loaded, true), "ack failed")
expect(BookStore.save(settings, "book/42", stale_shelf_book), "ordinary shelf refresh failed")
expect(not BookStore.load(settings, "book/42", index).pending_upload_position,
    "stale library record resurrected acknowledged work")
account = "bob"
expect(BookStore.load(settings, "book/42", index).pending_upload_position.percent == 8,
    "acknowledging another account changed this account's position")

-- The production path uses the small settings index, including numeric keys
-- from older installations. Only the selected book can be read or written.
local other_ok, other = BookStore.save(settings, 84, { title = "Other", progress = 10,
    mp_articles = { { title = "Other article" } } })
expect(other_ok, "could not create second book")
local indexes = { ["book/42"] = index, [84] = other }
settings.store = {
    readSetting = function(_, key) expect(key == "books"); return indexes end,
    saveSetting = function(_, key, value) expect(key == "books"); indexes = value end,
}
local opened = {}
local open_file = io.open
rawset(io, "open", function(path, mode)
    opened[path] = (opened[path] or 0) + 1
    return open_file(path, mode)
end)
local saved = BookStore.getReading(settings, "84")
expect(saved.title == "Other" and not saved.mp_articles, "article bodies decoded on reading lookup")
saved.progress = 25
BookStore.putReading(settings, "84", saved)
expect(indexes["84"] == nil and indexes[84] and indexes["book/42"] == index,
    "targeted save replaced unrelated records or duplicated a numeric key")
expect(not next(BookStore.pendingProgress(settings, 84)), "nonpending book reported a conflict")
expect(not opened[index.cache_dir .. "/metadata.json"] and not opened[index.cache_dir .. "/reading_state.json"]
    and not opened[other.cache_dir .. "/articles.json"] and not opened[other.cache_dir .. "/articles.json.tmp"],
    "reading a single book opened other titles or its article archive")
opened = {}
local queue = BookStore.pendingProgress(settings)
expect(queue["book/42"].pending_upload_position.percent == 8 and not queue[84], "account queue lost its position")
expect(not opened[index.cache_dir .. "/metadata.json"] and not opened[other.cache_dir .. "/metadata.json"]
    and not opened[other.cache_dir .. "/articles.json"], "current pending scan opened heavy book data")
rawset(io, "open", open_file)
expect(BookStore.load(settings, "84", indexes[84]).mp_articles[1].title == "Other article",
    "updating reading state erased the active book's articles")

-- Upgrade an unsplit Alice record while Bob is reading. Both the migration
-- writer and a first targeted write must keep Alice's private pending state.
local inline = { title = "Legacy", pending_upload_account = "alice", pending_upload_id = "old",
    pending_upload_position = { percent = 42 }, pending_remote_account = "alice",
    pending_remote_position = { percent = 47 }, mp_articles = { { title = "Inline article" } } }
for _, id in ipairs({ "migrate", "first-write" }) do
    indexes[id] = deepcopy(inline)
    local for_bob = BookStore.getReading(settings, id)
    expect(not for_bob.pending_upload_position and not for_bob.pending_remote_position,
        "legacy state leaked into the current account")
    if id == "migrate" then
        ok, indexes[id] = BookStore.save(settings, id, for_bob, false, indexes[id])
        expect(ok, "legacy split failed")
    else
        for_bob.progress = 7
        BookStore.putReading(settings, id, for_bob)
    end
    account = "alice"
    local for_alice = BookStore.load(settings, id, indexes[id])
    expect(for_alice.pending_upload_id == "old" and for_alice.pending_upload_position.percent == 42
        and for_alice.pending_remote_position.percent == 47 and for_alice.mp_articles[1].title == "Inline article",
        "splitting with another login erased an owner's pending position or inline articles")
    account = "bob"
end
-- The v1.8.0 split stored owner and position in different files.
write("metadata.json", { pending_upload_account = "alice" })
write("reading_state.json", { pending_upload_position = { percent = 29 } })
expect(not next(BookStore.pendingProgress(settings, "book/42")), "older split exposed another owner's work")
account = "alice"
expect(BookStore.pendingProgress(settings, "book/42")["book/42"].pending_upload_position.percent == 29,
    "older split did not resolve the original owner")
write("reading_state.json", { pending_by_account = { alice = false } })
expect(not next(BookStore.pendingProgress(settings, "book/42")), "invalid pending record appeared in the queue")

-- A power loss can leave a newer split file beside a still-inline settings
-- record. Reconcile by owner, including an explicit clear before index flush.
account = "alice"
local hybrid_ok, split_index = BookStore.save(settings, "hybrid", {
    pending_upload_account = "alice", pending_upload_position = { percent = 65 },
}, true)
expect(hybrid_ok)
local raw_index = { cache_dir = split_index.cache_dir, pending_by_account = {
    alice = { pending_upload_account = "alice", pending_upload_position = { percent = 9 } },
    bob = { pending_upload_account = "bob", pending_upload_position = { percent = 42 },
        pending_remote_account = "bob", pending_remote_position = { percent = 47 } },
} }
indexes.hybrid = raw_index
expect(BookStore.pendingProgress(settings, "hybrid").hybrid.pending_upload_position.percent == 65,
    "older inline owner overrode newer split decision")
account = "bob"
local hybrid = BookStore.getReading(settings, "hybrid")
expect(hybrid.pending_upload_position and hybrid.pending_remote_position
    and BookStore.pendingProgress(settings, "hybrid").hybrid,
    "partially migrated book hid an owner still present in the settings index")
BookStore.putReading(settings, "hybrid", hybrid)
expect(BookStore.getReading(settings, "hybrid").pending_remote_position.percent == 47,
    "partial migration erased another owner's cloud choice")
indexes.hybrid = raw_index
hybrid.pending_upload_account, hybrid.pending_upload_position = nil, nil
hybrid.pending_remote_account, hybrid.pending_remote_position = nil, nil
BookStore.putReading(settings, "hybrid", hybrid, true)
indexes.hybrid = raw_index
expect(not next(BookStore.pendingProgress(settings, "hybrid"))
    and not BookStore.getReading(settings, "hybrid").pending_remote_position,
    "interrupted index flush resurrected an acknowledged owner's choice")
account = "alice"
expect(BookStore.getReading(settings, "hybrid").pending_upload_position.percent == 65)

for _, item in pairs(indexes) do
    for _, file in ipairs({ "metadata.json", "reading_state.json", "articles.json" }) do
        os.remove(item.cache_dir .. "/" .. file)
    end
    os.remove(item.cache_dir)
end
os.remove(root)

print(("book_store_spec: %d checks"):format(checks))
