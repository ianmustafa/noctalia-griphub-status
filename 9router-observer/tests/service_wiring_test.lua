local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end

-- Load the real service entry against an injected Noctalia host. This checks the
-- entry wiring (settings, command channel, state publication and subprocess
-- adapter) without touching a real keyring, HTTP server or 9Router instance.
package.preload["./observer_controller.luau"] = function() return dofile("observer_controller.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
package.preload["./sha256.luau"] = function() return dofile("sha256.luau") end

local settings = {
  auth_mode = "password",
  base_url = "http://localhost:20128",
  remember_password = false,
  cli_token_path = "~/.9router",
}
local state = {}
local watches = {}
local files = {}
local runCalls = {}

noctalia = {
  getConfig = function(key) return settings[key] end,
  pluginDataDir = function() return "/tmp/opencode/observer-fake-data" end,
  writeFile = function(path, content)
    files[path] = content
    return true
  end,
  readFile = function(path) return files[path] end,
  removeFile = function(path)
    files[path] = nil
    return true
  end,
  expandPath = function(path) return path end,
  http = function() return true end,
  state = {
    set = function(key, value)
      state[key] = value
      for _, fn in ipairs(watches[key] or {}) do fn(value) end
    end,
    get = function(key) return state[key] end,
    watch = function(key, fn)
      watches[key] = watches[key] or {}
      table.insert(watches[key], fn)
    end,
  },
  runAsync = function(argv, callback, timeoutMs)
    runCalls[#runCalls + 1] = { argv = argv, timeout = timeoutMs }
    if argv[1] == "curl" then
      callback({
        exitCode = 0,
        timedOut = false,
        stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=wired-cookie; Path=/\r\n\r\n{}",
      })
    elseif argv[1] == "secret-tool" then
      callback({ exitCode = 1, timedOut = false, stdout = "" })
    else
      callback({ exitCode = 0, timedOut = false, stdout = "" })
    end
    return true
  end,
  notify = function() end,
}

dofile("service.luau")

local initial = state["9router-observer.status"]
assertTrue(type(initial) == "table", "service publishes initial status")
assertEqual(initial.status, "unconfigured", "service starts unconfigured")
assertEqual(initial.reason, "Enter a password to connect", "initial reason")

noctalia.state.set("9router-observer.command", { action = "login", password = "wiring-secret-password" })
local final = state["9router-observer.status"]
assertEqual(final.status, "connected", "service handles panel login command")
assertEqual(#runCalls, 1, "service runs one login process")
assertEqual(runCalls[1].argv[1], "curl", "service launches curl")
assertTrue(runCalls[1].timeout ~= nil, "service passes a bounded timeout")
assertTrue(not contains(table.concat(runCalls[1].argv, " "), "wiring-secret-password"), "password absent from argv")
assertTrue(not contains(table.concat(runCalls[1].argv, " "), "wired-cookie"), "cookie absent from argv")
assertEqual(state["9router-observer.command"].action, "idle", "login command is consumed")
local published = table.concat({
  final.status or "",
  final.reason or "",
  final.base_url or "",
  final.storage_warning or "",
}, " ")
assertTrue(not contains(published, "wiring-secret-password"), "password absent from published state")
assertTrue(not contains(published, "wired-cookie"), "cookie absent from published state")
for path in pairs(files) do
  assertTrue(not contains(path, "wiring-secret-password"), "password absent from temp path")
end

assertEqual(type(update), "function", "service exposes periodic update tick")
assertEqual(type(onConfigChanged), "function", "service handles config changes")
assertEqual(type(onExit), "function", "service handles shutdown")

print("service wiring tests passed")
