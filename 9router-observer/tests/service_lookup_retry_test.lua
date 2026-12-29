local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end
local function valueContains(value, needle, seen)
  seen = seen or {}
  if type(value) == "string" then return contains(value, needle) end
  if type(value) ~= "table" or seen[value] then return false end
  seen[value] = true
  for key, nested in pairs(value) do
    if valueContains(key, needle, seen) or valueContains(nested, needle, seen) then return true end
  end
  return false
end
local function assertAbsent(entries, needle, label)
  for _, entry in ipairs(entries) do
    assertTrue(not valueContains(entry, needle), (label or "entries") .. " leaked forbidden text")
  end
end

-- Exercise the real service, controller, secret-store adapter and host
-- runAsync boundary with local fixtures only. No real keyring or 9Router is used.
package.preload["./observer_controller.luau"] = function() return dofile("observer_controller.luau") end
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
package.preload["./sha256.luau"] = function() return dofile("sha256.luau") end
package.preload["./login_handoff.luau"] = function() return dofile("login_handoff.luau") end

local realOsTime = os.time
local fakeNow = 2000
os.time = function(value)
  if value ~= nil then return realOsTime(value) end
  return fakeNow
end

local function runScenario(options)
  fakeNow = options.startNow or 2000
  local state = {}
  local watches = {}
  local files = {}
  local runCalls = {}
  local published = {}
  local lookupIndex = 0
  local curlCount = 0
  local settings = {
    auth_mode = "password",
    base_url = "http://observer-vps.example:20128",
    remember_password = true,
    cli_token_path = "~/.9router",
  }
  noctalia = {
    getConfig = function(key) return settings[key] end,
    pluginDataDir = function() return "/tmp/opencode/observer-lookup-wiring-data" end,
    writeFile = function(path, content)
      files[path] = content
      return true
    end,
    readFile = function(path) return files[path] end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path)
      files[path] = nil
      return true
    end,
    expandPath = function(path) return path end,
    http = function() return true end,
    setUpdateInterval = function() end,
    state = {
      set = function(key, value)
        state[key] = value
        published[#published + 1] = value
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
      if argv[1] == "sh" and argv[2] == "-c"
        and contains(argv[3] or "", "secret-tool lookup") then
        lookupIndex = lookupIndex + 1
        local outcome = options.lookups[lookupIndex] or options.lookups[#options.lookups]
        local rawStdout = type(outcome.stdout) == "string" and outcome.stdout or ""
        local rc = tonumber(outcome.exitCode) or 0
        local bytes = rawStdout .. string.format("__RC__%03d", rc)
        local framed = bytes:gsub(".", function(char)
          return string.format("%02x", string.byte(char))
        end)
        callback({
          exitCode = 0,
          timedOut = outcome.timedOut == true,
          stdout = framed,
          stderr = type(outcome.stderr) == "string" and outcome.stderr or "",
        })
      elseif argv[1] == "curl" then
        curlCount = curlCount + 1
        callback({
          exitCode = 0,
          timedOut = false,
          stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=lookup-wired-cookie; Path=/\r\n\r\n{}",
          stderr = "",
        })
      else
        callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
      end
      return true
    end,
    notify = function() end,
  }
  for _, name in ipairs({
    "./observer_controller.luau", "./observer_data.luau", "./auth_client.luau",
    "./secret_store.luau", "./sha256.luau", "./login_handoff.luau",
  }) do
    package.loaded[name] = nil
  end
  dofile("service.luau")
  return {
    state = state,
    published = published,
    runCalls = runCalls,
    getLookupIndex = function() return lookupIndex end,
    getCurlCount = function() return curlCount end,
    update = function() update() end,
    advance = function(seconds)
      fakeNow = fakeNow + seconds
      update()
    end,
  }
end

-- 1. Exit-1 secret-tool service errors are storage failures and retry to recovery.
do
  local storedPassword = "recovered-keyring-password"
  local scenario = runScenario({
    lookups = {
      {
        exitCode = 1,
        timedOut = false,
        stdout = "",
        stderr = "secret-tool: The name org.freedesktop.secrets was not provided by any .service files\n",
      },
      {
        exitCode = 1,
        timedOut = false,
        stdout = "",
        stderr = "secret-tool: Could not connect: No such file or directory\n",
      },
      {
        exitCode = 0,
        timedOut = false,
        stdout = storedPassword .. "\n",
        stderr = "",
      },
    },
  })
  local initial = scenario.state["9router-observer.status"]
  assertEqual(initial.status, "storage_error", "service-error lookup reports storage state, not fresh setup")
  assertEqual(initial.reason, "Waiting for the system secret store", "service-error reason explains retry wait")
  assertEqual(initial.storage_status, "failed", "exit 1 with stderr is classified as storage failure")
  assertTrue(contains(initial.storage_warning or "", "read the remembered password"), "read warning is shown")
  assertEqual(scenario.getLookupIndex(), 1, "initial lookup attempted once")
  assertEqual(scenario.getCurlCount(), 0, "storage error does not submit credentials")
  assertAbsent(scenario.published, "org.freedesktop.secrets", "published service-error states")
  assertAbsent(scenario.published, "Could not connect", "published connection-error states")
  assertAbsent(scenario.published, "secret-tool:", "published command-detail states")

  scenario.update()
  assertEqual(scenario.getLookupIndex(), 1, "same-time update waits for backoff")
  scenario.advance(2)
  assertEqual(scenario.getLookupIndex(), 2, "first retry runs after 2s backoff")
  local second = scenario.state["9router-observer.status"]
  assertEqual(second.status, "storage_error", "second storage error stays a storage state")
  assertEqual(second.reason, "Waiting for the system secret store", "second storage error keeps retry-wait reason")
  assertEqual(second.storage_status, "failed", "second exit-1 service error is a failure")
  assertEqual(scenario.getCurlCount(), 0, "second storage error still submits no credentials")
  assertAbsent(scenario.published, "Could not connect", "published retry-error states")

  scenario.advance(3)
  assertEqual(scenario.getLookupIndex(), 2, "second retry waits for escalated 4s backoff")
  scenario.advance(1)
  assertEqual(scenario.getLookupIndex(), 3, "recovery lookup runs at 4s deadline")
  assertEqual(scenario.getCurlCount(), 1, "recovered stored password starts login")
  local connected = scenario.state["9router-observer.status"]
  assertEqual(connected.status, "connected", "service recovers after keyring becomes available")
  assertEqual(connected.storage_status, "saved", "recovered stored credential remains saved")
  assertEqual(connected.storage_warning, nil, "recovery clears read warning")
  assertEqual(connected.remembered, true, "recovered credential is remembered")

  scenario.advance(50)
  assertEqual(scenario.getLookupIndex(), 3, "connected session stops lookup retries")
  assertAbsent(scenario.published, storedPassword, "published recovery states")
  assertAbsent(scenario.published, "lookup-wired-cookie", "published cookie states")
  assertAbsent(scenario.runCalls, storedPassword, "runAsync arguments")
end

-- 2. A genuine clean exit-1 missing entry is not retried and shows no storage warning.
do
  local scenario = runScenario({
    lookups = {
      { exitCode = 1, timedOut = false, stdout = "", stderr = "" },
      { exitCode = 0, timedOut = false, stdout = "unexpected-secret\n", stderr = "" },
    },
  })
  local initial = scenario.state["9router-observer.status"]
  assertEqual(initial.status, "unconfigured", "missing entry leaves setup unconfigured")
  assertEqual(initial.reason, "Enter a password to connect", "missing entry keeps fresh setup prompt")
  assertEqual(initial.storage_status, "not_requested", "missing entry is not a storage failure")
  assertEqual(initial.storage_warning, nil, "missing entry shows no storage warning")
  assertEqual(scenario.getLookupIndex(), 1, "missing entry attempted once")
  assertEqual(scenario.getCurlCount(), 0, "missing entry submits no credentials")
  scenario.advance(2)
  scenario.advance(4)
  scenario.advance(30)
  assertEqual(scenario.getLookupIndex(), 1, "genuine missing entry is not retried")
  assertEqual(scenario.getCurlCount(), 0, "missing entry remains unconfigured")
  assertEqual(scenario.state["9router-observer.status"].status, "unconfigured", "still unconfigured after time")
  assertAbsent(scenario.published, "unexpected-secret", "published missing states")
end

print("service lookup retry wiring tests passed")
