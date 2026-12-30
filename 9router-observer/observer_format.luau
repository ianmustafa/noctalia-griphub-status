-- Pure presentation formatting helpers shared by the Observer bar and panel.

local M = {}

local function finite(value)
  local n = tonumber(value)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
  return n
end

function M.format_count(value)
  local n = finite(value)
  if n == nil then return nil end
  local text = tostring(math.floor(n))
  while true do
    local replaced
    text, replaced = text:gsub("^(-?%d+)(%d%d%d)", "%1,%2")
    if replaced == 0 then break end
  end
  return text
end

function M.format_tokens(value)
  local n = finite(value)
  if n == nil then return nil end
  if n >= 1000000 then return string.format("%.1fM", n / 1000000) end
  if n >= 1000 then return string.format("%.1fk", n / 1000) end
  return tostring(math.floor(n))
end

function M.format_cost(value)
  local cost = finite(value)
  if cost == nil then return nil end
  if cost <= 0 then return "$0.00" end
  if cost < 0.01 then return string.format("$%.4f", cost) end
  if cost < 1.0 then return string.format("$%.3f", cost) end
  return string.format("$%.2f", cost)
end

function M.format_quota_num(value)
  local n = finite(value)
  if n == nil then return nil end
  if n == math.floor(n) then return M.format_count(n) end
  local text = string.format("%.2f", n)
  text = text:gsub("0+$", ""):gsub("%.$", "")
  return text
end

local day = 24 * 60
local windowMinutes = {
  hourly = 60, rolling = 5 * 60, session = 5 * 60, daily = day,
  weekly = 7 * day, monthly = 30 * day, yearly = 365 * day, annual = 365 * day,
}

local unitMinutes = {
  s = 1 / 60, sec = 1 / 60, secs = 1 / 60, second = 1 / 60, seconds = 1 / 60,
  m = 1, min = 1, mins = 1, minute = 1, minutes = 1,
  h = 60, hr = 60, hrs = 60, hour = 60, hours = 60,
  d = day, day = day, days = day,
  w = 7 * day, week = 7 * day, weeks = 7 * day,
  mo = 30 * day, month = 30 * day, months = 30 * day,
  y = 365 * day, year = 365 * day, years = 365 * day,
}

local durationPart = "(%d+%.?%d*)[%s_%-]*(%a+)()"

local function explicitWindowMinutes(value)
  for count, unit, nextIndex in value:gmatch("%f[%w.]" .. durationPart) do
    local factor = unitMinutes[unit]
    if factor ~= nil then
      local minutes = tonumber(count) * factor
      local amount, nextUnit, after = value:match("^%s*" .. durationPart, nextIndex)
      while nextUnit ~= nil and unitMinutes[nextUnit] ~= nil do
        minutes = minutes + tonumber(amount) * unitMinutes[nextUnit]
        amount, nextUnit, after = value:match("^%s*" .. durationPart, after)
      end
      return minutes
    end
  end
  return nil
end

local function namedWindowMinutes(value)
  for word in value:gmatch("%a+") do
    local minutes = windowMinutes[word]
    if minutes ~= nil then return minutes end
  end
  return nil
end

function M.ordered_quotas(quotas, provider)
  local ordered = {}
  for index, quota in ipairs(type(quotas) == "table" and quotas or {}) do
    if type(quota) == "table" then
      local id = tostring(quota.id or ""):lower()
      local name = tostring(quota.display_name or ""):lower()
      local minutes = explicitWindowMinutes(id) or explicitWindowMinutes(name)
        or namedWindowMinutes(id) or namedWindowMinutes(name)
      if provider == "commandcode" and id == "credits" then minutes = windowMinutes.monthly end
      ordered[#ordered + 1] = { quota = quota, minutes = minutes or math.huge, index = index }
    end
  end
  table.sort(ordered, function(left, right)
    if left.minutes == right.minutes then return left.index < right.index end
    return left.minutes < right.minutes
  end)
  for index, entry in ipairs(ordered) do
    ordered[index] = entry.quota
  end
  return ordered
end

function M.provider_label(id)
  local text = tostring(id or ""):gsub("[%-_]", " ")
  text = text:gsub("(%a)([%w']*)", function(first, rest)
    return first:upper() .. rest
  end)
  return text
end

function M.short_model(name)
  if type(name) ~= "string" or name == "" then return "" end
  local suffix = name:match(".*/(.*)")
  if suffix ~= nil and suffix ~= "" then return suffix end
  return name
end

local function utcEpoch(year, month, day, hour, minute, second)
  local localEpoch = os.time({
    year = year, month = month, day = day,
    hour = hour, min = minute, sec = second,
    isdst = false,
  })
  if localEpoch == nil then return nil end
  local utcEpochValue = os.time(os.date("!*t", localEpoch))
  if utcEpochValue == nil then return nil end
  return localEpoch + os.difftime(localEpoch, utcEpochValue)
end

function M.parse_iso_epoch(value)
  if type(value) ~= "string" or value == "" then return nil end
  local year, month, day, hour, minute, second =
    value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
  if not year then return nil end
  local epoch = utcEpoch(tonumber(year), tonumber(month), tonumber(day),
    tonumber(hour), tonumber(minute), tonumber(second))
  if epoch == nil then return nil end
  local sign, offsetHours, offsetMinutes = value:match("([+%-])(%d%d):?(%d%d)$")
  if sign ~= nil then
    local offset = (tonumber(offsetHours) or 0) * 3600 + (tonumber(offsetMinutes) or 0) * 60
    if sign == "+" then epoch = epoch - offset else epoch = epoch + offset end
  end
  return epoch
end

function M.ago_bucket(iso, nowEpoch)
  return M.elapsed_bucket(M.parse_iso_epoch(iso), nowEpoch)
end

function M.elapsed_bucket(epoch, nowEpoch)
  epoch = finite(epoch)
  if epoch == nil then return nil end
  local current = finite(nowEpoch)
  if current == nil then current = os.time() end
  local diff = math.max(0, current - epoch)
  if diff < 10 then return { key = "just_now" } end
  if diff < 60 then return { key = "seconds_ago", count = math.floor(diff) } end
  if diff < 3600 then return { key = "minutes_ago", count = math.floor(diff / 60) } end
  if diff < 86400 then return { key = "hours_ago", count = math.floor(diff / 3600) } end
  return { key = "days_ago", count = math.floor(diff / 86400) }
end

function M.format_countdown(iso, nowEpoch)
  if type(iso) ~= "string" or iso == "" then return "" end
  local reset = M.parse_iso_epoch(iso)
  if reset == nil then return iso end
  local current = finite(nowEpoch)
  if current == nil then current = os.time() end
  local diff = reset - current
  if diff <= 0 then return "now" end
  local days = math.floor(diff / 86400)
  local hours = math.floor((diff % 86400) / 3600)
  local minutes = math.floor((diff % 3600) / 60)
  if days > 0 then return string.format("in %dd %dh", days, hours) end
  if hours > 0 then return string.format("in %dh %dm", hours, minutes) end
  return string.format("in %dm", math.max(1, minutes))
end

function M.format_clock(epoch)
  local value = finite(epoch)
  if value == nil then return nil end
  return os.date("%H:%M:%S", value)
end

return M
