--!nonstrict
-- 9Router Observer service: fresh authentication state machine for 9Router.
-- Owns password session login, optional keyring persistence, and CLI-token probing.

local Controller = require("./observer_controller.luau")
local AuthClient = require("./auth_client.luau")
local SecretStore = require("./secret_store.luau")

local STATUS_KEY = "9router-observer.status"
local COMMAND_KEY = "9router-observer.command"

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

local controller = Controller.new({
  host = {
    getConfig = function(key) return noctalia.getConfig(key) end,
    readFile = function(path) return noctalia.readFile(path) end,
    expandPath = function(path) return noctalia.expandPath(path) end,
  },
  clock = function() return os.time() end,
  http = function(request, callback) return noctalia.http(request, callback) end,
  login = function(baseUrl, password, callback)
    return authClient:login(baseUrl, password, callback)
  end,
  secretStore = secretStore,
  publish = function(state)
    noctalia.state.set(STATUS_KEY, state)
  end,
})

noctalia.state.watch(COMMAND_KEY, function(command)
  if type(command) ~= "table" or type(command.action) ~= "string" then return end
  if command.action == "login" and type(command.password) == "string" then
    controller:login(command.password)
  elseif command.action == "retry" then
    controller:retry()
  end
  if command.action ~= "idle" then
    noctalia.state.set(COMMAND_KEY, { action = "idle" })
  end
end)

function update()
  controller:tick()
end

function onConfigChanged()
  controller:onConfigChanged()
end

function onExit()
  controller:stop()
end

controller:start()
