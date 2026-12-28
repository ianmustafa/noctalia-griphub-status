--!nonstrict
-- 9Router Observer bar widget: compact status for setup, connection and auth states.

local STATUS_KEY = "9router-observer.status"

local currentStatus = {
  status = "connecting",
  reason = nil,
  base_url = "",
  auth_mode = "password",
  storage_warning = nil,
}

local function tr(key)
  local value = noctalia.tr(key)
  if type(value) == "string" and value ~= "" then return value end
  return key
end

local function statusTitle(status)
  local key = "status." .. tostring(status or "connecting")
  return tr(key)
end

local function stateStyle(status)
  if status == "connected" then
    return "route", "primary", "on_surface"
  elseif status == "authentication_required" then
    return "lock", "error", "error"
  elseif status == "connection_error" then
    return "cloud-off", "error", "on_surface_variant"
  elseif status == "unconfigured" then
    return "route", "on_surface_variant", "on_surface_variant"
  end
  return "refresh", "on_surface_variant", "on_surface_variant"
end

local function apply(status)
  if type(status) == "table" then currentStatus = status end
  local overall = tostring(currentStatus.status or "connecting")
  local glyph, glyphColor, textColor = stateStyle(overall)
  local text = statusTitle(overall)

  barWidget.setGlyph(glyph)
  barWidget.setGlyphColor(glyphColor)
  barWidget.setText(text)
  barWidget.setColor(textColor)

  local rows = {
    { tr("panel.title"), text },
  }
  if currentStatus.reason and currentStatus.reason ~= "" then
    table.insert(rows, { tr("tooltip.details"), tostring(currentStatus.reason) })
  else
    local tooltipKey = "tooltip." .. overall
    local tooltipText = tr(tooltipKey)
    if tooltipText ~= tooltipKey then
      table.insert(rows, { tr("panel.title"), tooltipText })
    end
  end
  if currentStatus.base_url and currentStatus.base_url ~= "" then
    table.insert(rows, { tr("tooltip.server"), tostring(currentStatus.base_url) })
  end
  if currentStatus.storage_warning and currentStatus.storage_warning ~= "" then
    table.insert(rows, { tr("tooltip.storage"), tostring(currentStatus.storage_warning) })
  end
  table.insert(rows, { "", tr("tooltip.open_panel") })
  barWidget.setTooltip(rows)
end

function update()
  apply(currentStatus)
end

function onClick()
  noctalia.togglePanel("ianmustafa/9router-observer:panel")
end

function onRightClick()
  noctalia.openSettings()
end

apply(noctalia.state.get(STATUS_KEY))
noctalia.state.watch(STATUS_KEY, function(value)
  apply(value)
end)
