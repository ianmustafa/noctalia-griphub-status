local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./observer_format.luau"] = function() return dofile("observer_format.luau") end
package.preload["./login_handoff.luau"] = function() return dofile("login_handoff.luau") end

local translations = {
  ["status.unconfigured"] = "Setup needed",
  ["status.connecting"] = "Connecting…",
  ["status.connected"] = "Connected",
  ["status.connection_error"] = "Connection problem",
  ["status.storage_error"] = "Storage unavailable",
  ["status.authentication_required"] = "Login needed",
  ["status.unavailable"] = "Unavailable",
  ["status.no_requests"] = "No requests yet",
  ["status.idle"] = "Idle",
  ["status.request_in_flight"] = "Request in flight",
  ["status.working"] = "Working…",
  ["panel.title"] = "9Router Observer",
  ["panel.settings"] = "Settings",
  ["panel.close"] = "Close",
  ["panel.status_heading"] = "Status",
  ["panel.server"] = "Server",
  ["panel.auth_mode"] = "Authentication",
  ["panel.auth_mode_password"] = "Dashboard password",
  ["panel.auth_mode_cli_token"] = "CLI token",
  ["panel.password_label"] = "9Router dashboard password",
  ["panel.password_placeholder"] = "Enter dashboard password",
  ["panel.sign_in"] = "Sign in",
  ["panel.signing_in"] = "Signing in…",
  ["panel.password_required"] = "Enter a password to sign in.",
  ["panel.login_handoff_failed"] = "Could not prepare sign-in securely.",
  ["panel.update_password_title"] = "Update sign-in password",
  ["panel.update_password_hint"] = "Signs in again with the new server password without signing out. Monitor settings are not changed.",
  ["panel.update_password_label"] = "New 9Router dashboard password",
  ["panel.update_password_placeholder"] = "Enter new dashboard password",
  ["panel.update_password_submit"] = "Update password",
  ["panel.cancel"] = "Cancel",
  ["panel.remember_on"] = "Remember password is enabled in Settings: the password will be saved in the system keyring.",
  ["panel.remember_off"] = "Session-only login: the password will not be saved.",
  ["panel.storage_warning"] = "Storage warning",
  ["panel.cli_token_note"] = "Reads local CLI secrets.",
  ["panel.cli_token_path"] = "CLI secrets folder",
  ["panel.retry"] = "Retry",
  ["panel.open_settings"] = "Open settings",
  ["panel.connected_message"] = "Connected to 9Router.",
  ["panel.unknown"] = "State unavailable",
  ["panel.unavailable"] = "Unavailable",
  ["panel.usage_unavailable"] = "Usage data unavailable.",
  ["panel.activity_unavailable"] = "Activity data unavailable.",
  ["panel.models_usage"] = "Model usage",
  ["panel.no_models_period"] = "No model usage recorded in this period.",
  ["panel.overview"] = "Overview",
  ["panel.est_cost"] = "Est. Cost",
  ["panel.est_cost_sub"] = "Estimated, not actual billing",
  ["panel.total_requests"] = "Total Requests",
  ["panel.total_input_tokens"] = "Total Input Tokens",
  ["panel.cached_tokens_label"] = "Cached Tokens",
  ["panel.output_tokens"] = "Output Tokens",
  ["panel.active_now"] = "ACTIVE NOW",
  ["panel.recent_requests"] = "RECENT REQUESTS",
  ["panel.recent_count"] = "{count} recent",
  ["panel.no_recent"] = "No requests recorded yet. Send a prompt through 9Router and it will appear here.",
  ["panel.quota_tracker"] = "PROVIDER QUOTAS",
  ["panel.all_providers"] = "All providers",
  ["panel.filter_provider"] = "Filter",
  ["panel.quotas_unavailable"] = "Quota data unavailable.",
  ["panel.quota_account_unavailable"] = "Quota unavailable for this account.",
  ["panel.no_quotas"] = "No quota data reported for active accounts.",
  ["panel.quota_used"] = "{used} / {total} used",
  ["panel.unlimited"] = "Unlimited",
  ["panel.open_dashboard"] = "Open dashboard",
  ["panel.refresh"] = "Refresh",
  ["panel.logout"] = "Log out",
  ["panel.updated_at"] = "Updated at {time} ({ago})",
  ["panel.not_updated_yet"] = "Not updated yet",
  ["panel.requests_cost"] = "{requests} reqs · {cost}",
  ["panel.active_accounts"] = "{count} active",
  ["panel.no_active_accounts"] = "No active accounts",
  ["panel.stale"] = "Stale",
  ["panel.reconnecting"] = "Reconnecting…",
  ["panel.activity_stale"] = "Activity is stale: {reason}",
  ["panel.usage_stale"] = "Usage is stale: {reason}",
  ["panel.quotas_stale"] = "Quotas are stale: {reason}",
  ["panel.last_updated_at"] = "last updated {time}",
  ["tab.activity"] = "Activity",
  ["tab.models"] = "Models",
  ["tab.quotas"] = "Quota Tracker",
  ["period.today"] = "Today",
  ["period.24h"] = "24h",
  ["period.7d"] = "7d",
  ["period.30d"] = "30d",
  ["period.60d"] = "60d",
  ["time.just_now"] = "just now",
  ["time.seconds_ago"] = "{count}s ago",
  ["time.minutes_ago"] = "{count}m ago",
  ["time.hours_ago"] = "{count}h ago",
  ["time.days_ago"] = "{count}d ago",
  ["time.full_minutes_ago_one"] = "{count} minute ago",
}

local stateValues = {}
local commandSets = {}
local activeTabSets = {}
local runCalls = {}
local files = {}
local panelDataDir = "/tmp/opencode/observer-panel-test-data"
local closed = false
local openedSettings = false
local rendered = nil
local config = { show_model_label = true, cli_token_path = "~/.9router" }
local watchStatus, watchTab
local wantsSecondTicks

local function makeNode(kind, options, children)
  return { type = kind, opts = options or {}, children = children }
end

ui = {
  row = function(options, children) return makeNode("row", options, children) end,
  column = function(options, children) return makeNode("column", options, children) end,
  label = function(options) return makeNode("label", options) end,
  glyph = function(options) return makeNode("glyph", options) end,
  button = function(options) return makeNode("button", options) end,
  input = function(options) return makeNode("input", options) end,
  separator = function(options) return makeNode("separator", options) end,
  scroll = function(options, children) return makeNode("scroll", options, children) end,
  select = function(options) return makeNode("select", options) end,
}

panel = {
  render = function(tree) rendered = tree end,
  close = function() closed = true end,
  setWantsSecondTicks = function(value) wantsSecondTicks = value end,
}

noctalia = {
  tr = function(key) return translations[key] or key end,
  getConfig = function(key) return config[key] end,
  timeFormat = function() return "{:%I:%M %p}" end,
  formatTime = function(pattern, epoch) return os.date(pattern:sub(3, -2), epoch) end,
  state = {
    get = function(key) return stateValues[key] end,
    set = function(key, value)
      stateValues[key] = value
      if key == "9router-observer.command" then
        commandSets[#commandSets + 1] = value
      elseif key == "9router-observer.active_tab" then
        activeTabSets[#activeTabSets + 1] = value
      end
    end,
    watch = function(key, callback)
      if key == "9router-observer.status" then watchStatus = callback
      elseif key == "9router-observer.active_tab" then watchTab = callback end
    end,
  },
  openSettings = function() openedSettings = true end,
  pluginDataDir = function() return panelDataDir end,
  writeFile = function(path, content)
    files[path] = content
    return true
  end,
  readFile = function(path) return files[path] end,
  removeFile = function(path)
    files[path] = nil
    return true
  end,
  fileExists = function(path) return files[path] ~= nil end,
  listDir = function()
    local names = {}
    for path in pairs(files) do
      if path:sub(1, #panelDataDir + 1) == panelDataDir .. "/" then
        names[#names + 1] = path:sub(#panelDataDir + 2)
      end
    end
    return names
  end,
  fileInfo = function(path)
    if files[path] == nil then return nil, "missing" end
    return { size = #files[path], mtime = os.time(), isDir = false }
  end,
  runAsync = function(argv) runCalls[#runCalls + 1] = argv end,
}

dofile("panel.luau")

local function walk(node, out)
  if type(node) ~= "table" then return out end
  out = out or {}
  out[#out + 1] = node
  if type(node.children) == "table" then
    for _, child in ipairs(node.children) do walk(child, out) end
  end
  return out
end

local function renderStatus(nextStatus)
  stateValues["9router-observer.status"] = nextStatus
  if watchStatus then watchStatus(nextStatus) end
  return rendered
end

local function allText(tree)
  local parts = {}
  for _, node in ipairs(walk(tree, {})) do
    local opts = node.opts or {}
    if type(opts.text) == "string" then parts[#parts + 1] = opts.text end
    if type(opts.tooltip) == "string" then parts[#parts + 1] = opts.tooltip end
  end
  return table.concat(parts, "\n")
end

local function findNode(tree, predicate)
  for _, node in ipairs(walk(tree, {})) do
    if predicate(node) then return node end
  end
  return nil
end

local function findButton(tree, text)
  return findNode(tree, function(node)
    return node.type == "button" and node.opts and node.opts.text == text
  end)
end

local function findButtonByGlyph(tree, glyph)
  return findNode(tree, function(node)
    return node.type == "button" and node.opts and node.opts.glyph == glyph
  end)
end

local function click(node)
  assertTrue(node ~= nil, "expected clickable node")
  local handler = node.opts.onClick
  if type(handler) == "function" then
    handler()
  elseif type(handler) == "string" then
    assertTrue(type(_G[handler]) == "function", "named handler " .. handler .. " exists")
    _G[handler]()
  end
end

local function resetOutputs()
  commandSets = {}
  activeTabSets = {}
  runCalls = {}
end

-- 1. Auth setup states keep the fresh setup form and never show fabricated data.
onOpen({})
assertTrue(wantsSecondTicks, "open panel subscribes to seconds ticks")
local initialText = allText(rendered)
assertTrue(initialText:find("9Router Observer", 1, true) ~= nil, "panel title")
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) ~= nil, "password input shown for setup")
assertEqual(findButton(rendered, "Activity"), nil, "tabs are not shown before connection")

stateValues["9router-observer.status"] = {
  status = "unconfigured", reason = "Enter a password to connect",
  base_url = "http://localhost:20128", auth_mode = "password",
  remember_password = false, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
}
onOpen({})
onPasswordChange("panel-password-secret")
onLogin()
assertEqual(commandSets[#commandSets].action, "login", "login command sent")
assertEqual(commandSets[#commandSets].password, nil, "password absent from shared command state")
assertTrue(type(commandSets[#commandSets].handoff) == "string", "handoff filename passed in command")
assertTrue(commandSets[#commandSets].expires_at > commandSets[#commandSets].issued_at,
  "handoff command carries bounded expiry")
assertEqual(files[panelDataDir .. "/" .. commandSets[#commandSets].handoff],
  "http://localhost:20128\npanel-password-secret",
  "password stored in one-shot handoff file bound to shown server")
assertTrue(not allText(rendered):find("panel-password-secret", 1, true), "password not rendered")

resetOutputs()
stateValues["9router-observer.status"] = {
  status = "connection_error", reason = "Unable to reach 9Router",
  base_url = "http://localhost:20128", auth_mode = "password",
  remember_password = false, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
}
renderStatus(stateValues["9router-observer.status"])
assertTrue(allText(rendered):find("Unable to reach 9Router", 1, true) ~= nil, "connection failure reason shown")
click(findButton(rendered, "Retry"))
assertEqual(commandSets[1].action, "retry", "retry command sent")

-- 1b. A transient secret-store failure stays distinct from fresh setup and allows manual sign-in.
resetOutputs()
stateValues["9router-observer.status"] = {
  status = "storage_error", reason = "Waiting for the system secret store",
  storage_warning = "Could not read the remembered password from the system secret store",
  storage_status = "failed",
  base_url = "http://localhost:20128", auth_mode = "password",
  remember_password = true, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
}
renderStatus(stateValues["9router-observer.status"])
local storageText = allText(rendered)
assertTrue(storageText:find("Storage unavailable", 1, true) ~= nil, "storage error status shown")
assertTrue(storageText:find("Waiting for the system secret store", 1, true) ~= nil, "storage error reason shown")
assertTrue(storageText:find("Could not read the remembered password", 1, true) ~= nil, "storage warning shown")
assertTrue(storageText:find("Setup needed", 1, true) == nil, "storage error does not claim setup is needed")
local storageInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
assertTrue(storageInput ~= nil and storageInput.opts.enabled == true, "manual password input stays enabled")
local storageSignIn = findButton(rendered, "Sign in")
assertTrue(storageSignIn ~= nil and storageSignIn.opts.enabled == true, "manual sign in stays enabled")
local storageRetry = findButton(rendered, "Retry")
assertTrue(storageRetry ~= nil, "retry control shown for storage error")
click(storageRetry)
assertEqual(commandSets[1].action, "retry", "storage retry command sent")

-- 2. Connected without data shows tabs and explicit unavailable states, not zeros.
resetOutputs()
local unavailableState = {
  status = "connected", base_url = "http://localhost:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = false, display_model = "", last_model = "", last_provider = "",
  active_requests = {}, recent_requests = {}, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
  quota_fetched_at = nil, last_fetch_at = nil,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(unavailableState)
local connectedText = allText(rendered)
assertTrue(connectedText:find("Activity", 1, true) ~= nil, "activity tab shown")
assertTrue(connectedText:find("Models", 1, true) ~= nil, "models tab shown")
assertTrue(connectedText:find("Quota Tracker", 1, true) ~= nil, "quotas tab shown")
assertTrue(connectedText:find("Unavailable", 1, true) ~= nil, "unavailable data labelled")
assertTrue(connectedText:find("$0.00", 1, true) == nil, "never-fetched cost not shown as zero")
assertTrue(connectedText:find("0 reqs", 1, true) == nil, "never-fetched requests not shown as zero")
assertTrue(connectedText:find("No requests yet", 1, true) == nil, "unavailable activity not shown as no requests")

click(findButton(rendered, "Models"))
assertEqual(activeTabSets[#activeTabSets], "models", "models tab writes active tab state")
local modelsUnavailable = allText(rendered)
assertTrue(modelsUnavailable:find("Usage data unavailable.", 1, true) ~= nil, "models unavailable state")
assertTrue(modelsUnavailable:find("$0.00", 1, true) == nil, "unfetched models show no cost zero")

click(findButton(rendered, "Quota Tracker"))
assertEqual(activeTabSets[#activeTabSets], "quotas", "quotas tab writes active tab state")
local quotasUnavailable = allText(rendered)
assertTrue(quotasUnavailable:find("Quota data unavailable.", 1, true) ~= nil, "quotas unavailable state")
assertTrue(quotasUnavailable:find("No quota data reported", 1, true) == nil, "unfetched quotas not shown as no quotas")

-- 3. Activity view renders live activity, period usage, recent requests and actions.
resetOutputs()
local recentIso = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 130)
local fullState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "antigravity/claude-sonnet",
  last_model = "antigravity/claude-sonnet", last_provider = "antigravity",
  last_timestamp = recentIso, last_fetch_at = os.time(),
  activity_available = true,
  active_requests = {
    { model = "claude-sonnet", provider = "antigravity", account = "work", count = 2 },
  },
  recent_requests = {
    { model = "claude-sonnet", provider = "antigravity", timestamp = recentIso,
      status = "ok", prompt_tokens = 1500, completion_tokens = 500, cached_tokens = 100, cost = 0.02 },
    { model = "gpt-5", provider = "openai", timestamp = recentIso,
      status = "error", prompt_tokens = 20, completion_tokens = 5, cached_tokens = 0, cost = 0 },
  },
  period_totals = {
    today = { requests = 12, cost = 0.5, prompt_tokens = 1500, completion_tokens = 500, cached_tokens = 100 },
    ["24h"] = { requests = 99, cost = 1.25, prompt_tokens = 2000, completion_tokens = 600, cached_tokens = 10 },
  },
  models_usage = {},
  quotas = {},
  quotas_available = false,
  quota_fetched_at = nil,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(fullState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local activityText = allText(rendered)
assertTrue(activityText:find("Request in flight", 1, true) ~= nil, "hero shows live activity")
assertTrue(activityText:find("antigravity/claude-sonnet", 1, true) ~= nil, "hero shows model")
assertTrue(activityText:find("12", 1, true) ~= nil, "today requests displayed")
assertTrue(activityText:find("~$0.500", 1, true) ~= nil, "today estimated cost displayed")
assertTrue(activityText:find("1,500", 1, true) ~= nil, "prompt tokens displayed")
assertTrue(activityText:find("ACTIVE NOW", 1, true) ~= nil, "active heading displayed")
assertTrue(activityText:find("work", 1, true) ~= nil, "active account displayed")
assertTrue(activityText:find("×2", 1, true) ~= nil, "active request count displayed")
assertTrue(activityText:find("1.5k in", 1, true) ~= nil, "recent input tokens displayed")
assertTrue(activityText:find("500 out", 1, true) ~= nil, "recent output tokens displayed")
assertTrue(activityText:find("100 cached", 1, true) ~= nil, "recent cached tokens displayed")
assertTrue(activityText:find("$0.020", 1, true) ~= nil, "recent cost displayed")
assertTrue(activityText:find("2m ago", 1, true) ~= nil, "recent age displayed")
local function assertSharedFooter(tab)
  click(findButton(rendered, tab))
  local footer = rendered.children[#rendered.children]
  assertEqual(footer.opts.key, "observer-footer", tab .. " has a footer outside its scroll area")
  assertTrue(allText(footer):find("Updated at ", 1, true) ~= nil, "footer shows the update time")
  local url = findNode(footer, function(node) return node.type == "label" and node.opts.text == fullState.base_url end)
  assertTrue(url ~= nil, "footer shows the server URL as plain text")
  assertEqual(url.opts.maxLines, 1, "long URLs stay on one line")
  assertEqual(url.opts.textAlign, "end", "footer URL is right-aligned")
  assertTrue((url.opts.flexGrow or 0) > 0, "footer reserves width for the URL")
  local timestamp = findNode(footer, function(node)
    return node.type == "label" and node.opts.text:find("Updated at ", 1, true) == 1
  end)
  assertTrue((timestamp.opts.flexGrow or 0) > 0, "a long timestamp shares available width with the URL")
  assertEqual(timestamp.opts.maxLines, 1, "a long timestamp stays on one line")
  assertEqual(findButtonByGlyph(footer, "refresh"), nil, "footer has no refresh button")
end
assertSharedFooter("Activity")
assertSharedFooter("Models")
assertSharedFooter("Quota Tracker")
assertSharedFooter("Activity")

local originalTime = os.time
os.time = function(value) return value and originalTime(value) or fullState.last_fetch_at + 60 end
update()
os.time = originalTime
local expected = os.date("%I:%M %p", fullState.last_fetch_at) .. " (1 minute ago)"
assertTrue(allText(rendered):find(expected, 1, true) ~= nil, "tick updates age using the shell clock format")

local period24h = findButton(rendered, "24h")
assertTrue(period24h ~= nil, "24h period button present")
click(period24h)
assertTrue(allText(rendered):find("99", 1, true) ~= nil, "selecting 24h updates overview")
click(findButton(rendered, "Today"))
assertTrue(allText(rendered):find("12", 1, true) ~= nil, "selecting today restores overview")

click(findButtonByGlyph(rendered, "refresh"))
assertEqual(commandSets[#commandSets].action, "refresh", "refresh button sends refresh command")
click(findButtonByGlyph(rendered, "x"))
assertTrue(closed == true, "close button closes panel")

-- Connected header shows icon actions in order.
local actions = findNode(rendered, function(node) return node.opts.key == "observer-header-actions" end).children
for index, glyph in ipairs({ "home", "lock", "door", "settings", "x" }) do
  assertEqual(actions[index].opts.glyph, glyph, "header action order")
  assertEqual(actions[index].opts.text, nil, "header action is icon-only")
end
local openDashboardButton = findButtonByGlyph(rendered, "home")
assertEqual(openDashboardButton.opts.tooltip, "Open dashboard", "home button identifies its action")
click(openDashboardButton)
assertEqual(runCalls[#runCalls][1], "xdg-open", "open dashboard uses xdg-open")
assertEqual(runCalls[#runCalls][2], "https://vps.example:20128/dashboard/usage", "open dashboard URL")
local logoutButton = findButtonByGlyph(rendered, "door")
assertEqual(logoutButton.opts.tooltip, "Log out", "door button identifies its action")
click(logoutButton)
assertEqual(commandSets[#commandSets].action, "logout", "logout button sends logout command")

-- 3b. Connected password mode offers explicit masked password update without logout.
resetOutputs()
local updateState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = true, show_model_label = true,
  busy = false, display_model = "", last_model = "", last_provider = "",
  active_requests = {}, recent_requests = {}, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
  last_fetch_at = os.time(),
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(updateState)
local passwordButton = findButtonByGlyph(rendered, "lock")
assertEqual(passwordButton.opts.text, nil, "password button is icon-only")
assertEqual(passwordButton.opts.tooltip, "Update sign-in password", "password button keeps its tooltip")
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) == nil,
  "connected panel hides password input until explicit update")
click(findButtonByGlyph(rendered, "lock"))
local updateInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
assertTrue(updateInput ~= nil, "update control reveals masked password input")
assertEqual(updateInput.opts.value, "", "update input starts empty")
assertTrue(findButton(rendered, "Update password") ~= nil, "update submit control visible")
assertTrue(findButton(rendered, "Activity") ~= nil, "tabs preserved while update form open")
assertTrue(findButtonByGlyph(rendered, "door") ~= nil, "logout remains a separate control")
assertTrue(allText(rendered):find("without signing out", 1, true) ~= nil, "update hint explains re-sign-in")

onPasswordChange("cancel-update-secret")
click(findButton(rendered, "Cancel"))
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) == nil,
  "cancel closes update form")
assertTrue(not allText(rendered):find("cancel-update-secret", 1, true), "cancelled password not rendered")
assertEqual(#commandSets, 0, "cancel sends no command")

click(findButtonByGlyph(rendered, "lock"))
click(findButton(rendered, "Update password"))
assertTrue(allText(rendered):find("Enter a password to sign in.", 1, true) ~= nil,
  "empty update reports password requirement")
assertEqual(#commandSets, 0, "empty update sends no command")

local replacementSecret = "rotated-panel-password-secret"
onPasswordChange(replacementSecret)
click(findButton(rendered, "Update password"))
assertEqual(commandSets[#commandSets].action, "login", "update uses existing login command")
assertEqual(commandSets[#commandSets].password, nil, "update keeps password out of shared state")
assertEqual(files[panelDataDir .. "/" .. commandSets[#commandSets].handoff],
  "https://vps.example:20128\n" .. replacementSecret,
  "update writes replacement password bound to shown server")
assertEqual(#commandSets, 1, "update never sends logout")
assertTrue(not allText(rendered):find(replacementSecret, 1, true), "replacement password not rendered")
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) == nil,
  "update form closes after submit")
renderStatus(updateState)
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) == nil,
  "update form stays closed on connected refresh")
assertTrue(findButton(rendered, "Activity") ~= nil, "connected views preserved after update")
resetOutputs()
openedSettings = false
click(findButtonByGlyph(rendered, "settings"))
assertTrue(openedSettings == true, "open settings preserved in connected update mode")

local cliConnected = {}
for key, value in pairs(updateState) do cliConnected[key] = value end
cliConnected.auth_mode = "cli_token"
renderStatus(cliConnected)
assertTrue(findButtonByGlyph(rendered, "lock") == nil,
  "CLI token mode does not offer password update")

-- 3c. A status transition hiding the update form clears its secret, input key and error.
resetOutputs()
renderStatus(updateState)
click(findButtonByGlyph(rendered, "lock"))
onPasswordChange("hidden-transition-secret")
local transitionInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
local keyBeforeTransition = tonumber(tostring(transitionInput.opts.key):match("(%d+)$"))
local connectionErrorState = {}
for key, value in pairs(updateState) do connectionErrorState[key] = value end
connectionErrorState.status = "connection_error"
connectionErrorState.reason = "Unable to reach 9Router"
renderStatus(connectionErrorState)
local setupInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
assertTrue(setupInput ~= nil, "setup form shown after connected state transition")
local keyAfterTransition = tonumber(tostring(setupInput.opts.key):match("(%d+)$"))
assertTrue(keyAfterTransition ~= keyBeforeTransition, "password input key bumps on status transition")
assertEqual(setupInput.opts.value, "", "setup input starts empty after transition")
assertTrue(not allText(rendered):find("hidden-transition-secret", 1, true), "hidden transition secret is not rendered")
click(findButton(rendered, "Sign in"))
assertEqual(#commandSets, 0, "hidden transition secret is not submitted")
assertTrue(allText(rendered):find("Enter a password to sign in.", 1, true) ~= nil,
  "empty visible setup field reports password requirement")

resetOutputs()
renderStatus(updateState)
click(findButtonByGlyph(rendered, "lock"))
click(findButton(rendered, "Update password"))
assertTrue(allText(rendered):find("Enter a password to sign in.", 1, true) ~= nil,
  "empty update form shows its error")
renderStatus(connectionErrorState)
assertTrue(allText(rendered):find("Enter a password to sign in.", 1, true) == nil,
  "status transition clears stale update form error")
renderStatus(fullState)

-- 4. Models tab renders model breakdown and switches periods, distinguishing unavailable.
resetOutputs()
fullState.models_usage = {
  today = {
    { model = "claude-sonnet", provider = "antigravity", requests = 10, prompt_tokens = 1500,
      completion_tokens = 500, cached_tokens = 100, cost = 0.42, last_used = recentIso },
    { model = "gpt-5", provider = "openai", requests = 2, prompt_tokens = 20,
      completion_tokens = 5, cached_tokens = 0, cost = 0.01, last_used = recentIso },
  },
  ["24h"] = {
    { model = "gpt-5", provider = "openai", requests = 5, prompt_tokens = 100,
      completion_tokens = 50, cached_tokens = 0, cost = 0.3, last_used = recentIso },
  },
  ["7d"] = {},
  ["30d"] = { { model = "zero-period-model", provider = "openai", requests = 1, prompt_tokens = 0,
    completion_tokens = 0, cached_tokens = 0, cost = 0, last_used = recentIso } },
}
fullState.period_totals["7d"] = { requests = 0, cost = 0, prompt_tokens = 0, completion_tokens = 0, cached_tokens = 0 }
click(findButton(rendered, "Models"))
local modelsText = allText(rendered)
assertTrue(modelsText:find("Model usage", 1, true) ~= nil, "models heading")
assertTrue(modelsText:find("claude-sonnet", 1, true) ~= nil, "model name shown")
assertTrue(modelsText:find("antigravity", 1, true) ~= nil, "model provider shown")
assertTrue(modelsText:find("10 reqs", 1, true) ~= nil, "model request count shown")
assertTrue(modelsText:find("$0.420", 1, true) ~= nil, "model cost shown")
click(findButton(rendered, "24h"))
local models24Text = allText(rendered)
assertTrue(models24Text:find("gpt-5", 1, true) ~= nil, "period switch shows 24h models")
assertTrue(models24Text:find("5 reqs", 1, true) ~= nil, "24h model requests shown")
assertTrue(models24Text:find("claude-sonnet", 1, true) == nil, "today models not shown in 24h")
click(findButton(rendered, "7d"))
assertTrue(allText(rendered):find("No model usage recorded in this period.", 1, true) ~= nil, "fetched empty period says no models")
click(findButton(rendered, "60d"))
assertTrue(allText(rendered):find("Usage data unavailable.", 1, true) ~= nil, "unfetched model period stays unavailable")
assertTrue(allText(rendered):find("$0.00", 1, true) == nil, "unfetched model period shows no zero cost")

-- 5. Quotas tab renders active accounts, aggregation, filter and unavailable account.
resetOutputs()
fullState.quotas_available = true
fullState.quotas = {
  { id = "a1", provider = "antigravity", name = "Antigravity Work", plan = "Pro", available = true,
    quotas = {
      { id = "gemini_session", display_name = "Gemini (5h)", used = 40, total = 100,
        remaining_percentage = 60, reset_at = "", unlimited = false },
      { id = "claude_gpt_session", display_name = "Claude & GPT (5h)", used = 90, total = 100,
        remaining_percentage = 10, reset_at = "", unlimited = false },
      { id = "unlimited", display_name = "Unlimited Pool", used = 0, total = 1000,
        remaining_percentage = 100, reset_at = "", unlimited = true },
    } },
  { id = "b1", provider = "openai", name = "OpenAI Personal", plan = "", available = false, quotas = {} },
  { id = "d1", provider = "antigravity", name = "Antigravity Backup", plan = "Free", available = true,
    quotas = { { id = "gemini_session", display_name = "Gemini (5h)", used = 5, total = 100,
      remaining_percentage = 95, reset_at = "", unlimited = false } } },
  { id = "e1", provider = "openai", name = "OpenAI Empty", plan = "Team", available = true, quotas = {} },
}
click(findButton(rendered, "Quota Tracker"))
local quotaText = allText(rendered)
assertTrue(quotaText:find("PROVIDER QUOTAS", 1, true) ~= nil, "quota heading")
assertTrue(quotaText:find("Antigravity Work", 1, true) ~= nil, "quota account name")
assertTrue(quotaText:find("PRO", 1, true) ~= nil, "quota plan uppercase")
assertTrue(quotaText:find("Gemini (5h)", 1, true) ~= nil, "quota display name")
assertTrue(quotaText:find("60%", 1, true) ~= nil, "quota remaining percentage")
assertTrue(quotaText:find("40 / 100 used", 1, true) ~= nil, "quota used/total detail")
assertTrue(quotaText:find("Unlimited", 1, true) ~= nil, "unlimited quota labelled")
assertTrue(quotaText:find("Quota unavailable for this account.", 1, true) ~= nil, "failed account unavailable")
assertTrue(quotaText:find("No quota data reported for active accounts.", 1, true) ~= nil, "empty successful account message")

-- Filter dropdown only appears when multiple providers exist.
local selectNode = findNode(rendered, function(node) return node.type == "select" end)
assertTrue(selectNode ~= nil, "provider filter shown")
assertEqual(selectNode.opts.options[1], "All providers", "filter includes all option")
assertEqual(selectNode.opts.options[2], "Antigravity", "filter includes provider label")
assertEqual(selectNode.opts.options[3], "Openai", "filter includes second provider")
selectNode.opts.onChange(1)
local filteredText = allText(rendered)
assertTrue(filteredText:find("Antigravity Work", 1, true) ~= nil, "filtered shows selected provider")
assertTrue(filteredText:find("Antigravity Backup", 1, true) ~= nil, "filtered keeps provider accounts")
assertTrue(filteredText:find("OpenAI Personal", 1, true) == nil, "filtered hides other provider")
assertTrue(allText(rendered):find("Quota unavailable for this account.", 1, true) == nil, "filtered hides other provider failure")
-- Reset filter to all.
selectNode = findNode(rendered, function(node) return node.type == "select" end)
selectNode.opts.onChange(0)
assertTrue(allText(rendered):find("OpenAI Personal", 1, true) ~= nil, "all providers filter restored")

-- Quota refresh control targets quota-only refresh even on quota tab.
resetOutputs()
local quotaRefresh = findButtonByGlyph(rendered, "refresh")
assertEqual(findButton(rendered, "Refresh"), nil, "quota view has no duplicate refresh button")
assertTrue(quotaRefresh ~= nil, "quota view has refresh button")
click(quotaRefresh)
assertEqual(commandSets[#commandSets].action, "refresh_quotas", "quota refresh sends quota-only command")

-- 6. IPC navigation and actions mirror Monitor controls.
resetOutputs()
onIpc("set-tab", "models")
assertTrue(allText(rendered):find("Model usage", 1, true) ~= nil, "IPC set-tab models")
onIpc("next-tab", nil)
assertTrue(allText(rendered):find("PROVIDER QUOTAS", 1, true) ~= nil, "IPC next-tab quotas")
onIpc("prev-tab", nil)
assertTrue(allText(rendered):find("Model usage", 1, true) ~= nil, "IPC prev-tab models")
onIpc("activity", nil)
assertTrue(allText(rendered):find("Request in flight", 1, true) ~= nil, "IPC direct activity tab")
onIpc("refresh", nil)
assertEqual(commandSets[#commandSets].action, "refresh", "IPC refresh action")
onIpc("open-dashboard", nil)
assertEqual(runCalls[#runCalls][2], "https://vps.example:20128/dashboard/usage", "IPC open-dashboard action")
onIpc("logout", nil)
assertEqual(commandSets[#commandSets].action, "logout", "IPC logout action")

-- Saved active tab is restored when the panel opens.
resetOutputs()
stateValues["9router-observer.active_tab"] = "quotas"
onOpen({})
assertTrue(allText(rendered):find("PROVIDER QUOTAS", 1, true) ~= nil, "saved active tab restored on open")

-- 7. Stale last-known data is visibly marked stale with reasons while never
-- presenting stale activity as currently running.
resetOutputs()
local staleState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "antigravity/claude-sonnet",
  last_model = "antigravity/claude-sonnet", last_provider = "antigravity",
  last_timestamp = recentIso, last_fetch_at = os.time(),
  activity_available = true, activity_freshness = "stale",
  activity_reason = "Activity stream stalled",
  active_requests = {},
  recent_requests = {
    { model = "claude-sonnet", provider = "antigravity", timestamp = recentIso,
      status = "ok", prompt_tokens = 1500, completion_tokens = 500, cached_tokens = 100, cost = 0.02 },
  },
  period_totals = {
    today = { requests = 12, cost = 0.5, prompt_tokens = 1500, completion_tokens = 500, cached_tokens = 100 },
  },
  models_usage = {},
  period_freshness = { today = "stale" },
  usage_freshness = "stale",
  usage_reason = "Timed out waiting for usage data",
  quotas_available = true,
  quotas_freshness = "stale",
  quotas_reason = "Some quota accounts could not be refreshed",
  quotas = {
    { id = "a1", provider = "antigravity", name = "Antigravity Work", plan = "Pro",
      available = true, freshness = "stale", stale = true,
      quotas = { { id = "gemini_session", display_name = "Gemini (5h)", used = 40, total = 100,
        remaining_percentage = 60, reset_at = "", unlimited = false } } },
  },
  quota_fetched_at = os.time(),
  reconnecting = true,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(staleState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local staleActivityText = allText(rendered)
assertTrue(staleActivityText:find("Reconnecting…", 1, true) ~= nil, "panel shows reconnecting banner")
assertTrue(staleActivityText:find("Activity is stale: Activity stream stalled", 1, true) ~= nil,
  "panel shows activity stale reason")
assertTrue(staleActivityText:find("Usage is stale: Timed out waiting for usage data", 1, true) ~= nil,
  "panel shows usage stale reason")
assertTrue(staleActivityText:find("Quotas are stale: Some quota accounts could not be refreshed", 1, true) ~= nil,
  "panel shows quota stale reason")
assertTrue(staleActivityText:find("Request in flight", 1, true) == nil,
  "stale activity is not shown as running")
assertTrue(staleActivityText:find("Stale", 1, true) ~= nil, "overview marks stale usage")
assertTrue(staleActivityText:find("12", 1, true) ~= nil, "stale last-known usage value visible")
assertTrue(staleActivityText:find("claude-sonnet", 1, true) ~= nil, "stale last model visible")

click(findButton(rendered, "Models"))
local staleModelsText = allText(rendered)
assertTrue(staleModelsText:find("Stale", 1, true) ~= nil, "models view marks stale usage")

click(findButton(rendered, "Quota Tracker"))
local staleQuotaText = allText(rendered)
assertTrue(staleQuotaText:find("Gemini (5h)", 1, true) ~= nil, "stale last-known quota value visible")
assertTrue(staleQuotaText:find("Stale", 1, true) ~= nil, "stale account marked stale")

-- Reconnecting hides busy/active activity even before activity itself is stale.
resetOutputs()
local reconnectingFreshState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "antigravity/claude-sonnet",
  last_model = "antigravity/claude-sonnet", last_provider = "antigravity",
  last_timestamp = recentIso, last_fetch_at = os.time(),
  activity_available = true, activity_freshness = "fresh",
  activity_reconnecting = true,
  active_requests = {
    { model = "claude-sonnet", provider = "antigravity", account = "work", count = 2 },
  },
  recent_requests = {},
  period_totals = {}, models_usage = {},
  usage_freshness = "fresh",
  quotas_available = false, quotas_freshness = "unavailable", quotas = {},
  reconnecting = true,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(reconnectingFreshState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local reconnectingFreshText = allText(rendered)
assertTrue(reconnectingFreshText:find("Reconnecting…", 1, true) ~= nil,
  "panel shows reconnecting state")
assertTrue(reconnectingFreshText:find("Request in flight", 1, true) == nil,
  "reconnecting panel does not show busy activity")
assertTrue(reconnectingFreshText:find("ACTIVE NOW", 1, true) == nil,
  "reconnecting panel hides active request list")

-- Masked REST fallback active display_model must not leak into the hero.
resetOutputs()
local maskedFallbackState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "fallback-active-model",
  last_model = "vendor/genuine-last-model", last_provider = "vendor",
  last_timestamp = recentIso, last_fetch_at = os.time(),
  activity_available = true, activity_freshness = "fresh",
  activity_reconnecting = true,
  active_requests = {
    { model = "fallback-active-model", provider = "vendor", account = "work", count = 1 },
  },
  recent_requests = {},
  period_totals = {}, models_usage = {},
  usage_freshness = "fresh",
  quotas_available = false, quotas_freshness = "unavailable", quotas = {},
  reconnecting = true,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(maskedFallbackState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local maskedFallbackText = allText(rendered)
assertTrue(maskedFallbackText:find("vendor/genuine-last-model", 1, true) ~= nil,
  "masked panel hero uses genuine last model")
assertTrue(maskedFallbackText:find("fallback-active-model", 1, true) == nil,
  "masked panel hero does not leak fallback display model")

-- Usage/quota retries with a healthy stream keep live activity in the panel.
resetOutputs()
local quotaOnlyRetryState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "antigravity/claude-sonnet",
  last_model = "antigravity/claude-sonnet", last_provider = "antigravity",
  last_timestamp = recentIso, last_fetch_at = os.time(),
  activity_available = true, activity_freshness = "fresh",
  activity_reconnecting = false,
  active_requests = {
    { model = "claude-sonnet", provider = "antigravity", account = "work", count = 2 },
  },
  recent_requests = {},
  period_totals = {}, models_usage = {},
  usage_freshness = "stale", usage_reason = "Unable to reach 9Router",
  quotas_available = true, quotas_freshness = "stale",
  quotas_reason = "Unable to reach 9Router",
  quotas = { { id = "a1", provider = "antigravity", name = "Antigravity Work",
    available = true, freshness = "stale", stale = true, quotas = {} } },
  reconnecting = true,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(quotaOnlyRetryState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local quotaOnlyRetryText = allText(rendered)
assertTrue(quotaOnlyRetryText:find("Reconnecting…", 1, true) ~= nil,
  "global retry state still shows reconnecting banner")
assertTrue(quotaOnlyRetryText:find("Request in flight", 1, true) ~= nil,
  "healthy stream keeps live activity in panel")
assertTrue(quotaOnlyRetryText:find("ACTIVE NOW", 1, true) ~= nil,
  "healthy stream keeps active request list in panel")

click(findButton(rendered, "Activity"))
local recoveredStatus = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = true, display_model = "openai/gpt-5", last_model = "openai/gpt-5",
  last_provider = "openai", activity_available = true, activity_freshness = "fresh",
  active_requests = { { model = "openai/gpt-5", provider = "openai", count = 1 } },
  recent_requests = {}, period_totals = {}, models_usage = {},
  usage_freshness = "fresh", quotas_available = false, quotas_freshness = "unavailable",
  quotas = {}, reconnecting = false,
}
renderStatus(recoveredStatus)
local recoveredText = allText(rendered)
assertTrue(recoveredText:find("Reconnecting…", 1, true) == nil, "fresh state clears reconnecting banner")
assertTrue(recoveredText:find("Request in flight", 1, true) ~= nil, "fresh state shows live activity")

-- A partial first usage refresh keeps valid period data visible and stale,
-- not unavailable, with the failure reason detailed.
resetOutputs()
local activityFetchTime = os.time() - 3600
local usagePeriodTime = os.time() - 7200
local partialFirstUsageState = {
  status = "connected", base_url = "https://vps.example:20128",
  auth_mode = "password", remember_password = false, show_model_label = true,
  busy = false, display_model = "openai/gpt-5",
  last_model = "openai/gpt-5", last_provider = "openai",
  last_timestamp = recentIso, last_fetch_at = activityFetchTime,
  activity_available = true, activity_freshness = "fresh",
  active_requests = {}, recent_requests = {},
  period_totals = {
    today = { requests = 427, cost = 0.25, prompt_tokens = 1200, completion_tokens = 300, cached_tokens = 10 },
  },
  models_usage = { today = {} },
  period_freshness = { today = "fresh" },
  period_updated_at = { today = usagePeriodTime },
  usage_freshness = "stale",
  usage_reason = "Invalid usage response",
  usage_updated_at = nil,
  quotas_available = false,
  quotas_freshness = "unavailable",
  quotas = {},
  reconnecting = true,
}
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(partialFirstUsageState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local partialFirstText = allText(rendered)
assertTrue(partialFirstText:find("Usage is stale: Invalid usage response", 1, true) ~= nil,
  "partial first usage shows stale detail reason")
assertTrue(partialFirstText:find("427", 1, true) ~= nil,
  "partial first usage keeps retained period value visible")
assertTrue(partialFirstText:find("Usage data unavailable.", 1, true) == nil,
  "partial first usage with retained period is not shown as unavailable")
local expectedUsageClock = os.date("%H:%M:%S", usagePeriodTime)
local wrongActivityClock = os.date("%H:%M:%S", activityFetchTime)
assertTrue(partialFirstText:find("last updated " .. expectedUsageClock, 1, true) ~= nil,
  "usage stale banner uses selected period update time when aggregate time is unset")
assertTrue(partialFirstText:find("last updated " .. wrongActivityClock, 1, true) == nil,
  "usage stale banner does not fall back to activity last_fetch_at")

resetOutputs()
local partialNoTimestampState = {}
for key, value in pairs(partialFirstUsageState) do partialNoTimestampState[key] = value end
partialNoTimestampState.period_updated_at = {}
partialNoTimestampState.last_fetch_at = activityFetchTime
renderStatus(partialNoTimestampState)
if findButton(rendered, "Activity") then click(findButton(rendered, "Activity")) end
local partialNoTimestampText = allText(rendered)
assertTrue(partialNoTimestampText:find("Usage is stale: Invalid usage response", 1, true) ~= nil,
  "usage stale detail remains visible without usage timestamp")
assertTrue(partialNoTimestampText:find("last updated " .. wrongActivityClock, 1, true) == nil,
  "usage stale detail never borrows activity last_fetch_at")

resetOutputs()
local modelsFallbackState = {}
for key, value in pairs(partialFirstUsageState) do modelsFallbackState[key] = value end
local todayTime = os.time() - 7200
local modelsPeriodTime = os.time() - 1800
modelsFallbackState.period_updated_at = { today = todayTime, ["7d"] = modelsPeriodTime }
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(modelsFallbackState)
if findButton(rendered, "Models") then click(findButton(rendered, "Models")) end
click(findButton(rendered, "7d"))
local modelsFallbackText = allText(rendered)
local expectedModelsClock = os.date("%H:%M:%S", modelsPeriodTime)
local wrongOverviewClock = os.date("%H:%M:%S", todayTime)
assertTrue(modelsFallbackText:find("last updated " .. expectedModelsClock, 1, true) ~= nil,
  "usage stale banner fallback uses visible Models tab selected period")
assertTrue(modelsFallbackText:find("last updated " .. wrongOverviewClock, 1, true) == nil,
  "usage stale banner fallback does not use hidden overview period")

-- Simulate Noctalia API 43 queued callback dispatch: events identify a widget
-- by its rendered node path, and dispatch resolves the latest render's node and
-- handler at that path. Rekeying a node/container changes the path so a queued
-- old event cannot resolve to a newer handler.
local function pathSegment(child, typeCounts)
  local opts = child.opts or {}
  if opts.key ~= nil then return "key:" .. tostring(opts.key) end
  local kind = tostring(child.type)
  local count = (typeCounts[kind] or 0) + 1
  typeCounts[kind] = count
  return "type:" .. kind .. ":" .. tostring(count)
end
local function findNodePath(root, predicate)
  local function walk(node, path)
    if predicate(node) then return path end
    local typeCounts = {}
    for _, child in ipairs(node.children or {}) do
      local segment = pathSegment(child, typeCounts)
      local nextPath = {}
      for index = 1, #path do nextPath[index] = path[index] end
      nextPath[#nextPath + 1] = segment
      local found = walk(child, nextPath)
      if found ~= nil then return found end
    end
    return nil
  end
  return walk(root, {})
end
local function nodeAtPath(root, path)
  if type(path) ~= "table" then return nil end
  local node = root
  for _, target in ipairs(path) do
    local nextNode = nil
    local typeCounts = {}
    for _, child in ipairs(node.children or {}) do
      local segment = pathSegment(child, typeCounts)
      if segment == target then
        nextNode = child
        break
      end
    end
    if nextNode == nil then return nil end
    node = nextNode
  end
  return node
end
local function dispatchQueuedClick(root, path)
  local target = nodeAtPath(root, path)
  if target == nil or type(target.opts) ~= "table" then return false end
  local handler = target.opts.onClick
  if type(handler) == "function" then
    handler()
    return true
  elseif type(handler) == "string" and type(_G[handler]) == "function" then
    _G[handler]()
    return true
  end
  return false
end
local function dispatchQueuedSubmit(root, path, payload)
  local target = nodeAtPath(root, path)
  if target == nil or type(target.opts) ~= "table" then return false end
  local handler = target.opts.onSubmit
  if type(handler) == "function" then
    handler(payload)
    return true
  elseif type(handler) == "string" and type(_G[handler]) == "function" then
    _G[handler](payload)
    return true
  end
  return false
end

-- 5. Any base_url change clears and rekeys the password draft, including
-- disconnected setup forms, and rejects delayed events from the old form so an
-- A password cannot be submitted to B.
resetOutputs()
local function disconnectedStatus(base, statusName)
  return {
    status = statusName or "unconfigured",
    reason = statusName == "connection_error" and "Unable to reach 9Router" or "Enter a password to connect",
    base_url = base, auth_mode = "password", remember_password = false,
    activity_available = false, period_totals = {}, models_usage = {}, quotas = {},
    quotas_available = false,
  }
end
local function triggerInput(node, value)
  assertTrue(node ~= nil, "expected input node")
  local handler = node and node.opts and node.opts.onChange
  if type(handler) == "function" then
    handler(value)
  elseif type(handler) == "string" then
    assertTrue(type(_G[handler]) == "function", "named handler " .. handler .. " exists")
    _G[handler](value)
  else
    error("input has no change handler")
  end
end
stateValues["9router-observer.active_tab"] = "activity"
renderStatus(disconnectedStatus("http://a.example:20128", "unconfigured"))
local aInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
local aSubmit = findButton(rendered, "Sign in")
local aSubmitPath = findNodePath(rendered, function(node) return node == aSubmit end)
local aInputPath = findNodePath(rendered, function(node) return node == aInput end)
local aForm = findNode(rendered, function(node)
  return node.type == "column" and type(node.opts.key) == "string"
    and node.opts.key:find("observer-password-form", 1, true) ~= nil
end)
assertTrue(aInput ~= nil and aSubmit ~= nil and aForm ~= nil, "disconnected A form rendered")
assertTrue(aSubmit.opts.key ~= nil, "A submit node carries a rekeyable node key")
triggerInput(aInput, "server-a-draft-secret")
renderStatus(disconnectedStatus("http://b.example:20128", "connection_error"))
local bInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
local bSubmit = findButton(rendered, "Sign in")
local bForm = findNode(rendered, function(node)
  return node.type == "column" and type(node.opts.key) == "string"
    and node.opts.key:find("observer-password-form", 1, true) ~= nil
end)
assertTrue(bInput ~= nil and bSubmit ~= nil and bForm ~= nil, "disconnected B form rendered")
assertTrue(bInput.opts.key ~= aInput.opts.key, "base URL change rekeys the password input")
assertTrue(bSubmit.opts.key ~= nil and bSubmit.opts.key ~= aSubmit.opts.key,
  "base URL change rekeys the submit node")
assertTrue(bForm.opts.key ~= aForm.opts.key, "base URL change rekeys the form container")
assertEqual(bInput.opts.value, "", "base URL change empties the visible draft")
assertTrue(not allText(rendered):find("server-a-draft-secret", 1, true), "old draft not rendered after base URL change")
-- Queued old A input/submit node paths no longer resolve in the latest render.
local oldInputTarget = nodeAtPath(rendered, aInputPath)
assertEqual(oldInputTarget, nil, "queued old A input path is invalid after base URL rekey")
triggerInput(aInput, "old-a-input-event-secret")
dispatchQueuedClick(rendered, aSubmitPath)
assertEqual(#commandSets, 0, "old A submit event is ignored after switching to B")
click(findButton(rendered, "Sign in"))
assertEqual(#commandSets, 0, "old A change event did not repopulate the B draft")
assertTrue(allText(rendered):find("Enter a password to sign in.", 1, true) ~= nil,
  "empty B form still reports password required")

-- A new B draft is not submitted by a queued old A submit path resolving to the
-- latest render's B submit node.
triggerInput(bInput, "server-b-draft-secret")
triggerInput(aInput, "late-a-change-secret")
assertEqual(dispatchQueuedClick(rendered, aSubmitPath), false,
  "queued old A submit path does not resolve to the B submit node")
assertEqual(#commandSets, 0, "late A input and queued old submit cannot submit B draft")
click(findButton(rendered, "Sign in"))
assertEqual(#commandSets, 1, "current B form submits once")
assertEqual(files[panelDataDir .. "/" .. commandSets[1].handoff],
  "http://b.example:20128\nserver-b-draft-secret",
  "handoff binds the B draft only to the new server")
assertTrue(not allText(rendered):find("server-b-draft-secret", 1, true), "B draft never rendered")

-- Connected-to-connected base URL change also clears an open update draft.
resetOutputs()
local updateA = {
  status = "connected", base_url = "http://a.example:20128",
  auth_mode = "password", remember_password = true, show_model_label = true,
  busy = false, display_model = "", last_model = "", last_provider = "",
  active_requests = {}, recent_requests = {}, activity_available = false,
  period_totals = {}, models_usage = {}, quotas = {}, quotas_available = false,
}
renderStatus(updateA)
click(findButtonByGlyph(rendered, "lock"))
local updateInput = findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end)
local updateSubmit = findButton(rendered, "Update password")
local updateSubmitPath = findNodePath(rendered, function(node) return node == updateSubmit end)
local updateForm = findNode(rendered, function(node)
  return node.type == "column" and type(node.opts.key) == "string"
    and node.opts.key:find("observer-update-password-form", 1, true) ~= nil
end)
assertTrue(updateSubmit ~= nil and updateSubmit.opts.key ~= nil, "update submit carries node key")
assertTrue(updateForm ~= nil and updateForm.opts.key ~= nil, "update container carries node key")
triggerInput(updateInput, "connected-a-draft-secret")
-- Closing and reopening the update form resets the draft and rekeys its nodes.
click(findButton(rendered, "Cancel"))
click(findButtonByGlyph(rendered, "lock"))
assertEqual(nodeAtPath(rendered, updateSubmitPath), nil,
  "queued old update submit path is invalid after draft reset")
local reopenedSubmit = findButton(rendered, "Update password")
assertTrue(reopenedSubmit ~= nil and reopenedSubmit.opts.key ~= updateSubmit.opts.key,
  "draft reset rekeys update submit node")
local updateB = {}
for key, value in pairs(updateA) do updateB[key] = value end
updateB.base_url = "http://b.example:20128"
renderStatus(updateB)
assertTrue(findNode(rendered, function(node) return node.type == "input" and node.opts.password == true end) == nil,
  "connected base URL change closes the update password draft")
assertTrue(not allText(rendered):find("connected-a-draft-secret", 1, true), "old connected draft not retained")

-- 6. Auth-mode changes reset/rekey drafts, and API 43 onSubmit snapshot
-- payloads are processed only after form token/server checks run.
resetOutputs()
local sameBase = "http://mode.example:20128"
renderStatus(disconnectedStatus(sameBase, "unconfigured"))
local modeInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
local modeInputPath = findNodePath(rendered, function(node) return node == modeInput end)
local oldModeSubmit = modeInput.opts.onSubmit
triggerInput(modeInput, "mode-password-draft-secret")
local cliSame = disconnectedStatus(sameBase, "unconfigured")
cliSame.auth_mode = "cli_token"
renderStatus(cliSame)
assertEqual(findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end), nil, "auth mode change hides password form")
local backPassword = disconnectedStatus(sameBase, "unconfigured")
renderStatus(backPassword)
local backModeInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
assertTrue(backModeInput ~= nil, "switching back to password mode renders form")
assertTrue(backModeInput.opts.key ~= modeInput.opts.key,
  "auth mode change rekeys password input")
assertEqual(nodeAtPath(rendered, modeInputPath), nil,
  "queued old-mode input path is invalid after auth mode reset")
assertTrue(not allText(rendered):find("mode-password-draft-secret", 1, true),
  "auth mode change clears old draft")
if type(oldModeSubmit) == "function" then oldModeSubmit("stale-mode-payload") end
assertEqual(#commandSets, 0, "old-mode onSubmit payload is rejected before login")
click(findButton(rendered, "Sign in"))
assertEqual(#commandSets, 0, "auth mode reset did not leave a submittable password draft")

-- onSubmit carries the actual input snapshot; it must win over a stale cached
-- onChange value and submit after token/server validation.
local payloadInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
triggerInput(payloadInput, "cached-onchange-secret")
local currentPayloadInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
local currentModeInputPath = findNodePath(rendered, function(node) return node == currentPayloadInput end)
assertTrue(dispatchQueuedSubmit(rendered, currentModeInputPath, "actual-snapshot-payload-secret"),
  "current onSubmit node receives snapshot payload")
assertEqual(#commandSets, 1, "onSubmit snapshot payload submits once")
assertEqual(files[panelDataDir .. "/" .. commandSets[1].handoff],
  sameBase .. "\nactual-snapshot-payload-secret",
  "onSubmit uses actual snapshot payload rather than cached onChange draft")
assertTrue(not allText(rendered):find("actual-snapshot-payload-secret", 1, true),
  "onSubmit payload is never rendered")

-- A queued old-server onSubmit path/payload cannot submit to the new server.
resetOutputs()
local serverA = "http://a-submit.example:20128"
local serverB = "http://b-submit.example:20128"
renderStatus(disconnectedStatus(serverA, "unconfigured"))
local aSubmitInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
local aSubmitInputPath = findNodePath(rendered, function(node) return node == aSubmitInput end)
renderStatus(disconnectedStatus(serverB, "unconfigured"))
assertEqual(dispatchQueuedSubmit(rendered, aSubmitInputPath, "stale-a-onSubmit-payload"), false,
  "queued old A onSubmit path does not resolve after server change")
if type(aSubmitInput.opts.onSubmit) == "function" then
  aSubmitInput.opts.onSubmit("direct-old-a-onSubmit-payload")
end
assertEqual(#commandSets, 0, "stale A onSubmit payload cannot submit or populate B draft")
local bSubmitInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
local bSubmitPath = findNodePath(rendered, function(node) return node == bSubmitInput end)
assertTrue(dispatchQueuedSubmit(rendered, bSubmitPath, "queued-b-snapshot-payload"),
  "current B onSubmit path resolves with realistic queued payload")
assertEqual(files[panelDataDir .. "/" .. commandSets[1].handoff],
  serverB .. "\nqueued-b-snapshot-payload",
  "queued B onSubmit payload binds only to B")

-- Connected update form also consumes onSubmit payload and resets on auth mode.
resetOutputs()
renderStatus(updateA)
click(findButtonByGlyph(rendered, "lock"))
local updatePayloadInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
local updatePayloadPath = findNodePath(rendered, function(node) return node == updatePayloadInput end)
assertTrue(dispatchQueuedSubmit(rendered, updatePayloadPath, "update-snapshot-payload-secret"),
  "connected update onSubmit snapshot payload accepted")
assertEqual(files[panelDataDir .. "/" .. commandSets[#commandSets].handoff],
  "http://a.example:20128\nupdate-snapshot-payload-secret",
  "update form uses actual onSubmit payload")
resetOutputs()
renderStatus(updateA)
click(findButtonByGlyph(rendered, "lock"))
local connectedDraftInput = findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end)
triggerInput(connectedDraftInput, "connected-auth-mode-draft")
local connectedCli = {}
for key, value in pairs(updateA) do connectedCli[key] = value end
connectedCli.auth_mode = "cli_token"
renderStatus(connectedCli)
assertEqual(findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end), nil, "connected auth mode change hides update draft")
renderStatus(updateA)
assertEqual(findNode(rendered, function(node)
  return node.type == "input" and node.opts.password == true
end), nil, "auth mode reset closes update form on return to password mode")

print("observer panel tests passed")
