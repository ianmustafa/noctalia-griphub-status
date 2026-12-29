-- Bounded one-shot login handoff between the panel and service runtimes.
-- The password is written only to a unique owner-only file in pluginDataDir;
-- shared plugin state carries only the filename metadata and a short expiry.

local M = {}

local PREFIX = ".login-handoff-"
local TTL_SECONDS = 15
local ORPHAN_AGE_SECONDS = 60
local MAX_FILENAME_LENGTH = 160
local counter = 0

M.PREFIX = PREFIX
M.TTL_SECONDS = TTL_SECONDS
M.ORPHAN_AGE_SECONDS = ORPHAN_AGE_SECONDS

local function safeToken(value)
  return (tostring(value or ""):gsub("[^%w]", ""))
end

local function makeInstanceToken()
  local clockPart = safeToken(math.floor((os.clock or function() return 0 end)() * 1000000))
  local token = safeToken(tostring({})) .. clockPart .. safeToken(os.time())
  if token == "" then token = "login" end
  if #token > 40 then token = token:sub(-40) end
  return token
end

local instanceToken = makeInstanceToken()

local function nowValue(now)
  local numeric = tonumber(now)
  if numeric ~= nil and numeric == numeric and numeric ~= math.huge then return numeric end
  return os.time()
end

function M.isValidFilename(name)
  if type(name) ~= "string" then return false end
  if #name <= #PREFIX or #name > MAX_FILENAME_LENGTH then return false end
  if name:sub(1, #PREFIX) ~= PREFIX then return false end
  local rest = name:sub(#PREFIX + 1)
  if rest == "" or rest:find("[^%w%-_%.]") ~= nil then return false end
  if rest:find("%.%.") ~= nil then return false end
  if rest:sub(1, 1) == "." or rest:sub(-1) == "." then return false end
  return true
end

function M.newFilename(now)
  counter = counter + 1
  return PREFIX .. instanceToken .. "-" .. tostring(counter) .. "-"
    .. safeToken(math.floor(nowValue(now)))
end

function M.path(dataDir, filename)
  if type(dataDir) ~= "string" or dataDir == "" or not M.isValidFilename(filename) then
    return nil
  end
  return dataDir .. "/" .. filename
end

function M.buildCommand(filename, now)
  local issued = math.floor(nowValue(now))
  return {
    action = "login",
    handoff = filename,
    issued_at = issued,
    expires_at = issued + TTL_SECONDS,
  }
end

function M.commandValid(command, now)
  if type(command) ~= "table" or command.action ~= "login" then return false end
  if not M.isValidFilename(command.handoff) then return false end
  local issued = tonumber(command.issued_at)
  local expires = tonumber(command.expires_at)
  if issued == nil or expires == nil then return false end
  if issued ~= issued or expires ~= expires or issued == math.huge or expires == math.huge then
    return false
  end
  local current = nowValue(now)
  if expires <= current then return false end
  if issued > current then return false end
  if expires - issued <= 0 or expires - issued > TTL_SECONDS then return false end
  return true
end

local function validTargetServer(server)
  return type(server) == "string" and server ~= ""
    and server:find("[%s%c]") == nil and server:find("\r", 1, true) == nil
    and server:find("\n", 1, true) == nil
end

-- Write a short-lived handoff file bound to the server shown in the panel and
-- return the non-secret shared-state command, or nil if the host could not
-- create it.
function M.publish(adapters, password, targetServer)
  adapters = adapters or {}
  local dataDir = adapters.dataDir
  local passwordValue = password
  if passwordValue == nil then passwordValue = adapters.password end
  local server = targetServer
  if server == nil then server = adapters.server end
  local writeFile = adapters.writeFile
  local fileExists = adapters.fileExists
  if type(dataDir) ~= "string" or dataDir == "" or type(passwordValue) ~= "string"
    or passwordValue == "" or not validTargetServer(server)
    or type(writeFile) ~= "function" then
    return nil
  end
  local content = server .. "\n" .. passwordValue
  local current = nowValue(adapters.now)
  for _ = 1, 8 do
    local filename = M.newFilename(current)
    local path = dataDir .. "/" .. filename
    local exists = false
    if type(fileExists) == "function" then
      local okExists, value = pcall(fileExists, path)
      exists = okExists and value == true
    end
    if not exists then
      local okWrite, written = pcall(writeFile, path, content)
      if okWrite and written == true then
        return M.buildCommand(filename, current)
      end
      return nil
    end
  end
  return nil
end

-- Consume one handoff file for the currently active server. The file is
-- removed even on mismatch/validation failure so a stale handoff cannot be
-- replayed or linger.
function M.consume(adapters, command, now, expectedServer)
  adapters = adapters or {}
  local dataDir = adapters.dataDir
  if type(command) == "table" and M.isValidFilename(command.handoff) then
    local path = M.path(dataDir, command.handoff)
    if path ~= nil and type(adapters.removeFile) == "function" then
      if not M.commandValid(command, now) then
        pcall(adapters.removeFile, path)
        return nil
      end
      local content = nil
      if type(adapters.readFile) == "function" then
        local okRead, value = pcall(adapters.readFile, path)
        if okRead and type(value) == "string" then content = value end
      end
      local okRemove, removed = pcall(adapters.removeFile, path)
      if not okRemove or removed ~= true then
        -- Fail closed unless the host confirms removal; one-shot semantics
        -- cannot be claimed if the file may still be readable.
        return nil
      end
      if type(content) ~= "string" or content == "" then return nil end
      local newlineAt = content:find("\n", 1, true)
      if newlineAt == nil then return nil end
      local boundServer = content:sub(1, newlineAt - 1)
      local password = content:sub(newlineAt + 1)
      if not validTargetServer(boundServer) or password == "" then return nil end
      if not validTargetServer(expectedServer) or boundServer ~= expectedServer then
        return nil
      end
      return password
    end
  end
  return nil
end

-- Remove aged (or all, when maxAge <= 0) handoff files when the host exposes
-- directory listing and metadata.
function M.cleanup(adapters, now, maxAge)
  adapters = adapters or {}
  local dataDir = adapters.dataDir
  local listDir = adapters.listDir
  local fileInfo = adapters.fileInfo
  local removeFile = adapters.removeFile
  if type(dataDir) ~= "string" or dataDir == "" then return 0 end
  if type(listDir) ~= "function" or type(fileInfo) ~= "function"
    or type(removeFile) ~= "function" then
    return 0
  end
  local current = nowValue(now)
  local age = tonumber(maxAge)
  if age == nil then age = ORPHAN_AGE_SECONDS end
  local okList, entries = pcall(listDir, dataDir)
  if not okList or type(entries) ~= "table" then return 0 end
  local removed = 0
  for _, name in ipairs(entries) do
    if M.isValidFilename(name) then
      local path = dataDir .. "/" .. name
      local okInfo, info = pcall(fileInfo, path)
      if okInfo and type(info) == "table" and info.isDir ~= true
        and type(info.mtime) == "number" then
        local expired = age <= 0 or (current - info.mtime >= age)
        if expired then
          local okRemove, result = pcall(removeFile, path)
          if okRemove and result ~= false then removed = removed + 1 end
        end
      end
    end
  end
  return removed
end

return M
