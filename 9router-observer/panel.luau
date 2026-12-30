--!nonstrict
-- 9Router Observer panel: fresh authentication setup plus Monitor-derived
-- Activity, Model usage and Provider quota views.

local Format = require("./observer_format.luau")
local LoginHandoff = require("./login_handoff.luau")

local STATUS_KEY = "9router-observer.status"
local COMMAND_KEY = "9router-observer.command"
local ACTIVE_TAB_KEY = "9router-observer.active_tab"
local PERIODS = { "today", "24h", "7d", "30d", "60d" }
local TABS = { "activity", "models", "quotas" }
local VALID_TABS = { activity = true, models = true, quotas = true }
local DEFAULT_BASE_URL = "http://localhost:20128"

local status = {
  status = "connecting",
  reason = nil,
  base_url = "",
  auth_mode = "password",
  remember_password = true,
  storage_warning = nil,
  show_model_label = true,
  busy = false,
  display_model = "",
  last_model = "",
  last_provider = "",
  last_timestamp = "",
  last_fetch_at = nil,
  active_requests = {},
  recent_requests = {},
  activity_available = false,
  activity_freshness = "unavailable",
  activity_reason = nil,
  activity_reconnecting = false,
  period_totals = {},
  models_usage = {},
  period_freshness = {},
  usage_freshness = "unavailable",
  usage_reason = nil,
  quotas = {},
  quotas_available = false,
  quotas_freshness = "unavailable",
  quotas_reason = nil,
  reconnecting = false,
}

local password = ""
local passwordKey = 0
local passwordScope = ""
local authFormToken = 0
local formError = ""
local updatePasswordOpen = false
local selected_tab = "activity"
local selected_overview_period = "today"
local selected_models_period = "today"
local selected_provider_filter = "all"
local lastFooterTimestamp

local function currentBaseUrl()
  return type(status.base_url) == "string" and status.base_url or ""
end

local function resetPasswordDraft()
  password = ""
  passwordKey = passwordKey + 1
  authFormToken = authFormToken + 1
  passwordScope = currentBaseUrl()
  formError = ""
end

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

local function statusLabel(overall)
  local key = "status." .. tostring(overall or "connecting")
  local text = tr(key)
  if text == key then return tr("panel.unknown") end
  return text
end

local function statusColor(overall)
  if overall == "connected" then return "primary" end
  if overall == "authentication_required" then return "error" end
  if overall == "connection_error" or overall == "storage_error" then return "error" end
  return "on_surface_variant"
end

local function authModeLabel(mode)
  if mode == "cli_token" then return tr("panel.auth_mode_cli_token") end
  return tr("panel.auth_mode_password")
end

local function freshnessOf(available, explicit)
  if explicit == "fresh" or explicit == "stale" or explicit == "unavailable" or explicit == "reconnecting" then
    return explicit
  end
  if available == true then return "fresh" end
  return "unavailable"
end

local function usageFreshness()
  local explicit = status.usage_freshness
  if explicit == "fresh" or explicit == "stale" or explicit == "unavailable" or explicit == "reconnecting" then
    return explicit
  end
  local totals = type(status.period_totals) == "table" and status.period_totals or {}
  if next(totals) ~= nil then return "fresh" end
  return "unavailable"
end

local function periodIsStale(period)
  if usageFreshness() == "stale" then return true end
  local map = type(status.period_freshness) == "table" and status.period_freshness or {}
  return map[period] == "stale"
end

local function quotasUpdatedAt()
  return status.quotas_updated_at or status.quota_fetched_at
end

local function staleMarker()
  return ui.label({
    text = tr("panel.stale"),
    fontSize = 10,
    fontWeight = "bold",
    color = "on_surface_variant",
  })
end

local function renderFreshnessBanner()
  local activityState = freshnessOf(status.activity_available, status.activity_freshness)
  local usageState = usageFreshness()
  local quotasState = freshnessOf(status.quotas_available, status.quotas_freshness)
  local reconnecting = status.reconnecting == true
  local anyStale = activityState == "stale" or usageState == "stale" or quotasState == "stale"
  if not reconnecting and not anyStale then return nil end

  local children = {
    ui.label({
      text = reconnecting and tr("panel.reconnecting") or tr("panel.stale"),
      fontSize = 11,
      fontWeight = "bold",
      color = "on_surface_variant",
    }),
  }
  local function staleReason(reason)
    if type(reason) == "string" and reason ~= "" then return reason end
    return tr("panel.stale")
  end
  local function withLastUpdated(text, updatedAt)
    local clock = Format.format_clock(updatedAt)
    if clock == nil then return text end
    return text .. " · " .. tr("panel.last_updated_at", { time = clock })
  end
  if activityState == "stale" then
    children[#children + 1] = ui.label({
      text = withLastUpdated(
        tr("panel.activity_stale", { reason = staleReason(status.activity_reason) }),
        status.activity_updated_at or status.last_fetch_at
      ),
      fontSize = 11,
      color = "on_surface",
    })
  end
  if usageState == "stale" then
    local usageUpdatedAt = status.usage_updated_at
    if usageUpdatedAt == nil and type(status.period_updated_at) == "table" then
      local visiblePeriod = selected_tab == "models" and selected_models_period or selected_overview_period
      usageUpdatedAt = status.period_updated_at[visiblePeriod]
    end
    children[#children + 1] = ui.label({
      text = withLastUpdated(
        tr("panel.usage_stale", { reason = staleReason(status.usage_reason) }),
        usageUpdatedAt
      ),
      fontSize = 11,
      color = "on_surface",
    })
  end
  if quotasState == "stale" then
    children[#children + 1] = ui.label({
      text = withLastUpdated(
        tr("panel.quotas_stale", { reason = staleReason(status.quotas_reason) }),
        quotasUpdatedAt()
      ),
      fontSize = 11,
      color = "on_surface",
    })
  end
  return ui.column({
    key = "observer-freshness-banner",
    fill = "surface_container/0.4",
    border = "on_surface_variant/0.3",
    borderWidth = 1,
    radius = 8,
    padding = 10,
    gap = 4,
  }, children)
end

local function sendCommand(command)
  noctalia.state.set(COMMAND_KEY, command)
end

local function dashboardBaseUrl()
  local base = currentBaseUrl()
  return base ~= "" and base or DEFAULT_BASE_URL
end

local function openDashboard()
  noctalia.runAsync({ "xdg-open", dashboardBaseUrl() .. "/dashboard/usage" })
end

local function refreshData()
  if selected_tab == "quotas" then
    sendCommand({ action = "refresh_quotas" })
  else
    sendCommand({ action = "refresh" })
  end
end

local function logout()
  sendCommand({ action = "logout" })
end

local function agoText(iso)
  local bucket = Format.ago_bucket(iso, os.time())
  if bucket == nil then return "" end
  return tr("time." .. bucket.key, { count = bucket.count })
end

local render

local function setTab(tab)
  if VALID_TABS[tab] and selected_tab ~= tab then
    selected_tab = tab
    noctalia.state.set(ACTIVE_TAB_KEY, tab)
    render()
  end
end

local function periodButtons(selected, onSelect)
  local buttons = {}
  for _, period in ipairs(PERIODS) do
    buttons[#buttons + 1] = ui.button({
      text = tr("period." .. period),
      variant = selected == period and "primary" or "ghost",
      onClick = function()
        onSelect(period)
        render()
      end,
    })
  end
  return ui.row({ align = "center", gap = 2 }, buttons)
end

local function renderHeader()
  local overall = tostring(status.status or "connecting")
  local actions = {}
  if overall == "connected" then
    actions[#actions + 1] = ui.button({
      glyph = "home",
      variant = "ghost",
      glyphSize = 15,
      tooltip = tr("panel.open_dashboard"),
      onClick = openDashboard,
    })
    if status.auth_mode ~= "cli_token" then
      actions[#actions + 1] = ui.button({
        variant = "ghost",
        glyph = "lock",
        glyphSize = 13,
        tooltip = tr("panel.update_password_title"),
        onClick = "onToggleUpdatePassword",
      })
    end
    actions[#actions + 1] = ui.button({
      glyph = "door",
      variant = "ghost",
      glyphSize = 15,
      tooltip = tr("panel.logout"),
      onClick = logout,
    })
  end
  actions[#actions + 1] = ui.button({
    glyph = "settings",
    variant = "ghost",
    glyphSize = 15,
    tooltip = tr("panel.settings"),
    onClick = "onOpenSettings",
  })
  actions[#actions + 1] = ui.button({
    glyph = "x",
    variant = "ghost",
    glyphSize = 16,
    tooltip = tr("panel.close"),
    onClick = "onClosePanel",
  })
  return ui.row({ key = "observer-header", align = "center", justify = "space_between", gap = 8 }, {
    ui.row({ align = "center", gap = 8 }, {
      ui.glyph({
        name = overall == "authentication_required" and "lock"
          or (overall == "storage_error" and "key" or "route"),
        size = 20,
        color = statusColor(overall),
      }),
      ui.label({ text = tr("panel.title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    }),
    ui.row({ key = "observer-header-actions", align = "center", gap = 4 }, actions),
  })
end

local function renderStorageWarning()
  if type(status.storage_warning) ~= "string" or status.storage_warning == "" then return nil end
  return ui.column({
    key = "observer-storage-warning",
    fill = "error/0.12",
    border = "error/0.4",
    borderWidth = 1,
    radius = 8,
    padding = 10,
    gap = 4,
  }, {
    ui.label({ text = tr("panel.storage_warning"), fontSize = 11, fontWeight = "bold", color = "error" }),
    ui.label({ text = tostring(status.storage_warning), fontSize = 11, color = "on_surface" }),
  })
end

local function renderStatusCard()
  local overall = tostring(status.status or "connecting")
  local children = {
    ui.row({ align = "center", gap = 6 }, {
      ui.label({ text = statusLabel(overall), fontSize = 12, fontWeight = "heavy", color = statusColor(overall) }),
    }),
  }
  if type(status.reason) == "string" and status.reason ~= "" then
    children[#children + 1] = ui.label({ text = status.reason, fontSize = 12, color = "on_surface" })
  end
  children[#children + 1] = ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.label({ text = tr("panel.server"), fontSize = 11, color = "on_surface_variant" }),
    ui.label({
      text = type(status.base_url) == "string" and status.base_url ~= "" and status.base_url or "—",
      fontSize = 11, color = "on_surface", maxLines = 1,
    }),
  })
  children[#children + 1] = ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.label({ text = tr("panel.auth_mode"), fontSize = 11, color = "on_surface_variant" }),
    ui.label({ text = authModeLabel(status.auth_mode), fontSize = 11, color = "on_surface" }),
  })
  return ui.column({
    key = "observer-status",
    fill = "surface_container/0.4",
    border = statusColor(overall) .. "/0.3",
    borderWidth = 1,
    radius = 10,
    padding = 12,
    gap = 6,
  }, children)
end

local function renderTabs()
  local buttons = {}
  local tabDefs = {
    { id = "activity", glyph = "activity" },
    { id = "models", glyph = "cpu" },
    { id = "quotas", glyph = "chart-donut" },
  }
  for _, tab in ipairs(tabDefs) do
    buttons[#buttons + 1] = ui.button({
      text = tr("tab." .. tab.id),
      glyph = tab.glyph,
      glyphSize = 13,
      variant = selected_tab == tab.id and "primary" or "ghost",
      onClick = function() setTab(tab.id) end,
    })
  end
  return ui.row({ key = "panel-tabs", align = "center", justify = "space_between", gap = 8 }, {
    ui.row({ align = "center", gap = 4 }, buttons),
    ui.button({
      glyph = "refresh",
      variant = "ghost",
      glyphSize = 14,
      tooltip = tr("panel.refresh"),
      onClick = function() refreshData() end,
    }),
  })
end

local function footerTimestamp()
  local updated = math.max(tonumber(status.last_fetch_at) or 0,
    tonumber(quotasUpdatedAt()) or 0)
  local bucket = updated > 0 and Format.elapsed_bucket(updated, os.time()) or nil
  if bucket == nil then return tr("panel.not_updated_yet") end
  local key = bucket.count == nil and "time.just_now"
    or ("time.full_" .. bucket.key .. (bucket.count == 1 and "_one" or ""))
  return tr("panel.updated_at", {
    time = noctalia.formatTime(noctalia.timeFormat(), updated),
    ago = tr(key, { count = bucket.count }),
  })
end

local function renderFooter()
  lastFooterTimestamp = footerTimestamp()
  return ui.column({ key = "observer-footer", gap = 4 }, {
    ui.separator({}),
    ui.row({ align = "center", gap = 8 }, {
      ui.label({
        text = lastFooterTimestamp, fontSize = 11, color = "on_surface_variant",
        flexGrow = 1, maxLines = 1,
      }),
      ui.label({
        text = dashboardBaseUrl(), fontSize = 11, color = "on_surface_variant",
        flexGrow = 1, textAlign = "end", maxLines = 1,
      }),
    }),
  })
end

local function statBox(label, value, color)
  return ui.column({
    fill = "surface_container/0.25",
    radius = 8,
    paddingH = 10,
    paddingV = 8,
    gap = 3,
    flexGrow = 1,
  }, {
    ui.label({ text = label, fontSize = 11, color = "on_surface_variant" }),
    ui.label({ text = value, fontSize = 13, fontWeight = "bold", color = color or "on_surface" }),
  })
end

local function renderActivityView()
  local items = {}
  local activityState = freshnessOf(status.activity_available, status.activity_freshness)
  local activityReconnecting = status.activity_reconnecting == true
    or activityState == "reconnecting"
  local liveActivity = activityState == "fresh" and not activityReconnecting
  local busy = status.busy == true and liveActivity
  local activeList = (liveActivity and type(status.active_requests) == "table")
    and status.active_requests or {}
  local recentList = type(status.recent_requests) == "table" and status.recent_requests or {}
  local activityAvailable = status.activity_available == true

  local displayModel = ""
  local liveModel = liveActivity and status.display_model or nil
  if type(liveModel) == "string" and liveModel ~= "" then
    displayModel = liveModel
  elseif type(status.last_model) == "string" and status.last_model ~= "" then
    displayModel = status.last_model
  end

  local metaText = busy and tr("status.request_in_flight") or tr("status.idle")
  local metaColor = busy and "primary" or "secondary"
  if activityReconnecting then
    metaText = tr("panel.reconnecting")
    metaColor = "on_surface_variant"
  elseif activityState == "stale" then
    metaText = tr("panel.stale")
    metaColor = "on_surface_variant"
  elseif activityState == "unavailable" then
    metaText = tr("panel.unavailable")
    metaColor = "on_surface_variant"
  end
  local heroDetail = displayModel
  if heroDetail == "" then
    if activityState == "fresh" then
      heroDetail = tr("status.no_requests")
    elseif activityState == "stale" then
      heroDetail = tr("panel.stale")
    else
      heroDetail = tr("panel.unavailable")
    end
  end

  local heroChildren = {
    ui.row({ align = "center", gap = 6 }, {
      ui.glyph({
        name = activityReconnecting and "cloud-off" or (busy and "bolt" or "activity"),
        size = 13,
        color = metaColor,
      }),
      ui.label({ text = metaText, fontSize = 11, fontWeight = "heavy", color = metaColor }),
    }),
    ui.label({ text = heroDetail, fontSize = 15, fontWeight = "bold", color = "on_surface" }),
  }
  if type(status.last_provider) == "string" and status.last_provider ~= "" then
    heroChildren[#heroChildren + 1] = ui.label({ text = status.last_provider, fontSize = 12, color = "on_surface_variant" })
  end
  items[#items + 1] = ui.column({
    key = "activity-hero",
    fill = "surface_container/0.4",
    border = metaColor .. "/0.3",
    borderWidth = 1,
    radius = 10,
    padding = 12,
    gap = 4,
  }, heroChildren)
  items[#items + 1] = ui.separator({ key = "activity-sep-1" })

  local overviewTitle = {
    ui.label({ text = tr("panel.overview"), fontWeight = "bold", fontSize = 12, color = "on_surface_variant" }),
  }
  if periodIsStale(selected_overview_period) then
    overviewTitle[#overviewTitle + 1] = staleMarker()
  end
  local overviewChildren = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.row({ align = "center", gap = 6 }, overviewTitle),
      periodButtons(selected_overview_period, function(period) selected_overview_period = period end),
    }),
  }
  local totals = type(status.period_totals) == "table" and status.period_totals[selected_overview_period] or nil
  if type(totals) ~= "table" then
    overviewChildren[#overviewChildren + 1] = ui.column({
      fill = "surface_container/0.25",
      radius = 8,
      paddingH = 10,
      paddingV = 8,
    }, {
      ui.label({ text = tr("panel.usage_unavailable"), fontSize = 11, color = "on_surface_variant" }),
    })
  else
    local cost = Format.format_cost(totals.cost)
    local requests = Format.format_count(totals.requests)
    local prompt = Format.format_count(totals.prompt_tokens)
    local cached = Format.format_count(totals.cached_tokens)
    local completion = Format.format_count(totals.completion_tokens)
    overviewChildren[#overviewChildren + 1] = ui.row({
      fill = "surface_container/0.25",
      radius = 8,
      paddingH = 10,
      paddingV = 8,
      align = "center",
      justify = "space_between",
    }, {
      ui.column({ gap = 2 }, {
        ui.label({ text = tr("panel.est_cost"), fontSize = 11, fontWeight = "bold", color = "on_surface" }),
        ui.label({ text = tr("panel.est_cost_sub"), fontSize = 10, color = "on_surface_variant" }),
      }),
      ui.label({
        text = cost and ("~" .. cost) or tr("panel.unavailable"),
        fontSize = 16, fontWeight = "heavy", color = "primary",
      }),
    })
    overviewChildren[#overviewChildren + 1] = ui.row({ gap = 6 }, {
      statBox(tr("panel.total_requests"), requests or tr("panel.unavailable"), "on_surface"),
      statBox(tr("panel.total_input_tokens"), prompt or tr("panel.unavailable"), "primary"),
    })
    overviewChildren[#overviewChildren + 1] = ui.row({ gap = 6 }, {
      statBox(tr("panel.cached_tokens_label"), cached or tr("panel.unavailable"), "primary"),
      statBox(tr("panel.output_tokens"), completion or tr("panel.unavailable"), "secondary"),
    })
  end
  items[#items + 1] = ui.column({ key = "activity-overview", gap = 6 }, overviewChildren)
  items[#items + 1] = ui.separator({ key = "activity-sep-2" })

  if #activeList > 0 then
    local activeCards = {
      ui.label({ text = tr("panel.active_now"), fontWeight = "bold", fontSize = 12, color = "primary" }),
    }
    for _, req in ipairs(activeList) do
      if type(req) == "table" then
        local countText = (tonumber(req.count) or 1) > 1 and (" ×" .. tostring(req.count)) or ""
        local subParts = {}
        if type(req.provider) == "string" and req.provider ~= "" then subParts[#subParts + 1] = req.provider end
        if type(req.account) == "string" and req.account ~= "" then subParts[#subParts + 1] = req.account end
        local sub = table.concat(subParts, " · ")
        local textChildren = {
          ui.label({ text = tostring(req.model or "unknown") .. countText, fontWeight = "bold", fontSize = 13, color = "on_surface" }),
        }
        if sub ~= "" then
          textChildren[#textChildren + 1] = ui.label({ text = sub, fontSize = 11, color = "on_surface_variant" })
        end
        activeCards[#activeCards + 1] = ui.row({
          fill = "primary/0.1",
          border = "primary/0.4",
          borderWidth = 1,
          radius = 8,
          padding = 8,
          align = "center",
          gap = 8,
        }, {
          ui.glyph({ name = "circle-filled", size = 10, color = "primary" }),
          ui.column({ flexGrow = 1, gap = 2 }, textChildren),
        })
      end
    end
    items[#items + 1] = ui.column({ key = "activity-active", gap = 6 }, activeCards)
  end

  local recentChildren = {
    ui.row({ align = "center", justify = "space_between" }, {
      ui.label({ text = tr("panel.recent_requests"), fontWeight = "bold", fontSize = 12, color = "on_surface_variant" }),
      (activityAvailable and #recentList > 0)
        and ui.label({ text = tr("panel.recent_count", { count = #recentList }), fontSize = 11, color = "on_surface_variant" })
        or nil,
    }),
  }
  if not activityAvailable then
    recentChildren[#recentChildren + 1] = ui.label({ text = tr("panel.activity_unavailable"), fontSize = 12, color = "on_surface_variant" })
  elseif #recentList == 0 then
    recentChildren[#recentChildren + 1] = ui.label({ text = tr("panel.no_recent"), fontSize = 12, color = "on_surface_variant" })
  else
    for _, req in ipairs(recentList) do
      if type(req) == "table" then
        local ok = req.status == nil or req.status == "" or req.status == "ok" or req.status == "success"
        local statusColorName = ok and "primary" or "error"
        local ago = agoText(req.timestamp)
        local leftChildren = {
          ui.glyph({ name = "circle-filled", size = 8, color = statusColorName }),
          ui.label({ text = tostring(req.model or "unknown"), fontWeight = "bold", fontSize = 12, color = "on_surface" }),
        }
        if type(req.provider) == "string" and req.provider ~= "" then
          leftChildren[#leftChildren + 1] = ui.label({ text = "· " .. req.provider, fontSize = 11, color = "on_surface_variant" })
        end
        local pt = Format.format_tokens(req.prompt_tokens) or tr("panel.unavailable")
        local ct = Format.format_tokens(req.completion_tokens) or tr("panel.unavailable")
        local cached = tonumber(req.cached_tokens) or 0
        local cost = tonumber(req.cost) or 0
        local metricsChildren = {
          ui.row({ align = "center", gap = 2 }, {
            ui.label({ text = "↑", fontSize = 11, color = "primary", fontWeight = "bold" }),
            ui.label({ text = pt .. " in", fontSize = 11, color = "on_surface" }),
          }),
          ui.row({ align = "center", gap = 2 }, {
            ui.label({ text = "↓", fontSize = 11, color = "secondary", fontWeight = "bold" }),
            ui.label({ text = ct .. " out", fontSize = 11, color = "on_surface" }),
          }),
        }
        if cached > 0 then
          metricsChildren[#metricsChildren + 1] = ui.row({ align = "center", gap = 2 }, {
            ui.glyph({ name = "bolt", size = 11, color = "primary" }),
            ui.label({ text = (Format.format_tokens(cached) or "0") .. " cached", fontSize = 11, color = "primary" }),
          })
        end
        local metricsRow = ui.row({ align = "center", justify = "space_between", gap = 8 }, {
          ui.row({ align = "center", gap = 8 }, metricsChildren),
          cost > 0 and ui.label({ text = Format.format_cost(cost), fontSize = 11, fontWeight = "bold", color = "on_surface" }) or nil,
        })
        recentChildren[#recentChildren + 1] = ui.column({
          fill = "surface_container/0.25",
          radius = 8,
          padding = 8,
          gap = 4,
        }, {
          ui.row({ align = "center", justify = "space_between", gap = 6 }, {
            ui.row({ align = "center", gap = 6, flexGrow = 1 }, leftChildren),
            ui.label({ text = ago, fontSize = 11, color = "on_surface_variant" }),
          }),
          metricsRow,
        })
      end
    end
  end
  items[#items + 1] = ui.column({ key = "activity-recent", gap = 6 }, recentChildren)
  return items
end

local function renderModelsView()
  local items = {}
  local modelsMap = type(status.models_usage) == "table" and status.models_usage or {}
  local totalsMap = type(status.period_totals) == "table" and status.period_totals or {}
  local periodModels = modelsMap[selected_models_period]
  local totals = totalsMap[selected_models_period]

  local modelsTitle = {
    ui.label({ text = tr("panel.models_usage"), fontWeight = "bold", fontSize = 12, color = "on_surface_variant" }),
  }
  if periodIsStale(selected_models_period) then
    modelsTitle[#modelsTitle + 1] = staleMarker()
  end
  local children = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.row({ align = "center", gap = 6 }, modelsTitle),
      periodButtons(selected_models_period, function(period) selected_models_period = period end),
    }),
  }

  if type(periodModels) ~= "table" then
    children[#children + 1] = ui.label({ text = tr("panel.usage_unavailable"), fontSize = 12, color = "on_surface_variant" })
  else
    if type(totals) == "table" and (tonumber(totals.requests) or 0) > 0 then
      local summaryParts = {
        ui.label({
          text = "Total: " .. (Format.format_cost(totals.cost) or tr("panel.unavailable"))
            .. " (" .. (Format.format_count(totals.requests) or tr("panel.unavailable")) .. " reqs)",
          fontWeight = "bold", fontSize = 11, color = "on_surface",
        }),
        ui.row({ align = "center", gap = 6 }, {
          ui.label({ text = "↑ " .. (Format.format_tokens(totals.prompt_tokens) or tr("panel.unavailable")), fontSize = 11, color = "primary" }),
          ui.label({ text = "↓ " .. (Format.format_tokens(totals.completion_tokens) or tr("panel.unavailable")), fontSize = 11, color = "secondary" }),
          (tonumber(totals.cached_tokens) or 0) > 0
            and ui.label({ text = "⚡ " .. (Format.format_tokens(totals.cached_tokens) or "0"), fontSize = 11, color = "primary" })
            or nil,
        }),
      }
      children[#children + 1] = ui.row({
        fill = "surface_container/0.3",
        radius = 6,
        paddingH = 8,
        paddingV = 4,
        align = "center",
        justify = "space_between",
      }, summaryParts)
    end
    if #periodModels == 0 then
      children[#children + 1] = ui.label({ text = tr("panel.no_models_period"), fontSize = 12, color = "on_surface_variant" })
    else
      for _, model in ipairs(periodModels) do
        if type(model) == "table" then
          local costText = Format.format_cost(model.cost) or tr("panel.unavailable")
          local reqText = tostring(model.requests or 0) .. " reqs"
          local ago = agoText(model.last_used)
          local rightText = ago ~= "" and (reqText .. " · " .. ago) or reqText
          local leftChildren = {
            ui.glyph({ name = "circle-filled", size = 8, color = "primary" }),
            ui.label({ text = tostring(model.model or "unknown"), fontWeight = "bold", fontSize = 12, color = "on_surface" }),
          }
          if type(model.provider) == "string" and model.provider ~= "" then
            leftChildren[#leftChildren + 1] = ui.label({ text = "· " .. model.provider, fontSize = 11, color = "on_surface_variant" })
          end
          local pt = Format.format_tokens(model.prompt_tokens) or tr("panel.unavailable")
          local ct = Format.format_tokens(model.completion_tokens) or tr("panel.unavailable")
          local cached = tonumber(model.cached_tokens) or 0
          local metricsChildren = {
            ui.row({ align = "center", gap = 2 }, {
              ui.label({ text = "↑", fontSize = 11, color = "primary", fontWeight = "bold" }),
              ui.label({ text = pt, fontSize = 11, color = "on_surface" }),
            }),
            ui.row({ align = "center", gap = 2 }, {
              ui.label({ text = "↓", fontSize = 11, color = "secondary", fontWeight = "bold" }),
              ui.label({ text = ct, fontSize = 11, color = "on_surface" }),
            }),
          }
          if cached > 0 then
            metricsChildren[#metricsChildren + 1] = ui.row({ align = "center", gap = 2 }, {
              ui.glyph({ name = "bolt", size = 11, color = "primary" }),
              ui.label({ text = (Format.format_tokens(cached) or "0") .. " cached", fontSize = 11, color = "primary" }),
            })
          end
          children[#children + 1] = ui.column({
            fill = "surface_container/0.25",
            radius = 8,
            padding = 8,
            gap = 4,
          }, {
            ui.row({ align = "center", justify = "space_between", gap = 6 }, {
              ui.row({ align = "center", gap = 6, flexGrow = 1 }, leftChildren),
              ui.label({ text = rightText, fontSize = 11, color = "on_surface_variant" }),
            }),
            ui.row({ align = "center", justify = "space_between", gap = 8 }, {
              ui.row({ align = "center", gap = 8 }, metricsChildren),
              ui.label({
                text = costText, fontSize = 11, fontWeight = "bold",
                color = (tonumber(model.cost) or 0) > 0 and "on_surface" or "on_surface_variant",
              }),
            }),
          })
        end
      end
    end
  end

  items[#items + 1] = ui.column({ key = "models-content", gap = 6 }, children)
  return items
end

local function renderQuotasView()
  local items = {}
  local qlist = type(status.quotas) == "table" and status.quotas or {}

  items[#items + 1] = ui.row({ key = "quotas-header", align = "center", justify = "space_between" }, {
    ui.label({ text = tr("panel.quota_tracker"), fontWeight = "bold", fontSize = 13, color = "on_surface" }),
  })

  if status.quotas_available ~= true then
    items[#items + 1] = ui.column({
      key = "quotas-unavailable",
      fill = "surface_container/0.3",
      radius = 10,
      padding = 16,
      align = "center",
      gap = 6,
    }, {
      ui.glyph({ name = "chart-donut", size = 28, color = "on_surface_variant" }),
      ui.label({ text = tr("panel.quotas_unavailable"), fontSize = 12, color = "on_surface_variant" }),
    })
    return items
  end

  local providers = {}
  local seen = {}
  for _, connection in ipairs(qlist) do
    local provider = tostring(connection.provider or "")
    if provider ~= "" and not seen[provider] then
      seen[provider] = true
      providers[#providers + 1] = provider
    end
  end
  local effectiveFilter = selected_provider_filter
  if effectiveFilter ~= "all" and not seen[effectiveFilter] then effectiveFilter = "all" end

  if #providers > 1 then
    local options = { tr("panel.all_providers") }
    local selectedIndex = 0
    for index, provider in ipairs(providers) do
      options[#options + 1] = Format.provider_label(provider)
      if provider == effectiveFilter then selectedIndex = index end
    end
    items[#items + 1] = ui.row({ key = "quotas-filter", align = "center", gap = 8 }, {
      ui.label({ text = tr("panel.filter_provider"), fontSize = 10, color = "on_surface_variant" }),
      ui.select({
        key = "quota-provider-filter",
        options = options,
        selectedIndex = selectedIndex,
        onChange = function(index)
          local pick = tonumber(index) or 0
          selected_provider_filter = pick <= 0 and "all" or (providers[pick] or "all")
          render()
        end,
      }),
    })
  end

  if #qlist == 0 then
    items[#items + 1] = ui.column({
      key = "quotas-empty",
      fill = "surface_container/0.3",
      radius = 10,
      padding = 16,
      align = "center",
      gap = 6,
    }, {
      ui.glyph({ name = "chart-donut", size = 28, color = "on_surface_variant" }),
      ui.label({ text = tr("panel.no_quotas"), fontSize = 12, color = "on_surface_variant" }),
    })
  else
    for index, connection in ipairs(qlist) do
      if effectiveFilter == "all" or tostring(connection.provider or "") == effectiveFilter then
        local cardChildren = {}
        local headerItems = {
          ui.glyph({ name = "server", size = 14, color = "primary" }),
          ui.label({ text = tostring(connection.name or connection.provider or "Provider"), fontWeight = "bold", fontSize = 13, color = "on_surface" }),
        }
        if type(connection.plan) == "string" and connection.plan ~= "" then
          headerItems[#headerItems + 1] = ui.label({
            text = string.upper(connection.plan),
            fontSize = 9,
            fontWeight = "bold",
            color = "primary",
          })
        end
        if connection.stale == true or connection.freshness == "stale" then
          headerItems[#headerItems + 1] = staleMarker()
        end
        cardChildren[#cardChildren + 1] = ui.row({ align = "center", gap = 6 }, headerItems)

        local quotas = Format.ordered_quotas(connection.quotas, connection.provider)
        if connection.available ~= true then
          cardChildren[#cardChildren + 1] = ui.label({
            text = tr("panel.quota_account_unavailable"), fontSize = 11, color = "on_surface_variant",
          })
        elseif #quotas == 0 then
          cardChildren[#cardChildren + 1] = ui.label({
            text = tr("panel.no_quotas"), fontSize = 11, color = "on_surface_variant",
          })
        else
          for _, quota in ipairs(quotas) do
            local remaining = tonumber(quota.remaining_percentage)
            if remaining ~= nil then remaining = math.min(100, math.max(0, remaining)) end
            local dotColor = "primary"
            if remaining == nil then
              dotColor = "on_surface_variant"
            elseif remaining < 20 then
              dotColor = "error"
            elseif remaining < 50 then
              dotColor = "secondary"
            end
            local resetLabel = ""
            if type(quota.reset_at) == "string" and quota.reset_at ~= "" then
              resetLabel = Format.format_countdown(quota.reset_at, os.time())
            end
            local rightMeta = {}
            if quota.unlimited == true then
              rightMeta[#rightMeta + 1] = ui.label({ text = tr("panel.unlimited"), fontSize = 10, color = "primary" })
              if resetLabel ~= "" then
                rightMeta[#rightMeta + 1] = ui.label({ text = "· " .. resetLabel, fontSize = 10, color = "on_surface_variant" })
              end
            elseif remaining ~= nil then
              rightMeta[#rightMeta + 1] = ui.label({
                text = string.format("%.0f%%", remaining),
                fontSize = 11,
                fontWeight = "bold",
                color = dotColor,
              })
            else
              rightMeta[#rightMeta + 1] = ui.label({ text = tr("panel.unavailable"), fontSize = 10, color = "on_surface_variant" })
            end

            local quotaChildren = {
              ui.row({ align = "center", justify = "space_between" }, {
                ui.row({ align = "center", gap = 5 }, {
                  ui.glyph({ name = "circle-filled", size = 7, color = dotColor }),
                  ui.label({ text = tostring(quota.display_name or quota.id or "Quota"), fontSize = 11, fontWeight = "bold", color = "on_surface" }),
                }),
                ui.row({ align = "center", gap = 4 }, rightMeta),
              }),
            }
            if quota.unlimited ~= true and remaining ~= nil then
              quotaChildren[#quotaChildren + 1] = ui.row({
                fill = "surface_container/0.5",
                radius = 3,
                height = 5,
              }, {
                ui.row({
                  fill = dotColor,
                  radius = 3,
                  height = 5,
                  flexGrow = math.max(1, math.floor(remaining)),
                }),
                ui.row({
                  height = 5,
                  flexGrow = math.max(0, 100 - math.floor(remaining)),
                }),
              })
              local usedText = Format.format_quota_num(quota.used) or tr("panel.unavailable")
              local totalText = Format.format_quota_num(quota.total) or tr("panel.unavailable")
              local detailParts = {
                ui.label({
                  text = tr("panel.quota_used", { used = usedText, total = totalText }),
                  fontSize = 10,
                  color = "on_surface_variant",
                }),
              }
              if resetLabel ~= "" then
                detailParts[#detailParts + 1] = ui.label({ text = resetLabel, fontSize = 10, color = "on_surface_variant" })
              end
              quotaChildren[#quotaChildren + 1] = ui.row({ align = "center", justify = "space_between", gap = 6 }, detailParts)
            end
            cardChildren[#cardChildren + 1] = ui.column({ gap = 4 }, quotaChildren)
          end
        end
        items[#items + 1] = ui.column({
          key = "quotas-prov-" .. tostring(connection.id or index),
          fill = "surface_container/0.25",
          radius = 8,
          padding = 10,
          gap = 8,
        }, cardChildren)
      end
    end
  end

  return items
end

local function renderUpdatePasswordForm()
  if not updatePasswordOpen or status.status ~= "connected" or status.auth_mode == "cli_token" then
    return nil
  end
  local rememberOn = status.remember_password ~= false
  local formToken = authFormToken
  local formBase = currentBaseUrl()
  local children = {
    ui.label({ text = tr("panel.update_password_title"), fontSize = 12, fontWeight = "bold", color = "on_surface" }),
    ui.label({ text = tr("panel.update_password_hint"), fontSize = 11, color = "on_surface_variant" }),
    ui.label({ text = tr("panel.update_password_label"), fontSize = 12, fontWeight = "medium", color = "on_surface" }),
    ui.input({
      key = "observer-update-password-" .. tostring(passwordKey),
      value = "",
      placeholder = tr("panel.update_password_placeholder"),
      password = true,
      focus = true,
      enabled = true,
      onChange = function(value) onPasswordChange(value, formToken, formBase) end,
      onSubmit = function(value) onPasswordSubmit(value, formToken, formBase) end,
    }),
    ui.row({ align = "center", gap = 8 }, {
      ui.button({
        key = "observer-update-password-submit-" .. tostring(passwordKey),
        text = tr("panel.update_password_submit"),
        variant = "primary",
        onClick = function() onLogin(formToken, formBase) end,
      }),
      ui.button({
        text = tr("panel.cancel"),
        variant = "ghost",
        onClick = "onCancelUpdatePassword",
      }),
    }),
    ui.label({
      text = rememberOn and tr("panel.remember_on") or tr("panel.remember_off"),
      fontSize = 11,
      color = "on_surface_variant",
    }),
  }
  if formError ~= "" then
    children[#children + 1] = ui.label({ text = formError, fontSize = 11, color = "error" })
  end
  return ui.column({
    key = "observer-update-password-form-" .. tostring(passwordKey),
    fill = "surface_container/0.25",
    border = "on_surface_variant/0.25",
    borderWidth = 1,
    radius = 8,
    padding = 10,
    gap = 8,
  }, children)
end

function render()
  local overall = tostring(status.status or "connecting")
  local content = { renderHeader() }
  local warning = renderStorageWarning()
  if warning ~= nil then content[#content + 1] = warning end
  if overall == "connected" then
    local freshnessBanner = renderFreshnessBanner()
    if freshnessBanner ~= nil then content[#content + 1] = freshnessBanner end
  end

  if overall == "connected" then
    local updateForm = renderUpdatePasswordForm()
    if updateForm ~= nil then content[#content + 1] = updateForm end
    content[#content + 1] = renderTabs()
    local viewItems
    if selected_tab == "quotas" then
      viewItems = renderQuotasView()
    elseif selected_tab == "models" then
      viewItems = renderModelsView()
    else
      viewItems = renderActivityView()
    end
    content[#content + 1] = ui.scroll({
      key = "scroll-" .. selected_tab,
      flexGrow = 1,
      gap = 10,
      align = "stretch",
    }, viewItems)
    content[#content + 1] = renderFooter()
  else
    content[#content + 1] = renderStatusCard()
    if status.auth_mode == "cli_token" then
      content[#content + 1] = ui.column({
        key = "observer-cli-token",
        fill = "surface_container/0.25",
        radius = 8,
        padding = 10,
        gap = 4,
      }, {
        ui.label({ text = tr("panel.cli_token_note"), fontSize = 11, color = "on_surface" }),
        ui.label({
          text = tr("panel.cli_token_path") .. ": " .. tostring(noctalia.getConfig("cli_token_path") or "~/.9router"),
          fontSize = 11,
          color = "on_surface_variant",
        }),
      })
    else
      local rememberOn = status.remember_password ~= false
      local formToken = authFormToken
      local formBase = currentBaseUrl()
      local passwordChildren = {
        ui.label({ text = tr("panel.password_label"), fontSize = 12, fontWeight = "medium", color = "on_surface" }),
        ui.input({
          key = "observer-password-" .. tostring(passwordKey),
          value = "",
          placeholder = tr("panel.password_placeholder"),
          password = true,
          focus = true,
          enabled = overall ~= "connecting",
          onChange = function(value) onPasswordChange(value, formToken, formBase) end,
          onSubmit = function(value) onPasswordSubmit(value, formToken, formBase) end,
        }),
        ui.row({ align = "center", gap = 8 }, {
          ui.button({
            key = "observer-password-submit-" .. tostring(passwordKey),
            text = overall == "connecting" and tr("panel.signing_in") or tr("panel.sign_in"),
            variant = "primary",
            enabled = overall ~= "connecting",
            onClick = function() onLogin(formToken, formBase) end,
          }),
        }),
        ui.label({
          text = rememberOn and tr("panel.remember_on") or tr("panel.remember_off"),
          fontSize = 11,
          color = "on_surface_variant",
        }),
      }
      if formError ~= "" then
        passwordChildren[#passwordChildren + 1] = ui.label({ text = formError, fontSize = 11, color = "error" })
      end
      content[#content + 1] = ui.column({
        key = "observer-password-form-" .. tostring(passwordKey),
        fill = "surface_container/0.25",
        radius = 8,
        padding = 10,
        gap = 8,
      }, passwordChildren)
    end

    if overall == "connection_error" or overall == "storage_error"
      or (status.auth_mode == "cli_token" and overall ~= "connecting") then
      content[#content + 1] = ui.row({ align = "center", gap = 8 }, {
        ui.button({
          text = tr("panel.retry"),
          variant = "default",
          glyph = "refresh",
          onClick = "onRetry",
        }),
      })
    end

    content[#content + 1] = ui.separator({ key = "observer-footer-sep" })
    content[#content + 1] = ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.button({
        text = tr("panel.open_settings"),
        variant = "ghost",
        glyph = "settings",
        onClick = "onOpenSettings",
      }),
      ui.button({
        text = tr("panel.close"),
        variant = "ghost",
        onClick = "onClosePanel",
      }),
    })
  end

  panel.render(ui.column({
    flexGrow = 1,
    gap = 10,
    align = "stretch",
  }, content))
end

function onPasswordChange(value, formToken, formBase)
  if formToken ~= nil and formToken ~= authFormToken then return end
  if formBase ~= nil and formBase ~= currentBaseUrl() then return end
  password = type(value) == "string" and value or ""
  passwordScope = currentBaseUrl()
  if formError ~= "" then
    formError = ""
    render()
  end
end

function onPasswordSubmit(value, formToken, formBase)
  -- Validate stale form identity before reading the submit payload so an old
  -- event can neither seed the new draft nor submit to the wrong server.
  if formToken ~= nil and formToken ~= authFormToken then return end
  if formBase ~= nil and formBase ~= currentBaseUrl() then return end
  if type(value) == "string" then
    password = value
    passwordScope = currentBaseUrl()
  end
  onLogin(formToken, formBase)
end

local function handoffAdapter()
  local adapters = {
    writeFile = function(path, content)
      if type(noctalia.writeFile) ~= "function" then return false end
      local ok, result = pcall(noctalia.writeFile, path, content)
      return ok and result == true
    end,
    removeFile = function(path)
      if type(noctalia.removeFile) ~= "function" then return false end
      local ok, result = pcall(noctalia.removeFile, path)
      return ok and result == true
    end,
    fileExists = function(path)
      if type(noctalia.fileExists) ~= "function" then return false end
      local ok, result = pcall(noctalia.fileExists, path)
      return ok and result == true
    end,
    listDir = function(path)
      if type(noctalia.listDir) ~= "function" then return nil, "unavailable" end
      return noctalia.listDir(path)
    end,
    fileInfo = function(path)
      if type(noctalia.fileInfo) ~= "function" then return nil, "unavailable" end
      return noctalia.fileInfo(path)
    end,
  }
  if type(noctalia.pluginDataDir) == "function" then
    local ok, dir = pcall(noctalia.pluginDataDir)
    if ok and type(dir) == "string" and dir ~= "" then adapters.dataDir = dir end
  end
  return adapters
end

local function cleanupHandoffs()
  local adapters = handoffAdapter()
  if adapters.dataDir ~= nil then
    LoginHandoff.cleanup(adapters, os.time())
  end
end

function onLogin(formToken, formBase)
  if formToken ~= nil and formToken ~= authFormToken then return end
  if formBase ~= nil and formBase ~= currentBaseUrl() then return end
  if status.status == "connecting" then return end
  local targetServer = currentBaseUrl()
  if password ~= "" and passwordScope ~= targetServer then
    resetPasswordDraft()
    return
  end
  if password == "" then
    formError = tr("panel.password_required")
    render()
    return
  end
  local submitted = password
  resetPasswordDraft()
  updatePasswordOpen = false
  local adapters = handoffAdapter()
  if adapters.dataDir ~= nil then
    LoginHandoff.cleanup(adapters, os.time())
  end
  local command = LoginHandoff.publish(adapters, submitted, targetServer)
  submitted = nil
  if command == nil then
    formError = tr("panel.login_handoff_failed")
    render()
    return
  end
  noctalia.state.set(COMMAND_KEY, command)
  render()
end

function onToggleUpdatePassword()
  if status.status ~= "connected" or status.auth_mode == "cli_token" then return end
  updatePasswordOpen = not updatePasswordOpen
  resetPasswordDraft()
  render()
end

function onCancelUpdatePassword()
  updatePasswordOpen = false
  resetPasswordDraft()
  render()
end

function onRetry()
  formError = ""
  noctalia.state.set(COMMAND_KEY, { action = "retry" })
end

function onOpenSettings()
  noctalia.openSettings()
end

function onClosePanel()
  resetPasswordDraft()
  updatePasswordOpen = false
  panel.close()
end

function onOpen(_context)
  cleanupHandoffs()
  local current = noctalia.state.get(STATUS_KEY)
  if type(current) == "table" then status = current end
  local savedTab = noctalia.state.get(ACTIVE_TAB_KEY)
  if type(savedTab) == "string" and VALID_TABS[savedTab] then selected_tab = savedTab end
  resetPasswordDraft()
  updatePasswordOpen = false
  panel.setWantsSecondTicks(true)
  render()
end

function update()
  if status.status == "connected" and footerTimestamp() ~= lastFooterTimestamp then render() end
end

function onClose()
  resetPasswordDraft()
  updatePasswordOpen = false
end

function onIpc(event, payload)
  local normalized = tostring(event or ""):lower():match("^%s*(.-)%s*$")
  if normalized == "set-tab" or normalized == "tab" then
    setTab(tostring(payload or ""):lower():match("^%s*(.-)%s*$"))
  elseif normalized == "next-tab" or normalized == "cycle-tab" then
    local position = 1
    for index, tab in ipairs(TABS) do
      if tab == selected_tab then position = index end
    end
    setTab(TABS[(position % #TABS) + 1])
  elseif normalized == "prev-tab" then
    local position = 1
    for index, tab in ipairs(TABS) do
      if tab == selected_tab then position = index end
    end
    setTab(TABS[((position - 2) % #TABS) + 1])
  elseif VALID_TABS[normalized] then
    setTab(normalized)
  elseif normalized == "refresh" then
    refreshData()
  elseif normalized == "open-dashboard" then
    openDashboard()
  elseif normalized == "logout" then
    logout()
  end
end

noctalia.state.watch(STATUS_KEY, function(value)
  if type(value) == "table" then
    local previousBase = currentBaseUrl()
    local previousAuthMode = status.auth_mode
    local wasConnected = status.status == "connected"
    status = value
    local baseChanged = currentBaseUrl() ~= previousBase
    local authModeChanged = (status.auth_mode or "password") ~= (previousAuthMode or "password")
    if baseChanged or authModeChanged then
      resetPasswordDraft()
      updatePasswordOpen = false
    elseif status.status ~= "connected" then
      if updatePasswordOpen or wasConnected then
        resetPasswordDraft()
      end
      updatePasswordOpen = false
    end
    render()
  end
end)

noctalia.state.watch(ACTIVE_TAB_KEY, function(value)
  if type(value) == "string" and VALID_TABS[value] and selected_tab ~= value then
    selected_tab = value
    render()
  end
end)
