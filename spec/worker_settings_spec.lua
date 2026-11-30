package.path = "./?.lua;./?/init.lua;" .. package.path

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local WorkerSettings = require("weread.lib.worker_settings")

local function settings(values)
    return {
        get = function(_self, key, default)
            local value = values[key]
            return value == nil and default or value
        end,
        update_auth = function(_self, patch)
            for key, value in pairs(patch or {}) do values[key] = value end
        end,
        flush = function() values.flushed = true end,
    }
end

local parent_values = {
    account = { user_vid = "same-user" },
    api_key = "first-key",
    cookies = { wr_skey = "first-session" },
    wr_ticket = "first-ticket",
    wr_wrpa = "",
}
local parent = settings(parent_values)
local inherited = WorkerSettings.fingerprint(parent)

-- A fork inherits the old snapshot. A same-account QR login can finish in the
-- parent before that fork returns its renewal result.
parent:update_auth({
    account = { user_vid = "same-user" },
    api_key = "second-key",
    cookies = { wr_skey = "second-session" },
    wr_ticket = "",
})
expect(not WorkerSettings.merge(parent, inherited, {
    cookies = { wr_skey = "stale-renewal" },
    wr_ticket = "stale-ticket",
    wr_wrpa = "",
}), "a delayed renewal overwrote a newer QR login for the same account")
expect(parent_values.cookies.wr_skey == "second-session"
    and parent_values.api_key == "second-key"
    and parent_values.wr_ticket == "",
    "rejecting the stale child changed parent credentials")

local current = WorkerSettings.fingerprint(parent)
expect(WorkerSettings.merge(parent, current, {
    cookies = { wr_skey = "confirmed-renewal" },
    wr_ticket = "confirmed-ticket",
    wr_wrpa = "confirmed-wrpa",
}), "an unchanged parent rejected a confirmed child renewal")
expect(parent_values.cookies.wr_skey == "confirmed-renewal"
    and parent_values.wr_ticket == "confirmed-ticket"
    and parent_values.wr_wrpa == "confirmed-wrpa",
    "confirmed child credentials were not merged")

-- Cookie equality alone is insufficient. API-key/account replacement also
-- marks a forked result stale even when the web cookie did not rotate.
local before_key_change = WorkerSettings.fingerprint(parent)
parent_values.api_key = "third-key"
expect(not WorkerSettings.merge(parent, before_key_change, {
    cookies = { wr_skey = "stale-after-key-change" },
}), "an API-key change did not invalidate inherited worker credentials")
local before_account_change = WorkerSettings.fingerprint(parent)
parent_values.account = { user_vid = "other-user" }
expect(not WorkerSettings.merge(parent, before_account_change, {
    cookies = { wr_skey = "stale-after-account-change" },
}), "an account change did not invalidate inherited worker credentials")

print(("worker_settings_spec: %d checks"):format(checks))
