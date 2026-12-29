--!nonstrict
-- 9Router Observer service: fresh authentication state machine plus
-- Monitor-derived live activity, usage and quota data for the bar and panel.

local Controller = require("./observer_controller.luau")
local ObserverData = require("./observer_data.luau")
local AuthClient = require("./auth_client.luau")
local SecretStore = require("./secret_store.luau")
local LoginHandoff = require("./login_handoff.luau")

local STATUS_KEY = "9router-observer.status"
local COMMAND_KEY = "9router-observer.command"
local ACTIVE_TAB_KEY = "9router-observer.active_tab"
local TABS = { "activity", "models", "quotas" }
local VALID_TABS = { activity = true, models = true, quotas = true }
local DEFAULT_BASE_URL = "http://localhost:20128"

if type(noctalia.setUpdateInterval) == "function" then
  noctalia.setUpdateInterval(1000)
end

local dataDir = nil
do
  local ok, value = pcall(noctalia.pluginDataDir)
  if ok and type(value) == "string" and value ~= "" then dataDir = value end
end

local function run(argv, callback, timeoutMs)
  return noctalia.runAsync(argv, callback, timeoutMs)
end

local authClient = AuthClient.new({
  run = run,
  writeFile = function(path, content) return noctalia.writeFile(path, content) end,
  removeFile = function(path) return noctalia.removeFile(path) end,
  fileExists = function(path)
    if type(noctalia.fileExists) ~= "function" then return nil end
    return noctalia.fileExists(path)
  end,
  allocateExclusive = function(path, callback)
    return run({
      "/bin/sh", "-c", 'umask 077; set -C; : > "$1"', "sh", path,
    }, callback, 5000)
  end,
  listDir = function(path)
    if type(noctalia.listDir) ~= "function" then return nil, "unavailable" end
    return noctalia.listDir(path)
  end,
  fileInfo = function(path)
    if type(noctalia.fileInfo) ~= "function" then return nil, "unavailable" end
    return noctalia.fileInfo(path)
  end,
  dataDir = dataDir,
  clock = function() return os.time() end,
})

local secretStore = SecretStore.new({
  run = run,
  writeFile = function(path, content) return noctalia.writeFile(path, content) end,
  removeFile = function(path) return noctalia.removeFile(path) end,
  dataDir = dataDir,
  clock = function() return os.time() end,
})

local data = ObserverData.new({
  host = {
    getConfig = function(key) return noctalia.getConfig(key) end,
    decode = function(body)
      local json = noctalia.json
      if type(json) == "table" and type(json.decode) == "function" then
        return json.decode(body)
      end
      return nil
    end,
  },
  clock = function() return os.time() end,
  http = function(request, callback) return noctalia.http(request, callback) end,
  httpStream = function(request, onLine, onClose)
    if type(noctalia.httpStream) ~= "function" then return nil end
    return noctalia.httpStream(request, onLine, onClose)
  end,
})

local controller = Controller.new({
  host = {
    getConfig = function(key) return noctalia.getConfig(key) end,
    readFile = function(path) return noctalia.readFile(path) end,
    expandPath = function(path) return noctalia.expandPath(path) end,
    pluginDataDir = function() return dataDir end,
    fileExists = function(path)
      if type(noctalia.fileExists) ~= "function" then return nil end
      return noctalia.fileExists(path)
    end,
    writeFile = function(path, content) return noctalia.writeFile(path, content) end,
    removeFile = function(path) return noctalia.removeFile(path) end,
  },
  clock = function() return os.time() end,
  http = function(request, callback) return noctalia.http(request, callback) end,
  login = function(baseUrl, password, callback, isValid, getRateLimitDeadline)
    return authClient:login(baseUrl, password, callback, isValid, getRateLimitDeadline)
  end,
  secretStore = secretStore,
  data = data,
  publish = function(state)
    noctalia.state.set(STATUS_KEY, state)
  end,
})

local function currentTab()
  local tab = noctalia.state.get(ACTIVE_TAB_KEY)
  if type(tab) == "string" and VALID_TABS[tab] then return tab end
  return "activity"
end

local function setTab(tab)
  local normalized = tostring(tab or ""):lower():match("^%s*(.-)%s*$")
  if VALID_TABS[normalized] then
    noctalia.state.set(ACTIVE_TAB_KEY, normalized)
  end
end

local function cycleTab(step)
  local current = currentTab()
  local index = 1
  for position, tab in ipairs(TABS) do
    if tab == current then index = position end
  end
  index = ((index - 1 + step) % #TABS) + 1
  noctalia.state.set(ACTIVE_TAB_KEY, TABS[index])
end

local function handoffAdapter()
  return {
    dataDir = dataDir,
    readFile = function(path)
      if type(noctalia.readFile) ~= "function" then return nil end
      return noctalia.readFile(path)
    end,
    removeFile = function(path)
      if type(noctalia.removeFile) ~= "function" then return false end
      local ok, result = pcall(noctalia.removeFile, path)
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
end

local function openDashboard()
  local current = controller:getState()
  local base = current.base_url
  if type(base) ~= "string" or base == "" then base = DEFAULT_BASE_URL end
  noctalia.runAsync({ "xdg-open", base .. "/dashboard/usage" })
end

local function handleAction(action, payload)
  if type(action) ~= "string" then return false end
  if action == "login" then
    local activeBase = controller:getState().base_url
    local password = LoginHandoff.consume(handoffAdapter(), payload, os.time(), activeBase)
    if type(password) == "string" and password ~= "" then controller:login(password) end
  elseif action == "retry" or action == "reconnect" then
    controller:retry()
  elseif action == "refresh" then
    controller:refresh()
  elseif action == "refresh_quotas" then
    controller:refreshQuotas()
  elseif action == "logout" then
    controller:logout()
  elseif action == "open-dashboard" then
    openDashboard()
  elseif action == "set-tab" or action == "tab" then
    local tab = type(payload) == "string" and payload or nil
    if type(payload) == "table" then
      tab = payload.tab or payload.value or payload.payload or payload.target
    end
    setTab(tab)
  elseif action == "next-tab" or action == "cycle-tab" then
    cycleTab(1)
  elseif action == "prev-tab" then
    cycleTab(-1)
  elseif VALID_TABS[action] then
    setTab(action)
  else
    return false
  end
  return true
end

noctalia.state.watch(COMMAND_KEY, function(command)
  if type(command) ~= "table" or type(command.action) ~= "string" then return end
  handleAction(command.action, command)
  if command.action ~= "idle" then
    noctalia.state.set(COMMAND_KEY, { action = "idle" })
  end
end)

function onIpc(event, payload)
  local action = tostring(event or ""):lower():match("^%s*(.-)%s*$")
  handleAction(action, payload)
end

function update()
  authClient:cleanupExpired()
  controller:update()
  LoginHandoff.cleanup(handoffAdapter(), os.time())
end

function onConfigChanged()
  controller:onConfigChanged()
end

-- Delivered by Noctalia 5.5+/plugin API 48+ when logind is available.
-- Observer keeps plugin_api = 43 for compatibility, so resume is also
-- detected from wall-clock gaps and periodic retries in update().
function onSuspend()
  controller:onSuspend()
end

function onResume()
  controller:onResume()
end

function onExit()
  authClient:cleanupAll()
  LoginHandoff.cleanup(handoffAdapter(), os.time(), 0)
  controller:stop()
end

controller:start()
