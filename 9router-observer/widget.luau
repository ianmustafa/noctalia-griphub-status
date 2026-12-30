--!nonstrict
-- 9Router Observer bar widget: compact authentication and live activity pill,
-- with last model and usage/quota tooltip details.

local Format = require("./observer_format.luau")
local STATUS_KEY = "9router-observer.status"
local DEFAULT_BASE_URL = "http://localhost:20128"

if type(noctalia.setUpdateInterval) == "function" then
  noctalia.setUpdateInterval(1000)
end

local currentStatus = {
  status = "connecting",
  reason = nil,
  base_url = "",
  auth_mode = "password",
  storage_warning = nil,
  show_model_label = true,
  activity_reconnecting = false,
}

local function tr(key, params)
  local value = noctalia.tr(key, params)
  if type(value) == "string" and value ~= "" then
    if type(params) == "table" then
      value = value:gsub("{(%w+)}", function(name)
        local replacement = params[name]
        if replacement == nil then return "{" .. name .. "}" end
        return tostring(replacement)
      end)
    end
    return value
  end
  return key
end

local function statusTitle(status)
  local key = "status." .. tostring(status or "connecting")
  local text = tr(key)
  if text == key then return tr("panel.unknown") end
  return text
end

local function stateStyle(status)
  if status == "connected" then
    return "route", "primary", "on_surface"
  elseif status == "authentication_required" then
    return "lock", "error", "error"
  elseif status == "connection_error" then
    return "cloud-off", "error", "on_surface_variant"
  elseif status == "storage_error" then
    return "key", "error", "on_surface_variant"
  elseif status == "unconfigured" then
    return "route", "on_surface_variant", "on_surface_variant"
  end
  return "refresh", "on_surface_variant", "on_surface_variant"
end

local function freshnessOf(available, explicit)
  if explicit == "fresh" or explicit == "stale" or explicit == "unavailable" or explicit == "reconnecting" then
    return explicit
  end
  if available == true then return "fresh" end
  return "unavailable"
end

local function apply(status)
  if type(status) == "table" then currentStatus = status end
  local overall = tostring(currentStatus.status or "connecting")
  local showLabel = currentStatus.show_model_label
  if showLabel == nil then
    showLabel = noctalia.getConfig("show_model_label") ~= false
  end

  local glyph, glyphColor, textColor = stateStyle(overall)
  local text = statusTitle(overall)
  local rawModel = ""
  local busy = false
  local activityFreshness = freshnessOf(currentStatus.activity_available, currentStatus.activity_freshness)
  local usageFreshness = currentStatus.usage_freshness
  local quotasFreshness = currentStatus.quotas_freshness
  local reconnecting = currentStatus.reconnecting == true
  local activityReconnecting = currentStatus.activity_reconnecting == true
    or activityFreshness == "reconnecting"
  local notLive = activityReconnecting
    or activityFreshness == "stale"
    or activityFreshness == "unavailable"

  if overall == "connected" then
    busy = currentStatus.busy == true and not notLive
    local preferredModel = currentStatus.display_model
    if notLive then preferredModel = currentStatus.last_model end
    if type(preferredModel) == "string" and preferredModel ~= "" then
      rawModel = preferredModel
    elseif type(currentStatus.last_model) == "string" and currentStatus.last_model ~= "" then
      rawModel = currentStatus.last_model
    end
    local shortModel = Format.short_model(rawModel)
    if busy then
      glyph, glyphColor, textColor = "bolt", "primary", "primary"
      text = shortModel ~= "" and shortModel or tr("status.working")
    elseif reconnecting or activityReconnecting then
      glyph, glyphColor, textColor = "cloud-off", "on_surface_variant", "on_surface_variant"
      text = tr("status.reconnecting")
    elseif activityFreshness == "stale" then
      glyph, glyphColor, textColor = "cloud-off", "on_surface_variant", "on_surface_variant"
      text = tr("status.stale")
    elseif activityFreshness == "unavailable" then
      glyph, glyphColor, textColor = "cloud-off", "on_surface_variant", "on_surface_variant"
      text = tr("status.unavailable")
    else
      glyph, glyphColor, textColor = "route", "primary", "on_surface"
      if shortModel ~= "" then
        text = "last: " .. shortModel
      else
        text = tr("status.no_requests")
      end
    end
  end

  barWidget.setGlyph(glyph)
  barWidget.setGlyphColor(glyphColor)
  if showLabel == false then
    barWidget.setText("")
  else
    barWidget.setText(text)
    barWidget.setColor(textColor)
  end

  local rows = {
    { tr("panel.title"), statusTitle(overall) },
  }
  local function addRow(label, value)
    if value ~= nil and value ~= "" then rows[#rows + 1] = { label, tostring(value) } end
  end

  if type(currentStatus.reason) == "string" and currentStatus.reason ~= "" then
    addRow(tr("tooltip.details"), currentStatus.reason)
  elseif overall ~= "connected" then
    local tooltipKey = "tooltip." .. overall
    local tooltipText = tr(tooltipKey)
    if tooltipText ~= tooltipKey then addRow(tr("tooltip.details"), tooltipText) end
  end

  if overall == "connected" then
    if reconnecting or activityReconnecting then
      addRow(tr("tooltip.status"), tr("panel.reconnecting"))
    end
    if busy then addRow(tr("tooltip.activity"), tr("status.request_in_flight")) end
    if rawModel ~= "" then addRow(tr("tooltip.last_model"), rawModel) end
    if currentStatus.last_provider and currentStatus.last_provider ~= "" then
      addRow(tr("tooltip.provider"), currentStatus.last_provider)
    end
    if not busy then
      if activityFreshness == "stale" then
        local reason = currentStatus.activity_reason
        addRow(tr("tooltip.activity"), type(reason) == "string" and reason ~= ""
          and tr("panel.stale_detail", { reason = reason })
          or tr("panel.stale"))
      elseif activityFreshness == "unavailable" then
        addRow(tr("tooltip.activity"), tr("panel.unavailable"))
      end
    end
    if currentStatus.last_fetch_at ~= nil then
      addRow(tr("tooltip.updated"), Format.format_clock(currentStatus.last_fetch_at))
    end

    local totals = type(currentStatus.period_totals) == "table"
      and currentStatus.period_totals.today or nil
    local usageText = tr("panel.unavailable")
    if type(totals) == "table" then
      local requests = Format.format_count(totals.requests)
      local cost = Format.format_cost(totals.cost)
      if requests ~= nil and cost ~= nil then
        usageText = tr("panel.requests_cost", {
          requests = requests,
          cost = cost,
        })
      end
    end
    if usageFreshness == "stale" and usageText ~= tr("panel.unavailable") then
      usageText = tr("panel.stale_suffix", { value = usageText })
    end
    addRow(tr("tooltip.usage"), usageText)

    if currentStatus.quotas_available == true then
      local count = type(currentStatus.quotas) == "table" and #currentStatus.quotas or 0
      local quotaText = count > 0
        and tr("panel.active_accounts", { count = tostring(count) })
        or tr("panel.no_active_accounts")
      if quotasFreshness == "stale" then
        quotaText = tr("panel.stale_suffix", { value = quotaText })
      end
      addRow(tr("tooltip.quotas"), quotaText)
    else
      addRow(tr("tooltip.quotas"), tr("panel.unavailable"))
    end
  end

  if currentStatus.base_url and currentStatus.base_url ~= "" then
    addRow(tr("tooltip.server"), currentStatus.base_url)
  end
  if currentStatus.storage_warning and currentStatus.storage_warning ~= "" then
    addRow(tr("tooltip.storage"), currentStatus.storage_warning)
  end
  rows[#rows + 1] = { "", tr("tooltip.open_panel") }

  barWidget.setTooltip(rows)
end

function update()
  apply(currentStatus)
end

function onClick()
  local entry = noctalia.getConfig("close_on_outside_click") == true and "dismissible-panel" or "panel"
  if noctalia.getConfig("popup_size") == "compact" then entry = "compact-" .. entry end
  noctalia.togglePanel("ianmustafa/9router-observer:" .. entry)
end

function onRightClick()
  local base = currentStatus.base_url
  if type(base) ~= "string" or base == "" then base = DEFAULT_BASE_URL end
  noctalia.runAsync({ "xdg-open", base .. "/dashboard/usage" })
end

function onMiddleClick()
  noctalia.state.set("9router-observer.command", { action = "refresh" })
end

apply(noctalia.state.get(STATUS_KEY))
noctalia.state.watch(STATUS_KEY, function(value)
  apply(value)
end)
