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
      if options.writeResult ~= nil then return options.writeResult end
      written[path] = content
      return true
    end,
    removeFile = function(path)
      removeCalls[#removeCalls + 1] = path
      written[path] = nil
      return true
    end,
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
  assertEqual(mustChange.outcome, "rejected", "403 is rejected")
  assertTrue(contains(mustChange.reason, "default password"), "403 must-change reason is helpful")
  assertTrue(not contains(mustChange.reason, "INITIAL_PASSWORD"), "403 reason does not leak server details")

  local tunnel = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 403 Forbidden\r\n\r\n{\"error\":\"Dashboard access via tunnel is disabled\"}",
  })
  assertEqual(tunnel.outcome, "rejected", "403 tunnel is rejected")
  assertTrue(contains(tunnel.reason, "tunnel"), "403 tunnel reason is helpful")

  local forbidden = loginResponse({ exitCode = 0, stdout = "HTTP/1.1 403 Forbidden\r\n\r\n{}" })
  assertEqual(forbidden.outcome, "rejected", "generic 403 is rejected")
  assertTrue(forbidden.reason ~= nil and forbidden.reason ~= "", "403 reason exists")

  local limited = loginResponse({
    exitCode = 0,
    stdout = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n\r\n{\"error\":\"Too many failed attempts\"}",
  })
  assertEqual(limited.outcome, "rejected", "429 is an auth-blocked state")
  assertTrue(contains(limited.reason, "Too many"), "429 reason mentions attempts")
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

print("auth client tests passed")
