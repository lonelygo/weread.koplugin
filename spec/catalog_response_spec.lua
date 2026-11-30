package.path = "./?.lua;" .. package.path

local Content = require("weread.lib.content")
local SourceWorker = require("weread.lib.annotation_source_worker")
local chapter = { chapterUid = 44, chapterIdx = 3, title = "Chapter", wordCount = 100 }
local cached = { chapter }
local book = { book_id = "test-book", reader_url = "fixture", chapters = cached, book_version = 7 }
local response
local client = { post_json = function() return response end }
local context = { checkCancelled = function() end }

for _, fixture in ipairs({
    { { errCode = -2012 }, "authentication_required" },
    { { data = { errcode = -2010 } }, "authentication_required" },
    { { data = { { bookId = "test-book", errCode = -8000 } } }, "catalog_rejected" },
}) do
    response = fixture[1]
    local ok, err = pcall(SourceWorker.run, {}, client, book, {chapter}, context)
    assert(not ok and tostring(err):find(fixture[2], 1, true), tostring(err))
    assert(book.chapters == cached and book.book_version == 7, "catalog refusal replaced the cached edition")
end

response = { data = { { bookId = "test-book", bookVersion = 8, updated = {chapter} } } }
local chapters = Content.fetch_catalog(client, book)
assert(#chapters == 1 and chapters[1].chapterUid == 44 and book.book_version == 8)
local ok, err = pcall(SourceWorker.run, {}, client, book, {{chapterUid = 99}}, context)
assert(not ok and tostring(err):find("absent from the current edition", 1, true),
    "a real catalog with no matching chapter should still report that chapter")
print("catalog_response_spec: login or business refusal preserves cached catalog, missing chapter requires a valid edition")
