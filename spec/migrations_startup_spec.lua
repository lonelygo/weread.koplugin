package.path = "./?.lua;" .. package.path

package.preload["weread.lib.logger"] = function()
    return { info = function() end, err = function() end }
end
package.preload["weread.lib.plugin_util"] = function()
    return { log_error = tostring }
end
local fake_content = { save_catalog_cache = function() return true end }
package.preload["weread.lib.content"] = function() return fake_content end

local saves, flushes, book_reads, legacy_checks = 0, 0, 0, 0
local values = {
    catalog_migration_version = 1,
    books = { current = { book_id = "current" } },
}
local settings = {
    get = function(_self, key, default)
        if key == "books" then book_reads = book_reads + 1 end
        local value = values[key]
        return value == nil and default or value
    end,
    set = function(_self, key, value)
        saves = saves + 1
        values[key] = value
    end,
    flush = function() flushes = flushes + 1 end,
    has_legacy_book_records = function()
        legacy_checks = legacy_checks + 1
        return false
    end,
}

local Migrations = require("weread.lib.migrations")
Migrations.run(settings, {})
assert(book_reads == 0 and saves == 0 and flushes == 0 and legacy_checks == 1,
    "completed startup decoded or rewrote every current-format book")

-- A pre-marker installation performs exactly one full migration pass, even
-- when no old inline chapter table remains, then every later surface is cheap.
values.catalog_migration_version = nil
Migrations.run(settings, {})
assert(book_reads == 1 and values.catalog_migration_version == 1
    and saves == 1 and flushes == 1,
    "first current-format startup did not persist the migration checkpoint")
Migrations.run(settings, {})
assert(book_reads == 1 and saves == 1 and flushes == 1,
    "Reader startup repeated the FileManager full-book migration scan")

-- A downgraded/legacy settings table still overrides the checkpoint and runs
-- the original fallback. The inline catalog is removed after it is offered to
-- the catalog cache writer.
local legacy = { book_id = "legacy", chapters = { { chapterUid = 7 } } }
values.books = { legacy = legacy }
settings.has_legacy_book_records = function()
    legacy_checks = legacy_checks + 1
    return true
end
local cached
fake_content.save_catalog_cache = function(_client, _settings, book, chapters)
    cached = { book = book.book_id, chapter = chapters[1].chapterUid }
    return true
end
Migrations.run(settings, {})
assert(cached and cached.book == "legacy" and cached.chapter == 7
    and legacy.chapters == nil and values.catalog_migration_version == 1,
    "checkpoint suppressed the exact legacy fallback")

-- A cache write failure must leave the old inline catalog and checkpoint
-- untouched. Settings:set("books") splits the whole index, so a partial write
-- here would permanently discard the failed book on the next startup.
local failed_catalog = { book_id = "retry", chapters = { { chapterUid = 9 } } }
values.catalog_migration_version = nil
values.books = { retry = failed_catalog }
local saves_before, flushes_before = saves, flushes
fake_content.save_catalog_cache = function() return false end
Migrations.run(settings, {})
assert(failed_catalog.chapters and failed_catalog.chapters[1].chapterUid == 9,
    "failed catalog migration discarded the only retry source")
assert(values.catalog_migration_version == nil
    and saves == saves_before and flushes == flushes_before,
    "failed catalog migration wrote the book index or completion checkpoint")

print("migrations_startup_spec: checkpoint, legacy fallback and retry safety passed")
