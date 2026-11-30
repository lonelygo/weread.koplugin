-- Real KOReader LuaSettings regression for FileManager/Reader auth coherence.
require("setupkoenv")

local home = assert(os.getenv("KO_HOME"))
package.path = home .. "/plugins/weread.koplugin/?.lua;" .. package.path

local Settings = require("weread.lib.settings")
local WorkerSettings = require("weread.lib.worker_settings")
local file_manager = Settings:new()
local reader = Settings:new()

assert(file_manager.store == reader.store,
    "FileManager and Reader retained independent LuaSettings snapshots")

file_manager:update_auth({
    account = { user_vid = "fixture-user", login_method = "qr" },
    api_key = "fixture-api-key",
    cookies = { wr_skey = "fixture-first-session", wr_vid = "fixture-user" },
}, { replace_cookies = true })
assert(reader:get("account").user_vid == "fixture-user"
    and reader:get("api_key") == "fixture-api-key"
    and reader:get("cookies").wr_skey == "fixture-first-session",
    "Reader did not see the FileManager QR login")

local inherited = WorkerSettings.fingerprint(reader)
file_manager:update_auth({
    account = { user_vid = "fixture-user", login_method = "qr" },
    api_key = "fixture-replacement-key",
    cookies = { wr_skey = "fixture-second-session", wr_vid = "fixture-user" },
}, { replace_cookies = true })
assert(not WorkerSettings.merge(reader, inherited, {
    cookies = { wr_skey = "fixture-stale-renewal" },
}), "a delayed same-account worker overwrote the replacement QR login")
assert(reader:get("cookies").wr_skey == "fixture-second-session"
    and reader:get("api_key") == "fixture-replacement-key",
    "rejecting a stale worker changed the shared credentials")

reader:merge_set_cookie("wr_skey=XXX-fixture-server-refresh")
assert(file_manager:get("cookies").wr_skey == "XXX-fixture-server-refresh",
    "FileManager did not see a response-cookie update from Reader")

print("PASS: real LuaSettings stays coherent across plugin surfaces and rejects stale workers")
