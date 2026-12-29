package.path = "./?.lua;./?/init.lua;" .. package.path

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local timeout_calls = {}
local reset_count = 0
local requests = {}
local responses = {}
local logs = {}

package.preload["ltn12"] = function()
    return {
        source = {
            string = function(value)
                return function() return value end
            end,
        },
    }
end
package.preload["logger"] = function()
    local function capture(level, ...)
        local parts = { level }
        for i = 1, select("#", ...) do
            parts[#parts + 1] = tostring(select(i, ...))
        end
        logs[#logs + 1] = table.concat(parts, " ")
    end
    return {
        info = function(...) capture("info", ...) end,
        err = function(...) capture("error", ...) end,
    }
end
package.preload["socketutil"] = function()
    return {
        set_timeout = function(_self, block, total)
            timeout_calls[#timeout_calls + 1] = { block, total }
        end,
        reset_timeout = function()
            reset_count = reset_count + 1
        end,
        table_sink = function(target)
            return function(chunk)
                if chunk then target[#target + 1] = chunk end
                return 1
            end
        end,
    }
end
package.preload["socket.http"] = function()
    return {
        request = function(options)
            requests[#requests + 1] = options
            local response = table.remove(responses, 1)
            if response.raise then error(response.raise) end
            if options.sink then options.sink(response.body or "") end
            return 1, response.code, response.headers or {}, response.status
        end,
    }
end
package.preload["weread.lib.protocol"] = function()
    return {
        USER_AGENT = "WeRead client spec",
        SKILL_VERSION = "test-skill",
        is_success_response = function(value)
            return type(value) == "table"
                and (value.succ == true or tonumber(value.succ) == 1)
        end,
        urlencode = function(value)
            return tostring(value):gsub("([^%w%-_%.~])", function(ch)
                return string.format("%%%02X", ch:byte())
            end)
        end,
        reader_url = function(book_id, chapter_uid)
            return "https://weread.qq.com/web/reader/" .. tostring(book_id or "")
                .. (chapter_uid and ("k" .. tostring(chapter_uid)) or "")
        end,
        classify_response_error = function(value)
            local code = type(value) == "table"
                and tonumber(value.errCode or value.errcode) or nil
            if code == -2012 or code == -2010 then
                return "authentication", code
            end
            if code and code ~= 0 then return "rejected", code end
            if type(value) == "table" and value.succ ~= nil
                and tonumber(value.succ) ~= 1 then return "rejected" end
        end,
    }
end

local Client = require("weread.lib.client")
local merged_cookies = {}
local settings = {
    get = function(_self, key, default)
        if key == "cookies" then
            return { wr_skey = "XXX-cookie-value" }
        end
        return default
    end,
    merge_set_cookie = function(_self, value)
        merged_cookies[#merged_cookies + 1] = value
    end,
}
local client = Client:new(settings)

local mock = Client:new({
    mock_endpoint = "http://192.168.31.111:8765",
    get = settings.get,
    merge_set_cookie = function() error("mock must not persist server credentials") end,
})
responses[#responses + 1] = { body = "mock", code = 200, headers = { ["set-cookie"] = "ignored=value" } }
mock:request({ url = "https://weread.qq.com/web/test", headers = {
    Authorization = "Bearer sentinel", ["x-wr-ticket"] = "sentinel", ["x-wrpa-0"] = "sentinel",
    ["Content-Type"] = "application/json", Cookie = "sentinel=value", Host = "weread.qq.com",
} })
expect(requests[1].url == "http://192.168.31.111:8765/__proxy?url=https%3A%2F%2Fweread.qq.com%2Fweb%2Ftest",
    "mock did not route to the LAN endpoint")
expect(requests[1].headers.Authorization == nil and requests[1].headers.Cookie == nil
    and requests[1].headers["x-wr-ticket"] == nil and requests[1].headers["x-wrpa-0"] == nil
    and requests[1].headers.Host == nil, "credentials or original Host leaked to mock")
expect(requests[1].headers["Content-Type"] == "application/json" and requests[1].redirect == false,
    "mock changed payload type or allowed redirects")
expect(requests[1].proxy == mock.settings.mock_endpoint, "mock inherited the global HTTP proxy")
responses[#responses + 1] = { raise = "connection refused" }
local mock_ok = pcall(mock.request, mock, { url = "https://weread.qq.com/web/test" })
expect(not mock_ok and #requests == 2 and requests[2].url:find("192.168.31.111", 1, true),
    "mock failure fell back to production")
requests, timeout_calls, reset_count = {}, {}, 0

responses[#responses + 1] = {
    body = "ok",
    code = 200,
    headers = { ["Set-Cookie"] = "wr_ticket=new-ticket; Path=/" },
}
local body, code = client:request({
    url = "https://weread.qq.com/web/test",
    timeout = { 3, 7 },
})
expect(body == "ok" and code == 200, "basic request result was wrong")
expect(requests[1].headers.Cookie == "wr_skey=XXX-cookie-value",
    "WeRead cookie was not attached")
expect(timeout_calls[1][1] == 3 and timeout_calls[1][2] == 7,
    "request timeout was not applied")
expect(reset_count == 1, "timeout was not reset after successful request")
expect(merged_cookies[1] == "wr_ticket=new-ticket; Path=/",
    "response cookies were not persisted")

responses[#responses + 1] = { body = "public", code = 200 }
client:request({ url = "https://example.com/public" })
expect(requests[2].headers.Cookie == nil,
    "WeRead cookie leaked to a non-WeRead host")

responses[#responses + 1] = { raise = "transport failed" }
local ok, err = pcall(function()
    client:request({ url = "https://weread.qq.com/web/fail" })
end)
expect(not ok and tostring(err):find("transport failed", 1, true),
    "transport error was not propagated")
expect(reset_count == 3, "timeout was not reset after transport error")

responses[#responses + 1] = {
    body = "",
    code = 303,
    headers = { location = "https://cdn.example.net/book" },
}
responses[#responses + 1] = { body = "book", code = 200 }
local redirected, redirected_code, _, _, final_url = client:request_follow({
    url = "https://weread.qq.com/web/export",
    method = "POST",
    body = "{}",
    headers = {
        Authorization = "Bearer secret",
        Cookie = "manual=secret",
        Origin = "https://weread.qq.com",
        ["Content-Length"] = "2",
    },
})
expect(redirected == "book" and redirected_code == 200,
    "redirected response was not returned")
expect(final_url == "https://cdn.example.net/book",
    "final redirect URL was wrong")
local redirected_request = requests[#requests]
expect(redirected_request.method == "GET" and redirected_request.body == nil,
    "303 redirect did not switch POST to GET")
for key in pairs(redirected_request.headers) do
    local lower = tostring(key):lower()
    expect(lower ~= "authorization" and lower ~= "cookie"
        and lower ~= "origin" and lower ~= "content-length",
        "sensitive/entity header survived a cross-origin 303: " .. lower)
end

responses[#responses + 1] = {
    body = "",
    code = 302,
    headers = { location = "/again" },
}
responses[#responses + 1] = {
    body = "",
    code = 302,
    headers = { location = "/again" },
}
ok, err = pcall(function()
    client:request_follow({ url = "https://weread.qq.com/start" }, 1)
end)
expect(not ok and tostring(err):find("Too many redirects", 1, true),
    "redirect limit was not enforced")

logs = {}
responses[#responses + 1] = {
    body = "{\"errcode\":-202,\"errmsg\":\"raw response\"}",
    code = 499,
    headers = { ["content-type"] = "application/json" },
}
ok, err = pcall(function()
    client:get_text("https://weread.qq.com/web/failing-api")
end)
expect(not ok and tostring(err):find("HTTP 499", 1, true),
    "HTTP error details were not preserved")
local raw_response_log = table.concat(logs, "\n")
expect(raw_response_log:find(
    'response_body= {"errcode":-202,"errmsg":"raw response"}',
    1,
    true
), "HTTP failure log omitted the raw response body")

local renewed_auth = {
    cookies = { wr_skey = "old-cookie" },
    wr_ticket = "old-ticket", wr_wrpa = "",
}
local renew_settings = {
    get = function(_, key, default)
        local value = renewed_auth[key]
        return value == nil and default or value
    end,
    update_auth = function(_, value)
        for key, item in pairs(value or {}) do renewed_auth[key] = item end
    end,
    merge_set_cookie = function() end,
}
local renewal_client = Client:new(renew_settings)
renewal_client.json_encode = function() return "{}" end
renewal_client.json_decode = function(_, text)
    local renew_code = tonumber(text:match('"errCode":([%-0-9]+)'))
    if text:find('"succ":1', 1, true) then return { succ = 1, errCode = renew_code } end
    if renew_code then return { succ = 0, errCode = renew_code } end
    return {}
end
responses[#responses + 1] = {
    body = '{"succ":1}', code = 200,
    headers = {
        ["set-cookie"] = "wr_skey=XXX-renewed; Path=/",
        ["x-wr-ticket"] = "renewed-ticket",
    },
}
renewal_client:renew_cookie()
expect(renewed_auth.cookies.wr_skey == "XXX-renewed"
    and renewed_auth.wr_ticket == "renewed-ticket",
    "a confirmed renewal did not stage its returned credentials")
responses[#responses + 1] = {
    body = '{"succ":0,"errCode":-2012}', code = 200,
    headers = { ["set-cookie"] = "wr_skey=XXX-rejected; Path=/" },
}
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "authentication_required"
    and renewed_auth.cookies.wr_skey == "XXX-renewed",
    "a rejected renewal persisted unconfirmed credentials")
responses[#responses + 1] = {
    body = '{"succ":0,"errCode":-12013}', code = 200, headers = {},
}
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "authentication_required",
    "the observed -12013 renewal expiry was not classified as authentication")
responses[#responses + 1] = {
    body = '{"succ":1,"errCode":-12013}', code = 200,
    headers = { ["set-cookie"] = "wr_skey=XXX-refused; Path=/" },
}
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "authentication_required"
    and renewed_auth.cookies.wr_skey == "XXX-renewed", "mixed results replaced working credentials")
responses[#responses + 1] = {
    body = '{"succ":0,"errCode":-2010}', code = 200, headers = {},
}
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "authentication_required",
    "the verified -2010 renewal expiry was not classified as authentication")
responses[#responses + 1] = { body = '{}', code = 200, headers = {} }
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "response_unrecognized",
    "an ambiguous HTTP 200 renewal response requested a new QR login")
responses[#responses + 1] = {
    body = '{"succ":0,"errCode":-100}', code = 200, headers = {},
}
ok, err = pcall(renewal_client.renew_cookie, renewal_client)
expect(not ok and renewal_client:renewal_failure_reason(err) == "response_rejected",
    "an unrelated renewal refusal requested a new QR login")

logs = {}
local gateway_settings = {
    get = function(_self, key, default)
        if key == "api_key" then return "private-api-key" end
        return default
    end,
    merge_set_cookie = function() end,
}
local gateway_client = Client:new(gateway_settings)
gateway_client.json_encode = function() return "{}" end
gateway_client.json_decode = function()
    return { errcode = -202, errmsg = "-202" }
end
responses[#responses + 1] = {
    body = '{"errcode":-202,"errmsg":"-202"}',
    code = 499,
    headers = { ["content-type"] = "application/json" },
}
ok = pcall(function()
    gateway_client:gateway("/shelf/sync", {})
end)
expect(not ok, "gateway HTTP failure was not propagated")
local gateway_failure_log = table.concat(logs, "\n")
expect(gateway_failure_log:find("api= /shelf/sync", 1, true),
    "gateway failure log omitted the logical API name")
expect(requests[#requests].diagnostic_api == nil,
    "diagnostic API metadata leaked into the HTTP request options")

logs = {}
client.json_decode = function(_self, _text)
    return { errcode = -300, errmsg = "application failure" }
end
local application_result = client:decode_http_json(
    '{"errcode":-300,"errmsg":"application failure"}',
    {
        method = "POST",
        url = "https://i.weread.qq.com/api/agent/gateway",
        code = 200,
        headers = { ["content-type"] = "application/json" },
    }
)
expect(application_result.errcode == -300,
    "application error response was not returned to the caller")
local application_error_log = table.concat(logs, "\n")
expect(application_error_log:find(
    'response_body= {"errcode":-300,"errmsg":"application failure"}',
    1,
    true
), "application failure log omitted the raw response body")

logs = {}
client.json_decode = function()
    error("invalid JSON")
end
ok, err = pcall(function()
    client:decode_http_json("<not-json>", {
        method = "GET",
        url = "https://weread.qq.com/web/invalid-json",
        code = 200,
    })
end)
expect(not ok and tostring(err):find("invalid JSON", 1, true),
    "JSON decode failure was not preserved")
local decode_failure_log = table.concat(logs, "\n")
expect(decode_failure_log:find("response_body= <not-json>", 1, true),
    "JSON decode failure log omitted the raw response body")

local shelf_client = Client:new(settings)
shelf_client.gateway = function(_self, api_name, params)
    expect(api_name == "/shelf/sync", "shelf helper used the wrong endpoint")
    expect(type(params) == "table" and next(params) == nil,
        "shelf helper unexpectedly sent parameters")
    return {
        books = { { bookId = "private-book-id", title = "Private title" } },
        archive = {},
        albums = {},
        mp = {},
    }, 200, {}
end
local shelf = shelf_client:get_shelf()
expect(#shelf.books == 1, "shelf helper did not return the response")
local success_log = table.concat(logs, "\n")
expect(success_log:find("api=/shelf/sync", 1, true),
    "shelf diagnostics omitted the endpoint")
expect(success_log:find("skill_version= test-skill", 1, true),
    "shelf diagnostics omitted the skill version")
expect(success_log:find("books= table(1)", 1, true),
    "shelf diagnostics omitted the response shape")
expect(not success_log:find("private-book-id", 1, true)
    and not success_log:find("Private title", 1, true),
    "shelf diagnostics leaked response contents")

logs = {}
shelf_client.gateway = function()
    error("HTTP 499, error_code=-202, error_message=-202")
end
ok, err = pcall(function()
    shelf_client:get_shelf()
end)
expect(not ok and tostring(err):find("error_code=-202", 1, true),
    "shelf helper did not preserve the gateway error")
local failure_log = table.concat(logs, "\n")
expect(failure_log:find("shelf sync failed", 1, true),
    "shelf failure diagnostics were not written")

local review_client = Client:new(settings)
local ok_review, data_review, err_review
ok_review, _, err_review = review_client:get_review_comments("")
expect(not ok_review and err_review == "empty review_id",
    "review comments rejected an empty review_id")

responses[#responses + 1] = {
    body = '{"reviewId":"r1","comments":[{"content":"hi"}],"commentsCount":1}',
    code = 200,
    headers = { ["content-type"] = "application/json" },
}
review_client.json_decode = function(_self, text)
    return { reviewId = "r1", comments = { { content = "hi" } }, commentsCount = 1, _raw = text }
end
local review_request_index = #requests + 1
ok_review, data_review, err_review = review_client:get_review_comments("r1", 60)
expect(ok_review and type(data_review) == "table"
    and data_review.commentsCount == 1 and err_review == nil,
    "review comments did not return parsed data")
local review_request = requests[review_request_index]
local review_url = review_request and review_request.url or ""
expect(review_url:find("/web/review/single?", 1, true)
    and review_url:find("reviewId=r1", 1, true)
    and review_url:find("commentsCount=60", 1, true)
    and review_url:find("commentsDirection=0", 1, true)
    and review_url:find("likesCount=0", 1, true)
    and review_url:find("synckey=0", 1, true),
    "review comments built the wrong URL: " .. tostring(review_url))

responses[#responses + 1] = { body = "not-json", code = 200 }
review_client.json_decode = function()
    error("invalid JSON")
end
ok_review, data_review, err_review = review_client:get_review_comments("r2")
expect(not ok_review and data_review == "not-json" and err_review == "invalid JSON",
    "review comments did not surface JSON decode failures")

responses[#responses + 1] = { body = "", code = 200 }
ok_review, _, err_review = review_client:get_review_comments("r3")
expect(not ok_review and err_review == "empty response",
    "review comments did not reject an empty body")

local download_path = os.tmpname()
os.remove(download_path)
responses[#responses + 1] = {
    body = "redirect-body-must-be-discarded",
    code = 302,
    headers = { location = "https://cdn.example.net/asset" },
}
responses[#responses + 1] = { body = "streamed-asset", code = 200 }
local saved_path, saved_bytes = client:download_to_file(
    "https://weread.qq.com/resource", download_path, { max_bytes = 1024 })
local saved_file = assert(io.open(saved_path, "rb"))
local saved_body = saved_file:read("*a")
saved_file:close()
expect(saved_body == "streamed-asset" and saved_bytes == #saved_body,
    "file download retained a redirect body or returned the wrong size")
os.remove(download_path)

responses[#responses + 1] = { body = "too-large", code = 200 }
ok = pcall(function()
    client:download_to_file(
        "https://weread.qq.com/large", download_path, { max_bytes = 2 })
end)
expect(not ok and io.open(download_path .. ".part", "rb") == nil,
    "oversized file download did not remove its partial output")

local probe_response
local probe_client = setmetatable({
    get_web_progress = function(_, book, options)
        assert(book == "book" and options.timeout[2] == 6
            and options.persist_response_cookies == false)
        return probe_response
    end,
}, { __index = Client })
probe_response = { data = { book = { bookId = "book", progress = 0 } } }
local probe_ok, probe_reason = probe_client:probe_sync("book")
expect(probe_ok and probe_reason == "verified",
    "a confirmed zero progress is a healthy service response")
probe_response = { data = { reader = { reading = {
    bookId = "book", bookProgress = 25, chapterId = "8",
} } } }
probe_ok, probe_reason = probe_client:probe_sync("book")
expect(probe_ok and probe_reason == "verified",
    "a nested production-style progress object was rejected")
probe_response = {
    data = { reader = { bookId = "book", progress = 25 } },
    status = { succ = 0, errCode = -1 },
}
probe_ok, probe_reason = probe_client:probe_sync("book")
expect(not probe_ok and probe_reason == "response_rejected",
    "a nested explicit rejection authorized a write")
probe_response = { data = { errCode = -2012, errMsg = "login expired" } }
local probe_code
probe_ok, probe_reason, probe_code = probe_client:probe_sync("book")
expect(not probe_ok and probe_reason == "authentication_required"
    and probe_code == -2012,
    "an HTTP 200 login-timeout response was reported as reachable")
local renewals = 0
probe_client.renew_cookie = function()
    renewals = renewals + 1
    probe_response = { bookId = "book", progress = 26, chapterUid = 8 }
    return { succ = 1 }
end
probe_ok, probe_reason, probe_code = probe_client:renew_probe_sync("book")
expect(probe_ok and probe_reason == "verified" and probe_code.renew_attempted
    and probe_code.auth_renewed and renewals == 1,
    "a confirmed renewal was not followed by a fresh read-only probe")
probe_response = { errCode = -2012, errMsg = "login expired" }
probe_client.renew_cookie = function()
    renewals = renewals + 1
    error("weread_renewal_failure:authentication_required, error_code=-12013")
end
probe_ok, probe_reason, probe_code = probe_client:renew_probe_sync("book")
expect(not probe_ok and probe_reason == "authentication_required"
    and probe_code.renew_attempted and not probe_code.auth_renewed
    and probe_code.renewal_failure_reason == "authentication_required"
    and renewals == 2,
    "a rejected renewal authorized the outbox")
for _, failure in ipairs({
    { "timeout", "service_unreachable" },
    { "HTTP nil, content_type=unknown, body_bytes=0", "service_unreachable" },
    { "HTTP 429, content_type=application/json, body_bytes=0", "service_busy" },
    { "HTTP 503, content_type=text/html, body_bytes=0", "service_busy" },
    { "HTTP 401, content_type=application/json, body_bytes=0", "authentication_required" },
    { "HTTP 403, content_type=application/json, body_bytes=0", "authentication_required" },
    { "weread_renewal_failure:response_unrecognized", "response_unrecognized" },
    { "weread_renewal_failure:response_rejected, error_code=-100", "response_rejected" },
}) do
    probe_client.renew_cookie = function() error(failure[1]) end
    probe_ok, probe_reason, probe_code = probe_client:renew_probe_sync("book")
    expect(not probe_ok and probe_reason == failure[2]
        and probe_code.renewal_failure_reason == failure[2],
        failure[1] .. " renewal failure was misclassified as " .. tostring(probe_reason))
end
probe_response = { errCode = -2010, errMsg = "user missing" }
probe_ok, probe_reason, probe_code = probe_client:probe_sync("book")
expect(not probe_ok and probe_reason == "authentication_required"
    and probe_code == -2010,
    "the user-missing response lost its distinct business code")
for _, invalid in ipairs({
    {}, { succ = 0, progress = 2 }, { book = { errCode = -1, progress = 2 } },
    { book = { bookId = "other", progress = 10 } }, { chapterUid = false }, "login page",
}) do
    probe_response = invalid
    expect(not probe_client:probe_sync("book"), "an unrecognized response authorized a write")
end
probe_client.get_web_progress = function() error("HTTP 401, login expired") end
probe_ok, probe_reason = probe_client:probe_sync("book")
expect(not probe_ok and probe_reason == "authentication_required",
    "an expired login was reported as a generic network failure")
probe_client.get_web_progress = function() error("HTTP 503") end
probe_ok, probe_reason = probe_client:probe_sync("book")
expect(not probe_ok and probe_reason == "service_busy",
    "a 5xx service response was mislabeled as a lost network")

-- Preserve the actual status for read-report delivery decisions. A decoded
-- refusal and an unreadable error page must never resemble a success receipt.
local report_client = setmetatable({ json_encode = function() return "{}" end }, { __index = Client })
for _, refusal_code in ipairs({ 400, 401, 403, 422, 429 }) do
    report_client.request = function() return "fixture", refusal_code, {} end
    report_client.json_decode = function() return { errCode = -100, succ = 0 } end
    local refusal, status = report_client:report_read({})
    expect(status == refusal_code and refusal.succ == 0, "read refusal lost HTTP status " .. refusal_code)
end
report_client.json_decode = function() error("undecodable") end
local invalid_body, failure_status = report_client:report_read({})
expect(invalid_body == nil and failure_status == 429, "unreadable HTTP failure lost its status")
for _, case in ipairs({
    { { ["Retry-After"] = " 83 " }, 83 },
    { { date = "Thu, 29 Feb 2024 23:59:50 GMT",
        ["retry-after"] = { "Fri, 01 Mar 2024 00:00:10 GMT" } }, 20 },
    { { ["retry-after"] = "invalid" }, nil },
}) do
    report_client.request = function() return "fixture", 429, case[1] end
    local _, status, _, delay = report_client:report_read({})
    expect(status == 429 and delay == case[2], "reading endpoint lost its Retry-After")
end

-- Annotation write endpoints must distinguish expired auth and rate limiting
-- from generic business rejections.
package.preload["mime"] = function()
    return { b64 = function(v) return tostring(v or "") end }
end
local ann_client = setmetatable({
    json_encode = function() return "{}" end,
    json_decode = function(_, raw)
        if raw == "auth-2012" then return { errCode = -2012 } end
        if raw == "rejected" then return { errCode = -100 } end
        if raw == "ok" then return { bookmarkId = "bm-99" } end
        error("bad json")
    end,
}, { __index = Client })
local ann_payload = { bookId = "b", chapterUid = 1, chapterIdx = 1, bookVersion = 1, range = "0-5", markText = "hi" }
ann_client.request = function() return "{}", 401, {} end
local bm_id, bm_reason = ann_client:add_bookmark(ann_payload)
expect(bm_id == nil and bm_reason == "authentication_required", "HTTP 401 bookmark was not classified as auth")
ann_client.request = function() return "{}", 429, {} end
bm_id, bm_reason = ann_client:add_bookmark(ann_payload)
expect(bm_id == nil and bm_reason == "service_busy", "HTTP 429 bookmark was not classified as service_busy")
ann_client.request = function() return "auth-2012", 200, {} end
bm_id, bm_reason = ann_client:add_bookmark(ann_payload)
expect(bm_id == nil and bm_reason == "authentication_required", "-2012 bookmark was not classified as auth")
ann_client.request = function() return "rejected", 200, {} end
bm_id, bm_reason = ann_client:add_bookmark(ann_payload)
expect(bm_id == nil and bm_reason == "rejected", "non-auth errCode bookmark was not classified as rejected")
ann_client.request = function() return "ok", 200, {} end
bm_id, bm_reason = ann_client:add_bookmark(ann_payload)
expect(bm_id == "bm-99" and bm_reason == nil, "valid bookmark response did not return bookmarkId")

print(("client_spec: %d checks"):format(checks))
