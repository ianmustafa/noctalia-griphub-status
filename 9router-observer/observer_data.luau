-- Live activity, usage and quota data for 9Router Observer.
-- Keeps REST snapshot fetching, quota polling and SSE stream handling in one
-- service-side controller so the widget and panel only read published state.

local M = {}

local PERIODS = { "today", "24h", "7d", "30d", "60d" }
local DEFAULT_REFRESH_SECONDS = 5
local DEFAULT_BUSY_HOLD_SECONDS = 12
local MIN_POLL_SECONDS = 6
local HEARTBEAT_SECONDS = 25
local STREAM_LINE_TIMEOUT_SECONDS = 35
-- Capped 20 s reconnect wait + the 35 s first-line or first-snapshot deadline
-- + one 1 s tick + initial 2 s retry stays under the one-minute target
-- (20 + 35 + 1 + 2 = 58 s).
local STREAM_START_TIMEOUT_SECONDS = 35
local STREAM_SNAPSHOT_TIMEOUT_SECONDS = 35
local REQUEST_TIMEOUT_SECONDS = 35
local RETRY_INITIAL_SECONDS = 2
local RETRY_MAX_SECONDS = 20
local MAX_CONCURRENT_HTTP_REQUESTS = 6
local MAX_QUOTA_PARALLEL = 4
local STREAM_RECONNECT_SECONDS = RETRY_INITIAL_SECONDS
local WAKE_RECENT_LINE_SECONDS = 5
local MAX_ACTIVE = 10
local MAX_RECENT = 15
-- 9Router 0.6.5 returns at most 20 deduped recent requests. Keep tracking that
-- bounded supported feed separately from the 15 rows displayed in the panel.
local MAX_RECENT_FEED = 20

local function finite(value)
  local n = tonumber(value)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
  return n
end

local function trim(value)
  return tostring(value or ""):match("^%s*(.-)%s*$")
end

local function round1(value)
  return math.floor((finite(value) or 0) * 10 + 0.5) / 10
end

local function round2(value)
  return math.floor((finite(value) or 0) * 100 + 0.5) / 100
end

local function round4(value)
  return math.floor((finite(value) or 0) * 10000 + 0.5) / 10000
end

-- Structured snapshot copies keep every nested table isolated without the
-- per-field recursive Lua calls of a generic deepCopy (each Lua call hits the
-- host CPU-budget interrupt hook).
local function copyActiveRequests(items)
  local out = {}
  if type(items) ~= "table" then return out end
  for index = 1, #items do
    local item = items[index]
    if type(item) == "table" then
      out[index] = {
        id = item.id,
        model = item.model,
        provider = item.provider,
        account = item.account,
        count = item.count,
        duration_ms = item.duration_ms,
        started_at = item.started_at,
      }
    end
  end
  return out
end

local function copyRecentRequests(items)
  local out = {}
  if type(items) ~= "table" then return out end
  for index = 1, #items do
    local item = items[index]
    if type(item) == "table" then
      out[index] = {
        model = item.model,
        provider = item.provider,
        timestamp = item.timestamp,
        status = item.status,
        prompt_tokens = item.prompt_tokens,
        completion_tokens = item.completion_tokens,
        cached_tokens = item.cached_tokens,
        cost = item.cost,
      }
    end
  end
  return out
end

local function copyStringList(items)
  local out = {}
  if type(items) ~= "table" then return out end
  for index = 1, #items do out[index] = items[index] end
  return out
end

local function copyScalarMap(map)
  local out = {}
  if type(map) ~= "table" then return out end
  for key, value in pairs(map) do out[key] = value end
  return out
end

local function copyPeriodTotals(map)
  local out = {}
  if type(map) ~= "table" then return out end
  for period, totals in pairs(map) do
    if type(totals) == "table" then
      out[period] = {
        requests = totals.requests,
        cost = totals.cost,
        prompt_tokens = totals.prompt_tokens,
        completion_tokens = totals.completion_tokens,
        cached_tokens = totals.cached_tokens,
      }
    else
      out[period] = totals
    end
  end
  return out
end

local function copyModelsUsage(map)
  local out = {}
  if type(map) ~= "table" then return out end
  for period, models in pairs(map) do
    local copied = {}
    if type(models) == "table" then
      for index = 1, #models do
        local model = models[index]
        if type(model) == "table" then
          copied[index] = {
            key = model.key,
            model = model.model,
            provider = model.provider,
            requests = model.requests,
            prompt_tokens = model.prompt_tokens,
            completion_tokens = model.completion_tokens,
            cached_tokens = model.cached_tokens,
            cost = model.cost,
            last_used = model.last_used,
          }
        end
      end
    end
    out[period] = copied
  end
  return out
end

local function copyQuotaRows(rows)
  local out = {}
  if type(rows) ~= "table" then return out end
  for index = 1, #rows do
    local quota = rows[index]
    if type(quota) == "table" then
      out[index] = {
        id = quota.id,
        display_name = quota.display_name,
        used = quota.used,
        total = quota.total,
        remaining_percentage = quota.remaining_percentage,
        reset_at = quota.reset_at,
        unlimited = quota.unlimited,
      }
    end
  end
  return out
end

local function copyQuotas(entries)
  local out = {}
  if type(entries) ~= "table" then return out end
  for index = 1, #entries do
    local entry = entries[index]
    if type(entry) == "table" then
      out[index] = {
        id = entry.id,
        provider = entry.provider,
        name = entry.name,
        plan = entry.plan,
        available = entry.available,
        freshness = entry.freshness,
        stale = entry.stale,
        order = entry.order,
        prov_order = entry.prov_order,
        quotas = copyQuotaRows(entry.quotas),
        updated_at = entry.updated_at,
      }
    end
  end
  return out
end

local function freshState()
  return {
    base_url = "",
    last_model = "",
    last_provider = "",
    last_timestamp = "",
    last_fetch_at = nil,
    active_requests = {},
    recent_requests = {},
    active_providers = {},
    activity_available = false,
    activity_freshness = "unavailable",
    activity_updated_at = nil,
    activity_reason = nil,
    activity_reconnecting = false,
    period_totals = {},
    models_usage = {},
    period_freshness = {},
    period_updated_at = {},
    usage_freshness = "unavailable",
    usage_updated_at = nil,
    usage_reason = nil,
    quotas = {},
    quotas_available = false,
    quotas_freshness = "unavailable",
    quota_fetched_at = nil,
    quotas_reason = nil,
    reconnecting = false,
  }
end

local function normActive(items)
  local out = {}
  if type(items) ~= "table" then return out end
  local count = math.min(#items, MAX_ACTIVE)
  for index = 1, count do
    local entry = items[index]
    if type(entry) == "table" and entry.model ~= nil and entry.model ~= "" then
      out[#out + 1] = {
        id = tostring(entry.id or entry.requestId or ""),
        model = tostring(entry.model),
        provider = tostring(entry.provider or ""),
        account = tostring(entry.account or ""),
        count = math.max(1, math.floor(finite(entry.count) or 1)),
        duration_ms = finite(entry.durationMs or entry.duration_ms) or 0,
        started_at = tostring(entry.startedAt or entry.started_at or ""),
      }
    end
  end
  return out
end

local function normRecent(items, limit)
  local out = {}
  if type(items) ~= "table" then return out end
  local count = math.min(#items, limit or MAX_RECENT)
  for index = 1, count do
    local entry = items[index]
    if type(entry) == "table" and entry.model ~= nil and entry.model ~= "" then
      out[#out + 1] = {
        model = tostring(entry.model),
        provider = tostring(entry.provider or ""),
        timestamp = tostring(entry.timestamp or ""),
        status = tostring(entry.status or "ok"),
        prompt_tokens = finite(entry.promptTokens or entry.prompt_tokens) or 0,
        completion_tokens = finite(entry.completionTokens or entry.completion_tokens) or 0,
        cached_tokens = finite(entry.cachedTokens or entry.cached_tokens) or 0,
        cost = finite(entry.cost) or 0,
      }
    end
  end
  return out
end

-- Noctalia's json.decode builds JSON arrays and objects as plain Lua tables.
-- Luau's length operator gives the array size for decoded arrays, while JSON
-- objects with string keys have length 0 and a non-nil next() entry. Empty []
-- and {} both decode to the same empty plain table with no marker, so an empty
-- table is accepted as an empty list. Only the retained prefix up to the UI or
-- feed cap is validated, keeping validation bounded without scanning oversized
-- tails.
local function isSnapshotList(value, limit)
  if type(value) ~= "table" then return false end
  local length = #value
  if length == 0 then
    return next(value) == nil
  end
  local checked = math.min(length, limit)
  for index = 1, checked do
    if type(value[index]) ~= "table" then return false end
  end
  return true
end

local function normModels(byModel)
  local list = {}
  if type(byModel) ~= "table" then return list end
  for key, value in pairs(byModel) do
    if type(value) == "table" then
      list[#list + 1] = {
        key = tostring(key),
        model = tostring(value.rawModel or key),
        provider = tostring(value.provider or ""),
        requests = finite(value.requests) or 0,
        prompt_tokens = finite(value.promptTokens) or 0,
        completion_tokens = finite(value.completionTokens) or 0,
        cached_tokens = finite(value.cachedTokens) or 0,
        cost = round4(finite(value.cost) or 0),
        last_used = tostring(value.lastUsed or ""),
      }
    end
  end
  table.sort(list, function(left, right)
    if left.cost ~= right.cost then return left.cost > right.cost end
    if left.requests ~= right.requests then return left.requests > right.requests end
    if left.prompt_tokens ~= right.prompt_tokens then return left.prompt_tokens > right.prompt_tokens end
    if left.model ~= right.model then return left.model < right.model end
    return left.key < right.key
  end)
  return list
end

local function normTotals(data)
  if type(data) ~= "table" or finite(data.totalRequests) == nil then return nil end
  return {
    requests = finite(data.totalRequests),
    cost = round4(finite(data.totalCost) or 0),
    prompt_tokens = finite(data.totalPromptTokens) or 0,
    completion_tokens = finite(data.totalCompletionTokens) or 0,
    cached_tokens = finite(data.totalCachedTokens) or 0,
  }
end

local function urlEncodePathSegment(value)
  return (tostring(value or ""):gsub("[^%w%-%._~]", function(char)
    return string.format("%%%02X", string.byte(char))
  end))
end

local function calcRemainingPercentage(quota)
  if quota.remainingPercentage ~= nil then
    local value = finite(quota.remainingPercentage)
    if value ~= nil then return value end
  end
  local total = finite(quota.total)
  local used = finite(quota.used)
  if total ~= nil and used ~= nil and total > 0 then
    return math.max(0, 100 - (used / total * 100))
  end
  return nil
end

local function normalizeQuotaEntry(key, quota)
  local used = finite(quota.used)
  local total = finite(quota.total)
  local remaining = calcRemainingPercentage(quota)
  return {
    id = tostring(key),
    display_name = tostring(quota.displayName or key),
    used = used ~= nil and round2(used) or nil,
    total = total ~= nil and round2(total) or nil,
    remaining_percentage = remaining ~= nil and round1(remaining) or nil,
    reset_at = tostring(quota.resetAt or ""),
    unlimited = quota.unlimited == true,
  }
end

local function summarizeAntigravity(quotasDict)
  local result = {}
  local function pushRow(key, quota)
    result[#result + 1] = normalizeQuotaEntry(key, {
      displayName = quota.displayName or key,
      used = quota.used,
      total = quota.total,
      remainingPercentage = quota.remainingPercentage,
      resetAt = quota.resetAt,
      unlimited = quota.unlimited,
    })
  end

  local hasGeminiSession = type(quotasDict.gemini_session) == "table"
  local hasClaudeSession = type(quotasDict.claude_gpt_session) == "table"
  local hasGeminiWeekly = type(quotasDict.gemini_weekly) == "table"
  local hasClaudeWeekly = type(quotasDict.claude_gpt_weekly) == "table"

  local geminiModels, claudeModels, imageModels, otherModels = {}, {}, {}, {}
  local keys = {}
  for key, value in pairs(quotasDict) do
    if type(value) == "table" then keys[#keys + 1] = tostring(key) end
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local value = quotasDict[key]
    if key == "gemini_session" or key == "claude_gpt_session"
      or key == "gemini_weekly" or key == "claude_gpt_weekly" then
      -- Summary rows are emitted in a fixed order below.
    elseif key:find("image", 1, true) ~= nil then
      imageModels[#imageModels + 1] = { k = key, q = value }
    elseif key:find("^gemini%-") ~= nil or key == "gemini-pro-agent" then
      geminiModels[#geminiModels + 1] = { k = key, q = value }
    elseif key:find("^claude%-") ~= nil then
      claudeModels[#claudeModels + 1] = { k = key, q = value }
    else
      otherModels[#otherModels + 1] = { k = key, q = value }
    end
  end

  local function lowest(pool)
    local representative = pool[1]
    local minimum = calcRemainingPercentage(representative.q) or 101
    for index = 2, #pool do
      local pct = calcRemainingPercentage(pool[index].q)
      if pct ~= nil and pct < minimum then
        representative = pool[index]
        minimum = pct
      end
    end
    return representative
  end

  if hasGeminiSession then
    pushRow("gemini_session", quotasDict.gemini_session)
  elseif #geminiModels > 0 then
    local representative = lowest(geminiModels)
    pushRow("gemini_flash_pro", {
      displayName = "Gemini (Flash / Pro)",
      used = representative.q.used,
      total = representative.q.total,
      resetAt = representative.q.resetAt,
      remainingPercentage = representative.q.remainingPercentage,
      unlimited = representative.q.unlimited,
    })
  end

  if hasClaudeSession then
    pushRow("claude_gpt_session", quotasDict.claude_gpt_session)
  elseif #claudeModels > 0 then
    local representative = lowest(claudeModels)
    pushRow("claude_sonnet_opus", {
      displayName = "Claude (Sonnet / Opus)",
      used = representative.q.used,
      total = representative.q.total,
      resetAt = representative.q.resetAt,
      remainingPercentage = representative.q.remainingPercentage,
      unlimited = representative.q.unlimited,
    })
  end

  for _, item in ipairs(imageModels) do pushRow(item.k, item.q) end
  if hasGeminiWeekly then pushRow("gemini_weekly", quotasDict.gemini_weekly) end
  if hasClaudeWeekly then pushRow("claude_gpt_weekly", quotasDict.claude_gpt_weekly) end
  if not hasClaudeSession and not hasClaudeWeekly then
    for _, item in ipairs(otherModels) do pushRow(item.k, item.q) end
  end

  return result
end

local function normalizeProviderQuotas(provider, rawQuotas)
  local list = {}
  if type(rawQuotas) ~= "table" then return list end
  if tostring(provider or ""):lower() == "antigravity" then
    return summarizeAntigravity(rawQuotas)
  end
  for key, quota in pairs(rawQuotas) do
    if type(quota) == "table" then
      list[#list + 1] = normalizeQuotaEntry(key, quota)
    end
  end
  table.sort(list, function(left, right)
    return tostring(left.id):lower() < tostring(right.id):lower()
  end)
  return list
end

local function recentRowSignature(item)
  if type(item) ~= "table" then return nil end
  return table.concat({
    tostring(item.timestamp or ""),
    tostring(item.model or ""),
    tostring(item.provider or ""),
    tostring(item.status or ""),
    tostring(item.prompt_tokens or ""),
    tostring(item.completion_tokens or ""),
    tostring(item.cached_tokens or ""),
    tostring(item.cost or ""),
  }, "|")
end

local function buildRecentFeedStats(items)
  local counts, timestamps = {}, {}
  local maxTimestamp = ""
  if type(items) ~= "table" then return counts, maxTimestamp, timestamps end
  for index = 1, #items do
    local item = items[index]
    local signature = recentRowSignature(item)
    if signature ~= nil then
      counts[signature] = (counts[signature] or 0) + 1
      local timestamp = tostring(item.timestamp or "")
      if timestamp ~= "" then
        if timestamps[signature] == nil or timestamp > timestamps[signature] then
          timestamps[signature] = timestamp
        end
        if timestamp > maxTimestamp then maxTimestamp = timestamp end
      end
    end
  end
  return counts, maxTimestamp, timestamps
end

function M.new(adapters)
  adapters = adapters or {}
  local host = adapters.host or {}
  local http = adapters.http
  local httpStream = adapters.httpStream
  local clock = adapters.clock or adapters.now
  local onChange = adapters.onChange
  local onUnauthorized = adapters.onUnauthorized

  local state = freshState()
  local generation = 0
  local session = nil
  local statsGeneration = 0
  local quotaGeneration = 0
  local streamActive = false
  local streamAttempt = 0
  local streamHandle = nil
  local streamStartedAt = nil
  local streamLastLineAt = nil
  local streamRetryDelay = 0
  local streamReconnecting = false
  local usageRetrying = false
  local quotasRetrying = false
  local nextStreamAt = 0
  local nextUsageAt = nil
  local nextQuotaAt = nil
  local usageCycleActive = false
  local usageRequestStartedAt = nil
  local usageQueueExpiresAt = nil
  local usageQueuedExpire = nil
  local usageRetryDelay = 0
  local quotaCycleActive = false
  local quotaRequestStartedAt = nil
  local quotaCycleHandles = {}
  local quotaRetryDelay = 0
  local activeHttpCount = 0
  local activeHttpItems = {}
  local httpQueue = {}
  local usageActiveHandle = nil
  local quotaActiveHandle = nil
  local lastArrivalAt = nil
  local seenPrimed = false
  local seenRecentCounts = {}
  local seenRecentFeedSize = 0
  local seenRecentMaxTimestamp = ""
  local seenRecentSaturated = false
  local streamAwaitingSnapshot = false
  local streamSnapshotSince = nil
  local streamSnapshotSeq = 0
  local providerEventSeq = 0
  local providerPresentSince = {}
  local activityReconcileNotBefore = nil
  local activityReconcilePending = false
  local activityEpoch = 0
  local streamOutageRefreshRequested = false
  local usageFollowUpPending = false
  local quotaFollowUpPending = false
  local streamEventName = nil
  local streamDataLines = {}

  local self = {}

  local function now()
    if type(clock) == "function" then
      local ok, value = pcall(clock)
      if ok and type(value) == "number" then return value end
    end
    return os.time()
  end

  local function configNumber(key, default, minimum, maximum)
    local value = nil
    if type(host.getConfig) == "function" then
      local ok, result = pcall(host.getConfig, key)
      if ok then value = finite(result) end
    end
    if value == nil then value = default end
    value = math.floor(value)
    if value < minimum then value = minimum end
    if value > maximum then value = maximum end
    return value
  end

  local function refreshSeconds()
    return configNumber("refresh_seconds", DEFAULT_REFRESH_SECONDS, 2, 120)
  end

  local function busyHoldSeconds()
    return configNumber("busy_hold_seconds", DEFAULT_BUSY_HOLD_SECONDS, 3, 60)
  end

  local function pollSeconds()
    return math.max(MIN_POLL_SECONDS, refreshSeconds() * 6)
  end

  local function showModelLabel()
    if type(host.getConfig) == "function" then
      local ok, value = pcall(host.getConfig, "show_model_label")
      if ok then return value ~= false end
    end
    return true
  end

  local function changed()
    if type(onChange) == "function" then pcall(onChange) end
  end

  local function updateQuotaWatchdogStart()
    local earliest = nil
    for _, entry in pairs(quotaCycleHandles) do
      local deadlineStart = type(entry) == "table"
        and (entry.startedAt or entry.queuedAt) or entry
      if type(deadlineStart) == "number"
        and (earliest == nil or deadlineStart < earliest) then
        earliest = deadlineStart
      end
    end
    quotaRequestStartedAt = earliest
  end

  local function trackQuotaHandle(handle, startedAt, onTimeout)
    if handle ~= nil then
      quotaCycleHandles[handle] = {
        startedAt = startedAt,
        onTimeout = onTimeout,
      }
    end
    updateQuotaWatchdogStart()
  end

  local function trackQueuedQuotaHandle(handle, queuedAt, onTimeout)
    if handle ~= nil then
      quotaCycleHandles[handle] = {
        queuedAt = queuedAt,
        onTimeout = onTimeout,
      }
    end
    updateQuotaWatchdogStart()
  end

  local function releaseQuotaHandle(handle)
    if handle ~= nil then quotaCycleHandles[handle] = nil end
    updateQuotaWatchdogStart()
  end

  local function clearQuotaHandles()
    quotaCycleHandles = {}
    quotaRequestStartedAt = nil
  end

  local function releaseHttpItem(item)
    if item.active then
      item.active = false
      activeHttpItems[item] = nil
      activeHttpCount = activeHttpCount - 1
    end
  end

  local dispatchHttpItem

  local function pumpHttpQueue()
    while activeHttpCount < MAX_CONCURRENT_HTTP_REQUESTS and #httpQueue > 0 do
      local item = table.remove(httpQueue, 1)
      if not item.finished and not item.cancelled then
        dispatchHttpItem(item)
      end
    end
  end

  dispatchHttpItem = function(item)
    if item.finished then return end
    if item.queueExpiresAt ~= nil and now() > item.queueExpiresAt then
      item.finished = true
      item.settled = true
      item.cancelled = true
      item.callback = nil
      local onExpired = item.onQueueExpired
      item.onQueueExpired = nil
      if type(onExpired) == "function" then pcall(onExpired) end
      return
    end
    if type(item.isCurrent) == "function" then
      local ok, current = pcall(item.isCurrent)
      if not ok or not current then
        item.finished = true
        item.settled = true
        item.cancelled = true
        item.callback = nil
        return
      end
    end
    item.started = true
    item.startedAt = now()
    item.active = true
    activeHttpItems[item] = true
    activeHttpCount = activeHttpCount + 1
    if type(item.onStart) == "function" then pcall(item.onStart, item.startedAt, item.handle) end
    local function finish(response)
      if item.finished then return end
      item.finished = true
      item.settled = true
      releaseHttpItem(item)
      local callback = item.callback
      item.callback = nil
      if type(callback) == "function" then callback(response) end
      pumpHttpQueue()
    end
    local inDispatch = true
    local hasBufferedResponse = false
    local bufferedResponse = nil
    local function hostCallback(response)
      if inDispatch then
        if not hasBufferedResponse then
          bufferedResponse = response
          hasBufferedResponse = true
        end
        return
      end
      finish(response)
    end
    local ok, accepted = pcall(http, item.request, hostCallback)
    inDispatch = false
    if not ok or accepted == false then
      finish({ ok = false, status = 0 })
      return
    end
    -- Only accepted dispatches commit start side effects. Buffer any
    -- synchronous callback until after this acceptance notification so
    -- onAccepted runs before completion processing.
    if type(item.onAccepted) == "function" then
      pcall(item.onAccepted, item.startedAt, item.handle)
    end
    if hasBufferedResponse then finish(bufferedResponse) end
  end

  local function settleLogicalItem(item)
    if item.finished or item.settled then return end
    item.settled = true
    item.cancelled = true
    item.callback = nil
    if not item.active then
      item.finished = true
      for index = #httpQueue, 1, -1 do
        if httpQueue[index] == item then table.remove(httpQueue, index) end
      end
    end
  end

  local function submitHttp(kind, request, callback, isCurrent, onStart, options)
    for index = #httpQueue, 1, -1 do
      local queued = httpQueue[index]
      if queued.kind == kind then
        queued.finished = true
        queued.settled = true
        queued.cancelled = true
        queued.callback = nil
        table.remove(httpQueue, index)
      end
    end
    local item = {
      kind = kind,
      request = request,
      callback = callback,
      isCurrent = isCurrent,
      onStart = onStart,
      settled = false,
      cancelled = false,
      started = false,
      active = false,
      finished = false,
      startedAt = nil,
      onAccepted = options and options.onAccepted or nil,
      queueExpiresAt = options and options.queueExpiresAt or nil,
      onQueueExpired = options and options.onQueueExpired or nil,
    }
    local handle = {}
    function handle.cancel()
      settleLogicalItem(item)
    end
    function handle.abandon()
      settleLogicalItem(item)
    end
    item.handle = handle
    httpQueue[#httpQueue + 1] = item
    pumpHttpQueue()
    return handle
  end

  -- The plugin host API has no way to cancel noctalia.http(): callbacks may be
  -- ignored after a watchdog timeout, but the physical concurrency slot stays
  -- occupied until the host callback actually finishes the request.
  local function pruneHttpItems(current)
    for item in pairs(activeHttpItems) do
      if not item.finished and not item.settled and item.startedAt ~= nil
        and current - item.startedAt > REQUEST_TIMEOUT_SECONDS then
        settleLogicalItem(item)
      end
    end
  end

  -- Supersede generation-bound work without forgetting physical in-flight
  -- requests: callbacks may still be ignored, but their concurrency slot stays
  -- occupied until the host callback releases it.
  local function invalidateHttpWork()
    for _, item in ipairs(httpQueue) do
      item.finished = true
      item.settled = true
      item.cancelled = true
      item.callback = nil
    end
    httpQueue = {}
    for item in pairs(activeHttpItems) do
      item.settled = true
      item.cancelled = true
      item.callback = nil
    end
    usageActiveHandle = nil
    quotaActiveHandle = nil
    clearQuotaHandles()
  end

  local function isBusy()
    if #state.active_requests > 0 then return true end
    if lastArrivalAt ~= nil then
      return (now() - lastArrivalAt) < busyHoldSeconds()
    end
    return false
  end

  local function displayModel()
    if #state.active_requests > 0 and type(state.active_requests[1]) == "table"
      and state.active_requests[1].model ~= nil and state.active_requests[1].model ~= "" then
      return tostring(state.active_requests[1].model)
    end
    return state.last_model or ""
  end

  local function headers(accept)
    if session == nil or type(session.headers) ~= "function" then return {} end
    local ok, result = pcall(session.headers, accept or "application/json")
    if ok and type(result) == "table" then return result end
    return {}
  end

  local function refreshReconnecting()
    state.activity_reconnecting = streamReconnecting
    state.reconnecting = streamReconnecting or usageRetrying or quotasRetrying
  end

  local function markActivityStale(reason)
    activityEpoch = activityEpoch + 1
    seenPrimed = false
    seenRecentCounts = {}
    seenRecentFeedSize = 0
    seenRecentMaxTimestamp = ""
    seenRecentSaturated = false
    state.active_requests = {}
    state.active_providers = {}
    lastArrivalAt = nil
    if state.activity_available then
      state.activity_freshness = "stale"
    else
      state.activity_freshness = "unavailable"
    end
    if reason ~= nil and reason ~= "" then state.activity_reason = reason end
    refreshReconnecting()
  end

  local function markActivityFresh()
    state.activity_available = true
    state.activity_freshness = "fresh"
    state.activity_updated_at = now()
    state.activity_reason = nil
    refreshReconnecting()
  end

  local function nextRetryDelay(previous)
    if previous == 0 then return RETRY_INITIAL_SECONDS end
    return math.min(previous * 2, RETRY_MAX_SECONDS)
  end

  local function hasUsagePeriodData()
    for _, period in ipairs(PERIODS) do
      if state.period_totals[period] ~= nil then return true end
    end
    return false
  end

  local function hasQuotaValues()
    for _, entry in ipairs(state.quotas) do
      if type(entry) == "table" and entry.available == true then return true end
    end
    return false
  end

  local function markUsageStale(reason, allPeriods)
    if allPeriods then
      for _, period in ipairs(PERIODS) do
        if state.period_totals[period] ~= nil then
          state.period_freshness[period] = "stale"
        end
      end
    end
    if hasUsagePeriodData() then
      state.usage_freshness = "stale"
    else
      state.usage_freshness = "unavailable"
    end
    state.usage_reason = reason or state.usage_reason
    usageRetrying = true
    refreshReconnecting()
  end

  local function scheduleUsageFailure(reason, allPeriods, atTime)
    markUsageStale(reason, allPeriods)
    usageRetryDelay = nextRetryDelay(usageRetryDelay)
    nextUsageAt = (atTime or now()) + usageRetryDelay
  end

  local function scheduleUsageSuccess(atTime)
    state.usage_freshness = "fresh"
    state.usage_reason = nil
    usageRetrying = false
    usageRetryDelay = 0
    if usageFollowUpPending then
      nextUsageAt = atTime or now()
    else
      nextUsageAt = (atTime or now()) + pollSeconds()
    end
    refreshReconnecting()
  end

  local function requestUsageReconciliation()
    if session == nil then return end
    local current = now()
    -- Coalesce ambiguity into one pending reconciliation and pace from the
    -- actual forced-cycle dispatch rather than from scheduling time so delayed
    -- dispatches cannot cause back-to-back forced five-period cycles.
    if activityReconcilePending then return end
    if activityReconcileNotBefore ~= nil
      and current < activityReconcileNotBefore then
      return
    end
    activityReconcilePending = true
    if usageCycleActive then
      usageFollowUpPending = true
    elseif nextUsageAt == nil or nextUsageAt > current then
      nextUsageAt = current
    end
  end

  local function markQuotasStale(reason)
    if hasQuotaValues() then
      state.quotas_freshness = "stale"
    else
      state.quotas_freshness = "unavailable"
    end
    state.quotas_reason = reason or state.quotas_reason
    quotasRetrying = true
    refreshReconnecting()
  end

  local function scheduleQuotasFailure(reason, atTime)
    markQuotasStale(reason)
    quotaRetryDelay = nextRetryDelay(quotaRetryDelay)
    nextQuotaAt = (atTime or now()) + quotaRetryDelay
  end

  local function scheduleQuotasSuccess(atTime)
    state.quotas_freshness = "fresh"
    state.quotas_reason = nil
    quotasRetrying = false
    quotaRetryDelay = 0
    if quotaFollowUpPending then
      nextQuotaAt = atTime or now()
    else
      nextQuotaAt = (atTime or now()) + pollSeconds()
    end
    refreshReconnecting()
  end

  local function stopStreamHandle()
    streamAttempt = streamAttempt + 1
    if streamHandle ~= nil then
      if type(streamHandle) == "table" and type(streamHandle.stop) == "function" then
        pcall(streamHandle.stop)
      elseif type(streamHandle) == "function" then
        pcall(streamHandle)
      end
      streamHandle = nil
    end
    streamActive = false
    streamStartedAt = nil
    streamLastLineAt = nil
    streamAwaitingSnapshot = false
    streamSnapshotSince = nil
  end

  function self:snapshot()
    return {
      base_url = state.base_url,
      busy = isBusy(),
      display_model = displayModel(),
      last_model = state.last_model,
      last_provider = state.last_provider,
      last_timestamp = state.last_timestamp,
      last_fetch_at = state.last_fetch_at,
      active_requests = copyActiveRequests(state.active_requests),
      recent_requests = copyRecentRequests(state.recent_requests),
      active_providers = copyStringList(state.active_providers),
      activity_available = state.activity_available,
      activity_freshness = state.activity_freshness,
      activity_updated_at = state.activity_updated_at,
      activity_reason = state.activity_reason,
      activity_reconnecting = state.activity_reconnecting == true,
      period_totals = copyPeriodTotals(state.period_totals),
      models_usage = copyModelsUsage(state.models_usage),
      period_freshness = copyScalarMap(state.period_freshness),
      period_updated_at = copyScalarMap(state.period_updated_at),
      usage_freshness = state.usage_freshness,
      usage_updated_at = state.usage_updated_at,
      usage_reason = state.usage_reason,
      quotas = copyQuotas(state.quotas),
      quotas_available = state.quotas_available,
      quotas_freshness = state.quotas_freshness,
      quota_fetched_at = state.quota_fetched_at,
      quotas_updated_at = state.quota_fetched_at,
      quotas_reason = state.quotas_reason,
      reconnecting = state.reconnecting == true,
      show_model_label = showModelLabel(),
    }
  end

  function self:getState() return self:snapshot() end

  local function decodeBody(response)
    if type(response) ~= "table" then return nil end
    local decoded = response.body
    if type(decoded) == "string" and type(host.decode) == "function" then
      local ok, result = pcall(host.decode, decoded)
      if ok then decoded = result else decoded = nil end
    end
    if type(decoded) ~= "table" then return nil end
    return decoded
  end

  local function responseCode(response)
    if type(response) ~= "table" or response.ok == false then return nil end
    local status = tonumber(response.status)
    if status == nil then return 200 end
    return status
  end

  local function responseStatus(response)
    local status = responseCode(response)
    if status == nil then return nil end
    if status < 200 or status >= 300 then return nil end
    return status
  end

  local function sharedFailureReason(code)
    if code == nil then return "Unable to reach 9Router" end
    if code == 429 then return "9Router is rate limiting requests" end
    if code >= 500 and code < 600 then return "9Router server error (HTTP " .. tostring(code) .. ")" end
    if code < 200 or code >= 300 then return "Unexpected response from 9Router" end
    return nil
  end

  local function usageFailureReason(response)
    local code = responseCode(response)
    if code == 404 or code == 405 or code == 501 then return "9Router usage API is unavailable" end
    return sharedFailureReason(code) or "Invalid usage response"
  end

  local function notifyUnauthorized(gen, reason)
    if session == nil then return end
    if type(onUnauthorized) == "function" then
      pcall(onUnauthorized, reason or "Session expired")
    end
    if gen == generation then
      generation = generation + 1
      statsGeneration = statsGeneration + 1
      quotaGeneration = quotaGeneration + 1
      stopStreamHandle()
      streamReconnecting = false
      usageRetrying = false
      quotasRetrying = false
      usageFollowUpPending = false
      quotaFollowUpPending = false
      session = nil
      markActivityStale(reason or "Session expired")
      nextStreamAt = 0
      nextUsageAt = nil
      nextQuotaAt = nil
      usageCycleActive = false
      usageRequestStartedAt = nil
      quotaCycleActive = false
      quotaRequestStartedAt = nil
      invalidateHttpWork()
      changed()
    end
  end

  -- A named provider event carries only provider names, not model details.
  -- When it arrives after a REST request was dispatched, REST active rows for
  -- providers still listed remain useful details, while rows for known
  -- providers the event removed must not be resurrected. Unknown/blank
  -- providers stay conservative because 9Router omits falsy providers from
  -- its activity event.
  local function filteredActivitySnapshot(data, providers, providerSeqAtDispatch)
    if type(data) ~= "table" then return nil end
    local filtered = {}
    if data.activeRequests ~= nil then
      local items = data.activeRequests
      if type(items) ~= "table" or not isSnapshotList(items, MAX_ACTIVE) then
        filtered.activeRequests = items
      else
        local activeSet = {}
        for _, provider in ipairs(providers or {}) do
          if type(provider) == "string" and provider ~= "" then
            activeSet[provider:lower()] = true
          end
        end
        local rows = {}
        local limit = math.min(#items, MAX_ACTIVE)
        for index = 1, limit do
          local row = items[index]
          local provider = tostring(row.provider or "")
          local normalized = provider:lower()
          -- A known provider's REST model detail is only valid after named
          -- provider events if that provider appeared in every named snapshot
          -- since dispatch. This excludes a provider removed and re-added
          -- (including one previously unknown to observer state) so an old
          -- finished model cannot return from the ambiguous REST response.
          local presentEverySnapshot = true
          if providerSeqAtDispatch ~= nil
            and provider ~= "" and normalized ~= "unknown" then
            local presentSince = providerPresentSince[normalized]
            presentEverySnapshot = activeSet[normalized] == true
              and presentSince ~= nil
              and presentSince <= providerSeqAtDispatch + 1
          end
          if (provider == "" or normalized == "unknown" or activeSet[normalized])
            and presentEverySnapshot then
            rows[#rows + 1] = row
          end
        end
        filtered.activeRequests = rows
      end
    end
    return filtered
  end

  local function applyActivitySnapshot(data, fromStream)
    if type(data) ~= "table" then return false, false end
    local activeField = data.activeRequests ~= nil
    local recentField = data.recentRequests ~= nil
    if not activeField and not recentField then return false, false end
    local validActive = isSnapshotList(data.activeRequests, MAX_ACTIVE)
    local validRecent = isSnapshotList(data.recentRequests, MAX_RECENT_FEED)
    local mutated = false
    if validActive then
      state.active_requests = normActive(data.activeRequests)
      mutated = true
    elseif (activeField or validRecent) and #state.active_requests > 0 then
      -- A partial snapshot without activeRequests, or a malformed
      -- activeRequests shape, cannot confirm live activity; clear stale active
      -- requests instead of retaining them.
      state.active_requests = {}
      mutated = true
    end
    if validRecent then
      state.recent_requests = normRecent(data.recentRequests)
      mutated = true
      local top = state.recent_requests[1]
      if top ~= nil then
        if top.model ~= "" then state.last_model = top.model end
        if top.provider ~= "" then state.last_provider = top.provider end
        if top.timestamp ~= "" then state.last_timestamp = top.timestamp end
      end
      if fromStream and validActive then
        local recentFeed = normRecent(data.recentRequests, MAX_RECENT_FEED)
        local incomingCounts, incomingMaxTimestamp, incomingTimestamps =
          buildRecentFeedStats(recentFeed)
        local historyWindowed = seenRecentSaturated
          or seenRecentFeedSize >= MAX_RECENT_FEED
          or #recentFeed >= MAX_RECENT_FEED
        if not seenPrimed then
          seenPrimed = true
          seenRecentCounts = incomingCounts
          seenRecentFeedSize = #recentFeed
          seenRecentMaxTimestamp = incomingMaxTimestamp
          seenRecentSaturated = #recentFeed >= MAX_RECENT_FEED
          lastArrivalAt = nil
        else
          local hasNewCompletion = false
          for signature, count in pairs(incomingCounts) do
            if count > (seenRecentCounts[signature] or 0) then
              local timestamp = incomingTimestamps[signature] or ""
              if timestamp ~= "" and seenRecentMaxTimestamp ~= ""
                and timestamp < seenRecentMaxTimestamp then
                -- A strictly older unseen row is ambiguous: it can be
                -- historical reordering/window shifting or a genuine
                -- completion published late. Conservatively avoid false busy;
                -- the row still updates displayed recent coverage/counts.
              elseif not historyWindowed then
                hasNewCompletion = true
                break
              elseif timestamp ~= "" and (seenRecentMaxTimestamp == ""
                or timestamp > seenRecentMaxTimestamp) then
                -- A saturated (ever-windowed) history can shift unseen
                -- same-timestamp rows between 0.6.5 full and lightweight
                -- orderings, even through a short 19-row frame. Only a strictly
                -- newer timestamp is unambiguous; ambiguous shifts stay quiet.
                hasNewCompletion = true
                break
              end
            end
          end
          seenRecentCounts = incomingCounts
          seenRecentFeedSize = #recentFeed
          if #recentFeed >= MAX_RECENT_FEED then seenRecentSaturated = true end
          if incomingMaxTimestamp > seenRecentMaxTimestamp then
            seenRecentMaxTimestamp = incomingMaxTimestamp
          end
          if hasNewCompletion then lastArrivalAt = now() end
        end
      end
    end
    if fromStream and not validActive and lastArrivalAt ~= nil then
      -- Unconfirmed partial/malformed frames must not leave a busy hold active.
      lastArrivalAt = nil
      mutated = true
    end
    if validActive then
      markActivityFresh()
      return true, true
    end
    return mutated, false
  end

  local function quotaRequestFailureReason(response)
    local code = responseCode(response)
    if code == 401 or code == 403 then return "Quota account authorization failed" end
    return sharedFailureReason(code) or "Invalid quota response"
  end

  local KNOWN_UNSUPPORTED_QUOTA_MESSAGES = {
    ["Usage not available for this connection"] = true,
    ["OpenAI exposes no quota API for Sign in with ChatGPT. Check plan usage at https://chatgpt.com/settings/usage."] = true,
  }
  -- 9Router 0.6.5 reports a Codex upstream 401 as HTTP 200 and can be a
  -- transient refresh failure. Keep it retriable per account without making
  -- a healthy idle session report global reconnecting.
  local ACCOUNT_LOCAL_QUOTA_FAILURE_MESSAGES = {
    ["Codex connected. Usage API temporarily unavailable (401)."] = true,
  }
  local UNSUPPORTED_PROVIDER_PREFIX = "Usage API not implemented for "

  local function isKnownUnsupportedQuotaMessage(message, provider)
    if type(message) ~= "string" then return false end
    if KNOWN_UNSUPPORTED_QUOTA_MESSAGES[message] == true then return true end
    if message:sub(1, #UNSUPPORTED_PROVIDER_PREFIX) == UNSUPPORTED_PROVIDER_PREFIX then
      local missingProvider = message:sub(#UNSUPPORTED_PROVIDER_PREFIX + 1)
      local missingNormalized = missingProvider:lower()
      if missingNormalized == "minimax-code" or missingNormalized == "minimax-code-global" then
        -- 9Router 0.6.5 reuses this text when the MiniMax desktop broker
        -- lease is temporarily unavailable, so treat it as a retriable failure.
        return false
      end
      local normalizedProvider = tostring(provider or ""):lower()
      if normalizedProvider == "minimax-code" or normalizedProvider == "minimax-code-global" then
        return false
      end
      return missingProvider ~= "" and missingProvider:match("^[%w%-%._]+$") ~= nil
    end
    return false
  end

  local function isUnsupportedQuotaResponse(quotaData, provider)
    return type(quotaData) == "table"
      and quotaData.error == nil
      and isKnownUnsupportedQuotaMessage(quotaData.message, provider)
  end

  local function isAccountLocalQuotaFailure(quotaData)
    return type(quotaData) == "table"
      and quotaData.error == nil
      and type(quotaData.message) == "string"
      and ACCOUNT_LOCAL_QUOTA_FAILURE_MESSAGES[quotaData.message] == true
  end

  local TRANSIENT_QUOTA_MESSAGE_MARKERS = {
    "error", "failed", "unable", "timeout", "timed out", "unavailable",
    "not available", "expired", "invalid", "unexpected", "rejected",
    "denied", "forbidden", "not json", "missing",
  }

  local function hasTransientQuotaError(quotaData, provider)
    if type(quotaData) ~= "table" then return false end
    if quotaData.error ~= nil then return true end
    if type(quotaData.message) ~= "string" then return false end
    if isKnownUnsupportedQuotaMessage(quotaData.message, provider) then return false end
    local text = trim(quotaData.message):lower()
    if text == "" then return false end
    for _, marker in ipairs(TRANSIENT_QUOTA_MESSAGE_MARKERS) do
      if text:find(marker, 1, true) ~= nil then return true end
    end
    return false
  end

  local function hasNestedQuotaError(quotaData, provider)
    local normalizedProvider = tostring(provider or ""):lower()
    if normalizedProvider ~= "minimax-code" and normalizedProvider ~= "minimax-code-global" then
      return false
    end
    if type(quotaData) ~= "table" or type(quotaData.quotas) ~= "table" then return false end
    for key, row in pairs(quotaData.quotas) do
      if type(row) == "table" then
        local keyName = tostring(key or ""):lower()
        local rowName = type(row.name) == "string" and row.name:lower() or ""
        if keyName == "m plan windows" or rowName == "m plan windows" then
          local message = row.message
          if type(message) == "string" and trim(message) ~= "" then return true end
        end
      end
    end
    return false
  end

  local function fetchQuotas(gen)
    quotaGeneration = quotaGeneration + 1
    local qgen = quotaGeneration
    quotaCycleActive = true
    quotaFollowUpPending = false
    quotaActiveHandle = nil
    clearQuotaHandles()
    if type(http) ~= "function" then
      quotaCycleActive = false
      scheduleQuotasFailure("Unable to start quota request", now())
      changed()
      return
    end
    local request = {
      url = state.base_url .. "/api/providers",
      method = "GET",
      headers = headers("application/json"),
    }
    local finished = false
    local providerHandle = nil
    local providerStartedAt = nil
    local function providerTimeout()
      if finished then return end
      finished = true
      quotaCycleActive = false
      quotaActiveHandle = nil
      clearQuotaHandles()
      -- The 35 s watchdog already paced this attempt; retry with the initial
      -- short delay instead of stacking a capped backoff on top of it.
      quotaRetryDelay = 0
      scheduleQuotasFailure("Timed out waiting for quota data", now())
      changed()
    end
    local function complete(response)
      if finished then return end
      finished = true
      releaseQuotaHandle(providerHandle)
      quotaActiveHandle = nil
      if gen ~= generation or qgen ~= quotaGeneration then
        return
      end
      if providerStartedAt ~= nil
        and now() - providerStartedAt > REQUEST_TIMEOUT_SECONDS then
        quotaCycleActive = false
        clearQuotaHandles()
        quotaRetryDelay = 0
        scheduleQuotasFailure("Timed out waiting for quota data", now())
        changed()
        return
      end
      local code = responseCode(response)
      if code == 401 or code == 403 then
        quotaCycleActive = false
        notifyUnauthorized(gen, "Session expired")
        return
      end
      local status = responseStatus(response)
      local decoded = status ~= nil and decodeBody(response) or nil
      if status == nil or type(decoded) ~= "table" or type(decoded.connections) ~= "table" then
        quotaCycleActive = false
        local reason = status == nil and quotaRequestFailureReason(response)
          or "Invalid quota response"
        scheduleQuotasFailure(reason, now())
        changed()
        return
      end

      local work = {}
      local providerFirst = {}
      for index, connection in ipairs(decoded.connections) do
        if type(connection) == "table" and connection.id ~= nil and connection.isActive ~= false then
          local provider = tostring(connection.provider or "")
          work[#work + 1] = {
            connection = connection,
            provider = provider,
            order = index,
            prov_order = providerFirst[provider] or index,
          }
          if providerFirst[provider] == nil then providerFirst[provider] = index end
        end
      end
      table.sort(work, function(left, right)
        if left.prov_order ~= right.prov_order then return left.prov_order < right.prov_order end
        return left.order < right.order
      end)

      local current = now()
      if #work == 0 then
        quotaCycleActive = false
        state.quotas = {}
        state.quotas_available = true
        state.quota_fetched_at = current
        scheduleQuotasSuccess(current)
        changed()
        return
      end

      local previousById = {}
      for _, existing in ipairs(state.quotas) do
        if type(existing) == "table" and existing.id ~= nil then
          previousById[tostring(existing.id)] = existing
        end
      end

      local results = {}
      local resolvedItems = {}
      local launched = {}
      local nextIndex = 0
      local inFlight = 0
      local aborted = false
      local cycleDone = false
      local failedCount = 0
      local failureReason = nil
      local localFailedCount = 0
      local localFailureReason = nil

      local function baseEntry(item)
        local connection = item.connection
        local id = tostring(connection.id)
        return {
          id = id,
          provider = item.provider,
          name = tostring(connection.name or connection.email or connection.displayName or item.provider),
          plan = "",
          available = false,
          freshness = "unavailable",
          stale = false,
          order = item.order,
          prov_order = item.prov_order,
          quotas = {},
          updated_at = nil,
        }
      end

      local function pushFailedEntry(item, reason, localOnly)
        local entry = baseEntry(item)
        local previous = previousById[entry.id]
        if type(previous) == "table" and previous.available == true then
          entry.plan = tostring(previous.plan or "")
          entry.quotas = copyQuotaRows(previous.quotas or {})
          entry.available = true
          entry.freshness = "stale"
          entry.stale = true
          entry.updated_at = previous.updated_at
        end
        results[#results + 1] = entry
        if localOnly then
          localFailedCount = localFailedCount + 1
          if localFailureReason == nil and reason ~= nil then localFailureReason = reason end
        else
          failedCount = failedCount + 1
          if failureReason == nil and reason ~= nil then failureReason = reason end
        end
      end

      local function failItem(item, reason)
        if resolvedItems[item] then return end
        resolvedItems[item] = true
        pushFailedEntry(item, reason)
      end

      local function finishQuotasCycle()
        if gen ~= generation or qgen ~= quotaGeneration or cycleDone then return end
        cycleDone = true
        table.sort(results, function(left, right)
          if left.prov_order ~= right.prov_order then return left.prov_order < right.prov_order end
          return left.order < right.order
        end)
        local completedAt = now()
        state.quotas = results
        state.quotas_available = true
        quotaCycleActive = false
        clearQuotaHandles()
        if failedCount > 0 then
          local anyData = false
          for _, entry in ipairs(results) do
            if entry.available == true then anyData = true break end
          end
          state.quotas_freshness = anyData and "stale" or "unavailable"
          state.quotas_reason = failureReason or "Some quota accounts could not be refreshed"
          quotasRetrying = true
          quotaRetryDelay = nextRetryDelay(quotaRetryDelay)
          nextQuotaAt = completedAt + quotaRetryDelay
          refreshReconnecting()
        elseif localFailedCount > 0 then
          local anyData = false
          for _, entry in ipairs(results) do
            if entry.available == true then anyData = true break end
          end
          state.quotas_freshness = anyData and "stale" or "unavailable"
          state.quotas_reason = localFailureReason or "Some quota accounts could not be refreshed"
          quotasRetrying = false
          quotaRetryDelay = nextRetryDelay(quotaRetryDelay)
          nextQuotaAt = completedAt + quotaRetryDelay
          refreshReconnecting()
        else
          state.quota_fetched_at = completedAt
          scheduleQuotasSuccess(completedAt)
        end
        changed()
      end

      local function abortRemaining(reason)
        if aborted then return end
        aborted = true
        while nextIndex < #work do
          nextIndex = nextIndex + 1
          failItem(work[nextIndex], reason)
        end
        for _, record in ipairs(launched) do
          if not record.delivered and not record.started and record.handle ~= nil then
            record.delivered = true
            releaseQuotaHandle(record.handle)
            record.handle.abandon()
            failItem(record.item, reason)
            inFlight = inFlight - 1
          end
        end
      end

      local function maybeFinish()
        if cycleDone then return end
        if inFlight == 0 and (aborted or nextIndex >= #work) then
          while nextIndex < #work do
            nextIndex = nextIndex + 1
            failItem(work[nextIndex], failureReason)
          end
          finishQuotasCycle()
        end
      end

      local launchMore
      local function launchAccount(item)
        local id = tostring(item.connection.id)
        local quotaRequest = {
          url = state.base_url .. "/api/usage/" .. urlEncodePathSegment(id),
          method = "GET",
          headers = headers("application/json"),
        }
        local record = {
          item = item,
          handle = nil,
          started = false,
          startedAt = nil,
          queuedAt = nil,
          delivered = false,
        }
        launched[#launched + 1] = record
        local function quotaComplete(quotaResponse)
          if record.delivered then return end
          record.delivered = true
          releaseQuotaHandle(record.handle)
          if gen ~= generation or qgen ~= quotaGeneration or cycleDone then return end
          inFlight = inFlight - 1
          if record.startedAt ~= nil
            and now() - record.startedAt > REQUEST_TIMEOUT_SECONDS then
            quotaRetryDelay = 0
            failItem(item, "Timed out waiting for quota data")
            if not aborted then launchMore() end
            maybeFinish()
            return
          end
          local responseStatusValue = responseStatus(quotaResponse)
          local quotaData = responseStatusValue ~= nil and decodeBody(quotaResponse) or nil
          local succeeded = false
          local unsupported = false
          local accountLocalFailure = isAccountLocalQuotaFailure(quotaData)
          if type(quotaData) == "table" and not accountLocalFailure then
            unsupported = isUnsupportedQuotaResponse(quotaData, item.provider)
            if not unsupported and type(quotaData.quotas) == "table" then
              succeeded = true
              if hasTransientQuotaError(quotaData, item.provider)
                or hasNestedQuotaError(quotaData, item.provider) then
                succeeded = false
              end
            end
          end
          if succeeded then
            local entry = baseEntry(item)
            entry.plan = tostring(quotaData.plan or "")
            entry.available = true
            entry.freshness = "fresh"
            entry.stale = false
            entry.quotas = normalizeProviderQuotas(item.provider, quotaData.quotas)
            entry.updated_at = now()
            resolvedItems[item] = true
            results[#results + 1] = entry
          elseif unsupported then
            -- Known 9Router 0.6.5 unsupported responses stay local and
            -- unavailable without staling or retrying the whole snapshot.
            resolvedItems[item] = true
            results[#results + 1] = baseEntry(item)
          elseif accountLocalFailure then
            resolvedItems[item] = true
            local reason = responseStatusValue == nil and quotaRequestFailureReason(quotaResponse)
              or "Invalid quota response"
            pushFailedEntry(item, reason, true)
          else
            local reason = responseStatusValue == nil and quotaRequestFailureReason(quotaResponse)
              or "Invalid quota response"
            failItem(item, reason)
            local transportFailure = responseCode(quotaResponse) == nil
              or (type(quotaResponse) == "table" and quotaResponse.ok == false)
            if transportFailure then abortRemaining(reason) end
          end
          if not aborted then launchMore() end
          maybeFinish()
        end
        local function expireRequest()
          if record.delivered then return end
          record.delivered = true
          releaseQuotaHandle(record.handle)
          if gen ~= generation or qgen ~= quotaGeneration or cycleDone then return end
          inFlight = inFlight - 1
          quotaRetryDelay = 0
          local reason = "Timed out waiting for quota data"
          failItem(item, reason)
          if not record.started then
            -- A request that never reached dispatch means the queue is
            -- blocked behind physical slots this cycle cannot free; finalize
            -- unlaunched/queued work now without touching active slots.
            abortRemaining(reason)
          elseif not aborted then
            launchMore()
          end
          maybeFinish()
        end
        inFlight = inFlight + 1
        record.queuedAt = now()
        local handle = submitHttp("quota-account:" .. id, quotaRequest, quotaComplete,
          function()
            return gen == generation and qgen == quotaGeneration
              and not cycleDone and not aborted
          end,
          function(startedAt, startedHandle)
            record.started = true
            record.startedAt = startedAt
            record.handle = startedHandle
            trackQuotaHandle(startedHandle, startedAt, expireRequest)
          end,
          {
            queueExpiresAt = record.queuedAt + REQUEST_TIMEOUT_SECONDS,
            onQueueExpired = expireRequest,
          })
        if record.handle == nil then record.handle = handle end
        -- submitHttp may pump synchronously. An older queued account can
        -- expire during that pump and abort this cycle before this record has
        -- its handle assigned, so abortRemaining cannot settle it. Cancel any
        -- still-queued item and settle this record now so the cycle finalizes.
        if not record.delivered and not record.started
          and (aborted or cycleDone or gen ~= generation or qgen ~= quotaGeneration) then
          if record.handle ~= nil then record.handle.abandon() end
          expireRequest()
        end
        if not record.delivered and not record.started and record.handle ~= nil then
          trackQueuedQuotaHandle(record.handle, record.queuedAt, expireRequest)
        end
      end

      launchMore = function()
        while not aborted and not cycleDone and inFlight < MAX_QUOTA_PARALLEL
          and nextIndex < #work do
          nextIndex = nextIndex + 1
          launchAccount(work[nextIndex])
        end
        maybeFinish()
      end

      launchMore()
    end
    local providerQueuedAt = now()
    providerHandle = submitHttp("quota-providers", request, complete,
      function()
        return gen == generation and qgen == quotaGeneration and not finished
      end,
      function(startedAt, handle)
        providerHandle = handle
        quotaActiveHandle = handle
        providerStartedAt = startedAt
        trackQuotaHandle(handle, startedAt, providerTimeout)
      end,
      {
        queueExpiresAt = providerQueuedAt + REQUEST_TIMEOUT_SECONDS,
        onQueueExpired = providerTimeout,
      })
    if providerHandle ~= nil and quotaCycleHandles[providerHandle] == nil then
      trackQueuedQuotaHandle(providerHandle, providerQueuedAt, providerTimeout)
    end
  end

  local function fetchStats(gen)
    statsGeneration = statsGeneration + 1
    local sgen = statsGeneration
    local reconcileCycle = activityReconcilePending
    usageCycleActive = true
    usageFollowUpPending = false
    usageRequestStartedAt = nil
    usageQueueExpiresAt = nil
    usageQueuedExpire = nil
    if type(http) ~= "function" then
      usageCycleActive = false
      scheduleUsageFailure("Unable to start usage request", true)
      changed()
      return
    end
    local index = 1
    local stopped = false
    local failedPeriod = false
    local failureReason = nil

    local function finishCycle(aborted)
      if gen ~= generation or sgen ~= statsGeneration then return end
      usageCycleActive = false
      usageRequestStartedAt = nil
      usageQueueExpiresAt = nil
      usageQueuedExpire = nil
      if failedPeriod then
        scheduleUsageFailure(failureReason or "Usage update incomplete", aborted, now())
      else
        local completedAt = now()
        state.usage_updated_at = completedAt
        scheduleUsageSuccess(completedAt)
      end
      changed()
    end

    local function requestNext()
      if stopped or gen ~= generation or sgen ~= statsGeneration then return end
      if index > #PERIODS then
        finishCycle(false)
        return
      end
      local period = PERIODS[index]
      index = index + 1
      local activitySeqAtDispatch = nil
      local providerSeqAtDispatch = nil
      local activityEpochAtDispatch = nil
      local requestStartedAt = nil
      local request = {
        url = state.base_url .. "/api/usage/stats?period=" .. period,
        method = "GET",
        headers = headers("application/json"),
      }
      local finished = false
      local function complete(response)
        if finished then return end
        finished = true
        if gen ~= generation or sgen ~= statsGeneration then return end
        usageQueueExpiresAt = nil
        usageQueuedExpire = nil
        if requestStartedAt ~= nil
          and now() - requestStartedAt > REQUEST_TIMEOUT_SECONDS then
          -- A callback arriving after its own 35 s deadline but before the
          -- update watchdog tick is still a timeout: never apply fresh totals
          -- or a stale 401/403 session loss from the expired request.
          statsGeneration = statsGeneration + 1
          usageCycleActive = false
          usageRequestStartedAt = nil
          usageActiveHandle = nil
          usageRetryDelay = 0
          scheduleUsageFailure("Timed out waiting for usage data", true, now())
          changed()
          return
        end
        usageRequestStartedAt = nil
        usageActiveHandle = nil
        local code = responseCode(response)
        if code == 401 or code == 403 then
          stopped = true
          usageCycleActive = false
          notifyUnauthorized(gen, "Session expired")
          return
        end
        local status = responseStatus(response)
        local decoded = status ~= nil and decodeBody(response) or nil
        local totals = normTotals(decoded)
        if status == nil then
          failedPeriod = true
          failureReason = usageFailureReason(response)
          if state.period_totals[period] ~= nil then
            state.period_freshness[period] = "stale"
          end
          stopped = true
          finishCycle(true)
          return
        elseif totals == nil then
          failedPeriod = true
          failureReason = failureReason or usageFailureReason(response)
          if state.period_totals[period] ~= nil then
            state.period_freshness[period] = "stale"
          end
          requestNext()
          return
        end
        local current = now()
        state.period_totals[period] = totals
        state.models_usage[period] = normModels(decoded.byModel)
        state.period_freshness[period] = "fresh"
        state.period_updated_at[period] = current
        state.last_fetch_at = current
        -- Reconcile activity from REST snapshots even after the stream has
        -- reported a snapshot, but never let a REST request dispatched before
        -- a newer stream snapshot overwrite that stream state.
        if type(decoded) == "table"
          and activitySeqAtDispatch ~= nil
          and activitySeqAtDispatch == streamSnapshotSeq
          and activityEpochAtDispatch == activityEpoch then
          if providerSeqAtDispatch ~= providerEventSeq then
            -- A provider-only event is newer than this REST request's
            -- dispatch but lacks model details. Apply provider-filtered REST
            -- active rows for the remaining providers, discard its older
            -- recent-feed view conservatively, and schedule a fresh REST
            -- reconciliation so the detail ordering becomes unambiguous.
            applyActivitySnapshot(filteredActivitySnapshot(decoded, state.active_providers,
              providerSeqAtDispatch), false)
            requestUsageReconciliation()
          else
            applyActivitySnapshot(decoded, false)
          end
        end
        changed()
        requestNext()
      end
      local function expireQueuedUsage()
        if finished then return end
        finished = true
        usageQueueExpiresAt = nil
        usageQueuedExpire = nil
        if gen ~= generation or sgen ~= statsGeneration then return end
        statsGeneration = statsGeneration + 1
        usageCycleActive = false
        usageRequestStartedAt = nil
        if usageActiveHandle ~= nil then usageActiveHandle:abandon() end
        usageActiveHandle = nil
        usageRetryDelay = 0
        scheduleUsageFailure("Timed out waiting for usage data", true, now())
        changed()
      end
      local queuedAt = now()
      usageRequestStartedAt = nil
      usageQueueExpiresAt = nil
      usageQueuedExpire = nil
      local handle = submitHttp("usage", request, complete,
        function()
          return gen == generation and sgen == statsGeneration and not stopped
        end,
        function(startedAt, activeHandle)
          requestStartedAt = startedAt
          usageRequestStartedAt = startedAt
          usageQueueExpiresAt = nil
          usageQueuedExpire = nil
          usageActiveHandle = activeHandle
          activitySeqAtDispatch = streamSnapshotSeq
          providerSeqAtDispatch = providerEventSeq
          activityEpochAtDispatch = activityEpoch
        end,
        {
          queueExpiresAt = queuedAt + REQUEST_TIMEOUT_SECONDS,
          onQueueExpired = expireQueuedUsage,
          onAccepted = function(startedAt, activeHandle)
            if reconcileCycle then
              -- Commit reconciliation state only once the HTTP adapter has
              -- accepted the start (not merely invoked onStart). A rejected
              -- start keeps the pending intent for the retry cycle, while a
              -- synchronous accepted callback still observes this cooldown.
              reconcileCycle = false
              if activityReconcilePending then
                activityReconcilePending = false
                activityReconcileNotBefore = startedAt + pollSeconds()
              end
            end
          end,
        })
      if finished then
        if handle ~= nil then handle:abandon() end
      elseif requestStartedAt == nil then
        if gen ~= generation or sgen ~= statsGeneration or stopped then
          if handle ~= nil then handle:abandon() end
        elseif handle ~= nil then
          usageActiveHandle = handle
          usageQueueExpiresAt = queuedAt + REQUEST_TIMEOUT_SECONDS
          usageQueuedExpire = expireQueuedUsage
        end
      end
    end

    requestNext()
  end

  local function requestStreamOutageDataRefresh()
    if streamOutageRefreshRequested then return end
    streamOutageRefreshRequested = true
    if session == nil then return end
    local current = now()
    if usageCycleActive then
      usageFollowUpPending = true
    elseif nextUsageAt == nil or nextUsageAt > current then
      nextUsageAt = current
    end
    if quotaCycleActive then
      quotaFollowUpPending = true
    elseif nextQuotaAt == nil or nextQuotaAt > current then
      nextQuotaAt = current
    end
  end

  local function scheduleStreamReconnect(reason, resetBackoff)
    markActivityStale(reason)
    streamReconnecting = true
    -- A stream that never delivered a line resets prior failure backoff so
    -- the start deadline and initial retry stay within the combined budget.
    if resetBackoff then streamRetryDelay = 0 end
    streamRetryDelay = nextRetryDelay(streamRetryDelay)
    nextStreamAt = now() + streamRetryDelay
    requestStreamOutageDataRefresh()
    refreshReconnecting()
  end

  local function streamDeadlineState(current)
    local anchor = streamLastLineAt or streamStartedAt
    local silentStart = streamLastLineAt == nil
    local timeout = streamLastLineAt ~= nil and STREAM_LINE_TIMEOUT_SECONDS
      or STREAM_START_TIMEOUT_SECONDS
    local lineStalled = anchor ~= nil and current - anchor > timeout
    local snapshotStalled = streamAwaitingSnapshot and streamSnapshotSince ~= nil
      and current - streamSnapshotSince > STREAM_SNAPSHOT_TIMEOUT_SECONDS
    return lineStalled, snapshotStalled, silentStart
  end

  local function startStream(gen)
    if session == nil then return end
    if type(httpStream) ~= "function" then
      scheduleStreamReconnect("Activity stream unavailable")
      changed()
      return
    end
    if streamActive then return end
    streamAttempt = streamAttempt + 1
    local attempt = streamAttempt
    streamActive = true
    streamStartedAt = now()
    streamLastLineAt = nil
    streamAwaitingSnapshot = true
    streamSnapshotSince = streamStartedAt
    streamEventName = nil
    streamDataLines = {}
    local ended = false
    local request = {
      url = state.base_url .. "/api/usage/stream",
      method = "GET",
      headers = headers("text/event-stream"),
    }

    local function dispatchFrame()
      local eventName = streamEventName
      local payload = table.concat(streamDataLines, "\n")
      streamEventName = nil
      streamDataLines = {}
      if payload == "" then return end
      local decoded = nil
      if type(host.decode) == "function" then
        local ok, result = pcall(host.decode, payload)
        if ok then decoded = result end
      end
      if eventName == "activity" then
        if type(decoded) ~= "table" then return end
        local providers = {}
        for index, value in ipairs(decoded) do
          if type(value) ~= "string" then return end
          providers[index] = value
        end
        local activeSet = {}
        for _, provider in ipairs(providers) do
          if provider ~= "" then activeSet[provider:lower()] = true end
        end
        local kept = {}
        for _, request in ipairs(state.active_requests) do
          local provider = tostring(request.provider or "")
          local normalized = provider:lower()
          -- 0.6.5 getActiveProviders() omits falsy/missing providers, so
          -- unknown/blank rows cannot be proven inactive by this event.
          if provider == "" or normalized == "unknown" or activeSet[normalized] then
            kept[#kept + 1] = request
          end
        end
        providerEventSeq = providerEventSeq + 1
        for normalized in pairs(providerPresentSince) do
          if not activeSet[normalized] then
            providerPresentSince[normalized] = nil
          end
        end
        for normalized in pairs(activeSet) do
          if providerPresentSince[normalized] == nil then
            providerPresentSince[normalized] = providerEventSeq
          end
        end
        state.active_requests = kept
        state.active_providers = providers
        changed()
        return
      end
      if eventName == nil or eventName == "" or eventName == "message" then
        local confirmed = false
        if type(decoded) == "table" and decoded[1] == nil then
          local hasSnapshotFields = decoded.activeRequests ~= nil or decoded.recentRequests ~= nil
          local _, isConfirmed = applyActivitySnapshot(decoded, true)
          if hasSnapshotFields then streamSnapshotSeq = streamSnapshotSeq + 1 end
          confirmed = isConfirmed
        end
        if confirmed then
          streamReconnecting = false
          streamRetryDelay = 0
          streamAwaitingSnapshot = false
          streamSnapshotSince = nil
          streamOutageRefreshRequested = false
          state.last_fetch_at = now()
          refreshReconnecting()
          changed()
        else
          if not streamAwaitingSnapshot or streamSnapshotSince == nil then
            streamAwaitingSnapshot = true
            streamSnapshotSince = now()
          end
          streamReconnecting = true
          markActivityStale("Activity snapshot incomplete")
          changed()
        end
      end
    end

    local onLine = function(line)
      if ended or gen ~= generation or attempt ~= streamAttempt then return end
      if type(line) ~= "string" then return end
      local current = now()
      local lineStalled, snapshotStalled, silentStart = streamDeadlineState(current)
      if lineStalled or snapshotStalled then
        -- A callback after the deadline is stale even before the update tick
        -- runs: never let a late line revive a stalled stream.
        ended = true
        stopStreamHandle()
        local reason = snapshotStalled and "Activity stream snapshot stalled"
          or "Activity stream stalled"
        scheduleStreamReconnect(reason, silentStart)
        changed()
        return
      end
      streamLastLineAt = current
      streamRetryDelay = 0
      -- Avoid pattern matching on stream lines: Luau invokes its interrupt hook
      -- for every scanned character, so a long stats frame can exceed the host
      -- callback CPU budget. The host already trims CR; keep a byte check for
      -- other adapters and tests.
      local clean = line
      if clean:byte(-1) == 13 then clean = clean:sub(1, -2) end
      if clean == "" then
        dispatchFrame()
        return
      end
      if clean:sub(1, 1) == ":" then return end
      local field, value = clean:match("^([^:]+):(.*)$")
      if field == nil then return end
      if value:sub(1, 1) == " " then value = value:sub(2) end
      if field == "event" then
        streamEventName = trim(value)
      elseif field == "data" then
        streamDataLines[#streamDataLines + 1] = value
      end
    end

    local onClose = function(result)
      if ended or gen ~= generation or attempt ~= streamAttempt then return end
      local current = now()
      local lineStalled, snapshotStalled, silentStart = streamDeadlineState(current)
      if lineStalled or snapshotStalled then
        -- A late close (including a stale 401) is a deadline failure, not an
        -- authentication decision from an expired stream attempt.
        ended = true
        stopStreamHandle()
        local reason = snapshotStalled and "Activity stream snapshot stalled"
          or "Activity stream stalled"
        scheduleStreamReconnect(reason, silentStart)
        changed()
        return
      end
      ended = true
      streamAttempt = streamAttempt + 1
      streamHandle = nil
      streamActive = false
      streamStartedAt = nil
      streamLastLineAt = nil
      streamAwaitingSnapshot = false
      streamSnapshotSince = nil
      local code = type(result) == "table" and tonumber(result.status) or nil
      if code == 401 or code == 403 then
        markActivityStale("Session expired")
        notifyUnauthorized(gen, "Session expired")
        return
      end
      scheduleStreamReconnect("Activity stream disconnected")
      changed()
    end
    local ok, result = pcall(httpStream, request, onLine, onClose)
    if (not ok or result == nil or result == false) and not ended then
      ended = true
      streamAttempt = streamAttempt + 1
      streamActive = false
      streamHandle = nil
      streamStartedAt = nil
      streamLastLineAt = nil
      streamAwaitingSnapshot = false
      streamSnapshotSince = nil
      scheduleStreamReconnect("Unable to open activity stream")
      changed()
      return
    end
    if not ended then streamHandle = result end
  end

  function self:setSession(base_url, headersProvider)
    generation = generation + 1
    local gen = generation
    stopStreamHandle()
    invalidateHttpWork()
    if state.base_url ~= base_url then
      state = freshState()
    end
    state.base_url = base_url
    state.active_requests = {}
    state.active_providers = {}
    session = { base_url = base_url, headers = headersProvider }
    lastArrivalAt = nil
    seenPrimed = false
    seenRecentCounts = {}
    seenRecentFeedSize = 0
    seenRecentMaxTimestamp = ""
    seenRecentSaturated = false
    streamReconnecting = false
    streamOutageRefreshRequested = false
    usageFollowUpPending = false
    quotaFollowUpPending = false
    activityReconcileNotBefore = nil
    activityReconcilePending = false
    streamRetryDelay = 0
    usageRetrying = false
    quotasRetrying = false
    usageRetryDelay = 0
    quotaRetryDelay = 0
    usageCycleActive = false
    usageRequestStartedAt = nil
    usageQueueExpiresAt = nil
    usageQueuedExpire = nil
    quotaCycleActive = false
    quotaRequestStartedAt = nil
    refreshReconnecting()
    local current = now()
    nextUsageAt = current + pollSeconds()
    nextQuotaAt = current + pollSeconds()
    nextStreamAt = 0
    startStream(gen)
    fetchStats(gen)
    fetchQuotas(gen)
    changed()
  end

  function self:stop(options)
    generation = generation + 1
    stopStreamHandle()
    invalidateHttpWork()
    streamReconnecting = false
    usageRetrying = false
    quotasRetrying = false
    usageFollowUpPending = false
    quotaFollowUpPending = false
    activityReconcileNotBefore = nil
    activityReconcilePending = false
    usageCycleActive = false
    usageRequestStartedAt = nil
    usageQueueExpiresAt = nil
    usageQueuedExpire = nil
    quotaCycleActive = false
    quotaRequestStartedAt = nil
    session = nil
    nextUsageAt = nil
    nextQuotaAt = nil
    markActivityStale("Data updates stopped")
    if not (type(options) == "table" and options.silent == true) then
      changed()
    end
  end

  function self:reset()
    generation = generation + 1
    stopStreamHandle()
    invalidateHttpWork()
    streamReconnecting = false
    streamOutageRefreshRequested = false
    usageFollowUpPending = false
    quotaFollowUpPending = false
    activityReconcileNotBefore = nil
    activityReconcilePending = false
    streamRetryDelay = 0
    usageRetrying = false
    quotasRetrying = false
    usageRetryDelay = 0
    quotaRetryDelay = 0
    usageCycleActive = false
    usageRequestStartedAt = nil
    usageQueueExpiresAt = nil
    usageQueuedExpire = nil
    quotaCycleActive = false
    quotaRequestStartedAt = nil
    session = nil
    state = freshState()
    lastArrivalAt = nil
    seenPrimed = false
    seenRecentCounts = {}
    seenRecentFeedSize = 0
    seenRecentMaxTimestamp = ""
    seenRecentSaturated = false
    nextUsageAt = nil
    nextQuotaAt = nil
    nextStreamAt = 0
    changed()
  end

  function self:refresh()
    if session == nil then return false end
    generation = generation + 1
    local gen = generation
    stopStreamHandle()
    streamReconnecting = false
    streamOutageRefreshRequested = false
    usageFollowUpPending = false
    quotaFollowUpPending = false
    activityReconcileNotBefore = nil
    activityReconcilePending = false
    streamRetryDelay = 0
    usageRetrying = false
    quotasRetrying = false
    usageRetryDelay = 0
    quotaRetryDelay = 0
    usageCycleActive = false
    usageRequestStartedAt = nil
    usageQueueExpiresAt = nil
    usageQueuedExpire = nil
    quotaCycleActive = false
    quotaRequestStartedAt = nil
    markActivityStale("Refreshing activity")
    local current = now()
    nextUsageAt = current + pollSeconds()
    nextQuotaAt = current + pollSeconds()
    nextStreamAt = 0
    startStream(gen)
    fetchStats(gen)
    fetchQuotas(gen)
    refreshReconnecting()
    changed()
    return true
  end

  function self:refreshQuotas()
    if session == nil then return false end
    quotaCycleActive = false
    quotaRequestStartedAt = nil
    quotasRetrying = false
    quotaRetryDelay = 0
    nextQuotaAt = nil
    fetchQuotas(generation)
    refreshReconnecting()
    changed()
    return true
  end

  function self:onWake()
    if session == nil then return false end
    local current = now()
    local changedAny = false
    local streamRecent = streamActive and streamLastLineAt ~= nil
      and current - streamLastLineAt <= WAKE_RECENT_LINE_SECONDS
    if streamActive and not streamRecent then
      stopStreamHandle()
      markActivityStale("Resuming connection")
      streamReconnecting = true
      streamRetryDelay = 0
      nextStreamAt = current
      changedAny = true
    elseif not streamActive then
      streamRetryDelay = 0
      nextStreamAt = current
      changedAny = true
    end
    if not usageCycleActive then
      usageRetryDelay = 0
      if nextUsageAt == nil or nextUsageAt > current then nextUsageAt = current end
      changedAny = true
    end
    if not quotaCycleActive then
      quotaRetryDelay = 0
      if nextQuotaAt == nil or nextQuotaAt > current then nextQuotaAt = current end
      changedAny = true
    end
    refreshReconnecting()
    if changedAny then changed() end
    return changedAny
  end

  function self:update()
    local current = now()
    pruneHttpItems(current)
    if session == nil then return end
    if lastArrivalAt ~= nil and current - lastArrivalAt >= busyHoldSeconds() then
      lastArrivalAt = nil
      changed()
    end
    if streamActive then
      local lineStalled, snapshotStalled, silentStart = streamDeadlineState(current)
      if lineStalled or snapshotStalled then
        stopStreamHandle()
        local reason = snapshotStalled and "Activity stream snapshot stalled"
          or "Activity stream stalled"
        scheduleStreamReconnect(reason, silentStart)
        changed()
      end
    end
    if usageCycleActive then
      if usageRequestStartedAt ~= nil
        and current - usageRequestStartedAt > REQUEST_TIMEOUT_SECONDS then
        statsGeneration = statsGeneration + 1
        usageCycleActive = false
        usageRequestStartedAt = nil
        usageQueueExpiresAt = nil
        usageQueuedExpire = nil
        if usageActiveHandle ~= nil then usageActiveHandle:abandon() end
        usageActiveHandle = nil
        -- The request watchdog already waited 35 s; retry with the initial
        -- short delay so timeout recovery does not add a capped backoff on top.
        usageRetryDelay = 0
        scheduleUsageFailure("Timed out waiting for usage data", true, current)
        changed()
      elseif usageRequestStartedAt == nil and usageQueueExpiresAt ~= nil
        and current > usageQueueExpiresAt then
        if type(usageQueuedExpire) == "function" then
          pcall(usageQueuedExpire)
        else
          if usageActiveHandle ~= nil then usageActiveHandle:abandon() end
          usageActiveHandle = nil
          usageQueueExpiresAt = nil
          usageQueuedExpire = nil
          statsGeneration = statsGeneration + 1
          usageCycleActive = false
          usageRetryDelay = 0
          scheduleUsageFailure("Timed out waiting for usage data", true, current)
          changed()
        end
      end
    end
    if quotaCycleActive then
      local expired = {}
      for handle, entry in pairs(quotaCycleHandles) do
        local deadlineStart = type(entry) == "table"
          and (entry.startedAt or entry.queuedAt) or entry
        if type(deadlineStart) == "number"
          and current - deadlineStart > REQUEST_TIMEOUT_SECONDS then
          expired[#expired + 1] = {
            handle = handle,
            onTimeout = type(entry) == "table" and entry.onTimeout or nil,
          }
        end
      end
      for _, item in ipairs(expired) do
        if quotaCycleHandles[item.handle] ~= nil then
          quotaCycleHandles[item.handle] = nil
          item.handle.abandon()
          if type(item.onTimeout) == "function" then
            pcall(item.onTimeout, "Timed out waiting for quota data")
          else
            quotaGeneration = quotaGeneration + 1
            quotaCycleActive = false
            quotaActiveHandle = nil
            clearQuotaHandles()
            scheduleQuotasFailure("Timed out waiting for quota data", current)
            changed()
            break
          end
        end
      end
      updateQuotaWatchdogStart()
    end
    if not streamActive and nextStreamAt > 0 and current >= nextStreamAt then
      nextStreamAt = 0
      startStream(generation)
    end
    if not usageCycleActive and nextUsageAt ~= nil and current >= nextUsageAt then
      nextUsageAt = nil
      fetchStats(generation)
    end
    if not quotaCycleActive and nextQuotaAt ~= nil and current >= nextQuotaAt then
      nextQuotaAt = nil
      fetchQuotas(generation)
    end
  end

  function self:setOnChange(callback)
    onChange = callback
  end

  function self:setOnUnauthorized(callback)
    onUnauthorized = callback
  end

  return self
end

M.PERIODS = PERIODS
M.STREAM_RECONNECT_SECONDS = STREAM_RECONNECT_SECONDS
M.HEARTBEAT_SECONDS = HEARTBEAT_SECONDS
M.STREAM_LINE_TIMEOUT_SECONDS = STREAM_LINE_TIMEOUT_SECONDS
M.STREAM_START_TIMEOUT_SECONDS = STREAM_START_TIMEOUT_SECONDS
M.STREAM_SNAPSHOT_TIMEOUT_SECONDS = STREAM_SNAPSHOT_TIMEOUT_SECONDS
M.REQUEST_TIMEOUT_SECONDS = REQUEST_TIMEOUT_SECONDS
M.RETRY_INITIAL_SECONDS = RETRY_INITIAL_SECONDS
M.RETRY_MAX_SECONDS = RETRY_MAX_SECONDS
return M
