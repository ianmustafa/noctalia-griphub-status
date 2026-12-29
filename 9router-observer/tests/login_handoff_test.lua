local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end

local Handoff = dofile("login_handoff.luau")

local function newHarness(options)
  options = options or {}
  local files = {}
  local dir = options.dataDir or "/tmp/opencode/handoff-test"
  local adapters = {
    dataDir = dir,
    now = options.now or 1000,
    writeFile = function(path, content)
      if options.writeFails then return false end
      files[path] = content
      return true
    end,
    readFile = function(path) return files[path] end,
    removeFile = function(path)
      if options.removeFails and options.removeFails(path) then return false end
      if files[path] == nil then return false end
      files[path] = nil
      return true
    end,
    fileExists = function(path) return files[path] ~= nil end,
    listDir = function()
      local names = {}
      for path in pairs(files) do
        local name = path:sub(#dir + 2)
        names[#names + 1] = name
      end
      return names
    end,
    fileInfo = function(path)
      if files[path] == nil then return nil, "missing" end
      return {
        size = #files[path],
        mtime = options.mtimes and options.mtimes[path] or (options.now or 1000),
        isDir = options.dirs and options.dirs[path] == true,
      }
    end,
  }
  return Handoff, adapters, files, dir
end

-- 1. Publish writes a unique owner-scoped handoff file and carries only
-- non-secret metadata in the shared command.
do
  local _, adapters, files, dir = newHarness({ now = 1000 })
  local server = "http://shown.example:20128"
  local command = Handoff.publish(adapters, "handoff-secret-value", server)
  assertTrue(command ~= nil, "publish returns command")
  assertEqual(command.action, "login", "command action is login")
  assertTrue(Handoff.isValidFilename(command.handoff), "command carries valid filename")
  assertEqual(command.password, nil, "command state carries no password field")
  local path = dir .. "/" .. command.handoff
  assertEqual(files[path], server .. "\nhandoff-secret-value",
    "handoff file binds shown server and stores password")
  assertEqual(command.issued_at, 1000, "issued timestamp recorded")
  assertEqual(command.expires_at, 1015, "bounded expiry recorded")

  local consumed = Handoff.consume(adapters, command, 1005, server)
  assertEqual(consumed, "handoff-secret-value", "valid handoff consumes password")
  assertEqual(files[path], nil, "consume removes file one-shot")
  assertEqual(Handoff.consume(adapters, command, 1006, server), nil,
    "replayed handoff cannot be consumed twice")
end

-- 1c. A handoff bound to the server shown in the panel cannot be consumed by
-- a different active server; mismatch still removes the file one-shot.
do
  local _, adapters, files, dir = newHarness({ now = 1000 })
  local shown = "http://shown.example:20128"
  local active = "http://other.example:20128"
  local command = Handoff.publish(adapters, "race-secret", shown)
  local path = dir .. "/" .. command.handoff
  assertEqual(Handoff.consume(adapters, command, 1001, active), nil,
    "server mismatch discards stale handoff password")
  assertEqual(files[path], nil, "server mismatch still removes handoff file")
  assertEqual(Handoff.publish(adapters, "bad-server-secret", "http://bad\nserver"), nil,
    "server binding rejects control/newline characters")
  assertEqual(Handoff.publish(adapters, "blank-server-secret", ""), nil,
    "server binding requires an explicit server")
end

-- 2. Expired, oversized, malformed or traversal handoffs are rejected and any
-- matching file is removed rather than used.
do
  local _, adapters, files, dir = newHarness({ now = 1000 })
  local server = "http://shown.example:20128"
  local command = Handoff.publish(adapters, "expired-secret", server)
  local path = dir .. "/" .. command.handoff
  assertEqual(Handoff.consume(adapters, command, 1015, server), nil, "expired handoff rejected")
  assertEqual(files[path], nil, "expired handoff file cleanup attempted")
  local tooLong = Handoff.publish(adapters, "too-long-secret", server)
  tooLong.expires_at = tooLong.issued_at + 60
  local longPath = dir .. "/" .. tooLong.handoff
  assertEqual(Handoff.consume(adapters, tooLong, 1001, server), nil, "overlong expiry rejected")
  assertEqual(files[longPath], nil, "overlong handoff removed")

  files[dir .. "/victim"] = "outside-secret"
  assertEqual(Handoff.consume(adapters, {
    action = "login", handoff = "../victim", issued_at = 1000, expires_at = 1010,
  }, 1001, server), nil, "traversal handoff rejected")
  assertEqual(files[dir .. "/victim"], "outside-secret", "outside file untouched")

  local past = Handoff.publish(adapters, "future-issued", server)
  past.issued_at = 1010
  local pastPath = dir .. "/" .. past.handoff
  assertEqual(Handoff.consume(adapters, past, 1005, server), nil, "future issued handoff rejected")
  assertEqual(files[pastPath], nil, "future issued handoff removed")
end

-- 3. Removal failure fails closed; publish failure writes no command; cleanup
-- removes only aged matching handoff files.
do
  local _, adapters, files, dir = newHarness({
    now = 1000,
    removeFails = function(path)
      return path:find(".login-handoff-", 1, true) ~= nil
    end,
  })
  local command = Handoff.publish(adapters, "unremovable-secret", "http://shown.example:20128")
  local path = dir .. "/" .. command.handoff
  assertEqual(Handoff.consume(adapters, command, 1001, "http://shown.example:20128"), nil,
    "removal failure refuses to return password")
  assertEqual(files[path], "http://shown.example:20128\nunremovable-secret",
    "file remains when host removal fails")

  local _, failWrites, _, _ = newHarness({ now = 1000, writeFails = true })
  assertEqual(Handoff.publish(failWrites, "write-fail-secret", "http://shown.example:20128"), nil,
    "publish failure returns no command")

  local cleanMtimes = {}
  local _, clean, cleanFiles, cleanDir = newHarness({ now = 2000, mtimes = cleanMtimes })
  local oldName = ".login-handoff-old-1-1000"
  local recentName = ".login-handoff-recent-2-1990"
  cleanFiles[cleanDir .. "/" .. oldName] = "old"
  cleanFiles[cleanDir .. "/" .. recentName] = "recent"
  cleanFiles[cleanDir .. "/other-file"] = "other"
  cleanMtimes[cleanDir .. "/" .. oldName] = 1000
  cleanMtimes[cleanDir .. "/" .. recentName] = 1990
  local removed = Handoff.cleanup(clean, 2000, 60)
  assertEqual(removed, 1, "cleanup removes one aged handoff")
  assertEqual(cleanFiles[cleanDir .. "/" .. oldName], nil, "aged handoff removed")
  assertEqual(cleanFiles[cleanDir .. "/" .. recentName], "recent", "recent handoff kept")
  assertEqual(cleanFiles[cleanDir .. "/other-file"], "other", "non-handoff file kept")
  assertEqual(Handoff.cleanup(clean, 2000, 0), 1, "zero age cleanup removes remaining handoffs")
  assertEqual(cleanFiles[cleanDir .. "/" .. recentName], nil, "recent handoff removed by exit cleanup")
  assertEqual(cleanFiles[cleanDir .. "/other-file"], "other", "non-handoff file still kept")
end

print("login handoff tests passed")
