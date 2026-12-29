local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end
local function argvContains(argv, needle)
  for _, value in ipairs(argv or {}) do
    if contains(value, needle) then return true end
  end
  return false
end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
local SecretStore = require("secret_store")

local function newHarness(options)
  options = options or {}
  local runCalls, writeCalls, removeCalls = {}, {}, {}
  local files = {}
  local store = SecretStore.new({
    run = function(argv, callback, timeoutMs)
      runCalls[#runCalls + 1] = { argv = argv, callback = callback, timeout_ms = timeoutMs }
      if options.runReturns ~= nil then return options.runReturns end
      return true
    end,
    writeFile = function(path, content)
      writeCalls[#writeCalls + 1] = { path = path, content = content }
      if options.writeResult ~= nil then return options.writeResult end
      files[path] = content
      return true
    end,
    removeFile = function(path)
      removeCalls[#removeCalls + 1] = path
      files[path] = nil
      return true
    end,
    dataDir = options.dataDir or "/data/observer",
    now = function() return options.now or 77 end,
  })
  return store, runCalls, writeCalls, removeCalls, files
end

-- 1. Lookup uses a dedicated Observer keyring entry, scoped by server, and reads the secret safely.
do
  local store, runCalls = newHarness()
  local captured = {}
  store:load("https://vps.example:20128", function(result) captured[#captured + 1] = result end)
  assertEqual(#runCalls, 1, "lookup runs once")
  local argv = runCalls[1].argv
  assertEqual(argv[1], "secret-tool", "uses secret-tool")
  assertEqual(argv[2], "lookup", "uses lookup")
  assertEqual(argv[3], "service", "scopes by service")
  assertEqual(argv[4], "9router-observer", "uses Observer-specific keyring service")
  assertEqual(argv[5], "server", "scopes by server attribute")
  assertEqual(argv[6], "https://vps.example:20128", "server scope passed as argument")
  runCalls[1].callback({ exitCode = 0, stdout = "stored password \n", stderr = "", timedOut = false })
  assertEqual(#captured, 1, "lookup callback delivered")
  assertEqual(captured[1].ok, true, "lookup success")
  assertEqual(captured[1].secret, "stored password ", "lookup preserves spaces and strips newline")
end

-- 2. Missing entry is an ordinary not-found; service and execution failures are distinct.
do
  local store, runCalls = newHarness()
  local captured
  store:load("http://localhost:20128", function(result) captured = result end)
  runCalls[1].callback({ exitCode = 1, stdout = "", stderr = "", timedOut = false })
  assertEqual(captured.ok, true, "clean exit 1 is an ordinary missing entry")
  assertEqual(captured.secret, nil, "missing entry has no secret")

  local storeError, runCallsError = newHarness()
  local capturedError
  storeError:load("http://localhost:20128", function(result) capturedError = result end)
  runCallsError[1].callback({
    exitCode = 1,
    stdout = "",
    stderr = "secret-tool: The name org.freedesktop.secrets was not provided by any .service files\n",
    timedOut = false,
  })
  assertEqual(capturedError.ok, false, "exit 1 with D-Bus service stderr is a storage failure")
  assertEqual(capturedError.error, "unavailable", "service error is classified unavailable")
  assertTrue(not contains(capturedError.error, "org.freedesktop.secrets"), "raw service stderr is not exposed")

  local storeConnect, runCallsConnect = newHarness()
  local capturedConnect
  storeConnect:load("http://localhost:20128", function(result) capturedConnect = result end)
  runCallsConnect[1].callback({
    exitCode = 1,
    stdout = "",
    stderr = "secret-tool: Could not connect: No such file or directory\n",
    timedOut = false,
  })
  assertEqual(capturedConnect.ok, false, "exit 1 with bus connection stderr is a storage failure")
  assertTrue(not contains(capturedConnect.error, "Could not connect"), "raw connection stderr is not exposed")

  local storeOutput, runCallsOutput = newHarness()
  local capturedOutput
  storeOutput:load("http://localhost:20128", function(result) capturedOutput = result end)
  runCallsOutput[1].callback({ exitCode = 1, stdout = "unexpected diagnostics\n", stderr = "", timedOut = false })
  assertEqual(capturedOutput.ok, false, "exit 1 with stdout is not treated as a clean missing entry")

  local store2, runCalls2 = newHarness()
  local captured2
  store2:load("http://localhost:20128", function(result) captured2 = result end)
  runCalls2[1].callback({ exitCode = 127, stdout = "", stderr = "secret-tool: not found", timedOut = false })
  assertEqual(captured2.ok, false, "missing secret-tool is a failure")
  assertTrue(not contains(captured2.error, "not found"), "adapter error is not raw stderr")

  local store3, runCalls3 = newHarness()
  local captured3
  store3:load("http://localhost:20128", function(result) captured3 = result end)
  runCalls3[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = true })
  assertEqual(captured3.ok, false, "timed-out lookup is a failure")

  local store4 = newHarness({ runReturns = false })
  local captured4
  store4:load("http://localhost:20128", function(result) captured4 = result end)
  assertEqual(captured4.ok, false, "unlaunched lookup is a failure")
end

-- 3. Store passes the password via a private temp file, never argv, and cleans up.
do
  local secret = "observer store \\secret\nline"
  local store, runCalls, writeCalls, removeCalls, files = newHarness()
  local captured = {}
  store:store("http://localhost:20128", secret, function(result) captured[#captured + 1] = result end)
  assertEqual(#writeCalls, 1, "temp secret written")
  local temp = writeCalls[1]
  assertTrue(temp.path:find("^/data/observer/") ~= nil, "temp file inside plugin data dir")
  assertEqual(temp.content, secret, "temp contains exact password")
  assertEqual(files[temp.path], secret, "secret exists only in temp file")
  assertEqual(#runCalls, 1, "one store command launched")
  local argv = runCalls[1].argv
  assertTrue(not argvContains(argv, secret), "password absent from argv")
  assertTrue(not argvContains(argv, "observer store"), "password fragment absent from argv")
  assertTrue(argvContains(argv, "secret-tool store"), "store command constructed")
  assertTrue(argvContains(argv, "9router-observer"), "Observer-specific keyring service")
  assertTrue(argvContains(argv, "http://localhost:20128"), "scope passed to store")
  assertTrue(argvContains(argv, temp.path), "temp file path passed as positional argument")
  assertTrue(contains(argv[3] or "", "trap cleanup EXIT HUP INT TERM"), "store shell cleans temp file on signal")
  runCalls[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = false })
  assertEqual(#captured, 1, "store callback delivered")
  assertEqual(captured[1].ok, true, "store success reported")
  assertEqual(files[temp.path], nil, "temp secret removed")
  assertEqual(removeCalls[#removeCalls], temp.path, "removed exact temp path")
end

-- 4. Store failures are reported and leave no secret file behind.
do
  local store, runCalls, writeCalls, removeCalls, files = newHarness()
  local captured
  store:store("http://localhost:20128", "failing-secret", function(result) captured = result end)
  runCalls[1].callback({ exitCode = 1, stdout = "", stderr = "failing-secret stderr", timedOut = false })
  assertEqual(captured.ok, false, "nonzero store exit fails")
  assertTrue(not contains(captured.error, "failing-secret"), "error never includes secret")
  assertEqual(files[writeCalls[1].path], nil, "secret temp cleaned after failure")
  assertTrue(#removeCalls >= 1, "cleanup attempted")

  local store2, _, _, removeCalls2 = newHarness({ runReturns = false })
  local captured2
  store2:store("http://localhost:20128", "unlaunched-secret", function(result) captured2 = result end)
  assertEqual(captured2.ok, false, "unlaunched store fails")
  assertTrue(#removeCalls2 >= 1, "unlaunched store cleans temp file")

  local store3, runCalls3, writeCalls3 = newHarness({ writeResult = false })
  local captured3
  store3:store("http://localhost:20128", "unwritable-secret", function(result) captured3 = result end)
  assertEqual(captured3.ok, false, "write failure fails")
  assertEqual(#runCalls3, 0, "no command when write fails")
  assertEqual(#writeCalls3, 1, "write was attempted")
end

-- 5. Erase clears only the Observer server-scoped entry and reports unavailability safely.
do
  local store, runCalls = newHarness()
  local captured = {}
  store:erase("https://vps.example:20128", function(result) captured[#captured + 1] = result end)
  assertEqual(#runCalls, 1, "erase runs once")
  local argv = runCalls[1].argv
  assertEqual(argv[1], "secret-tool", "uses secret-tool")
  assertEqual(argv[2], "clear", "uses clear")
  assertEqual(argv[3], "service", "scopes by service")
  assertEqual(argv[4], "9router-observer", "Observer-specific keyring service")
  assertEqual(argv[5], "server", "scopes by server attribute")
  assertEqual(argv[6], "https://vps.example:20128", "server scope passed as argument")
  assertEqual(
    table.concat(argv, " "),
    "secret-tool clear service 9router-observer server https://vps.example:20128",
    "erase argv carries only scope, no credential"
  )
  runCalls[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = false })
  assertEqual(captured[1].ok, true, "erase success")

  local store2, runCalls2 = newHarness()
  local captured2
  store2:erase("http://localhost:20128", function(result) captured2 = result end)
  runCalls2[1].callback({ exitCode = 2, stdout = "", stderr = "locked-secret-detail", timedOut = false })
  assertEqual(captured2.ok, false, "nonzero erase fails")
  assertTrue(not contains(captured2.error, "locked-secret-detail"), "erase error is not raw stderr")

  local store3, runCalls3 = newHarness()
  local captured3
  store3:erase("http://localhost:20128", function(result) captured3 = result end)
  runCalls3[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = true })
  assertEqual(captured3.ok, false, "timed-out erase fails")

  local store4 = newHarness({ runReturns = false })
  local captured4
  store4:erase("http://localhost:20128", function(result) captured4 = result end)
  assertEqual(captured4.ok, false, "unlaunched erase fails")
end

-- 6. Clear exit 1 is ambiguous, so absence is confirmed only by a reliable
-- Search query; uncertain or present results stay fail-safe.
do
  local function eraseNumbered()
    local store, runCalls = newHarness()
    local captured = nil
    store:erase("https://vps.example:20128", function(result) captured = result end)
    runCalls[1].callback({ exitCode = 1, timedOut = false, stdout = "", stderr = "" })
    return store, runCalls, function() return captured end
  end

  local confirmedStore, confirmedRuns, confirmedResult = eraseNumbered()
  assertEqual(#confirmedRuns, 2, "ambiguous clear exit 1 issues confirmation query")
  local searchArgv = confirmedRuns[2].argv
  assertEqual(searchArgv[1], "secret-tool", "confirmation uses secret-tool")
  assertEqual(searchArgv[2], "search", "confirmation uses search query")
  assertEqual(searchArgv[3], "--all", "confirmation queries all matching items")
  assertEqual(searchArgv[4], "service", "confirmation scoped by service")
  assertEqual(searchArgv[5], "9router-observer", "confirmation uses Observer service")
  assertEqual(searchArgv[6], "server", "confirmation scoped by server")
  assertEqual(searchArgv[7], "https://vps.example:20128", "confirmation uses server scope")
  confirmedRuns[2].callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(confirmedResult().ok, true, "empty successful search confirms absence")

  local presentStore, presentRuns, presentResult = eraseNumbered()
  presentRuns[2].callback({
    exitCode = 0, timedOut = false,
    stdout = "label = pw\nattribute.service = 9router-observer\n", stderr = "",
  })
  assertEqual(presentResult().ok, false, "query reporting a matching item fails erase")

  local failedStore, failedRuns, failedResult = eraseNumbered()
  failedRuns[2].callback({
    exitCode = 1, timedOut = false, stdout = "", stderr = "secret-tool: locked detail\n",
  })
  assertEqual(failedResult().ok, false, "failed confirmation query stays fail-safe")
  assertTrue(not contains(failedResult().error or "", "locked detail"), "confirmation stderr not exposed")

  local timeoutStore, timeoutRuns, timeoutResult = eraseNumbered()
  timeoutRuns[2].callback({ exitCode = 0, timedOut = true, stdout = "", stderr = "" })
  assertEqual(timeoutResult().ok, false, "timed-out confirmation query stays fail-safe")

  local missingQueryRuns = {}
  local missingQuery = SecretStore.new({
    run = function(argv, callback)
      missingQueryRuns[#missingQueryRuns + 1] = { argv = argv, callback = callback }
      if #missingQueryRuns == 1 then
        callback({ exitCode = 1, timedOut = false, stdout = "", stderr = "" })
        return true
      end
      return false
    end,
    writeFile = function() return true end,
    removeFile = function() return true end,
    dataDir = "/data/observer",
  })
  local missingQueryResult = nil
  missingQuery:erase("http://localhost:20128", function(result) missingQueryResult = result end)
  assertEqual(missingQueryResult.ok, false, "unavailable confirmation query does not infer absence")
end

print("secret store tests passed")
