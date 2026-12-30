local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function assertNil(value, message) assertEqual(value, nil, message) end
local function contains(haystack, needle)
  if type(haystack) ~= "string" or type(needle) ~= "string" then return false end
  return haystack:find(needle, 1, true) ~= nil
end
local function assertSecretsAbsent(value, secrets, label)
  local encoded = ""
  local function walk(v)
    local kind = type(v)
    if kind == "string" then encoded = encoded .. v .. "\n"
    elseif kind == "number" or kind == "boolean" then encoded = encoded .. tostring(v) .. "\n"
    elseif kind == "table" then
      for key, nested in pairs(v) do walk(key); walk(nested) end
    end
  end
  walk(value)
  for _, secret in ipairs(secrets) do
    assertTrue(not contains(encoded, secret), (label or "state") .. " leaked secret")
  end
end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
local ObserverData = require("./observer_data.luau")

local function newHarness(options)
  options = options or {}
  local now = options.now or 100
  local settings = {
    refresh_seconds = 5,
    busy_hold_seconds = 12,
    show_model_label = true,
  }
  for key, value in pairs(options.config or {}) do settings[key] = value end
  local decoded = options.decodeTable or {}
  local httpCalls = {}
  local streamCalls = {}
  local changeCount = 0
  local data
  local harness = {
    settings = settings,
    httpCalls = httpCalls,
    streamCalls = streamCalls,
    setNow = function(value) now = value end,
    getChangeCount = function() return changeCount end,
    decoded = decoded,
  }
  data = ObserverData.new({
    host = {
      getConfig = function(key) return settings[key] end,
      decode = function(body)
        if type(body) == "table" then return body end
        return decoded[body]
      end,
    },
    clock = function() return now end,
    http = function(request, callback)
      local call = { request = request, callback = callback }
      httpCalls[#httpCalls + 1] = call
      local accepted = true
      if type(options.httpAccept) == "function" then
        accepted = options.httpAccept(request, #httpCalls)
      elseif options.httpAcceptReturn ~= nil then
        accepted = options.httpAcceptReturn
      end
      if accepted == false then call.rejected = true end
      if accepted ~= false and type(options.httpRespond) == "function" then
        local response = options.httpRespond(request, #httpCalls)
        if response ~= nil then callback(response) end
      end
      return accepted
    end,
    httpStream = function(request, onLine, onClose)
      local call = { request = request, onLine = onLine, onClose = onClose, stopped = false }
      streamCalls[#streamCalls + 1] = call
      return {
        stop = function()
          call.stopped = true
          for index = 1, #streamCalls do
            if streamCalls[index] == call then streamCalls[index].wasStopped = true end
          end
        end,
      }
    end,
    onChange = function() changeCount = changeCount + 1 end,
  })
  harness.data = data
  return harness
end

local function headerText(request)
  return table.concat(request.headers or {}, "\n")
end

local function findHttp(h, predicate)
  local found = {}
  for index, call in ipairs(h.httpCalls) do
    if predicate(call.request) then found[#found + 1] = { index = index, call = call } end
  end
  return found
end



-- 1. Before any data is fetched every value is unavailable rather than zero.
do
  local h = newHarness()
  local state = h.data:snapshot()
  assertEqual(state.activity_available, false, "activity starts unavailable")
  assertNil(state.last_fetch_at, "no fetch time before fetching")
  assertNil(state.period_totals.today, "usage totals start unavailable")
  assertNil(state.models_usage.today, "model usage starts unavailable")
  assertEqual(state.quotas_available, false, "quotas start unavailable")
  assertEqual(#state.quotas, 0, "quota list starts empty")
  assertEqual(state.busy, false, "idle before activity")
  assertEqual(state.display_model, "", "no display model before fetching")
  assertEqual(state.last_model, "", "no last model before fetching")
  assertEqual(state.show_model_label, true, "model label defaults on")
  assertEqual(state.base_url, "", "no session base URL initially")
end

-- 2. A session starts a bounded live stream and independent usage/quota snapshot work.
do
  local h = newHarness({ config = { show_model_label = false } })
  local cookie = "auth_token=session-cookie-secret"
  h.data:setSession("https://vps.example:20128/sub", function(accept)
    assertTrue(type(accept) == "string" and accept ~= "", "headers are requested for an accept type")
    return { "Accept: " .. accept, "Cookie: " .. cookie }
  end)
  local state = h.data:snapshot()
  assertEqual(state.base_url, "https://vps.example:20128/sub", "session base URL is recorded")
  assertEqual(state.show_model_label, false, "show model label setting is reported")
  assertEqual(#h.streamCalls, 1, "one live stream starts")
  assertEqual(h.streamCalls[1].request.url, "https://vps.example:20128/sub/api/usage/stream", "stream URL")
  assertEqual(h.streamCalls[1].request.method, "GET", "stream method")
  assertTrue(contains(headerText(h.streamCalls[1].request), "Accept: text/event-stream"), "stream accepts SSE")
  assertTrue(contains(headerText(h.streamCalls[1].request), "Cookie: " .. cookie), "stream sends session auth")
  assertEqual(#h.httpCalls, 2, "one usage snapshot and one quota snapshot start independently")
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertEqual(#stats, 1, "usage snapshot starts with the today period")
  assertTrue(contains(headerText(stats[1].call.request), "Accept: application/json"), "usage accepts JSON")
  assertTrue(contains(headerText(stats[1].call.request), "Cookie: " .. cookie), "usage sends session auth")
  local quotas = findHttp(h, function(request) return request.url == "https://vps.example:20128/sub/api/providers" end)
  assertEqual(#quotas, 1, "quota provider list is requested")
  assertTrue(contains(headerText(quotas[1].call.request), "Cookie: " .. cookie), "quota request sends session auth")
  assertSecretsAbsent(state, { "session-cookie-secret" }, "published data state")
  assertTrue(h.getChangeCount() > 0, "session start notifies observers")
end

-- 3. Usage snapshots populate totals and models per period, distinguish fetched
-- zero from unavailable, and seed live activity before a stream snapshot exists.
do
  local h = newHarness({ decodeTable = {} })
  local payloads = {
    today = {
      totalRequests = 3,
      totalCost = 0.12345,
      totalPromptTokens = 100,
      totalCompletionTokens = 50,
      totalCachedTokens = 10,
      activeRequests = {
        { model = "claude-sonnet", provider = "antigravity", account = "work", count = 2 },
      },
      recentRequests = {
        { model = "claude-sonnet", provider = "antigravity", timestamp = "2026-12-28T10:00:00Z",
          promptTokens = 80, completionTokens = 20, cachedTokens = 5, cost = 0.05, status = "ok" },
      },
      byModel = {
        ["claude-sonnet|antigravity"] = { rawModel = "claude-sonnet", provider = "antigravity",
          requests = 3, promptTokens = 100, completionTokens = 50, cachedTokens = 10,
          cost = 0.12345, lastUsed = "2026-12-28T10:00:00Z" },
        ["gpt-5|openai"] = { rawModel = "gpt-5", provider = "openai",
          requests = 1, promptTokens = 20, completionTokens = 10, cachedTokens = 0,
          cost = 0.5, lastUsed = "2026-12-27T10:00:00Z" },
      },
    },
    ["24h"] = {
      totalRequests = 0, totalCost = 0, totalPromptTokens = 0,
      totalCompletionTokens = 0, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    },
    ["7d"] = {},
  }
  for period, payload in pairs(payloads) do h.decoded[period] = payload end
  h.decoded["today"] = payloads.today
  h.data:setSession("http://localhost:20128", function(accept)
    return { "Accept: " .. accept }
  end)

  local function respondNextStats(period)
    local found = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    assertTrue(#found >= 1, "stats request present for " .. period)
    local call = found[1].call
    if call.done then return end
    call.done = true
    call.callback({ ok = true, status = 200, body = period })
  end

  respondNextStats("today")
  local afterToday = h.data:snapshot()
  assertEqual(afterToday.period_totals.today.requests, 3, "today request total")
  assertEqual(afterToday.period_totals.today.cost, 0.1235, "cost is rounded to four places")
  assertEqual(afterToday.period_totals.today.prompt_tokens, 100, "prompt tokens normalized")
  assertEqual(afterToday.period_totals.today.completion_tokens, 50, "completion tokens normalized")
  assertEqual(afterToday.period_totals.today.cached_tokens, 10, "cached tokens normalized")
  assertEqual(#afterToday.models_usage.today, 2, "models normalized")
  assertEqual(afterToday.models_usage.today[1].model, "gpt-5", "models sorted by cost first")
  assertEqual(afterToday.models_usage.today[1].cost, 0.5, "model cost kept")
  assertEqual(afterToday.models_usage.today[2].model, "claude-sonnet", "second model by cost")
  assertEqual(afterToday.models_usage.today[2].requests, 3, "model requests kept")
  assertEqual(afterToday.models_usage.today[2].prompt_tokens, 100, "model prompt tokens")
  assertEqual(afterToday.models_usage.today[2].completion_tokens, 50, "model completion tokens")
  assertEqual(afterToday.models_usage.today[2].cached_tokens, 10, "model cached tokens")
  assertEqual(afterToday.models_usage.today[2].last_used, "2026-12-28T10:00:00Z", "model last used")
  assertNil(afterToday.period_totals["24h"], "next period is unavailable until fetched")
  assertEqual(afterToday.activity_available, true, "REST activity seeds availability")
  assertEqual(#afterToday.active_requests, 1, "active requests normalized")
  assertEqual(afterToday.active_requests[1].model, "claude-sonnet", "active model")
  assertEqual(afterToday.active_requests[1].provider, "antigravity", "active provider")
  assertEqual(afterToday.active_requests[1].account, "work", "active account")
  assertEqual(afterToday.active_requests[1].count, 2, "active count")
  assertEqual(afterToday.recent_requests[1].prompt_tokens, 80, "recent prompt tokens")
  assertEqual(afterToday.recent_requests[1].completion_tokens, 20, "recent completion tokens")
  assertEqual(afterToday.recent_requests[1].cached_tokens, 5, "recent cached tokens")
  assertEqual(afterToday.last_model, "claude-sonnet", "last model from recent request")
  assertEqual(afterToday.last_provider, "antigravity", "last provider from recent request")
  assertEqual(afterToday.last_timestamp, "2026-12-28T10:00:00Z", "last timestamp from recent request")
  assertEqual(afterToday.busy, true, "active request makes the bar busy")
  assertEqual(afterToday.display_model, "claude-sonnet", "active request supplies display model")
  assertEqual(afterToday.last_fetch_at, 100, "successful usage records fetch time")

  respondNextStats("24h")
  assertNil(afterToday.period_totals["24h"], "earlier snapshot keeps its own period totals map")
  assertNil(afterToday.models_usage["24h"], "earlier snapshot keeps its own models map")
  assertEqual(afterToday.period_totals.today.requests, 3, "earlier snapshot totals remain readable")
  afterToday.period_totals.injected = { requests = 999 }
  local untouched = h.data:snapshot()
  assertNil(untouched.period_totals.injected, "snapshot map edits do not leak into live state")
  local after24 = h.data:snapshot()
  assertEqual(after24.period_totals["24h"].requests, 0, "fetched zero is a real zero")
  assertEqual(#after24.models_usage["24h"], 0, "fetched empty model list is available")

  respondNextStats("7d")
  local after7d = h.data:snapshot()
  assertNil(after7d.period_totals["7d"], "malformed stats do not fabricate zero totals")
  assertNil(after7d.models_usage["7d"], "malformed stats do not fabricate empty models")

  respondNextStats("30d")
  respondNextStats("60d")
  assertSecretsAbsent(h.data:snapshot(), { "session-cookie-secret", "auth_token" }, "usage state")
end

-- 4. Failed first snapshots leave values unavailable instead of presenting zero.
do
  local h = newHarness()
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)[1].call
  stats.callback({ ok = true, status = 500, body = "server error" })
  local providers = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  providers.callback({ ok = false, status = 0, body = "" })
  local state = h.data:snapshot()
  assertNil(state.period_totals.today, "failed stats leave usage unavailable")
  assertEqual(state.activity_available, false, "failed stats leave activity unavailable")
  assertEqual(state.quotas_available, false, "failed provider list leaves quotas unavailable")
  assertNil(state.last_fetch_at, "failed fetch keeps no success time")
end

-- 5. SSE frames distinguish heartbeats and named activity from stats snapshots,
-- prime the last arrival once, and keep busy state bounded by busy_hold_seconds.
do
  local activityJson = '["antigravity","openai"]'
  local firstStatsJson = '{"first":true}'
  local secondStatsJson = '{"second":true}'
  local h = newHarness({
    now = 200,
    config = { busy_hold_seconds = 12 },
    decodeTable = {
      [activityJson] = { "antigravity", "openai" },
      [firstStatsJson] = {
        activeRequests = {
          { model = "claude-sonnet", provider = "antigravity", count = 1 },
        },
        recentRequests = {
          { model = "claude-sonnet", provider = "antigravity",
            timestamp = "2026-12-28T10:00:00Z", promptTokens = 10, completionTokens = 5 },
        },
      },
      [secondStatsJson] = {
        activeRequests = {},
        recentRequests = {
          { model = "gpt-5", provider = "openai", timestamp = "2026-12-28T10:01:00Z",
            promptTokens = 20, completionTokens = 8, cachedTokens = 2, cost = 0.02 },
        },
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]

  -- Heartbeats are liveness only and do not fabricate empty activity data.
  stream.onLine(": ping")
  stream.onLine("")
  local afterPing = h.data:snapshot()
  assertEqual(afterPing.activity_available, false, "heartbeat alone does not mark activity available")
  assertEqual(#afterPing.active_requests, 0, "heartbeat does not invent active requests")

  -- Named activity frames carry provider IDs and must not be applied as stats.
  stream.onLine("event: activity")
  stream.onLine("data: " .. activityJson)
  stream.onLine("")
  local afterActivity = h.data:snapshot()
  assertEqual(#afterActivity.active_providers, 2, "activity frame records active providers")
  assertEqual(afterActivity.active_providers[1], "antigravity", "first active provider")
  assertEqual(afterActivity.active_providers[2], "openai", "second active provider")
  assertEqual(afterActivity.activity_available, false, "activity frame alone does not seed request lists")
  assertNil(afterActivity.period_totals.today, "activity frame cannot overwrite usage totals")

  -- Unknown named events and malformed data are ignored safely.
  stream.onLine("event: custom")
  stream.onLine("data: ignored-json")
  stream.onLine("")
  stream.onLine("data: ")
  stream.onLine("")
  assertEqual(#h.data:snapshot().recent_requests, 0, "unknown event is ignored")

  -- First unnamed stats snapshot primes the stream without starting a hold timer.
  stream.onLine("data: " .. firstStatsJson)
  stream.onLine("")
  local first = h.data:snapshot()
  assertEqual(first.activity_available, true, "stats frame makes activity available")
  assertEqual(first.last_model, "claude-sonnet", "stream recent request sets last model")
  assertEqual(first.last_provider, "antigravity", "stream recent request sets provider")
  assertEqual(first.last_timestamp, "2026-12-28T10:00:00Z", "stream recent request keeps timestamp")
  assertEqual(first.busy, true, "active stream request makes busy")
  assertEqual(first.display_model, "claude-sonnet", "active request model is displayed")
  assertEqual(first.last_fetch_at, 200, "stream snapshot updates fetch time")
  assertEqual(#first.recent_requests, 1, "recent request normalized from stream")

  -- A later new recent request sets a hold that expires after busy_hold_seconds.
  h.setNow(210)
  stream.onLine("data: " .. secondStatsJson)
  stream.onLine("")
  local held = h.data:snapshot()
  assertEqual(#held.active_requests, 0, "no active requests remain")
  assertEqual(held.last_model, "gpt-5", "last model updates from stream")
  assertEqual(held.busy, true, "new recent request holds busy state")
  assertEqual(held.display_model, "gpt-5", "hold displays the last model")
  h.setNow(221)
  h.data:update()
  assertEqual(h.data:snapshot().busy, true, "busy hold is active just before expiry")
  h.setNow(222)
  h.data:update()
  local idle = h.data:snapshot()
  assertEqual(idle.busy, false, "busy hold expires at the configured limit")
  assertEqual(idle.display_model, "gpt-5", "last model remains after hold expires")

  -- A live active request makes busy regardless of hold expiry.
  local activeJson = '{"active":true}'
  h.decoded[activeJson] = {
    activeRequests = { { model = "stream-live", provider = "openai", count = 1 } },
    recentRequests = {},
  }
  stream.onLine("data: " .. activeJson)
  stream.onLine("")
  local active = h.data:snapshot()
  assertEqual(active.busy, true, "live active request is busy")
  assertEqual(active.display_model, "stream-live", "live active model is displayed")

  -- Closing the stream clears live activity (never falsely shown as running)
  -- and a later update reconnects the stream.
  stream.onClose({ ok = true, status = 200 })
  local closed = h.data:snapshot()
  assertEqual(closed.busy, false, "closed stream clears live busy state")
  assertEqual(#closed.active_requests, 0, "closed stream clears active requests")
  assertEqual(closed.last_model, "gpt-5", "last model remains after stream close")
  h.setNow(225)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "stream reconnects after the delay")
  assertEqual(h.streamCalls[2].request.url, "http://localhost:20128/api/usage/stream", "reconnect URL")
end

-- 5b. Large SSE frame lines must strip trailing CR without a pattern scan.
-- Noctalia calls the interrupt hook on every Luau pattern-matcher step, so a
-- gsub scan as long as a full stats frame line can exhaust the callback CPU
-- budget before the frame is even parsed.
do
  local payload = '{"padding":"' .. string.rep("x", 40000) .. '"}'
  local h = newHarness({
    now = 260,
    decodeTable = {
      [payload] = {
        activeRequests = { { model = "stream-live", provider = "openai", count = 1 } },
        recentRequests = {},
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]

  local originalGsub = string.gsub
  local patternScans = 0
  string.gsub = function(...)
    patternScans = patternScans + 1
    return originalGsub(...)
  end
  local ok, err = pcall(function()
    stream.onLine("data: " .. payload .. "\r")
    stream.onLine("\r")
    stream.onLine(": ping\r")
    stream.onLine("")
  end)
  string.gsub = originalGsub
  if not ok then error(err, 0) end

  assertEqual(patternScans, 0, "large SSE lines strip CR without pattern scanning")
  local state = h.data:snapshot()
  assertEqual(state.active_requests[1].model, "stream-live", "large CR-terminated frame is still parsed")
  assertEqual(state.activity_freshness, "fresh", "large CR-terminated frame marks activity fresh")
end

-- 6. Once a stream snapshot is available, stale REST responses do not overwrite live activity.
do
  local streamJson = '{"stream":true}'
  local restJson = '{"rest":true}'
  local h = newHarness({
    decodeTable = {
      [streamJson] = {
        activeRequests = { { model = "live-model", provider = "live-provider", count = 1 } },
        recentRequests = { { model = "live-model", provider = "live-provider", timestamp = "2026-12-28T11:00:00Z" } },
      },
      [restJson] = {
        totalRequests = 5, totalCost = 0.25, totalPromptTokens = 10,
        totalCompletionTokens = 5, totalCachedTokens = 0,
        activeRequests = { { model = "old-rest-model", provider = "old", count = 1 } },
        recentRequests = { { model = "old-rest-model", provider = "old", timestamp = "2026-12-28T09:00:00Z" } },
        byModel = {},
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)[1].call
  h.streamCalls[1].onLine("data: " .. streamJson)
  h.streamCalls[1].onLine("")
  stats.callback({ ok = true, status = 200, body = restJson })
  local state = h.data:snapshot()
  assertEqual(state.period_totals.today.requests, 5, "REST still provides period totals")
  assertEqual(state.active_requests[1].model, "live-model", "REST does not overwrite stream active requests")
  assertEqual(state.recent_requests[1].model, "live-model", "REST does not overwrite stream recent requests")
  assertEqual(state.last_model, "live-model", "last model stays from live stream")
end

-- 7. Quotas keep active accounts in dashboard order, aggregate Antigravity
-- families, preserve unlimited/reset metadata, and mark failed accounts unavailable.
do
  local providersJson = "providers-payload"
  local h = newHarness({
    now = 300,
    decodeTable = {
      [providersJson] = {
        connections = {
          { id = "inactive", provider = "openai", name = "Inactive", isActive = false },
          { id = "conn-a", provider = "antigravity", name = "Antigravity Work", isActive = true },
          { id = "conn-b", provider = "openai", name = "OpenAI Personal", isActive = true },
          { id = "conn-d", provider = "antigravity", name = "Antigravity Backup", isActive = true },
        },
      },
      ["quota-a"] = {
        plan = "Pro",
        quotas = {
          gemini_session = { displayName = "Gemini (5h)", used = 40, total = 100, remainingPercentage = 60, resetAt = "2026-12-28T15:00:00Z" },
          gemini_weekly = { displayName = "Gemini Weekly", used = 10, total = 100, remainingPercentage = 90 },
          claude_gpt_session = { displayName = "Claude & GPT (5h)", used = 20, total = 100, remainingPercentage = 80 },
          claude_gpt_weekly = { displayName = "Claude & GPT Weekly", used = 30, total = 100, remainingPercentage = 70 },
          ["gemini-3-flash"] = { displayName = "Gemini Flash", used = 5, total = 100 },
          ["image-gemini"] = { displayName = "Gemini Image", used = 2, total = 20, remainingPercentage = 90 },
          ["claude-sonnet"] = { displayName = "Claude Sonnet", used = 1, total = 100 },
        },
      },
      ["quota-b"] = {
        plan = "Plus",
        quotas = {
          codex = { displayName = "Codex", used = 60, total = 100, resetAt = "2026-12-28T18:00:00Z" },
          unlimited = { displayName = "Unlimited Pool", unlimited = true },
        },
      },
      ["quota-d"] = {
        plan = "Free",
        quotas = {
          gemini_session = { displayName = "Gemini (5h)", used = 5, total = 100, remainingPercentage = 95 },
        },
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local providersCall = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  providersCall.callback({ ok = true, status = 200, body = providersJson })
  local quotaA = findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/conn-a" end)[1].call
  assertTrue(quotaA ~= nil, "first active connection quota is requested")
  assertEqual(#findHttp(h, function(request) return contains(request.url, "/api/usage/inactive") end), 0, "inactive connection is skipped")
  quotaA.callback({ ok = true, status = 200, body = "quota-a" })
  local quotaD = findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/conn-d" end)[1].call
  assertTrue(quotaD ~= nil, "next active connection request is sequential")
  quotaD.callback({ ok = true, status = 200, body = "quota-d" })
  local quotaB = findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/conn-b" end)[1].call
  assertTrue(quotaB ~= nil, "second provider connection is requested")
  quotaB.callback({ ok = false, status = 0, body = "" })
  local state = h.data:snapshot()
  assertEqual(state.quotas_available, true, "quota snapshot is available")
  assertEqual(state.quota_fetched_at, nil, "partial failed quota refresh does not record a successful snapshot time")
  assertEqual(#state.quotas, 3, "active connections retained in provider order")
  assertEqual(state.quotas[1].id, "conn-a", "first provider keeps first connection")
  assertEqual(state.quotas[2].id, "conn-d", "first provider keeps second connection")
  assertEqual(state.quotas[3].id, "conn-b", "second provider follows")
  assertEqual(state.quotas[1].name, "Antigravity Work", "connection name normalized")
  assertEqual(state.quotas[1].plan, "Pro", "plan kept")
  assertEqual(state.quotas[1].available, true, "successful quota marked available")
  assertEqual(#state.quotas[1].quotas, 5, "Antigravity aggregated to summary rows")
  local eq = state.quotas[1].quotas
  assertEqual(eq[1].display_name, "Gemini (5h)", "Antigravity Gemini session first")
  assertEqual(eq[1].used, 40, "quota used normalized")
  assertEqual(eq[1].total, 100, "quota total normalized")
  assertEqual(eq[1].remaining_percentage, 60, "quota remaining percentage kept")
  assertEqual(eq[1].reset_at, "2026-12-28T15:00:00Z", "quota reset kept")
  assertEqual(eq[2].display_name, "Claude & GPT (5h)", "Antigravity Claude/GPT session second")
  assertEqual(eq[3].display_name, "Gemini Image", "image quota third")
  assertEqual(eq[4].display_name, "Gemini Weekly", "Gemini weekly fourth")
  assertEqual(eq[5].display_name, "Claude & GPT Weekly", "Claude/GPT weekly fifth")
  assertEqual(state.quotas[2].quotas[1].display_name, "Gemini (5h)", "backup account summary")
  assertEqual(state.quotas[3].available, false, "failed account quota is unavailable")
  assertEqual(#state.quotas[3].quotas, 0, "failed account does not fabricate zero quotas")
  assertEqual(state.period_totals.today, nil, "quota requests do not fabricate usage")
end

-- 7b. A 0.6.5 connection whose provider has no usage API reports that fact as
-- HTTP 200 JSON message without quotas; it stays unavailable per account
-- without turning the complete quota snapshot stale or reconnecting.
do
  local providersJson = "providers-unsupported"
  local unsupportedJson = "quota-unsupported"
  local h = newHarness({
    now = 350,
    decodeTable = {
      [providersJson] = {
        connections = {
          { id = "supported", provider = "codex", name = "Codex", isActive = true },
          { id = "custom-a", provider = "openai-compatible-chat-a", name = "Custom A", isActive = true },
          { id = "custom-b", provider = "openai-compatible-chat-b", name = "Custom B", isActive = true },
        },
      },
      [unsupportedJson] = { message = "Usage not available for this connection" },
      ["quota-supported"] = {
        plan = "Pro",
        quotas = {
          codex = { displayName = "Codex", used = 20, total = 100, remainingPercentage = 80 },
        },
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
    .callback({ ok = true, status = 200, body = providersJson })
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/supported" end)[1].call
    .callback({ ok = true, status = 200, body = "quota-supported" })
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/custom-a" end)[1].call
    .callback({ ok = true, status = 200, body = unsupportedJson })
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/custom-b" end)[1].call
    .callback({ ok = true, status = 200, body = unsupportedJson })

  local state = h.data:snapshot()
  assertEqual(state.quotas_available, true, "unsupported accounts still form an available quota snapshot")
  assertEqual(state.quotas_freshness, "fresh", "unsupported accounts do not stale the quota snapshot")
  assertEqual(state.quotas_reason, nil, "unsupported accounts record no quota failure reason")
  assertEqual(state.reconnecting, false, "unsupported accounts do not report reconnecting")
  assertEqual(#state.quotas, 3, "all active connections remain listed")
  assertEqual(state.quotas[1].available, true, "supported account has quota data")
  assertEqual(state.quotas[1].freshness, "fresh", "supported account is fresh")
  assertEqual(state.quotas[2].available, false, "unsupported account is unavailable")
  assertEqual(state.quotas[2].freshness, "unavailable", "unsupported account freshness is unavailable")
  assertEqual(state.quotas[2].stale, false, "unsupported account is not marked stale")
  assertEqual(#state.quotas[2].quotas, 0, "unsupported account fabricates no quota rows")
  assertEqual(state.quotas[3].available, false, "second unsupported account is unavailable")
  assertEqual(state.quotas[3].freshness, "unavailable", "second unsupported account freshness is unavailable")

  h.setNow(352)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end), 1,
    "unsupported accounts do not trigger failure backoff retries")
end

-- 8. Other provider quotas sort deterministically, mark unavailable responses,
-- and quota-only refresh replaces the snapshot with bounded sequential requests.
do
  local providersJson = "providers-two"
  local h = newHarness({
    now = 400,
    decodeTable = {
      [providersJson] = {
        connections = {
          { id = "c1", provider = "openai", name = "OpenAI", isActive = true },
        },
      },
      ["quota-one"] = {
        plan = "Team",
        quotas = {
          zeta = { displayName = "Zeta", used = 1, total = 10, remainingPercentage = 90 },
          alpha = { displayName = "Alpha", used = 9, total = 10, remainingPercentage = 10 },
          unlimited = { displayName = "Unlimited", unlimited = true },
        },
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local providers = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  providers.callback({ ok = true, status = 200, body = providersJson })
  local quota = findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/c1" end)[1].call
  quota.callback({ ok = true, status = 200, body = "quota-one" })
  local state = h.data:snapshot()
  assertEqual(#state.quotas[1].quotas, 3, "all provider quotas retained")
  assertEqual(state.quotas[1].quotas[1].id, "alpha", "other provider quotas sort by id")
  assertEqual(state.quotas[1].quotas[2].id, "unlimited", "unlimited quota sorted by id")
  assertEqual(state.quotas[1].quotas[2].unlimited, true, "unlimited flag normalized")
  assertNil(state.quotas[1].quotas[2].used, "missing quota used stays unavailable")
  assertNil(state.quotas[1].quotas[2].total, "missing quota total stays unavailable")
  assertEqual(state.quotas[1].quotas[3].id, "zeta", "zeta quota last")

  h.data:refreshQuotas()
  local providersAgain = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)
  assertEqual(#providersAgain, 2, "quota-only refresh requests provider list again")
  providersAgain[2].call.callback({ ok = true, status = 200, body = "not-valid-json" })
  local afterFailure = h.data:snapshot()
  assertEqual(#afterFailure.quotas, 1, "failed refresh keeps last known quotas")
  assertEqual(afterFailure.quotas[1].id, "c1", "kept quota snapshot remains")
end

-- 9. Unauthorized snapshots and streams notify once and stop bounded work;
-- per-connection quota authorization failures stay local to that account.
do
  local providersJson = "providers-unauth"
  local h = newHarness({
    decodeTable = {
      [providersJson] = {
        connections = { { id = "c1", provider = "openai", name = "OpenAI", isActive = true } },
      },
    },
  })
  local unauthorized = {}
  h.data:setOnUnauthorized(function(reason)
    unauthorized[#unauthorized + 1] = reason
  end)
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)[1].call
  stats.callback({ ok = true, status = 401, body = "denied" })
  assertEqual(#unauthorized, 1, "401 stats notifies authentication loss")
  assertTrue(contains(tostring(unauthorized[1]), "Session"), "safe session reason")
  assertNil(h.data:snapshot().period_totals.today, "unauthorized stats stay unavailable")
  assertEqual(h.data:refresh(), false, "stopped session cannot refresh")

  local providersH = newHarness()
  local unauthorizedProviders = {}
  providersH.data:setOnUnauthorized(function(reason) unauthorizedProviders[#unauthorizedProviders + 1] = reason end)
  providersH.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local providersCall = findHttp(providersH, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  providersCall.callback({ ok = true, status = 403, body = "denied" })
  assertEqual(#unauthorizedProviders, 1, "403 providers notifies authentication loss")

  local quotaH = newHarness({
    decodeTable = {
      [providersJson] = {
        connections = { { id = "c1", provider = "openai", name = "OpenAI", isActive = true } },
      },
    },
  })
  local unauthorizedQuota = {}
  quotaH.data:setOnUnauthorized(function(reason) unauthorizedQuota[#unauthorizedQuota + 1] = reason end)
  quotaH.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local qProviders = findHttp(quotaH, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  qProviders.callback({ ok = true, status = 200, body = providersJson })
  local qQuota = findHttp(quotaH, function(request) return request.url == "http://localhost:20128/api/usage/c1" end)[1].call
  qQuota.callback({ ok = true, status = 401, body = "provider credential expired" })
  assertEqual(#unauthorizedQuota, 0, "per-connection quota 401 is not dashboard session loss")
  assertEqual(quotaH.data:snapshot().quotas[1].available, false, "quota account is marked unavailable")

  local streamH = newHarness()
  local unauthorizedStream = {}
  streamH.data:setOnUnauthorized(function(reason) unauthorizedStream[#unauthorizedStream + 1] = reason end)
  streamH.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  streamH.streamCalls[1].onClose({ ok = true, status = 401 })
  assertEqual(#unauthorizedStream, 1, "stream 401 notifies authentication loss")
  assertEqual(#streamH.streamCalls, 1, "stream does not immediately reconnect after auth loss")
end

-- 10. Manual refresh abandons stale work and restarts the stream; periodic
-- update polling uses a bounded interval and ignores superseded callbacks.
do
  local h = newHarness({ now = 100 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local oldStats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)[1].call
  local oldProviders = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  local firstStream = h.streamCalls[1]
  assertEqual(h.data:refresh(), true, "manual refresh accepted while connected")
  assertTrue(firstStream.wasStopped == true, "manual refresh stops the previous stream")
  assertEqual(#h.streamCalls, 2, "manual refresh starts a new stream")
  local statsCalls = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertEqual(#statsCalls, 2, "manual refresh starts fresh usage requests")
  local providersCalls = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)
  assertEqual(#providersCalls, 2, "manual refresh starts fresh quota requests")
  h.decoded["stale"] = { totalRequests = 99, totalCost = 1, totalPromptTokens = 1, totalCompletionTokens = 1, totalCachedTokens = 0 }
  h.decoded["live"] = { activeRequests = {}, recentRequests = {} }
  oldStats.callback({ ok = true, status = 200, body = "stale" })
  oldProviders.callback({ ok = true, status = 200, body = "stale" })
  assertNil(h.data:snapshot().period_totals.today, "superseded stats callback is ignored")
  assertEqual(h.data:snapshot().quotas_available, false, "superseded quota callback is ignored")

  -- Periodic poll interval is max(6, refresh_seconds * 6): 30s for the default 5s.
  -- The scheduled poll does not supersede the active refresh cycle.
  local beforePollStats = #findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  h.setNow(130)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end), beforePollStats,
    "active refresh cycle is not superseded by a scheduled poll")

  -- Keep the refreshed stream healthy with an in-deadline snapshot before
  -- testing the normal poll interval later; late callbacks are rejected.
  local liveStream = h.streamCalls[2]
  h.decoded["live"] = { activeRequests = {}, recentRequests = {} }
  liveStream.onLine("data: live")
  liveStream.onLine("")

  -- Complete the refresh cycle so the next poll deadline is scheduled normally.
  for _, period in ipairs(ObserverData.PERIODS) do
    local requests = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    local call = requests[#requests] and requests[#requests].call
    assertTrue(call ~= nil, "refresh placed stats request for " .. period)
    call.callback({ ok = true, status = 200, body = "stale" })
  end
  local providerCalls = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)
  providerCalls[#providerCalls].call.callback({ ok = true, status = 200, body = { connections = {} } })

  h.setNow(150)
  liveStream.onLine("data: live")
  liveStream.onLine("")
  liveStream.onLine(": ping")
  liveStream.onLine("")
  h.setNow(159)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end), beforePollStats,
    "poll not due before interval")
  h.setNow(160)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end), beforePollStats + 1,
    "poll runs at interval after active cycle completes")
  h.data:stop()
  assertEqual(h.data:refresh(), false, "stopped data controller does not refresh")
  local stoppedStream = h.streamCalls[#h.streamCalls]
  stoppedStream.onLine("data: " .. '{"ignored":true}')
  assertEqual(#h.data:snapshot().active_requests, 0, "stopped stream lines are ignored")
  h.data:reset()
  local reset = h.data:snapshot()
  assertNil(reset.period_totals.today, "reset clears usage")
  assertEqual(reset.quotas_available, false, "reset clears quota availability")
end

-- 11. configured refresh interval and busy hold are read from settings and bounded.
do
  local h = newHarness({ now = 50, config = { refresh_seconds = 2, busy_hold_seconds = 3 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  for _, period in ipairs(ObserverData.PERIODS) do
    local requests = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    local call = requests[#requests] and requests[#requests].call
    assertTrue(call ~= nil, "initial stats request for " .. period)
    call.callback({ ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0, totalPromptTokens = 1,
      totalCompletionTokens = 1, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local initialProviders = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  initialProviders.callback({ ok = true, status = 200, body = { connections = {} } })
  h.setNow(61)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end), 1, "short refresh interval waits at least six seconds")
  h.setNow(62)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end), 2, "short refresh interval polls at its interval")

  local h2 = newHarness({ now = 100, config = { busy_hold_seconds = 999 } })
  local state = h2.data:snapshot()
  assertEqual(state.busy, false, "clamped settings keep fresh state idle")
end

-- 11. Snapshots deep-isolate nested tables from live state and other snapshots.
do
  local statsJson = "snapshot-stats"
  local streamJson = "snapshot-stream"
  local streamJson2 = "snapshot-stream-2"
  local providersJson = "snapshot-providers"
  local quotaJson = "snapshot-quota"
  local h = newHarness({
    now = 500,
    decodeTable = {
      ['["openai"]'] = { "openai" },
      [streamJson] = {
        activeRequests = { { model = "active-1", provider = "openai", account = "work", count = 1 } },
        recentRequests = {
          { model = "recent-1", provider = "openai", timestamp = "2026-12-28T10:00:00Z",
            promptTokens = 10, completionTokens = 5, cachedTokens = 1, cost = 0.01, status = "ok" },
        },
      },
      [streamJson2] = {
        activeRequests = { { model = "active-2", provider = "openai", account = "work", count = 1 } },
        recentRequests = {
          { model = "recent-2", provider = "openai", timestamp = "2026-12-28T10:01:00Z",
            promptTokens = 20, completionTokens = 6, status = "ok" },
        },
      },
      [statsJson] = {
        totalRequests = 5, totalCost = 1.5, totalPromptTokens = 100,
        totalCompletionTokens = 20, totalCachedTokens = 5,
        activeRequests = {}, recentRequests = {},
        byModel = {
          ["model-key"] = { rawModel = "model-name", provider = "openai", requests = 5,
            promptTokens = 100, completionTokens = 20, cachedTokens = 5, cost = 1.5,
            lastUsed = "2026-12-28T10:00:00Z" },
        },
      },
      [providersJson] = {
        connections = { { id = "conn-a", provider = "openai", name = "Conn A", isActive = true } },
      },
      [quotaJson] = {
        plan = "Pro",
        quotas = {
          quota_1 = { displayName = "Quota One", used = 30, total = 100,
            remainingPercentage = 70, resetAt = "2026-12-30T00:00:00Z" },
        },
      },
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  stream.onLine("event: activity")
  stream.onLine('data: ["openai"]')
  stream.onLine("")
  stream.onLine("data: " .. streamJson)
  stream.onLine("")
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/stats?period=today" end)[1]
    .call.callback({ ok = true, status = 200, body = statsJson })
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1]
    .call.callback({ ok = true, status = 200, body = providersJson })
  findHttp(h, function(request) return request.url == "http://localhost:20128/api/usage/conn-a" end)[1]
    .call.callback({ ok = true, status = 200, body = quotaJson })

  local snap1 = h.data:snapshot()
  assertEqual(snap1.period_totals.today.requests, 5, "snapshot has period totals")
  assertEqual(snap1.models_usage.today[1].requests, 5, "snapshot has model usage")
  assertEqual(snap1.active_requests[1].model, "active-1", "snapshot has active request")
  assertEqual(snap1.recent_requests[1].model, "recent-1", "snapshot has recent request")
  assertEqual(snap1.quotas[1].quotas[1].used, 30, "snapshot has quota row")
  assertEqual(snap1.period_freshness.today, "fresh", "snapshot has period freshness")

  snap1.period_totals.today.requests = 999
  snap1.period_totals.extra = { requests = 1 }
  snap1.models_usage.today[1].requests = 888
  snap1.models_usage.extra = {}
  snap1.active_requests[1].model = "mutated-active"
  snap1.recent_requests[1].model = "mutated-recent"
  snap1.active_providers[1] = "mutated-provider"
  table.insert(snap1.active_providers, "extra-provider")
  snap1.quotas[1].name = "Mutated Conn"
  snap1.quotas[1].quotas[1].used = 777
  snap1.period_freshness.today = "mutated"

  local snap2 = h.data:snapshot()
  assertEqual(snap2.period_totals.today.requests, 5, "snapshot totals mutation does not reach live state")
  assertNil(snap2.period_totals.extra, "snapshot map key addition does not reach live state")
  assertEqual(snap2.models_usage.today[1].requests, 5, "snapshot model mutation does not reach live state")
  assertNil(snap2.models_usage.extra, "snapshot models map key addition does not reach live state")
  assertEqual(snap2.active_requests[1].model, "active-1", "snapshot active list mutation does not reach live state")
  assertEqual(snap2.recent_requests[1].model, "recent-1", "snapshot recent list mutation does not reach live state")
  assertEqual(snap2.active_providers[1], "openai", "snapshot provider mutation does not reach live state")
  assertEqual(#snap2.active_providers, 1, "snapshot provider list length is isolated")
  assertEqual(snap2.quotas[1].name, "Conn A", "snapshot quota entry mutation does not reach live state")
  assertEqual(snap2.quotas[1].quotas[1].used, 30, "snapshot quota row mutation does not reach live state")
  assertEqual(snap2.period_freshness.today, "fresh", "snapshot freshness mutation does not reach live state")

  local beforeUpdate = h.data:snapshot()
  stream.onLine("data: " .. streamJson2)
  stream.onLine("")
  local latest = h.data:snapshot()
  assertEqual(latest.active_requests[1].model, "active-2", "later stream frame updates live active request")
  assertEqual(latest.recent_requests[1].model, "recent-2", "later stream frame updates live recent request")
  assertEqual(beforeUpdate.active_requests[1].model, "active-1", "earlier snapshot keeps its active request")
  assertEqual(beforeUpdate.recent_requests[1].model, "recent-1", "earlier snapshot keeps its recent request")
  assertEqual(snap2.active_requests[1].model, "active-1", "other snapshot remains isolated from live updates")
end

-- 12. REST snapshots reconcile a dropped stream completion event without
-- letting an older REST response overwrite a newer stream snapshot.
do
  local function activitySnapshot(activeModel, recentModel, timestamp)
    local active = {}
    if activeModel ~= nil then
      active[1] = { model = activeModel, provider = "openai", count = 1 }
    end
    local recent = {}
    if recentModel ~= nil then
      recent[1] = { model = recentModel, provider = "openai", timestamp = timestamp }
    end
    return { activeRequests = active, recentRequests = recent }
  end
  local function statsSnapshot(requests, activeModel, recentModel, timestamp)
    local active = {}
    if activeModel ~= nil then
      active[1] = { model = activeModel, provider = "openai", count = 1 }
    end
    local recent = {}
    if recentModel ~= nil then
      recent[1] = { model = recentModel, provider = "openai", timestamp = timestamp }
    end
    return {
      totalRequests = requests,
      totalCost = 0.5,
      totalPromptTokens = 10,
      totalCompletionTokens = 5,
      totalCachedTokens = 0,
      activeRequests = active,
      recentRequests = recent,
      byModel = {},
    }
  end

  local function findPendingStats(h, period)
    local list = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    for _, item in ipairs(list) do
      if not item.call.done then return item.call end
    end
    return nil
  end
  local function respondStatsCycle(h, payload)
    for _, period in ipairs(ObserverData.PERIODS) do
      local call = findPendingStats(h, period)
      assertTrue(call ~= nil, "pending stats request for " .. period)
      call.done = true
      call.callback({ ok = true, status = 200, body = payload })
    end
  end
  local function respondEmptyQuotas(h)
    local providers = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/providers"
    end)
    local call = providers[#providers] and providers[#providers].call
    assertTrue(call ~= nil and not call.done, "pending provider request")
    call.done = true
    call.callback({ ok = true, status = 200, body = { connections = {} } })
  end
  local function sendStreamFrame(stream, dataKey)
    stream.onLine("data: " .. dataKey)
    stream.onLine("")
  end

  local h = newHarness({
    now = 1000,
    decodeTable = {
      ["stream-running"] = activitySnapshot("stream-active", "stream-active", "2026-12-28T10:00:00Z"),
      ["stream-newer"] = activitySnapshot("stream-newer", "stream-newer", "2026-12-28T10:02:00Z"),
    },
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, statsSnapshot(1, nil, nil, nil))
  respondEmptyQuotas(h)
  local stream = h.streamCalls[1]
  sendStreamFrame(stream, "stream-running")
  local running = h.data:snapshot()
  assertEqual(running.active_requests[1].model, "stream-active", "stream active request is live")
  assertEqual(running.busy, true, "stream active request is busy")

  -- A dropped completion event leaves the old active request in place until
  -- the next REST snapshot reconciles it.
  h.setNow(1030)
  h.data:update()
  respondEmptyQuotas(h)
  respondStatsCycle(h, statsSnapshot(2, nil, "rest-completed", "2026-12-28T10:01:00Z"))
  local reconciled = h.data:snapshot()
  assertEqual(#reconciled.active_requests, 0, "REST latest clears dropped stream completion")
  assertEqual(reconciled.busy, false, "REST completion clears busy state")
  assertEqual(reconciled.last_model, "rest-completed", "REST completion advances last model")
  assertEqual(reconciled.recent_requests[1].model, "rest-completed", "REST completion updates recent request")
  assertEqual(reconciled.activity_freshness, "fresh", "reconciled activity remains fresh")

  -- If a stream snapshot arrives after REST dispatch, the older REST response
  -- cannot overwrite the newer stream state. Keep line liveness within the
  -- 35 s deadline before the race clock advances.
  h.setNow(1025)
  stream.onLine(": ping")
  stream.onLine("")
  h.setNow(1050)
  stream.onLine(": ping")
  stream.onLine("")
  h.setNow(1060)
  h.data:update()
  local olderRest = findPendingStats(h, "today")
  assertTrue(olderRest ~= nil, "poll stat request started before newer stream snapshot")
  sendStreamFrame(stream, "stream-newer")
  olderRest.done = true
  olderRest.callback({ ok = true, status = 200, body = statsSnapshot(99, "stale-rest", "stale-rest", "2026-12-28T09:59:00Z") })
  local race = h.data:snapshot()
  assertEqual(race.active_requests[1].model, "stream-newer", "newer stream snapshot is not overwritten by older REST")
  assertEqual(race.last_model, "stream-newer", "newer stream recent state is not overwritten by older REST")
  assertEqual(race.busy, true, "newer stream active state remains busy")
  assertEqual(race.period_totals.today.requests, 99, "newer REST totals still apply independently")

  -- The next period request is dispatched after the newer stream snapshot, so
  -- its REST snapshot is newer than the stream frame and may reconcile it.
  local nextRest = findPendingStats(h, "24h")
  assertTrue(nextRest ~= nil, "next sequential REST request is dispatched individually")
  nextRest.done = true
  nextRest.callback({ ok = true, status = 200, body = statsSnapshot(100, nil, "dispatch-rest", "2026-12-28T10:03:00Z") })
  local perDispatch = h.data:snapshot()
  assertEqual(#perDispatch.active_requests, 0, "REST dispatched after stream snapshot reconciles activity")
  assertEqual(perDispatch.last_model, "dispatch-rest", "individually dispatched REST snapshot updates live model")
  h.setNow(1073)
  h.data:update()
  assertEqual(h.data:snapshot().busy, false, "REST completion busy state expires after the hold window")
end

-- 13. A REST callback dispatched before a stream outage may apply usage totals
-- but must not restore stale activity or overwrite cleared stream state.
do
  local function statsBody(requests, activeModel, recentModel, timestamp)
    local active = {}
    if activeModel ~= nil then active[1] = { model = activeModel, provider = "openai", count = 1 } end
    local recent = {}
    if recentModel ~= nil then
      recent[1] = { model = recentModel, provider = "openai", timestamp = timestamp }
    end
    return {
      totalRequests = requests, totalCost = 0.5, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = active, recentRequests = recent, byModel = {},
    }
  end
  local function pendingStats(h, period)
    local list = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    for _, item in ipairs(list) do
      if not item.call.done then return item.call end
    end
    return nil
  end

  local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  for _, period in ipairs(ObserverData.PERIODS) do
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "initial stats request for " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = statsBody(1, nil, nil, nil) })
  end
  local providers = findHttp(h, function(request) return request.url == "http://localhost:20128/api/providers" end)[1].call
  providers.done = true
  providers.callback({ ok = true, status = 200, body = { connections = {} } })
  local stream = h.streamCalls[1]
  local streamKey = "live-pre-outage-snapshot"
  h.decoded[streamKey] = {
    activeRequests = { { model = "live-pre-outage", provider = "openai", count = 1 } },
    recentRequests = { { model = "live-pre-outage", provider = "openai", timestamp = "2026-12-28T10:00:00Z" } },
  }
  stream.onLine("data: " .. streamKey)
  stream.onLine("")
  local baseline = h.data:snapshot()
  assertEqual(baseline.activity_freshness, "fresh", "baseline stream activity fresh")
  assertEqual(baseline.busy, true, "baseline active request busy")

  h.setNow(1012)
  stream.onLine(": ping")
  stream.onLine("")
  h.data:update()
  local oldRest = pendingStats(h, "today")
  assertTrue(oldRest ~= nil, "pre-outage REST dispatch started")
  stream.onClose({ ok = true, status = 200 })
  local stale = h.data:snapshot()
  assertEqual(stale.activity_freshness, "stale", "stream close marks activity stale")
  assertEqual(#stale.active_requests, 0, "stream close clears active activity")

  oldRest.done = true
  oldRest.callback({
    ok = true,
    status = 200,
    body = statsBody(9, "stale-rest-model", "stale-rest-model", "2026-12-28T09:00:00Z"),
  })
  local afterOld = h.data:snapshot()
  assertEqual(afterOld.period_totals.today.requests, 9, "older callback still applies usage totals")
  assertEqual(#afterOld.active_requests, 0, "older callback cannot restore active requests after outage")
  assertEqual(afterOld.busy, false, "older callback cannot restore busy state after outage")
  assertEqual(afterOld.last_model, "live-pre-outage", "older callback cannot overwrite last model after outage")
  assertEqual(afterOld.activity_freshness, "stale", "older callback keeps activity stale")
  assertEqual(afterOld.activity_reconnecting, true, "older callback keeps stream reconnecting")
end

-- 14. A partially failed first usage cycle with a valid retained period is
-- stale rather than unavailable, while aggregate success time remains distinct.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local function pendingStats(period)
    local list = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    for _, item in ipairs(list) do
      if not item.call.done then return item.call end
    end
    return nil
  end
  local today = pendingStats("today")
  assertTrue(today ~= nil, "initial today request starts")
  today.done = true
  today.callback({ ok = true, status = 200, body = {
    totalRequests = 7, totalCost = 0.7, totalPromptTokens = 70,
    totalCompletionTokens = 35, totalCachedTokens = 0,
    activeRequests = {}, recentRequests = {}, byModel = {},
  } })
  local day24 = pendingStats("24h")
  assertTrue(day24 ~= nil, "second period request starts")
  day24.done = true
  day24.callback({ ok = true, status = 200, body = {} })
  for _, period in ipairs({ "7d", "30d", "60d" }) do
    local call = pendingStats(period)
    assertTrue(call ~= nil, "remaining period request starts for " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = {
      totalRequests = 8, totalCost = 0.8, totalPromptTokens = 80,
      totalCompletionTokens = 40, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local partial = h.data:snapshot()
  assertEqual(partial.period_totals.today.requests, 7, "valid first period retained")
  assertEqual(partial.period_freshness.today, "fresh", "valid first period remains fresh")
  assertEqual(partial.usage_freshness, "stale", "partial first cycle is stale from retained period data")
  assertEqual(partial.usage_updated_at, nil, "partial first cycle keeps aggregate success time unavailable")
  assertEqual(partial.usage_reason ~= nil, true, "partial first cycle records failure reason")
  assertEqual(partial.reconnecting, true, "partial first cycle reports reconnecting")
end

-- 15. Only known 9Router 0.6.5 unsupported quota messages are local and
-- non-retrying; transient or unrecognized messages stay failures.
do
  local knownUnsupported = {
    "Usage not available for this connection",
    "Usage API not implemented for custom-provider.v2",
    "OpenAI exposes no quota API for Sign in with ChatGPT. Check plan usage at https://chatgpt.com/settings/usage.",
  }
  local transientOrUnknown = {
    "Codex connected. Usage API temporarily unavailable (503).",
    "OpenRouter usage API error (429)",
    "Usage API not implemented for ",
    "Usage API not implemented for bad provider",
    "Usage not available for this connection.",
  }
  local function quotaSnapshotFor(message)
    local h = newHarness({ now = 1000 })
    h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
    local providers = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/providers"
    end)[1].call
    providers.callback({ ok = true, status = 200, body = {
      connections = { { id = "c1", provider = "chatgpt", name = "ChatGPT", isActive = true } },
    } })
    local quota = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/c1"
    end)[1].call
    quota.callback({ ok = true, status = 200, body = { message = message } })
    return h
  end
  for _, message in ipairs(knownUnsupported) do
    local h = quotaSnapshotFor(message)
    local state = h.data:snapshot()
    assertTrue(state.quotas_freshness == "fresh" or state.quotas_freshness == "stale",
      "known unsupported message stays local: " .. message)
    assertEqual(state.quotas[1].available, false, "known unsupported account unavailable: " .. message)
    assertEqual(state.reconnecting, false, "known unsupported message does not reconnect: " .. message)
    assertEqual(state.quotas_reason, nil, "known unsupported message records no failure: " .. message)
    h.setNow(1002)
    h.data:update()
    assertEqual(#findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/providers"
    end), 1, "known unsupported message does not retry: " .. message)
  end
  for _, message in ipairs(transientOrUnknown) do
    local h = quotaSnapshotFor(message)
    local state = h.data:snapshot()
    assertEqual(state.quotas_freshness, "unavailable", "unknown or transient quota message fails: " .. message)
    assertEqual(state.quotas[1].available, false, "failed unknown account unavailable: " .. message)
    assertEqual(state.reconnecting, true, "unknown quota failure reports reconnecting: " .. message)
    assertTrue(state.quotas_reason ~= nil, "unknown quota failure records reason: " .. message)
  end
end

-- 15b. 9Router 0.6.5 Codex 401 is a paced account-local failure: success→401
-- preserves that account's rows and timestamp stale, stays not globally
-- reconnecting, and 401→recovery restores fresh values.
do
  local providersJson = "providers-codex"
  local aQuota = "codex-a-quota"
  local bInitial = "codex-b-initial"
  local bDown = "codex-b-down"
  local bRecovered = "codex-b-recovered"
  local h = newHarness({
    now = 1000,
    decodeTable = {
      [providersJson] = { connections = {
        { id = "codex-a", provider = "codex", name = "Codex A", isActive = true },
        { id = "codex-b", provider = "codex", name = "Codex B", isActive = true },
      } },
      [aQuota] = {
        plan = "Pro",
        quotas = {
          session = { displayName = "Session", used = 12, total = 100, remainingPercentage = 88 },
        },
      },
      [bInitial] = {
        plan = "Team",
        quotas = {
          weekly = { displayName = "Weekly", used = 25, total = 50, remainingPercentage = 50 },
        },
      },
      [bDown] = {
        message = "Codex connected. Usage API temporarily unavailable (401).",
      },
      [bRecovered] = {
        plan = "Team",
        quotas = {
          weekly = { displayName = "Weekly", used = 35, total = 50, remainingPercentage = 30 },
        },
      },
      ["idle-snapshot"] = { activeRequests = {}, recentRequests = {} },
    },
  })
  local providersUrl = "http://localhost:20128/api/providers"
  local function pending(callList, url)
    for index = #callList, 1, -1 do
      local call = callList[index].call
      if call.request.url == url and not call.used then return call end
    end
    return nil
  end
  local function respondQuotaCycle(aBody, bBody, at)
    h.setNow(at)
    local providers = pending(findHttp(h, function(request) return request.url == providersUrl end), providersUrl)
    assertTrue(providers ~= nil, "providers request pending at " .. at)
    providers.used = true
    providers.callback({ ok = true, status = 200, body = providersJson })
    local a = pending(findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/codex-a"
    end), "http://localhost:20128/api/usage/codex-a")
    local b = pending(findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/codex-b"
    end), "http://localhost:20128/api/usage/codex-b")
    assertTrue(a ~= nil and b ~= nil, "account quota requests pending at " .. at)
    a.used = true
    a.callback({ ok = true, status = 200, body = aBody })
    b.used = true
    b.callback({ ok = true, status = 200, body = bBody })
  end

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.streamCalls[1].onLine("data: idle-snapshot")
  h.streamCalls[1].onLine("")
  respondQuotaCycle(aQuota, bInitial, 1000)
  local baseline = h.data:snapshot()
  assertEqual(baseline.quotas_freshness, "fresh", "both Codex accounts start fresh")
  assertEqual(baseline.quotas[2].quotas[1].used, 25, "Codex B initial quota value")
  assertEqual(baseline.quotas[2].updated_at, 1000, "Codex B initial timestamp")
  assertEqual(baseline.quota_fetched_at, 1000, "initial quota snapshot timestamp")

  h.setNow(1010)
  assertTrue(h.data:refreshQuotas(), "quota refresh accepted")
  respondQuotaCycle(aQuota, bDown, 1010)
  local stale = h.data:snapshot()
  assertEqual(stale.quotas_freshness, "stale", "Codex 401 stales quota snapshot")
  assertTrue(stale.quotas_reason ~= nil, "Codex 401 records quota failure reason")
  assertEqual(stale.quota_fetched_at, 1000, "Codex 401 preserves global quota timestamp")
  assertEqual(stale.reconnecting, false, "Codex 401 alone does not set global reconnecting")
  assertEqual(stale.quotas[1].freshness, "fresh", "healthy Codex account stays fresh")
  assertEqual(stale.quotas[1].updated_at, 1010, "healthy Codex account updates timestamp")
  assertEqual(stale.quotas[2].available, true, "Codex 401 preserves last-known availability")
  assertEqual(stale.quotas[2].freshness, "stale", "Codex 401 marks account stale")
  assertEqual(stale.quotas[2].stale, true, "Codex 401 stale flag set")
  assertEqual(stale.quotas[2].plan, "Team", "Codex 401 preserves plan")
  assertEqual(stale.quotas[2].quotas[1].used, 25, "Codex 401 preserves last-known rows")
  assertEqual(stale.quotas[2].updated_at, 1000, "Codex 401 preserves account timestamp")

  local providersBeforeRetry = #findHttp(h, function(request) return request.url == providersUrl end)
  h.setNow(1011)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == providersUrl end), providersBeforeRetry,
    "Codex 401 retry is paced, not immediate")

  h.setNow(1012)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  assertTrue(#findHttp(h, function(request) return request.url == providersUrl end) > providersBeforeRetry,
    "Codex 401 retries after paced backoff")
  respondQuotaCycle(aQuota, bRecovered, 1012)
  local recovered = h.data:snapshot()
  assertEqual(recovered.quotas_freshness, "fresh", "Codex 401 recovery restores fresh quota snapshot")
  assertEqual(recovered.quotas_reason, nil, "Codex 401 recovery clears quota reason")
  assertEqual(recovered.quota_fetched_at, 1012, "Codex 401 recovery advances quota timestamp")
  assertEqual(recovered.reconnecting, false, "Codex 401 recovery stays not reconnecting")
  assertEqual(recovered.quotas[2].available, true, "Codex 401 recovery restores availability")
  assertEqual(recovered.quotas[2].freshness, "fresh", "Codex 401 recovery restores freshness")
  assertEqual(recovered.quotas[2].stale, false, "Codex 401 recovery clears stale flag")
  assertEqual(recovered.quotas[2].quotas[1].used, 35, "Codex 401 recovery updates rows")
  assertEqual(recovered.quotas[2].updated_at, 1012, "Codex 401 recovery updates account timestamp")
end

-- 15c. A never-fetched Codex 401 account stays unavailable locally, is paced
-- for retry, and still does not set global reconnecting by itself.
do
  local providersJson = "providers-codex-never"
  local downJson = "codex-never-401"
  local h = newHarness({
    now = 1000,
    decodeTable = {
      [providersJson] = { connections = {
        { id = "codex-never", provider = "codex", name = "Codex", isActive = true },
      } },
      [downJson] = {
        message = "Codex connected. Usage API temporarily unavailable (401).",
      },
      ["idle-snapshot"] = { activeRequests = {}, recentRequests = {} },
    },
  })
  local providersUrl = "http://localhost:20128/api/providers"
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.streamCalls[1].onLine("data: idle-snapshot")
  h.streamCalls[1].onLine("")
  local providers = findHttp(h, function(request) return request.url == providersUrl end)[1].call
  providers.callback({ ok = true, status = 200, body = providersJson })
  local quota = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/codex-never"
  end)[1].call
  quota.callback({ ok = true, status = 200, body = downJson })
  local state = h.data:snapshot()
  assertEqual(state.quotas_freshness, "unavailable", "never-fetched Codex 401 quota is unavailable")
  assertTrue(state.quotas_reason ~= nil, "never-fetched Codex 401 records quota reason")
  assertNil(state.quota_fetched_at, "never-fetched Codex 401 leaves quota timestamp unset")
  assertEqual(state.reconnecting, false, "never-fetched Codex 401 alone does not set reconnecting")
  assertEqual(state.quotas[1].available, false, "never-fetched Codex 401 account unavailable")
  assertEqual(state.quotas[1].freshness, "unavailable", "never-fetched Codex 401 freshness unavailable")
  assertEqual(state.quotas[1].stale, false, "never-fetched Codex 401 account not marked stale")
  assertEqual(#state.quotas[1].quotas, 0, "never-fetched Codex 401 fabricates no rows")

  h.setNow(1001)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == providersUrl end), 1,
    "never-fetched Codex 401 retry is paced")
  h.setNow(1002)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == providersUrl end), 2,
    "never-fetched Codex 401 retries after initial backoff")
end

-- 16. MiniMax Code broker lease unavailability reuses the generic "not
-- implemented" text but must remain a retriable failure preserving last-known.
do
  for _, provider in ipairs({ "minimax-code", "minimax-code-global" }) do
    local h = newHarness({ now = 1000 })
    h.decoded["minimax-stream"] = { activeRequests = {}, recentRequests = {} }
    h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
    h.streamCalls[1].onLine("data: minimax-stream")
    h.streamCalls[1].onLine("")
    local function pending(url)
      local list = findHttp(h, function(request) return request.url == url end)
      for _, item in ipairs(list) do
        if not item.call.done then return item.call end
      end
      return nil
    end
    for _, period in ipairs(ObserverData.PERIODS) do
      local stats = pending("http://localhost:20128/api/usage/stats?period=" .. period)
      assertTrue(stats ~= nil, "initial stats request for " .. period)
      stats.done = true
      stats.callback({ ok = true, status = 200, body = {
        totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
        totalCompletionTokens = 5, totalCachedTokens = 0,
        activeRequests = {}, recentRequests = {}, byModel = {},
      } })
    end
    local providersUrl = "http://localhost:20128/api/providers"
    local quotaUrl = "http://localhost:20128/api/usage/c1"
    local connections = {
      connections = { { id = "c1", provider = provider, name = "MiniMax", isActive = true } },
    }
    local providers = pending(providersUrl)
    providers.done = true
    providers.callback({ ok = true, status = 200, body = connections })
    local quota = pending(quotaUrl)
    quota.done = true
    quota.callback({ ok = true, status = 200, body = {
      plan = "Pro", quotas = { Credits = { displayName = "Credits", used = 0, total = 25 } },
    } })
    local baseline = h.data:snapshot()
    assertEqual(baseline.quotas[1].available, true, provider .. " baseline available")
    assertEqual(baseline.quota_fetched_at, 1000, provider .. " baseline success time")

    -- Keep the confirmed stream line-live through the quota-only time jump.
    for _, at in ipairs({ 1030, 1060, 1090 }) do
      h.setNow(at)
      h.streamCalls[1].onLine(": ping")
      h.streamCalls[1].onLine("")
    end
    h.setNow(1100)
    assertTrue(h.data:refreshQuotas(), provider .. " refresh accepted")
    providers = pending(providersUrl)
    providers.done = true
    providers.callback({ ok = true, status = 200, body = connections })
    quota = pending(quotaUrl)
    assertTrue(quota ~= nil, provider .. " refresh requests account")
    quota.done = true
    quota.callback({ ok = true, status = 200, body = {
      message = "Usage API not implemented for " .. provider,
    } })
    local failed = h.data:snapshot()
    assertEqual(failed.quotas[1].available, true, provider .. " failure preserves last-known availability")
    assertEqual(failed.quotas[1].freshness, "stale", provider .. " failure marks account stale")
    assertEqual(failed.quotas[1].stale, true, provider .. " stale flag set for broker failure")
    assertEqual(failed.quotas[1].quotas[1].total, 25, provider .. " failure preserves last-known quota value")
    assertEqual(failed.quotas_freshness, "stale", provider .. " quota snapshot stale")
    assertTrue(failed.quotas_reason ~= nil, provider .. " quota failure reason recorded")
    assertEqual(failed.reconnecting, true, provider .. " broker failure enters retry state")
    assertEqual(failed.quota_fetched_at, 1000, provider .. " failed broker refresh keeps success time")

    h.setNow(1102)
    h.streamCalls[1].onLine(": ping")
    h.streamCalls[1].onLine("")
    h.data:update()
    providers = pending(providersUrl)
    assertTrue(providers ~= nil, provider .. " quota retry starts after backoff")
    providers.done = true
    providers.callback({ ok = true, status = 200, body = connections })
    quota = pending(quotaUrl)
    assertTrue(quota ~= nil, provider .. " retry requests MiniMax account")
    quota.done = true
    quota.callback({ ok = true, status = 200, body = {
      plan = "Pro", quotas = { Credits = { displayName = "Credits", used = 0, total = 30 } },
    } })
    local recovered = h.data:snapshot()
    assertEqual(recovered.quotas[1].available, true, provider .. " retry restores availability")
    assertEqual(recovered.quotas[1].freshness, "fresh", provider .. " retry restores freshness")
    assertEqual(recovered.quotas[1].quotas[1].total, 30, provider .. " retry updates quota value")
    assertEqual(recovered.quotas_freshness, "fresh", provider .. " retry restores snapshot freshness")
    assertEqual(recovered.quota_fetched_at, 1102, provider .. " retry records success time")
    assertEqual(recovered.reconnecting, false, provider .. " retry clears reconnecting")
  end
end

-- 17. The first confirmed replacement snapshot after an outage re-primes the
-- recent-request baseline so historical completion does not cause false busy,
-- while an active request list still marks the bar busy.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  h.decoded["initial"] = {
    activeRequests = {},
    recentRequests = {
      { model = "initial-model", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.decoded["new-arrival"] = {
    activeRequests = {},
    recentRequests = {
      { model = "new-arrival-model", provider = "openai", timestamp = "2026-12-28T10:01:00Z" },
    },
  }
  h.decoded["historical"] = {
    activeRequests = {},
    recentRequests = {
      { model = "historical-model", provider = "openai", timestamp = "2026-12-28T10:02:00Z" },
    },
  }
  h.decoded["active-after-outage"] = {
    activeRequests = { { model = "live-after-outage", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "historical-model", provider = "openai", timestamp = "2026-12-28T10:02:00Z" },
    },
  }
  h.decoded["later-arrival"] = {
    activeRequests = {},
    recentRequests = {
      { model = "later-arrival-model", provider = "openai", timestamp = "2026-12-28T10:03:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function send(key)
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  send("initial")
  assertEqual(h.data:snapshot().busy, false, "initial baseline recent request is not busy")
  send("new-arrival")
  assertEqual(h.data:snapshot().busy, true, "new arrival establishes normal busy hold")

  stream.onClose({ ok = true, status = 200 })
  assertEqual(h.data:snapshot().busy, false, "outage clears live busy state")
  h.setNow(1022)
  h.data:update()
  local replacement = h.streamCalls[2]
  assertTrue(replacement ~= nil, "replacement stream opens after outage")
  replacement.onLine("data: historical")
  replacement.onLine("")
  local afterHistorical = h.data:snapshot()
  assertEqual(afterHistorical.busy, false, "first post-outage snapshot re-primes historical completion")
  assertEqual(afterHistorical.last_model, "historical-model", "historical recent request still recorded")
  assertEqual(afterHistorical.active_requests[1], nil, "no active requests on historical completion")

  replacement.onLine("data: active-after-outage")
  replacement.onLine("")
  local afterActive = h.data:snapshot()
  assertEqual(afterActive.busy, true, "active request after re-prime still marks busy")
  assertEqual(afterActive.active_requests[1].model, "live-after-outage", "active request list retained")

  replacement.onLine("data: later-arrival")
  replacement.onLine("")
  assertEqual(h.data:snapshot().busy, true, "later new recent request holds busy normally after re-prime")
end

-- 18. Parallel quota work is bounded, preserves partial failures, and ignores
-- stale account callbacks from superseded generations.
do
  local connections = {}
  for index = 1, 12 do
    connections[index] = {
      id = "p" .. tostring(index),
      provider = "openai",
      name = "Parallel " .. tostring(index),
      isActive = true,
    }
  end
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local function quotaCall(id)
    local list = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/" .. id
    end)
    for _, item in ipairs(list) do
      if not item.call.done then return item.call end
    end
    return nil
  end
  local providers = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/providers"
  end)[1].call
  providers.done = true
  providers.callback({ ok = true, status = 200, body = { connections = connections } })
  local firstWave = {}
  for index = 1, 4 do
    firstWave[index] = quotaCall("p" .. tostring(index))
    assertTrue(firstWave[index] ~= nil, "first parallel quota wave launches p" .. tostring(index))
  end
  assertEqual(quotaCall("p5"), nil, "parallel quota work is bounded below all 12 accounts")

  local function respond(call, response)
    call.done = true
    call.callback(response)
  end
  local successBody = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  }
  respond(firstWave[1], { ok = true, status = 200, body = successBody })
  respond(firstWave[2], { ok = true, status = 200, body = successBody })
  respond(firstWave[3], { ok = true, status = 500, body = "" })
  respond(firstWave[4], { ok = true, status = 200, body = successBody })

  local secondWave = {}
  for index = 5, 8 do
    secondWave[index] = quotaCall("p" .. tostring(index))
    assertTrue(secondWave[index] ~= nil, "second wave launches p" .. tostring(index))
  end
  -- A transport failure aborts unlaunched accounts while launched requests settle.
  respond(secondWave[6], { ok = false, status = 0, body = "" })
  assertEqual(quotaCall("p9"), nil, "transport failure aborts launching remaining accounts")
  respond(secondWave[5], { ok = true, status = 200, body = successBody })
  respond(secondWave[7], { ok = true, status = 200, body = successBody })
  respond(secondWave[8], { ok = true, status = 200, body = successBody })
  local partial = h.data:snapshot()
  assertEqual(#partial.quotas, 12, "all 12 accounts retained after partial parallel failure")
  assertEqual(partial.quotas[1].id, "p1", "provider order retained after parallel completion")
  assertEqual(partial.quotas[6].available, false, "transport failed account unavailable")
  assertEqual(partial.quotas[9].available, false, "aborted account remains unavailable")
  assertEqual(partial.quotas[3].available, false, "HTTP failure account unavailable")
  assertEqual(partial.quotas_freshness, "stale", "successful accounts keep snapshot stale")
  assertEqual(partial.quota_fetched_at, nil, "partial first parallel cycle records no success time")
  assertEqual(partial.reconnecting, true, "partial parallel failure reports reconnecting")

  -- Old callbacks after a new generation are ignored.
  local staleFiles = newHarness({ now = 2000 })
  staleFiles.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local staleProviders = findHttp(staleFiles, function(request)
    return request.url == "http://localhost:20128/api/providers"
  end)[1].call
  staleProviders.done = true
  staleProviders.callback({ ok = true, status = 200, body = {
    connections = {
      { id = "s1", provider = "openai", name = "S1", isActive = true },
      { id = "s2", provider = "openai", name = "S2", isActive = true },
    },
  } })
  local function staleCall(id)
    local list = findHttp(staleFiles, function(request)
      return request.url == "http://localhost:20128/api/usage/" .. id
    end)
    for _, item in ipairs(list) do
      if not item.call.done then return item.call end
    end
    return nil
  end
  local oldS1 = staleCall("s1")
  assertTrue(oldS1 ~= nil, "old generation account call captured")
  assertTrue(staleFiles.data:refreshQuotas(), "quota refresh starts newer generation")
  local providersAgain = findHttp(staleFiles, function(request)
    return request.url == "http://localhost:20128/api/providers"
  end)[2].call
  providersAgain.callback({ ok = true, status = 200, body = { connections = {} } })
  oldS1.done = true
  oldS1.callback({ ok = true, status = 200, body = successBody })
  local afterStale = staleFiles.data:snapshot()
  assertEqual(#afterStale.quotas, 0, "stale parallel account callback cannot repopulate newer cycle")
  assertEqual(afterStale.quotas_freshness, "fresh", "newer empty quota snapshot remains fresh")
end

-- 19. Same-millisecond historical row reordering is not a new completion.
-- Busy detection tracks newly seen completions rather than only row zero.
do
  local ts = "2026-12-28T10:00:00.123Z"
  local rowA = { model = "model-a", provider = "openai", timestamp = ts, status = "ok",
    promptTokens = 10, completionTokens = 5 }
  local rowB = { model = "model-b", provider = "openai", timestamp = ts, status = "ok",
    promptTokens = 20, completionTokens = 6 }
  local rowC = { model = "model-c", provider = "openai", timestamp = ts, status = "ok",
    promptTokens = 30, completionTokens = 7 }
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  h.decoded["same-ms-prime"] = { activeRequests = {}, recentRequests = { rowA, rowB } }
  h.decoded["same-ms-reorder"] = { activeRequests = {}, recentRequests = { rowB, rowA } }
  h.decoded["same-ms-new"] = { activeRequests = {}, recentRequests = { rowC, rowB, rowA } }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function send(key)
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  send("same-ms-prime")
  assertEqual(h.data:snapshot().busy, false, "same-ms baseline primes without busy")
  h.setNow(1005)
  send("same-ms-reorder")
  local reordered = h.data:snapshot()
  assertEqual(reordered.busy, false, "same-ms historical reorder does not create busy")
  assertEqual(reordered.recent_requests[1].model, "model-b", "reordered top row still updates")
  h.setNow(1010)
  send("same-ms-new")
  local newArrival = h.data:snapshot()
  assertEqual(newArrival.busy, true, "newly seen same-ms completion still creates busy")
  assertEqual(newArrival.recent_requests[1].model, "model-c", "new completion becomes top row")
end

-- 20. MiniMax Code nested M Plan windows error row on HTTP 200 preserves
-- stale rows and retries instead of committing the error row.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["minimax-snapshot"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: minimax-snapshot")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    call.done = true
    call.callback(response)
  end
  for _, period in ipairs(ObserverData.PERIODS) do
    local stats = pending("http://localhost:20128/api/usage/stats?period=" .. period)
    assertTrue(stats ~= nil, "initial stats pending for " .. period)
    respond(stats, { ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local quotaUrl = "http://localhost:20128/api/usage/c1"
  local connections = {
    connections = { { id = "c1", provider = "minimax-code", name = "MiniMax", isActive = true } },
  }
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    plan = "M Plan Pro",
    quotas = {
      Credits = { displayName = "Credits", used = 0, total = 25 },
      ["M Plan 5h"] = { displayName = "M Plan 5h", used = 20, total = 100 },
    },
  } })
  local baseline = h.data:snapshot()
  assertEqual(baseline.quotas[1].available, true, "MiniMax baseline available")
  assertEqual(#baseline.quotas[1].quotas, 2, "MiniMax baseline rows normalized")

  for _, at in ipairs({ 1030, 1060, 1090 }) do
    h.setNow(at)
    h.streamCalls[1].onLine(": ping")
    h.streamCalls[1].onLine("")
  end
  h.setNow(1100)
  assertTrue(h.data:refreshQuotas(), "MiniMax nested error refresh accepted")
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    plan = "M Plan Pro",
    quotas = {
      Credits = { displayName = "Credits", used = 0, total = 25 },
      ["M Plan windows"] = { name = "M Plan windows", used = 0, total = 0,
        message = "M Plan upstream secret detail" },
    },
  } })
  local failed = h.data:snapshot()
  assertEqual(failed.quotas[1].available, true, "nested M Plan error preserves last-known availability")
  assertEqual(failed.quotas[1].freshness, "stale", "nested M Plan error marks account stale")
  assertEqual(failed.quotas[1].stale, true, "nested M Plan error sets stale flag")
  assertEqual(#failed.quotas[1].quotas, 2, "nested M Plan error preserves prior rows")
  assertEqual(failed.quotas[1].quotas[2].id, "M Plan 5h", "nested M Plan error does not commit error row")
  assertEqual(failed.quotas[1].quotas[2].used, 20, "nested M Plan error preserves prior window value")
  assertEqual(failed.quotas_freshness, "stale", "nested M Plan error makes snapshot stale")
  assertEqual(failed.quota_fetched_at, 1000, "nested M Plan error keeps last success time")
  assertTrue(failed.quotas_reason ~= nil, "nested M Plan error records failure reason")
  assertTrue(not contains(failed.quotas_reason or "", "M Plan upstream secret detail"),
    "nested provider detail is not exposed")
  assertEqual(failed.reconnecting, true, "nested M Plan error schedules retry reconnecting state")

  h.setNow(1102)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  assertTrue(pending(providersUrl) ~= nil, "nested M Plan error retries after backoff")
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    plan = "M Plan Pro",
    quotas = { Credits = { displayName = "Credits", used = 0, total = 30 } },
  } })
  local recovered = h.data:snapshot()
  assertEqual(recovered.quotas[1].freshness, "fresh", "nested M Plan retry restores freshness")
  assertEqual(recovered.quotas_freshness, "fresh", "nested M Plan retry restores snapshot")
  assertEqual(recovered.quotas[1].quotas[1].total, 30, "nested M Plan retry updates rows")
  assertEqual(recovered.reconnecting, false, "nested M Plan retry clears reconnecting")
end

-- 21. Quota watchdog finalizes completed account partials, marks unresolved
-- stale/unavailable, ignores late callbacks, and preserves retry backoff.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local providersUrl = "http://localhost:20128/api/providers"
  local function quotaUrl(id) return "http://localhost:20128/api/usage/" .. id end
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    call.done = true
    call.callback(response)
  end
  local connections = {
    connections = {
      { id = "c1", provider = "openai", name = "C1", isActive = true },
      { id = "c2", provider = "openai", name = "C2", isActive = true },
      { id = "c3", provider = "openai", name = "C3", isActive = true },
    },
  }
  local function quotaBody(used)
    return {
      plan = "Pro",
      quotas = { codex = { displayName = "Codex", used = used, total = 100 } },
    }
  end
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl("c1")), { ok = true, status = 200, body = quotaBody(10) })
  respond(pending(quotaUrl("c2")), { ok = true, status = 200, body = quotaBody(20) })
  respond(pending(quotaUrl("c3")), { ok = true, status = 200, body = quotaBody(30) })
  local baseline = h.data:snapshot()
  assertEqual(baseline.quota_fetched_at, 1000, "watchdog baseline success recorded")

  h.setNow(1100)
  assertTrue(h.data:refreshQuotas(), "watchdog refresh accepted")
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl("c1")), { ok = true, status = 200, body = quotaBody(11) })
  local lostC2 = pending(quotaUrl("c2"))
  assertTrue(lostC2 ~= nil, "c2 request pending before watchdog")
  h.setNow(1140)
  h.data:update()
  local finalized = h.data:snapshot()
  assertEqual(#finalized.quotas, 3, "watchdog finalizes all quota accounts")
  assertEqual(finalized.quotas[1].available, true, "watchdog keeps completed success")
  assertEqual(finalized.quotas[1].freshness, "fresh", "watchdog keeps completed success fresh")
  assertEqual(finalized.quotas[1].quotas[1].used, 11, "watchdog keeps completed success value")
  assertEqual(finalized.quotas[2].available, true, "watchdog preserves unresolved previous data")
  assertEqual(finalized.quotas[2].freshness, "stale", "watchdog marks unresolved prior row stale")
  assertEqual(finalized.quotas[2].quotas[1].used, 20, "watchdog preserves unresolved prior value")
  assertEqual(finalized.quotas[3].freshness, "stale", "watchdog marks all unresolved stale")
  assertEqual(finalized.quotas_freshness, "stale", "watchdog partial snapshot is stale")
  assertEqual(finalized.quota_fetched_at, 1000, "watchdog partial snapshot keeps prior success time")
  assertTrue(finalized.quotas_reason ~= nil, "watchdog records timeout reason")
  assertEqual(finalized.reconnecting, true, "watchdog enters reconnect backoff")

  lostC2.callback({ ok = true, status = 200, body = quotaBody(99) })
  local afterLate = h.data:snapshot()
  assertEqual(afterLate.quotas[2].quotas[1].used, 20, "late callback after watchdog is ignored")
  assertEqual(afterLate.quotas[2].freshness, "stale", "late callback does not overwrite stale state")

  h.setNow(1142)
  h.data:update()
  assertTrue(pending(providersUrl) ~= nil, "watchdog partial failure retries after backoff")
end

-- 22. Queued usage work keeps FIFO order ahead of quota replenishment.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  -- Leave the initial usage/provider pair physically stuck; refresh starts a
  -- newer generation while those two physical slots stay occupied.
  h.data:refresh()
  local providersUrl = "http://localhost:20128/api/providers"
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    call.done = true
    call.callback(response)
  end
  -- Complete the current five-period usage cycle so usageCycleActive becomes
  -- false while retaining its queued-work opportunity.
  for _, period in ipairs(ObserverData.PERIODS) do
    local call = latestPending("http://localhost:20128/api/usage/stats?period=" .. period)
    assertTrue(call ~= nil, "current usage period " .. period .. " pending")
    respond(call, { ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local connections = {}
  for index = 1, 5 do
    connections[index] = {
      id = "p" .. tostring(index), provider = "openai",
      name = "P" .. tostring(index), isActive = true,
    }
  end
  respond(latestPending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  -- Two old stuck slots + four parallel quota accounts fill the physical cap;
  -- quota p5 remains unlaunched.
  local p1Url = "http://localhost:20128/api/usage/p1"
  local p1 = latestPending(p1Url)
  assertTrue(p1 ~= nil, "p1 active in first quota wave")
  h.setNow(1013)
  local callsBeforeUpdate = #h.httpCalls
  h.data:update()
  assertEqual(#h.httpCalls, callsBeforeUpdate, "usage request is queued while physical cap is full")
  local callsBefore = #h.httpCalls
  respond(p1, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 5, total = 100 } },
  } })
  local usageDispatched, p5Dispatched = false, false
  for index = callsBefore + 1, #h.httpCalls do
    local url = h.httpCalls[index].request.url
    if url == statsTodayUrl then usageDispatched = true end
    if url == "http://localhost:20128/api/usage/p5" then p5Dispatched = true end
  end
  assertTrue(usageDispatched, "queued usage dispatches before replenished quota")
  assertTrue(not p5Dispatched, "replenished quota waits behind queued usage")
end

-- 23. A transport failure cancels quota requests that are queued but not yet
-- started, so their callbacks cannot dispatch later.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.data:refresh()
  local providersUrl = "http://localhost:20128/api/providers"
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    call.done = true
    call.callback(response)
  end
  local connections = {}
  for index = 1, 4 do
    connections[index] = {
      id = "p" .. tostring(index), provider = "openai",
      name = "P" .. tostring(index), isActive = true,
    }
  end
  respond(latestPending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  local function quotaUrl(id) return "http://localhost:20128/api/usage/" .. id end
  local p1 = latestPending(quotaUrl("p1"))
  local p2 = latestPending(quotaUrl("p2"))
  local p3 = latestPending(quotaUrl("p3"))
  assertTrue(p1 ~= nil and p2 ~= nil and p3 ~= nil, "three quota requests start before cap")
  assertEqual(latestPending(quotaUrl("p4")), nil, "p4 quota request is queued")
  respond(p1, { ok = false, status = 0, body = "" })
  respond(p2, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 1, total = 100 } },
  } })
  assertEqual(latestPending(quotaUrl("p4")), nil, "transport failure aborts queued p4 dispatch")
  respond(p3, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 2, total = 100 } },
  } })
  local state = h.data:snapshot()
  assertEqual(state.quotas_freshness, "stale", "transport failure completes partial stale snapshot")
  assertEqual(#state.quotas, 4, "transport failure retains all accounts")
  assertEqual(state.quotas[1].available, false, "failed transport account unavailable")
  assertEqual(state.quotas[2].available, true, "active success retained")
  assertEqual(state.quotas[3].available, true, "second active success retained")
  assertEqual(state.quotas[4].available, false, "aborted queued account unavailable")
  assertEqual(latestPending(quotaUrl("p4")), nil, "aborted queued p4 never dispatches after slot frees")
end

-- 24. Usage activity sequence/epoch capture starts at actual HTTP dispatch,
-- not when the request is queued behind a saturated pool.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
  h.data:setSession("http://localhost:20128", function(accept)
    return { "Accept: " .. accept, "Cookie: auth_token=queue-epoch-cookie" }
  end)
  h.data:refresh()
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending request for response")
    call.done = true
    call.callback(response)
  end
  for _, period in ipairs(ObserverData.PERIODS) do
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    respond(latestPending(url), { ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local connections = {}
  for index = 1, 4 do
    connections[index] = {
      id = "q" .. tostring(index), provider = "openai",
      name = "Q" .. tostring(index), isActive = true,
    }
  end
  respond(latestPending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local stream = h.streamCalls[2]
  assertTrue(stream ~= nil, "refresh started replacement stream")
  h.decoded["queued-sse"] = {
    activeRequests = {},
    recentRequests = {
      { model = "sse-while-queued", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.setNow(1013)
  local callsBeforeQueue = #h.httpCalls
  h.data:update()
  assertEqual(#h.httpCalls, callsBeforeQueue, "usage request queues behind saturated HTTP pool")
  stream.onLine("data: queued-sse")
  stream.onLine("")
  assertEqual(h.data:snapshot().recent_requests[1].model, "sse-while-queued",
    "queued SSE snapshot updates activity before usage dispatch")
  -- Release one old stuck physical slot; the queued usage request dispatches.
  h.httpCalls[1].callback({ ok = true, status = 200, body = {} })
  local dispatched = nil
  for index = callsBeforeQueue + 1, #h.httpCalls do
    if h.httpCalls[index].request.url == statsTodayUrl then dispatched = h.httpCalls[index] end
  end
  assertTrue(dispatched ~= nil, "queued usage request dispatches after slot opens")
  dispatched.done = true
  dispatched.callback({ ok = true, status = 200, body = {
    totalRequests = 3, totalCost = 0.3, totalPromptTokens = 30,
    totalCompletionTokens = 15, totalCachedTokens = 0,
    activeRequests = {},
    recentRequests = {
      { model = "rest-dispatched-after-sse", provider = "openai",
        timestamp = "2026-12-28T10:01:00Z" },
    },
    byModel = {},
  } })
  local final = h.data:snapshot()
  assertEqual(final.recent_requests[1].model, "rest-dispatched-after-sse",
    "usage request dispatched after SSE applies its REST activity snapshot")
end

-- 25. Completion tracking uses the bounded supported 20-entry recent feed,
-- not only the 15 displayed rows, so reordering across the cutoff is quiet.
do
  local ts = "2026-12-28T10:00:00.000Z"
  local function row(index)
    return {
      model = "feed-model-" .. tostring(index), provider = "openai", timestamp = ts, status = "ok",
      promptTokens = index, completionTokens = index * 2,
    }
  end
  local function frame(order)
    local list = {}
    for position, index in ipairs(order) do list[position] = row(index) end
    return { activeRequests = {}, recentRequests = list }
  end
  local primeOrder, reorderedOrder, newOrder = {}, {}, {}
  for index = 1, 20 do primeOrder[index] = index end
  reorderedOrder[1] = 20
  for index = 1, 19 do reorderedOrder[index + 1] = index end
  newOrder[1] = 21
  for index = 1, 19 do newOrder[index + 1] = index end
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  local newFrame = frame(newOrder)
  newFrame.recentRequests[1].timestamp = "2026-12-28T10:00:00.001Z"
  h.decoded["feed-prime"] = frame(primeOrder)
  h.decoded["feed-reorder"] = frame(reorderedOrder)
  h.decoded["feed-new"] = newFrame
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function send(key)
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  send("feed-prime")
  local primed = h.data:snapshot()
  assertEqual(primed.busy, false, "20-entry feed baseline is not busy")
  assertEqual(#primed.recent_requests, 15, "displayed recent list remains capped at 15")
  h.setNow(1005)
  send("feed-reorder")
  local reordered = h.data:snapshot()
  assertEqual(reordered.busy, false, "reorder across 15-row cutoff does not create busy")
  assertEqual(reordered.recent_requests[1].model, "feed-model-20",
    "row moving across cutoff updates displayed activity")
  assertEqual(#reordered.recent_requests, 15, "reordered display remains capped")
  h.setNow(1010)
  send("feed-new")
  local newArrival = h.data:snapshot()
  assertEqual(newArrival.busy, true, "new completion in full feed still creates busy")
  assertEqual(newArrival.recent_requests[1].model, "feed-model-21",
    "new completion displayed first")
end

-- 26. Provider failure after all first quota account attempts timed out keeps
-- never-fetched quota values unavailable instead of stale.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["quota-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: quota-stream")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local quotaUrl = "http://localhost:20128/api/usage/c1"
  local providers = pending(providersUrl)
  providers.done = true
  providers.callback({ ok = true, status = 200, body = {
    connections = { { id = "c1", provider = "openai", name = "C1", isActive = true } },
  } })
  local firstQuota = pending(quotaUrl)
  assertTrue(firstQuota ~= nil, "first quota request pending before timeout")
  h.setNow(1040)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  local timedOut = h.data:snapshot()
  assertEqual(timedOut.quotas_freshness, "unavailable",
    "all timed-out first account attempts keep quotas unavailable")
  assertEqual(timedOut.quotas[1].available, false, "timed-out account has no values")
  assertEqual(timedOut.quota_fetched_at, nil, "timed-out first cycle has no success time")
  assertEqual(timedOut.quotas_available, true, "provider account list remains available")

  h.setNow(1042)
  h.data:update()
  local retryProviders = pending(providersUrl)
  assertTrue(retryProviders ~= nil, "quota retry requests provider list after backoff")
  retryProviders.done = true
  retryProviders.callback({ ok = false, status = 0, body = "" })
  local failed = h.data:snapshot()
  assertEqual(failed.quotas_freshness, "unavailable",
    "provider failure cannot flip never-fetched quotas to stale")
  assertEqual(failed.quota_fetched_at, nil, "provider failure keeps no success time")
  assertEqual(failed.quotas[1].available, false, "account stays unavailable without values")
  assertEqual(failed.reconnecting, true, "provider failure still reports reconnecting")
end

-- 27. Individual quota request watchdogs expire old requests on their own
-- deadlines without discarding newer in-flight healthy results.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["quota-stagger-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: quota-stagger-stream")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending quota response")
    call.done = true
    call.callback(response)
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local connections = {}
  for index = 1, 5 do
    connections[index] = {
      id = "s" .. tostring(index), provider = "openai",
      name = "S" .. tostring(index), isActive = true,
    }
  end
  respond(pending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  local function quotaUrl(id) return "http://localhost:20128/api/usage/" .. id end
  local function quotaBody(used)
    return { plan = "Pro", quotas = { codex = { displayName = "Codex", used = used, total = 100 } } }
  end
  local p1 = pending(quotaUrl("s1"))
  assertTrue(p1 ~= nil, "s1 started in first quota wave")
  -- Release s1 later so s5 receives a newer individual request deadline.
  h.setNow(1020)
  respond(p1, { ok = true, status = 200, body = quotaBody(1) })
  local p2 = pending(quotaUrl("s2"))
  local p5 = pending(quotaUrl("s5"))
  assertTrue(p2 ~= nil and p5 ~= nil, "old s2 and newer s5 requests are active")
  h.setNow(1036)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  h.setNow(1037)
  respond(p5, { ok = true, status = 200, body = quotaBody(5) })
  local state = h.data:snapshot()
  assertEqual(#state.quotas, 5, "all accounts retained after staggered timeout")
  assertEqual(state.quotas[1].id, "s1", "first account order preserved")
  assertEqual(state.quotas[1].available, true, "earlier completed account retained")
  assertEqual(state.quotas[1].freshness, "fresh", "earlier completed account fresh")
  assertEqual(state.quotas[2].available, false, "older expired account unavailable")
  assertEqual(state.quotas[2].freshness, "unavailable", "older expired account freshness")
  assertEqual(state.quotas[5].available, true, "newer in-flight account survives older timeout")
  assertEqual(state.quotas[5].freshness, "fresh", "newer account succeeds fresh")
  assertEqual(state.quotas[5].quotas[1].used, 5, "newer account value retained")
  assertEqual(state.quotas_freshness, "stale", "partial timeout snapshot stale")
  assertEqual(state.quota_fetched_at, nil, "partial first cycle records no success time")
  assertEqual(state.reconnecting, true, "partial timeout reports reconnecting")
  -- A late callback from the individually expired request stays ignored.
  respond(p2, { ok = true, status = 200, body = quotaBody(99) })
  local afterLate = h.data:snapshot()
  assertEqual(afterLate.quotas[2].available, false, "late expired callback remains unavailable")
  assertEqual(afterLate.quotas[2].freshness, "unavailable", "late expired callback cannot mark fresh")
end

-- 28. Saturated 20-row window shifts between full and lightweight 0.6.5
-- snapshots with equal timestamps are ambiguous, not newer completions.
do
  local ts = "2026-12-28T10:00:00.000Z"
  local function row(index, timestamp)
    return {
      model = "window-model-" .. tostring(index), provider = "openai",
      timestamp = timestamp or ts, status = "ok",
      promptTokens = index, completionTokens = index,
    }
  end
  local function frame(from, to, step, override)
    local list = {}
    for index = from, to, step do
      list[#list + 1] = row(index, override and override[index] or ts)
    end
    return { activeRequests = {}, recentRequests = list }
  end
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  -- Full stats order and lightweight ring order expose opposite 20-row windows
  -- of the same 21 equal-timestamp historical completions.
  h.decoded["window-full-1"] = frame(21, 2, -1)
  h.decoded["window-light"] = frame(1, 20, 1)
  h.decoded["window-short"] = frame(20, 2, -1)
  h.decoded["window-full-2"] = frame(21, 2, -1)
  local newerFrame = frame(21, 3, -1, { [21] = "2026-12-28T10:00:00.001Z" })
  h.decoded["window-newer"] = newerFrame
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function send(key)
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  send("window-full-1")
  assertEqual(h.data:snapshot().busy, false, "initial full 20-row window is not busy")
  h.setNow(1005)
  send("window-light")
  local afterLight = h.data:snapshot()
  assertEqual(afterLight.busy, false, "equal-timestamp lightweight window shift does not create busy")
  assertEqual(afterLight.recent_requests[1].model, "window-model-1",
    "lightweight window still updates displayed recent rows")
  h.setNow(1008)
  send("window-short")
  local afterShort = h.data:snapshot()
  assertEqual(afterShort.busy, false, "short 19-row window stays quiet")
  h.setNow(1010)
  send("window-full-2")
  local afterFull = h.data:snapshot()
  assertEqual(afterFull.busy, false,
    "20-to-19-to-20 same-history window keeps equal-timestamp guard")
  assertEqual(afterFull.recent_requests[1].model, "window-model-21",
    "full window updates displayed recent rows")
  h.setNow(1015)
  send("window-newer")
  assertEqual(h.data:snapshot().busy, true,
    "strictly newer timestamp remains unambiguous even in saturated window")
end

-- 29. A display timestamp from a removed account cannot make all-new
-- never-fetched accounts stale after a later provider failure.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["quota-removed-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: quota-removed-stream")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending response")
    call.done = true
    call.callback(response)
  end
  local providersUrl = "http://localhost:20128/api/providers"
  respond(pending(providersUrl), { ok = true, status = 200, body = {
    connections = { { id = "old-account", provider = "openai", name = "Old", isActive = true } },
  } })
  respond(pending("http://localhost:20128/api/usage/old-account"), {
    ok = true, status = 200, body = {
      plan = "Pro",
      quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
    },
  })
  assertEqual(h.data:snapshot().quota_fetched_at, 1000, "baseline quota display timestamp recorded")

  h.setNow(1100)
  assertTrue(h.data:refreshQuotas(), "removed-account quota refresh accepted")
  respond(pending(providersUrl), { ok = true, status = 200, body = {
    connections = { { id = "new-account", provider = "openai", name = "New", isActive = true } },
  } })
  respond(pending("http://localhost:20128/api/usage/new-account"), {
    ok = true, status = 500, body = "",
  })
  local neverFetched = h.data:snapshot()
  assertEqual(neverFetched.quotas[1].id, "new-account", "new account replaces removed account")
  assertEqual(neverFetched.quotas[1].available, false, "new account never fetched")
  assertEqual(neverFetched.quotas_freshness, "unavailable", "all-new never-fetched cycle unavailable")
  assertEqual(neverFetched.quota_fetched_at, 1000, "display timestamp separately preserved")

  h.setNow(1102)
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  h.data:update()
  local retryProviders = pending(providersUrl)
  assertTrue(retryProviders ~= nil, "provider retry starts after backoff")
  respond(retryProviders, { ok = false, status = 0, body = "" })
  local afterFailure = h.data:snapshot()
  assertEqual(afterFailure.quotas_freshness, "unavailable",
    "provider failure keeps all-new never-fetched accounts unavailable")
  assertEqual(afterFailure.quota_fetched_at, 1000,
    "display timestamp remains preserved separately after provider failure")
  assertEqual(afterFailure.quotas[1].available, false, "new account still has no quota values")
end

-- 30. OpenRouter HTTP 200 quotas:{} with a transient top-level error message
-- preserves stale rows and retries instead of reporting fresh empty quotas.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["openrouter-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: openrouter-stream")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending OpenRouter response")
    call.done = true
    call.callback(response)
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local quotaUrl = "http://localhost:20128/api/usage/or-1"
  local connections = {
    connections = { { id = "or-1", provider = "openrouter", name = "OpenRouter", isActive = true } },
  }
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    plan = "OpenRouter",
    quotas = { credits = { displayName = "Credits", used = 3, total = 10 } },
  } })
  local baseline = h.data:snapshot()
  assertEqual(baseline.quotas[1].available, true, "OpenRouter baseline available")
  assertEqual(baseline.quotas[1].quotas[1].used, 3, "OpenRouter baseline row present")

  local expectedUsed = 3
  for index, message in ipairs({
    "Unable to fetch OpenRouter usage right now. (connect ECONNREFUSED)",
    "OpenRouter usage API error (503)",
  }) do
    h.setNow(1100 + index * 100)
    assertTrue(h.data:refreshQuotas(), "OpenRouter transient refresh accepted " .. tostring(index))
    respond(pending(providersUrl), { ok = true, status = 200, body = connections })
    respond(pending(quotaUrl), { ok = true, status = 200, body = {
      plan = "OpenRouter", quotas = {}, message = message,
    } })
    local failed = h.data:snapshot()
    assertEqual(failed.quotas[1].available, true,
      "OpenRouter transient error preserves last-known account " .. tostring(index))
    assertEqual(failed.quotas[1].freshness, "stale",
      "OpenRouter transient error marks account stale " .. tostring(index))
    assertEqual(failed.quotas[1].quotas[1].used, expectedUsed,
      "OpenRouter transient error preserves prior rows " .. tostring(index))
    assertEqual(failed.quotas_freshness, "stale",
      "OpenRouter transient error makes quota snapshot stale " .. tostring(index))
    assertTrue(failed.quotas_reason ~= nil, "OpenRouter transient error records reason")
    assertTrue(not contains(failed.quotas_reason or "", "ECONNREFUSED"),
      "OpenRouter raw message detail not exposed")
    assertTrue(not contains(failed.quotas_reason or "", "503"),
      "OpenRouter status detail not exposed")
    assertEqual(failed.reconnecting, true, "OpenRouter transient error enters retry state")

    local retryTime = 1100 + index * 100 + 2
    h.setNow(retryTime)
    h.streamCalls[1].onLine(": ping")
    h.streamCalls[1].onLine("")
    h.data:update()
    local retryProviders = pending(providersUrl)
    assertTrue(retryProviders ~= nil, "OpenRouter transient error retries provider list")
    respond(retryProviders, { ok = true, status = 200, body = connections })
    respond(pending(quotaUrl), { ok = true, status = 200, body = {
      plan = "OpenRouter",
      quotas = { credits = { displayName = "Credits", used = 4 + index, total = 10 } },
    } })
    expectedUsed = 4 + index
  end
  -- A genuinely empty successful OpenRouter response without an error message
  -- may still be fresh.
  h.setNow(1500)
  assertTrue(h.data:refreshQuotas(), "OpenRouter empty success refresh accepted")
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = { plan = "OpenRouter", quotas = {} } })
  local emptySuccess = h.data:snapshot()
  assertEqual(emptySuccess.quotas_freshness, "fresh", "empty success without message stays fresh")
  assertEqual(emptySuccess.quotas[1].available, true, "empty success account fresh")
  assertEqual(#emptySuccess.quotas[1].quotas, 0, "empty success has no fabricated rows")
end

-- 31. Named activity provider lists conservatively clear stale active rows for
-- providers no longer active per 9Router 0.6.5 semantics.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  h.decoded["activity-prime"] = {
    activeRequests = {
      { model = "live-antigravity", provider = "antigravity", count = 1 },
      { model = "live-openai", provider = "openai", count = 1 },
      { model = "live-unknown", provider = "unknown", count = 1 },
      { model = "live-blank", provider = "", count = 1 },
    },
    recentRequests = {},
  }
  h.decoded["activity-listed"] = { "antigravity" }
  h.decoded["activity-empty"] = {}
  h.decoded["activity-openai-only"] = {
    activeRequests = {
      { model = "live-openai-only", provider = "openai", count = 1 },
    },
    recentRequests = {},
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function sendFrame(payloadKey, eventName)
    if eventName ~= nil then stream.onLine("event: " .. eventName) end
    stream.onLine("data: " .. payloadKey)
    stream.onLine("")
  end
  sendFrame("activity-prime", nil)
  assertEqual(#h.data:snapshot().active_requests, 4, "initial active snapshot has four rows")
  assertEqual(h.data:snapshot().busy, true, "active rows mark busy")
  sendFrame("activity-listed", "activity")
  local listed = h.data:snapshot()
  assertEqual(#listed.active_providers, 1, "named activity records listed providers")
  assertEqual(listed.active_providers[1], "antigravity", "listed provider name kept")
  local listedModels = {}
  for _, request in ipairs(listed.active_requests) do listedModels[request.model] = true end
  assertTrue(listedModels["live-antigravity"] == true, "active listed provider row kept")
  assertEqual(listedModels["live-openai"], nil, "inactive openai row cleared by named activity")
  assertTrue(listedModels["live-unknown"] == true, "unknown provider row preserved conservatively")
  assertTrue(listedModels["live-blank"] == true, "blank provider row preserved conservatively")
  sendFrame("activity-empty", "activity")
  local empty = h.data:snapshot()
  assertEqual(#empty.active_providers, 0, "empty named activity clears provider list")
  local emptyModels = {}
  for _, request in ipairs(empty.active_requests) do emptyModels[request.model] = true end
  assertEqual(emptyModels["live-antigravity"], nil, "empty named activity clears known provider row")
  assertTrue(emptyModels["live-unknown"] == true, "empty named activity preserves unknown provider row")
  assertTrue(emptyModels["live-blank"] == true, "empty named activity preserves blank provider row")
  sendFrame("activity-openai-only", nil)
  assertEqual(h.data:snapshot().busy, true, "fresh openai active snapshot marks busy")
  sendFrame("activity-empty", "activity")
  local cleared = h.data:snapshot()
  assertEqual(#cleared.active_requests, 0, "empty named activity clears known active rows")
  assertEqual(cleared.busy, false, "clearing active rows clears busy state")
end

-- 32. When all physical HTTP slots are blocked, queued quota accounts expire on
-- their queue deadline and completed partial successes still publish.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["blocked-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: blocked-stream")
  h.streamCalls[1].onLine("")
  -- Two refreshes leave four old physical slots stuck, then the current quota
  -- provider and account requests consume the remaining physical capacity.
  h.data:refresh()
  h.data:refresh()
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending response")
    call.done = true
    call.callback(response)
  end
  for _, period in ipairs(ObserverData.PERIODS) do
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    respond(latestPending(url), { ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local connections = {}
  for index = 1, 6 do
    connections[index] = {
      id = "b" .. tostring(index), provider = "openai",
      name = "B" .. tostring(index), isActive = true,
    }
  end
  respond(latestPending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  local function quotaUrl(id) return "http://localhost:20128/api/usage/" .. id end
  local b1 = latestPending(quotaUrl("b1"))
  local b2 = latestPending(quotaUrl("b2"))
  assertTrue(b1 ~= nil and b2 ~= nil, "two quota accounts fit before physical cap")
  assertEqual(latestPending(quotaUrl("b3")), nil, "third quota account is queued")
  assertEqual(latestPending(quotaUrl("b4")), nil, "fourth quota account is queued")
  -- Complete b1 so b3 starts, leaving b2/b3 active and later accounts queued.
  respond(b1, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 1, total = 100 } },
  } })
  local b3 = latestPending(quotaUrl("b3"))
  assertTrue(b3 ~= nil, "third quota account starts after one physical slot frees")
  assertEqual(latestPending(quotaUrl("b4")), nil, "fourth quota account remains queued")
  assertEqual(latestPending(quotaUrl("b6")), nil, "sixth quota account stays unlaunched")
  h.setNow(1036)
  h.data:update()
  local partial = h.data:snapshot()
  assertEqual(#partial.quotas, 6, "all accounts finalized after queue deadline")
  assertEqual(partial.quotas[1].available, true, "completed quota success published")
  assertEqual(partial.quotas[1].freshness, "fresh", "completed quota success fresh")
  assertEqual(partial.quotas[1].quotas[1].used, 1, "completed quota value preserved")
  assertEqual(partial.quotas[2].available, false, "lost active account unavailable")
  assertEqual(partial.quotas[3].available, false, "lost active account two unavailable")
  assertEqual(partial.quotas[4].available, false, "queued expired account unavailable")
  assertEqual(partial.quotas[5].available, false, "second queued expired account unavailable")
  assertEqual(partial.quotas[6].available, false, "unlaunched account aborted after queue timeout")
  assertEqual(partial.quotas_freshness, "stale", "partial timeout snapshot stale")
  assertEqual(partial.quota_fetched_at, nil, "partial first cycle records no success time")
  assertEqual(partial.reconnecting, true, "partial timeout reports reconnecting")
  assertEqual(latestPending(quotaUrl("b4")), nil, "expired queued account never dispatches")
  -- Late active callbacks are ignored after their individual deadline.
  respond(b2, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 99, total = 100 } },
  } })
  assertEqual(h.data:snapshot().quotas[2].available, false, "late expired callback ignored")
end

-- 33. A quota completion arriving after its own 35 s deadline but before the
-- next update tick is rejected and releases its physical slot.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["late-completion-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: late-completion-stream")
  h.streamCalls[1].onLine("")
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending response")
    call.done = true
    call.callback(response)
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local quotaUrl = "http://localhost:20128/api/usage/late-1"
  local connections = {
    connections = { { id = "late-1", provider = "openai", name = "Late", isActive = true } },
  }
  respond(latestPending(providersUrl), { ok = true, status = 200, body = connections })
  local quota = latestPending(quotaUrl)
  assertTrue(quota ~= nil, "quota request started before deadline")
  h.setNow(1040)
  respond(quota, { ok = true, status = 200, body = {
    plan = "Pro", quotas = { codex = { displayName = "Codex", used = 88, total = 100 } },
  } })
  local rejected = h.data:snapshot()
  assertEqual(rejected.quotas[1].available, false, "late completion cannot mark account available")
  assertEqual(rejected.quotas[1].freshness, "unavailable", "late completion remains unavailable")
  assertEqual(rejected.quotas_freshness, "unavailable", "late completion snapshot unavailable")
  assertEqual(rejected.quota_fetched_at, nil, "late completion records no success time")
  assertTrue(rejected.quotas_reason ~= nil, "late completion records timeout reason")
  assertEqual(rejected.reconnecting, true, "late completion enters retry state")
  -- The callback path released the physical slot, so a manual quota refresh
  -- can dispatch its provider request immediately despite six-cap semantics.
  assertTrue(h.data:refreshQuotas(), "manual quota refresh after late completion accepted")
  assertTrue(latestPending(providersUrl) ~= nil, "physical slot released for new provider request")
end

-- 34. A queued quota account whose queue deadline passed is rejected before
-- dispatch when a physical slot opens, even before the next update tick.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["dispatch-expiry-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: dispatch-expiry-stream")
  h.streamCalls[1].onLine("")
  h.data:refresh()
  h.data:refresh()
  local function latestPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending response")
    call.done = true
    call.callback(response)
  end
  for _, period in ipairs(ObserverData.PERIODS) do
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    respond(latestPending(url), { ok = true, status = 200, body = {
      totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local connections = {}
  for index = 1, 4 do
    connections[index] = {
      id = "d" .. tostring(index), provider = "openai",
      name = "D" .. tostring(index), isActive = true,
    }
  end
  respond(latestPending(providersUrl), { ok = true, status = 200, body = { connections = connections } })
  local function quotaUrl(id) return "http://localhost:20128/api/usage/" .. id end
  assertTrue(latestPending(quotaUrl("d1")) ~= nil, "d1 active")
  assertTrue(latestPending(quotaUrl("d2")) ~= nil, "d2 active")
  assertEqual(latestPending(quotaUrl("d3")), nil, "d3 queued behind physical cap")
  assertEqual(#findHttp(h, function(request) return request.url == quotaUrl("d3") end), 0,
    "queued d3 never dispatched yet")
  h.setNow(1036)
  -- Free one old stuck slot without update; dispatch must reject expired queue item.
  h.httpCalls[1].callback({ ok = true, status = 200, body = {} })
  assertEqual(#findHttp(h, function(request) return request.url == quotaUrl("d3") end), 0,
    "expired queued quota is not dispatched when slot opens")
  assertEqual(#findHttp(h, function(request) return request.url == quotaUrl("d4") end), 0,
    "queued d4 canceled with expired queue batch")
  h.data:update()
  local state = h.data:snapshot()
  assertEqual(#state.quotas, 4, "queue-expired accounts finalized after update")
  assertEqual(state.quotas[1].available, false, "active lost account unavailable")
  assertEqual(state.quotas[3].available, false, "queue-expired account unavailable")
  assertEqual(state.quotas_freshness, "unavailable", "never-fetched quota snapshot unavailable")
  assertEqual(state.reconnecting, true, "timeout reports reconnecting")
end

-- 35. Provider-list queue wait is bounded, a late provider completion past its
-- own deadline is rejected, and queued dispatch respects the deadline.
do
  local providersUrl = "http://localhost:20128/api/providers"
  local function stuckHarness()
    local h = newHarness({ now = 1000, config = { refresh_seconds = 2 } })
    h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
    h.decoded["provider-bound-stream"] = { activeRequests = {}, recentRequests = {} }
    h.data:refresh()
    h.data:refresh()
    local latestStream = h.streamCalls[#h.streamCalls]
    latestStream.onLine("data: provider-bound-stream")
    latestStream.onLine("")
    -- Saturate all six physical slots with stuck requests.
    assertEqual(#h.httpCalls, 6, "six physical slots occupied")
    return h
  end
  local queued = stuckHarness()
  local queueCallsBefore = #queued.httpCalls
  assertTrue(queued.data:refreshQuotas(), "queued provider refresh accepted")
  assertEqual(#queued.httpCalls, queueCallsBefore,
    "provider list request waits in full HTTP queue")
  queued.setNow(1036)
  queued.data:update()
  local expiredQueue = queued.data:snapshot()
  assertEqual(expiredQueue.quotas_freshness, "unavailable", "queued provider expiry stays unavailable")
  assertTrue(expiredQueue.quotas_reason ~= nil, "queued provider expiry records reason")
  assertEqual(expiredQueue.reconnecting, true, "queued provider expiry reports reconnecting")
  assertEqual(#queued.httpCalls, queueCallsBefore,
    "expired queued provider never dispatches")

  -- Freeing a slot before update must also reject the expired queued provider.
  local dispatchQueued = stuckHarness()
  local dispatchCallsBefore = #dispatchQueued.httpCalls
  assertTrue(dispatchQueued.data:refreshQuotas(), "dispatch queued provider refresh accepted")
  dispatchQueued.setNow(1036)
  dispatchQueued.httpCalls[1].callback({ ok = true, status = 200, body = {} })
  assertEqual(#dispatchQueued.httpCalls, dispatchCallsBefore,
    "expired queued provider blocked before slot dispatch")
  assertEqual(dispatchQueued.data:snapshot().reconnecting, true,
    "dispatch-expired provider reports reconnecting")

  -- A provider completion after its own deadline but before update is rejected.
  local late = newHarness({ now = 2000 })
  late.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  late.decoded["late-provider-stream"] = { activeRequests = {}, recentRequests = {} }
  late.streamCalls[1].onLine("data: late-provider-stream")
  late.streamCalls[1].onLine("")
  local lateProviders = findHttp(late, function(request) return request.url == providersUrl end)[1].call
  late.setNow(2040)
  lateProviders.done = true
  lateProviders.callback({ ok = true, status = 200, body = {
    connections = { { id = "late-acct", provider = "openai", name = "Late", isActive = true } },
  } })
  local lateState = late.data:snapshot()
  assertEqual(lateState.quotas_freshness, "unavailable", "late provider completion rejected as timeout")
  assertTrue(lateState.quotas_reason ~= nil, "late provider timeout records reason")
  assertEqual(lateState.reconnecting, true, "late provider timeout reports reconnecting")
  assertEqual(#findHttp(late, function(request)
    return request.url == "http://localhost:20128/api/usage/late-acct"
  end), 0, "late provider response launches no account requests")
end

-- 36. Exact Antigravity/AntiGravity 403 quota message classifies as transient
-- failure and preserves stale quota rows instead of reporting fresh empty rows.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.decoded["antigravity-stream"] = { activeRequests = {}, recentRequests = {} }
  h.streamCalls[1].onLine("data: antigravity-stream")
  h.streamCalls[1].onLine("")
  local function pending(url)
    local list = findHttp(h, function(request) return request.url == url end)
    for index = #list, 1, -1 do
      if not list[index].call.done then return list[index].call end
    end
    return nil
  end
  local function respond(call, response)
    assertTrue(call ~= nil, "expected pending response")
    call.done = true
    call.callback(response)
  end
  local providersUrl = "http://localhost:20128/api/providers"
  local quotaUrl = "http://localhost:20128/api/usage/ag-1"
  local connections = {
    connections = { { id = "ag-1", provider = "antigravity", name = "Antigravity", isActive = true } },
  }
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    plan = "Pro",
    quotas = { gemini_session = { displayName = "Gemini (5h)", used = 20, total = 100 } },
  } })
  local baseline = h.data:snapshot()
  assertEqual(baseline.quotas[1].available, true, "Antigravity baseline available")
  assertEqual(baseline.quotas[1].quotas[1].used, 20, "Antigravity baseline row present")
  h.setNow(1100)
  assertTrue(h.data:refreshQuotas(), "Antigravity refresh accepted")
  respond(pending(providersUrl), { ok = true, status = 200, body = connections })
  respond(pending(quotaUrl), { ok = true, status = 200, body = {
    message = "Antigravity quota API access forbidden. Chat may still work.",
    quotas = {},
  } })
  local failed = h.data:snapshot()
  assertEqual(failed.quotas[1].available, true, "Antigravity forbidden preserves last-known account")
  assertEqual(failed.quotas[1].freshness, "stale", "Antigravity forbidden marks account stale")
  assertEqual(failed.quotas[1].quotas[1].used, 20, "Antigravity forbidden preserves prior rows")
  assertEqual(failed.quotas_freshness, "stale", "Antigravity forbidden marks snapshot stale")
  assertTrue(not contains(failed.quotas_reason or "", "forbidden"),
    "Antigravity raw message detail not exposed")
  assertEqual(failed.reconnecting, true, "Antigravity forbidden enters retry state")
end

-- 37. Strictly older unseen rows are ambiguous (historical reordering/window
-- shifting or late-published completions): display coverage is retained while
-- busy stays conservatively quiet; same-millisecond new completions still mark
-- busy, and strictly newer rows remain unambiguous.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120, busy_hold_seconds = 12 } })
  h.decoded["unsat-prime"] = {
    activeRequests = {},
    recentRequests = {
      { model = "newer-model", provider = "openai", timestamp = "2026-12-28T10:05:00.000Z" },
    },
  }
  h.decoded["unsat-old"] = {
    activeRequests = {},
    recentRequests = {
      { model = "newer-model", provider = "openai", timestamp = "2026-12-28T10:05:00.000Z" },
      { model = "older-model", provider = "openai", timestamp = "2026-12-28T10:01:00.000Z" },
    },
  }
  h.decoded["unsat-same-ms"] = {
    activeRequests = {},
    recentRequests = {
      { model = "same-ms-new", provider = "openai", timestamp = "2026-12-28T10:05:00.000Z" },
      { model = "newer-model", provider = "openai", timestamp = "2026-12-28T10:05:00.000Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function send(key)
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  send("unsat-prime")
  h.setNow(1005)
  send("unsat-old")
  local ambiguous = h.data:snapshot()
  assertEqual(ambiguous.busy, false,
    "strictly older unseen row conservatively avoids false busy when ambiguous")
  local displayedOlder = false
  for _, row in ipairs(ambiguous.recent_requests) do
    if row.model == "older-model" then displayedOlder = true end
  end
  assertTrue(displayedOlder,
    "late-published older row still updates displayed recent coverage")
  -- Repeating the same historical/older row must not later become busy.
  h.setNow(1008)
  send("unsat-old")
  assertEqual(h.data:snapshot().busy, false,
    "repeated ambiguous older row stays conservatively quiet")
  h.setNow(1010)
  send("unsat-same-ms")
  assertEqual(h.data:snapshot().busy, true,
    "same-millisecond new completion still creates busy in unsaturated history")
end

-- 38. Named activity frames increment the stream activity sequence so an older
-- REST response cannot restore stale busy rows while totals still update.
do
  local h = newHarness({ now = 1000 })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept=" .. accept } end)
  h.decoded["activity-seq-empty"] = {}
  local todayStats = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)[1].call
  local stream = h.streamCalls[1]
  stream.onLine("event: activity")
  stream.onLine("data: activity-seq-empty")
  stream.onLine("")
  todayStats.done = true
  todayStats.callback({ ok = true, status = 200, body = {
    totalRequests = 7, totalCost = 0.7, totalPromptTokens = 70,
    totalCompletionTokens = 35, totalCachedTokens = 0,
    activeRequests = { { model = "stale-rest-model", provider = "openai", count = 1 } },
    recentRequests = { { model = "stale-rest-recent", provider = "openai", timestamp = "2026-12-28T10:00:00Z" } },
    byModel = {},
  } })
  local state = h.data:snapshot()
  assertEqual(state.period_totals.today.requests, 7, "REST totals still update after named activity")
  assertEqual(#state.active_requests, 0, "old REST response cannot restore active rows after named activity")
  assertEqual(state.busy, false, "old REST response cannot restore busy after named activity")
  assertEqual(#state.recent_requests, 0, "old REST response cannot restore recent rows after named activity")
end

-- 39. Expired queued quota work aborts inside a synchronous submission pump
-- while the newest account handle is not yet assigned; the aborted cycle must
-- not dispatch that account and must settle/finalize so retry proceeds.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  h.data:refresh()
  h.data:refresh()
  local providersUrl = "http://localhost:20128/api/providers"
  local providerCalls = findHttp(h, function(request) return request.url == providersUrl end)
  local currentProvider = providerCalls[#providerCalls].call
  assertEqual(#h.httpCalls, 6, "six physical slots occupied before quota work")
  local connections = {}
  for index = 1, 5 do
    connections[index] = {
      id = "pump-" .. tostring(index), provider = "openai",
      name = "Pump " .. tostring(index), isActive = true,
    }
  end
  currentProvider.done = true
  currentProvider.callback({ ok = true, status = 200, body = { connections = connections } })
  local function quotaUrl(index)
    return "http://localhost:20128/api/usage/pump-" .. tostring(index)
  end
  local function quotaCall(index)
    local calls = findHttp(h, function(request) return request.url == quotaUrl(index) end)
    for _, item in ipairs(calls) do
      if not item.call.done then return item.call end
    end
    return nil
  end
  local firstQuota = quotaCall(1)
  assertTrue(firstQuota ~= nil, "first quota account dispatches into the one free slot")
  assertEqual(quotaCall(2), nil, "remaining quota accounts wait in the shared queue")

  h.setNow(1036)
  firstQuota.done = true
  firstQuota.callback({ ok = true, status = 200, body = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  } })
  assertEqual(#findHttp(h, function(request) return request.url == quotaUrl(5) end), 0,
    "aborted cycle never dispatches the account submitted during expiry pump")
  assertEqual(#h.httpCalls, 7, "no new physical HTTP call launched after queue-expiry abort")
  local final = h.data:snapshot()
  assertEqual(#final.quotas, 5, "all five quota accounts are finalized by the aborted cycle")
  for index = 1, 5 do
    assertEqual(final.quotas[index].available, false,
      "account " .. tostring(index) .. " unavailable in aborted cycle")
  end
  assertEqual(final.quotas_freshness, "unavailable", "aborted cycle publishes no fresh quota snapshot")
  assertEqual(final.quota_fetched_at, nil, "aborted cycle records no quota success time")
  assertEqual(final.reconnecting, true, "aborted cycle reports reconnecting")

  h.setNow(1038)
  h.data:update()
  assertEqual(#findHttp(h, function(request) return request.url == providersUrl end),
    #providerCalls + 1, "aborted cycle settles and schedules its bounded retry")
end

-- 40. Named provider events have separate ordering from full snapshots so
-- older REST active details for still-active providers are applied without
-- resurrecting inactive providers, and an in-flight ambiguity schedules a new
-- REST reconciliation cycle.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 2, busy_hold_seconds = 12 } })
  local oldAg = { model = "old-antigravity", provider = "antigravity", count = 1 }
  local oldOpen = { model = "old-openai", provider = "openai", count = 1 }
  local remainingAg = { model = "remaining-antigravity", provider = "antigravity", count = 1 }
  local staleOpen = { model = "stale-openai", provider = "openai", count = 1 }
  h.decoded["provider-order-full"] = {
    activeRequests = { oldAg, oldOpen },
    recentRequests = {},
  }
  h.decoded["provider-order-activity"] = { "antigravity" }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local stream = h.streamCalls[1]
  local function sendStream(key, eventName)
    if eventName ~= nil then stream.onLine("event: " .. eventName) end
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function body(requests, active, recent)
    return {
      totalRequests = requests, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = active or {}, recentRequests = recent or {}, byModel = {},
    }
  end
  local function pendingStats(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function respond(call, responseBody)
    assertTrue(call ~= nil, "expected pending stats call")
    call.done = true
    call.callback({ ok = true, status = 200, body = responseBody })
  end

  -- Full stream snapshot establishes detailed rows before the REST cycle.
  sendStream("provider-order-full")
  for _, period in ipairs(ObserverData.PERIODS) do
    respond(pendingStats(period), body(1, { oldAg, oldOpen }, {}))
  end
  local baseline = h.data:snapshot()
  assertEqual(baseline.period_totals.today.requests, 1, "baseline usage totals recorded")
  assertEqual(#baseline.active_requests, 2, "baseline active rows retained")

  -- The next poll dispatches REST, then a provider-only activity event arrives
  -- before that REST response. The event narrows providers to antigravity.
  h.setNow(1012)
  h.data:update()
  local todayCall = pendingStats("today")
  assertTrue(todayCall ~= nil, "next REST stats request is in flight")
  assertEqual(#findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end), 2, "second today REST request dispatched before named event")
  sendStream("provider-order-activity", "activity")
  local afterEvent = h.data:snapshot()
  assertEqual(#afterEvent.active_providers, 1, "named event records active provider")
  assertEqual(afterEvent.active_providers[1], "antigravity", "active provider is antigravity")

  respond(todayCall, body(7, { remainingAg, staleOpen }, {
    { model = "stale-recent", provider = "openai", timestamp = "2026-12-28T12:00:00Z" },
  }))
  local afterRest = h.data:snapshot()
  assertEqual(afterRest.period_totals.today.requests, 7, "REST totals still update after provider event")
  assertEqual(#afterRest.active_requests, 1, "filtered REST removes inactive provider stale row")
  assertEqual(afterRest.active_requests[1].model, "remaining-antigravity",
    "valid REST detail for still-active provider is retained")
  assertEqual(afterRest.busy, true, "remaining active detail keeps busy state")
  assertEqual(#afterRest.recent_requests, 0,
    "ambiguous older REST recent view is conservatively discarded")

  -- Finish the current stats cycle; the ambiguity schedules an immediate
  -- follow-up reconciliation cycle.
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do
    respond(pendingStats(period), body(8, { remainingAg }, {}))
  end
  local completed = h.data:snapshot()
  assertEqual(completed.period_totals.today.requests, 7, "today total remains from first response")
  assertEqual(completed.period_totals["60d"].requests, 8, "remaining periods complete the cycle")
  local todayBeforeReconcile = #findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)
  h.setNow(1013)
  h.data:update()
  local todayAfterReconcile = #findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)
  assertEqual(todayAfterReconcile, todayBeforeReconcile + 1,
    "ambiguous provider/REST ordering schedules a fresh REST reconciliation")
end

-- 41. A provider removed then re-added between REST dispatch and response must
-- not restore an older finished-model row from that ambiguous REST response;
-- a fresh reconciliation response can restore the new remaining model.
do
  local h = newHarness({ now = 1300, config = { refresh_seconds = 2, busy_hold_seconds = 12 } })
  local oldRow = { model = "removed-then-readded-old", provider = "openai", count = 1 }
  local freshRow = { model = "fresh-readded-model", provider = "openai", count = 1 }
  h.decoded["remove-readd-full"] = { activeRequests = { oldRow }, recentRequests = {} }
  h.decoded["remove-readd-back"] = { "openai" }
  h.decoded["remove-readd-gone"] = {}
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local stream = h.streamCalls[1]
  local function sendStream(key, eventName)
    if eventName ~= nil then stream.onLine("event: " .. eventName) end
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function body(total, active)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = active or {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function respondAll(active, total)
    for _, period in ipairs(ObserverData.PERIODS) do
      local call = pending(period)
      assertTrue(call ~= nil, "pending initial stats period " .. period)
      call.done = true
      call.callback({ ok = true, status = 200, body = body(total, active) })
    end
  end
  respondAll({ oldRow }, 1)
  sendStream("remove-readd-full")
  sendStream("remove-readd-back", "activity")
  local baseline = h.data:snapshot()
  assertEqual(#baseline.active_requests, 1, "baseline provider row active")
  assertEqual(baseline.active_requests[1].model, "removed-then-readded-old", "baseline model recorded")

  h.setNow(1312)
  h.data:update()
  local todayCall = pending("today")
  assertTrue(todayCall ~= nil, "next REST request dispatched before provider churn")
  sendStream("remove-readd-gone", "activity")
  local removed = h.data:snapshot()
  assertEqual(#removed.active_requests, 0, "removing provider clears active row")
  sendStream("remove-readd-back", "activity")
  assertEqual(#h.data:snapshot().active_requests, 0, "re-adding provider does not resurrect cleared row by itself")

  todayCall.done = true
  todayCall.callback({ ok = true, status = 200, body = body(7, { oldRow }) })
  local afterAmbiguous = h.data:snapshot()
  assertEqual(afterAmbiguous.period_totals.today.requests, 7, "REST totals still update")
  assertEqual(#afterAmbiguous.active_requests, 0,
    "provider removed and re-added since dispatch excludes stale REST model row")
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do
    local call = pending(period)
    assertTrue(call ~= nil, "remaining stats period " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(8, {}) })
  end
  h.setNow(1313)
  h.data:update()
  local freshCall = pending("today")
  assertTrue(freshCall ~= nil, "fresh reconciliation request starts after ambiguous restore")
  freshCall.done = true
  freshCall.callback({ ok = true, status = 200, body = body(9, { freshRow }) })
  local recovered = h.data:snapshot()
  assertEqual(#recovered.active_requests, 1, "fresh reconciliation restores active detail")
  assertEqual(recovered.active_requests[1].model, "fresh-readded-model",
    "fresh detail supersedes stale model once provider is stable")
end

-- 42. Repeated named-event churn during reconciliation is paced to the polling
-- interval instead of launching a fresh five-period stats cycle every tick.
do
  local h = newHarness({ now = 3000, config = { refresh_seconds = 120 } })
  local stream = nil
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  stream = h.streamCalls[1]
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function respondCycle(total)
    for _, period in ipairs(ObserverData.PERIODS) do
      local call = pending(period)
      if call == nil then return false end
      call.done = true
      call.callback({ ok = true, status = 200, body = body(total) })
    end
    return true
  end
  local function sendActivity(providers)
    h.decoded["storm-" .. tostring(providers[1] or "none")] = providers
    stream.onLine("event: activity")
    stream.onLine("data: storm-" .. tostring(providers[1] or "none"))
    stream.onLine("")
  end
  -- Prime an ambiguous initial stats cycle: dispatch first, then provider event.
  assertTrue(respondCycle(1), "initial stats cycle responded")
  sendActivity({ "openai" })
  -- Trigger first ambiguity on an in-flight request via refresh.
  assertTrue(h.data:refresh(), "refresh starts in-flight stats for event storm")
  stream = h.streamCalls[#h.streamCalls]
  sendActivity({ "antigravity" })
  assertTrue(respondCycle(2), "ambiguous cycle responded once")
  local statsBeforeStorm = #findHttp(h, function(request)
    return request.url:find("/api/usage/stats?period=", 1, true) ~= nil
  end)
  for tick = 3001, 3006 do
    h.setNow(tick)
    h.data:update()
    local today = pending("today")
    if today ~= nil then
      sendActivity(tick % 2 == 0 and { "openai" } or { "antigravity" })
      assertTrue(respondCycle(3), "forced reconciliation cycle responded")
    end
  end
  local statsAfterStorm = #findHttp(h, function(request)
    return request.url:find("/api/usage/stats?period=", 1, true) ~= nil
  end)
  local added = statsAfterStorm - statsBeforeStorm
  assertTrue(added <= 5, "event storm adds at most one five-period reconciliation in interval, added "
    .. tostring(added))
  local todayCalls = #findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)
  assertTrue(todayCalls <= 3, "event storm does not launch a today cycle every tick, got "
    .. tostring(todayCalls))
end

-- 43. Usage response callbacks arriving after their own 35 s deadline but before
-- the update watchdog tick are rejected as timeouts: a late 200 cannot commit
-- fresh success and a late 401 cannot invalidate the session.
do
  local h = newHarness({ now = 5000 })
  local unauthorized = {}
  h.data:setOnUnauthorized(function(reason) unauthorized[#unauthorized + 1] = reason end)
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local lateSuccess = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)[1].call
  h.setNow(5036)
  lateSuccess.callback({ ok = true, status = 200, body = {
    totalRequests = 9, totalCost = 0.9, totalPromptTokens = 90,
    totalCompletionTokens = 45, totalCachedTokens = 0,
    activeRequests = {}, recentRequests = {}, byModel = {},
  } })
  local lateState = h.data:snapshot()
  assertNil(lateState.period_totals.today, "late usage 200 does not commit fresh totals")
  assertEqual(lateState.usage_freshness, "unavailable", "late usage 200 leaves usage unavailable")
  assertTrue(contains(lateState.usage_reason or "", "Timed out"), "late usage 200 records timeout reason")
  assertEqual(lateState.reconnecting, true, "late usage 200 reports reconnecting")
  assertEqual(#unauthorized, 0, "late usage 200 does not notify auth loss")
  h.setNow(5038)
  h.data:update()
  assertEqual(#findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end), 2, "late usage timeout retries after initial backoff")

  local authH = newHarness({ now = 6000 })
  local authUnauthorized = {}
  authH.data:setOnUnauthorized(function(reason) authUnauthorized[#authUnauthorized + 1] = reason end)
  authH.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local late401 = findHttp(authH, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)[1].call
  authH.setNow(6036)
  late401.callback({ ok = true, status = 401, body = "denied" })
  local lateAuthState = authH.data:snapshot()
  assertEqual(#authUnauthorized, 0, "late usage 401 does not notify stale session loss")
  assertEqual(lateAuthState.usage_freshness, "unavailable", "late usage 401 classified as timeout")
  assertTrue(contains(lateAuthState.usage_reason or "", "Timed out"),
    "late usage 401 records timeout rather than auth reason")
  authH.setNow(6038)
  authH.data:update()
  assertEqual(#findHttp(authH, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end), 2, "late 401 session remains active and retries usage")

  local boundary = newHarness({ now = 7000 })
  boundary.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local atDeadline = findHttp(boundary, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)[1].call
  boundary.setNow(7035)
  atDeadline.callback({ ok = true, status = 200, body = {
    totalRequests = 3, totalCost = 0.3, totalPromptTokens = 30,
    totalCompletionTokens = 15, totalCachedTokens = 0,
    activeRequests = {}, recentRequests = {}, byModel = {},
  } })
  local boundaryState = boundary.data:snapshot()
  assertEqual(boundaryState.period_totals.today.requests, 3, "callback at exact 35 s deadline is accepted")
  assertEqual(boundaryState.period_freshness.today, "fresh", "deadline-boundary today period becomes fresh")
  assertNil(boundaryState.usage_reason, "deadline-boundary callback is not classified as timeout")
end

-- 44. A provider previously unknown to removal tracking must still be present
-- in every named snapshot since REST dispatch; [] then [openai] must exclude a
-- stale REST model row for openai.
do
  local h = newHarness({ now = 1500, config = { refresh_seconds = 2, busy_hold_seconds = 12 } })
  local staleRow = { model = "stale-unknown-provider-model", provider = "openai", count = 1 }
  h.decoded["unknown-provider-empty"] = {}
  h.decoded["unknown-provider-readd"] = { "openai" }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local stream = h.streamCalls[1]
  local function body(total, active)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = active or {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  for _, period in ipairs(ObserverData.PERIODS) do
    local call = pending(period)
    assertTrue(call ~= nil, "initial stats period " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(1, {}) })
  end
  h.setNow(1512)
  h.data:update()
  local today = pending("today")
  assertTrue(today ~= nil, "next today REST request in flight")
  stream.onLine("event: activity")
  stream.onLine("data: unknown-provider-empty")
  stream.onLine("")
  stream.onLine("event: activity")
  stream.onLine("data: unknown-provider-readd")
  stream.onLine("")
  today.done = true
  today.callback({ ok = true, status = 200, body = body(7, { staleRow }) })
  local state = h.data:snapshot()
  assertEqual(state.period_totals.today.requests, 7, "totals still update for unknown-provider ambiguity")
  assertEqual(#state.active_requests, 0,
    "provider must be present in every named snapshot since dispatch")
  assertEqual(state.busy, false, "stale model row does not restore busy")
end

-- 45. Reconciliation cooldown is set when the forced cycle actually dispatches,
-- preventing back-to-back forced cycles after a delayed dispatch.
do
  local h = newHarness({ now = 4000, config = { refresh_seconds = 2 } })
  h.decoded["dispatch-cooldown-a"] = { "openai" }
  h.decoded["dispatch-cooldown-b"] = { "antigravity" }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local stream = h.streamCalls[1]
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function sendActivity(key)
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats period " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end
  -- Initial cycle is ambiguous after dispatch, but finish it after the old
  -- scheduling-time cooldown would already have expired.
  local firstToday = pending("today")
  assertTrue(firstToday ~= nil, "initial today request in flight")
  sendActivity("dispatch-cooldown-a")
  firstToday.done = true
  firstToday.callback({ ok = true, status = 200, body = body(1) })
  h.setNow(4013)
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 2) end
  h.setNow(4014)
  h.data:update()
  local forcedToday = pending("today")
  assertTrue(forcedToday ~= nil, "forced reconciliation dispatches at 4014")
  sendActivity("dispatch-cooldown-b")
  forcedToday.done = true
  forcedToday.callback({ ok = true, status = 200, body = body(3) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 4) end
  local todayBeforeTick = #findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)
  h.setNow(4015)
  h.data:update()
  local todayAfterTick = #findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end)
  assertEqual(todayAfterTick, todayBeforeTick,
    "cooldown from actual dispatch prevents back-to-back forced stats cycle")
end

-- 46. Stream callbacks arriving after the 35 s stream/snapshot deadline but
-- before the update tick are rejected before processing: stale late lines and
-- 401 closes cannot revive or invalidate the session, while healthy heartbeats
-- keep a confirmed idle stream alive.
do
  local late = newHarness({ now = 5000 })
  late.decoded["late-stream-snapshot"] = {
    activeRequests = { { model = "late-model", provider = "openai", count = 1 } },
    recentRequests = {},
  }
  late.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local lateStream = late.streamCalls[1]
  late.setNow(5036)
  lateStream.onLine("data: late-stream-snapshot")
  lateStream.onLine("")
  local lateState = late.data:snapshot()
  assertNil(lateState.activity_updated_at, "late stream snapshot is not processed")
  assertEqual(lateState.activity_freshness, "unavailable", "late stream snapshot cannot mark fresh")
  assertEqual(lateState.busy, false, "late stream snapshot cannot mark busy")
  assertEqual(lateStream.stopped, true, "late stream is stopped by its deadline")
  assertEqual(lateState.reconnecting, true, "late stream reports reconnecting")
  assertEqual(#late.streamCalls, 1, "late stream does not immediately open another before backoff")

  local authH = newHarness({ now = 6000 })
  local unauthorized = {}
  authH.data:setOnUnauthorized(function(reason) unauthorized[#unauthorized + 1] = reason end)
  authH.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local lateClose = authH.streamCalls[1]
  authH.setNow(6036)
  lateClose.onClose({ ok = true, status = 401 })
  assertEqual(#unauthorized, 0, "late stream 401 close cannot notify stale auth loss")
  assertEqual(lateClose.stopped, true, "late closed stream is cleaned as deadline failure")
  local lateAuthState = authH.data:snapshot()
  assertTrue(contains(lateAuthState.activity_reason or "", "stalled"),
    "late stream close records deadline reason")
  assertEqual(lateAuthState.reconnecting, true, "late stream close reports reconnecting")
  authH.setNow(6038)
  authH.data:update()
  assertEqual(#authH.streamCalls, 2, "late stream close retries after initial stream backoff")

  local healthy = newHarness({ now = 7000 })
  healthy.decoded["healthy-stream-snapshot"] = {
    activeRequests = {}, recentRequests = {},
  }
  healthy.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local healthyStream = healthy.streamCalls[1]
  healthyStream.onLine("data: healthy-stream-snapshot")
  healthyStream.onLine("")
  healthy.setNow(7025)
  healthyStream.onLine(": ping")
  healthyStream.onLine("")
  healthy.setNow(7050)
  healthyStream.onLine(": ping")
  healthyStream.onLine("")
  assertEqual(healthyStream.stopped, false, "healthy 25 s heartbeats keep confirmed stream alive")
  assertEqual(#healthy.streamCalls, 1, "healthy heartbeat stream does not reconnect")
  local healthyState = healthy.data:snapshot()
  assertEqual(healthyState.activity_freshness, "fresh", "healthy heartbeat keeps activity fresh")
  assertEqual(healthyState.activity_updated_at, 7000, "heartbeat does not fabricate activity update time")
end

-- 47. Queued usage requests have a bounded queue wait and are rejected before
-- dispatch when a slot opens or on update, without touching active physical
-- slots, and preserve retry scheduling.
do
  local function saturatedUsageHarness()
    local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
    h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
    h.data:refresh()
    h.data:refresh()
    h.data:refresh()
    assertEqual(#h.httpCalls, 6, "six physical slots occupied with queued current usage")
    return h
  end
  local todayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function todayCount(h)
    return #findHttp(h, function(request) return request.url == todayUrl end)
  end

  local updateExpired = saturatedUsageHarness()
  local priorTodays = todayCount(updateExpired)
  assertEqual(priorTodays, 3, "three prior today requests were physically dispatched")
  updateExpired.setNow(1036)
  updateExpired.data:update()
  assertEqual(#updateExpired.httpCalls, 6,
    "update-time queued usage expiry launches no physical request")
  assertEqual(todayCount(updateExpired), priorTodays, "expired queued usage never dispatches")
  local updateState = updateExpired.data:snapshot()
  assertEqual(updateState.usage_freshness, "unavailable", "queued usage expiry marks usage unavailable")
  assertTrue(contains(updateState.usage_reason or "", "Timed out"),
    "queued usage expiry records timeout reason")
  assertEqual(updateState.reconnecting, true, "queued usage expiry enters reconnect backoff")

  local dispatchExpired = saturatedUsageHarness()
  local dispatchPrior = todayCount(dispatchExpired)
  dispatchExpired.setNow(1036)
  -- Free one physical slot without an update tick; expired queued usage must
  -- be rejected before dispatch instead of starting a stale request.
  local freed = dispatchExpired.httpCalls[1]
  freed.done = true
  freed.callback({ ok = true, status = 200, body = {} })
  assertEqual(#dispatchExpired.httpCalls, 6,
    "dispatch-time queued usage expiry launches no physical request")
  assertEqual(todayCount(dispatchExpired), dispatchPrior, "queued usage rejected before slot dispatch")
  local dispatchState = dispatchExpired.data:snapshot()
  assertTrue(contains(dispatchState.usage_reason or "", "Timed out"),
    "dispatch-time queued usage expiry records timeout")
  dispatchExpired.setNow(1038)
  dispatchExpired.data:update()
  assertEqual(todayCount(dispatchExpired), dispatchPrior + 1,
    "bounded queued timeout schedules a new usage retry")
end

-- 48. Forced reconciliation cooldown starts on the first forced usage request's
-- actual HTTP dispatch, not fetchStats invocation; saturated slots can delay
-- dispatch past the polling interval but within the queue deadline without
-- allowing a second forced cycle, and pending survives queue expiry.
do
  local h = newHarness({ now = 8000, config = { refresh_seconds = 2 } })
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function todayCount()
    return #findHttp(h, function(request) return request.url == statsTodayUrl end)
  end
  local function sendActivity(key, providers)
    h.decoded[key] = providers
    local stream = h.streamCalls[#h.streamCalls]
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  h.data:refresh()
  h.data:refresh()
  assertEqual(#h.httpCalls, 6, "six physical slots saturated before ambiguity")

  -- Current stats cycle is ambiguous: event arrives after its request dispatch.
  sendActivity("dispatch-cooldown-saturated-a", { "openai" })
  for _, period in ipairs(ObserverData.PERIODS) do respond(period, 1) end
  -- Finish by occupying the one freed slot with a fresh quota provider call,
  -- keeping all six physical slots full when the forced usage cycle is queued.
  assertTrue(h.data:refreshQuotas(), "quota refresh occupies remaining slot")
  assertEqual(#h.httpCalls, 11, "all six physical slots remain occupied")
  local todaysBeforeQueued = todayCount()
  h.data:update()
  assertEqual(#h.httpCalls, 11, "forced reconciliation starts queued behind saturated slots")
  assertEqual(todayCount(), todaysBeforeQueued, "forced usage not dispatched while saturated")

  h.setNow(8020) -- past the 12 s poll interval, inside the 35 s queue deadline
  local freed = h.httpCalls[1]
  freed.done = true
  freed.callback({ ok = true, status = 200, body = {} })
  assertEqual(todayCount(), todaysBeforeQueued + 1,
    "queued forced usage dispatches when slot opens after cooldown-length wait")
  local forcedToday = pending("today")
  assertTrue(forcedToday ~= nil, "forced today request in flight after delayed dispatch")
  sendActivity("dispatch-cooldown-saturated-b", { "antigravity" })
  forcedToday.done = true
  forcedToday.callback({ ok = true, status = 200, body = body(2) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do
    local call = pending(period)
    -- 24h..60d may be dispatched synchronously into freed slots sequentially.
    if call == nil then
      -- Responding one period launches the next; loop handled below.
      break
    end
    call.done = true
    call.callback({ ok = true, status = 200, body = body(3) })
  end
  -- Ensure any remaining periods of the forced cycle are answered.
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do
    local calls = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    local latest = calls[#calls] and calls[#calls].call
    if latest ~= nil and not latest.done then
      latest.done = true
      latest.callback({ ok = true, status = 200, body = body(3) })
    end
  end
  local beforeTick = todayCount()
  h.setNow(8021)
  h.data:update()
  assertEqual(todayCount(), beforeTick,
    "actual-dispatch cooldown prevents back-to-back forced cycle after saturated delay")
end

-- 49. A forced reconciliation that expires in the queue before dispatch keeps
-- its pending intent coalesced; the retry consumes it only when that usage
-- request actually dispatches, starting cooldown from that dispatch time.
do
  local h = newHarness({ now = 9000, config = { refresh_seconds = 2 } })
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function todayCount()
    return #findHttp(h, function(request) return request.url == statsTodayUrl end)
  end
  local function sendActivity(key, providers)
    h.decoded[key] = providers
    local stream = h.streamCalls[#h.streamCalls]
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  h.data:refresh()
  h.data:refresh()
  sendActivity("retained-reconcile-a", { "openai" })
  for _, period in ipairs(ObserverData.PERIODS) do respond(period, 1) end
  assertTrue(h.data:refreshQuotas(), "quota refresh occupies sixth physical slot")
  local todaysBeforeQueue = todayCount()
  h.data:update()
  assertEqual(#h.httpCalls, 11, "forced reconciliation queued behind saturated slots")

  -- Establish a confirmed stream snapshot after queuing the forced cycle so
  -- subsequent heartbeats keep line liveness healthy without needing to extend
  -- the snapshot deadline.
  local latestStream = h.streamCalls[#h.streamCalls]
  h.decoded["retained-reconcile-snapshot"] = { activeRequests = {}, recentRequests = {} }
  h.setNow(9010)
  latestStream.onLine("data: retained-reconcile-snapshot")
  latestStream.onLine("")
  h.setNow(9025)
  latestStream.onLine(": ping")
  latestStream.onLine("")
  h.setNow(9036)
  local freed = h.httpCalls[1]
  freed.done = true
  freed.callback({ ok = true, status = 200, body = {} })
  assertEqual(todayCount(), todaysBeforeQueue,
    "expired queued forced usage is rejected before dispatch")
  assertTrue(contains(h.data:snapshot().usage_reason or "", "Timed out"),
    "expired queued forced usage records timeout")

  -- Retry dispatches into the freed slot at 9038; pending intent must survive
  -- and start cooldown at actual dispatch 9038 -> 9050, not an expiry-based
  -- 9048. Deliver the ambiguous retry response at 9049 and verify no third
  -- cycle starts at 9050.
  h.setNow(9038)
  h.data:update()
  assertEqual(todayCount(), todaysBeforeQueue + 1, "queued retry dispatches when slot becomes available")
  local retriedToday = pending("today")
  assertTrue(retriedToday ~= nil, "retried forced today request in flight")
  h.setNow(9049)
  sendActivity("retained-reconcile-b", { "antigravity" })
  retriedToday.done = true
  retriedToday.callback({ ok = true, status = 200, body = body(2) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 3) end
  local beforeTick = todayCount()
  h.setNow(9050)
  h.data:update()
  assertEqual(todayCount(), beforeTick,
    "retained pending consumes cooldown at retry dispatch and avoids back-to-back cycle")
end

-- 50. A forced cycle consumes its cycle-local reconciliation flag exactly once
-- on first request dispatch. If that first period exceeds the cooldown and a
-- new ambiguity becomes pending, later periods of the same cycle must not
-- consume it while starting the follow-up without its own dispatch cooldown.
do
  local h = newHarness({ now = 10000, config = { refresh_seconds = 2 } })
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      if not calls[index].call.done then return calls[index].call end
    end
    return nil
  end
  local function todayCount()
    return #findHttp(h, function(request) return request.url == statsTodayUrl end)
  end
  local function sendActivity(key, providers)
    h.decoded[key] = providers
    local stream = h.streamCalls[#h.streamCalls]
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  -- Initial normal cycle schedules a pending forced reconciliation.
  local initialToday = pending("today")
  assertTrue(initialToday ~= nil, "initial today request in flight")
  sendActivity("cycle-once-a", { "openai" })
  initialToday.done = true
  initialToday.callback({ ok = true, status = 200, body = body(1) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 2) end
  assertEqual(todayCount(), 1, "initial cycle has one today request")

  -- Forced cycle #1 dispatches at 10001 and sets cooldown to 10013.
  h.setNow(10001)
  h.data:update()
  assertEqual(todayCount(), 2, "forced cycle #1 today request dispatches at 10001")
  -- First period exceeds the cooldown: its response arrives at 10014 after a
  -- new provider event, scheduling another pending ambiguity.
  h.setNow(10014)
  sendActivity("cycle-once-b", { "antigravity" })
  local forcedFirst = pending("today")
  assertTrue(forcedFirst ~= nil, "forced cycle #1 today request still in flight")
  forcedFirst.done = true
  forcedFirst.callback({ ok = true, status = 200, body = body(3) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 4) end
  assertEqual(todayCount(), 2, "cycle #1 does not start another request")

  -- Follow-up forced cycle dispatches at 10015. It must consume the retained
  -- pending intent and start its own cooldown at 10027, not leave the old
  -- later-period cooldown of 10026.
  h.setNow(10015)
  h.data:update()
  assertEqual(todayCount(), 3, "follow-up forced cycle dispatches at 10015")
  h.setNow(10016)
  sendActivity("cycle-once-c", { "openai" })
  h.setNow(10026)
  local followupToday = pending("today")
  assertTrue(followupToday ~= nil, "follow-up today request still in flight")
  followupToday.done = true
  followupToday.callback({ ok = true, status = 200, body = body(5) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 6) end
  local beforeThirdCheck = todayCount()
  h.setNow(10027)
  h.data:update()
  assertEqual(todayCount(), beforeThirdCheck,
    "follow-up dispatch cooldown is consumed from its first dispatch, not later periods")
  assertEqual(beforeThirdCheck, 3, "exactly two forced cycles plus initial were dispatched")
end

-- 51. A rejected HTTP start at 9000 must preserve pending forced reconciliation
-- so the accepted retry at 9002 starts cooldown at 9002 -> 9014; ambiguity at
-- 9013 must not launch a back-to-back cycle at 9014.
do
  local rejectNextUsage = false
  local rejectedStarts = 0
  local h
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      local call = calls[index].call
      if not call.rejected and not call.done then return call end
    end
    return nil
  end
  local function todayCount()
    return #findHttp(h, function(request) return request.url == statsTodayUrl end)
  end
  local function sendActivity(key, providers)
    h.decoded[key] = providers
    local stream = h.streamCalls[#h.streamCalls]
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end
  h = newHarness({
    now = 8999,
    config = { refresh_seconds = 2 },
    httpAccept = function(request, index)
      if rejectNextUsage and request.url:find("/api/usage/stats?period=", 1, true) ~= nil then
        rejectNextUsage = false
        rejectedStarts = rejectedStarts + 1
        return false
      end
      return true
    end,
  })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  local initialToday = pending("today")
  assertTrue(initialToday ~= nil, "initial today request accepted")
  sendActivity("rejected-start-a", { "openai" })
  initialToday.done = true
  initialToday.callback({ ok = true, status = 200, body = body(1) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 2) end

  -- Forced cycle start at 9000 is rejected by the HTTP adapter.
  rejectNextUsage = true
  h.setNow(9000)
  h.data:update()
  assertEqual(rejectedStarts, 1, "forced usage start rejected at 9000")
  assertEqual(h.data:snapshot().usage_reason, "Unable to reach 9Router",
    "rejected start records exact connection failure reason")
  assertEqual(todayCount(), 2, "rejected start plus initial request attempted")
  -- Retry waits initial backoff until 9002, then is accepted.
  h.setNow(9001)
  h.data:update()
  assertEqual(todayCount(), 2, "rejected start does not retry before 9002")
  h.setNow(9002)
  h.data:update()
  local retriedToday = pending("today")
  assertTrue(retriedToday ~= nil, "retry accepted at 9002")
  assertEqual(todayCount(), 3, "retry usage start dispatched at 9002")

  -- Ambiguity response at 9013 lies between the bad rejected-start cooldown
  -- 9012 and the correct accepted-dispatch cooldown 9014.
  h.setNow(9013)
  sendActivity("rejected-start-b", { "antigravity" })
  retriedToday.done = true
  retriedToday.callback({ ok = true, status = 200, body = body(3) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 4) end
  local beforeTick = todayCount()
  h.setNow(9014)
  h.data:update()
  assertEqual(todayCount(), beforeTick,
    "cooldown committed on accepted dispatch at 9002, not rejected start at 9000")
end

-- 52. A synchronous accepted HTTP response with new ambiguity exactly at the
-- accepted-dispatch cooldown boundary must be processed after onAccepted commits
-- cooldown/pending state; losing that ordering drops the follow-up cycle.
do
  local syncMode = false
  local syncBoundaryDone = false
  local h
  local stream
  local function body(total)
    return {
      totalRequests = total, totalCost = 0.1, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    }
  end
  h = newHarness({
    now = 11000,
    config = { refresh_seconds = 2 },
    httpRespond = function(request, index)
      if not syncMode then return nil end
      if request.url:find("/api/usage/stats?period=", 1, true) == nil then return nil end
      if not syncBoundaryDone then
        syncBoundaryDone = true
        -- Synchronous callback observes cooldown boundary at accepted dispatch 11013 + 12.
        h.setNow(11025)
        h.decoded["sync-cooldown-boundary-event"] = { "antigravity" }
        stream.onLine("event: activity")
        stream.onLine("data: sync-cooldown-boundary-event")
        stream.onLine("")
      end
      return { ok = true, status = 200, body = body(7) }
    end,
  })
  local statsTodayUrl = "http://localhost:20128/api/usage/stats?period=today"
  local function pending(period)
    local url = "http://localhost:20128/api/usage/stats?period=" .. period
    local calls = findHttp(h, function(request) return request.url == url end)
    for index = #calls, 1, -1 do
      local call = calls[index].call
      if not call.rejected and not call.done then return call end
    end
    return nil
  end
  local function todayCount()
    return #findHttp(h, function(request) return request.url == statsTodayUrl end)
  end
  local function sendActivity(key, providers)
    h.decoded[key] = providers
    stream.onLine("event: activity")
    stream.onLine("data: " .. key)
    stream.onLine("")
  end
  local function respond(period, total)
    local call = pending(period)
    assertTrue(call ~= nil, "pending stats " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = body(total) })
  end

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept = " .. accept } end)
  stream = h.streamCalls[1]
  h.decoded["sync-cooldown-snapshot"] = { activeRequests = {}, recentRequests = {} }
  stream.onLine("data: sync-cooldown-snapshot")
  stream.onLine("")
  local initialToday = pending("today")
  assertTrue(initialToday ~= nil, "initial today request in flight")
  initialToday.done = true
  initialToday.callback({ ok = true, status = 200, body = body(1) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 2) end
  assertEqual(todayCount(), 1, "initial cycle dispatched once")

  -- Next normal cycle dispatches after the stream snapshot, schedules forced
  -- reconciliation with an ambiguity event after dispatch.
  h.setNow(11012)
  h.data:update()
  local ambiguousToday = pending("today")
  assertTrue(ambiguousToday ~= nil, "post-snapshot normal cycle in flight")
  sendActivity("sync-cooldown-initial", { "openai" })
  ambiguousToday.done = true
  ambiguousToday.callback({ ok = true, status = 200, body = body(3) })
  for _, period in ipairs({ "24h", "7d", "30d", "60d" }) do respond(period, 4) end
  assertEqual(todayCount(), 2, "normal ambiguous cycle dispatched")

  syncMode = true
  h.setNow(11013)
  h.data:update()
  assertTrue(syncBoundaryDone, "synchronous accepted response advanced to cooldown boundary")
  assertEqual(todayCount(), 3, "forced synchronous cycle dispatched once")
  local beforeFollowup = todayCount()
  -- The boundary ambiguity must remain pending and start the follow-up cycle.
  h.setNow(11025)
  h.data:update()
  assertTrue(todayCount() > beforeFollowup,
    "synchronous response ambiguity at accepted-dispatch cooldown boundary preserves follow-up")
end

print("observer data tests passed")
