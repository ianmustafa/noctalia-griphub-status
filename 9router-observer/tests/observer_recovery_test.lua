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

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
local ObserverData = require("./observer_data.luau")

local function newHarness(options)
  options = options or {}
  local now = options.now or 1000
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
  local activeHttp = 0
  local maxActiveHttp = 0
  local data
  local harness = {
    settings = settings,
    httpCalls = httpCalls,
    streamCalls = streamCalls,
    decoded = decoded,
    setNow = function(value) now = value end,
    getChangeCount = function() return changeCount end,
    getActiveHttp = function() return activeHttp end,
    getMaxActiveHttp = function() return maxActiveHttp end,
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
      local call = { request = request, callback = callback, done = false, finished = false }
      httpCalls[#httpCalls + 1] = call
      activeHttp = activeHttp + 1
      if activeHttp > maxActiveHttp then maxActiveHttp = activeHttp end
      local function complete(response)
        if call.finished then return end
        call.finished = true
        call.done = true
        activeHttp = activeHttp - 1
        callback(response)
      end
      call.callback = complete
      call.respond = complete
      if options.httpAcceptReturn ~= nil then return options.httpAcceptReturn end
      return true
    end,
    httpStream = (not options.noStream) and function(request, onLine, onClose)
      local call = { request = request, onLine = onLine, onClose = onClose, stopped = false }
      streamCalls[#streamCalls + 1] = call
      return {
        stop = function()
          call.stopped = true
          call.wasStopped = true
        end,
      }
    end or nil,
    onChange = function() changeCount = changeCount + 1 end,
  })
  harness.data = data
  return harness
end

local function findHttp(h, predicate)
  local found = {}
  for index, call in ipairs(h.httpCalls) do
    if predicate(call.request) then found[#found + 1] = { index = index, call = call } end
  end
  return found
end

local function statsRequests(h, period)
  return findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
  end)
end

local function providerRequests(h)
  return findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/providers"
  end)
end

local function sendStreamFrame(stream, dataJson, eventName)
  if eventName ~= nil then stream.onLine("event: " .. eventName) end
  stream.onLine("data: " .. dataJson)
  stream.onLine("")
end

local function pendingStats(h, period)
  local requests = statsRequests(h, period)
  for _, item in ipairs(requests) do
    if not item.call.done then return item.call end
  end
  return nil
end

local function respondStatsCycle(h, payloadForPeriod)
  for _, period in ipairs(ObserverData.PERIODS) do
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "expected pending stats request for " .. period)
    call.done = true
    local payload = payloadForPeriod
    if type(payloadForPeriod) == "function" then payload = payloadForPeriod(period) end
    call.callback({ ok = true, status = 200, body = payload })
  end
end

local function respondRemainingStats(h, payloadForPeriod)
  for _, period in ipairs(ObserverData.PERIODS) do
    local call = pendingStats(h, period)
    if call ~= nil then
      call.done = true
      local payload = payloadForPeriod
      if type(payloadForPeriod) == "function" then payload = payloadForPeriod(period) end
      call.callback({ ok = true, status = 200, body = payload })
    end
  end
end

local function usagePayload(requests)
  return {
    totalRequests = requests,
    totalCost = 0.1,
    totalPromptTokens = 10,
    totalCompletionTokens = 5,
    totalCachedTokens = 0,
    activeRequests = {},
    recentRequests = {},
    byModel = {},
  }
end

local function respondEmptyQuotas(h)
  local providers = providerRequests(h)
  local call = providers[#providers] and providers[#providers].call
  assertTrue(call ~= nil, "expected pending provider request")
  call.done = true
  call.callback({ ok = true, status = 200, body = { connections = {} } })
end

-- 1. Healthy idle streams kept alive by heartbeat lines are not treated as
-- failed for lack of activity; a silent stream is replaced and stale activity
-- is never shown as live.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.decoded["stream-initial"] = {
    activeRequests = { { model = "claude-sonnet", provider = "antigravity", count = 1 } },
    recentRequests = {
      { model = "claude-sonnet", provider = "antigravity", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, usagePayload(1))
  respondEmptyQuotas(h)
  local firstStream = h.streamCalls[1]
  sendStreamFrame(firstStream, "stream-initial")

  local live = h.data:snapshot()
  assertEqual(live.busy, true, "live snapshot marks busy")
  assertEqual(live.activity_freshness, "fresh", "stream snapshot is fresh")
  assertEqual(live.activity_available, true, "stream snapshot is available")
  assertEqual(live.reconnecting, false, "fresh stream is not reconnecting")

  -- Heartbeats keep an idle stream healthy for much longer than the heartbeat
  -- interval without any activity frames.
  for step = 1, 4 do
    local t = 1000 + step * 25
    h.setNow(t)
    firstStream.onLine(": ping")
    firstStream.onLine("")
    h.data:update()
    assertEqual(#h.streamCalls, 1, "heartbeat does not replace healthy stream at " .. tostring(t))
    assertEqual(firstStream.stopped, false, "healthy stream is not stopped")
    assertEqual(h.data:snapshot().activity_freshness, "fresh", "idle heartbeat keeps activity fresh")
  end

  -- Silence beyond the liveness deadline replaces the stuck stream.
  h.setNow(1166)
  h.data:update()
  assertEqual(#h.streamCalls, 1, "stalled stream is stopped before paced reconnect")
  assertEqual(firstStream.stopped, true, "stalled stream is stopped")
  local stalled = h.data:snapshot()
  assertEqual(stalled.busy, false, "stale activity is not shown as live/busy")
  assertEqual(#stalled.active_requests, 0, "stale active requests are cleared")
  assertEqual(stalled.activity_available, true, "last-known activity remains available")
  assertEqual(stalled.activity_freshness, "stale", "last-known activity marked stale")
  assertEqual(stalled.last_model, "claude-sonnet", "last model is preserved as stale last-known")
  assertEqual(#stalled.recent_requests, 1, "recent requests are preserved as last-known")
  assertEqual(stalled.reconnecting, true, "stalled stream reports reconnecting")
  assertTrue(stalled.activity_reason ~= nil and stalled.activity_reason ~= "", "stall reason recorded")

  -- A paced update opens the replacement stream.
  h.data:update()
  assertEqual(#h.streamCalls, 1, "reconnect waits for retry delay")
  h.setNow(1170)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "stalled stream is replaced after retry delay")
  local secondStream = h.streamCalls[2]

  -- Late callbacks from the superseded stream cannot change newer state.
  local beforeLate = h.data:snapshot()
  firstStream.onLine(": ping")
  sendStreamFrame(firstStream, "stream-initial")
  firstStream.onClose({ ok = true, status = 200 })
  local afterLate = h.data:snapshot()
  assertEqual(afterLate.activity_freshness, beforeLate.activity_freshness, "late old stream lines ignored")
  assertEqual(#afterLate.active_requests, #beforeLate.active_requests, "late old stream snapshot ignored")
  assertEqual(#h.streamCalls, 2, "late close does not schedule extra stream")

  -- A replacement heartbeat keeps the stream alive but does not unmask activity
  -- before the replacement stream delivers a valid activity snapshot.
  secondStream.onLine(": ping")
  secondStream.onLine("")
  local afterHeartbeat = h.data:snapshot()
  assertEqual(afterHeartbeat.activity_reconnecting, true, "replacement heartbeat keeps activity masked")
  assertEqual(afterHeartbeat.reconnecting, true, "replacement heartbeat keeps reconnecting")
  assertEqual(afterHeartbeat.activity_freshness, "stale", "heartbeat does not mark stale activity fresh")

  -- The replacement stream restores fresh activity on its first snapshot.
  sendStreamFrame(secondStream, "stream-initial")
  local recovered = h.data:snapshot()
  assertEqual(recovered.activity_reconnecting, false, "replacement snapshot clears activity reconnecting")
  assertEqual(recovered.activity_freshness, "fresh", "replacement stream snapshot recovers freshness")
  assertEqual(recovered.reconnecting, false, "recovered stream clears reconnecting")
  assertNil(recovered.activity_reason, "recovered activity clears stale reason")
  assertEqual(recovered.busy, true, "recovered active request is live again")
end

-- 1b. A network outage with a silent stream and failing REST checks stays
-- reconnecting across the stream liveness deadline while stale activity clears.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 5 } })
  h.decoded["stream-initial"] = {
    activeRequests = { { model = "claude-sonnet", provider = "antigravity", count = 1 } },
    recentRequests = {
      { model = "claude-sonnet", provider = "antigravity", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, usagePayload(1))
  respondEmptyQuotas(h)
  local firstStream = h.streamCalls[1]
  sendStreamFrame(firstStream, "stream-initial")

  local function failPending()
    local pending = {}
    for _, call in ipairs(h.httpCalls) do
      if not call.done then pending[#pending + 1] = call end
    end
    for _, call in ipairs(pending) do
      call.done = true
      call.callback({ ok = false, status = 0, body = "" })
    end
    return #pending
  end

  h.setNow(1030)
  h.data:update()
  assertTrue(failPending() > 0, "due offline checks started")
  local firstFailure = h.data:snapshot()
  assertEqual(firstFailure.reconnecting, true, "failed checks report reconnecting immediately")
  assertEqual(firstFailure.activity_reconnecting, false,
    "failed usage/quota checks alone do not mark activity reconnecting")
  assertEqual(firstFailure.activity_freshness, "fresh", "activity awaits its liveness deadline")

  local clearedAt = nil
  for t = 1031, 1120 do
    h.setNow(t)
    h.data:update()
    failPending()
    local s = h.data:snapshot()
    assertEqual(s.reconnecting, true, "outage stays reconnecting at second " .. tostring(t))
    if s.activity_freshness == "stale" and clearedAt == nil then
      clearedAt = t
      assertEqual(s.activity_reconnecting, true, "stalled stream reports activity reconnecting")
      assertEqual(s.busy, false, "stale activity is not shown as busy")
      assertEqual(#s.active_requests, 0, "stale active requests are cleared")
      assertEqual(s.last_model, "claude-sonnet", "last model is preserved as stale last-known")
    end
  end
  assertTrue(clearedAt ~= nil and clearedAt > 1035, "silent stream becomes stale after deadline")
end

-- 1c. Usage/quota retries alone leave a healthy stream's live activity visible.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 5 } })
  h.decoded["stream-active"] = {
    activeRequests = { { model = "claude-sonnet", provider = "antigravity", count = 1 } },
    recentRequests = {
      { model = "claude-sonnet", provider = "antigravity", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, usagePayload(1))
  respondEmptyQuotas(h)
  local stream = h.streamCalls[1]
  sendStreamFrame(stream, "stream-active")

  h.setNow(1030)
  h.data:update()
  local stats = pendingStats(h, "today")
  assertTrue(stats ~= nil, "next usage cycle started")
  stats.done = true
  stats.callback({ ok = false, status = 0, body = "" })
  local providers = providerRequests(h)
  local providerCall = providers[#providers] and providers[#providers].call
  if providerCall ~= nil and not providerCall.done then
    providerCall.done = true
    providerCall.callback({ ok = true, status = 200, body = { connections = {} } })
  end

  local retrying = h.data:snapshot()
  assertEqual(retrying.reconnecting, true, "usage failure reports global retrying")
  assertEqual(retrying.activity_reconnecting, false, "usage failure does not mark activity reconnecting")
  assertEqual(retrying.activity_freshness, "fresh", "healthy stream stays fresh")
  assertEqual(retrying.busy, true, "healthy stream keeps live activity busy")
  assertEqual(#retrying.active_requests, 1, "healthy stream keeps active request")

  stream.onLine(": ping")
  stream.onLine("")
  local afterPing = h.data:snapshot()
  assertEqual(afterPing.reconnecting, true, "usage retry still reported globally")
  assertEqual(afterPing.activity_reconnecting, false, "stream heartbeat stays healthy")
  assertEqual(afterPing.activity_freshness, "fresh", "stream heartbeat keeps activity fresh")
  assertEqual(afterPing.busy, true, "live activity remains busy after heartbeat")
end

-- 1d. A stream failure before its first snapshot stays masked through REST
-- fallback, heartbeat-only replacement and named activity frames until a valid
-- stream activity snapshot arrives.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.decoded["activity-providers"] = { "openai", "antigravity" }
  h.decoded["stream-recovered"] = {
    activeRequests = { { model = "live-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "live-model", provider = "openai", timestamp = "2026-12-28T12:30:00Z" },
    },
  }
  local restFallback = {
    totalRequests = 2,
    totalCost = 0.2,
    totalPromptTokens = 20,
    totalCompletionTokens = 10,
    totalCachedTokens = 0,
    byModel = {},
    activeRequests = { { model = "rest-stale", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "rest-stale", provider = "openai", timestamp = "2026-12-28T12:00:00Z" },
    },
  }

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local firstStream = h.streamCalls[1]
  firstStream.onClose({ ok = false, status = 0 })
  local failed = h.data:snapshot()
  assertEqual(failed.activity_reconnecting, true, "stream failure before first snapshot masks activity")
  assertEqual(failed.activity_freshness, "unavailable", "failed initial stream has no activity yet")

  -- REST fallback can provide an activity shape while the stream is still down.
  respondStatsCycle(h, restFallback)
  respondEmptyQuotas(h)
  local fallback = h.data:snapshot()
  assertEqual(fallback.activity_reconnecting, true, "REST fallback remains masked until a stream snapshot")
  assertEqual(fallback.reconnecting, true, "REST fallback does not claim the stream recovered")
  assertEqual(fallback.activity_freshness, "fresh", "REST fallback still updates its own snapshot")
  assertEqual(fallback.busy, true, "REST fallback data is held but masked by activity reconnecting")
  assertEqual(fallback.active_requests[1].model, "rest-stale", "REST fallback active request recorded")

  -- Replacement stream opens; a heartbeat is liveness only, not an activity snapshot.
  h.setNow(1002)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "replacement stream starts after backoff")
  respondStatsCycle(h, restFallback)
  respondEmptyQuotas(h)
  local replacement = h.streamCalls[2]
  replacement.onLine(": ping")
  replacement.onLine("")
  local heartbeat = h.data:snapshot()
  assertEqual(heartbeat.activity_reconnecting, true, "heartbeat keeps activity masked")
  assertEqual(heartbeat.reconnecting, true, "heartbeat does not clear stream reconnecting")
  assertEqual(heartbeat.activity_freshness, "fresh", "heartbeat leaves fallback freshness unchanged")

  -- 0.6.5 sends a named provider-list activity frame before the full snapshot;
  -- it is liveness only and must not unmask active requests.
  sendStreamFrame(replacement, "activity-providers", "activity")
  local named = h.data:snapshot()
  assertEqual(#named.active_providers, 2, "named activity frame updates active providers")
  assertEqual(named.activity_reconnecting, true, "named activity frame keeps activity masked")
  assertEqual(named.reconnecting, true, "named activity frame keeps reconnecting")

  -- A non-empty object-shaped activeRequests is not an array list and must not
  -- confirm live activity; stale REST active requests are cleared and published,
  -- and a following heartbeat still does not unmask.
  h.decoded["malformed-active"] = {
    activeRequests = {
      unexpected = { model = "malformed-model", provider = "openai", count = 1 },
    },
  }
  local malformedChanges = h.getChangeCount()
  sendStreamFrame(replacement, "malformed-active")
  replacement.onLine(": ping")
  replacement.onLine("")
  local malformed = h.data:snapshot()
  assertEqual(malformed.activity_reconnecting, true, "malformed activeRequests keeps activity masked")
  assertEqual(malformed.reconnecting, true, "malformed activeRequests keeps reconnecting")
  assertEqual(#malformed.active_requests, 0, "malformed activeRequests clears stale active requests")
  assertTrue(h.getChangeCount() > malformedChanges, "malformed activeRequests publishes cleared state")

  -- Partial recentRequests-only frame cannot confirm live activity: it keeps
  -- reconnecting masking, clears stale active requests, and publishes the change.
  h.decoded["recent-only"] = {
    recentRequests = {
      { model = "recent-partial", provider = "openai", timestamp = "2026-12-28T12:10:00Z" },
    },
  }
  local recentChanges = h.getChangeCount()
  sendStreamFrame(replacement, "recent-only")
  local partial = h.data:snapshot()
  assertEqual(partial.activity_reconnecting, true, "recent-only snapshot keeps activity masked")
  assertEqual(partial.reconnecting, true, "recent-only snapshot does not clear reconnecting")
  assertEqual(#partial.active_requests, 0, "recent-only snapshot clears stale active requests")
  assertEqual(partial.busy, false, "recent-only snapshot does not show stale active activity")
  assertEqual(partial.activity_freshness, "stale", "unconfirmed partial snapshot marks activity stale")
  assertTrue(h.getChangeCount() > recentChanges, "recent-only snapshot publishes its state changes")
  assertEqual(partial.last_model, "recent-partial", "recent-only snapshot updates retained recent model")

  -- Heartbeat-only replacement stays live but the initial snapshot deadline is
  -- independent of line liveness and replaces it with bounded backoff.
  h.setNow(1037)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "replacement at snapshot deadline is still active")
  assertEqual(replacement.stopped, false, "replacement not stopped at snapshot deadline")
  local atDeadline = h.data:snapshot()
  assertEqual(atDeadline.activity_reconnecting, true, "snapshot deadline keeps activity masked")
  h.setNow(1038)
  h.data:update()
  assertEqual(replacement.stopped, true, "heartbeat-only replacement stopped after snapshot deadline")
  assertEqual(#h.streamCalls, 2, "snapshot timeout waits for bounded backoff")
  local timedOut = h.data:snapshot()
  assertEqual(timedOut.activity_reconnecting, true, "snapshot timeout keeps activity masked")
  assertEqual(timedOut.reconnecting, true, "snapshot timeout keeps reconnecting")
  assertTrue(contains(timedOut.activity_reason or "", "snapshot"), "snapshot timeout reason recorded")
  h.setNow(1039)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "snapshot timeout retry waits backoff")
  h.setNow(1040)
  h.data:update()
  assertEqual(#h.streamCalls, 3, "snapshot timeout retries after initial backoff")
  local secondReplacement = h.streamCalls[3]

  -- A valid full stream snapshot unmasks live activity.
  sendStreamFrame(secondReplacement, "stream-recovered")
  local recovered = h.data:snapshot()
  assertEqual(recovered.activity_reconnecting, false, "valid snapshot clears activity reconnecting")
  assertEqual(recovered.reconnecting, false, "valid snapshot clears global reconnecting")
  assertEqual(recovered.activity_freshness, "fresh", "valid snapshot keeps activity fresh")
  assertEqual(recovered.busy, true, "valid snapshot unmasks live activity")
  assertEqual(recovered.display_model, "live-model", "valid snapshot replaces REST fallback model")
  assertEqual(recovered.active_requests[1].model, "live-model", "valid snapshot supplies live active request")

  -- Once a valid snapshot has arrived, idle heartbeats keep the stream healthy
  -- and the snapshot deadline no longer applies.
  for step = 1, 3 do
    h.setNow(1040 + step * 25)
    secondReplacement.onLine(": ping")
    secondReplacement.onLine("")
    h.data:update()
    local healthy = h.data:snapshot()
    assertEqual(#h.streamCalls, 3, "heartbeat after snapshot does not replace stream")
    assertEqual(secondReplacement.stopped, false, "snapshot-backed stream stays active")
    assertEqual(healthy.activity_reconnecting, false, "snapshot-backed stream is not reconnecting")
    assertEqual(healthy.reconnecting, false, "snapshot-backed stream clears global reconnecting")
    assertEqual(healthy.activity_freshness, "fresh", "heartbeat keeps snapshot-backed stream fresh")
    assertEqual(healthy.busy, true, "live activity stays visible after heartbeat")
  end
end

-- 1e. Empty activeRequests tables are accepted as empty lists: Noctalia's
-- json.decode maps both [] and {} to the same plain empty Lua table, so an empty
-- object and empty array cannot be distinguished after decoding.
do
  local h = newHarness({ now = 1500, config = { refresh_seconds = 120 } })
  h.decoded["empty-active"] = { activeRequests = {}, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  sendStreamFrame(h.streamCalls[1], "empty-active")
  local state = h.data:snapshot()
  assertEqual(state.activity_reconnecting, false, "empty active list confirms the stream snapshot")
  assertEqual(state.activity_available, true, "empty active list makes activity available")
  assertEqual(state.activity_freshness, "fresh", "empty active list marks activity fresh")
end

-- 1f. Snapshot array validation is bounded to the retained prefix, accepts
-- normal 9Router shapes larger than the UI caps, and truncates to those caps.
do
  local h = newHarness({ now = 1600, config = { refresh_seconds = 120 } })
  local active = {}
  for index = 1, 12 do
    active[index] = { model = "active-" .. tostring(index), provider = "openai", count = 1 }
  end
  local recent = {}
  for index = 1, 20 do
    recent[index] = {
      model = "recent-" .. tostring(index), provider = "openai",
      timestamp = string.format("2026-12-28T12:%02d:00Z", index),
    }
  end
  h.decoded["normal-large"] = { activeRequests = active, recentRequests = recent }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  sendStreamFrame(h.streamCalls[1], "normal-large")
  local state = h.data:snapshot()
  assertEqual(state.activity_reconnecting, false, "normal larger snapshot confirms live activity")
  assertEqual(state.activity_freshness, "fresh", "normal larger snapshot is fresh")
  assertEqual(#state.active_requests, 10, "active requests truncate to MAX_ACTIVE")
  assertEqual(#state.recent_requests, 15, "recent requests truncate to MAX_RECENT")
  assertEqual(state.active_requests[1].model, "active-1", "first active request retained")
end

do
  local h = newHarness({ now = 1700, config = { refresh_seconds = 120 } })
  local oversized = {}
  for index = 1, 10 do
    oversized[index] = { model = "active-" .. tostring(index), provider = "openai", count = 1 }
  end
  for index = 11, 1000 do oversized[index] = "ignored-tail" end
  h.decoded["oversized-active"] = { activeRequests = oversized, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  sendStreamFrame(h.streamCalls[1], "oversized-active")
  local state = h.data:snapshot()
  assertEqual(state.activity_reconnecting, false, "oversized array validates only retained prefix")
  assertEqual(#state.active_requests, 10, "oversized array truncates without full validation scan")
  assertEqual(state.active_requests[1].model, "active-1", "oversized array keeps retained prefix")
end

-- 1g. Unconfirmed partial or malformed snapshots after a previously healthy
-- stream mark activity stale and restart a bounded valid-snapshot deadline.
do
  local h = newHarness({ now = 2000, config = { refresh_seconds = 120 } })
  h.decoded["healthy"] = {
    activeRequests = { { model = "live-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "live-model", provider = "openai", timestamp = "2026-12-28T12:30:00Z" },
    },
  }
  h.decoded["partial"] = {
    recentRequests = {
      { model = "partial-model", provider = "openai", timestamp = "2026-12-28T12:31:00Z" },
    },
  }
  h.decoded["malformed"] = {
    activeRequests = {
      unexpected = { model = "bad-model", provider = "openai", count = 1 },
    },
  }
  h.decoded["recovered"] = {
    activeRequests = { { model = "recovered-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "recovered-model", provider = "openai", timestamp = "2026-12-28T12:32:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, usagePayload(1))
  respondEmptyQuotas(h)
  local first = h.streamCalls[1]
  sendStreamFrame(first, "healthy")
  local healthy = h.data:snapshot()
  assertEqual(healthy.activity_freshness, "fresh", "baseline healthy stream fresh")
  assertEqual(healthy.reconnecting, false, "baseline healthy stream not reconnecting")

  -- Partial recentRequests-only snapshot after healthy stream must not stay fresh.
  h.setNow(2010)
  sendStreamFrame(first, "partial")
  local partial = h.data:snapshot()
  assertEqual(partial.activity_freshness, "stale", "partial after healthy marks activity stale")
  assertEqual(partial.activity_reconnecting, true, "partial after healthy marks activity reconnecting")
  assertEqual(partial.reconnecting, true, "partial after healthy reports reconnecting")
  assertEqual(#partial.active_requests, 0, "partial after healthy clears active requests")
  assertEqual(partial.busy, false, "partial after healthy is not busy")
  h.setNow(2035)
  first.onLine(": ping")
  first.onLine("")
  h.data:update()
  assertEqual(#h.streamCalls, 1, "heartbeat during restarted snapshot deadline keeps stream")
  h.setNow(2045)
  h.data:update()
  assertEqual(first.stopped, false, "restarted snapshot deadline is inclusive")
  h.setNow(2046)
  h.data:update()
  assertEqual(first.stopped, true, "restarted snapshot deadline replaces unhealthy stream")
  h.setNow(2048)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "replacement starts after bounded retry")
  local second = h.streamCalls[2]
  sendStreamFrame(second, "recovered")
  local recovered = h.data:snapshot()
  assertEqual(recovered.activity_freshness, "fresh", "valid snapshot restores freshness")
  assertEqual(recovered.reconnecting, false, "valid snapshot clears reconnecting")
  respondStatsCycle(h, usagePayload(1))
  respondEmptyQuotas(h)

  -- Malformed activeRequests object after a healthy stream behaves the same.
  h.setNow(2058)
  sendStreamFrame(second, "malformed")
  local malformed = h.data:snapshot()
  assertEqual(malformed.activity_freshness, "stale", "malformed after healthy marks activity stale")
  assertEqual(malformed.activity_reconnecting, true, "malformed after healthy marks activity reconnecting")
  assertEqual(malformed.reconnecting, true, "malformed after healthy reports reconnecting")
  assertEqual(malformed.busy, false, "malformed after healthy is not busy")
  h.setNow(2083)
  second.onLine(": ping")
  second.onLine("")
  h.data:update()
  assertEqual(#h.streamCalls, 2, "heartbeat during malformed snapshot deadline keeps stream")
  h.setNow(2093)
  h.data:update()
  assertEqual(second.stopped, false, "malformed snapshot deadline restarted and inclusive")
  h.setNow(2094)
  h.data:update()
  assertEqual(second.stopped, true, "malformed snapshot deadline replaces stream")
  h.setNow(2096)
  h.data:update()
  assertEqual(#h.streamCalls, 3, "malformed snapshot replacement starts after retry")
  sendStreamFrame(h.streamCalls[3], "recovered")
  local final = h.data:snapshot()
  assertEqual(final.activity_freshness, "fresh", "valid snapshot after malformed restores freshness")
  assertEqual(final.reconnecting, false, "valid snapshot after malformed clears reconnecting")
end

-- 2. Usage freshness is independent, missing callbacks are replaced after the
-- request watchdog, retries are paced, and superseded responses cannot apply.
do
  local h = newHarness({ now = 1000 })
  h.decoded["usage-stream"] = { activeRequests = {}, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local stream = h.streamCalls[1]
  local function heartbeat()
    stream.onLine(": ping")
    stream.onLine("")
  end
  sendStreamFrame(stream, "usage-stream")
  respondStatsCycle(h, usagePayload(5))
  local fresh = h.data:snapshot()
  assertEqual(fresh.usage_freshness, "fresh", "completed stats cycle is fresh")
  assertEqual(fresh.usage_updated_at, 1000, "usage records last successful update")
  assertEqual(fresh.period_freshness.today, "fresh", "today period is fresh")
  assertEqual(fresh.quotas_freshness, "unavailable", "usage success does not make unfetched quotas fresh")
  assertEqual(fresh.quota_fetched_at, nil, "usage success does not set quota update time")
  respondEmptyQuotas(h)

  -- The next periodic cycle starts a fresh request and then stalls silently.
  h.setNow(1030)
  heartbeat()
  h.data:update()
  local stalled = pendingStats(h, "today")
  assertTrue(stalled ~= nil, "periodic poll starts a new stats cycle")
  assertEqual(#statsRequests(h, "today"), 2, "second today request issued")
  respondEmptyQuotas(h)
  h.setNow(1065)
  heartbeat()
  h.data:update()
  assertEqual(#statsRequests(h, "today"), 2, "request at watchdog deadline is still in flight")
  h.setNow(1066)
  heartbeat()
  h.data:update()
  local expired = h.data:snapshot()
  assertEqual(expired.usage_freshness, "stale", "stalled usage becomes stale")
  assertEqual(expired.period_freshness.today, "stale", "stalled period marked stale")
  assertEqual(expired.period_totals.today.requests, 5, "last-known usage retained while stale")
  assertEqual(expired.usage_updated_at, 1000, "stale usage keeps last successful update time")
  assertTrue(expired.usage_reason ~= nil and expired.usage_reason ~= "", "stall reason recorded")
  assertEqual(expired.reconnecting, true, "stalled request reports reconnecting")
  assertEqual(#statsRequests(h, "today"), 2, "expiry waits for paced retry")

  h.setNow(1068)
  heartbeat()
  h.data:update()
  local retry = pendingStats(h, "today")
  assertTrue(retry ~= nil, "usage retry starts after initial backoff")
  assertEqual(#statsRequests(h, "today"), 3, "retry issues a replacement request")

  -- A late response from the superseded cycle is ignored.
  stalled.done = true
  stalled.callback({ ok = true, status = 200, body = usagePayload(99) })
  assertEqual(h.data:snapshot().period_totals.today.requests, 5, "late superseded stats response ignored")

  respondStatsCycle(h, usagePayload(8))
  local recovered = h.data:snapshot()
  assertEqual(recovered.usage_freshness, "fresh", "successful retry recovers usage freshness")
  assertEqual(recovered.period_totals.today.requests, 8, "successful retry updates usage")
  assertEqual(recovered.usage_updated_at, 1068, "successful retry updates success time")
  assertNil(recovered.usage_reason, "successful retry clears stale reason")
  assertEqual(recovered.reconnecting, false, "successful retry clears reconnecting")

  -- A never-fetched failure stays unavailable rather than stale or zero.
  local never = newHarness({ now = 2000 })
  never.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local first = pendingStats(never, "today")
  assertTrue(first ~= nil, "initial stats request issued")
  first.done = true
  first.callback({ ok = false, status = 0, body = "" })
  local failed = never.data:snapshot()
  assertEqual(failed.usage_freshness, "unavailable", "never-fetched usage failure stays unavailable")
  assertNil(failed.period_totals.today, "failed first usage never fabricates values")
  assertTrue(failed.usage_reason ~= nil and failed.usage_reason ~= "", "failure reason recorded")
  assertEqual(failed.reconnecting, true, "failed first usage reports reconnecting")
  never.setNow(2001)
  never.data:update()
  assertEqual(#statsRequests(never, "today"), 1, "retry waits initial backoff")
  never.setNow(2002)
  never.data:update()
  assertEqual(#statsRequests(never, "today"), 2, "retry begins after initial backoff")
end

local function pendingQuota(h, connectionId)
  local requests = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/" .. connectionId
  end)
  for _, item in ipairs(requests) do
    if not item.call.done then return item.call end
  end
  return nil
end

-- 3. Quotas reconcile independently, stalled quota requests are replaced, and
-- partial failures preserve last-known account data as stale.
do
  local providersBody = {
    connections = {
      { id = "c1", provider = "openai", name = "OpenAI", isActive = true },
      { id = "c2", provider = "antigravity", name = "Antigravity", isActive = true },
    },
  }
  local h = newHarness({ now = 3000, config = { refresh_seconds = 120 } })
  h.decoded["quota-stream"] = { activeRequests = {}, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  sendStreamFrame(h.streamCalls[1], "quota-stream")
  respondStatsCycle(h, usagePayload(3))
  local usageBefore = h.data:snapshot()
  assertEqual(usageBefore.usage_freshness, "fresh", "usage starts fresh")
  assertEqual(usageBefore.quotas_freshness, "unavailable", "quota stays unavailable before its fetch")

  h.setNow(3001)
  local providers = providerRequests(h)[1].call
  providers.done = true
  providers.callback({ ok = true, status = 200, body = providersBody })
  local c1 = pendingQuota(h, "c1")
  assertTrue(c1 ~= nil, "first active account quota requested")
  c1.done = true
  c1.callback({ ok = true, status = 200, body = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  } })
  local c2 = pendingQuota(h, "c2")
  assertTrue(c2 ~= nil, "second active account quota requested")
  c2.done = true
  c2.callback({ ok = true, status = 200, body = {
    plan = "Free",
    quotas = { gemini_session = { displayName = "Gemini", used = 5, total = 100 } },
  } })
  local fresh = h.data:snapshot()
  assertEqual(fresh.quotas_freshness, "fresh", "complete quota snapshot is fresh")
  assertEqual(fresh.quotas_available, true, "quota data available")
  assertEqual(fresh.quota_fetched_at, 3001, "quota fetch time recorded")
  assertEqual(fresh.quotas_updated_at, 3001, "quota last-success time exposed independently")
  assertEqual(#fresh.quotas, 2, "both accounts kept")
  assertEqual(fresh.quotas[1].freshness, "fresh", "account quota freshness recorded")
  assertEqual(fresh.usage_updated_at, 3000, "quota success does not alter usage freshness time")
  assertEqual(fresh.usage_freshness, "fresh", "quota success does not alter usage freshness")

  -- A stalled quota refresh is abandoned by the watchdog and retried with backoff.
  assertTrue(h.data:refreshQuotas(), "quota refresh accepted")
  assertEqual(#providerRequests(h), 2, "quota refresh starts provider request")
  local stalledProviders = providerRequests(h)[2].call
  h.setNow(3036)
  h.data:update()
  assertEqual(h.data:snapshot().quotas_freshness, "fresh", "request at quota watchdog deadline still in flight")
  h.setNow(3037)
  h.data:update()
  local stale = h.data:snapshot()
  assertEqual(stale.quotas_freshness, "stale", "stalled quota refresh becomes stale")
  assertEqual(#stale.quotas, 2, "last-known quota accounts retained while stale")
  assertEqual(stale.quotas[1].quotas[1].used, 10, "last-known quota values retained")
  assertEqual(stale.quota_fetched_at, 3001, "stale quota keeps last successful fetch time")
  assertEqual(stale.usage_freshness, "fresh", "quota failure does not mark usage stale")
  assertTrue(stale.quotas_reason ~= nil and stale.quotas_reason ~= "", "quota stale reason recorded")
  assertEqual(stale.reconnecting, true, "stalled quota reports reconnecting")
  assertEqual(#providerRequests(h), 2, "quota expiry waits for paced retry")

  h.setNow(3039)
  h.data:update()
  local thirdProviders = providerRequests(h)[3].call
  assertTrue(thirdProviders ~= nil, "quota retry starts after initial backoff")
  stalledProviders.done = true
  stalledProviders.callback({ ok = true, status = 200, body = { connections = {} } })
  assertEqual(#h.data:snapshot().quotas, 2, "late stalled provider response ignored")

  thirdProviders.done = true
  thirdProviders.callback({ ok = true, status = 200, body = providersBody })
  local c1Retry = pendingQuota(h, "c1")
  assertTrue(c1Retry ~= nil, "retry requests first account")
  c1Retry.done = true
  c1Retry.callback({ ok = true, status = 200, body = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 20, total = 100 } },
  } })
  local c2Retry = pendingQuota(h, "c2")
  assertTrue(c2Retry ~= nil, "retry requests second account")
  c2Retry.done = true
  c2Retry.callback({ ok = false, status = 0, body = "" })

  local partial = h.data:snapshot()
  assertEqual(partial.quotas_freshness, "stale", "partial quota failure marks snapshot stale")
  assertEqual(partial.quotas_available, true, "partial quota failure keeps snapshot available")
  assertEqual(partial.quotas[1].quotas[1].used, 20, "successful account updated")
  assertEqual(partial.quotas[2].available, true, "previously fetched failed account remains available as last-known")
  assertEqual(partial.quotas[2].freshness, "stale", "previously fetched failed account marked stale")
  assertEqual(partial.quotas[2].stale, true, "failed account stale flag set")
  assertEqual(partial.quotas[2].quotas[1].used, 5, "failed account retains last-known quota value")
  assertTrue(partial.quotas_reason ~= nil and partial.quotas_reason ~= "", "partial failure reason recorded")
  assertEqual(partial.usage_freshness, "fresh", "partial quota failure does not affect usage")

  -- Never-fetched quota failure stays unavailable and retries after initial backoff.
  local never = newHarness({ now = 4000, config = { refresh_seconds = 120 } })
  never.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local firstProviders = providerRequests(never)[1].call
  firstProviders.done = true
  firstProviders.callback({ ok = false, status = 0, body = "" })
  local unavailable = never.data:snapshot()
  assertEqual(unavailable.quotas_freshness, "unavailable", "never-fetched quota failure stays unavailable")
  assertEqual(unavailable.quotas_available, false, "never-fetched quota stays unavailable flag")
  assertEqual(#unavailable.quotas, 0, "failed first quota fetch fabricates no accounts")
  assertEqual(unavailable.usage_freshness, "unavailable", "quota failure does not synthesize usage")
  assertTrue(unavailable.quotas_reason ~= nil and unavailable.quotas_reason ~= "", "quota failure reason recorded")
  assertEqual(unavailable.reconnecting, true, "failed first quota reports reconnecting")
  never.setNow(4001)
  never.data:update()
  assertEqual(#providerRequests(never), 1, "quota retry waits initial backoff")
  never.setNow(4002)
  never.data:update()
  assertEqual(#providerRequests(never), 2, "quota retry starts after initial backoff")
end

-- 4. Supported 0.6.5 stream frames reconcile only live fields, heartbeats
-- remain idle liveness, and partial usage failures preserve stale periods
-- without disturbing quotas or a healthy stream.
do
  local h = newHarness({ now = 5000, config = { refresh_seconds = 2 } })
  h.decoded["full-snapshot"] = {
    totalRequests = 999,
    totalCost = 99,
    totalPromptTokens = 9999,
    totalCompletionTokens = 9999,
    totalCachedTokens = 0,
    byModel = { ["bogus|provider"] = { rawModel = "bogus", provider = "provider", requests = 999, cost = 1 } },
    activeRequests = { { model = "live-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "live-model", provider = "openai", timestamp = "2026-12-28T12:00:00Z" },
    },
  }
  h.decoded["pending-frame"] = {
    activeRequests = {},
    recentRequests = {
      { model = "live-model", provider = "openai", timestamp = "2026-12-28T12:00:00Z" },
    },
    pending = { staleCachedField = true },
  }
  h.decoded["update-frame"] = {
    activeRequests = {},
    recentRequests = {
      { model = "next-model", provider = "antigravity", timestamp = "2026-12-28T12:01:00Z" },
    },
  }
  h.decoded["activity-frame"] = { "openai", "antigravity" }

  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, usagePayload(5))
  respondEmptyQuotas(h)
  local usageBefore = h.data:snapshot()
  local stream = h.streamCalls[1]

  -- The initial all-period stream snapshot overlays live fields only.
  sendStreamFrame(stream, "full-snapshot")
  local afterSnapshot = h.data:snapshot()
  assertEqual(afterSnapshot.period_totals.today.requests, 5, "stream all-period totals do not overwrite period usage")
  assertEqual(#afterSnapshot.models_usage.today, 0, "stream all-period models do not overwrite period models")
  assertEqual(afterSnapshot.active_requests[1].model, "live-model", "stream snapshot supplies live active request")
  assertEqual(afterSnapshot.activity_freshness, "fresh", "stream snapshot is fresh")
  assertEqual(afterSnapshot.usage_updated_at, usageBefore.usage_updated_at, "stream snapshot does not change usage success time")

  -- Later pending/update overlays and named activity frames are handled separately.
  sendStreamFrame(stream, "pending-frame")
  local afterPending = h.data:snapshot()
  assertEqual(#afterPending.active_requests, 0, "pending frame clears active requests")
  assertEqual(afterPending.period_totals.today.requests, 5, "pending frame leaves usage totals intact")
  assertEqual(afterPending.display_model, "live-model", "pending frame preserves last model")

  sendStreamFrame(stream, "update-frame")
  local afterUpdate = h.data:snapshot()
  assertEqual(afterUpdate.last_model, "next-model", "update frame advances last model")
  assertEqual(afterUpdate.period_totals.today.requests, 5, "update frame leaves usage totals intact")

  sendStreamFrame(stream, "activity-frame", "activity")
  local afterActivityFrame = h.data:snapshot()
  assertEqual(#afterActivityFrame.active_providers, 2, "named activity frame sets active providers")
  assertEqual(afterActivityFrame.activity_freshness, "fresh", "activity frame keeps available activity fresh")
  assertEqual(afterActivityFrame.period_totals.today.requests, 5, "activity frame leaves usage intact")

  -- Heartbeats keep the idle stream healthy without creating activity.
  h.setNow(5024)
  stream.onLine(": ping")
  stream.onLine("")
  h.data:update()
  respondEmptyQuotas(h)
  respondStatsCycle(h, usagePayload(5))
  assertEqual(#h.streamCalls, 1, "heartbeat keeps stream through idle period")
  assertEqual(h.data:snapshot().activity_freshness, "fresh", "idle heartbeat keeps activity fresh")
  assertEqual(h.data:snapshot().period_totals.today.requests, 5, "heartbeat leaves data intact")

  -- Periodic refresh starts usage and quotas independently; a partial usage
  -- failure keeps last-known period values stale without affecting quotas.
  h.setNow(5036)
  h.data:update()
  respondEmptyQuotas(h)
  local today = pendingStats(h, "today")
  assertTrue(today ~= nil, "periodic usage poll starts")
  today.done = true
  today.callback({ ok = true, status = 200, body = usagePayload(6) })
  local day24 = pendingStats(h, "24h")
  assertTrue(day24 ~= nil, "partial cycle requests next period")
  day24.done = true
  day24.callback({ ok = true, status = 200, body = {} })
  respondRemainingStats(h, usagePayload(8))

  local partial = h.data:snapshot()
  assertEqual(partial.period_totals.today.requests, 6, "successful periods update")
  assertEqual(partial.period_totals["24h"].requests, 5, "failed period retains last-known value")
  assertEqual(partial.period_freshness["24h"], "stale", "failed period marked stale")
  assertEqual(partial.period_freshness.today, "fresh", "successful period marked fresh")
  assertEqual(partial.usage_freshness, "stale", "partial usage cycle is stale overall")
  assertEqual(partial.usage_updated_at, 5024, "partial usage failure does not advance aggregate success time")
  assertTrue(partial.usage_reason ~= nil and partial.usage_reason ~= "", "partial usage reason recorded")
  assertEqual(partial.quotas_freshness, "fresh", "partial usage failure does not affect quotas")
  assertEqual(partial.activity_freshness, "fresh", "partial usage failure does not affect stream activity")
  assertEqual(#h.streamCalls, 1, "usage failure does not reconnect healthy stream")

  -- Next paced retry repairs the failed period and clears stale state.
  h.setNow(5038)
  h.data:update()
  respondStatsCycle(h, usagePayload(9))
  local recovered = h.data:snapshot()
  assertEqual(recovered.usage_freshness, "fresh", "usage retry recovers freshness")
  assertEqual(recovered.usage_updated_at, 5038, "fully successful retry advances aggregate success time")
  assertEqual(recovered.period_freshness["24h"], "fresh", "retried period becomes fresh")
  assertEqual(recovered.period_totals["24h"].requests, 9, "retried period updates")
  assertNil(recovered.usage_reason, "recovered usage clears reason")
end

-- 5. Repeated refreshes are bounded in concurrency, invalidate superseded work,
-- and only the newest generation can update state.
do
  local h = newHarness({ now = 7000, config = { refresh_seconds = 120 } })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  assertEqual(#h.streamCalls, 1, "initial stream starts")
  assertEqual(#h.httpCalls, 2, "initial usage and quota requests start")
  for _ = 1, 6 do
    assertTrue(h.data:refresh(), "refresh accepted")
  end
  assertEqual(#h.streamCalls, 7, "each refresh restarts the single stream")
  for index = 1, 6 do
    assertEqual(h.streamCalls[index].stopped, true, "superseded stream " .. index .. " stopped")
  end
  assertEqual(h.streamCalls[7].stopped, false, "latest stream remains active")
  assertTrue(#h.httpCalls <= 6, "rapid repeated refreshes keep data HTTP bounded")
  local boundedCalls = #h.httpCalls
  assertEqual(h.getActiveHttp(), boundedCalls, "bounded data requests are physically live")
  assertEqual(h.getMaxActiveHttp(), boundedCalls, "physical concurrency reaches but does not exceed cap")

  -- Before the queued-work deadline, the watchdog must not release slots while
  -- host requests are physically live; the host callback frees a request.
  h.setNow(7035)
  h.data:update()
  assertEqual(#h.httpCalls, boundedCalls, "watchdog keeps physically live slots occupied")
  assertEqual(h.getActiveHttp(), boundedCalls, "watchdog preserves physical concurrency accounting")
  assertEqual(h.getMaxActiveHttp(), boundedCalls, "watchdog does not overrun physical concurrency")

  -- Completing two superseded physical callbacks releases slots for queued work.
  h.httpCalls[3].respond({ ok = false, status = 0, body = "" })
  h.httpCalls[4].respond({ ok = false, status = 0, body = "" })
  assertEqual(#h.httpCalls, boundedCalls + 2, "physical completions release slots for queued latest work")
  assertTrue(#h.httpCalls <= 8, "queued latest generation remains bounded")
  assertTrue(h.getMaxActiveHttp() <= 6, "physically live requests never exceed concurrency cap")
  local todayRequests = statsRequests(h, "today")
  local latestToday = todayRequests[#todayRequests] and todayRequests[#todayRequests].call
  local latestProviders = providerRequests(h)
  assertTrue(latestToday ~= nil, "latest generation usage request starts")
  local latestProvider = latestProviders[#latestProviders].call
  assertTrue(latestProvider ~= nil, "latest generation quota request starts")

  latestToday.done = true
  latestToday.callback({ ok = true, status = 200, body = usagePayload(77) })
  respondRemainingStats(h, usagePayload(77))
  latestProvider.done = true
  latestProvider.callback({ ok = true, status = 200, body = { connections = {} } })

  -- Late callbacks from superseded generations cannot overwrite latest state.
  local oldStats = statsRequests(h, "today")[1].call
  oldStats.done = true
  oldStats.callback({ ok = true, status = 200, body = usagePayload(1) })
  local oldProviders = providerRequests(h)[1].call
  oldProviders.done = true
  oldProviders.callback({ ok = true, status = 200, body = { connections = {
    { id = "old", provider = "openai", name = "Old", isActive = true },
  } } })
  local final = h.data:snapshot()
  assertEqual(final.period_totals.today.requests, 77, "latest refresh result retained")
  assertEqual(final.usage_freshness, "fresh", "latest refresh is fresh")
  assertEqual(#final.quotas, 0, "late old provider list ignored")
  assertEqual(final.quotas_freshness, "fresh", "latest quota result retained")
  assertTrue(h.getMaxActiveHttp() <= 6, "physical data HTTP concurrency stayed bounded")
end

-- 6. A stream with no liveness evidence is conservatively replaced within a
-- bounded deadline, and stream reconnect retries are paced and capped.
do
  local h = newHarness({ now = 8000, config = { refresh_seconds = 120 } })
  h.decoded["stream-start-recovered"] = {
    activeRequests = {},
    recentRequests = {},
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  respondStatsCycle(h, {
    totalRequests = 1, totalCost = 0, totalPromptTokens = 0,
    totalCompletionTokens = 0, totalCachedTokens = 0, byModel = {},
  })
  respondEmptyQuotas(h)
  assertEqual(#h.streamCalls, 1, "initial stream active")
  assertEqual(h.streamCalls[1].stopped, false, "initial stream not stopped")

  h.setNow(8035)
  h.data:update()
  assertEqual(#h.streamCalls, 1, "stream start deadline is inclusive")
  assertEqual(h.streamCalls[1].stopped, false, "stream at start deadline still active")
  h.setNow(8036)
  h.data:update()
  assertEqual(h.streamCalls[1].stopped, true, "silent stream stopped within one-minute target")
  local silent = h.data:snapshot()
  assertEqual(silent.activity_freshness, "unavailable", "never-fetched activity stays unavailable")
  assertTrue(silent.activity_reason ~= nil and silent.activity_reason ~= "", "stream fallback reason recorded")
  assertEqual(silent.reconnecting, true, "silent stream reports reconnecting")

  h.setNow(8038)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "silent stream replaced after initial backoff")
  sendStreamFrame(h.streamCalls[2], "stream-start-recovered")
  local recoveredStart = h.data:snapshot()
  assertEqual(recoveredStart.activity_freshness, "fresh", "replacement stream restores fresh activity")
  local recoveredAt = recoveredStart.activity_updated_at
  assertTrue(recoveredAt ~= nil and recoveredAt - 8000 <= 60,
    "initial silent stream recovers fresh within one minute, got " .. tostring(recoveredAt))
  h.streamCalls[2].onClose({ ok = true, status = 200 })
  h.setNow(8039)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "second consecutive failure waits backoff")
  h.setNow(8040)
  h.data:update()
  assertEqual(#h.streamCalls, 3, "second consecutive failure backs off to 4s")
  h.streamCalls[3].onClose({ ok = true, status = 200 })
  h.setNow(8043)
  h.data:update()
  assertEqual(#h.streamCalls, 3, "third consecutive failure waits backoff")
  h.setNow(8044)
  h.data:update()
  assertEqual(#h.streamCalls, 4, "third consecutive failure backs off to 8s")

  -- A received line proves liveness and resets the retry delay.
  h.streamCalls[4].onLine(": ping")
  h.streamCalls[4].onLine("")
  h.streamCalls[4].onClose({ ok = true, status = 200 })
  h.setNow(8045)
  h.data:update()
  assertEqual(#h.streamCalls, 4, "post-heartbeat failure waits initial backoff")
  h.setNow(8046)
  h.data:update()
  assertEqual(#h.streamCalls, 5, "post-heartbeat failure resets backoff to 2s")

  -- Repeated failures double up to the 20s cap.
  local expectedNext = { 8050, 8058, 8074, 8094, 8114 }
  local expectedStreams = { 6, 7, 8, 9, 10 }
  for index, nextAt in ipairs(expectedNext) do
    h.streamCalls[#h.streamCalls].onClose({ ok = true, status = 200 })
    h.setNow(nextAt - 1)
    h.data:update()
    assertEqual(#h.streamCalls, expectedStreams[index] - 1, "reconnect capped wait before " .. nextAt)
    h.setNow(nextAt)
    h.data:update()
    assertEqual(#h.streamCalls, expectedStreams[index], "reconnect starts at " .. nextAt)
  end
end

-- 7. Request retry backoff grows to a cap and resets after a successful cycle.
do
  local h = newHarness({ now = 6000, config = { refresh_seconds = 120 } })
  h.decoded["backoff-stream"] = { activeRequests = {}, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  sendStreamFrame(h.streamCalls[1], "backoff-stream")
  respondEmptyQuotas(h)
  local function pingStream()
    local stream = h.streamCalls[#h.streamCalls]
    stream.onLine(": ping")
    stream.onLine("")
  end
  pingStream()
  local function failToday()
    local calls = statsRequests(h, "today")
    local call = calls[#calls].call
    assertTrue(call ~= nil and not call.done, "pending today request to fail")
    call.done = true
    call.callback({ ok = false, status = 0, body = "" })
  end
  failToday()
  local waits = { 6002, 6006, 6014, 6030, 6050, 6070, 6090 }
  for index, retryAt in ipairs(waits) do
    local before = #statsRequests(h, "today")
    h.setNow(retryAt - 1)
    pingStream()
    h.data:update()
    if index > 1 then
      assertEqual(#statsRequests(h, "today"), before, "usage retry waits until " .. retryAt)
    end
    h.setNow(retryAt)
    pingStream()
    h.data:update()
    assertEqual(#statsRequests(h, "today"), before + 1, "usage retry starts at " .. retryAt)
    if index < #waits then failToday() end
  end
  -- Final retry succeeds and resets the backoff.
  respondStatsCycle(h, usagePayload(11))
  local fresh = h.data:snapshot()
  assertEqual(fresh.usage_freshness, "fresh", "successful usage cycle fresh")
  assertEqual(fresh.usage_updated_at, 6090, "successful usage time recorded")
  assertEqual(fresh.reconnecting, false, "successful retry clears reconnecting")

  -- Next ordinary poll failure starts again at the initial delay.
  h.setNow(6840)
  pingStream()
  h.data:update()
  respondEmptyQuotas(h)
  local pollCalls = statsRequests(h, "today")
  assertEqual(#pollCalls, 9, "periodic poll starts after success interval")
  failToday()
  local countAfterFailure = #statsRequests(h, "today")
  h.setNow(6841)
  pingStream()
  h.data:update()
  assertEqual(#statsRequests(h, "today"), countAfterFailure, "reset backoff waits initial delay")
  h.setNow(6842)
  pingStream()
  h.data:update()
  assertEqual(#statsRequests(h, "today"), countAfterFailure + 1, "reset backoff retries at 2s")
end

-- 8. Missing stream support falls back to a bounded, visibly reconnecting state.
do
  local h = newHarness({ now = 9000, config = { refresh_seconds = 120 }, noStream = true })
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local state = h.data:snapshot()
  assertEqual(state.reconnecting, true, "missing stream support reports reconnecting fallback")
  assertEqual(state.activity_freshness, "unavailable", "missing stream leaves activity unavailable")
  assertTrue(state.activity_reason ~= nil and state.activity_reason ~= "", "missing stream reason recorded")
  assertEqual(#h.streamCalls, 0, "no stream handle is fabricated")
  h.setNow(9002)
  h.data:update()
  assertEqual(h.data:snapshot().reconnecting, true, "fallback retry remains bounded and reported")
end

-- 9. A detected stream outage forces usage and quota refreshes despite a long
-- polling interval; all three kinds recover with nonzero latency and real
-- provider quota fixtures inside the one-minute target.
do
  local providersBody = {
    connections = {
      { id = "c1", provider = "openai", name = "OpenAI", isActive = true },
      { id = "c2", provider = "antigravity", name = "Antigravity", isActive = true },
    },
  }
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.decoded["stats-a"] = usagePayload(5)
  h.decoded["stats-b"] = usagePayload(8)
  h.decoded["providers"] = providersBody
  h.decoded["quota-c1-a"] = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  }
  h.decoded["quota-c1-b"] = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 25, total = 100 } },
  }
  h.decoded["quota-c2-a"] = {
    plan = "Free",
    quotas = { gemini_session = { displayName = "Gemini", used = 5, total = 100 } },
  }
  h.decoded["quota-c2-b"] = {
    plan = "Free",
    quotas = { gemini_session = { displayName = "Gemini", used = 15, total = 100 } },
  }
  h.decoded["stream-a"] = {
    activeRequests = { { model = "model-a", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "model-a", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.decoded["stream-b"] = {
    activeRequests = { { model = "model-b", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "model-b", provider = "openai", timestamp = "2026-12-28T10:01:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local initialStream = h.streamCalls[1]
  sendStreamFrame(initialStream, "stream-a")
  for index, period in ipairs(ObserverData.PERIODS) do
    h.setNow(1000 + index)
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "initial stats request for " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = "stats-a" })
  end
  h.setNow(1006)
  local providers = providerRequests(h)[1].call
  providers.done = true
  providers.callback({ ok = true, status = 200, body = "providers" })
  h.setNow(1007)
  local c1 = pendingQuota(h, "c1")
  c1.done = true
  c1.callback({ ok = true, status = 200, body = "quota-c1-a" })
  h.setNow(1008)
  local c2 = pendingQuota(h, "c2")
  c2.done = true
  c2.callback({ ok = true, status = 200, body = "quota-c2-a" })
  local baseline = h.data:snapshot()
  assertEqual(baseline.activity_freshness, "fresh", "baseline activity fresh")
  assertEqual(baseline.usage_freshness, "fresh", "baseline usage fresh")
  assertEqual(baseline.quotas_freshness, "fresh", "baseline quotas fresh")
  assertEqual(baseline.usage_updated_at, 1005, "baseline usage success time")
  assertEqual(baseline.quota_fetched_at, 1008, "baseline quota success time")

  h.setNow(1010)
  initialStream.onClose({ ok = true, status = 200 })
  local stale = h.data:snapshot()
  assertEqual(stale.activity_freshness, "stale", "outage marks activity stale")
  assertEqual(stale.reconnecting, true, "outage reports reconnecting")

  -- The scheduled poll interval is 720 s at refresh_seconds=120, yet the next
  -- update tick must force fresh usage and quota work.
  h.setNow(1011)
  h.data:update()
  local forcedToday = pendingStats(h, "today")
  assertTrue(forcedToday ~= nil, "stream outage forces usage refresh despite long poll interval")
  local forcedProviders = providerRequests(h)[2] and providerRequests(h)[2].call
  assertTrue(forcedProviders ~= nil and not forcedProviders.done,
    "stream outage forces quota refresh despite long poll interval")

  h.setNow(1012)
  h.data:update()
  assertEqual(#h.streamCalls, 2, "replacement stream starts after outage backoff")
  local replacement = h.streamCalls[2]
  h.setNow(1013)
  sendStreamFrame(replacement, "stream-b")
  assertEqual(h.data:snapshot().activity_freshness, "fresh", "replacement activity fresh at t=1013")

  h.setNow(1014)
  forcedProviders.done = true
  forcedProviders.callback({ ok = true, status = 200, body = "providers" })
  h.setNow(1015)
  local retryC1 = pendingQuota(h, "c1")
  assertTrue(retryC1 ~= nil, "forced quota refresh requests first account")
  retryC1.done = true
  retryC1.callback({ ok = true, status = 200, body = "quota-c1-b" })
  h.setNow(1016)
  local retryC2 = pendingQuota(h, "c2")
  assertTrue(retryC2 ~= nil, "forced quota refresh requests second account")
  retryC2.done = true
  retryC2.callback({ ok = true, status = 200, body = "quota-c2-b" })

  for index, period in ipairs(ObserverData.PERIODS) do
    h.setNow(1016 + index)
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "forced stats request for " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = "stats-b" })
  end

  local recovered = h.data:snapshot()
  assertEqual(recovered.activity_freshness, "fresh", "activity fresh after outage recovery")
  assertEqual(recovered.usage_freshness, "fresh", "usage fresh after outage recovery")
  assertEqual(recovered.quotas_freshness, "fresh", "quotas fresh after outage recovery")
  assertEqual(recovered.reconnecting, false, "outage recovery clears reconnecting")
  assertTrue(recovered.activity_updated_at >= 1013 and recovered.activity_updated_at <= 1021,
    "activity success time records nonzero-latency recovery")
  assertEqual(recovered.usage_updated_at, 1021, "usage success time records nonzero-latency refresh")
  assertEqual(recovered.quota_fetched_at, 1016, "quota success time records nonzero-latency refresh")
  assertEqual(recovered.period_totals.today.requests, 8, "forced usage refresh updates totals")
  assertEqual(recovered.quotas[1].quotas[1].used, 25, "forced quota refresh updates first quota account")
  assertEqual(recovered.quotas[2].quotas[1].used, 15, "forced quota refresh updates second quota account")
  for _, label in ipairs({ "activity", "usage", "quotas" }) do
    local at = label == "activity" and recovered.activity_updated_at
      or (label == "usage" and recovered.usage_updated_at or recovered.quota_fetched_at)
    assertTrue(at - 1010 <= 60, label .. " fresh within one minute of outage, got " .. tostring(at))
  end
end

-- 10. A scheduled poll due while a usage or quota cycle is still in flight does
-- not supersede the active cycle.
do
  local h = newHarness({ now = 2000, config = { refresh_seconds = 2 } })
  h.decoded["stream-active"] = {
    activeRequests = { { model = "cycle-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "cycle-model", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  assertEqual(#statsRequests(h, "today"), 1, "initial usage cycle is active")
  assertEqual(#providerRequests(h), 1, "initial quota cycle is active")
  local initialToday = statsRequests(h, "today")[1].call
  local initialProviders = providerRequests(h)[1].call

  h.streamCalls[1].onClose({ ok = true, status = 200 })
  h.setNow(2012)
  h.data:update()
  assertEqual(#statsRequests(h, "today"), 1, "scheduled usage poll does not supersede active cycle")
  assertEqual(#providerRequests(h), 1, "scheduled quota poll does not supersede active cycle")
  assertEqual(initialToday.done, false, "active usage request remains current")
  assertEqual(initialProviders.done, false, "active provider request remains current")
  assertEqual(#h.streamCalls, 2, "replacement stream still opens")

  for index, period in ipairs(ObserverData.PERIODS) do
    h.setNow(2012 + index)
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "active cycle continues with " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = {
      totalRequests = 4, totalCost = 0.4, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  h.setNow(2018)
  initialProviders.done = true
  initialProviders.callback({ ok = true, status = 200, body = { connections = {} } })
  h.setNow(2019)
  sendStreamFrame(h.streamCalls[2], "stream-active")
  local completed = h.data:snapshot()
  assertEqual(completed.usage_freshness, "fresh", "non-superseded usage cycle completes fresh")
  assertEqual(completed.quotas_freshness, "fresh", "non-superseded quota cycle completes fresh")
  assertEqual(completed.activity_freshness, "fresh", "replacement activity completes fresh")
  assertEqual(completed.period_totals.today.requests, 4, "active cycle response applies")
  assertEqual(#statsRequests(h, "today"), 1, "only one usage cycle ran")
  assertEqual(#providerRequests(h), 1, "only one quota cycle ran")
end

-- 10b. A stream outage during active usage/quota cycles queues one follow-up
-- per kind and does not lose the due refresh when the active cycle completes.
do
  local h = newHarness({ now = 1000, config = { refresh_seconds = 120 } })
  h.decoded["stream-recovered"] = { activeRequests = {}, recentRequests = {} }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  assertEqual(#statsRequests(h, "today"), 1, "initial usage cycle active before outage")
  assertEqual(#providerRequests(h), 1, "initial quota cycle active before outage")
  local initialStream = h.streamCalls[1]
  h.setNow(1001)
  initialStream.onClose({ ok = true, status = 200 })
  assertEqual(#statsRequests(h, "today"), 1, "outage during active usage does not supersede it")
  assertEqual(#providerRequests(h), 1, "outage during active quotas does not supersede them")

  for index, period in ipairs(ObserverData.PERIODS) do
    h.setNow(1001 + index)
    local call = pendingStats(h, period)
    assertTrue(call ~= nil, "active usage cycle completes period " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = {
      totalRequests = 2, totalCost = 0.2, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0,
      activeRequests = {}, recentRequests = {}, byModel = {},
    } })
  end
  h.setNow(1007)
  local initialProviders = providerRequests(h)[1].call
  initialProviders.done = true
  initialProviders.callback({ ok = true, status = 200, body = { connections = {} } })
  assertEqual(#statsRequests(h, "today"), 1, "usage follow-up waits for next update")
  assertEqual(#providerRequests(h), 1, "quota follow-up waits for next update")

  h.data:update()
  assertEqual(#statsRequests(h, "today"), 2, "active usage completion keeps queued outage follow-up")
  assertEqual(#providerRequests(h), 2, "active quota completion keeps queued outage follow-up")
  h.data:update()
  assertEqual(#statsRequests(h, "today"), 2, "only one follow-up per kind is queued")
  assertEqual(#providerRequests(h), 2, "quota follow-up is not duplicated")
end

-- 11. Failed quota refreshes preserve the displayed last successful update time.
do
  local providersBody = {
    connections = {
      { id = "c1", provider = "openai", name = "OpenAI", isActive = true },
    },
  }
  local h = newHarness({ now = 3000, config = { refresh_seconds = 120 } })
  h.decoded["providers"] = providersBody
  h.decoded["quota-ok"] = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local providers = providerRequests(h)[1].call
  providers.done = true
  providers.callback({ ok = true, status = 200, body = "providers" })
  local quota = pendingQuota(h, "c1")
  quota.done = true
  quota.callback({ ok = true, status = 200, body = "quota-ok" })
  assertEqual(h.data:snapshot().quota_fetched_at, 3000, "baseline quota success time recorded")

  h.setNow(3100)
  assertTrue(h.data:refreshQuotas(), "quota refresh accepted")
  local providersAgain = providerRequests(h)[2].call
  h.setNow(3101)
  providersAgain.done = true
  providersAgain.callback({ ok = true, status = 200, body = "providers" })
  local failingQuota = pendingQuota(h, "c1")
  assertTrue(failingQuota ~= nil, "quota refresh requests account")
  h.setNow(3102)
  failingQuota.done = true
  failingQuota.callback({ ok = false, status = 500, body = "" })
  local failed = h.data:snapshot()
  assertEqual(failed.quotas_freshness, "stale", "failed account refresh marks quotas stale")
  assertEqual(failed.quota_fetched_at, 3000, "failed quota refresh keeps prior successful time")
  assertEqual(failed.quotas_updated_at, 3000, "displayed quota success time does not advance on failure")
  assertEqual(failed.quotas[1].quotas[1].used, 10, "failed refresh keeps last-known quota value")

  local never = newHarness({ now = 4000, config = { refresh_seconds = 120 } })
  never.decoded["providers"] = providersBody
  never.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local firstProviders = providerRequests(never)[1].call
  firstProviders.done = true
  firstProviders.callback({ ok = true, status = 200, body = "providers" })
  local firstQuota = pendingQuota(never, "c1")
  firstQuota.done = true
  firstQuota.callback({ ok = false, status = 500, body = "" })
  local unavailable = never.data:snapshot()
  assertEqual(unavailable.quota_fetched_at, nil, "never-successful quota refresh keeps no success time")
  assertEqual(unavailable.quotas_updated_at, nil, "never-successful displayed quota time stays nil")
  assertEqual(unavailable.quotas_freshness, "unavailable", "never-successful quota refresh stays unavailable")
end

-- 12. A silent stalled stream with healthy nonzero-latency sequential REST and
-- real quota fixtures recovers activity, usage and quotas within one minute.
do
  local connections = {}
  for index = 1, 12 do
    connections[index] = {
      id = "c" .. tostring(index),
      provider = index % 2 == 1 and "openai" or "antigravity",
      name = "Account " .. tostring(index),
      isActive = true,
    }
  end
  local providersBody = { connections = connections }
  local h = newHarness({ now = 2000, config = { refresh_seconds = 120 } })
  h.decoded["silent-stream"] = {
    activeRequests = { { model = "silent-model", provider = "openai", count = 1 } },
    recentRequests = {
      { model = "silent-model", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
    },
  }
  h.decoded["silent-stats"] = usagePayload(4)
  h.decoded["silent-providers"] = providersBody
  h.decoded["silent-quota"] = {
    plan = "Pro",
    quotas = { codex = { displayName = "Codex", used = 10, total = 100 } },
  }
  h.data:setSession("http://localhost:20128", function(accept) return { "Accept: " .. accept } end)
  local initialStream = h.streamCalls[1]
  sendStreamFrame(initialStream, "silent-stream")
  initialStream.snapshotSent = true
  respondStatsCycle(h, "silent-stats")
  local initialProviders = providerRequests(h)[1].call
  initialProviders.done = true
  initialProviders.callback({ ok = true, status = 200, body = "silent-providers" })
  local initialQuotaCount = 0
  local initialGuard = 0
  while initialQuotaCount < 12 do
    initialGuard = initialGuard + 1
    assertTrue(initialGuard < 20, "initial quota responses converge")
    local progressed = false
    for index = 1, 12 do
      local initialQuota = pendingQuota(h, "c" .. tostring(index))
      if initialQuota ~= nil then
        initialQuota.done = true
        initialQuota.callback({ ok = true, status = 200, body = "silent-quota" })
        initialQuotaCount = initialQuotaCount + 1
        progressed = true
      end
    end
    assertTrue(progressed, "initial quota request available for remaining accounts")
  end
  local baseline = h.data:snapshot()
  assertEqual(baseline.activity_freshness, "fresh", "baseline activity fresh")
  assertEqual(baseline.usage_freshness, "fresh", "baseline usage fresh")
  assertEqual(baseline.quotas_freshness, "fresh", "baseline quotas fresh")

  local latencySeconds = 2
  local httpDue = {}
  local streamDue = {}
  local function schedulePending(at)
    for _, call in ipairs(h.httpCalls) do
      if not call.done and httpDue[call] == nil then httpDue[call] = at + latencySeconds end
    end
    local stream = h.streamCalls[#h.streamCalls]
    if stream ~= nil and not stream.stopped and stream.snapshotSent ~= true
      and streamDue[stream] == nil then
      streamDue[stream] = at + latencySeconds
    end
  end
  local function responseBodyFor(request)
    local url = request.url
    if url:find("/api/usage/stats?period=", 1, true) ~= nil then return "silent-stats" end
    if url:find("/api/providers", 1, true) ~= nil then return "silent-providers" end
    if url:find("/api/usage/c", 1, true) ~= nil then return "silent-quota" end
    return nil
  end
  local function respondDue(at)
    local progressed = true
    while progressed do
      progressed = false
      for _, call in ipairs(h.httpCalls) do
        if not call.done and httpDue[call] ~= nil and httpDue[call] <= at then
          local bodyKey = responseBodyFor(call.request)
          assertTrue(bodyKey ~= nil, "test knows response for " .. call.request.url)
          call.done = true
          call.callback({ ok = true, status = 200, body = bodyKey })
          progressed = true
        end
      end
      for stream, due in pairs(streamDue) do
        if due <= at and not stream.stopped and stream.snapshotSent ~= true then
          stream.snapshotSent = true
          sendStreamFrame(stream, "silent-stream")
          progressed = true
        end
      end
      for _, call in ipairs(h.httpCalls) do
        if not call.done and httpDue[call] == nil then httpDue[call] = at + latencySeconds end
      end
      local stream = h.streamCalls[#h.streamCalls]
      if stream ~= nil and not stream.stopped and stream.snapshotSent ~= true
        and streamDue[stream] == nil then
        streamDue[stream] = at + latencySeconds
      end
    end
  end

  local freshAt = nil
  local maxOutstandingHttp = 0
  for at = 2001, 2061 do
    h.setNow(at)
    h.data:update()
    schedulePending(at)
    local outstanding = 0
    for _, call in ipairs(h.httpCalls) do
      if not call.done then outstanding = outstanding + 1 end
    end
    if outstanding > maxOutstandingHttp then maxOutstandingHttp = outstanding end
    respondDue(at)
    outstanding = 0
    for _, call in ipairs(h.httpCalls) do
      if not call.done then outstanding = outstanding + 1 end
    end
    if outstanding > maxOutstandingHttp then maxOutstandingHttp = outstanding end
    local state = h.data:snapshot()
    if state.activity_freshness == "fresh"
      and state.usage_freshness == "fresh"
      and state.quotas_freshness == "fresh"
      and state.reconnecting == false
      and (state.activity_updated_at or 0) > 2000
      and (state.usage_updated_at or 0) > 2000
      and (state.quota_fetched_at or 0) > 2000 then
      freshAt = at
      break
    end
  end
  assertTrue(freshAt ~= nil, "silent stream and healthy REST recover all three fresh")
  assertTrue(freshAt - 2000 <= 60,
    "silent stream plus 12-account nonzero-latency REST meets one-minute target, got "
      .. tostring(freshAt and freshAt - 2000))
  assertTrue(freshAt >= 2040, "recovery includes nonzero sequential request latency")
  assertTrue(maxOutstandingHttp <= 6,
    "parallel quota work stays within physical HTTP cap, got " .. tostring(maxOutstandingHttp))
  assertTrue(maxOutstandingHttp >= 4,
    "parallel quota work overlaps more than one account request, got " .. tostring(maxOutstandingHttp))
  local recovered = h.data:snapshot()
  assertEqual(#h.streamCalls, 2, "silent stream was replaced once")
  assertEqual(recovered.reconnecting, false, "reconciliation clears reconnecting")
  assertEqual(recovered.usage_freshness, "fresh", "usage fresh after nonzero-latency cycle")
  assertEqual(recovered.quotas_freshness, "fresh", "quotas fresh after nonzero-latency cycle")
  assertEqual(recovered.activity_freshness, "fresh", "activity fresh after replacement snapshot")
  assertEqual(#recovered.quotas, 12, "all 12 quota accounts retained")
  for index, entry in ipairs(recovered.quotas) do
    assertEqual(entry.available, true, "account " .. tostring(index) .. " quota available")
    assertEqual(entry.freshness, "fresh", "account " .. tostring(index) .. " quota fresh")
  end
  assertTrue(recovered.usage_updated_at ~= nil and recovered.usage_updated_at > 2000,
    "usage success time advanced with nonzero latency")
  assertTrue(recovered.quota_fetched_at ~= nil and recovered.quota_fetched_at > 2000,
    "quota success time advanced with nonzero latency")
  assertTrue(recovered.activity_updated_at ~= nil and recovered.activity_updated_at > 2000,
    "activity success time advanced with nonzero latency")
end

print("observer recovery tests passed")
