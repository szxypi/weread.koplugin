local ltn12 = require("ltn12")
local logger = require("weread.lib.logger")
local socketutil = require("socketutil")
local http = require("socket.http")
local Cookie = require("weread.lib.cookie")
local WeRead = require("weread.lib.protocol")
local MockEnvironment = require("weread.lib.mock_environment")
local ServicePolicy = require("weread.lib.service_policy")

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

local DEFAULT_TIMEOUT_SECONDS = 15
local Client = {}
Client.__index = Client

local function header_value(headers, name)
    if type(headers) ~= "table" or type(name) ~= "string" then return nil end
    if headers[name] ~= nil then return headers[name] end
    local target = name:lower()
    if headers[target] ~= nil then return headers[target] end
    for key, value in pairs(headers) do
        if type(key) == "string" and key:lower() == target then return value end
    end
    return nil
end

local function scalar_header_value(headers, name)
    local value = header_value(headers, name)
    if type(value) == "table" then
        if value[1] == nil then return nil end
        return tostring(value[1])
    end
    return value
end

local function http_error(client, code, text, headers)
    text = text or ""
    local content_type = tostring(header_value(headers, "content-type") or "unknown")
    local parts = {
        "HTTP " .. tostring(code),
        "content_type=" .. content_type,
        "body_bytes=" .. tostring(#text),
    }
    local looks_like_json = content_type:lower():find("json", 1, true)
        or text:match("^%s*{") ~= nil
        or text:match("^%s*%[") ~= nil
    if looks_like_json and #text <= 65536 then
        local ok, data = pcall(function()
            return client:json_decode(text)
        end)
        if ok and type(data) == "table" then
            local err_code = data.errCode or data.errcode or data.code
            local err_message = data.errMsg or data.errmsg or data.message or data.msg
            if err_code ~= nil then
                table.insert(parts, "error_code=" .. tostring(err_code))
            end
            if err_message ~= nil then
                local message = tostring(err_message):gsub("[%c]+", " "):sub(1, 200)
                table.insert(parts, "error_message=" .. message)
            end
        end
    end
    return table.concat(parts, ", ")
end

local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for key, item in pairs(value) do
        out[key] = deepcopy(item)
    end
    return out
end

local function table_summary(value)
    if type(value) ~= "table" then
        return type(value)
    end
    local count = 0
    for _key in pairs(value) do
        count = count + 1
    end
    return "table(" .. tostring(count) .. ")"
end

local function log_error(err)
    local text = tostring(err):gsub("[%c]+", " ")
    if #text > 500 then
        return text:sub(1, 500) .. "..."
    end
    return text
end

local function log_response(label, context, text)
    context = context or {}
    if context.sensitive then
        logger.err(label, "api=", tostring(context.api_name or "unknown"), "status=", tostring(context.code or "unknown"))
        return
    end
    text = text or ""
    logger.err(
        label,
        "method=", tostring(context.method or "unknown"),
        "url=", tostring(context.url or "unknown"),
        "api=", tostring(context.api_name or "unknown"),
        "status=", tostring(context.code or "unknown"),
        "content_type=", tostring(header_value(context.headers, "content-type") or "unknown"),
        "body_bytes=", tostring(#text),
        "response_body=", text
    )
end

local function merge_req_opts(default_opts, user_opts)
    default_opts = default_opts or {}
    if not user_opts then
        return deepcopy(default_opts)
    end
    local result = deepcopy(default_opts)
    for k, v in pairs(user_opts) do
        if k == "headers" and type(v) == "table" then
            result.headers = result.headers or {}
            for hk, hv in pairs(v) do
                local target = hk:lower()
                for existing_k, _ in pairs(result.headers) do
                    if type(existing_k) == "string" and existing_k:lower() == target then
                        result.headers[existing_k] = nil
                    end
                end
                result.headers[hk] = deepcopy(hv)
            end
        else
            result[k] = deepcopy(v)
        end
    end
    return result
end

local function absolute_url(base_url, location)
    if type(location) ~= "string" or location == "" then
        return nil
    end
    if location:match("^https?://") then
        return location
    end
    local scheme, host = tostring(base_url or ""):match("^(https?)://([^/]+)")
    if not scheme then
        return location
    end
    if location:sub(1, 1) == "/" then
        return scheme .. "://" .. host .. location
    end
    local prefix = base_url:match("^(https?://.*/)") or (scheme .. "://" .. host .. "/")
    return prefix .. location
end

local function url_origin(url)
    local scheme, authority = tostring(url or ""):match("^(https?)://([^/]+)")
    if not scheme then
        return nil
    end
    return scheme:lower() .. "://" .. authority:lower()
end

local function clear_cross_origin_headers(headers)
    for key in pairs(headers or {}) do
        local name = tostring(key):lower()
        if name == "authorization" or name == "cookie" or name == "origin" then
            headers[key] = nil
        end
    end
end

function Client:new(settings)
    return setmetatable({
        settings = settings,
    }, self)
end

function Client:json_encode(data)
    if not ok_json then
        error("JSON module is not available")
    end
    if json.encode then
        return json.encode(data)
    end
    return json:encode(data)
end

function Client:json_decode(text)
    if not ok_json then
        error("JSON module is not available")
    end
    text = require("weread.lib.json_unicode").normalize(text)
    if json.decode then
        return json.decode(text)
    end
    return json:decode(text)
end

function Client:decode_http_json(text, context)
    local ok, data = pcall(self.json_decode, self, text)
    if not ok then
        log_response("HTTP JSON decode failed:", context, text)
        if context and context.sensitive then error("sensitive_json_invalid", 0) end
        error(data, 0)
    end

    if type(data) == "table" then
        local err_code = data.errCode or data.errcode
        local failed_succ = data.succ ~= nil
            and data.succ ~= true
            and tonumber(data.succ) ~= 1
        if (err_code ~= nil and tonumber(err_code) ~= 0) or failed_succ then
            log_response("API response reported an error:", context, text)
        end
    end
    return data
end

local function perform_request(opts)
    local body = opts.body
    local response
    local headers = opts.headers
    if body then
        headers["Content-Length"] = tostring(#body)
    end
    local block_timeout = DEFAULT_TIMEOUT_SECONDS
    local total_timeout = -1
    if type(opts.timeout) == "table" and opts.timeout[1] then
        block_timeout = opts.timeout[1]
        total_timeout = opts.timeout[2] or block_timeout
    elseif type(opts.timeout) == "number" then
        block_timeout = opts.timeout
    end
    socketutil:set_timeout(block_timeout, total_timeout)

    local sink_to_use = opts.sink
    if not sink_to_use then
        response = {}
        sink_to_use = socketutil.table_sink(response)
    end

    -- Only transport fields constructed below enter LuaSocket. In particular,
    -- it lets caller-supplied URL components and create override URL and TLS.
    local req_opts = {
        url = opts.url,
        method = opts.method or (body and "POST" or "GET"),
        source = body and ltn12.source.string(body) or nil,
        sink = sink_to_use,
        headers = headers,
        redirect = false,
        proxy = opts.proxy,
    }
    local diagnostic_api = opts.diagnostic_api
    local sensitive = opts.sensitive == true

    local results = { pcall(function()
        if req_opts.url == ServicePolicy.GATEWAY_URL then
            req_opts.create = function() return require("weread.lib.tls").create(req_opts.url)() end
        end
        return http.request(req_opts)
    end) }
    socketutil:reset_timeout()
    if not results[1] then
        if sensitive then
            logger.err("Sensitive HTTP transport failed:", "api=", tostring(diagnostic_api or "unknown"))
            error("sensitive_request_failed", 0)
        end
        logger.err(
            "HTTP transport failed:",
            "method=", tostring(req_opts.method),
            "url=", tostring(req_opts.url),
            "api=", tostring(diagnostic_api or "unknown"),
            "error=", tostring(results[2])
        )
        error(results[2])
    end
    local _, raw_code, resp_headers, status = results[2], results[3], results[4], results[5]
    if status == nil and type(raw_code) == "string" then
        status = raw_code
    end

    if not opts.sink then response = table.concat(response) end
    local code = tonumber(raw_code)
    if sensitive and (not code or code >= 400) then
        logger.warn("Sensitive HTTP response failed:", "api=", tostring(diagnostic_api or "unknown"),
            "code=", tostring(code or "unavailable"))
    elseif code and code >= 400 then
        log_response("HTTP response failed:", {
            method = req_opts.method,
            url = req_opts.url,
            api_name = diagnostic_api,
            code = code,
            headers = resp_headers,
        }, type(response) == "string" and response or "")
    elseif not code then
        log_response("HTTP response unavailable:", {
            method = req_opts.method,
            url = req_opts.url,
            api_name = diagnostic_api,
            code = status or raw_code,
            headers = resp_headers,
        }, type(response) == "string" and response or "")
    end

    return response, code, resp_headers or {}, status
end

function Client:request(opts)
    opts = opts or {}
    local endpoint = self.settings.mock_endpoint
    if endpoint ~= nil then
        if not ServicePolicy.allows_legacy(self.settings) then error(ServicePolicy.BLOCKED, 0) end
        -- Mock data is stored separately. Force both the connection host and
        -- proxy to the validated local server, with no Internet fallback.
        return perform_request({
            url = endpoint .. "/__proxy?url=" .. WeRead.urlencode(opts.url),
            method = opts.method, body = opts.body, sink = opts.sink, timeout = opts.timeout,
            headers = {
                ["User-Agent"] = header_value(opts.headers, "User-Agent") or WeRead.USER_AGENT,
                ["Accept"] = header_value(opts.headers, "Accept") or "application/json, text/plain, */*",
                ["Content-Type"] = header_value(opts.headers, "Content-Type"),
            },
            proxy = endpoint, sensitive = opts.sensitive, diagnostic_api = opts.diagnostic_api,
        })
    end

    if opts.url ~= ServicePolicy.GATEWAY_URL or opts.method ~= "POST"
        or type(opts.body) ~= "string" or #opts.body > 512 * 1024 or http.PROXY then
        error(ServicePolicy.BLOCKED, 0)
    end
    local key = self.settings:get("api_key", "")
    if not ServicePolicy.valid_api_key(key)
        or header_value(opts.headers, "Authorization") ~= "Bearer " .. key then
        error(ServicePolicy.BLOCKED, 0)
    end
    local ok, payload = pcall(self.json_decode, self, opts.body)
    local operation = ok and ServicePolicy.allowed_operation(payload, key)
    if not operation then error(ServicePolicy.BLOCKED, 0) end

    return perform_request({
        url = ServicePolicy.GATEWAY_URL,
        method = "POST", body = self:json_encode(payload), sink = opts.sink, timeout = opts.timeout,
        headers = {
            ["User-Agent"] = "KOReader WeRead plugin",
            ["Accept"] = "application/json",
            ["Content-Type"] = "application/json",
            ["Authorization"] = "Bearer " .. key,
        },
        sensitive = true, diagnostic_api = operation,
    })
end

function Client:test_mock_connection(config)
    local endpoint, err = MockEnvironment.endpoint(config)
    if not endpoint then error(err) end
    local text, code = perform_request({
        url = endpoint .. "/health", proxy = endpoint, timeout = { 3, 3 },
        headers = { ["User-Agent"] = "KOReader WeRead plugin", ["Accept"] = "application/json" },
    })
    if code ~= 200 or self:json_decode(text).service ~= "weread-mock" then
        error("The address did not respond as a WeRead mock server")
    end
    return endpoint
end

function Client:request_follow(opts, max_redirects)
    if not ServicePolicy.allows_legacy(self.settings) then
        local text, code, headers, status = self:request(opts)
        return text, code, headers, status, opts.url
    end
    local request_opts = deepcopy(opts or {})
    local on_redirect = request_opts.on_redirect
    request_opts.on_redirect = nil
    max_redirects = max_redirects or request_opts.maxredirects or 5
    request_opts.maxredirects = nil
    local url = request_opts.url

    for _redirect_index = 0, max_redirects do
        request_opts.url = url
        local text, code, headers, status = self:request(request_opts)
        local is_redirect = code == 301 or code == 302 or code == 303
            or code == 307 or code == 308
        if not is_redirect then
            return text, code, headers, status, url
        end

        local next_url = absolute_url(url, header_value(headers, "location"))
        if not next_url then
            return text, code, headers, status, url
        end
        if on_redirect then
            on_redirect(url, next_url, code)
        end
        if url_origin(url) ~= url_origin(next_url) then
            clear_cross_origin_headers(request_opts.headers)
        end
        if code == 303 or ((code == 301 or code == 302)
            and request_opts.method ~= "GET" and request_opts.method ~= "HEAD") then
            request_opts.method = "GET"
            request_opts.body = nil
            request_opts.source = nil
            if request_opts.headers then
                for key in pairs(request_opts.headers) do
                    if tostring(key):lower() == "content-length" then
                        request_opts.headers[key] = nil
                    end
                end
            end
        end
        url = next_url
    end
    error("Too many redirects")
end

-- Download a response directly to disk. The sink deliberately stays open when
-- LuaSocket signals end-of-response because request_follow may need to reuse it
-- after a redirect. On every redirect the partial response body is discarded.
function Client:download_to_file(url, path, opts)
    opts = opts or {}
    local part_path = path .. ".part"
    pcall(os.remove, part_path)
    local handle, open_err = io.open(part_path, "wb")
    if not handle then error(open_err or "could not create download file") end

    local bytes = 0
    local max_bytes = tonumber(opts.max_bytes)
    local function reopen()
        if handle then handle:close() end
        handle, open_err = io.open(part_path, "wb")
        if not handle then error(open_err or "could not reset download file") end
        bytes = 0
    end
    local function sink(chunk)
        if not chunk then return 1 end
        if max_bytes and bytes + #chunk > max_bytes then
            return nil, "download exceeds size limit"
        end
        local ok, err = handle:write(chunk)
        if not ok then return nil, err end
        bytes = bytes + #chunk
        return 1
    end

    local request_opts = merge_req_opts(opts, {
        url = url,
        method = "GET",
        maxredirects = 5,
        sink = sink,
        on_redirect = function()
            reopen()
        end,
        headers = {
            ["Accept"] = header_value(opts.headers, "Accept") or opts.accept or "*/*",
            ["Referer"] = header_value(opts.headers, "Referer") or opts.referer or "https://weread.qq.com/",
        },
    })
    request_opts.max_bytes = nil
    request_opts.accept = nil
    request_opts.referer = nil

    local ok, text, code, resp_headers = pcall(function()
        return self:request_follow(request_opts)
    end)
    if handle then handle:close() end
    handle = nil
    if not ok then
        pcall(os.remove, part_path)
        error(text, 0)
    end
    if not code or code < 200 or code >= 300 then
        pcall(os.remove, part_path)
        error(http_error(self, code, text, resp_headers))
    end
    if bytes == 0 then
        pcall(os.remove, part_path)
        error("download returned an empty body")
    end
    pcall(os.remove, path)
    local renamed, rename_err = os.rename(part_path, path)
    if not renamed then
        pcall(os.remove, part_path)
        error(rename_err or "could not commit downloaded file")
    end
    return path, bytes, resp_headers
end

function Client:post_json(url, data, opts)
    opts = opts or {}
    local referer = header_value(opts.headers, "Referer") or opts.referer
    local req_opts = merge_req_opts(opts, {
        url = url,
        method = "POST",
        body = self:json_encode(data),
        headers = {
            ["Content-Type"] = "application/json;charset=UTF-8",
            ["Origin"] = "https://weread.qq.com",
            ["Referer"] = referer or "https://weread.qq.com/",
        }})
    local text, code, resp_headers = self:request(req_opts)
    if code and code >= 200 and code < 300 then
        return self:decode_http_json(text, {
            sensitive = opts.sensitive == true,
            method = "POST",
            url = url,
            api_name = opts.diagnostic_api,
            code = code,
            headers = resp_headers,
        }), code, resp_headers
    end
    if opts.sensitive and opts.rate_limit_signal and code == 429 then error("download_read/rate_limited", 0) end
    if opts.sensitive then error("sensitive_http_unavailable", 0) end
    error(http_error(self, code, text, resp_headers))
end

function Client:get_text(url, opts)
    opts = opts or {}
    local accept = header_value(opts.headers, "Accept") or opts.accept
    local referer = header_value(opts.headers, "Referer") or opts.referer
    local req_opts = merge_req_opts(opts, {
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ["Referer"] = referer or "https://weread.qq.com/",
        }})
    local text, code, resp_headers = self:request(req_opts)
    if code and code >= 200 and code < 300 then
        return text, code, resp_headers
    end
    if opts.sensitive and opts.rate_limit_signal and code == 429 then error("download_read/rate_limited", 0) end
    if opts.sensitive then error("sensitive_http_unavailable", 0) end
    error(http_error(self, code, text, resp_headers))
end

function Client:get_public_text(url, opts)
    opts = opts or {}
    local req_opts = merge_req_opts(opts, {
        maxredirects = 5,
        headers = {
            ["Accept"] = header_value(opts.headers, "Accept") or opts.accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ["Referer"] = header_value(opts.headers, "Referer") or opts.referer or "https://mp.weixin.qq.com/",
        }
    })
    local text, code, resp_headers, _status, final_url = self:request_follow(
        merge_req_opts(req_opts, { url = url, method = "GET" })
    )
    if not code or code < 200 or code >= 300 then
        error(http_error(self, code, text, resp_headers))
    end
    return text, {
        code = code,
        content_type = header_value(resp_headers, "content-type"),
        length = #(text or ""),
        url = final_url or url,
    }
end

function Client:get_binary(url, opts)
    opts = opts or {}
    local chunks, bytes, exceeded = {}, 0, false
    local req_opts = merge_req_opts(opts, {
        maxredirects = 5,
        headers = {
            ["Accept"] = header_value(opts.headers, "Accept") or opts.accept or "*/*",
            ["Referer"] = header_value(opts.headers, "Referer") or opts.referer or "https://weread.qq.com/",
        }
    })
    if opts.max_bytes ~= nil then
        local limit = tonumber(opts.max_bytes)
        if not limit or limit < 1 or limit == math.huge or limit ~= math.floor(limit) or opts.sink then
            error("invalid binary response limit", 0)
        end
        req_opts.max_bytes = nil
        req_opts.sink = function(chunk)
            if not chunk then return 1 end
            if exceeded or bytes + #chunk > limit then
                exceeded = true
                return nil, "binary response exceeds size limit"
            end
            bytes = bytes + #chunk
            chunks[#chunks + 1] = chunk
            return 1
        end
        req_opts.on_redirect = function(...)
            if exceeded then error("binary response exceeds size limit", 0) end
            chunks, bytes = {}, 0
            if opts.on_redirect then opts.on_redirect(...) end
        end
    end
    local text, code, resp_headers = self:request_follow(
        merge_req_opts(req_opts, { url = url, method = "GET" })
    )
    if exceeded then error("binary response exceeds size limit", 0) end
    if code and code >= 200 and code < 300 then
        if opts.max_bytes ~= nil then text = table.concat(chunks) end
        return text, code, resp_headers
    end
    error(http_error(self, code, text, resp_headers))
end

function Client:renew_cookie()
    local result, code, resp_headers = self:post_json("https://weread.qq.com/web/login/renewal", {
        rq = "%2Fweb%2Fbook%2Fread",
        ql = false,
    }, {
        -- Do not persist renewal cookies until the response explicitly confirms
        -- success; failed renewals must leave the current credential set intact.
        persist_response_cookies = false,
        sensitive = true,
        diagnostic_api = "web_renewal",
    })
    if not WeRead.is_success_response(result) then
        error("Cookie renewal response did not include succ=1")
    end
    local updates = {}
    local set_cookie = header_value(resp_headers, "set-cookie")
    if set_cookie then
        updates.cookies = Cookie.merge_set_cookie(
            self.settings:get("cookies", {}),
            set_cookie
        )
    end
    local wr_ticket = scalar_header_value(resp_headers, "x-wr-ticket")
    if wr_ticket and wr_ticket ~= "" then
        updates.wr_ticket = wr_ticket
    end
    local wr_wrpa = scalar_header_value(resp_headers, "x-wrpa-0")
    if wr_wrpa and wr_wrpa ~= "" then
        updates.wr_wrpa = wr_wrpa
    end
    self.settings:update_auth(updates, { replace_cookies = true })
    return result, code, resp_headers
end

function Client:gateway(api_name, params)
    local payload = merge_req_opts({
        api_name = api_name,
        skill_version = (params and params.skill_version) or WeRead.SKILL_VERSION
    }, params)
    if api_name == "/store/search" then
        payload.scope = payload.scope or 10
        payload.context = payload.context or payload.keyword
    end

    local api_key = self.settings:get("api_key", "")
    if api_key == "" then
        error("WeRead API key is not configured")
    end
    local shelf_sync = api_name == "/shelf/sync"
    return self:post_json(ServicePolicy.GATEWAY_URL, payload, {
        diagnostic_api = api_name,
        skip_cookie = true,
        sensitive = true,
        rate_limit_signal = shelf_sync or nil,
        headers = {
            ["Authorization"] = "Bearer " .. api_key,
        },
    })
end

function Client:shelf_authentication()
    return require("weread.lib.shelf_source").ready(self.settings)
end

function Client:get_shelf(options)
    return require("weread.lib.shelf_source").fetch(self, options)
end

function Client:get_gateway_shelf()
    logger.info(
        "shelf sync request:",
        "api=/shelf/sync",
        "skill_version=", WeRead.SKILL_VERSION,
        "auth=api_key",
        "cookies=skipped",
        "params=none"
    )
    local ok, result, code, headers = pcall(
        self.gateway,
        self,
        "/shelf/sync",
        {}
    )
    if not ok then
        if result == "download_read/rate_limited" then error("shelf_source/rate_limited", 0) end
        logger.err(
            "shelf sync failed:",
            "api=/shelf/sync",
            "skill_version=", WeRead.SKILL_VERSION,
            "error=", log_error(result)
        )
        error(result, 0)
    end

    logger.info(
        "shelf sync completed:",
        "api=/shelf/sync",
        "http_status=", tostring(code or "unknown"),
        "response=", table_summary(result),
        "books=", table_summary(type(result) == "table" and result.books or nil),
        "archive=", table_summary(type(result) == "table" and result.archive or nil),
        "albums=", table_summary(type(result) == "table" and result.albums or nil),
        "mp=", table_summary(type(result) == "table" and result.mp or nil)
    )
    return result, code, headers
end

-- Fixed, read-only Web endpoint verified by the owner-login Python prototype.
-- A child refresh must not persist Set-Cookie or inherit a later login jar.
function Client:get_web_shelf(cookies)
    local chunks, bytes, exceeded = {}, 0, false
    local function sink(chunk)
        if not chunk then return 1 end
        bytes = bytes + #chunk
        if bytes > 4 * 1024 * 1024 then exceeded = true; return nil, "shelf_limit" end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local _, code, headers = self:request{
        url = "https://weread.qq.com/web/shelf/sync", method = "GET", sink = sink,
        skip_cookie = true, persist_response_cookies = false, sensitive = true, diagnostic_api = "web_shelf",
        timeout = { 10, 20 }, headers = { ["Cookie"] = Cookie.to_header(cookies or {}),
            ["Referer"] = "https://weread.qq.com/web/shelf", ["Accept"] = "application/json" },
    }
    if tonumber(code) == 429 then error("shelf_source/rate_limited", 0) end
    if exceeded or code ~= 200 then error("shelf_source/web_unavailable", 0) end
    local data = self:decode_http_json(table.concat(chunks), { method = "GET", code = code, headers = headers,
        sensitive = true, api_name = "web_shelf" })
    if type(data) ~= "table" or (data.errcode ~= nil and tonumber(data.errcode) ~= 0)
        or (data.errCode ~= nil and tonumber(data.errCode) ~= 0)
        or (data.succ ~= nil and data.succ ~= true and tonumber(data.succ) ~= 1) then
        error("shelf_source/web_unavailable", 0)
    end
    local array_mt = getmetatable(self:json_decode("[]"))
    if array_mt then
        local function check_empty_array(value)
            if type(value) == "table" and next(value) == nil and getmetatable(value) ~= array_mt then
                error("shelf_source/invalid_snapshot", 0)
            end
        end
        for _, value in ipairs({data.books, data.archive}) do
            check_empty_array(value)
        end
        for _, archive in ipairs(type(data.archive) == "table" and data.archive or {}) do
            if type(archive) == "table" then
                check_empty_array(archive.bookIds)
            end
        end
    end
    return data
end

function Client:get_book_info(book_id)
    return self:gateway("/book/info", { bookId = book_id })
end

-- The public catalogue endpoint is a read-only POST and never uses a login.
function Client:get_public_book_metadata(book_id)
    assert(require('weread.lib.read_access').book_id(book_id), 'book_metadata/invalid_book')
    local chunks,bytes,exceeded={},0,false
    local _,code,headers=self:request{
        url='https://weread.qq.com/web/book/publicinfos',method='POST',
        body=self:json_encode({bookIds={tostring(book_id)}}),
        skip_cookie=true,persist_response_cookies=false,sensitive=true,diagnostic_api='public_book_metadata',
        timeout={8,15},headers={['Content-Type']='application/json',Accept='application/json',
            Referer='https://weread.qq.com/'},sink=function(chunk)
            if not chunk then return 1 end
            bytes=bytes+#chunk
            if bytes>1024*1024 then exceeded=true;return nil,'public_metadata_limit' end
            chunks[#chunks+1]=chunk;return 1
        end,
    }
    if tonumber(code)==429 then error('book_metadata/rate_limited',0) end
    if exceeded or code~=200 then error('book_metadata/unavailable',0) end
    return self:decode_http_json(table.concat(chunks),{sensitive=true,api_name='public_book_metadata',code=code,headers=headers})
end

function Client:get_gateway_discovery(kind, options, api_key)
    options = options or {}
    local endpoint = ({search="/store/search",recommend="/book/recommend",similar="/book/similar"})[kind]
    assert(endpoint and type(api_key)=="string" and api_key~="", "discovery/access_required")
    local context = kind == "search" and options.keyword
        or kind == "recommend" and "推荐书籍" or "查看相似书籍"
    local payload = {api_name=endpoint,skill_version=WeRead.SKILL_VERSION,count=20,maxIdx=options.cursor or 0,
        context=context,
        keyword=kind=="search" and options.keyword or nil,scope=kind=="search" and 10 or nil,
        bookId=kind=="similar" and options.book_id or nil,sessionId=kind=="similar" and options.session_id or nil}
    local chunks, bytes, exceeded = {}, 0, false
    local ok,_,code,headers = pcall(self.request,self,{url="https://i.weread.qq.com/api/agent/gateway",method="POST",body=self:json_encode(payload),
        skip_cookie=true,persist_response_cookies=false,sensitive=true,diagnostic_api="discovery",timeout={8,15},
        headers={Authorization="Bearer "..api_key,["Content-Type"]="application/json"},sink=function(chunk)
            if not chunk then return 1 end
            bytes=bytes+#chunk
            if bytes>4*1024*1024 then exceeded=true;return nil,"discovery_limit" end
            chunks[#chunks+1]=chunk;return 1
        end})
    if exceeded then error("discovery/gateway_unavailable",0) end
    code=tonumber(code)
    if code==429 then error("discovery/rate_limited",0) end
    if not ok or not code or code==401 or code==403 or code>=500 and code<=599 then
        error("discovery/gateway_recoverable",0)
    end
    if code~=200 then error("discovery/gateway_unavailable",0) end
    return self:decode_http_json(table.concat(chunks),{sensitive=true,api_name="discovery",code=code,headers=headers})
end

-- Public bookstore contracts verified by scripts/verify_bookstore.py.
function Client:get_store_categories()
    local url = "https://weread.qq.com/web/categories?rank=1&synckey=0"
    local chunks, bytes, exceeded = {}, 0, false
    local _, code, headers = self:request{url=url,method="GET",skip_cookie=true,persist_response_cookies=false,
        sensitive=true,diagnostic_api="public_categories",timeout={8,15},
        headers={Accept="application/json",Referer="https://weread.qq.com/web/category/all"},sink=function(chunk)
            if not chunk then return 1 end
            bytes=bytes+#chunk
            if bytes>4*1024*1024 then exceeded=true;return nil,"category_limit" end
            chunks[#chunks+1]=chunk;return 1
        end}
    if exceeded or code~=200 then error("category_catalog/unavailable",0) end
    return self:decode_http_json(table.concat(chunks),{sensitive=true,api_name="public_categories",code=code,headers=headers})
end

function Client:get_category_books(category_id, cursor, rank)
    category_id = tostring(category_id or "")
    assert(category_id:match("^[%w_%-]+$"), "Invalid bookstore category")
    cursor = tonumber(cursor) or 0
    assert(cursor >= 0 and cursor < math.huge and cursor % 1 == 0, "Invalid bookstore cursor")
    local url = "https://weread.qq.com/web/bookListInCategory/" .. WeRead.urlencode(category_id)
        .. "?rank=" .. (rank and "1" or "0") .. "&maxIndex=" .. tostring(cursor)
    local chunks, bytes, exceeded = {}, 0, false
    local _, code, headers = self:request{url=url,method="GET",skip_cookie=true,persist_response_cookies=false,
        sensitive=true,diagnostic_api="public_category_books",timeout={8,15},
        headers={Accept="application/json",Referer="https://weread.qq.com/web/category/"..category_id},sink=function(chunk)
            if not chunk then return 1 end
            bytes=bytes+#chunk
            if bytes>4*1024*1024 then exceeded=true;return nil,"category_books_limit" end
            chunks[#chunks+1]=chunk;return 1
        end}
    if tonumber(code)==429 then error("discovery/rate_limited",0) end
    if exceeded or code~=200 then error("category_books/unavailable",0) end
    return self:decode_http_json(table.concat(chunks), {sensitive=true,api_name="public_category_books",code=code,headers=headers})
end

-- Public book search is read-only and deliberately carries no account cookie.
function Client:get_public_book_search(keyword, cursor)
    assert(type(keyword)=='string' and keyword~='' and #keyword<=512 and not keyword:find('[%z%c]')
        and WeRead.utf8_substr(keyword,#keyword+1)==keyword, 'public_search/invalid_query')
    if cursor==nil then cursor=0 end
    assert(type(cursor)=='number' and cursor>=0 and cursor<=2147483647 and cursor%1==0, 'public_search/invalid_cursor')
    local url='https://weread.qq.com/web/search/global?count=20&keyword='..WeRead.urlencode(keyword)..'&maxIdx='..tostring(cursor)
    local chunks,bytes,exceeded={},0,false
    local _,code,headers=self:request{url=url,method='GET',skip_cookie=true,persist_response_cookies=false,
        sensitive=true,diagnostic_api='public_book_search',timeout={8,15},
        headers={Accept='application/json',Referer='https://weread.qq.com/'},sink=function(chunk)
            if not chunk then return 1 end
            bytes=bytes+#chunk
            if bytes>4*1024*1024 then exceeded=true;return nil,'public_search_limit' end
            chunks[#chunks+1]=chunk;return 1
        end}
    if tonumber(code)==429 then error('discovery/rate_limited',0) end
    if exceeded or code~=200 then error('public_search/unavailable',0) end
    return self:decode_http_json(table.concat(chunks),{sensitive=true,api_name='public_book_search',code=code,headers=headers})
end

function Client:get_book_reviews(book_id, review_list_type, count, max_idx, synckey)
    return self:gateway("/review/list", {
        bookId = book_id,
        reviewListType = review_list_type or 1,
        count = count or 20,
        maxIdx = max_idx,
        synckey = synckey,
    })
end

-- Captured Skill key, bounded response and no cookie persistence. The worker
-- caller projects the response before returning it to the UI process.
function Client:get_gateway_book_reviews(book_id, list_type, max_idx, synckey, api_key)
    local function integer(value)
        return type(value) == 'number' and value >= 0 and value <= 9007199254740991 and value % 1 == 0
    end
    assert(type(book_id) == 'string' and #book_id > 0 and #book_id <= 256 and not book_id:find('[%z%c]')
        and (list_type == 1 or list_type == 3) and (max_idx == nil or integer(max_idx))
        and (synckey == nil or integer(synckey)) and type(api_key) == 'string' and #api_key > 0
        and #api_key <= 4096 and not api_key:find('[%z%c%s]'), 'book_reviews/invalid_query')
    local payload = {api_name = '/review/list', skill_version = WeRead.SKILL_VERSION,
        bookId = book_id, reviewListType = list_type, count = 20, maxIdx = max_idx, synckey = synckey}
    local chunks, bytes, exceeded = {}, 0, false
    local ok, _, code, headers = pcall(self.request, self, {url = 'https://i.weread.qq.com/api/agent/gateway',
        method = 'POST', body = self:json_encode(payload), skip_cookie = true, persist_response_cookies = false,
        sensitive = true, diagnostic_api = 'book_reviews', timeout = {8, 15},
        headers = {Authorization = 'Bearer ' .. api_key, ['Content-Type'] = 'application/json'},
        sink = function(chunk)
            if not chunk then return 1 end
            bytes = bytes + #chunk
            if bytes > 4 * 1024 * 1024 then exceeded = true; return nil, 'book_reviews_limit' end
            chunks[#chunks + 1] = chunk; return 1
        end})
    if not ok or exceeded or tonumber(code) ~= 200 then error('book_reviews/gateway_unavailable', 0) end
    return self:decode_http_json(table.concat(chunks), {sensitive = true, api_name = 'book_reviews', code = code, headers = headers})
end

function Client:get_progress(book_id)
    return self:gateway("/book/getprogress", { bookId = book_id })
end

-- Bounded progress reads using captured access. No cookie persistence or
-- reader synchronization state; errors and raw positions stay out of logs.
function Client:get_shelf_display_progress(book_id, access, flags)
    local Access = require("weread.lib.read_access")
    assert(Access.display_book_id(book_id), "display_progress/invalid_book")
    if not Access.book_id(book_id) and (type(access) ~= "table" or access.kind ~= "web") then
        error("display_progress/access_required", 0)
    end
    local chunks, bytes, exceeded = {}, 0, false
    local options = { method = "GET", skip_cookie = true, persist_response_cookies = false,
        sensitive = true, diagnostic_api = "shelf_progress", timeout = { 5, 10 },
        headers = { ["Accept"] = "application/json" },
        sink = function(chunk)
            if not chunk then return 1 end
            bytes = bytes + #chunk
            if bytes > 65536 then exceeded = true; return nil, "progress_limit" end
            chunks[#chunks + 1] = chunk
            return 1
        end }
    if type(access) == "table" and access.kind == "web" and type(access.cookies) == "table" then
        options.url = "https://weread.qq.com/web/book/getProgress?bookId=" .. WeRead.urlencode(book_id)
        if flags and flags.fresh == true then options.url=options.url.."&_="..tostring(os.time()*1000) end
        options.headers.Cookie = Cookie.to_header(access.cookies)
        options.headers.Referer = WeRead.reader_url(book_id)
        options.headers.Origin = "https://weread.qq.com"
    elseif type(access) == "table" and access.kind == "gateway" and type(access.api_key) == "string" and access.api_key ~= "" then
        options.url = "https://i.weread.qq.com/api/agent/gateway"
        options.method = "POST"
        options.body = self:json_encode({ api_name = "/book/getprogress", skill_version = WeRead.SKILL_VERSION, bookId = book_id })
        options.headers["Content-Type"] = "application/json"
        options.headers.Authorization = "Bearer " .. access.api_key
    else
        error("display_progress/access_required", 0)
    end
    local _, code, headers, status = self:request(options)
    if exceeded then error("display_progress/unavailable", 0) end
    if code == 401 and access.kind == "web" then
        if flags and flags.classify_auth == true then return nil,"web_expired" end
        error("display_progress/login", 0)
    end
    if flags and flags.classify_temporary == true and (code == 408 or code == 500 or code == 502 or code == 503
        or code == 504 or code == nil and (status == "timeout" or status == "closed" or status == "connection refused")) then
        return nil, "temporary"
    end
    if code ~= 200 then error("display_progress/unavailable", 0) end
    return self:decode_http_json(table.concat(chunks), { sensitive = true, api_name = "shelf_progress", code = code, headers = headers })
end
function Client:get_progress_snapshot(book_id, access, flags)
    assert(require("weread.lib.read_access").book_id(book_id), "display_progress/invalid_book")
    return self:get_shelf_display_progress(book_id, access, flags)
end

function Client:get_display_book_metadata(book_id, access)
    local Access = require("weread.lib.read_access")
    assert(Access.display_book_id(book_id), "book_metadata/invalid_book")
    if not Access.book_id(book_id) and (type(access) ~= "table" or access.kind ~= "web") then
        error("book_metadata/access_required", 0)
    end
    local chunks, bytes, exceeded = {}, 0, false
    local options = { method = "GET", skip_cookie = true, persist_response_cookies = false,
        sensitive = true, diagnostic_api = "book_metadata", timeout = { 10, 20 },
        headers = { ["Accept"] = "application/json" },
        sink = function(chunk)
            if not chunk then return 1 end
            bytes = bytes + #chunk
            if bytes > 4 * 1024 * 1024 then exceeded = true; return nil, "metadata_limit" end
            chunks[#chunks + 1] = chunk
            return 1
        end }
    if type(access) == "table" and access.kind == "web" and type(access.cookies) == "table" then
        options.url = WeRead.reader_url(book_id)
        options.headers.Cookie = Cookie.to_header(access.cookies)
        options.headers.Referer = options.url
        options.headers.Accept = "text/html"
    elseif type(access) == "table" and access.kind == "gateway" and type(access.api_key) == "string" and access.api_key ~= "" then
        options.url = "https://i.weread.qq.com/api/agent/gateway"
        options.method = "POST"
        options.body = self:json_encode({ api_name = "/book/info", skill_version = WeRead.SKILL_VERSION, bookId = book_id })
        options.headers["Content-Type"] = "application/json"
        options.headers.Authorization = "Bearer " .. access.api_key
    else error("book_metadata/access_required", 0) end
    local _, code, headers = self:request(options)
    if tonumber(code) == 429 then error("book_metadata/rate_limited", 0) end
    if not exceeded and code == 401 and access.kind == "web" then error("book_metadata/web_expired", 0) end
    if exceeded or code ~= 200 then error("book_metadata/unavailable", 0) end
    local text = table.concat(chunks)
    if access.kind == "web" then
        return require("weread.lib.book_metadata").from_reader(text, book_id, function(value) return self:json_decode(value) end)
    end
    return require("weread.lib.book_metadata").normalize(self:decode_http_json(text,
        { sensitive = true, api_name = "book_metadata", code = code, headers = headers }), book_id)
end

function Client:get_web_progress(book_id, opts)
    opts = opts or {}
    local url = "https://weread.qq.com/web/book/getProgress?bookId="
        .. WeRead.urlencode(book_id)
        .. "&_=" .. tostring(os.time() * 1000)
    local text, code, headers = self:get_text(url, {
        accept = "application/json, text/plain, */*",
        referer = WeRead.reader_url(book_id),
        sensitive = opts.sensitive == true,
    })
    return self:decode_http_json(text, {
        method = "GET",
        url = url,
        code = code,
        headers = headers,
        sensitive = opts.sensitive == true,
        api_name = opts.sensitive and "position_readback" or nil,
    })
end

-- Reading statistics detail.
-- mode: "weekly" | "monthly" | "annually" | "overall"
-- base_time: optional Unix timestamp; server normalizes it to the period start
--            (Monday / 1st of month / Jan 1st). Pass 0/nil for the current period.
function Client:get_read_stats(mode, base_time, selected, options)
    return require("weread.lib.statistics_source").fetch(self, mode or "monthly", base_time, selected, options)
end

function Client:get_gateway_read_stats(mode, base_time, api_key)
    local Data = require("weread.lib.statistics_data")
    assert(Data.mode(mode) and Data.base(base_time or 0) and type(api_key) == "string" and api_key ~= "", "statistics/access_required")
    local chunks, bytes, exceeded = {}, 0, false
    local _, code, headers = self:request{url = "https://i.weread.qq.com/api/agent/gateway", method = "POST",
        body = self:json_encode{api_name = "/readdata/detail",skill_version = WeRead.SKILL_VERSION,mode = mode,baseTime = base_time or 0},
        headers = {Authorization = "Bearer " .. api_key,["Content-Type"] = "application/json"},
        skip_cookie = true,persist_response_cookies = false,sensitive = true,diagnostic_api = "statistics",timeout = {8,15},
        sink = function(chunk)
            if not chunk then return 1 end
            bytes = bytes + #chunk
            if bytes > 4 * 1024 * 1024 then exceeded = true;return nil,"statistics_limit" end
            chunks[#chunks + 1] = chunk;return 1
        end}
    if exceeded or code ~= 200 then error("statistics/gateway_unavailable",0) end
    return self:decode_http_json(table.concat(chunks),{sensitive = true,api_name = "statistics",code = code,headers = headers})
end

function Client:get_mp_articles(book_id, max_idx, count, wr_ticket)
    local url = string.format(
        "https://weread.qq.com/web/mp/articles?bookId=%s&maxIdx=%d&count=%d",
        WeRead.urlencode(book_id),
        max_idx or 0,
        count or 100
    )

    local custom_headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = "https://weread.qq.com/",
    }

    if wr_ticket and wr_ticket ~= "" then
        custom_headers["x-wr-ticket"] = wr_ticket
    end

    local wrpa = self.settings:get("wr_wrpa", "")
    if wrpa ~= "" then
        custom_headers["x-wrpa-0"] = wrpa
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        sensitive = true,
        diagnostic_api = "mp_read",
        headers = custom_headers,
    })

    if code and code >= 200 and code < 300 then
        local data = self:decode_http_json(text, {
            sensitive = true,
            api_name = "mp_catalog",
            method = "GET",
            url = url,
            code = code,
            headers = resp_headers,
        })
        if data.errCode and data.errCode ~= 0 then
            return nil, data.errCode
        end
        return data, nil
    end
    error("mp_read/unavailable", 0)
end

function Client:get_mp_content(review_id, opts)
    opts = opts or {}
    local url = "https://weread.qq.com/web/mp/content?reviewId=" .. WeRead.urlencode(review_id)

    local custom_headers = {
        ["Accept"] = "text/html,application/xhtml+xml,*/*",
        ["Referer"] = opts.referer or "https://weread.qq.com/",
    }
    if not opts.skip_mp_auth_headers then
        local wr_ticket = self.settings:get("wr_ticket", "")
        if wr_ticket ~= "" then custom_headers["x-wr-ticket"] = wr_ticket end

        local wrpa = self.settings:get("wr_wrpa", "")
        if wrpa ~= "" then custom_headers["x-wrpa-0"] = wrpa end
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        sensitive = true,
        diagnostic_api = "mp_read",
        headers = custom_headers,
        timeout = opts.timeout,
    })

    if code and code >= 200 and code < 300 then
        return text, {
            code = code,
            content_type = header_value(resp_headers, "content-type"),
            length = #(text or ""),
            url = url,
        }
    end
    error("mp_read/unavailable", 0)
end

function Client:report_read(payload, referer, opts)
    opts = opts or {}
    return self:post_json("https://weread.qq.com/web/book/read", payload, {
        referer = referer or "https://weread.qq.com/",
        sensitive = opts.sensitive == true,
        diagnostic_api = opts.sensitive and "position_upload" or nil,
    })
end

function Client:capture_annotation_access()
    return require("weread.lib.annotation_access").capture(self.settings)
end

function Client:annotation_access_matches(selected)
    return require("weread.lib.annotation_access").matches(self.settings, selected)
end

function Client:get_chapter_underlines(book_id, chapter_uid, selected)
    if not book_id or tostring(book_id) == "" then
        return false, nil, "empty book_id"
    end
    if not chapter_uid then
        return false, nil, "empty chapter_uid"
    end

    local ok, result = pcall(function()
        return require("weread.lib.annotation_access").fetch(self, "underlines", book_id, chapter_uid, nil, selected)
    end)
    if not ok then
        return false, nil, tostring(result)
    end
    if type(result) ~= "table" then
        return false, nil, "underlines: gateway returned non-table"
    end
    return true, result
end

function Client:build_chapter_review_batches(ranges)
    local BATCH_SIZE = 30
    local batches = {}
    for batch_start = 1, #(ranges or {}), BATCH_SIZE do
        local batch = {}
        for index = batch_start, math.min(batch_start + BATCH_SIZE - 1, #ranges) do
            batch[#batch + 1] = {
                range = ranges[index],
                maxIdx = 0,
                count = 30,
                synckey = 0,
            }
        end
        batches[#batches + 1] = batch
    end
    return batches
end

function Client:get_chapter_reviews_batch(book_id, chapter_uid, batch, selected)
    if not book_id or tostring(book_id) == "" then
        return false, nil, "empty book_id"
    end
    if not chapter_uid then
        return false, nil, "empty chapter_uid"
    end
    if type(batch) ~= "table" or #batch == 0 then
        return true, { reviews = {} }
    end

    local ok, result = pcall(function()
        return require("weread.lib.annotation_access").fetch(self, "thoughts", book_id, chapter_uid, batch, selected)
    end)
    if not ok then
        return false, nil, tostring(result)
    end
    if type(result) ~= "table" or type(result.reviews) ~= "table" then
        return false, nil, "readreviews: gateway returned invalid data"
    end
    return true, result
end

function Client:get_chapter_reviews(book_id, chapter_uid, ranges)
    if type(ranges) ~= "table" or #ranges == 0 then
        return true, { reviews = {} }
    end

    local all_reviews = {}
    local selected = self:capture_annotation_access()
    local batches = self:build_chapter_review_batches(ranges)
    local socket_ok, socket = pcall(require, "socket")

    for batch_index, batch in ipairs(batches) do
        local ok, result = self:get_chapter_reviews_batch(book_id, chapter_uid, batch, selected)
        if ok and type(result) == "table" and type(result.reviews) == "table" then
            for _, review in ipairs(result.reviews) do
                all_reviews[#all_reviews + 1] = review
            end
        end

        if batch_index < #batches and socket_ok and socket.sleep then
            socket.sleep(0.3)
        end
    end

    return true, { reviews = all_reviews }
end

function Client:get_review_comments(review_id, count, opts)
    opts = opts or {}
    if type(review_id) ~= "string" or review_id == "" then
        return false, nil, "empty review_id"
    end

    local comments_count = count or 20
    local url = "https://weread.qq.com/web/review/single"
        .. "?reviewId=" .. WeRead.urlencode(review_id)
        .. "&commentsCount=" .. tostring(comments_count)
        .. "&commentsDirection=" .. tostring(opts.comments_direction or 0)
        .. "&likesCount=" .. tostring(opts.likes_count or 0)
        .. "&synckey=" .. tostring(opts.synckey or 0)

    local ok, text, code, headers = pcall(function()
        return self:get_text(url, {
            accept = "application/json, text/plain, */*",
            referer = opts.referer or "https://weread.qq.com/",
            timeout = opts.timeout,
        })
    end)
    if not ok then
        return false, nil, tostring(text)
    end
    if not text or text == "" then
        return false, nil, "empty response"
    end

    local decode_ok, parsed = pcall(function()
        return self:decode_http_json(text, {
            method = "GET",
            url = url,
            code = code,
            headers = headers,
        })
    end)
    if not decode_ok or type(parsed) ~= "table" then
        return false, text, "invalid JSON"
    end
    return true, parsed, nil
end
return Client
