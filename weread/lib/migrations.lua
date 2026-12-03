local logger = require("weread.lib.logger")

local PluginUtil = require("weread.lib.plugin_util")
local log_error = PluginUtil.log_error

local Migrations = {}
local CATALOG_MIGRATION_VERSION = 1

function Migrations.run(settings, client)
    -- The normal split book index is cheap to inspect. Decoding every book is
    -- reserved for the one historical catalog migration, then skipped on all
    -- later FileManager and Reader plugin instances.
    local completed = tonumber(settings:get("catalog_migration_version", 0)) or 0
    local has_legacy = settings:has_legacy_book_records()
    if completed >= CATALOG_MIGRATION_VERSION and not has_legacy then
        return
    end
    local books = settings:get("books", {})
    local found, migrated, failed = false, 0, 0
    local migrated_books = {}
    for _book_id, book in pairs(books) do
        if type(book) == "table" and book.chapters ~= nil then
            found = true
            migrated_books[#migrated_books + 1] = {
                book = book,
                chapters = book.chapters,
            }
            if type(book.chapters) == "table" then
                local Content = require("weread.lib.content")
                local ok, saved = pcall(Content.save_catalog_cache,
                    client, settings, book, book.chapters)
                if ok and saved then
                    migrated = migrated + 1
                else
                    failed = failed + 1
                end
            end
        end
    end
    -- The book index is saved as a whole. If even one real catalog could not
    -- be persisted, keep every inline catalog and leave the checkpoint unset
    -- so the next startup can retry without losing the failed book.
    if failed > 0 then
        logger.err("legacy per-book data migration deferred:",
            "catalogs=", tostring(migrated),
            "catalog_failures=", tostring(failed))
        return
    end
    for _, entry in ipairs(migrated_books) do
        entry.book.chapters = nil
    end
    local ok, err = pcall(function()
        -- A current-format installation only needs the checkpoint. Rewriting
        -- the entire split book index here would reload and save every book on
        -- the first upgraded startup for no behavioral benefit.
        if found or has_legacy then
            settings:set("books", books)
        end
        settings:set("catalog_migration_version", CATALOG_MIGRATION_VERSION)
        settings:flush()
    end)
    if ok then
        logger.info("legacy per-book data migrated:",
            "catalogs=", tostring(migrated),
            "catalog_failures=", tostring(failed))
    else
        -- Keep the in-memory settings retryable too. The persisted settings
        -- were not checkpointed because the write/flush transaction failed.
        for _, entry in ipairs(migrated_books) do
            entry.book.chapters = entry.chapters
        end
        logger.err("legacy per-book data migration failed:",
            log_error(err))
    end
end

return Migrations
