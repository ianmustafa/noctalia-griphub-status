local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./observer_format.luau"] = function() return dofile("observer_format.luau") end

local translations = {
  ["status.unconfigured"] = "Setup needed",
  ["status.connecting"] = "Connecting…",
  ["status.connected"] = "Connected",
  ["status.connection_error"] = "Connection problem",
  ["status.storage_error"] = "Storage unavailable",
  ["status.authentication_required"] = "Login needed",
  ["status.unavailable"] = "Unavailable",
  ["status.no_requests"] = "No requests yet",
  ["status.working"] = "Working…",
  ["status.request_in_flight"] = "Request in flight",
  ["tooltip.unconfigured"] = "Configure 9Router Observer",
  ["tooltip.connecting"] = "Connecting to 9Router…",
  ["tooltip.connected"] = "Connected to 9Router",
  ["tooltip.connection_error"] = "Cannot reach 9Router",
  ["tooltip.storage_error"] = "Waiting for the system secret store",
  ["tooltip.authentication_required"] = "9Router login needed",
  ["tooltip.details"] = "Details",
  ["tooltip.server"] = "Server",
  ["tooltip.storage"] = "Storage",
  ["tooltip.open_panel"] = "Click to open 9Router Observer",
  ["tooltip.last_model"] = "Last model",
  ["tooltip.provider"] = "Provider",
  ["tooltip.activity"] = "Activity",
  ["tooltip.usage"] = "Usage today",
  ["tooltip.quotas"] = "Quotas",
  ["tooltip.updated"] = "Updated",
  ["panel.title"] = "9Router Observer",
  ["panel.unavailable"] = "Unavailable",
  ["panel.requests_cost"] = "{requests} reqs · {cost}",
  ["panel.active_accounts"] = "{count} active",
  ["panel.no_active_accounts"] = "No active accounts",
  ["status.stale"] = "Stale",
  ["status.reconnecting"] = "Reconnecting…",
  ["tooltip.status"] = "Status",
  ["panel.stale"] = "Stale",
  ["panel.reconnecting"] = "Reconnecting…",
  ["panel.stale_suffix"] = "{value} (stale)",
  ["panel.stale_detail"] = "Stale: {reason}",
}

local state = {}
local watchCallbacks = {}
local commands = {}
local toggles = {}
local opened = {}
local config = { show_model_label = true }

noctalia = {
  tr = function(key)
    local value = translations[key]
    if type(value) == "string" and value ~= "" then return value end
    return key
  end,
  getConfig = function(key) return config[key] end,
  state = {
    get = function(key) return state[key] end,
    watch = function(key, callback)
      if key == "9router-observer.status" then watchCallbacks[#watchCallbacks + 1] = callback end
    end,
    set = function(key, value)
      state[key] = value
      if key == "9router-observer.command" then commands[#commands + 1] = value end
    end,
  },
  togglePanel = function(id) toggles[#toggles + 1] = id end,
  openSettings = function() end,
  runAsync = function(argv) opened[#opened + 1] = argv end,
}

local capture = {}
barWidget = {
  setGlyph = function(value) capture.glyph = value end,
  setGlyphColor = function(value) capture.glyphColor = value end,
  setText = function(value) capture.text = value end,
  setColor = function(value) capture.color = value end,
  setTooltip = function(value) capture.tooltip = value end,
}

dofile("widget.luau")

local function apply(nextState)
  for _, callback in ipairs(watchCallbacks) do callback(nextState) end
  return capture
end

local function tooltipText()
  local parts = {}
  for _, row in ipairs(capture.tooltip or {}) do
    parts[#parts + 1] = tostring(row[1]) .. ": " .. tostring(row[2])
  end
  return table.concat(parts, "\n")
end

-- 1. Connected idle shows the short last model and honest unavailable tooltip data.
local idle = apply({
  status = "connected",
  base_url = "http://localhost:20128",
  busy = false,
  display_model = "",
  last_model = "antigravity/claude-sonnet",
  last_provider = "antigravity",
  activity_available = true,
  last_fetch_at = 1767000000,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
  quotas = {},
  active_requests = {},
  recent_requests = {},
})
assertEqual(idle.glyph, "route", "idle glyph")
assertEqual(idle.text, "last: claude-sonnet", "bar shows short last model")
assertEqual(idle.color, "on_surface", "idle text color")
local idleTip = tooltipText()
assertTrue(contains(idleTip, "Last model: antigravity/claude-sonnet"), "tooltip keeps full model")
assertTrue(contains(idleTip, "Provider: antigravity"), "tooltip shows provider")
assertTrue(contains(idleTip, "Updated: "), "tooltip shows update time")
assertTrue(contains(idleTip, "Usage today: Unavailable"), "unfetched usage says unavailable")
assertTrue(contains(idleTip, "Quotas: Unavailable"), "unfetched quotas say unavailable")
assertTrue(not contains(idleTip, "$0.00"), "unfetched usage never shows zero cost")

-- 2. Live active request lights up the pill and prefers the active model.
local busy = apply({
  status = "connected",
  base_url = "http://localhost:20128",
  busy = true,
  display_model = "openai/gpt-5",
  last_model = "anthropic/claude",
  last_provider = "openai",
  activity_available = true,
  show_model_label = true,
  period_totals = {
    today = { requests = 12, cost = 0.5, prompt_tokens = 100, completion_tokens = 40, cached_tokens = 10 },
  },
  quotas_available = true,
  quotas = { { id = "a" }, { id = "b" } },
  active_requests = { { model = "openai/gpt-5", provider = "openai_", count = 1 } },
  recent_requests = {},
})
assertEqual(busy.glyph, "bolt", "busy glyph")
assertEqual(busy.glyphColor, "primary", "busy glyph accent")
assertEqual(busy.text, "gpt-5", "busy bar shows active model")
assertEqual(busy.color, "primary", "busy text accent")
local busyTip = tooltipText()
assertTrue(contains(busyTip, "Request in flight"), "tooltip announces active request")
assertTrue(contains(busyTip, "12 reqs · $0.500"), "tooltip shows fetched usage")
assertTrue(contains(busyTip, "2 active"), "tooltip shows fetched quota accounts")

-- 3. show_model_label=false hides bar text but keeps glyph and full tooltip.
config.show_model_label = false
local glyphOnly = apply({
  status = "connected",
  base_url = "http://localhost:20128",
  busy = false,
  last_model = "agent/model-x",
  activity_available = true,
  show_model_label = false,
  period_totals = {},
  quotas_available = false,
})
assertEqual(glyphOnly.text, "", "model label setting hides bar text")
assertEqual(glyphOnly.glyph, "route", "glyph remains visible")
assertTrue(contains(tooltipText(), "model-x"), "tooltip keeps model when label hidden")
config.show_model_label = true

-- 4. Never-fetched activity is unavailable, not confused with no requests.
local unavailable = apply({
  status = "connected",
  base_url = "http://localhost:20128",
  busy = false,
  last_model = "",
  activity_available = false,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
})
assertEqual(unavailable.text, "Unavailable", "never-fetched activity is unavailable")
local noRequests = apply({
  status = "connected",
  base_url = "http://localhost:20128",
  busy = false,
  last_model = "",
  activity_available = true,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
})
assertEqual(noRequests.text, "No requests yet", "fetched empty activity says no requests")

-- 5. Authentication and connection states remain compact and distinct.
local setup = apply({ status = "unconfigured", reason = "Enter a password to connect", base_url = "http://localhost:20128" })
assertEqual(setup.text, "Setup needed", "setup state text")
assertEqual(setup.glyph, "route", "setup glyph")
assertTrue(contains(tooltipText(), "Enter a password to connect"), "setup reason in tooltip")
local login = apply({ status = "authentication_required", reason = "Password rejected", base_url = "http://localhost:20128" })
assertEqual(login.text, "Login needed", "login state text")
assertEqual(login.glyph, "lock", "login glyph")
assertEqual(login.glyphColor, "error", "login accent")
local offline = apply({ status = "connection_error", reason = "Unable to reach 9Router", base_url = "http://localhost:20128" })
assertEqual(offline.text, "Connection problem", "connection problem text")
assertEqual(offline.glyph, "cloud-off", "connection problem glyph")
local connecting = apply({ status = "connecting", reason = "Signing in", base_url = "http://localhost:20128" })
assertEqual(connecting.text, "Connecting…", "connecting text")
assertEqual(connecting.glyph, "refresh", "connecting glyph")
local storageError = apply({
  status = "storage_error",
  reason = "Waiting for the system secret store",
  storage_warning = "Could not read the remembered password from the system secret store",
  base_url = "http://localhost:20128",
})
assertEqual(storageError.text, "Storage unavailable", "storage error text is not fresh setup")
assertEqual(storageError.glyph, "key", "storage error glyph")
assertEqual(storageError.glyphColor, "error", "storage error accent")
local storageErrorTip = tooltipText()
assertTrue(contains(storageErrorTip, "Waiting for the system secret store"), "storage error reason in tooltip")
assertTrue(contains(storageErrorTip, "Could not read the remembered password"), "storage warning in tooltip")
assertTrue(not contains(storageErrorTip, "Setup needed"), "storage error tooltip does not ask for fresh setup")

-- 6. Monitor-derived gestures: left panel, right dashboard, middle refresh.
apply({ status = "connected", base_url = "https://vps.example:20128", busy = false, last_model = "m" })
onClick()
assertEqual(toggles[1], "ianmustafa/9router-observer:panel", "left click toggles Observer panel")
config.close_on_outside_click = true
onClick()
assertEqual(toggles[2], "ianmustafa/9router-observer:dismissible-panel", "opt-in selects dismissible panel")
config.close_on_outside_click = false
onClick()
assertEqual(toggles[3], "ianmustafa/9router-observer:panel", "disabling restores normal panel")
config.popup_size = "compact"
onClick()
assertEqual(toggles[4], "ianmustafa/9router-observer:compact-panel", "compact selects the smaller popup")
config.close_on_outside_click = true
onClick()
assertEqual(toggles[5], "ianmustafa/9router-observer:compact-dismissible-panel", "compact supports outside-click dismissal")
config.popup_size = "roomy"
onClick()
assertEqual(toggles[6], "ianmustafa/9router-observer:dismissible-panel", "roomy keeps the original dismissible entry")
onRightClick()
assertEqual(opened[1][1], "xdg-open", "right click opens dashboard with xdg-open")
assertEqual(opened[1][2], "https://vps.example:20128/dashboard/usage", "dashboard URL uses configured server")
onMiddleClick()
assertEqual(commands[#commands].action, "refresh", "middle click triggers refresh")

-- 7. Stale last-known data is marked stale without showing stale activity as live.
local stale = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = true,
  display_model = "claude-sonnet",
  last_model = "antigravity/claude-sonnet",
  last_provider = "antigravity",
  activity_available = true,
  activity_freshness = "stale",
  activity_reason = "Activity stream stalled",
  show_model_label = true,
  period_totals = {
    today = { requests = 12, cost = 0.5, prompt_tokens = 100, completion_tokens = 40, cached_tokens = 10 },
  },
  usage_freshness = "stale",
  usage_reason = "Timed out waiting for usage data",
  quotas_available = true,
  quotas_freshness = "stale",
  quotas = { { id = "a" } },
  quotas_reason = "Some quota accounts could not be refreshed",
  reconnecting = true,
  active_requests = {},
  recent_requests = {},
})
assertEqual(stale.glyph, "cloud-off", "stale/reconnecting activity glyph is not live")
assertEqual(stale.color, "on_surface_variant", "stale bar text is muted")
assertEqual(stale.text, "Reconnecting…", "reconnecting bar shows compact indicator instead of last model")
local staleTip = tooltipText()
assertTrue(contains(staleTip, "Last model: antigravity/claude-sonnet"), "tooltip keeps genuine last model during outage")
assertTrue(contains(staleTip, "Reconnecting…"), "tooltip shows reconnecting status")
assertTrue(contains(staleTip, "Stale: Activity stream stalled"), "tooltip shows activity stale reason")
assertTrue(contains(staleTip, "12 reqs · $0.500 (stale)"), "stale usage marked stale")
assertTrue(contains(staleTip, "1 active (stale)"), "stale quotas marked stale")
assertTrue(not contains(staleTip, "Request in flight"), "stale tooltip does not show live busy")

local reconnectingFresh = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = true,
  display_model = "openai/gpt-5",
  last_model = "openai/gpt-5",
  last_provider = "openai",
  active_requests = { { model = "openai/gpt-5", provider = "openai", count = 1 } },
  recent_requests = {},
  activity_available = true,
  activity_freshness = "fresh",
  activity_reconnecting = true,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
  reconnecting = true,
})
assertEqual(reconnectingFresh.glyph, "cloud-off", "reconnecting remote keeps offline glyph")
assertEqual(reconnectingFresh.glyphColor, "on_surface_variant", "reconnecting glyph is muted")
assertEqual(reconnectingFresh.color, "on_surface_variant", "reconnecting remote text is muted")
assertEqual(reconnectingFresh.text, "Reconnecting…", "reconnecting remote shows compact indicator even before activity goes stale")
local reconnectingFreshTip = tooltipText()
assertTrue(contains(reconnectingFreshTip, "Status: Reconnecting…"), "reconnecting tooltip reports status")
assertTrue(contains(reconnectingFreshTip, "Last model: openai/gpt-5"), "reconnecting tooltip keeps last model")
assertTrue(not contains(reconnectingFreshTip, "Request in flight"),
  "reconnecting tooltip does not present busy activity as live")

-- Masked REST fallback active display_model must not replace genuine last_model.
local maskedFallback = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = true,
  display_model = "fallback-active-model",
  last_model = "vendor/genuine-last-model",
  last_provider = "vendor",
  active_requests = { { model = "fallback-active-model", provider = "vendor", count = 1 } },
  recent_requests = {},
  activity_available = true,
  activity_freshness = "fresh",
  activity_reconnecting = true,
  reconnecting = true,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
})
assertEqual(maskedFallback.text, "Reconnecting…", "masked fallback keeps compact outage label")
local maskedFallbackTip = tooltipText()
assertTrue(contains(maskedFallbackTip, "Last model: vendor/genuine-last-model"),
  "masked tooltip uses genuine last model")
assertTrue(not contains(maskedFallbackTip, "fallback-active-model"),
  "masked tooltip does not leak fallback display model")

-- 8b. Quota/usage retries on a healthy stream keep live activity visible.
local quotaOnlyRetry = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = true,
  display_model = "openai/gpt-5",
  last_model = "openai/gpt-5",
  last_provider = "openai",
  active_requests = { { model = "openai/gpt-5", provider = "openai", count = 1 } },
  recent_requests = {},
  activity_available = true,
  activity_freshness = "fresh",
  activity_reconnecting = false,
  usage_freshness = "stale",
  usage_reason = "Unable to reach 9Router",
  quotas_available = true,
  quotas_freshness = "stale",
  quotas_reason = "Unable to reach 9Router",
  quotas = { { id = "a" } },
  reconnecting = true,
  show_model_label = true,
  period_totals = {},
})
assertEqual(quotaOnlyRetry.glyph, "bolt", "healthy stream active keeps live glyph")
assertEqual(quotaOnlyRetry.glyphColor, "primary", "healthy stream active keeps accent")
assertEqual(quotaOnlyRetry.text, "gpt-5", "healthy stream active shows active model")
assertEqual(quotaOnlyRetry.color, "primary", "healthy stream active keeps primary color")
local quotaOnlyTip = tooltipText()
assertTrue(contains(quotaOnlyTip, "Request in flight"), "healthy stream keeps live activity tooltip")
assertTrue(contains(quotaOnlyTip, "Status: Reconnecting…"), "global retry status remains in tooltip")
assertTrue(contains(quotaOnlyTip, "1 active (stale)"), "stale quota detail remains in tooltip")

-- 8c. Idle healthy stream still uses the compact global outage label on retry.
local quotaOnlyIdle = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = false,
  last_model = "openai/gpt-5",
  activity_available = true,
  activity_freshness = "fresh",
  activity_reconnecting = false,
  reconnecting = true,
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
})
assertEqual(quotaOnlyIdle.glyph, "cloud-off", "global retry keeps compact offline glyph")
assertEqual(quotaOnlyIdle.text, "Reconnecting…", "global retry keeps compact outage label when idle")
assertEqual(quotaOnlyIdle.color, "on_surface_variant", "global retry label stays muted")

local staleNoReconnect = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = false,
  last_model = "antigravity/claude-sonnet",
  activity_available = true,
  activity_freshness = "stale",
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
  reconnecting = false,
})
assertEqual(staleNoReconnect.glyph, "cloud-off", "stale-with-model glyph")
assertEqual(staleNoReconnect.color, "on_surface_variant", "stale-with-model text is muted")
assertEqual(staleNoReconnect.text, "Stale", "stale-with-model bar shows compact stale indicator instead of last model")
assertTrue(contains(tooltipText(), "Last model: antigravity/claude-sonnet"), "stale tooltip keeps last model")

local recovered = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = false,
  last_model = "antigravity/claude-sonnet",
  activity_available = true,
  activity_freshness = "fresh",
  show_model_label = true,
  period_totals = {},
  quotas_available = false,
  reconnecting = false,
})
assertEqual(recovered.glyph, "route", "recovered bar restores live glyph")
assertEqual(recovered.color, "on_surface", "recovered bar restores normal text color")
assertEqual(recovered.text, "last: claude-sonnet", "recovered bar restores last model label")

local staleNoModel = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = false,
  last_model = "",
  activity_available = true,
  activity_freshness = "stale",
  show_model_label = true,
  reconnecting = false,
  period_totals = {},
  quotas_available = false,
})
assertEqual(staleNoModel.text, "Stale", "stale no-model bar shows compact stale text")
assertEqual(staleNoModel.glyph, "cloud-off", "stale no-model glyph")

local reconnectingNoModel = apply({
  status = "connected",
  base_url = "https://vps.example:20128",
  busy = false,
  last_model = "",
  activity_available = false,
  activity_freshness = "unavailable",
  show_model_label = true,
  reconnecting = true,
  period_totals = {},
  quotas_available = false,
})
assertEqual(reconnectingNoModel.text, "Reconnecting…", "reconnecting no-data bar shows compact reconnecting text")
assertEqual(reconnectingNoModel.glyph, "cloud-off", "reconnecting glyph")

print("observer widget tests passed")
