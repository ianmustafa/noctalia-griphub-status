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
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
local AuthClient = require("auth_client")

local function newHarness(options)
  options = options or {}
  local runCalls, writeCalls, removeCalls = {}, {}, {}
  local written = {}
  local client = AuthClient.new({
    run = function(argv, callback, timeoutMs)
      runCalls[#runCalls + 1] = { argv = argv, callback = callback, timeout_ms = timeoutMs }
      if options.runReturns ~= nil then return options.runReturns end
      return true
    end,
    writeFile = function(path, content)
      writeCalls[#writeCalls + 1] = { path = path, content = content }
      if options.writeHandler then return options.writeHandler(path, content, written) end
      if options.writeResult ~= nil then return options.writeResult end
      written[path] = content
      return true
    end,
    removeFile = function(path)
      removeCalls[#removeCalls + 1] = path
      if options.removeHandler then return options.removeHandler(path, written) end
      written[path] = nil
      return true
    end,
    fileExists = options.fileExists,
    dataDir = options.dataDir or "/data/observer",
    now = function() return options.now or 1234 end,
  })
  return client, runCalls, writeCalls, removeCalls, written
end

local function currentCallback(runCalls)
  assertTrue(#runCalls > 0, "expected a subprocess launch")
  return runCalls[#runCalls].callback
end

local function loginResponse(result)
  local captured = {}
  local client, runCalls, writeCalls, removeCalls = newHarness()
  local ok = client:login("http://127.0.0.1:20128", "login-secret-password", function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(ok, true, "accepted login returns true")
  currentCallback(runCalls)(result)
  assertEqual(#captured, 1, "login callback invoked once")
  return captured[1], runCalls, writeCalls, removeCalls
end

-- 1. Password login sends credentials through a private temp file, never argv,
-- and captures the auth cookie from a 200 response.
do
  local password = 'p@ss"word\n\\tail'
  local captured = {}
  local client, runCalls, writeCalls, removeCalls, written = newHarness()
  local ok = client:login("https://vps.example:20128/sub", password, function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(ok, true, "login accepted")
  assertEqual(#writeCalls, 1, "one temp payload written")
  local call = writeCalls[1]
  assertTrue(call.path:find("^/data/observer/") ~= nil, "temp file is inside plugin data dir")
  assertEqual(call.content, '{"password":"p@ss\\"word\\n\\\\tail"}', "password JSON is escaped")
  assertEqual(written[call.path], call.content, "temp payload exists before curl")
  assertEqual(#runCalls, 1, "one curl process launched")
  local argv = runCalls[1].argv
  assertEqual(argv[1], "curl", "uses curl")
  assertEqual(argv[2], "--disable", "curl --disable is the first option so default curl config is ignored")
  assertTrue(argvContains(argv, "--globoff"), "curl URL globbing is disabled")
  assertTrue(argvContains(argv, "POST"), "uses POST")
  assertTrue(argvContains(argv, "https://vps.example:20128/sub/api/auth/login"), "login URL preserves base path")
  assertTrue(argvContains(argv, "Content-Type: application/json"), "JSON content type header")
  assertTrue(argvContains(argv, "@" .. call.path), "reads payload from temp file")
  assertTrue(runCalls[1].timeout_ms ~= nil and runCalls[1].timeout_ms >= 15000, "subprocess timeout covers remote login")
  assertTrue(not argvContains(argv, password), "password absent from argv")
  assertTrue(not argvContains(argv, "login-secret-password"), "secret absent from argv")
  assertTrue(not argvContains(argv, "-L"), "redirects are not followed")
  currentCallback(runCalls)({
    exitCode = 0,
    timedOut = false,
    stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=jwt.secret.value; Path=/; HttpOnly; SameSite=lax\r\nContent-Type: application/json\r\n\r\n{\"success\":true}",
    stderr = "",
  })
  assertEqual(#captured, 1, "outcome delivered")
  assertEqual(captured[1].outcome, "success", "200 with auth cookie succeeds")
  assertEqual(captured[1].cookie, "auth_token=jwt.secret.value", "cookie pair captured without attributes")
  assertEqual(written[call.path], nil, "temp payload removed after curl")
  assertTrue(#removeCalls >= 1, "removeFile called")
end

-- 2. Legacy session cookie, HTTP/2 status lines and multiple Set-Cookie headers work.
do
  local outcome = loginResponse({
    exitCode = 0,
    stdout = "HTTP/2 200\r\nSet-Cookie: other=ignored; Path=/\r\nSet-Cookie: session=legacy-session; Path=/\r\n\r\n{}",
  })
  assertEqual(outcome.outcome, "success", "HTTP/2 response succeeds")
  assertEqual(outcome.cookie, "session=legacy-session", "prefers auth/session cookie")

  local outcome2 = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 200 OK\r\nset-cookie: auth_token=lowercase-name; HttpOnly\r\n\r\n{}",
  })
  assertEqual(outcome2.cookie, "auth_token=lowercase-name", "Set-Cookie header matching is case-insensitive")
end

-- 3. Rejections are classified as rejected with safe reasons; response details are not echoed.
do
  local outcome = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\n\r\n{\"error\":\"wrong login-secret-password response-secret\"}",
  })
  assertEqual(outcome.outcome, "rejected", "401 is rejected")
  assertEqual(outcome.reason, "Password rejected", "401 reason is safe")
  assertTrue(not contains(outcome.reason, "secret"), "response body not echoed")

  local mustChange = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 403 Forbidden\r\n\r\n{\"success\":false,\"mustChangePassword\":true,\"error\":\"Default password must be changed before remote access. Change it from the local machine (or set INITIAL_PASSWORD).\"}",
  })
  assertEqual(mustChange.outcome, "policy_denied", "403 policy is distinct from password rejection")
  assertTrue(contains(mustChange.reason, "default password"), "403 must-change reason is helpful")
  assertTrue(not contains(mustChange.reason, "INITIAL_PASSWORD"), "403 reason does not leak server details")

  local tunnel = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 403 Forbidden\r\n\r\n{\"error\":\"Dashboard access via tunnel is disabled\"}",
  })
  assertEqual(tunnel.outcome, "policy_denied", "403 tunnel is a policy denial")
  assertTrue(contains(tunnel.reason, "tunnel"), "403 tunnel reason is helpful")

  local forbidden = loginResponse({ exitCode = 0, stdout = "HTTP/1.1 403 Forbidden\r\n\r\n{}" })
  assertEqual(forbidden.outcome, "policy_denied", "generic 403 policy denial is distinct")
  assertTrue(forbidden.reason ~= nil and forbidden.reason ~= "", "403 reason exists")

  local limited = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n\r\n{\"error\":\"Too many failed attempts\"}",
  })
  assertEqual(limited.outcome, "connection_error", "429 is rate limiting, not rejected credentials")
  assertEqual(limited.rate_limited, true, "429 is marked as rate limiting")
  assertEqual(limited.retry_after, 30, "429 honors numeric Retry-After seconds")
  assertTrue(contains(limited.reason, "Too many"), "429 reason mentions attempts")

  local options = { now = 1445412400 }
  local limitedClient = AuthClient.new({
    run = function(argv, callback)
      callback({
        exitCode = 0,
        stdout = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: Wed, 21 Oct 2015 07:28:00 GMT\r\n\r\n{}",
      })
      return true
    end,
    writeFile = function() return true end,
    removeFile = function() return true end,
    dataDir = "/data/observer",
    clock = function() return options.now end,
  })
  local datedOutcome = nil
  limitedClient:login("http://127.0.0.1:20128", "dated-password", function(outcome)
    datedOutcome = outcome
  end)
  assertEqual(datedOutcome.outcome, "connection_error", "dated 429 is rate limiting")
  assertEqual(datedOutcome.retry_after, 80, "429 honors HTTP-date Retry-After relative to the clock")

  local bodyLimited = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 429 Too Many Requests\r\n\r\n{\"retryAfter\":12}",
  })
  assertEqual(bodyLimited.outcome, "connection_error", "429 body retry hint is rate limiting")
  assertEqual(bodyLimited.retry_after, 12, "429 body retry hint is honored")
end

-- 4. Transport errors, timeouts, unexpected statuses and missing cookies are connection failures.
do
  for _, result in ipairs({
    { exitCode = 7, stdout = "", stderr = "could not connect" },
    { exitCode = 0, timedOut = true, stdout = "", stderr = "" },
    { exitCode = 28, timedOut = true, stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=partial\r\n", stderr = "" },
  }) do
    local outcome = loginResponse(result)
    assertEqual(outcome.outcome, "connection_error", "transport failure is connection error")
    assertTrue(outcome.reason ~= nil and outcome.reason ~= "", "transport failure has safe reason")
  end

  local serverError = loginResponse({ exitCode = 0, stdout = "HTTP/1.1 500 Internal Server Error\r\n\r\noops-secret" })
  assertEqual(serverError.outcome, "connection_error", "500 is connection error")
  assertTrue(contains(serverError.reason, "500"), "500 reason includes HTTP status")
  assertTrue(not contains(serverError.reason, "oops-secret"), "500 body not echoed")

  local notFound = loginResponse({ exitCode = 0, stdout = "HTTP/1.1 404 Not Found\r\n\r\nmissing" })
  assertEqual(notFound.outcome, "connection_error", "404 is connection error")

  local noCookie = loginResponse({ exitCode = 0, stdout = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"success\":true}" })
  assertEqual(noCookie.outcome, "connection_error", "200 without cookie is not treated as success")

  local redirected, redirectRuns = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 302 Found\r\nLocation: http://evil.example/steal-credentials\r\n\r\n",
  })
  assertEqual(redirected.outcome, "connection_error", "redirect is not followed as success")
  assertEqual(#redirectRuns, 1, "redirect does not launch a second request")
  local redirectArgv = table.concat(redirectRuns[1].argv, " ")
  assertTrue(not contains(redirectArgv, "evil.example"), "redirect location is not requested")
  assertTrue(not contains(redirectArgv, "steal-credentials"), "redirect target is not requested")

  local garbled = loginResponse({ exitCode = 0, stdout = "not http at all" })
  assertEqual(garbled.outcome, "connection_error", "malformed response is connection error")
end

-- 5. Local write/launch failures clean up and surface a safe failure.
do
  local captured = {}
  local client, runCalls = newHarness({ writeResult = false })
  local ok = client:login("http://127.0.0.1:20128", "secret-write-fail", function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(ok, true, "login call handles write failure asynchronously")
  assertEqual(#runCalls, 0, "curl not launched when payload cannot be written")
  assertEqual(#captured, 1, "write failure callback delivered")
  assertEqual(captured[1].outcome, "connection_error", "write failure is safely classified")
  assertTrue(not contains(captured[1].reason, "secret-write-fail"), "write failure reason has no password")
end

-- 6. A launch rejection still removes the written payload.
do
  local client, runCalls, writeCalls, removeCalls = newHarness({ runReturns = false })
  local captured = {}
  client:login("http://127.0.0.1:20128", "secret-launch-fail-2", function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(#writeCalls, 1, "payload written")
  assertEqual(#removeCalls, 1, "payload removed after launch rejection")
  assertEqual(removeCalls[1], writeCalls[1].path, "removed the exact temp payload")
  assertEqual(captured[1].outcome, "connection_error", "launch failure outcome")
end

-- 7. A dropped callback does not leave the temporary password file behind once
-- the bounded login lifetime has elapsed and the host sweeps expired files.
do
  local options = { now = 500 }
  local client, runCalls, writeCalls, _, written = newHarness(options)
  local captured = {}
  client:login("http://127.0.0.1:20128", "dropped-callback-secret", function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(#runCalls, 1, "login process launched")
  local droppedPath = writeCalls[1].path
  assertTrue(written[droppedPath] ~= nil, "payload exists while callback is pending")
  options.now = 520
  client:cleanupExpired()
  assertTrue(written[droppedPath] ~= nil, "payload is kept before the login lifetime elapses")
  options.now = 521
  client:cleanupExpired()
  assertEqual(written[droppedPath], nil, "expired dropped-callback payload is removed")
  assertEqual(#captured, 0, "sweeping does not fabricate a login outcome")

  -- A later login also sweeps an expired pending file before writing a new one.
  local nextPath = nil
  options.now = 600
  client:login("http://127.0.0.1:20128", "second-dropped-secret", function() end)
  nextPath = writeCalls[2].path
  assertTrue(written[nextPath] ~= nil, "second pending payload exists")
  options.now = 621
  client:login("http://127.0.0.1:20128", "third-secret", function() end)
  assertEqual(written[nextPath], nil, "next login sweep removes expired prior payload")
  assertTrue(written[writeCalls[3].path] ~= nil, "new payload remains for new request")

  client:cleanupAll()
  assertEqual(written[writeCalls[3].path], nil, "cleanupAll removes pending payload")
  client:cleanupAll()
  assertEqual(#runCalls, 3, "cleanup never launches login processes")
end

-- 8. Temporary payload tracking starts before write, removal failures stay
-- pending for retry, and a previous instance's deterministic slots are cleaned.
do
  local state = { now = 100, content = nil, removeShouldFail = true, removeAttempts = 0 }
  local client = AuthClient.new({
    run = function() return true end,
    writeFile = function(path, content)
      state.content = content
      state.path = path
      return false
    end,
    removeFile = function()
      state.removeAttempts = state.removeAttempts + 1
      if state.removeShouldFail then return false end
      state.content = nil
      return true
    end,
    dataDir = "/data/observer",
    clock = function() return state.now end,
  })
  local captured = {}
  client:login("http://127.0.0.1:20128", "partial-write-secret", function(outcome)
    captured[#captured + 1] = outcome
  end)
  assertEqual(captured[1].outcome, "connection_error", "failed write reports connection error")
  assertTrue(state.removeAttempts >= 1, "partial write triggers cleanup attempt")
  assertTrue(state.content ~= nil, "failed removal retains the payload for retry")
  client:cleanupExpired()
  assertTrue(state.removeAttempts >= 2, "failed removal remains queued for a later sweep")
  state.removeShouldFail = false
  client:cleanupExpired()
  assertEqual(state.content, nil, "later sweep removes the retained payload")

  local callbackState = { now = 500, file = nil, removeShouldFail = true, removeAttempts = 0 }
  local runCallback = nil
  local successClient = AuthClient.new({
    run = function(argv, callback)
      runCallback = callback
      return true
    end,
    writeFile = function(path, content)
      callbackState.file = { path = path, content = content }
      return true
    end,
    removeFile = function(path)
      callbackState.removeAttempts = callbackState.removeAttempts + 1
      if callbackState.removeShouldFail then return false end
      if callbackState.file and callbackState.file.path == path then callbackState.file = nil end
      return true
    end,
    dataDir = "/data/observer",
    clock = function() return callbackState.now end,
  })
  local successOutcome = nil
  successClient:login("http://127.0.0.1:20128", "retained-removal-secret", function(outcome)
    successOutcome = outcome
  end)
  runCallback({
    exitCode = 0,
    stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=retained-cookie; Path=/\r\n\r\n{}",
  })
  assertEqual(successOutcome.outcome, "success", "login succeeds even when temp removal fails")
  assertTrue(callbackState.file ~= nil, "failed callback cleanup retains payload")
  assertTrue(callbackState.removeAttempts >= 1, "callback cleanup attempted removal")
  callbackState.removeShouldFail = false
  successClient:cleanupExpired()
  assertEqual(callbackState.file, nil, "later sweep retries and removes retained payload")

  -- Failed write whose absent file cannot be removed (false) is confirmed
  -- absent via fileExists and frees tracking instead of exhausting cleanup.
  local absentState = { removeAttempts = 0 }
  local absentClient = AuthClient.new({
    run = function() return true end,
    writeFile = function() return false end,
    removeFile = function()
      absentState.removeAttempts = absentState.removeAttempts + 1
      return false
    end,
    fileExists = function() return false end,
    dataDir = "/data/observer",
    clock = function() return 700 end,
  })
  local absentCaptured = nil
  absentClient:login("http://127.0.0.1:20128", "absent-write-secret", function(outcome)
    absentCaptured = outcome
  end)
  assertEqual(absentCaptured.outcome, "connection_error", "absent failed write is rejected safely")
  assertEqual(absentState.removeAttempts, 1, "failed write attempts removal once")
  absentClient:cleanupExpired()
  assertEqual(absentState.removeAttempts, 1, "confirmed absent file is not retried or retained")

  local sharedFiles = {}
  local function sharedClient()
    local calls = {}
    local c = AuthClient.new({
      run = function(argv, callback)
        calls[#calls + 1] = { argv = argv, callback = callback }
        return true
      end,
      writeFile = function(path, content)
        sharedFiles[path] = content
        return true
      end,
      removeFile = function(path)
        sharedFiles[path] = nil
        return true
      end,
      fileExists = function(path) return sharedFiles[path] ~= nil end,
      dataDir = "/data/shared-observer",
      clock = function() return 100 end,
    })
    return c, calls
  end
  local first, firstCalls = sharedClient()
  first:login("http://127.0.0.1:20128", "old-leftover-one-secret", function() end)
  first:login("http://127.0.0.1:20128", "old-leftover-two-secret", function() end)
  assertTrue(firstCalls[1].argv[1] ~= nil, "first instance launched payloads")
  local oldPaths = {}
  for path, content in pairs(sharedFiles) do
    oldPaths[#oldPaths + 1] = { path = path, content = content }
  end
  assertEqual(#oldPaths, 2, "first instance left two unique pending payloads")

  local second, secondCalls = sharedClient()
  second:login("http://127.0.0.1:20128", "new-instance-secret", function() end)
  local secondPath = nil
  local newPayloadCount = 0
  for path, content in pairs(sharedFiles) do
    if contains(content, "new-instance-secret") then
      secondPath = path
      newPayloadCount = newPayloadCount + 1
    end
  end
  assertEqual(newPayloadCount, 1, "new instance wrote only its own payload")
  for _, old in ipairs(oldPaths) do
    assertTrue(secondPath ~= old.path, "reloaded runtime never reuses pending temp path")
    assertEqual(sharedFiles[old.path], old.content, "old detached process payload is untouched")
  end
  assertEqual(#secondCalls, 1, "new instance launched one login")

  -- Aged orphan temp files are reclaimed via listDir/fileInfo, while recent
  -- files and files tracked by this instance are left untouched.
  local orphanDir = "/data/orphan-observer"
  local orphanFiles = {
    [orphanDir .. "/.login-old-legacy"] = "old-legacy-secret",
    [orphanDir .. "/.login-old-unique"] = "old-unique-secret",
    [orphanDir .. "/.login-recent-active"] = "recent-active-secret",
    [orphanDir .. "/.superseded-abc"] = "1",
  }
  local orphanTimes = {
    [orphanDir .. "/.login-old-legacy"] = 800,
    [orphanDir .. "/.login-old-unique"] = 850,
    [orphanDir .. "/.login-recent-active"] = 990,
    [orphanDir .. "/.superseded-abc"] = 100,
  }
  local orphanRemoved = {}
  local orphanClient = AuthClient.new({
    run = function() return true end,
    writeFile = function(path, content) orphanFiles[path] = content; return true end,
    removeFile = function(path)
      if orphanFiles[path] == nil then return false end
      orphanFiles[path] = nil
      orphanRemoved[#orphanRemoved + 1] = path
      return true
    end,
    fileExists = function(path) return orphanFiles[path] ~= nil end,
    listDir = function(dir)
      local names = {}
      for path in pairs(orphanFiles) do
        if path:sub(1, #dir + 1) == dir .. "/" then names[#names + 1] = path:sub(#dir + 2) end
      end
      return names
    end,
    fileInfo = function(path)
      if orphanFiles[path] == nil then return nil end
      return { size = #orphanFiles[path], mtime = orphanTimes[path] or 1000, isDir = false }
    end,
    dataDir = orphanDir,
    clock = function() return 1000 end,
  })
  orphanClient:cleanupExpired(1000)
  assertEqual(orphanFiles[orphanDir .. "/.login-old-legacy"], nil, "aged legacy orphan cleaned")
  assertEqual(orphanFiles[orphanDir .. "/.login-old-unique"], nil, "aged unique orphan cleaned")
  assertEqual(orphanFiles[orphanDir .. "/.login-recent-active"], "recent-active-secret",
    "recent detached auth file is not disturbed")
  assertEqual(orphanFiles[orphanDir .. "/.superseded-abc"], "1", "non-login files are ignored")

  -- A tracked pending payload is not reclaimed by orphan age while active.
  local trackedPath = nil
  local trackedFiles = {}
  local trackedClient = AuthClient.new({
    run = function() return true end,
    writeFile = function(path, content) trackedPath = path; trackedFiles[path] = content; return true end,
    removeFile = function(path) trackedFiles[path] = nil; return true end,
    fileExists = function(path) return trackedFiles[path] ~= nil end,
    listDir = function()
      local names = {}
      for path in pairs(trackedFiles) do names[#names + 1] = path:match("([^/]+)$") end
      return names
    end,
    fileInfo = function() return { size = 10, mtime = 10, isDir = false } end,
    dataDir = "/data/tracked-observer",
    clock = function() return 1000 end,
  })
  trackedClient:login("http://127.0.0.1:20128", "tracked-active-secret", function() end)
  assertTrue(trackedPath ~= nil and trackedFiles[trackedPath] ~= nil, "tracked payload written")
  trackedClient:cleanupExpired(1000)
  assertEqual(trackedFiles[trackedPath], '{"password":"tracked-active-secret"}',
    "tracked pending payload is not reclaimed as an orphan while active")
end

-- 9. OS-backed exclusive allocation retries collisions with fresh unique
-- paths, waits for async allocation before writing secrets, and fails safely.
do
  local allocations, writes, runs, files = {}, {}, {}, {}
  local client = AuthClient.new({
    allocateExclusive = function(path, callback)
      allocations[#allocations + 1] = { path = path, callback = callback }
      if #allocations == 1 then
        callback({ exitCode = 1, timedOut = false, stdout = "", stderr = "exists" })
      else
        files[path] = ""
        callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
      end
      return true
    end,
    run = function(argv, callback)
      runs[#runs + 1] = { argv = argv, callback = callback }
      return true
    end,
    writeFile = function(path, content)
      writes[#writes + 1] = { path = path, content = content }
      files[path] = content
      return true
    end,
    removeFile = function(path) files[path] = nil; return true end,
    dataDir = "/data/exclusive-observer",
    clock = function() return 1000 end,
  })
  local outcome = nil
  client:login("http://127.0.0.1:20128", "exclusive-login-secret", function(result)
    outcome = result
  end)
  assertEqual(#allocations, 2, "exclusive collision retries with a fresh path")
  assertTrue(allocations[1].path ~= allocations[2].path, "collision path is not reused")
  assertEqual(#writes, 1, "secret written only after exclusive allocation succeeds")
  assertEqual(writes[1].path, allocations[2].path, "secret written to allocated path")
  assertEqual(files[allocations[1].path], nil, "collision path never written")
  assertEqual(#runs, 1, "curl launches after exclusive allocation")
  assertEqual(runs[1].argv[1], "curl", "curl still invoked directly")
  runs[1].callback({
    exitCode = 0,
    timedOut = false,
    stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=exclusive-cookie; Path=/\r\n\r\n{}",
    stderr = "",
  })
  assertEqual(outcome.outcome, "success", "exclusive allocation login succeeds")
  assertEqual(files[allocations[2].path], nil, "allocated payload cleaned after callback")

  local allocCallback = nil
  local asyncWrites, asyncRuns = 0, 0
  local asyncClient = AuthClient.new({
    allocateExclusive = function(_, callback)
      allocCallback = callback
      return true
    end,
    run = function() asyncRuns = asyncRuns + 1; return true end,
    writeFile = function() asyncWrites = asyncWrites + 1; return true end,
    removeFile = function() return true end,
    dataDir = "/data/exclusive-async",
    clock = function() return 1100 end,
  })
  asyncClient:login("http://127.0.0.1:20128", "async-exclusive-secret", function() end)
  assertEqual(asyncWrites, 0, "async allocation does not write before callback")
  assertEqual(asyncRuns, 0, "async allocation does not launch curl before callback")
  allocCallback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(asyncWrites, 1, "async allocation callback writes payload")
  assertEqual(asyncRuns, 1, "async allocation callback launches curl")

  local failedOutcome = nil
  local failedWrites, failedRuns = 0, 0
  local failedClient = AuthClient.new({
    allocateExclusive = function(_, callback)
      callback({ exitCode = 1, timedOut = true, stdout = "", stderr = "" })
      return true
    end,
    run = function() failedRuns = failedRuns + 1; return true end,
    writeFile = function() failedWrites = failedWrites + 1; return true end,
    removeFile = function() return true end,
    dataDir = "/data/exclusive-fail",
    clock = function() return 1200 end,
  })
  failedClient:login("http://127.0.0.1:20128", "failed-exclusive-secret", function(result)
    failedOutcome = result
  end)
  assertEqual(failedOutcome.outcome, "connection_error", "timed-out allocation fails safely")
  assertEqual(failedWrites, 0, "timed-out allocation writes no secret")
  assertEqual(failedRuns, 0, "timed-out allocation launches no curl")
end

-- 10. Async allocation respects stale-generation validity, starts payload TTL
-- at actual write/dispatch, and cleans placeholders when invalidated.
do
  local options = { now = 1000 }
  local files, writes, runs = {}, {}, {}
  local allocCallback = nil
  local valid = true
  local client = AuthClient.new({
    allocateExclusive = function(path, callback)
      files[path] = ""
      allocCallback = { path = path, callback = callback }
      return true
    end,
    run = function(argv, callback)
      runs[#runs + 1] = { argv = argv, callback = callback }
      return true
    end,
    writeFile = function(path, content)
      writes[#writes + 1] = { path = path, content = content }
      files[path] = content
      return true
    end,
    removeFile = function(path) files[path] = nil; return true end,
    fileExists = function(path) return files[path] ~= nil end,
    dataDir = "/data/validity-observer",
    clock = function() return options.now end,
  })
  local outcome = nil
  client:login("http://127.0.0.1:20128", "stale-generation-secret", function(result)
    outcome = result
  end, function() return valid end)
  assertTrue(allocCallback ~= nil, "allocation pending before invalidation")
  valid = false
  allocCallback.callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(#writes, 0, "invalid allocation callback does not write secret")
  assertEqual(#runs, 0, "invalid allocation callback does not launch curl")
  assertEqual(files[allocCallback.path], nil, "invalid allocation releases placeholder")
  assertEqual(outcome ~= nil and outcome.outcome, "connection_error", "invalidated login reports cancellation")

  -- TTL starts at actual write time, not when async allocation began.
  local ttlOptions = { now = 1000 }
  local ttlFiles, ttlWrites, ttlRuns = {}, {}, {}
  local ttlAllocCallback = nil
  local ttlClient = AuthClient.new({
    allocateExclusive = function(path, callback)
      ttlFiles[path] = ""
      ttlAllocCallback = { path = path, callback = callback }
      return true
    end,
    run = function(argv, callback)
      ttlRuns[#ttlRuns + 1] = { argv = argv, callback = callback }
      return true
    end,
    writeFile = function(path, content)
      ttlWrites[#ttlWrites + 1] = { path = path, content = content }
      ttlFiles[path] = content
      return true
    end,
    removeFile = function(path) ttlFiles[path] = nil; return true end,
    fileExists = function(path) return ttlFiles[path] ~= nil end,
    dataDir = "/data/ttl-observer",
    clock = function() return ttlOptions.now end,
  })
  ttlClient:login("http://127.0.0.1:20128", "ttl-delayed-secret", function() end)
  assertTrue(ttlAllocCallback ~= nil, "TTL allocation pending")
  ttlOptions.now = 2000
  ttlAllocCallback.callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(#ttlWrites, 1, "delayed successful allocation writes secret")
  assertEqual(#ttlRuns, 1, "delayed successful allocation launches curl")
  local launchedPath = ttlAllocCallback.path
  assertTrue(ttlFiles[launchedPath] ~= nil, "launched payload exists at write time")
  ttlClient:cleanupExpired(2010)
  assertEqual(ttlFiles[launchedPath], '{"password":"ttl-delayed-secret"}',
    "age from pre-allocation time does not delete newly launched payload")
  ttlClient:cleanupExpired(2021)
  assertEqual(ttlFiles[launchedPath], nil, "payload expires after actual write TTL")

  -- Validity is checked after writing before launching curl.
  local validCalls = 0
  local midFiles, midWrites, midRuns = {}, 0, 0
  local midOutcome = nil
  local midClient = AuthClient.new({
    run = function() midRuns = midRuns + 1; return true end,
    writeFile = function(path, content)
      midWrites = midWrites + 1
      midFiles[path] = content
      return true
    end,
    removeFile = function(path) midFiles[path] = nil; return true end,
    fileExists = function(path) return midFiles[path] ~= nil end,
    dataDir = "/data/mid-validity-observer",
    clock = function() return 3000 end,
  })
  midClient:login("http://127.0.0.1:20128", "mid-validity-secret", function(result)
    midOutcome = result
  end, function()
    validCalls = validCalls + 1
    return validCalls <= 3
  end)
  assertEqual(midWrites, 1, "validity checked before secret write")
  assertEqual(midRuns, 0, "validity checked again before curl launch")
  local midRemaining = 0
  for _ in pairs(midFiles) do midRemaining = midRemaining + 1 end
  assertEqual(midRemaining, 0, "written payload cleaned when launch invalidated")
  assertEqual(midOutcome ~= nil and midOutcome.outcome, "connection_error", "mid-launch invalidation reports cancellation")
end

-- 11. Cancellation after curl dispatch still preserves late rate-limit metadata
-- without exposing response details or credentials.
do
  local valid = true
  local outcome = nil
  local client, runCalls = newHarness({ now = 5000 })
  client:login("http://127.0.0.1:20128", "cancelled-login-secret", function(result)
    outcome = result
  end, function() return valid end)
  assertEqual(#runCalls, 1, "curl dispatch starts while login is valid")
  valid = false
  currentCallback(runCalls)({
    exitCode = 0,
    timedOut = false,
    stdout = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 45\r\n\r\n"
      .. "{\"error\":\"body-secret-token\"}",
    stderr = "",
  })
  assertTrue(outcome ~= nil, "cancelled dispatched curl still reports outcome")
  assertEqual(outcome.outcome, "connection_error", "late 429 stays connection error")
  assertEqual(outcome.rate_limited, true, "late 429 preserves rate_limited metadata")
  assertEqual(outcome.retry_after, 45, "late 429 preserves Retry-After metadata")
  assertTrue(contains(outcome.reason or "", "Too many"), "late 429 keeps safe rate-limit reason")
  assertTrue(not contains(outcome.reason or "", "cancelled-login-secret"), "late 429 never exposes password")
  assertTrue(not contains(outcome.reason or "", "body-secret-token"), "late 429 never exposes response body")
  assertTrue(not contains(tostring(outcome.cookie or ""), "body-secret-token"), "late 429 never exposes body as cookie")

  local nonLimitedValid = true
  local cancelledOutcome = nil
  local client2, runCalls2 = newHarness({ now = 6000 })
  client2:login("http://127.0.0.1:20128", "non-rate-cancel-secret", function(result)
    cancelledOutcome = result
  end, function() return nonLimitedValid end)
  nonLimitedValid = false
  currentCallback(runCalls2)({
    exitCode = 0,
    timedOut = false,
    stdout = "HTTP/1.1 500 Server Error\r\n\r\n{\"error\":\"raw-body-detail\"}",
    stderr = "",
  })
  assertEqual(cancelledOutcome.outcome, "connection_error", "non-429 cancellation remains connection error")
  assertEqual(cancelledOutcome.reason, "Login cancelled", "non-429 cancellation stays generic cancellation")
  assertTrue(cancelledOutcome.rate_limited == nil, "non-429 cancellation has no rate-limit metadata")
end

-- 12. Scope rate-limit deadlines are rechecked across async allocation and
-- immediately before curl dispatch, deferring without sending.
do
  local clock = { now = 1000 }
  local files, writes, runs = {}, {}, {}
  local allocCb = nil
  local outcome = nil
  local deadline = 1030
  local client = AuthClient.new({
    allocateExclusive = function(path, callback)
      files[path] = ""
      allocCb = { path = path, callback = callback }
      return true
    end,
    run = function(argv, callback)
      runs[#runs + 1] = { argv = argv, callback = callback }
      return true
    end,
    writeFile = function(path, content)
      writes[#writes + 1] = { path = path, content = content }
      files[path] = content
      return true
    end,
    removeFile = function(path) files[path] = nil; return true end,
    fileExists = function(path) return files[path] ~= nil end,
    dataDir = "/data/rate-defer-observer",
    clock = function() return clock.now end,
  })
  client:login("http://127.0.0.1:20128", "deferred-allocation-secret", function(result)
    outcome = result
  end, function() return true end, function() return deadline end)
  assertTrue(allocCb ~= nil, "rate defer allocation pending")
  allocCb.callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(#writes, 0, "active deadline during allocation skips writing payload")
  assertEqual(#runs, 0, "active deadline during allocation suppresses curl")
  assertEqual(files[allocCb.path], nil, "deferred allocation placeholder released")
  assertEqual(outcome.outcome, "connection_error", "deferred allocation reports connection state")
  assertEqual(outcome.rate_limited, true, "deferred allocation preserves rate-limited metadata")
  assertEqual(outcome.retry_after, 30, "deferred allocation preserves remaining cooldown")
  assertEqual(outcome.deferred, true, "deferred allocation marks deferred result")
  assertTrue(not contains(tostring(outcome.reason or ""), "deferred-allocation-secret"),
    "deferred result never exposes password")

  -- Deadline becomes active after payload write: still recheck immediately
  -- before curl dispatch and clean the temp payload.
  local clock2 = { now = 2000 }
  local files2, writes2, runs2 = {}, 0, 0
  local deadline2 = nil
  local outcome2 = nil
  local client2 = AuthClient.new({
    run = function() runs2 = runs2 + 1; return true end,
    writeFile = function(path, content)
      writes2 = writes2 + 1
      files2[path] = content
      deadline2 = 2030
      return true
    end,
    removeFile = function(path) files2[path] = nil; return true end,
    fileExists = function(path) return files2[path] ~= nil end,
    dataDir = "/data/rate-dispatch-observer",
    clock = function() return clock2.now end,
  })
  client2:login("http://127.0.0.1:20128", "dispatch-guard-secret", function(result)
    outcome2 = result
  end, function() return true end, function() return deadline2 end)
  assertEqual(writes2, 1, "payload write happened before final dispatch check")
  assertEqual(runs2, 0, "deadline immediately before dispatch suppresses curl")
  local remaining2 = 0
  for _ in pairs(files2) do remaining2 = remaining2 + 1 end
  assertEqual(remaining2, 0, "suppressed dispatch removes written payload")
  assertEqual(outcome2.rate_limited, true, "dispatch deferral preserves rate limit metadata")
  assertEqual(outcome2.retry_after, 30, "dispatch deferral preserves cooldown remaining")

  -- An expired deadline allows the allocation callback to proceed normally.
  local clock3 = { now = 3000 }
  local files3, writes3, runs3 = {}, 0, 0
  local alloc3 = nil
  local outcome3 = nil
  local client3 = AuthClient.new({
    allocateExclusive = function(path, callback)
      files3[path] = ""
      alloc3 = { path = path, callback = callback }
      return true
    end,
    run = function(argv, callback)
      runs3 = runs3 + 1
      return true
    end,
    writeFile = function(path, content)
      writes3 = writes3 + 1
      files3[path] = content
      return true
    end,
    removeFile = function(path) files3[path] = nil; return true end,
    fileExists = function(path) return files3[path] ~= nil end,
    dataDir = "/data/rate-expired-observer",
    clock = function() return clock3.now end,
  })
  local deadline3 = 3005
  client3:login("http://127.0.0.1:20128", "expired-rate-secret", function(result)
    outcome3 = result
  end, function() return true end, function() return deadline3 end)
  clock3.now = 3006
  alloc3.callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
  assertEqual(writes3, 1, "expired deadline still writes payload")
  assertEqual(runs3, 1, "expired deadline allows curl dispatch")
  assertEqual(outcome3, nil, "dispatched login waits for curl result")
end

-- 13. Curl URL globbing is disabled and only a single HTTP(S) authority is
-- accepted, including bracketed IPv6 and subpaths.
do
  for _, baseUrl in ipairs({
    "ftp://127.0.0.1:20128",
    "http://127.0.0.1:20128,http://evil.example:20128",
    "http://127.0.0.1:20128:20129",
    "http://[::1:20128",
    "http://[::1]extra:20128",
    "http://user:pass@127.0.0.1:20128",
    "http://127.0.0.1:20128?x=1",
    "http://127.0.0.1:20128#frag",
    "http://127.0.0.1:20128\\evil",
  }) do
    local client, runCalls, writeCalls = newHarness()
    local outcome = nil
    client:login(baseUrl, "invalid-url-secret", function(result) outcome = result end)
    assertTrue(outcome ~= nil, "invalid base URL reports failure: " .. baseUrl)
    assertEqual(outcome.outcome, "connection_error", "invalid URL is connection error: " .. baseUrl)
    assertEqual(outcome.reason, "Login could not be started", "invalid URL safe reason: " .. baseUrl)
    assertEqual(#runCalls, 0, "invalid URL launches no process: " .. baseUrl)
    assertEqual(#writeCalls, 0, "invalid URL writes no secret: " .. baseUrl)
  end

  local client, runCalls, writeCalls = newHarness()
  local outcome = nil
  client:login("http://[::1]:20128/sub", "ipv6-secret", function(result) outcome = result end)
  assertEqual(#writeCalls, 1, "IPv6 URL writes payload once")
  assertEqual(#runCalls, 1, "IPv6 URL launches curl once")
  assertEqual(runCalls[1].argv[1], "curl", "IPv6 login uses curl")
  assertTrue(argvContains(runCalls[1].argv, "--globoff"), "IPv6 login disables globbing")
  assertTrue(argvContains(runCalls[1].argv, "http://[::1]:20128/sub/api/auth/login"),
    "IPv6 authority and subpath preserved")
  assertEqual(outcome, nil, "IPv6 login waits for curl result")

  local globClient, globRuns = newHarness()
  globClient:login("http://127.0.0.1:20128/{one,two}", "glob-path-secret", function() end)
  assertEqual(#globRuns, 1, "glob-looking path launches one curl")
  assertTrue(argvContains(globRuns[1].argv, "--globoff"), "glob-looking path is protected by --globoff")
  local urlArgs = 0
  for _, argument in ipairs(globRuns[1].argv) do
    if contains(argument, "http://") then urlArgs = urlArgs + 1 end
  end
  assertEqual(urlArgs, 1, "only one login URL argument is passed")
  assertTrue(not argvContains(globRuns[1].argv, "glob-path-secret"),
    "password remains absent from argv")
end

print("auth client tests passed")
