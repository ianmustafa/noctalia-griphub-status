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

local function encodeLookupFrame(rawStdout, rc)
  local bytes = (rawStdout or "") .. string.format("__RC__%03d", rc or 0)
  local hex = bytes:gsub(".", function(char)
    return string.format("%02x", string.byte(char))
  end)
  return (hex:gsub("(..)", "%1 "):gsub("%s+$", ""))
end

local function lookupResult(rawStdout, rc, stderr, outerExitCode, timedOut)
  return {
    exitCode = outerExitCode or 0,
    timedOut = timedOut == true,
    stdout = encodeLookupFrame(rawStdout, rc),
    stderr = stderr or "",
  }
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

-- 1. Lookup uses a dedicated Observer keyring entry through a lossless
-- framed/encoded shell pipeline, scoped by server, without secrets in argv.
do
  local store, runCalls = newHarness()
  local captured = {}
  local scope = "https://vps.example:20128"
  store:load(scope, function(result) captured[#captured + 1] = result end)
  assertEqual(#runCalls, 1, "lookup wrapper runs once")
  local argv = runCalls[1].argv
  assertEqual(argv[1], "sh", "lookup wrapper uses sh")
  assertEqual(argv[2], "-c", "lookup wrapper uses -c")
  assertTrue(contains(argv[3], "secret-tool lookup service \"9router-observer\""),
    "lookup uses Observer keyring service")
  assertTrue(contains(argv[3], "server \"$1\""), "lookup scope passed as positional argv")
  assertTrue(contains(argv[3], "od -An -v -tx1"), "lookup output framed/encoded as hex")
  assertEqual(argv[4], "sh", "sh positional zero")
  assertEqual(argv[5], scope, "server scope is separate positional argv")
  assertTrue(not contains(table.concat(argv, " "), "stored password"),
    "lookup payload never appears in argv")
  assertTrue(not contains(argv[3], scope), "scope not interpolated into shell script")
  runCalls[1].callback(lookupResult("stored password ", 0))
  assertEqual(#captured, 1, "lookup callback delivered")
  assertEqual(captured[1].ok, true, "lookup success")
  assertEqual(captured[1].secret, "stored password ", "lookup preserves spaces exactly")
end

-- 1b. Lossless framed lookup preserves multiline and trailing CR/LF secrets
-- even when the host strips trailing CR/LF from captured stdout.
do
  for _, secret in ipairs({
    "line1\nline2\n",
    "line1\r\nline2\r\n\n",
    "line1\rline2\r",
    "single trailing newline\n",
    "no trailing newline",
  }) do
    local store, runCalls = newHarness()
    local captured = nil
    store:load("http://localhost:20128", function(result) captured = result end)
    local rawOutput = secret
    local framed = lookupResult(rawOutput, 0)
    framed.stdout = framed.stdout .. "\r\n\r\n"
    runCalls[1].callback(framed)
    assertEqual(captured.ok, true, "framed lookup success for multiline secret")
    assertEqual(captured.secret, secret, "framed lookup preserves trailing CR/LF losslessly")
  end
end

-- 2. Missing entry is an ordinary not-found; service and execution failures are distinct.
do
  local store, runCalls = newHarness()
  local captured
  store:load("http://localhost:20128", function(result) captured = result end)
  runCalls[1].callback(lookupResult("", 1))
  assertEqual(captured.ok, true, "clean exit 1 is an ordinary missing entry")
  assertEqual(captured.secret, nil, "missing entry has no secret")

  local storeError, runCallsError = newHarness()
  local capturedError
  storeError:load("http://localhost:20128", function(result) capturedError = result end)
  runCallsError[1].callback(lookupResult("", 1,
    "secret-tool: The name org.freedesktop.secrets was not provided by any .service files\n"))
  assertEqual(capturedError.ok, false, "exit 1 with D-Bus service stderr is a storage failure")
  assertEqual(capturedError.error, "unavailable", "service error is classified unavailable")
  assertTrue(not contains(capturedError.error, "org.freedesktop.secrets"), "raw service stderr is not exposed")

  local storeConnect, runCallsConnect = newHarness()
  local capturedConnect
  storeConnect:load("http://localhost:20128", function(result) capturedConnect = result end)
  runCallsConnect[1].callback(lookupResult("", 1,
    "secret-tool: Could not connect: No such file or directory\n"))
  assertEqual(capturedConnect.ok, false, "exit 1 with bus connection stderr is a storage failure")
  assertTrue(not contains(capturedConnect.error, "Could not connect"), "raw connection stderr is not exposed")

  local storeOutput, runCallsOutput = newHarness()
  local capturedOutput
  storeOutput:load("http://localhost:20128", function(result) capturedOutput = result end)
  runCallsOutput[1].callback(lookupResult("unexpected diagnostics\n", 1))
  assertEqual(capturedOutput.ok, false, "exit 1 with stdout is not treated as a clean missing entry")

  local store2, runCalls2 = newHarness()
  local captured2
  store2:load("http://localhost:20128", function(result) captured2 = result end)
  runCalls2[1].callback(lookupResult("", 127, "secret-tool: not found"))
  assertEqual(captured2.ok, false, "missing secret-tool is a failure")
  assertTrue(not contains(captured2.error, "not found"), "adapter error is not raw stderr")

  local store3, runCalls3 = newHarness()
  local captured3
  store3:load("http://localhost:20128", function(result) captured3 = result end)
  local timeoutResult = lookupResult("", 0)
  timeoutResult.timedOut = true
  runCalls3[1].callback(timeoutResult)
  assertEqual(captured3.ok, false, "timed-out lookup is a failure")

  local store4 = newHarness({ runReturns = false })
  local captured4
  store4:load("http://localhost:20128", function(result) captured4 = result end)
  assertEqual(captured4.ok, false, "unlaunched lookup is a failure")

  local malformed, malformedRuns = newHarness()
  local malformedResult
  malformed:load("http://localhost:20128", function(result) malformedResult = result end)
  malformedRuns[1].callback({ exitCode = 0, timedOut = false, stdout = "not-hex?!", stderr = "" })
  assertEqual(malformedResult.ok, false, "malformed framed output fails closed")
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

-- 5. Erase clears only the Observer server-scoped entry and confirms absence
-- through metadata-only Secret Service SearchItems (including locked matches).
do
  local store, runCalls = newHarness()
  local captured = {}
  store:erase("https://vps.example:20128", function(result) captured[#captured + 1] = result end)
  assertEqual(#runCalls, 1, "erase starts with secret-tool clear")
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
  assertEqual(#runCalls, 2, "clear exit 0 still confirms locked-filtered absence")
  local queryArgv = runCalls[2].argv
  assertEqual(queryArgv[1], "gdbus", "confirmation uses metadata-only D-Bus tool")
  assertEqual(queryArgv[2], "call", "confirmation invokes D-Bus method")
  assertTrue(argvContains(queryArgv, "org.freedesktop.Secret.Service.SearchItems"),
    "confirmation calls Secret.Service.SearchItems")
  assertTrue(argvContains(queryArgv, "/org/freedesktop/secrets"), "confirmation uses Secret Service object path")
  assertTrue(argvContains(queryArgv, "9router-observer"), "confirmation scopes service")
  assertTrue(argvContains(queryArgv, "https://vps.example:20128"), "confirmation scopes server")
  assertTrue(not argvContains(queryArgv, "secret-tool"), "confirmation does not use secret-tool")
  assertTrue(not argvContains(queryArgv, "--all"), "confirmation never requests secret values")
  runCalls[2].callback({
    exitCode = 0, timedOut = false, stdout = "(@ao [], @ao [])\n", stderr = "",
  })
  assertEqual(#captured, 1, "erase callback delivered once")
  assertEqual(captured[1].ok, true, "empty unlocked and locked metadata confirms erase")

  local lockedStore, lockedRuns = newHarness()
  local lockedResult = nil
  lockedStore:erase("http://localhost:20128", function(result) lockedResult = result end)
  lockedRuns[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = false })
  assertEqual(#lockedRuns, 2, "clear exit 0 with locked match issues metadata query")
  lockedRuns[2].callback({
    exitCode = 0, timedOut = false,
    stdout = "(@ao [], @ao [objectpath '/org/freedesktop/secrets/collection/login/7'])\n", stderr = "",
  })
  assertEqual(lockedResult.ok, false, "clear exit 0 does not clear a locked matching item")

  local store2, runCalls2 = newHarness()
  local captured2
  store2:erase("http://localhost:20128", function(result) captured2 = result end)
  runCalls2[1].callback({ exitCode = 2, stdout = "", stderr = "locked-secret-detail", timedOut = false })
  assertEqual(captured2.ok, false, "nonzero clear fails")
  assertTrue(not contains(captured2.error, "locked-secret-detail"), "erase error is not raw stderr")

  local store3, runCalls3 = newHarness()
  local captured3
  store3:erase("http://localhost:20128", function(result) captured3 = result end)
  runCalls3[1].callback({ exitCode = 0, stdout = "", stderr = "", timedOut = true })
  assertEqual(captured3.ok, false, "timed-out clear fails")
  assertEqual(#runCalls3, 1, "timed-out clear does not launch confirmation")

  local store4 = newHarness({ runReturns = false })
  local captured4
  store4:erase("http://localhost:20128", function(result) captured4 = result end)
  assertEqual(captured4.ok, false, "unlaunched erase fails")
end

-- 6. Absence confirmation is metadata-only, fail-closed, bounded, and never
-- uses secret-tool search --all or exposes secret material.
do
  local function eraseNumbered(clearExit)
    local store, runCalls = newHarness()
    local captured = nil
    store:erase("https://vps.example:20128", function(result) captured = result end)
    runCalls[1].callback({ exitCode = clearExit, timedOut = false, stdout = "", stderr = "" })
    return store, runCalls, function() return captured end
  end

  local absentStore, absentRuns, absentResult = eraseNumbered(1)
  assertEqual(#absentRuns, 2, "ambiguous clear exit 1 confirms through SearchItems")
  local queryArgv = absentRuns[2].argv
  assertEqual(queryArgv[1], "gdbus", "confirmation uses gdbus")
  assertTrue(argvContains(queryArgv, "org.freedesktop.Secret.Service.SearchItems"),
    "confirmation method is metadata-only SearchItems")
  assertTrue(not argvContains(queryArgv, "secret-tool"), "confirmation does not use secret-tool")
  assertTrue(not argvContains(queryArgv, "search"), "confirmation never uses secret-tool search")
  assertTrue(not argvContains(queryArgv, "--all"), "confirmation never requests all secret fields")
  assertTrue(not argvContains(queryArgv, "present-secret-value"), "confirmation argv contains no secret")
  assertTrue(absentRuns[2].timeout_ms ~= nil and absentRuns[2].timeout_ms <= 5000,
    "confirmation query has bounded timeout")
  absentRuns[2].callback({
    exitCode = 0, timedOut = false, stdout = "(@ao [], @ao [])\n", stderr = "",
  })
  assertEqual(absentResult().ok, true, "empty unlocked and locked SearchItems confirms absence")

  local presentStore, presentRuns, presentResult = eraseNumbered(0)
  presentRuns[2].callback({
    exitCode = 0, timedOut = false,
    stdout = "([objectpath '/org/freedesktop/secrets/collection/login/1'], @ao [])\n",
    stderr = "",
  })
  assertEqual(presentResult().ok, false, "present unlocked match fails erase")

  local lockedStore, lockedRuns, lockedResult = eraseNumbered(0)
  lockedRuns[2].callback({
    exitCode = 0, timedOut = false,
    stdout = "(@ao [], @ao [objectpath '/org/freedesktop/secrets/collection/login/2'])\n",
    stderr = "",
  })
  assertEqual(lockedResult().ok, false, "present locked match fails erase")

  local failedStore, failedRuns, failedResult = eraseNumbered(1)
  failedRuns[2].callback({
    exitCode = 1, timedOut = false, stdout = "", stderr = "secret-service-raw-detail",
  })
  assertEqual(failedResult().ok, false, "failed confirmation query stays fail-safe")
  assertTrue(not contains(failedResult().error or "", "secret-service-raw-detail"),
    "confirmation stderr is not exposed")
  assertTrue(not contains(failedResult().error or "", "present-secret-value"),
    "confirmation error never contains secret material")

  local weirdStore, weirdRuns, weirdResult = eraseNumbered(1)
  weirdRuns[2].callback({
    exitCode = 0, timedOut = false, stdout = "unexpected-output-present-secret-value\n", stderr = "",
  })
  assertEqual(weirdResult().ok, false, "unexpected confirmation output fails closed")
  assertTrue(not contains(weirdResult().error or "", "present-secret-value"),
    "unexpected query output is not exposed")

  local timeoutStore, timeoutRuns, timeoutResult = eraseNumbered(1)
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
