-- Live activity, usage and quota data for 9Router Observer.
-- Keeps REST snapshot fetching, quota polling and SSE stream handling in one
-- service-side controller so the widget and panel only read published state.

local M = {}

local PERIODS = { "today", "24h", "7d", "30d", "60d" }
local DEFAULT_REFRESH_SECONDS = 5
local DEFAULT_BUSY_HOLD_SECONDS = 12
local MIN_POLL_SECONDS = 6
local STREAM_RECONNECT_SECONDS = 3
local MAX_ACTIVE = 10
local MAX_RECENT = 15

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

local function deepCopy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, nested in pairs(value) do result[key] = deepCopy(nested) end
  return result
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
    period_totals = {},
    models_usage = {},
    quotas = {},
    quotas_available = false,
    quota_fetched_at = nil,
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

local function normRecent(items)
  local out = {}
  if type(items) ~= "table" then return out end
  local count = math.min(#items, MAX_RECENT)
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
  local nextStreamAt = 0
  local nextPollAt = nil
  local lastArrivalAt = nil
  local seenPrimed = false
  local lastSeenKey = ""
  local streamHasSnapshot = false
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

  local function stopStreamHandle()
    if streamHandle ~= nil then
      if type(streamHandle) == "table" and type(streamHandle.stop) == "function" then
        pcall(streamHandle.stop)
      elseif type(streamHandle) == "function" then
        pcall(streamHandle)
      end
      streamHandle = nil
    end
    streamActive = false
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
      active_requests = deepCopy(state.active_requests),
      recent_requests = deepCopy(state.recent_requests),
      active_providers = deepCopy(state.active_providers),
      activity_available = state.activity_available,
      period_totals = deepCopy(state.period_totals),
      models_usage = deepCopy(state.models_usage),
      quotas = deepCopy(state.quotas),
      quotas_available = state.quotas_available,
      quota_fetched_at = state.quota_fetched_at,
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

  local function notifyUnauthorized(gen, reason)
    if session == nil then return end
    if type(onUnauthorized) == "function" then
      pcall(onUnauthorized, reason or "Session expired")
    end
    if gen == generation then
      generation = generation + 1
      statsGeneration = statsGeneration + 1
      quotaGeneration = quotaGeneration + 1
      streamAttempt = streamAttempt + 1
      stopStreamHandle()
      session = nil
      state.active_requests = {}
      state.active_providers = {}
      nextStreamAt = 0
      nextPollAt = nil
      changed()
    end
  end

  local function applyActivitySnapshot(data, fromStream)
    if type(data) ~= "table" then return false end
    local applied = false
    if type(data.activeRequests) == "table" then
      state.active_requests = normActive(data.activeRequests)
      applied = true
    end
    if type(data.recentRequests) == "table" then
      state.recent_requests = normRecent(data.recentRequests)
      applied = true
      local top = state.recent_requests[1]
      if top ~= nil then
        if top.model ~= "" then state.last_model = top.model end
        if top.provider ~= "" then state.last_provider = top.provider end
        if top.timestamp ~= "" then state.last_timestamp = top.timestamp end
        local topKey = tostring(top.timestamp or "") .. "|" .. tostring(top.model or "")
        if fromStream then
          if topKey ~= "" and topKey ~= lastSeenKey then
            lastSeenKey = topKey
            if seenPrimed then lastArrivalAt = now() end
          end
          if not seenPrimed then
            seenPrimed = true
            lastArrivalAt = nil
          end
        end
      elseif fromStream and not seenPrimed then
        seenPrimed = true
      end
    end
    if applied then
      state.activity_available = true
    end
    return applied
  end

  local function fetchQuotas(gen)
    quotaGeneration = quotaGeneration + 1
    local qgen = quotaGeneration
    if type(http) ~= "function" then return end
    local request = {
      url = state.base_url .. "/api/providers",
      method = "GET",
      headers = headers("application/json"),
    }
    local finished = false
    local function complete(response)
      if finished then return end
      finished = true
      if gen ~= generation or qgen ~= quotaGeneration then return end
      local code = responseCode(response)
      if code == 401 or code == 403 then
        notifyUnauthorized(gen, "Session expired")
        return
      end
      if responseStatus(response) == nil then return end
      local decoded = decodeBody(response)
      if type(decoded) ~= "table" or type(decoded.connections) ~= "table" then return end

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

      if #work == 0 then
        state.quotas = {}
        state.quotas_available = true
        state.quota_fetched_at = now()
        changed()
        return
      end

      local results = {}
      local cursor = 0
      local function fetchNext()
        if gen ~= generation or qgen ~= quotaGeneration then return end
        cursor = cursor + 1
        local item = work[cursor]
        if item == nil then
          table.sort(results, function(left, right)
            if left.prov_order ~= right.prov_order then return left.prov_order < right.prov_order end
            return left.order < right.order
          end)
          state.quotas = results
          state.quotas_available = true
          state.quota_fetched_at = now()
          changed()
          return
        end
        local connection = item.connection
        local id = tostring(connection.id)
        local quotaRequest = {
          url = state.base_url .. "/api/usage/" .. urlEncodePathSegment(id),
          method = "GET",
          headers = headers("application/json"),
        }
        local entry = {
          id = id,
          provider = item.provider,
          name = tostring(connection.name or connection.email or connection.displayName or item.provider),
          plan = "",
          available = false,
          order = item.order,
          prov_order = item.prov_order,
          quotas = {},
        }
        local delivered = false
        local function quotaComplete(quotaResponse)
          if delivered then return end
          delivered = true
          if gen ~= generation or qgen ~= quotaGeneration then return end
          if responseStatus(quotaResponse) ~= nil then
            local quotaData = decodeBody(quotaResponse)
            if type(quotaData) == "table" then
              entry.plan = tostring(quotaData.plan or "")
              if type(quotaData.quotas) == "table" then
                entry.available = true
                entry.quotas = normalizeProviderQuotas(item.provider, quotaData.quotas)
              end
            end
          end
          results[#results + 1] = entry
          fetchNext()
        end
        local quotaOk, quotaAccepted = pcall(http, quotaRequest, quotaComplete)
        if not quotaOk or quotaAccepted == false then
          quotaComplete({ ok = false, status = 0 })
        end
      end
      fetchNext()
    end
    local ok, accepted = pcall(http, request, complete)
    if not ok or accepted == false then complete({ ok = false, status = 0 }) end
  end

  local function fetchStats(gen)
    statsGeneration = statsGeneration + 1
    local sgen = statsGeneration
    if type(http) ~= "function" then return end
    local index = 1
    local stopped = false

    local function requestNext()
      if stopped or gen ~= generation or sgen ~= statsGeneration then return end
      if index > #PERIODS then return end
      local period = PERIODS[index]
      index = index + 1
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
        local code = responseCode(response)
        if code == 401 or code == 403 then
          stopped = true
          notifyUnauthorized(gen, "Session expired")
          return
        end
        local status = responseStatus(response)
        if status == nil then
          stopped = true
          return
        end
        local decoded = decodeBody(response)
        local totals = normTotals(decoded)
        if totals ~= nil then
          state.period_totals[period] = totals
          state.models_usage[period] = normModels(decoded.byModel)
          state.last_fetch_at = now()
          if not streamHasSnapshot and type(decoded) == "table" then
            applyActivitySnapshot(decoded, false)
          end
          changed()
        end
        requestNext()
      end
      local ok, accepted = pcall(http, request, complete)
      if not ok or accepted == false then complete({ ok = false, status = 0 }) end
    end

    requestNext()
  end

  local function startStream(gen)
    if session == nil or type(httpStream) ~= "function" then return end
    if streamActive then return end
    streamAttempt = streamAttempt + 1
    local attempt = streamAttempt
    streamActive = true
    streamEventName = nil
    streamDataLines = {}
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
        state.active_providers = providers
        changed()
        return
      end
      if eventName == nil or eventName == "" or eventName == "message" then
        if type(decoded) ~= "table" or decoded[1] ~= nil then return end
        if applyActivitySnapshot(decoded, true) then
          streamHasSnapshot = true
          state.last_fetch_at = now()
          changed()
        end
      end
    end

    local onLine = function(line)
      if gen ~= generation or attempt ~= streamAttempt then return end
      if type(line) ~= "string" then return end
      local clean = line:gsub("\r$", "")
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
      if gen ~= generation or attempt ~= streamAttempt then return end
      streamHandle = nil
      streamActive = false
      state.active_requests = {}
      local code = type(result) == "table" and tonumber(result.status) or nil
      if code == 401 or code == 403 then
        notifyUnauthorized(gen, "Session expired")
        return
      end
      nextStreamAt = now() + STREAM_RECONNECT_SECONDS
      changed()
    end
    local ok, result = pcall(httpStream, request, onLine, onClose)
    if not ok or result == nil or result == false then
      streamActive = false
      streamHandle = nil
      nextStreamAt = now() + STREAM_RECONNECT_SECONDS
      return
    end
    streamHandle = result
  end

  function self:setSession(base_url, headersProvider)
    generation = generation + 1
    local gen = generation
    stopStreamHandle()
    if state.base_url ~= base_url then
      state = freshState()
    end
    state.base_url = base_url
    state.active_requests = {}
    state.active_providers = {}
    session = { base_url = base_url, headers = headersProvider }
    streamHasSnapshot = false
    lastArrivalAt = nil
    seenPrimed = false
    lastSeenKey = ""
    nextPollAt = now() + math.max(MIN_POLL_SECONDS, refreshSeconds() * 6)
    nextStreamAt = 0
    startStream(gen)
    fetchStats(gen)
    fetchQuotas(gen)
    changed()
  end

  function self:stop()
    generation = generation + 1
    stopStreamHandle()
    session = nil
    state.active_requests = {}
    state.active_providers = {}
    changed()
  end

  function self:reset()
    generation = generation + 1
    stopStreamHandle()
    session = nil
    state = freshState()
    lastArrivalAt = nil
    seenPrimed = false
    lastSeenKey = ""
    nextPollAt = nil
    nextStreamAt = 0
    changed()
  end

  function self:refresh()
    if session == nil then return false end
    generation = generation + 1
    local gen = generation
    stopStreamHandle()
    state.active_requests = {}
    nextStreamAt = 0
    startStream(gen)
    fetchStats(gen)
    fetchQuotas(gen)
    changed()
    return true
  end

  function self:refreshQuotas()
    if session == nil then return false end
    fetchQuotas(generation)
    return true
  end

  function self:update()
    if session == nil then return end
    local current = now()
    if lastArrivalAt ~= nil and current - lastArrivalAt >= busyHoldSeconds() then
      lastArrivalAt = nil
      changed()
    end
    if not streamActive and nextStreamAt > 0 and current >= nextStreamAt then
      startStream(generation)
    end
    if nextPollAt ~= nil and current >= nextPollAt then
      nextPollAt = current + math.max(MIN_POLL_SECONDS, refreshSeconds() * 6)
      fetchStats(generation)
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
return M
