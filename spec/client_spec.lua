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
        warn = function(...) capture("warn", ...) end,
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
            local fixture_url = options.url:match("^http://127%.0%.0%.1:8765/__proxy%?url=(.+)$")
            if fixture_url then
                options.url = fixture_url:gsub("%%(%x%x)", function(hex)
                    return string.char(tonumber(hex, 16))
                end)
            end
            requests[#requests + 1] = options
            local response = table.remove(responses, 1)
            if response.raise then error(response.raise) end
            if response.chunks then
                response.sink_calls = 0
                for _, chunk in ipairs(response.chunks) do
                    response.sink_calls = response.sink_calls + 1
                    local accepted, sink_err = options.sink(chunk)
                    if not accepted then return nil, sink_err end
                end
                options.sink(nil)
            elseif options.sink then
                options.sink(response.body or "")
            end
            return 1, response.code, response.headers or {}, response.status
        end,
    }
end
package.preload["weread.lib.protocol"] = function()
    return {
        utf8_substr = dofile('weread/lib/protocol.lua').utf8_substr,
        USER_AGENT = "WeRead client spec",
        SKILL_VERSION = "test-skill",
        reader_url = function(id) return "https://weread.qq.com/web/reader/"..tostring(id) end,
        urlencode = function(value)
            return tostring(value):gsub("([^%w%-_%.~])", function(ch)
                return string.format("%%%02X", ch:byte())
            end)
        end,
    }
end

local Client = require("weread.lib.client")
local merged_cookies = {}
-- Exercise the legacy wire contracts only through the isolated fixture.
local settings = {
    mock_endpoint = "http://127.0.0.1:8765",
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
expect(requests[1].headers.Cookie == nil, "mock received a WeRead cookie")
expect(timeout_calls[1][1] == 3 and timeout_calls[1][2] == 7,
    "request timeout was not applied")
expect(reset_count == 1, "timeout was not reset after successful request")
expect(#merged_cookies == 0, "mock response changed WeRead cookies")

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

logs = {}
local gateway_settings = {
    mock_endpoint = settings.mock_endpoint,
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
local review_gateway
review_client.gateway = function(_self, api_name, params)
    review_gateway = { name = api_name, params = params }
    return { reviews = {} }
end
review_client:get_book_reviews("42", 3, 20, 7, 123)
expect(review_gateway.name == "/review/list" and review_gateway.params.bookId == "42"
    and review_gateway.params.reviewListType == 3 and review_gateway.params.count == 20
    and review_gateway.params.maxIdx == 7 and review_gateway.params.synckey == 123,
    "book review pagination did not forward both cursors")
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

local public_client = Client:new(settings)
public_client.json_decode = function(_self, text) return { payload = text } end
local encoded_public
public_client.json_encode=function(_self,value) encoded_public=value;return '{"bookIds":["900001"]}' end
responses[#responses+1]={body='public-metadata',code=200,headers={['set-cookie']='ignored=value'}}
local public_cookie_count=#merged_cookies
expect(public_client:get_public_book_metadata('900001').payload=='public-metadata','public metadata response not decoded')
local public_metadata_request=requests[#requests]
expect(public_metadata_request.url=='https://weread.qq.com/web/book/publicinfos' and public_metadata_request.method=='POST'
    and encoded_public.bookIds[1]=='900001' and #encoded_public.bookIds==1
    and not public_metadata_request.headers.Cookie and not public_metadata_request.headers.Authorization
    and #merged_cookies==public_cookie_count,'public metadata request leaked credentials or changed target')
local public_before=#requests
for _,id in ipairs({'0','CB_bad','1&bad',false,string.rep('9',21)}) do
    expect(not pcall(public_client.get_public_book_metadata,public_client,id),'invalid public metadata identity accepted')
end
expect(#requests==public_before,'invalid public metadata sent HTTP')
responses[#responses+1]={code=200,chunks={string.rep('x',1024*1024),'overflow','unread'}}
local limited=responses[#responses]
expect(not pcall(public_client.get_public_book_metadata,public_client,'900001') and limited.sink_calls==2,
    'public metadata response limit did not stop the sink')
logs={};responses[#responses+1]={body='private-public-metadata-body',code=429}
local meta_ok,meta_error=pcall(public_client.get_public_book_metadata,public_client,'900001')
expect(not meta_ok and meta_error=='book_metadata/rate_limited' and not table.concat(logs,'\n'):find('private-',1,true),
    'public metadata failure exposed response contents')
responses[#responses + 1] = { body = "categories", code = 200 }
expect(public_client:get_store_categories().payload == "categories", "categories JSON not decoded")
local public_request = requests[#requests]
expect(public_request.url == "https://weread.qq.com/web/categories?rank=1&synckey=0"
    and public_request.headers.Cookie == nil and public_request.headers.Authorization == nil,
    "public category request attached authentication or changed endpoint")
expect(public_request.redirect==false and timeout_calls[#timeout_calls][2]==15,'public categories changed redirect/timeout bounds')
responses[#responses+1]={body=string.rep('x',4*1024*1024+1),code=200}
expect(not pcall(public_client.get_store_categories,public_client),'oversized categories were decoded')
responses[#responses+1]={body='private response sentinel',code=429}
local category_ok,category_error=pcall(public_client.get_store_categories,public_client)
expect(not category_ok and category_error=='category_catalog/unavailable','category error exposed response body')
responses[#responses + 1] = { body = "rank-books", code = 200 }
expect(public_client:get_category_books("rising", 20, true).payload == "rank-books",
    "rank books JSON not decoded")
public_request = requests[#requests]
expect(public_request.url == "https://weread.qq.com/web/bookListInCategory/rising?rank=1&maxIndex=20"
    and public_request.headers.Cookie == nil, "rank cursor or authentication incorrect")
responses[#responses + 1] = { body = "category-books", code = 200 }
public_client:get_category_books("100000", 0, false)
expect(requests[#requests].url:find("rank=0&maxIndex=0", 1, true), "category request used ranking flag")
local before_category_cookies=#merged_cookies
responses[#responses+1]={body='category-books',code=200,headers={['set-cookie']='wr_skey=XXX-category-cookie'}}
public_client:get_category_books('100000',0,false)
expect(#merged_cookies==before_category_cookies,'anonymous book list changed login cookies')
local large_category={code=200,chunks={string.rep('x',4*1024*1024),'overflow','must-not-read'}}
responses[#responses+1]=large_category
local book_list_ok,book_list_error=pcall(public_client.get_category_books,public_client,'100000',0,false)
expect(not book_list_ok and book_list_error=='category_books/unavailable' and large_category.sink_calls==2,
    'category response limit did not stop the receiving sink')
logs={}
responses[#responses+1]={body='private-category-body',code=429,headers={location='private-category-location'}}
book_list_ok,book_list_error=pcall(public_client.get_category_books,public_client,'100000',0,false)
expect(not book_list_ok and book_list_error=='discovery/rate_limited' and not table.concat(logs,'\n'):find('private-',1,true),
    'category failure exposed the response or location')
local before_invalid = #requests
expect(not pcall(public_client.get_category_books, public_client, "../../bad", 0), "invalid category path accepted")
expect(not pcall(public_client.get_category_books, public_client, "rising", -1), "negative cursor accepted")
expect(not pcall(public_client.get_category_books, public_client, "rising", math.huge), "infinite cursor accepted")
expect(not pcall(public_client.get_category_books, public_client, "rising", 0.5), "fractional cursor accepted")
expect(#requests == before_invalid, "invalid category inputs sent HTTP")
responses[#responses+1]={body='public-search',code=200,headers={['set-cookie']='wr_skey=XXX-public-cookie'}}
local before_public_cookies=#merged_cookies
expect(public_client:get_public_book_search('book &',20).payload=='public-search','public search JSON not decoded')
public_request=requests[#requests]
expect(public_request.url=='https://weread.qq.com/web/search/global?count=20&keyword=book%20%26&maxIdx=20'
    and public_request.headers.Cookie==nil and public_request.headers.Authorization==nil
    and #merged_cookies==before_public_cookies,'public search leaked or saved credentials')
local before_public_invalid=#requests
for _,input in ipairs({{'',0},{'bad\nquery',0},{string.char(255),0},{'valid',-1},{'valid',math.huge},{'valid',.5},{'valid','invalid'}}) do
    expect(not pcall(public_client.get_public_book_search,public_client,input[1],input[2]),'invalid public search accepted')
end
expect(#requests==before_public_invalid,'invalid public search sent HTTP')
logs={};responses[#responses+1]={body='private-public-search-body',code=429}
local public_ok,public_error=pcall(public_client.get_public_book_search,public_client,'word',0)
expect(not public_ok and public_error=='discovery/rate_limited' and not table.concat(logs,'\n'):find('private-',1,true),
    'public search failure leaked response')
logs = {}
responses[#responses + 1] = { body = "private-response-token", code = 401, headers = { location = "private-location" } }
client:request({ url = "https://i.weread.qq.com/login?private-session", skip_cookie = true,
    sensitive = true, diagnostic_api = "native_login" })
expect(requests[#requests].sensitive == nil, "sensitivity flag leaked into HTTP library options")
local sensitive_log = table.concat(logs, "\n")
expect(sensitive_log:find("native_login", 1, true) and sensitive_log:find("401", 1, true), "redacted diagnostic omitted stage/status")
expect(not sensitive_log:find("private-", 1, true), "sensitive HTTP response, URL or headers were logged")
responses[#responses + 1] = { raise = "private-transport-token-url" }
ok, err = pcall(client.request, client, { url = "https://i.weread.qq.com/login?private-session", skip_cookie = true,
    sensitive = true, diagnostic_api = "native_login" })
expect(not ok and not tostring(err):find("private-", 1, true), "sensitive transport exception was exposed")
expect(not table.concat(logs, "\n"):find("private-", 1, true), "sensitive transport details were logged")
responses[#responses + 1] = { code = "private-status", body = "private-response" }
client:request({ url = "https://i.weread.qq.com/login?private-session", sensitive = true, diagnostic_api = "native_login" })
expect(not table.concat(logs, "\n"):find("private-", 1, true), "unavailable sensitive response leaked diagnostics")
logs = {}
client.json_decode = function() error("private-parser-body") end
ok, err = pcall(client.decode_http_json, client, "private-malformed-payload", {
    sensitive = true, url = "https://weread.qq.com/?private-session", api_name = "qr_login", code = 200 })
expect(not ok and not tostring(err):find("private-", 1, true), "sensitive JSON exception leaked body")
client.json_decode = function() return { errcode = 123, accessToken = "private-token" } end
client:decode_http_json("private-error-body", { sensitive = true, api_name = "qr_login", code = 200 })
expect(not table.concat(logs, "\n"):find("private-", 1, true), "sensitive JSON error diagnostics leaked credentials")
local array_mt = {}
local function array(items) return setmetatable(items or {},array_mt) end
local web_data={books=array{{bookId="900001",title="Synthetic"}},archive=array{{bookIds=array()}}}
client.json_decode=function(_self,value)
    if value=="[]" then return array() end
    if value=="broken" then error("private-shelf-body") end
    return web_data
end
local cookie_count=#merged_cookies
responses[#responses+1]={code=200,body="shelf",headers={["set-cookie"]="ignored=value"}}
expect(client:get_web_shelf({wr_skey="XXX-cookie-value"})==web_data,"Web shelf payload")
local web_request=requests[#requests]
expect(web_request.url=="https://weread.qq.com/web/shelf/sync" and web_request.method=="GET"
    and web_request.headers.Cookie==nil and #merged_cookies==cookie_count,
    "Web shelf changed account cookies or request contract")
expect(web_request.create==nil,"an HTTPS fixture URL changed the mock socket factory")
for _,web_code in ipairs({302,401,403,503}) do
    responses[#responses+1]={code=web_code,body="private-shelf-response"}
    ok,err=pcall(client.get_web_shelf,client,{})
    expect(not ok and err=="shelf_source/web_unavailable","Web shelf HTTP failure exposed private data")
end
responses[#responses+1]={code=429,body='private-limited-shelf'}
ok,err=pcall(client.get_web_shelf,client,{})
expect(not ok and err=='shelf_source/rate_limited','Web shelf hid the HTTP 429 signal')
responses[#responses+1]={code=429,body='private-limited-shelf'}
ok,err=pcall(gateway_client.get_gateway_shelf,gateway_client)
expect(not ok and err=='shelf_source/rate_limited','Skill shelf hid the HTTP 429 signal')
responses[#responses+1]={code=200,body=string.rep("x",4*1024*1024+1)}
expect(not pcall(client.get_web_shelf,client,{}),"oversized shelf was accepted")
responses[#responses+1]={code=200,body="broken"}
ok,err=pcall(client.get_web_shelf,client,{})
expect(not ok and err=="sensitive_json_invalid","Web shelf parser leaked private input")
for _,data in ipairs({{books=array(),errcode=1},{books=array(),succ=false},{books={}},
    {books=array(),archive={}},{books=array(),archive=array{{bookIds={}}}}}) do
    web_data=data
    responses[#responses+1]={code=200,body="shelf"}
    expect(not pcall(client.get_web_shelf,client,{}),"rejected API or empty object was accepted as a shelf")
end
expect(not table.concat(logs,"\n"):find("private-",1,true),"Web shelf failure logged private payload")
local display_data={book={bookId="900001",progress=37.8}}
client.json_decode=function() return display_data end
responses[#responses+1]={code=200,body="progress",headers={["set-cookie"]="ignored=value"}}
expect(client:get_shelf_display_progress("900001",{kind="web",cookies={wr_skey="XXX-display-snapshot"}})==display_data,
    "Web display progress response")
local display_request=requests[#requests]
expect(display_request.method=="GET" and display_request.url=="https://weread.qq.com/web/book/getProgress?bookId=900001"
    and display_request.headers.Cookie==nil and display_request.headers.Authorization==nil,
    "mock display read sent credentials or changed the route")
expect(#merged_cookies==cookie_count,"display read changed live credentials")
local encoded_display
client.json_encode=function(_self,data) encoded_display=data return "{}" end
responses[#responses+1]={code=200,body="progress"}
client:get_shelf_display_progress("900001",{kind="gateway",api_key="captured-display-key"})
display_request=requests[#requests]
expect(display_request.method=="POST" and display_request.headers.Authorization==nil
    and display_request.headers.Cookie==nil and encoded_display.api_name=="/book/getprogress"
    and encoded_display.bookId=="900001" and encoded_display.skill_version=="test-skill","captured gateway contract")
for _,bad_id in ipairs({"900001&other=value","MP_WXS_test",0,false}) do
    local before=#requests
    expect(not pcall(client.get_shelf_display_progress,client,bad_id,{kind="web",cookies={}}) and #requests==before,
        "invalid display identity sent HTTP")
end
for _,response in ipairs({{code=302,body="private-progress"},{code=401,body="private-progress"},
    {code=429,body="private-progress"},{code=200,body=string.rep("x",65537)},{raise="private-transport-response"}}) do
    responses[#responses+1]=response
    ok,err=pcall(client.get_shelf_display_progress,client,"900001",{kind="web",cookies={}})
    expect(not ok and not tostring(err):find("private-",1,true),"display failure leaked response or exceeded bounds")
end
expect(not table.concat(logs,"\n"):find("private-",1,true),"display request logged raw position or private diagnostics")
responses[#responses+1]={code=401,body='private-progress'}
ok,err=pcall(client.get_shelf_display_progress,client,'900001',{kind='web',cookies={}})
expect(not ok and err=='display_progress/login','Web HTTP 401 did not preserve a bounded login reason')
responses[#responses+1]={code=401,body='private-progress'}
ok,err=pcall(client.get_shelf_display_progress,client,'900001',{kind='gateway',api_key='captured-display-key'})
expect(not ok and err=='display_progress/unavailable','gateway failure could trigger Web renewal')
responses[#responses+1]={code=401,body=string.rep('x',65537)}
ok,err=pcall(client.get_shelf_display_progress,client,'900001',{kind='web',cookies={}})
expect(not ok and err=='display_progress/unavailable','oversized reply could trigger credential maintenance')
responses[#responses+1]={code=401,body='private-progress'}
local data,kind=client:get_progress_snapshot('900001',{kind='web',cookies={}},{classify_auth=true})
expect(not data and kind=='web_expired','preflight lost the confirmed numeric HTTP 401')
responses[#responses+1]={code=200,body='progress'}
client:get_progress_snapshot('900001',{kind='web',cookies={}},{classify_auth=true,fresh=true})
expect(requests[#requests].url:match('bookId=900001&_=%d+$'),'synchronization lost its cache-busting query')
for _,response in ipairs({{code=408},{code=500},{code=502},{code=503},{code=504},
    {status='timeout'},{status='closed'},{status='connection refused'}}) do
    responses[#responses+1]=response
    local value,failure=client:get_progress_snapshot('900001',{kind='web',cookies={}},{classify_temporary=true})
    expect(value==nil and failure=='temporary','transient progress failure was not classified')
end
for _,response in ipairs({{code=400},{code=403},{code=429},{status='certificate verify failed'},
    {code=503,body=string.rep('x',65537)},{raise='private-transport-response'}}) do
    responses[#responses+1]=response
    expect(not pcall(client.get_progress_snapshot,client,'900001',{kind='web',cookies={}},{classify_temporary=true}),
        'unsafe or unclassified response was marked retryable')
end
for _i,response in ipairs({{code=403,body='private-progress'},{code=429,body='private-progress'},
    {code=401,body=string.rep('x',65537)},{raise='web_expired'}}) do
    responses[#responses+1]=response
    local called,value,classified=pcall(client.get_progress_snapshot,client,'900001',{kind='web',cookies={}},{classify_auth=true})
    expect(not called and classified==nil and not tostring(value):find('private-',1,true),'non-401 or transport text forged preflight recovery')
end
display_data.book.bookId='CB_SyntheticAlpha'
responses[#responses+1]={code=200,body='progress'}
expect(client:get_shelf_display_progress('CB_SyntheticAlpha',{kind='web',cookies={wr_skey='XXX-display-snapshot'}})==display_data,
    'verified CB display GET was rejected')
display_request=requests[#requests]
expect(display_request.method=='GET' and display_request.url=='https://weread.qq.com/web/book/getProgress?bookId=CB_SyntheticAlpha'
    and display_request.headers.Authorization==nil and display_request.headers.Cookie==nil,
    'CB display used another route or native authorization')
local before_cb=#requests
expect(not pcall(client.get_shelf_display_progress,client,'CB_SyntheticAlpha',{kind='gateway',api_key='captured-display-key'})
    and #requests==before_cb,'unverified CB gateway request was sent')
expect(not pcall(client.get_progress_snapshot,client,'CB_SyntheticAlpha',{kind='web',cookies={}},{fresh=true,classify_auth=true})
    and #requests==before_cb,'display-only CB acceptance expanded synchronization preflight')
expect(not pcall(client.get_display_book_metadata,client,'CB_SyntheticAlpha',{kind='gateway',api_key='captured-display-key'})
    and #requests==before_cb,'CB metadata expanded an unverified gateway route')
for _i,id in ipairs({'CB_','CB_'..string.rep('A',65),'CB_a/b','CB_a?bookId=900001','CB_a_b','CB_a-b'}) do
    expect(not pcall(client.get_shelf_display_progress,client,id,{kind='web',cookies={}})
        and #requests==before_cb,'invalid CB identity reached transport')
end
local metadata_response={bookId="900001",title="Synthetic metadata",intro="<p>Synthetic introduction</p>",
    publisher="Synthetic publisher",bookVersion=99,progress=99,psvts="private-clock"}
local metadata_state='{"reader":{"bookInfo":{"bookId":"900001","title":"Synthetic"}}}'
client.json_decode=function(_self,value)
    if value==metadata_state then return {reader={bookInfo=metadata_response}} end
    if value=="broken" then error("private-metadata-json") end
    return metadata_response
end
responses[#responses+1]={code=200,body="<script>window.__INITIAL_STATE__="..metadata_state..";(function(){})();</script>",
    headers={["set-cookie"]="ignored=value"}}
local metadata=client:get_display_book_metadata("900001",{kind="web",cookies={wr_skey="XXX-metadata-snapshot"}})
local metadata_request=requests[#requests]
expect(metadata.publisher=="Synthetic publisher" and metadata.bookVersion==nil and metadata.progress==nil and metadata.psvts==nil,
    "Web metadata escaped display projection")
expect(metadata_request.method=="GET" and metadata_request.url=="https://weread.qq.com/web/reader/900001"
    and metadata_request.headers.Cookie==nil and #merged_cookies==cookie_count,
    "Web metadata changed credentials or route")
responses[#responses+1]={code=200,body="metadata"}
metadata=client:get_display_book_metadata("900001",{kind="gateway",api_key="captured-metadata-key"})
metadata_request=requests[#requests]
expect(encoded_display.api_name=="/book/info" and metadata_request.headers.Authorization==nil
    and metadata_request.headers.Cookie==nil and metadata.title=="Synthetic metadata","captured metadata gateway contract")
metadata_response.bookId='CB_SyntheticMetadata'
responses[#responses+1]={code=200,body='<script>window.__INITIAL_STATE__='..metadata_state..';(function(){})();</script>'}
metadata=client:get_display_book_metadata('CB_SyntheticMetadata',{kind='web',cookies={wr_skey='XXX-cb-metadata'}})
metadata_request=requests[#requests]
expect(metadata.bookId=='CB_SyntheticMetadata' and metadata.bookVersion==nil and metadata.progress==nil,
    'CB Web metadata escaped its display projection')
expect(metadata_request.method=='GET' and metadata_request.url=='https://weread.qq.com/web/reader/CB_SyntheticMetadata'
    and metadata_request.headers.Cookie==nil and metadata_request.headers.Authorization==nil,
    'CB Web metadata changed route or mixed authorization')
metadata_response.bookId='900001'
for _,case in ipairs({{kind='web',code=401,expected='book_metadata/web_expired'},
    {kind='gateway',code=401,expected='book_metadata/unavailable'},
    {kind='web',code=429,expected='book_metadata/rate_limited'},
    {kind='gateway',code=429,expected='book_metadata/rate_limited'},
    {kind='web',code=401,body=string.rep('x',4*1024*1024+1),expected='book_metadata/unavailable'}}) do
    responses[#responses+1]={code=case.code,body=case.body or 'private-metadata'}
    local captured=case.kind=='web' and {kind='web',cookies={}} or {kind='gateway',api_key='synthetic-key'}
    local success,reason=pcall(client.get_display_book_metadata,client,'900001',captured)
    expect(not success and reason==case.expected,'metadata classified a non-Web or oversized failure as expired')
end
for _,response in ipairs({{code=302,body="private-metadata"},{code=403,body="private-metadata"},
    {code=200,body=string.rep("x",4*1024*1024+1)},{code=200,body="no initial state"},{raise="private-metadata-transport"}}) do
    responses[#responses+1]=response
    ok,err=pcall(client.get_display_book_metadata,client,"900001",{kind="web",cookies={}})
    expect(not ok and not tostring(err):find("private-",1,true),"metadata failure leaked body or exceeded bounds")
end
expect(not table.concat(logs,"\n"):find("private-",1,true),"metadata response entered diagnostics")
responses[#responses+1]={code=200,body="discovery",headers={["set-cookie"]="ignored=value"}}
client:get_gateway_discovery("similar",{book_id="900001",cursor=20,session_id="synthetic-session"},"captured-discovery-key")
local discovery_request=requests[#requests]
expect(encoded_display.api_name=="/book/similar" and encoded_display.bookId=="900001" and encoded_display.maxIdx==20
    and encoded_display.count==20 and encoded_display.sessionId=="synthetic-session","gateway discovery payload")
expect(discovery_request.headers.Authorization==nil and discovery_request.headers.Cookie==nil
    and #merged_cookies==cookie_count,"gateway discovery isolates credentials and ignores Set-Cookie")
responses[#responses+1]={code=200,body="discovery",headers={["set-cookie"]="ignored=value"}}
client:get_gateway_book_reviews('900001',3,20,123,'captured-review-key')
local gateway_review_request=requests[#requests]
expect(encoded_display.api_name=='/review/list' and encoded_display.bookId=='900001'
    and encoded_display.reviewListType==3 and encoded_display.count==20 and encoded_display.maxIdx==20
    and encoded_display.synckey==123 and gateway_review_request.headers.Authorization==nil
    and gateway_review_request.headers.Cookie==nil and #merged_cookies==cookie_count, 'gateway review transport changed')
for _,bad in ipairs({{code=401,body='private-review'},{code=429,body='private-review'},
    {code=200,body=string.rep('x',4*1024*1024+1)},{raise='private-review-transport'}}) do
    responses[#responses+1]=bad
    ok,err=pcall(client.get_gateway_book_reviews,client,'900001',1,nil,nil,'captured-review-key')
    expect(not ok and not tostring(err):find('private-',1,true), 'gateway review failure leaked response')
end
expect(not table.concat(logs,'\n'):find('private-review',1,true), 'gateway review logged private response')
for _,response in ipairs({{code=302,body="private-discovery"},{code=401,body="private-discovery"},
    {code=429,body="private-discovery"},{code=200,body=string.rep("x",4*1024*1024+1)},
    {code=200,body="broken"},{raise="private-discovery-transport"}}) do
    responses[#responses+1]=response
    ok,err=pcall(client.get_gateway_discovery,client,"recommend",{},"captured-discovery-key")
    expect(not ok and not tostring(err):find("private-",1,true),"gateway discovery must redact and bound failures")
end
expect(not table.concat(logs,"\n"):find("private-",1,true),"gateway discovery logged response or credentials")
for _,item in ipairs({
    {response={code=401,body='private-response'},reason='discovery/gateway_recoverable'},
    {response={code=403,body='private-response'},reason='discovery/gateway_recoverable'},
    {response={code=503,body='private-response'},reason='discovery/gateway_recoverable'},
    {response={raise='private-transport'},reason='discovery/gateway_recoverable'},
    {response={code=429,body='private-response'},reason='discovery/rate_limited'},
    {response={code=302,body='private-response'},reason='discovery/gateway_unavailable'},
    {response={code=200,body=string.rep('x',4*1024*1024+1)},reason='discovery/gateway_unavailable'},
}) do
    responses[#responses+1]=item.response
    ok,err=pcall(client.get_gateway_discovery,client,'search',{keyword='term'},'captured-discovery-key')
    expect(not ok and err==item.reason,'gateway failure was not safely classified')
end
expect(not table.concat(logs,'\n'):find('private-',1,true),'gateway failure classification exposed private data')
responses[#responses+1]={code=200,body="statistics",headers={["set-cookie"]="ignored=value"}}
client:get_gateway_read_stats("monthly",1706716800,"captured-statistics-key")
local statistics_request=requests[#requests]
expect(encoded_display.api_name=="/readdata/detail" and encoded_display.mode=="monthly" and encoded_display.baseTime==1706716800
    and statistics_request.headers.Authorization==nil and statistics_request.headers.Cookie==nil
    and #merged_cookies==cookie_count,"isolated captured statistics gateway payload")
for _,response in ipairs({{code=429,body="private-statistics"},{code=302,body="private-statistics"},
    {code=200,body=string.rep("x",4*1024*1024+1)},{code=200,body="broken"},{raise="private-statistics-transport"}}) do
    responses[#responses+1]=response
    ok,err=pcall(client.get_gateway_read_stats,client,"monthly",0,"captured-statistics-key")
    expect(not ok and not tostring(err):find("private-",1,true),"statistics gateway leaked/accepted oversized or failed response")
end
expect(not table.concat(logs,"\n"):find("private-",1,true),"statistics gateway logged private response")
logs={}
client.json_decode=function() return {errCode=-2041,errMsg='private-MP-message',info='private-MP-info'} end
responses[#responses+1]={code=200,body='private-MP-catalog'}
local mp_data,mp_code=client:get_mp_articles('MP_WXS_900001',0,100,'synthetic-MP-ticket')
expect(not mp_data and mp_code==-2041,'MP business verification code was lost')
expect(not table.concat(logs,'\n'):find('private-',1,true),'MP business error exposed response fields')
for _,method in ipairs({'get_mp_articles','get_mp_content'}) do
    responses[#responses+1]={code=403,body='private-MP-body',headers={['set-cookie']='private-MP-cookie'}}
    ok,err=pcall(client[method],client,'MP_WXS_900001')
    expect(not ok and err=='mp_read/unavailable','MP HTTP error exposed raw body')
end
client.json_decode=function() error('private-MP-parser') end
responses[#responses+1]={code=200,body='private-MP-malformed'}
ok,err=pcall(client.get_mp_articles,client,'MP_WXS_900001',0,100)
expect(not ok and err=='sensitive_json_invalid','MP JSON error exposed parser input')
expect(not table.concat(logs,'\n'):find('private-',1,true),'MP catalog/content diagnostics leaked details')

logs={}
responses[#responses+1]={code=403,body='private-renewal-body',headers={['set-cookie']='private-renewal-cookie'}}
ok,err=pcall(client.renew_cookie,client)
expect(not ok and err=='sensitive_http_unavailable','Web renewal HTTP error exposed credentials')
responses[#responses+1]={code=200,body='private-renewal-parser-input'}
ok,err=pcall(client.renew_cookie,client)
expect(not ok and err=='sensitive_json_invalid','Web renewal JSON error exposed input')
expect(not table.concat(logs,'\n'):find('private-',1,true),'Web renewal diagnostics exposed fields')

logs={}
for _,reader_code in ipairs({302,403}) do
    responses[#responses+1]={code=reader_code,body='private-reader-body',headers={['set-cookie']='private-reader-cookie'}}
    ok,err=pcall(client.get_text,client,'https://weread.qq.com/web/reader/synthetic',
        {sensitive=true,diagnostic_api='reader_context'})
    expect(not ok and err=='sensitive_http_unavailable','sensitive Reader HTTP error exposed body')
end
expect(not table.concat(logs,'\n'):find('private-',1,true),'Reader diagnostics exposed private body')
responses[#responses+1]={code=429,body='private-rate-limit-body'}
ok,err=pcall(client.get_text,client,'https://weread.qq.com/web/reader/synthetic',
    {sensitive=true,diagnostic_api='reader_context',rate_limit_signal=true})
expect(not ok and err=='download_read/rate_limited','reader rate limit was not signaled safely')
responses[#responses+1]={code=429,body='private-rate-limit-body'}
ok,err=pcall(client.get_text,client,'https://weread.qq.com/web/reader/synthetic',
    {sensitive=true,diagnostic_api='reader_context'})
expect(not ok and err=='sensitive_http_unavailable','rate-limit signaling escaped its explicit scope')
for _,signal in ipairs({true,false}) do
    responses[#responses+1]={code=429,body='private-rate-limit-body'}
    ok,err=pcall(client.post_json,client,'https://weread.qq.com/web/book/chapterInfos',{},
        {sensitive=true,diagnostic_api='chapter_catalog',rate_limit_signal=signal})
    expect(not ok and err==(signal and 'download_read/rate_limited' or 'sensitive_http_unavailable'),
        'catalog rate-limit signal did not respect its explicit scope')
end
expect(not table.concat(logs,'\n'):find('private-',1,true),'rate-limit diagnostics exposed private body')

logs={}
responses[#responses+1]={code=403,body='private-position-upload'}
ok,err=pcall(client.report_read,client,{},nil,{sensitive=true})
expect(not ok and err=='sensitive_http_unavailable','position upload exposed private HTTP body')
responses[#responses+1]={code=200,body='private-position-readback'}
ok,err=pcall(client.get_web_progress,client,'900001',{sensitive=true})
expect(not ok and err=='sensitive_json_invalid','position readback exposed private parser input')
expect(not table.concat(logs,'\n'):find('private-',1,true),'position diagnostics exposed private payload')

responses[#responses+1]={code=200,chunks={'\0abc','def\255'}}
local binary, binary_code=client:get_binary('https://cdn.example/cover',{max_bytes=8,skip_cookie=true})
expect(binary=='\0abcdef\255' and binary_code==200,'bounded binary response changed bytes at exact limit')
expect(requests[#requests].max_bytes==nil,'private binary limit leaked into HTTP transport options')
local overflow={code=200,chunks={'1234','56789','must-not-read'}}
responses[#responses+1]=overflow
ok,err=pcall(client.get_binary,client,'https://cdn.example/cover',{max_bytes=8})
expect(not ok and err=='binary response exceeds size limit' and overflow.sink_calls==2,
    'chunked binary overflow was retained or transport did not stop immediately')
responses[#responses+1]={code=302,chunks={'redirect'},headers={Location='https://other.example/cover'}}
responses[#responses+1]={code=200,chunks={'12345678'}}
local redirects=0
binary=client:get_binary('https://cdn.example/cover',{max_bytes=8,on_redirect=function() redirects=redirects+1 end})
expect(binary=='12345678' and redirects==1,'redirect body contaminated final bounded bytes or callback was lost')
local before_binary_invalid=#requests
for _,limit in ipairs({0,-1,1.5,math.huge,0/0,'invalid'}) do
    ok=pcall(client.get_binary,client,'https://cdn.example/cover',{max_bytes=limit})
    expect(not ok and #requests==before_binary_invalid,'invalid binary limit opened the network')
end
responses[#responses+1]={code=200,body='legacy binary'}
expect(client:get_binary('https://cdn.example/cover')=='legacy binary','unbounded legacy binary call changed')

local Policy = require("weread.lib.service_policy")
local fixture_key = "wrk-xxxxxxxx-fixture"
local production = Client:new({
    get = function(_self, name)
        expect(name == "api_key", "protected request accessed legacy credential storage")
        return fixture_key
    end,
    merge_set_cookie = function() error("protected request persisted a server cookie") end,
})
local function blocked(options, request)
    local before, timeouts = #requests, #timeout_calls
    local allowed, reason = pcall(request or production.request, production, options)
    expect(not allowed and reason == Policy.BLOCKED and #requests == before and #timeout_calls == timeouts,
        "blocked request reached transport or changed its timeout")
end
for _, url in ipairs({
    "https://open.weixin.qq.com/connect/qrconnect",
    "https://long.open.weixin.qq.com/connect/l/qrconnect",
    "https://i.weread.qq.com/login/renewal",
    "https://i.weread.qq.com/book/batchUploadProgress",
    "https://weread.qq.com/web/login/renewal",
    "https://weread.qq.com/web/book/read",
    "https://weread.qq.com/web/shelf/sync",
    "https://cos.example.net/book",
    Policy.GATEWAY_URL .. "?extra=1",
    Policy.GATEWAY_URL .. "/",
    "http://i.weread.qq.com/api/agent/gateway",
}) do
    blocked({ url = url, method = "POST", body = "fixture",
        headers = { Authorization = "Bearer " .. fixture_key, Cookie = "synthetic" } })
end
expect(not Policy.allows_legacy({ mock_endpoint = "http://weread.qq.com:80" })
    and not Policy.allows_legacy({ mock_endpoint = "http://127.0.0.1:8765/extra" }),
    "noncanonical endpoint enabled legacy requests")

local gateway_options = {
    url = Policy.GATEWAY_URL, method = "POST", body = "fixture-json",
    headers = { Authorization = "Bearer " .. fixture_key },
}
local decoded_payload
production.json_decode = function() return decoded_payload end
for _, payload in ipairs({
    {},
    { api_name = "/book/read", skill_version = "test-skill" },
    { api_name = "/shelf/sync", skill_version = "outdated" },
    { api_name = "/shelf/sync", skill_version = "test-skill", vid = "900000" },
    { api_name = "/store/search", skill_version = "test-skill", context = fixture_key, keyword = "test", scope = 10 },
    { api_name = "/book/readreviews", skill_version = "test-skill", bookId = "900001", chapterUid = 1,
        reviews = { { range = "1:2", deviceId = "synthetic" } } },
}) do
    decoded_payload = payload
    blocked(gateway_options)
end
decoded_payload = { api_name = "/shelf/sync", skill_version = "test-skill" }
production.json_encode = function(_self, payload)
    expect(payload == decoded_payload, "gateway sent the unchecked input body")
    return '{"api_name":"/shelf/sync","skill_version":"test-skill"}'
end
gateway_options.headers.Authorization = "Bearer wrk-xxxxxxxx-other"
blocked(gateway_options)
gateway_options.headers.Authorization = "Bearer " .. fixture_key
local socket_http = require("socket.http")
socket_http.PROXY = "http://proxy.example.test:8765"
blocked(gateway_options)
socket_http.PROXY = nil

gateway_options.host = "destination.example.test"
gateway_options.port = 4433
gateway_options.scheme = "http"
gateway_options.uri = "/different/path"
gateway_options.proxy = "http://proxy.example.test:8765"
gateway_options.redirect = true
gateway_options.source = function() return "unchecked" end
gateway_options.create = function() error("unsafe connection factory") end
gateway_options.headers.Cookie = "fixture-cookie"
gateway_options.headers.Host = "override.example.test"
gateway_options.headers.Origin = "https://weread.qq.com"
gateway_options.headers["User-Agent"] = "fixture-client"
gateway_options.headers.deviceId = "fixture-device"
responses[#responses + 1] = {
    code = 307, headers = { location = Policy.GATEWAY_URL, ["set-cookie"] = "fixture-cookie=1" },
}
local before_gateway_redirect = #requests
local _, protected_code = production:request_follow(gateway_options)
local outgoing = requests[#requests]
expect(protected_code == 307 and #requests == before_gateway_redirect + 1 and outgoing.redirect == false,
    "protected redirect replayed a gateway request")
expect(outgoing.url == Policy.GATEWAY_URL and outgoing.method == "POST" and outgoing.host == nil
    and outgoing.uri == nil and outgoing.scheme == nil and outgoing.port == nil and outgoing.proxy == nil
    and type(outgoing.create) == "function" and outgoing.create ~= gateway_options.create,
    "untrusted URL or TLS components entered socket options")
expect(outgoing.headers.Authorization == "Bearer " .. fixture_key and outgoing.headers.Cookie == nil
    and outgoing.headers.Host == nil and outgoing.headers.Origin == nil and outgoing.headers.deviceId == nil
    and outgoing.headers["User-Agent"] == "KOReader WeRead plugin"
    and outgoing.headers["Content-Type"] == "application/json" and outgoing.source() ~= "unchecked",
    "protected transport sent non-Gateway credentials, a device identity, or an unchecked body")
logs = {}
responses[#responses + 1] = { code = 401, body = "private-gateway-response " .. fixture_key }
production:request(gateway_options)
local protected_log = table.concat(logs, "\n")
expect(not protected_log:find(fixture_key, 1, true) and not protected_log:find("private-gateway-response", 1, true),
    "protected transport leaked sensitive values in its diagnostics")

print(("client_spec: %d checks"):format(checks))
