local sha256 = require("./sha256.luau")

local M = {}

local DEFAULT_BASE_URL = "http://localhost:20128"
local DEFAULT_CLI_TOKEN_PATH = "~/.9router"
local CLI_TOKEN_SALT = "9r-cli-auth"
local INITIAL_RETRY_SECONDS = 2
local MAX_RETRY_SECONDS = 20
local AUTH_REQUEST_TIMEOUT_SECONDS = 35
local SECRET_OPERATION_TIMEOUT_SECONDS = 12
local WAKE_GAP_SECONDS = 80
local MAX_CONCURRENT_AUTH_OPERATIONS = 2
local MAX_CONCURRENT_MANUAL_LOGIN_OPERATIONS = 1
local ERASE_FAILURE_WARNING = "Could not remove the remembered password from the system secret store"
local SAVE_FAILURE_WARNING = "Could not save password in the system secret store"
local READ_FAILURE_WARNING = "Could not read the remembered password from the system secret store"
local TOMBSTONE_PREFIX = ".erase-pending-"
local SUPERSEDED_PREFIX = ".superseded-"
local TOMBSTONE_CONTENT = "1"

local function trim(value)
  return tostring(value or ""):match("^%s*(.-)%s*$")
end

local function validAuthority(authority)
  if type(authority) ~= "string" or authority == "" then return false end
  if authority:find("[%s%c]") or authority:find("@", 1, true)
    or authority:find(",", 1, true) or authority:find("\\", 1, true) then
    return false
  end
  if authority:sub(1, 1) == "[" then
    local closeAt = authority:find("]", 2, true)
    if closeAt == nil then return false end
    local host = authority:sub(2, closeAt - 1)
    if host == "" or host:find(":", 1, true) == nil
      or host:find("[^%x:%.]") then
      return false
    end
    local rest = authority:sub(closeAt + 1)
    if rest ~= "" then
      local port = rest:match("^:(%d+)$")
      if port == nil then return false end
      local number = tonumber(port)
      if number == nil or number <= 0 or number > 65535 then return false end
    end
    return true
  end
  if authority:find("[%[%]{}]") then return false end
  local host, port = authority:match("^([^:]+):(%d+)$")
  if host == nil then
    if authority:find(":", 1, true) then return false end
    host = authority
  else
    local number = tonumber(port)
    if number == nil or number <= 0 or number > 65535 then return false end
  end
  return host ~= "" and host:find("[^%w%.%-_]") == nil
end

local function normalizeBaseUrl(raw)
  if type(raw) ~= "string" then
    return nil, "Server URL is not configured"
  end
  local value = trim(raw)
  if value == "" then
    return nil, "Server URL is not configured"
  end

  local scheme, rest = value:match("^(%a[%w+%-%.]*)://(.*)$")
  if not scheme then
    scheme, rest = "http", value
  end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "Server URL must use HTTP or HTTPS"
  end
  if rest == "" or rest:find("[%s%?#]") then
    return nil, "Server URL is invalid"
  end
  local authority, path = rest:match("^([^/]+)(/?.*)$")
  if authority == nil or authority == "" then
    return nil, "Server URL is invalid"
  end
  if authority:find("@", 1, true) then
    return nil, "Server URL must not include credentials"
  end
  if not validAuthority(authority) then
    return nil, "Server URL is invalid"
  end
  authority = authority:lower()
  path = path or ""
  while #path > 0 and path:sub(-1) == "/" do
    path = path:sub(1, -2)
  end
  if path ~= "" and path:sub(1, 1) ~= "/" then
    path = "/" .. path
  end
  return scheme .. "://" .. authority .. path
end

local function computeCliToken(host, pathSetting)
  local path = pathSetting
  if type(host.expandPath) == "function" then
    local ok, expanded = pcall(host.expandPath, path)
    if ok and type(expanded) == "string" and expanded ~= "" then
      path = expanded
    end
  end
  if type(host.readFile) ~= "function" or type(path) ~= "string" or path == "" then
    return nil
  end
  local okMid, machineIdRaw = pcall(host.readFile, path .. "/machine-id")
  local okSecret, cliSecretRaw = pcall(host.readFile, path .. "/auth/cli-secret")
  if not okMid or not okSecret then return nil end
  if type(machineIdRaw) ~= "string" or type(cliSecretRaw) ~= "string" then return nil end
  local machineId = trim(machineIdRaw)
  local cliSecret = trim(cliSecretRaw)
  if machineId == "" or cliSecret == "" then return nil end
  return sha256.hex(machineId .. CLI_TOKEN_SALT .. cliSecret):sub(1, 16)
end

function M.new(adapters)
  adapters = adapters or {}
  local host = adapters.host or {}
  local http = adapters.http
  local login = adapters.login
  local secretStore = adapters.secretStore or {}
  local publish = adapters.publish
  local clock = adapters.clock
  local data = adapters.data

  local function callSecret(name, ...)
    local method = secretStore[name]
    if type(method) ~= "function" then return nil end
    local ok, result
    if secretStore._methods_use_colon == true then
      ok, result = pcall(method, secretStore, ...)
    else
      ok, result = pcall(method, ...)
    end
    if not ok then return false end
    return result
  end

  local function resolveDataDir()
    if type(host.pluginDataDir) == "function" then
      local ok, value = pcall(host.pluginDataDir)
      if ok and type(value) == "string" and value ~= "" then return value end
    end
    if type(host.dataDir) == "string" and host.dataDir ~= "" then return host.dataDir end
    return nil
  end

  -- Marker filenames hash the configured server scope. Cache the digest per
  -- server so repeated guard reads/writes and password replacement callbacks
  -- do not redo pure-Luau SHA-256 inside a host CPU-budget window.
  local markerDigests = {}
  local function markerDigest(scope)
    local digest = markerDigests[scope]
    if digest == nil then
      digest = sha256.hex(scope)
      markerDigests[scope] = digest
    end
    return digest
  end

  local function markerPath(prefix, scope)
    if type(scope) ~= "string" or scope == "" then return nil end
    local dir = resolveDataDir()
    if dir == nil then return nil end
    return dir .. "/" .. prefix .. markerDigest(scope)
  end

  local function tombstonePath(scope)
    return markerPath(TOMBSTONE_PREFIX, scope)
  end

  local function supersededPath(scope)
    return markerPath(SUPERSEDED_PREFIX, scope)
  end

  local function writeMarker(prefix, scope)
    local path = markerPath(prefix, scope)
    if path == nil or type(host.writeFile) ~= "function" then return false end
    local ok, result = pcall(host.writeFile, path, TOMBSTONE_CONTENT)
    return ok and result == true
  end

  local function removeMarker(prefix, scope)
    local path = markerPath(prefix, scope)
    if path == nil or type(host.removeFile) ~= "function" then return false end
    local ok, result = pcall(host.removeFile, path)
    return ok and result == true
  end

  local function writeEraseTombstone(scope)
    return writeMarker(TOMBSTONE_PREFIX, scope)
  end

  local function removeEraseTombstone(scope)
    return removeMarker(TOMBSTONE_PREFIX, scope)
  end

  local function writeSupersededMarker(scope)
    return writeMarker(SUPERSEDED_PREFIX, scope)
  end

  local function removeSupersededMarker(scope)
    return removeMarker(SUPERSEDED_PREFIX, scope)
  end

  local function markerState(path)
    if path == nil then return "unavailable" end
    local hasRead = type(host.readFile) == "function"
    local hasExists = type(host.fileExists) == "function"
    if not hasRead and not hasExists then return "unavailable" end
    if hasRead then
      local okRead, content = pcall(host.readFile, path)
      if not okRead then return "unreadable" end
      if content ~= nil then return "present" end
    end
    if not hasExists then return "unavailable" end
    local okExists, exists = pcall(host.fileExists, path)
    if not okExists or type(exists) ~= "boolean" then return "unreadable" end
    if exists then return "present" end
    if hasRead then return "absent" end
    return "unavailable"
  end

  local function tombstoneState(scope)
    return markerState(tombstonePath(scope))
  end

  local function supersededState(scope)
    return markerState(supersededPath(scope))
  end

  local function warningContains(warning, part)
    return type(warning) == "string" and warning:find(part, 1, true) ~= nil
  end

  local function withEraseWarning(warning, guardActive, saveFailed)
    if not guardActive then return warning end
    if saveFailed then
      return ERASE_FAILURE_WARNING .. " " .. SAVE_FAILURE_WARNING
    end
    if warning == nil or warning == "" then return ERASE_FAILURE_WARNING end
    if warningContains(warning, ERASE_FAILURE_WARNING) then return warning end
    return ERASE_FAILURE_WARNING .. " " .. warning
  end

  local function stripEraseWarning(warning)
    if not warningContains(warning, ERASE_FAILURE_WARNING) then return warning end
    if warning == ERASE_FAILURE_WARNING then return nil end
    if warning:sub(1, #ERASE_FAILURE_WARNING) == ERASE_FAILURE_WARNING then
      local rest = warning:sub(#ERASE_FAILURE_WARNING + 1):gsub("^%s+", "")
      if rest ~= "" then return rest end
      return nil
    end
    return warning
  end

  local function stripSaveWarning(warning)
    if not warningContains(warning, SAVE_FAILURE_WARNING) then return warning end
    local startAt = warning:find(SAVE_FAILURE_WARNING, 1, true)
    local rest = warning:sub(1, startAt - 1) .. warning:sub(startAt + #SAVE_FAILURE_WARNING)
    rest = rest:gsub("^%s+", ""):gsub("%s+$", "")
    if rest == "" then return nil end
    return rest
  end

  local function guardedStorageWarning(eraseGuard, saveGuard, existing)
    if eraseGuard then
      return withEraseWarning(existing, true, saveGuard == true)
    end
    if saveGuard then
      if warningContains(existing, SAVE_FAILURE_WARNING) then return existing end
      if existing == nil or existing == "" then return SAVE_FAILURE_WARNING end
      return existing .. " " .. SAVE_FAILURE_WARNING
    end
    return existing
  end

  -- Secret-store operations are serialized per server scope so async erases
  -- cannot race later stores or same-scope loads. Queued reads are dropped on
  -- generation changes or failed-erase guards; pending mutations coalesce to
  -- the final ordering. Timed-out reads release the queue while late callbacks
  -- are ignored and unconfirmed physical operations remain counted until settle.
  local secretQueues = {}
  local failedEraseScopes = {}
  local failedSaveScopes = {}
  local supersededScopes = {}
  local guardWriteFailedScopes = {}
  local scopeReplacementToken = {}
  local scopeActiveToken = {}
  local scopeStoredTokens = {}
  local saveAttemptTokens = {}
  local replacementTokenSeq = 0

  local function hasSaveAttempt(scope, token)
    return scope ~= nil and token ~= nil and saveAttemptTokens[scope] == token
  end

  local function markSaveAttempt(scope, token)
    if scope ~= nil and token ~= nil then saveAttemptTokens[scope] = token end
  end

  local function clearSaveAttempt(scope)
    if scope ~= nil then saveAttemptTokens[scope] = nil end
  end
  local pendingReplacementLogins = {}
  local pendingReplacementHandoffs = {}
  local guardFallbackEraseTokens = {}
  local guardFallbackEraseQueued = {}
  local pendingTimeoutCancels = {}
  local pendingEraseCounts = {}
  local rateLimitedUntil = {}
  local rateLimitReason = {}
  local rejectedTrialReasons = {}

  local function bumpActiveToken(scope)
    replacementTokenSeq = replacementTokenSeq + 1
    scopeActiveToken[scope] = replacementTokenSeq
    return replacementTokenSeq
  end

  local function bumpReplacementToken(scope)
    replacementTokenSeq = replacementTokenSeq + 1
    scopeReplacementToken[scope] = replacementTokenSeq
    scopeActiveToken[scope] = replacementTokenSeq
    return replacementTokenSeq
  end

  local function recordRateLimit(scope, untilTime, reason)
    if type(scope) ~= "string" or scope == "" or untilTime == nil then return end
    local existing = rateLimitedUntil[scope]
    if existing == nil or untilTime > existing then
      rateLimitedUntil[scope] = untilTime
      rateLimitReason[scope] = reason or rateLimitReason[scope]
    end
  end

  local function incPendingErase(scope)
    if type(scope) ~= "string" or scope == "" then return end
    pendingEraseCounts[scope] = (pendingEraseCounts[scope] or 0) + 1
  end

  local function decPendingErase(scope)
    if type(scope) ~= "string" or scope == "" then return end
    local count = (pendingEraseCounts[scope] or 0) - 1
    if count <= 0 then
      pendingEraseCounts[scope] = nil
    else
      pendingEraseCounts[scope] = count
    end
  end

  local function dropQueuedItem(item, reason)
    if item == nil then return end
    item.secret = nil
    if item.kind == "erase" then decPendingErase(item.scope) end
    local callback = item.onComplete
    item.onComplete = nil
    if type(callback) == "function" then
      pcall(callback, { ok = false }, false, true, reason)
    end
  end

  local function coalescePendingMutations(queue)
    local items = queue.items
    local mutationIndices = {}
    for index, item in ipairs(items) do
      if item.kind == "store" or item.kind == "erase" then
        mutationIndices[#mutationIndices + 1] = index
      end
    end
    if #mutationIndices <= 1 then return end
    local lastIndex = mutationIndices[#mutationIndices]
    local lastItem = items[lastIndex]
    local keep = {}
    local preserveStoreIndex = nil
    if lastItem.kind == "store" then
      for index = #mutationIndices - 1, 1, -1 do
        local candidate = mutationIndices[index]
        if items[candidate].kind == "erase" then
          keep[candidate] = true
          break
        end
      end
    elseif lastItem.keepStoreAfter and lastItem.token ~= nil then
      for index = #mutationIndices - 1, 1, -1 do
        local candidate = mutationIndices[index]
        local item = items[candidate]
        if item.kind == "store" and item.token == lastItem.token then
          preserveStoreIndex = candidate
          break
        end
      end
    end
    keep[lastIndex] = true
    local remaining = {}
    for index, item in ipairs(items) do
      if index == preserveStoreIndex then
        -- Reinserted immediately after the newer erase to preserve erase-then-store order.
      elseif item.kind == "store" or item.kind == "erase" then
        if keep[index] then
          remaining[#remaining + 1] = item
          if index == lastIndex and preserveStoreIndex ~= nil then
            remaining[#remaining + 1] = items[preserveStoreIndex]
          end
        else
          dropQueuedItem(item, "coalesced")
        end
      else
        remaining[#remaining + 1] = item
        if index == lastIndex and preserveStoreIndex ~= nil then
          remaining[#remaining + 1] = items[preserveStoreIndex]
        end
      end
    end
    queue.items = remaining
  end

  local resumeQueueCompletion

  local function drainSecretQueue(scope, queue)
    if queue.active then return end
    local item = queue.items[1]
    if item == nil then
      if secretQueues[scope] == queue then
        secretQueues[scope] = nil
      end
      return
    end
    queue.activeItem = item
    queue.activeItemDispatched = false
    queue.active = true
    table.remove(queue.items, 1)
    local cancel = nil
    local function complete(result, accepted, skipped, reason)
      if item.completionStarted == true or queue.completion ~= nil then return end
      if queue.activeItem ~= item then return end
      -- Persist the completion result and callback before detaching the item
      -- so an interrupted accounting/callback/release step can resume later
      -- without re-dispatching the physical operation.
      local completion = {
        item = item,
        result = result,
        accepted = accepted,
        skipped = skipped,
        reason = reason,
        callback = item.onComplete,
        cancel = cancel,
        accounted = false,
        handoffPersisted = false,
        callbackDone = false,
        callbackOk = true,
        callbackErr = nil,
      }
      queue.completion = completion
      item.completionStarted = true
      item.onComplete = nil
      item.secret = nil
      local ok, err = resumeQueueCompletion(scope, queue)
      if not ok then error(err, 0) end
    end
    cancel = function()
      if item.completionStarted == true or queue.activeItem ~= item
        or queue.completion ~= nil then
        return
      end
      complete({ ok = false }, false, true, "cancelled")
    end
    if type(item.shouldSkip) == "function" then
      local okSkip, skip = pcall(item.shouldSkip)
      if not okSkip or skip == true then
        complete({ ok = false }, false, true, "should_skip")
        return
      end
    end
    if type(item.onStart) == "function" then
      local okStart = pcall(item.onStart)
      if not okStart then
        complete({ ok = false }, false)
        return
      end
    end
    item.dispatched = true
    if item.op ~= nil then
      item.op.inFlight = true
      item.op.cancelQueue = cancel
    end
    local function settlePhysical()
      if type(item.onSettle) == "function" then
        pcall(item.onSettle)
      end
    end
    local accepted = nil
    local ok = pcall(function()
      if item.kind == "store" then
        local storeSecret = item.secret
        item.secret = nil
        queue.activeItemDispatched = true
        accepted = callSecret("store", scope, storeSecret, function(result)
          complete(result, true)
        end)
      elseif item.kind == "load" then
        queue.activeItemDispatched = true
        accepted = callSecret("load", scope, function(result)
          settlePhysical()
          complete(result, true)
        end)
      else
        queue.activeItemDispatched = true
        accepted = callSecret("erase", scope, function(result)
          complete(result, true)
        end)
      end
    end)
    if (not ok or accepted == false) and item.completionStarted ~= true then
      settlePhysical()
      complete({ ok = false }, false)
    end
  end

  resumeQueueCompletion = function(scope, queue)
    local completion = queue.completion
    if completion == nil then return true end
    local item = completion.item
    item.completionStarted = true
    if item.op ~= nil and completion.cancel ~= nil
      and item.op.cancelQueue == completion.cancel then
      item.op.cancelQueue = nil
    end
    if not completion.accounted then
      if item.kind == "erase" then
        local count = (pendingEraseCounts[scope] or 0) - 1
        if count <= 0 then
          pendingEraseCounts[scope] = nil
        else
          pendingEraseCounts[scope] = count
        end
      end
      completion.accounted = true
    end
    if not completion.handoffPersisted then
      local handoffToken = item.handoffToken
      if handoffToken ~= nil and completion.skipped ~= true
        and completion.accepted ~= false
        and type(completion.result) == "table" and completion.result.ok == true
        and scopeReplacementToken[scope] == handoffToken then
        local pending = pendingReplacementLogins[scope]
        if pending ~= nil and pending.token == handoffToken then
          if guardFallbackEraseTokens[scope] == handoffToken then
            guardFallbackEraseTokens[scope] = nil
            guardFallbackEraseQueued[scope] = nil
          end
          pendingReplacementHandoffs[scope] = {
            token = handoffToken,
            password = pending.password,
            manual = pending.manual == true,
            explicit = pending.explicit == true,
            cleanupDone = false,
          }
        end
      end
      completion.handoffPersisted = true
    end
    if not completion.callbackDone then
      local callback = completion.callback
      if type(callback) == "function" then
        local ok, err = pcall(callback, completion.result, completion.accepted, completion.skipped, completion.reason); completion.callbackOk, completion.callbackErr, completion.callback, completion.callbackDone = ok, err, nil, true
      else
        completion.callbackDone = true
      end
    end
    if queue.activeItem == item then
      queue.active = false
      queue.activeItemDispatched = nil
      queue.activeItem = nil
    end
    queue.completion = nil
    drainSecretQueue(scope, queue)
    if completion.callbackOk == false then
      return false, completion.callbackErr
    end
    return true
  end

  local function clearUnqueuedFallbackErase(scope)
    if guardFallbackEraseTokens[scope] ~= nil and guardFallbackEraseQueued[scope] ~= true then
      guardFallbackEraseTokens[scope] = nil
      guardFallbackEraseQueued[scope] = nil
      return true
    end
    return false
  end

  local function hasQueuedFallbackErase(scope, token)
    return guardFallbackEraseQueued[scope] == true
      and guardFallbackEraseTokens[scope] ~= nil
      and (token == nil or guardFallbackEraseTokens[scope] == token)
  end

  local function pumpSecretQueue(scope)
    local queue = secretQueues[scope]
    if queue == nil then return end
    if queue.completion ~= nil then
      local ok, err = resumeQueueCompletion(scope, queue)
      if not ok then error(err, 0) end
      return
    end
    if queue.active then
      if queue.activeItem ~= nil and queue.activeItemDispatched ~= true then
        local item = queue.activeItem
        if queue.items[1] ~= item then
          table.insert(queue.items, 1, item)
        end
        queue.activeItem = nil
        queue.activeItemDispatched = nil
        queue.active = false
      else
        return
      end
    end
    if #queue.items > 0 then
      drainSecretQueue(scope, queue)
    end
  end

  local function processPendingTimeoutCancels()
    local firstErr = nil
    local index = 1
    while index <= #pendingTimeoutCancels do
      local cancel = pendingTimeoutCancels[index]
      if type(cancel) ~= "function" then
        table.remove(pendingTimeoutCancels, index)
      else
        local ok, err = pcall(cancel)
        if ok then
          table.remove(pendingTimeoutCancels, index)
        else
          if firstErr == nil then firstErr = err end
          index = index + 1
        end
      end
    end
    return firstErr
  end

  local function enqueueSecretOp(kind, scope, secret, onComplete, options)
    local queue = secretQueues[scope]
    if queue == nil then
      queue = { active = false, items = {} }
      secretQueues[scope] = queue
    end
    local onQueued = options and options.onQueued
    local item = {
      kind = kind,
      scope = scope,
      secret = secret,
      onComplete = onComplete,
      shouldSkip = options and options.shouldSkip,
      onStart = options and options.onStart,
      onSettle = options and options.onSettle,
      op = options and options.op,
      token = options and options.token,
      handoffToken = options and options.handoffToken,
      keepStoreAfter = options and options.keepStoreAfter,
      dispatched = false,
    }
    queue.items[#queue.items + 1] = item
    if type(onQueued) == "function" then onQueued() end
    if kind == "erase" then incPendingErase(scope) end
    if kind == "store" or kind == "erase" then
      coalescePendingMutations(queue)
    end
    drainSecretQueue(scope, queue)
    return true
  end

  local function invalidateQueuedStores(onlyScope)
    local emptyScopes = {}
    for scope, queue in pairs(secretQueues) do
      if onlyScope == nil or onlyScope == scope then
        local remaining = {}
        for _, item in ipairs(queue.items) do
          if item.kind == "store" and item.dispatched ~= true then
            dropQueuedItem(item, "invalidated")
          else
            remaining[#remaining + 1] = item
          end
        end
        queue.items = remaining
        if not queue.active and #remaining == 0 then
          emptyScopes[#emptyScopes + 1] = scope
        end
      end
    end
    for _, scope in ipairs(emptyScopes) do secretQueues[scope] = nil end
  end

  local function storageBlocked(scope)
    return failedEraseScopes[scope] == true or supersededScopes[scope] == true
  end

  local self = {
    generation = 0,
    loginInFlight = false,
    loginInFlightManual = false,
    sessionCookie = nil,
    currentPassword = nil,
    currentPasswordManual = false,
    credentialStored = false,
    saveCleanupPending = false,
    preLoginCredential = nil,
    forwardTrial = nil,
    guardBlockedLookupScope = nil,
    eraseOnReject = false,
    credential_epoch = 0,
    pendingAuthAt = nil,
    pendingAuthOp = nil,
    pendingSecretOp = nil,
    pendingAuthRestart = false,
    pendingAuthRestartExplicit = false,
    replacementGuardPending = false,
    replacementAttemptToken = nil,
    loginContinuationSeq = 0,
    active_auth_ops = {},
    active_auth_count = 0,
    unconfirmed_auth_ops = {},
    unconfirmed_auth_count = 0,
    last_update_at = nil,
    retry_at = nil,
    retry_delay = 0,
    lookupRetry = false,
    cliToken = nil,
    status = "unconfigured",
    reason = nil,
    base_url = "",
    auth_mode = "password",
    remember_password = false,
    remember_requested = false,
    remembered = false,
    storage_status = "not_requested",
    storage_warning = nil,
    updated_at = 0,
    state = nil,
  }

  function self:now()
    if type(clock) == "function" then
      local ok, value = pcall(clock)
      if ok and type(value) == "number" then return value end
    end
    return os.time()
  end

  function self:getConfig(key)
    if type(host.getConfig) == "function" then
      local ok, value = pcall(host.getConfig, key)
      if ok then return value end
    end
    return nil
  end

  function self:rateLimitDeadline(scope)
    local untilTime = rateLimitedUntil[scope]
    if untilTime == nil then return nil end
    if self:now() >= untilTime then
      rateLimitedUntil[scope] = nil
      rateLimitReason[scope] = nil
      return nil
    end
    return untilTime
  end

  local function authOpTimeout(op)
    if op.kind == "secret" then return SECRET_OPERATION_TIMEOUT_SECONDS end
    return AUTH_REQUEST_TIMEOUT_SECONDS
  end

  function self:authPhysicalCount()
    return self.active_auth_count + self.unconfirmed_auth_count
  end

  function self:finishAuthOp(op)
    if op == nil or op.finished then return end
    op.finished = true
    if self.active_auth_ops[op] then
      self.active_auth_ops[op] = nil
      self.active_auth_count = self.active_auth_count - 1
    end
    if self.pendingAuthOp == op then self.pendingAuthOp = nil end
    if self.pendingSecretOp == op then self.pendingSecretOp = nil end
  end

  function self:holdUnconfirmedAuthOp(op)
    if op == nil or not op.inFlight or op.unconfirmed then return end
    op.unconfirmed = true
    self.unconfirmed_auth_ops[op] = true
    self.unconfirmed_auth_count = self.unconfirmed_auth_count + 1
  end

  function self:settleAuthOpPhysical(op)
    if op == nil then return end
    op.inFlight = false
    if not op.unconfirmed then return end
    op.unconfirmed = false
    if self.unconfirmed_auth_ops[op] then
      self.unconfirmed_auth_ops[op] = nil
      self.unconfirmed_auth_count = self.unconfirmed_auth_count - 1
    end
    self:maybeRunPendingAuthOp()
  end

  function self:markFailedErase(scope)
    if type(scope) ~= "string" or scope == "" then return end
    failedEraseScopes[scope] = true
    writeEraseTombstone(scope)
    if self.auth_mode == "password" and self.base_url == scope then
      self.storage_status = "failed"
      local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
      self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
      self:emit()
    end
  end

  function self:clearFailedErase(scope, silent, clearSuperseded, suppressUi)
    if type(scope) ~= "string" or scope == "" then return false end
    removeEraseTombstone(scope)
    local eraseCleared = tombstoneState(scope) == "absent"
    if eraseCleared then
      failedEraseScopes[scope] = nil
    else
      failedEraseScopes[scope] = true
    end
    local supersededCleared = true
    if clearSuperseded then
      removeSupersededMarker(scope)
      if supersededState(scope) == "absent" then
        supersededScopes[scope] = nil
        failedSaveScopes[scope] = nil
      else
        supersededScopes[scope] = true
        failedSaveScopes[scope] = true
        supersededCleared = false
      end
    end
    if eraseCleared and supersededCleared then
      guardWriteFailedScopes[scope] = nil
    end
    if not eraseCleared then
      if not suppressUi and self.auth_mode == "password" and self.base_url == scope then
        self.storage_status = "failed"
        local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
        self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
        if not silent then self:emit() end
      end
      return false
    end
    local changed = false
    if not suppressUi and self.auth_mode == "password" and self.base_url == scope then
      local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
      if saveGuard then
        self.storage_status = "failed"
        self.storage_warning = guardedStorageWarning(false, true, self.storage_warning)
        changed = true
      else
        local warning = self.storage_warning
        if warningContains(warning, ERASE_FAILURE_WARNING) then
          warning = stripEraseWarning(warning)
        end
        if warningContains(warning, SAVE_FAILURE_WARNING) then
          warning = stripSaveWarning(warning)
        end
        if warning ~= self.storage_warning then
          self.storage_warning = warning
          if warning == nil and self.storage_status == "failed" then
            self.storage_status = "not_requested"
          end
          changed = true
        end
      end
    end
    if changed and not silent then self:emit() end
    return eraseCleared and supersededCleared
  end

  local function confirmSupersededMarker(scope)
    local state = supersededState(scope)
    return state == "present", state
  end

  function self:ensureSupersededGuard(scope, token)
    if type(scope) ~= "string" or scope == "" then return false end
    supersededScopes[scope] = true
    local currentToken = token
    if currentToken == nil then
      currentToken = scopeReplacementToken[scope]
      if currentToken == nil then currentToken = bumpReplacementToken(scope) end
    end
    local markerWritten = writeSupersededMarker(scope)
    local markerStateValue = nil
    if not markerWritten then
      local present
      present, markerStateValue = confirmSupersededMarker(scope)
      markerWritten = present
    end
    if not markerWritten and markerStateValue ~= "present" then
      -- The first call may have failed before creating the marker; retry once
      -- only after checking whether a completed write was interrupted or the
      -- marker state could not be read safely.
      if writeSupersededMarker(scope) then
        markerWritten = true
      else
        local present
        present, markerStateValue = confirmSupersededMarker(scope)
        markerWritten = present
      end
    end
    if markerWritten then return true end
    guardWriteFailedScopes[scope] = true
    local eraseToken = currentToken
    if markerStateValue == "absent" and type(secretStore.erase) == "function" then
      if not hasQueuedFallbackErase(scope, eraseToken) then
        guardFallbackEraseTokens[scope] = eraseToken
        guardFallbackEraseQueued[scope] = false
        enqueueSecretOp("erase", scope, nil, function(result, accepted, skipped)
          if guardFallbackEraseTokens[scope] == eraseToken then
            guardFallbackEraseTokens[scope] = nil
            guardFallbackEraseQueued[scope] = nil
          end
          if skipped then
            if scopeReplacementToken[scope] == eraseToken
              and type(self.preLoginCredential) == "table"
              and self.preLoginCredential.scope == scope then
              self.preLoginCredential.oldEntryState = "unknown"
            end
            return
          end
          if accepted == false then result = { ok = false } end
          if scopeReplacementToken[scope] ~= eraseToken then return end
          if type(result) == "table" and result.ok == true then
            if type(self.preLoginCredential) == "table"
              and self.preLoginCredential.scope == scope then
              self.preLoginCredential.oldEntryState = "erased"
            end
            self:clearFailedErase(scope, true, true)
            local handoff = pendingReplacementHandoffs[scope]
            if handoff ~= nil and handoff.token == eraseToken then
              handoff.cleanupDone = true
            end
            self:resumePendingReplacement(scope, eraseToken)
          else
            if type(self.preLoginCredential) == "table"
              and self.preLoginCredential.scope == scope then
              -- Erase failure, timeout, or metadata confirmation failure leaves
              -- the old keyring entry state unconfirmed.
              self.preLoginCredential.oldEntryState = "unknown"
            end
            failedEraseScopes[scope] = true
            writeEraseTombstone(scope)
            if self.auth_mode == "password" and self.base_url == scope then
              local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
              self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
              if pendingReplacementLogins[scope] ~= nil then
                self:waitForReplacementGuard()
              else
                self:emit()
              end
            end
          end
        end, {
          token = eraseToken,
          handoffToken = eraseToken,
          keepStoreAfter = true,
          onQueued = function()
            if guardFallbackEraseTokens[scope] == eraseToken then
              guardFallbackEraseQueued[scope] = true
            end
          end,
        })
      end
    elseif markerStateValue == "absent" then
      failedEraseScopes[scope] = true
      writeEraseTombstone(scope)
    end
    if not supersededScopes[scope] and guardWriteFailedScopes[scope] ~= true then
      return true
    end
    if self.auth_mode == "password" and self.base_url == scope then
      local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
      self.storage_warning = guardedStorageWarning(failedEraseScopes[scope] == true,
        saveGuard, self.storage_warning)
    end
    return false
  end

  function self:acceptReplacementGuard(scope, options)
    if type(scope) ~= "string" or scope == "" then return false, nil end
    local token = nil
    if type(options) == "table" then
      token = options.token
      if token == nil and options.reuseAttemptToken == true then
        token = self.replacementAttemptToken
      end
    end
    if token == nil then token = bumpReplacementToken(scope) end
    self.replacementAttemptToken = token
    if type(self.preLoginCredential) == "table" and self.preLoginCredential.scope == scope then
      self.preLoginCredential.token = token
    end
    local settled = self:ensureSupersededGuard(scope, token)
    return settled, token
  end

  function self:waitForReplacementGuard()
    if failedEraseScopes[self.base_url] == true then
      self:setState("storage_error", "Could not secure the saved password change")
    else
      self:setState("connecting", "Waiting for credential storage")
    end
  end

  function self:pendingMarkerRetryEligible()
    local scope = self.base_url
    clearUnqueuedFallbackErase(scope)
    local pending = pendingReplacementLogins[scope]
    return pending ~= nil
      and pending.token ~= nil
      and pending.token == self.replacementAttemptToken
      and pending.token == scopeReplacementToken[scope]
      and guardWriteFailedScopes[scope] == true
      and not hasQueuedFallbackErase(scope)
      and failedEraseScopes[scope] ~= true
  end

  function self:armPendingMarkerRetry()
    if not self:pendingMarkerRetryEligible() then return false end
    self:scheduleRetry()
    return true
  end

  function self:retryPendingMarkerGuard()
    local scope = self.base_url
    local pending = pendingReplacementLogins[scope]
    if not self:pendingMarkerRetryEligible() then return false end
    if self.retry_at == nil or self:now() < self.retry_at then return false end
    -- Arm the next paced retry before calling interruptible guard work so a
    -- callback abort cannot leave marker persistence without a retry timer.
    self.retry_at = nil
    self:scheduleRetry()
    local token = pending.token
    self.replacementAttemptToken = token
    local settled = self:ensureSupersededGuard(scope, token)
    if settled then
      self:clearRetry()
      if guardWriteFailedScopes[scope] == true
        and failedEraseScopes[scope] ~= true and failedSaveScopes[scope] ~= true then
        guardWriteFailedScopes[scope] = nil
        if self.auth_mode == "password" and self.base_url == scope then
          local warning = self.storage_warning
          if warningContains(warning, SAVE_FAILURE_WARNING) then
            warning = stripSaveWarning(warning)
          end
          self.storage_warning = warning
          if warning == nil and self.storage_status == "failed" then
            self.storage_status = "not_requested"
          end
        end
      end
      self:resumePendingReplacement(scope, token)
    else
      if hasQueuedFallbackErase(scope) or failedEraseScopes[scope] == true then
        self:clearRetry()
      end
      if scope == self.base_url then
        local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
        self.storage_warning = guardedStorageWarning(failedEraseScopes[scope] == true,
          saveGuard, self.storage_warning)
        self:waitForReplacementGuard()
      end
    end
    return true
  end

  function self:completeReplacementHandoff(scope, handoff)
    if handoff == nil then return false end
    local pending = pendingReplacementLogins[scope]
    if scopeReplacementToken[scope] ~= handoff.token
      or (self.replacementAttemptToken ~= nil and self.replacementAttemptToken ~= handoff.token) then
      pendingReplacementHandoffs[scope] = nil
      return false
    end
    if pending ~= nil and pending.token ~= handoff.token then
      pendingReplacementHandoffs[scope] = nil
      return false
    end
    if scope ~= self.base_url or self.currentPassword ~= handoff.password then
      pendingReplacementHandoffs[scope] = nil
      if pending ~= nil and pending.token == handoff.token then
        pendingReplacementLogins[scope] = nil
      end
      return false
    end
    if self.loginInFlight then
      local op = self.pendingAuthOp
      if op ~= nil and op.inFlight == true then
        pendingReplacementHandoffs[scope] = nil
        if pending ~= nil and pending.token == handoff.token then
          pendingReplacementLogins[scope] = nil
        end
        return true
      end
      if op ~= nil then
        self:finishAuthOp(op)
        self:settleAuthOpPhysical(op)
        self.pendingAuthOp = nil
      end
      self.pendingAuthAt = nil
      self.loginInFlight = false
      self.loginInFlightManual = false
    elseif self.pendingAuthOp ~= nil or self.pendingAuthAt ~= nil then
      pendingReplacementHandoffs[scope] = nil
      if pending ~= nil and pending.token == handoff.token then
        pendingReplacementLogins[scope] = nil
      end
      return true
    end
    if type(self.preLoginCredential) == "table" and self.preLoginCredential.scope == scope then
      self.preLoginCredential.oldEntryState = "erased"
    end
    if guardFallbackEraseTokens[scope] == handoff.token then
      guardFallbackEraseTokens[scope] = nil
      guardFallbackEraseQueued[scope] = nil
    end
    if handoff.cleanupDone ~= true then
      self:clearFailedErase(scope, true, true)
      handoff.cleanupDone = true
    end
    if pending ~= nil and pending.token == handoff.token then
      pendingReplacementLogins[scope] = nil
    end
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.loginContinuationSeq = self.loginContinuationSeq + 1
    self:startLogin(handoff.password, self.generation, handoff.manual == true,
      handoff.explicit == true)
    if pendingReplacementHandoffs[scope] == handoff then
      pendingReplacementHandoffs[scope] = nil
    end
    return true
  end

  function self:processPendingReplacementHandoffs()
    local scopes = {}
    for scope in pairs(pendingReplacementHandoffs) do
      scopes[#scopes + 1] = scope
    end
    for _, scope in ipairs(scopes) do
      local handoff = pendingReplacementHandoffs[scope]
      if handoff ~= nil then
        self:completeReplacementHandoff(scope, handoff)
      end
    end
    return #scopes > 0
  end

  function self:resumePendingReplacement(scope, token)
    local handoff = pendingReplacementHandoffs[scope]
    if handoff ~= nil and handoff.token == token then
      return self:completeReplacementHandoff(scope, handoff)
    end
    local pending = pendingReplacementLogins[scope]
    if pending == nil or pending.token ~= token then return end
    if scopeReplacementToken[scope] ~= token
      or (self.replacementAttemptToken ~= nil and self.replacementAttemptToken ~= token) then
      pendingReplacementLogins[scope] = nil
      return
    end
    pendingReplacementLogins[scope] = nil
    if scope ~= self.base_url then return end
    if self.currentPassword ~= pending.password then return end
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.loginContinuationSeq = self.loginContinuationSeq + 1
    self:startLogin(pending.password, self.generation, pending.manual, pending.explicit == true)
  end

  function self:dropQueuedSecretLoads()
    local emptyScopes = {}
    for scope, queue in pairs(secretQueues) do
      local remaining = {}
      for _, item in ipairs(queue.items) do
        if item.kind == "load" and item.dispatched ~= true then
          if item.op ~= nil and not item.op.finished then
            self:finishAuthOp(item.op)
          end
        else
          remaining[#remaining + 1] = item
        end
      end
      if not queue.active and #remaining == 0 then
        emptyScopes[#emptyScopes + 1] = scope
      else
        queue.items = remaining
      end
    end
    for _, scope in ipairs(emptyScopes) do secretQueues[scope] = nil end
  end

  function self:manualOverflowCount()
    local count = 0
    local seen = {}
    for op in pairs(self.active_auth_ops) do
      if op.manualOverflow then
        seen[op] = true
        count = count + 1
      end
    end
    for op in pairs(self.unconfirmed_auth_ops) do
      if op.manualOverflow and not seen[op] then
        count = count + 1
      end
    end
    return count
  end

  function self:hasActiveLoginOp()
    for op in pairs(self.active_auth_ops) do
      if op.kind == "login" and op.inFlight and op.explicitRequest == true then
        return true
      end
    end
    return false
  end

  function self:canReserveAuthOp(kind, manual)
    local count = self:authPhysicalCount()
    local totalLimit = MAX_CONCURRENT_AUTH_OPERATIONS + MAX_CONCURRENT_MANUAL_LOGIN_OPERATIONS
    if count < MAX_CONCURRENT_AUTH_OPERATIONS then return true, false end
    if count >= totalLimit then return false, false end
    if manual == true and kind == "login"
      and self:manualOverflowCount() == 0 and not self:hasActiveLoginOp() then
      return true, true
    end
    return false, false
  end

  function self:reserveAuthOp(kind, deferredStart, manual, explicitRequest)
    local allowed, overflow = self:canReserveAuthOp(kind, manual)
    if not allowed then return nil end
    local startedAt = nil
    if not deferredStart then startedAt = self:now() end
    local op = {
      kind = kind,
      startedAt = startedAt,
      finished = false,
      manualOverflow = overflow,
      explicitRequest = explicitRequest == true,
    }
    self.active_auth_ops[op] = true
    self.active_auth_count = self.active_auth_count + 1
    return op
  end

  function self:expireStaleAuthOps()
    local current = self:now()
    local ops = {}
    for op in pairs(self.active_auth_ops) do ops[#ops + 1] = op end
    local expiredOps = {}
    local currentSecretTimedOut = false
    for _, op in ipairs(ops) do
      if op.startedAt ~= nil and current - op.startedAt > authOpTimeout(op) then
        expiredOps[#expiredOps + 1] = op
        if self.pendingSecretOp == op then currentSecretTimedOut = true end
      end
    end
    local timedOutLookup = currentSecretTimedOut and self.status == "connecting"
      and not self.loginInFlight and self.pendingAuthAt == nil
    if timedOutLookup then
      self.lookupRetry = true
      if self.retry_at == nil then self:scheduleRetry() end
      self.pendingAuthAt = nil
    end
    local expired = #expiredOps > 0
    for _, op in ipairs(expiredOps) do
      if type(op.cancelQueue) == "function" then
        pendingTimeoutCancels[#pendingTimeoutCancels + 1] = op.cancelQueue
        op.cancelQueue = nil
      end
      if op.inFlight then self:holdUnconfirmedAuthOp(op) end
      self:finishAuthOp(op)
    end
    local cancelErr = processPendingTimeoutCancels()
    local publishOk, publishErr = true, nil
    if timedOutLookup then
      publishOk, publishErr = pcall(function()
        self:setState("storage_error", "Remembered password lookup timed out")
      end)
    end
    if cancelErr ~= nil then error(cancelErr, 0) end
    if not publishOk then error(publishErr, 0) end
    return expired
  end

  function self:snapshot()
    local snapshot = {
      status = self.status,
      reason = self.reason,
      base_url = self.base_url,
      auth_mode = self.auth_mode,
      remember_password = self.remember_password,
      remembered = self.remembered,
      storage_status = self.storage_status,
      storage_warning = self.storage_warning,
      updated_at = self.updated_at,
    }
    if data ~= nil and type(data.snapshot) == "function" then
      local dataState = data:snapshot()
      if type(dataState) == "table" then
        for key, value in pairs(dataState) do
          -- The controller owns the configured server URL; data starts with an
          -- empty base_url until a session begins and must not erase it from
          -- setup/login states (the panel binds handoffs to this address).
          if key ~= "base_url" then snapshot[key] = value end
        end
      end
    end
    return snapshot
  end

  function self:emit()
    self.updated_at = self:now()
    local snapshot = self:snapshot()
    self.state = snapshot
    if type(publish) == "function" then
      publish(snapshot)
    end
    return self.state
  end

  function self:setState(status, reason)
    self.status = status
    self.reason = reason
    return self:emit()
  end

  function self:setUnconfigured(reason)
    return self:setState("unconfigured", reason or "Enter a password to connect")
  end

  function self:setConnected(reason)
    self:clearRetry()
    self.pendingAuthRestart = false
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    return self:setState("connected", reason)
  end

  function self:authHeaders(accept)
    local headers = { "Accept: " .. (accept or "application/json") }
    if self.auth_mode == "cli_token" then
      if self.cliToken ~= nil and self.cliToken ~= "" then
        headers[#headers + 1] = "x-9r-cli-token: " .. self.cliToken
      end
    elseif self.sessionCookie ~= nil and self.sessionCookie ~= "" then
      headers[#headers + 1] = "Cookie: " .. self.sessionCookie
    end
    return headers
  end

  function self:startData()
    if data == nil or type(data.setSession) ~= "function" or self.base_url == "" then return end
    data:setSession(self.base_url, function(accept) return self:authHeaders(accept) end)
  end

  function self:stopDataSession(silent)
    -- Silent stop is opt-in only for transitions that publish a replacement
    -- auth state immediately afterward. Default stops publish the cleared
    -- activity/busy state (for example on service exit).
    if data ~= nil and type(data.stop) == "function" then
      if silent == true then
        data:stop({ silent = true })
      else
        data:stop()
      end
    end
  end

  function self:resetData()
    if data ~= nil and type(data.reset) == "function" then data:reset() end
  end

  function self:clearRetry()
    self.retry_at = nil
    self.retry_delay = 0
    self.lookupRetry = false
  end

  function self:scheduleRetry(minimumDelay)
    if self.retry_delay == 0 then
      self.retry_delay = INITIAL_RETRY_SECONDS
    else
      self.retry_delay = math.min(self.retry_delay * 2, MAX_RETRY_SECONDS)
    end
    local serverDelay = tonumber(minimumDelay)
    if serverDelay ~= nil and serverDelay == serverDelay
      and serverDelay > 0 and serverDelay < math.huge then
      self.retry_at = self:now() + math.min(serverDelay, 3600)
    else
      self.retry_at = self:now() + self.retry_delay
    end
  end

  function self:startLogin(password, generation, manualCredential, explicitRequest, options)
    local connectingPublished = type(options) == "table" and options.connectingPublished == true
    if pendingReplacementLogins[self.base_url] ~= nil then
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self.pendingAuthRestart = false
      self.pendingAuthRestartExplicit = false
      self.pendingAuthOp = nil
      self:waitForReplacementGuard()
      return
    end
    local rateDeadline = self:rateLimitDeadline(self.base_url)
    if rateDeadline ~= nil then
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self.pendingAuthRestart = false
      self.pendingAuthRestartExplicit = false
      self.pendingAuthOp = nil
      self:setState("connection_error", rateLimitReason[self.base_url] or "Too many login attempts; try again later")
      self.retry_at = rateDeadline
      return
    end
    self.loginInFlight = true
    -- Request origin (explicit validated user replacement) is distinct from
    -- password provenance (`manualCredential`) used for reserved-slot retries.
    self.loginInFlightManual = explicitRequest == true
    if not connectingPublished then self.pendingAuthAt = nil end
    if type(login) ~= "function" then
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self:setState("connection_error", "Login is unavailable")
      return
    end
    local op = self:reserveAuthOp("login", false, manualCredential == true,
      explicitRequest == true)
    if op == nil then
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self.pendingAuthRestart = true
      self.pendingAuthRestartExplicit = explicitRequest == true
      self:setState("connecting", "Waiting to retry sign in")
      return
    end
    self.pendingAuthOp = op
    if not connectingPublished then
      -- Arm watchdog recovery before publishing the connecting state so a
      -- callback abort during publication or dispatch is recovered by updates.
      self.pendingAuthAt = self:now()
      self:setState("connecting", "Signing in")
    elseif self.pendingAuthAt == nil then
      self.pendingAuthAt = self:now()
    end
    local loginScope = self.base_url
    local delivered = false
    local function onLoginResult(result)
      delivered = true
      local retryAfter = type(result) == "table" and tonumber(result.retry_after) or nil
      local rateLimited = type(result) == "table" and (result.rate_limited == true or retryAfter ~= nil)
      local function recordStaleRateLimit()
        if not rateLimited then return end
        local delay = retryAfter
        if delay == nil or delay ~= delay or delay <= 0 or delay == math.huge then
          delay = INITIAL_RETRY_SECONDS
        end
        delay = math.min(delay, 3600)
        local untilTime = self:now() + delay
        recordRateLimit(loginScope, untilTime, (type(result) == "table" and result.reason)
          or "Too many login attempts; try again later")
      end
      local recordedBeforePending = false
      if rateLimited and (generation ~= self.generation or op.unconfirmed == true) then
        -- Record before settling the physical operation, because settling an
        -- expired unconfirmed op can immediately resume a pending login.
        recordStaleRateLimit()
        recordedBeforePending = true
      end
      self:finishAuthOp(op)
      self:settleAuthOpPhysical(op)
      if generation ~= self.generation then
        if rateLimited and not recordedBeforePending then recordStaleRateLimit() end
        self:maybeRunPendingAuthOp()
        return
      end
      local currentScopeToken = scopeReplacementToken[loginScope]
      local policyFallback = self.preLoginCredential
      if policyFallback ~= nil and policyFallback.token ~= currentScopeToken then
        policyFallback = nil
        self.preLoginCredential = nil
      end
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      local outcome = type(result) == "table" and result.outcome or "connection_error"
      local function restoreCommittedIdentity()
        -- Durable guards always win over cached saved identity: never restore
        -- remembered/saved UI state for a guarded scope.
        if tombstoneState(loginScope) ~= "absent" then
          failedEraseScopes[loginScope] = true
        end
        if supersededState(loginScope) ~= "absent" then
          supersededScopes[loginScope] = true
        end
        local eraseGuard = failedEraseScopes[loginScope] == true
        local saveGuard = failedSaveScopes[loginScope] == true
          or guardWriteFailedScopes[loginScope] == true
          or supersededScopes[loginScope] == true
        if eraseGuard or saveGuard then
          self.credentialStored = false
          self.remembered = false
          return false, eraseGuard, saveGuard
        end
        local activeToken = scopeActiveToken[loginScope]
        if activeToken ~= nil and scopeStoredTokens[loginScope] == activeToken then
          self.credentialStored = true
          self.remembered = true
          self.storage_status = "saved"
          self.storage_warning = nil
          self.saveCleanupPending = false
          self.eraseOnReject = true
          return true, false, false
        end
        return false, false, false
      end
      if outcome == "success" and type(result.cookie) == "string" and result.cookie ~= "" then
        local forwardedTrial = self.forwardTrial
        local forwardedSuccess = type(forwardedTrial) == "table"
          and forwardedTrial.scope == loginScope
          and forwardedTrial.password == password
        self.preLoginCredential = nil
        self.forwardTrial = nil
        self.replacementAttemptToken = nil
        self.loginInFlightManual = false
        rejectedTrialReasons[loginScope] = nil
        if forwardedSuccess and type(forwardedTrial.token) == "number" then
          -- The new credential is authenticated now: commit its identity as
          -- the superseding persistence token only at this point.
          scopeReplacementToken[loginScope] = forwardedTrial.token
          scopeActiveToken[loginScope] = forwardedTrial.token
          clearSaveAttempt(loginScope)
        end
        self.sessionCookie = result.cookie
        self.eraseOnReject = true
        local existingDeadline = rateLimitedUntil[loginScope]
        if existingDeadline == nil or self:now() >= existingDeadline then
          rateLimitedUntil[loginScope] = nil
          rateLimitReason[loginScope] = nil
        end
        local remember = self.remember_password
        if not remember then
          self.credentialStored = false
          self.saveCleanupPending = false
          clearSaveAttempt(self.base_url)
          self.remembered = false
          if failedEraseScopes[self.base_url] == true or guardWriteFailedScopes[self.base_url] == true then
            self.storage_status = "failed"
            local eraseGuard = failedEraseScopes[self.base_url] == true
            local saveGuard = failedSaveScopes[self.base_url] == true
              or guardWriteFailedScopes[self.base_url] == true
            self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, nil)
          else
            self.storage_status = "not_requested"
            self.storage_warning = nil
          end
        elseif self.credentialStored then
          self.remembered = true
          self.storage_status = "saved"
          self.storage_warning = nil
          self.saveCleanupPending = false
        else
          local scope = self.base_url
          local tokenForCredential = scopeReplacementToken[scope]
          if tokenForCredential == nil then
            tokenForCredential = bumpReplacementToken(scope)
          end
          if self.saveCleanupPending and hasSaveAttempt(scope, tokenForCredential) then
            -- The keyring write already succeeded; retry only guard-marker
            -- cleanup and stay failed until absence is confirmed.
            local cleared = self:clearFailedErase(scope, true, true, true)
            if cleared then
              self.saveCleanupPending = false
              clearSaveAttempt(scope)
              self.credentialStored = true
              self.remembered = true
              self.storage_status = "saved"
              self.storage_warning = nil
            else
              local eraseGuard = failedEraseScopes[scope] == true
              local saveGuard = failedSaveScopes[scope] == true
                or guardWriteFailedScopes[scope] == true
              self.credentialStored = false
              self.remembered = false
              self.storage_status = "failed"
              self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
            end
          elseif hasSaveAttempt(scope, tokenForCredential) then
            -- Preserve an outstanding or previously failed save for this exact
            -- credential token; a prior credential's failure is not this one.
            self.remembered = self.storage_status == "saved"
          else
            markSaveAttempt(scope, tokenForCredential)
            local tokenAtStore = tokenForCredential
            self.saveCleanupPending = false
            self.credentialStored = false
            self.storage_status = "pending"
            self.remembered = false
            local hadStorageWarning = failedEraseScopes[scope] == true
              or failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
            if supersededScopes[scope] then
              self:ensureSupersededGuard(scope, tokenAtStore)
            end
            if hadStorageWarning then
              local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
              self.storage_warning = guardedStorageWarning(failedEraseScopes[scope] == true,
                saveGuard, self.storage_warning)
            else
              self.storage_warning = nil
            end
            self:setState("connected", nil)
            self:startData()
            if type(secretStore.store) == "function" then
              local function onStored(storeResult)
                if scopeReplacementToken[scope] ~= tokenAtStore then return end
                local isCurrent = scope == self.base_url
                local activeIdentity = scopeActiveToken[scope] == tokenAtStore
                local canUpdateUI = isCurrent and activeIdentity
                  and self.auth_mode == "password" and self.remember_password == true
                local resumeGuardedLookup = false
                if type(storeResult) == "table" and storeResult.ok == true then
                  local cleared = self:clearFailedErase(scope, true, true, not canUpdateUI)
                  if cleared then
                    scopeStoredTokens[scope] = tokenAtStore
                    if not canUpdateUI and saveAttemptTokens[scope] == tokenAtStore then
                      clearSaveAttempt(scope)
                    end
                  elseif scopeStoredTokens[scope] == tokenAtStore then
                    scopeStoredTokens[scope] = nil
                  end
                  if canUpdateUI then
                    if cleared then
                      self.credentialStored = true
                      self.saveCleanupPending = false
                      clearSaveAttempt(scope)
                      self.remembered = true
                      self.storage_status = "saved"
                      self.storage_warning = nil
                      if self.guardBlockedLookupScope == scope
                        and self.base_url == scope
                        and self.status ~= "connected" then
                        resumeGuardedLookup = true
                      end
                    else
                      -- Successful write is not a saved state until marker
                      -- cleanup/removal is confirmed.
                      self.credentialStored = false
                      self.saveCleanupPending = true
                      self.remembered = false
                      self.storage_status = "failed"
                      local eraseGuard = failedEraseScopes[scope] == true
                      local saveGuard = failedSaveScopes[scope] == true
                        or guardWriteFailedScopes[scope] == true
                      self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
                    end
                  end
                else
                  if scopeStoredTokens[scope] == tokenAtStore then
                    scopeStoredTokens[scope] = nil
                  end
                  failedSaveScopes[scope] = true
                  supersededScopes[scope] = true
                  if not writeSupersededMarker(scope) then guardWriteFailedScopes[scope] = true end
                  if canUpdateUI then
                    local eraseGuard = failedEraseScopes[scope] == true
                    self.credentialStored = false
                    self.saveCleanupPending = false
                    self.remembered = false
                    self.storage_status = "failed"
                    self.storage_warning = guardedStorageWarning(eraseGuard, true, self.storage_warning)
                  end
                end
                if canUpdateUI and not resumeGuardedLookup then self:emit() end
                if resumeGuardedLookup then
                  self.guardBlockedLookupScope = nil
                  self:initialize()
                end
              end
              enqueueSecretOp("store", scope, password, function(storeResult, accepted, skipped, reason)
                if skipped then
                  if reason == "invalidated" and scope == self.base_url
                    and scopeReplacementToken[scope] == tokenAtStore then
                    clearSaveAttempt(scope)
                    self.saveCleanupPending = false
                  end
                  if scope == self.base_url and self.storage_status == "pending"
                    and scopeReplacementToken[scope] == tokenAtStore then
                    if self.remember_password and self.auth_mode == "password" then
                      self.remembered = false
                      if reason == "coalesced" then
                        self.storage_status = "failed"
                        local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
                        self.storage_warning = guardedStorageWarning(failedEraseScopes[scope] == true,
                          true or saveGuard, self.storage_warning)
                      else
                        self.storage_status = "not_requested"
                        self.remembered = false
                        if failedEraseScopes[scope] == true then
                          local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
                          self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
                        else
                          self.storage_warning = nil
                        end
                      end
                    else
                      self.storage_status = "not_requested"
                      self.remembered = false
                      if failedEraseScopes[scope] == true then
                        local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
                        self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
                      else
                        self.storage_warning = nil
                      end
                    end
                    self:emit()
                  end
                  return
                end
                if accepted == false then storeResult = { ok = false } end
                onStored(storeResult)
              end, {
                token = tokenAtStore,
                shouldSkip = function()
                  return scopeReplacementToken[scope] ~= tokenAtStore
                end,
              })
            else
              failedSaveScopes[scope] = true
              supersededScopes[scope] = true
              if not writeSupersededMarker(scope) then guardWriteFailedScopes[scope] = true end
              self.credentialStored = false
              self.saveCleanupPending = false
              self.remembered = false
              self.storage_status = "failed"
              self.storage_warning = guardedStorageWarning(
                failedEraseScopes[scope] == true, true, self.storage_warning)
              self:setState("connected", nil)
            end
            return
          end
        end
        self:setConnected(nil)
        self:startData()
      elseif outcome == "policy_denied" or outcome == "blocked" then
        self.sessionCookie = nil
        local forwardedTrial = self.forwardTrial
        self.forwardTrial = nil
        if type(forwardedTrial) == "table"
          and forwardedTrial.scope == loginScope
          and forwardedTrial.password == password then
          if type(forwardedTrial.token) == "number"
            and scopeActiveToken[loginScope] == forwardedTrial.token then
            scopeActiveToken[loginScope] = scopeReplacementToken[loginScope]
          end
          self.currentPassword = nil
          self.currentPasswordManual = false
          self.credentialStored = false
          self.remembered = false
          self.eraseOnReject = false
          self.storage_status = "not_requested"
          self.storage_warning = nil
        end
        if type(policyFallback) == "table" then
          local oldEntryState = policyFallback.oldEntryState
          if oldEntryState == "unknown" then
            -- The old keyring entry may or may not exist. Keep durable guards
            -- instead of clearing metadata so reloads/restarts stay fail-closed.
            self.currentPassword = nil
            self.currentPasswordManual = false
            self.credentialStored = false
            self.saveCleanupPending = false
            clearSaveAttempt(self.base_url)
            self.eraseOnReject = false
            self.remembered = false
            failedEraseScopes[self.base_url] = true
            writeEraseTombstone(self.base_url)
            local saveGuard = failedSaveScopes[self.base_url] == true
              or guardWriteFailedScopes[self.base_url] == true
              or supersededScopes[self.base_url] == true
            self.storage_status = "failed"
            self.storage_warning = guardedStorageWarning(true, saveGuard, self.storage_warning)
          else
            local cleaned = self:clearFailedErase(self.base_url, true, true, true)
            local oldEntryConfirmedPresent = oldEntryState == "present"
              or (oldEntryState == nil and policyFallback.oldEntryErased ~= true)
            if cleaned and self.remember_password and oldEntryConfirmedPresent then
              self.currentPassword = policyFallback.currentPassword
              self.currentPasswordManual = policyFallback.currentPasswordManual == true
              self.credentialStored = policyFallback.credentialStored == true
              self.remembered = policyFallback.remembered == true
              self.storage_status = policyFallback.storage_status
              self.storage_warning = policyFallback.storage_warning
              self.eraseOnReject = policyFallback.eraseOnReject == true
            else
              self.currentPassword = nil
              self.currentPasswordManual = false
              self.credentialStored = false
              self.saveCleanupPending = false
              clearSaveAttempt(self.base_url)
              self.eraseOnReject = false
              self.remembered = false
              local eraseGuard = failedEraseScopes[self.base_url] == true
              local saveGuard = failedSaveScopes[self.base_url] == true
                or guardWriteFailedScopes[self.base_url] == true
                or supersededScopes[self.base_url] == true
              if eraseGuard or saveGuard then
                self.storage_status = "failed"
                self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
              else
                self.storage_status = "not_requested"
                self.storage_warning = nil
              end
            end
          end
          self.preLoginCredential = nil
        end
        if type(forwardedTrial) == "table"
          and forwardedTrial.scope == loginScope
          and forwardedTrial.password == password then
          local restored, eraseGuard, saveGuard = restoreCommittedIdentity()
          if not restored and (eraseGuard or saveGuard) then
            self.credentialStored = false
            self.remembered = false
            self.storage_status = "failed"
            self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
          end
        end
        self:clearRetry()
        self:setState("authentication_required",
          (type(result) == "table" and result.reason) or "Login blocked by 9Router policy")
      elseif outcome == "rejected" then
        local forwardedTrial = self.forwardTrial
        local forwardedRejected = type(forwardedTrial) == "table"
          and forwardedTrial.scope == loginScope
          and forwardedTrial.password == password
        if forwardedRejected then
          rejectedTrialReasons[loginScope] = (type(result) == "table" and result.reason)
            or "Authentication required"
          if type(forwardedTrial.token) == "number"
            and scopeActiveToken[loginScope] == forwardedTrial.token then
            scopeActiveToken[loginScope] = scopeReplacementToken[loginScope]
          end
        end
        self.preLoginCredential = nil
        self.forwardTrial = nil
        self.replacementAttemptToken = nil
        self.sessionCookie = nil
        self.currentPassword = nil
        self.currentPasswordManual = false
        self.credentialStored = false
        self.saveCleanupPending = false
        clearSaveAttempt(self.base_url)
        self.credential_epoch = self.credential_epoch + 1
        if not forwardedRejected then bumpReplacementToken(self.base_url) end
        self.remembered = false
        self.storage_status = "not_requested"
        self.storage_warning = nil
        if supersededScopes[self.base_url] ~= true then
          failedSaveScopes[self.base_url] = nil
        end
        if failedEraseScopes[self.base_url] == true then
          self.storage_warning = guardedStorageWarning(true,
            failedSaveScopes[self.base_url] == true or guardWriteFailedScopes[self.base_url] == true, nil)
        end
        if forwardedRejected then
          local restored, eraseGuard, saveGuard = restoreCommittedIdentity()
          if not restored and (eraseGuard or saveGuard) then
            self.credentialStored = false
            self.remembered = false
            self.storage_status = "failed"
            self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
          end
        end
        self:clearRetry()
        -- A rejected forwarded trial must never erase a preserved prior
        -- credential/keyring entry, even if that prior save just restored
        -- saved UI state with eraseOnReject semantics for normal logins.
        local wantsErase = (not forwardedRejected)
          and self.remember_password and self.eraseOnReject
        local shouldErase = wantsErase and type(secretStore.erase) == "function"
        self.eraseOnReject = false
        self:setState("authentication_required", result.reason or "Authentication required")
        if wantsErase and not shouldErase then
          self:markFailedErase(self.base_url)
        end
        if shouldErase then
          local scope = self.base_url
          local eraseToken = scopeReplacementToken[scope]
          writeEraseTombstone(scope)
          enqueueSecretOp("erase", scope, nil, function(eraseResult, accepted, skipped)
            if skipped then return end
            if accepted == false then eraseResult = { ok = false } end
            if scopeReplacementToken[scope] ~= eraseToken then return end
            if type(eraseResult) == "table" and eraseResult.ok == true then
              self:clearFailedErase(scope, nil, true)
            else
              self:markFailedErase(scope)
            end
          end)
        end
      else
        self.sessionCookie = nil
        local reason = result and result.reason or "Unable to reach 9Router"
        self:setState("connection_error", reason)
        self:scheduleRetry(retryAfter)
        if rateLimited and self.retry_at ~= nil and self.retry_at > self:now() then
          recordRateLimit(loginScope, self.retry_at, reason)
          local longest = rateLimitedUntil[loginScope]
          if loginScope == self.base_url and longest ~= nil and longest > self.retry_at then
            self.retry_at = longest
          end
        end
      end
    end
    op.inFlight = true
    local function isCurrentLogin()
      return generation == self.generation and not op.finished
    end
    local function loginRateDeadline()
      return self:rateLimitDeadline(loginScope)
    end
    local ok, accepted = pcall(login, self.base_url, password, onLoginResult, isCurrentLogin,
      loginRateDeadline)
    if (not ok or accepted == false) and not delivered then
      self:finishAuthOp(op)
      self:settleAuthOpPhysical(op)
      if generation == self.generation then
        self.loginInFlight = false
        self.pendingAuthAt = nil
        self.sessionCookie = nil
        self:setState("connection_error", "Could not start login request")
        self:scheduleRetry()
      end
      self:maybeRunPendingAuthOp()
    end
  end

  function self:probeCliToken(generation)
    if self.cliToken == nil then
      self:setUnconfigured("CLI token files not found")
      return
    end
    local request = {
      url = self.base_url .. "/api/usage/stats?period=24h",
      method = "GET",
      headers = {
        "Accept: application/json",
        "x-9r-cli-token: " .. self.cliToken,
      },
    }
    if type(http) ~= "function" then
      self:setState("connection_error", "Unable to start request to 9Router")
      return
    end
    local op = self:reserveAuthOp("probe")
    if op == nil then
      self.pendingAuthAt = nil
      self.pendingAuthRestart = true
      self:setState("connecting", "Waiting to retry CLI token check")
      return
    end
    self.pendingAuthOp = op
    self:setState("connecting", "Checking CLI token")
    self.pendingAuthAt = self:now()
    local called = false
    local function completed(response)
      called = true
      self:finishAuthOp(op)
      self:settleAuthOpPhysical(op)
      if generation ~= self.generation then
        self:maybeRunPendingAuthOp()
        return
      end
      self.pendingAuthAt = nil
      local status = type(response) == "table" and tonumber(response.status) or nil
      if type(response) ~= "table" or response.ok == false then
        self:setState("connection_error", "Unable to reach 9Router")
        self:scheduleRetry()
      elseif status == 401 or status == 403 then
        self:clearRetry()
        self:setState("authentication_required", "CLI token rejected")
      elseif status ~= nil and status >= 200 and status < 300 then
        self:setConnected(nil)
        self:startData()
      elseif status == 429 then
        self:setState("connection_error", "9Router is rate limiting requests")
        self:scheduleRetry()
      elseif status == 404 or status == 405 or status == 501 then
        self:setState("connection_error", "9Router usage API is unavailable")
        self:scheduleRetry()
      elseif status ~= nil and status >= 500 and status < 600 then
        self:setState("connection_error", "9Router server error (HTTP " .. tostring(status) .. ")")
        self:scheduleRetry()
      else
        self:setState("connection_error", "Unexpected response from 9Router")
        self:scheduleRetry()
      end
    end
    op.inFlight = true
    local ok, accepted = pcall(http, request, completed)
    if not ok then accepted = false end
    if not called and accepted == false then
      self:finishAuthOp(op)
      self:settleAuthOpPhysical(op)
      if generation == self.generation then
        self.pendingAuthAt = nil
        self:setState("connection_error", "Unable to start request to 9Router")
        self:scheduleRetry()
      end
      self:maybeRunPendingAuthOp()
    end
  end

  function self:initialize(options)
    local preserveRetryDelay = type(options) == "table" and options.preserveRetryDelay == true
    local previousBaseUrl = self.base_url
    local previousMode = self.auth_mode
    local previousPassword = self.currentPassword
    local previousManual = self.currentPasswordManual
    local previousRemember = self.remember_password
    local previousCredentialStored = self.credentialStored
    local previousSaveCleanupPending = self.saveCleanupPending == true
    local previousStorageStatus = self.storage_status
    local previousStorageWarning = self.storage_warning
    local previousEraseOnReject = self.eraseOnReject
    local previousPreLoginCredential = self.preLoginCredential
    local previousForwardTrial = self.forwardTrial
    local previousLoginInFlightManual = self.loginInFlightManual == true
    local previousPendingAuthRestartExplicit = self.pendingAuthRestartExplicit == true
    local previousReplacementGuardPending = self.replacementGuardPending == true
    local previousPendingReplacement = nil
    if previousBaseUrl ~= "" then
      previousPendingReplacement = pendingReplacementLogins[previousBaseUrl]
    end
    local previousEpoch = self.credential_epoch

    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    local generation = self.generation
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.pendingAuthAt = nil
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self.pendingAuthRestart = false
    self.pendingAuthRestartExplicit = false
    self.sessionCookie = nil
    self.currentPassword = nil
    self.currentPasswordManual = false
    self.credentialStored = false
    self.saveCleanupPending = false
    self.preLoginCredential = nil
    self.forwardTrial = nil
    self.guardBlockedLookupScope = nil
    self.eraseOnReject = false
    self.credential_epoch = self.credential_epoch + 1
    if preserveRetryDelay then
      self.retry_at = nil
      self.lookupRetry = false
    else
      self:clearRetry()
    end
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    self.status = "unconfigured"
    self.reason = nil
    self.replacementGuardPending = false
    self:stopDataSession(true)

    local mode = trim(self:getConfig("auth_mode"))
    if mode ~= "password" and mode ~= "cli_token" then mode = "password" end
    self.auth_mode = mode
    self.remember_password = self:getConfig("remember_password") ~= false
    self.remember_requested = self.remember_password
    if not self.remember_password or self.auth_mode ~= "password" then
      invalidateQueuedStores()
    end

    local base, baseErr = normalizeBaseUrl(self:getConfig("base_url") or DEFAULT_BASE_URL)
    if base == nil then
      self.base_url = ""
      if previousBaseUrl ~= "" or previousMode ~= self.auth_mode then self:resetData() end
      self:clearRetry()
      self:setUnconfigured(baseErr or "Server URL is invalid")
      return
    end
    self.base_url = base
    if previousBaseUrl ~= "" and (previousBaseUrl ~= self.base_url or previousMode ~= self.auth_mode) then
      self:resetData()
    end

    if mode == "cli_token" then
      self:clearRetry()
      local cliPathSetting = trim(self:getConfig("cli_token_path"))
      if cliPathSetting == "" then cliPathSetting = DEFAULT_CLI_TOKEN_PATH end
      local token = computeCliToken(host, cliPathSetting)
      if token == nil then
        self:setUnconfigured("CLI token files not found")
        return
      end
      self.cliToken = token
      self:probeCliToken(generation)
      return
    end

    if rejectedTrialReasons[self.base_url] ~= nil then
      self:clearRetry()
      if tombstoneState(self.base_url) ~= "absent" then
        failedEraseScopes[self.base_url] = true
      end
      if supersededState(self.base_url) ~= "absent" then
        supersededScopes[self.base_url] = true
      end
      local eraseGuard = failedEraseScopes[self.base_url] == true
      local saveGuard = failedSaveScopes[self.base_url] == true
        or guardWriteFailedScopes[self.base_url] == true
        or supersededScopes[self.base_url] == true
      local storedToken = scopeStoredTokens[self.base_url]
      local committedToken = scopeReplacementToken[self.base_url]
      if not eraseGuard and not saveGuard and self.remember_password
        and storedToken ~= nil and committedToken ~= nil
        and storedToken == committedToken then
        self.credentialStored = true
        self.remembered = true
        self.storage_status = "saved"
        self.storage_warning = nil
      end
      if eraseGuard or saveGuard then
        self.storage_status = "failed"
        self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
      end
      self:setState("authentication_required", rejectedTrialReasons[self.base_url])
      return
    end

    local erasePending = (pendingEraseCounts[self.base_url] or 0) > 0
    if tombstoneState(self.base_url) ~= "absent" then
      failedEraseScopes[self.base_url] = true
    end
    local supersededMarker = supersededState(self.base_url)
    local markerGuard = supersededMarker ~= "absent"
    if markerGuard then
      supersededScopes[self.base_url] = true
    elseif supersededScopes[self.base_url] == true then
      -- Retry persisting an in-memory guard if the filesystem recovers.
      markerGuard = writeSupersededMarker(self.base_url)
    end
    local eraseGuard = failedEraseScopes[self.base_url] == true
    local supersededGuard = supersededScopes[self.base_url] == true
    local hadFailedSave = failedSaveScopes[self.base_url] == true
    local guardWriteFailed = guardWriteFailedScopes[self.base_url] == true
    local displaySaveGuard = hadFailedSave or markerGuard or supersededGuard or guardWriteFailed
    local scopeGuard = eraseGuard or supersededGuard
    local rateDeadline = self:rateLimitDeadline(self.base_url)
    if scopeGuard then
      self.storage_status = "failed"
      self.storage_warning = guardedStorageWarning(eraseGuard, displaySaveGuard, nil)
    end

    -- An explicit server-address change authorizes trying the current
    -- remembered password against the new address first (issue #21). That
    -- authorized trial is retained in memory across transient retries scoped
    -- to the same address, and discarded on switch, manual login or logout.
    -- Stored entries remain scoped to their own server and a successful login
    -- saves separately; a failed trial never erases or overwrites the new
    -- server's own saved keyring entry.
    local serverChanged = previousBaseUrl ~= "" and base ~= previousBaseUrl
    if serverChanged or mode ~= "password" then
      self.replacementAttemptToken = nil
    end
    local previousConfirmedRemembered = previousRemember and previousCredentialStored == true
      and previousStorageStatus == "saved" and not previousSaveCleanupPending
    local retainedForwardTrial = nil
    if not serverChanged and type(previousForwardTrial) == "table"
      and previousForwardTrial.scope == self.base_url
      and self.auth_mode == "password" and self.remember_password
      and type(previousForwardTrial.password) == "string"
      and previousForwardTrial.password ~= "" then
      retainedForwardTrial = previousForwardTrial
    end
    local authorizedTrial = nil
    if serverChanged then
      if previousConfirmedRemembered and self.remember_password
        and self.auth_mode == "password"
        and type(previousPassword) == "string" and previousPassword ~= "" then
        authorizedTrial = {
          scope = self.base_url,
          password = previousPassword,
          manual = previousManual == true,
        }
      end
    elseif retainedForwardTrial ~= nil then
      authorizedTrial = retainedForwardTrial
    end
    self.forwardTrial = authorizedTrial
    if authorizedTrial ~= nil then
      local trial = authorizedTrial
      if scopeGuard and retainedForwardTrial == nil then
        self.forwardTrial = nil
        self.guardBlockedLookupScope = self.base_url
        self.storage_status = "failed"
        self.storage_warning = guardedStorageWarning(eraseGuard, displaySaveGuard, self.storage_warning)
        self:setUnconfigured("Enter a password to connect")
        return
      end
      if generation ~= self.generation then return end
      if not self.remember_password or self.auth_mode ~= "password" then return end
      if self.forwardTrial ~= trial or trial.scope ~= self.base_url then return end
      if type(trial.token) ~= "number" then
        -- Bind active trial UI identity from trial start without invalidating
        -- previously committed credential/write supersession before this trial
        -- actually authenticates.
        trial.token = bumpActiveToken(self.base_url)
      end
      self.currentPassword = trial.password
      self.currentPasswordManual = trial.manual == true
      self.credentialStored = false
      self.remembered = false
      self.eraseOnReject = false
      self.storage_status = "not_requested"
      self.storage_warning = nil
      -- No superseded marker/erase guard and no new-server keyring lookup are
      -- used for this trial: the remembered A credential is tried first, and
      -- failure leaves B's own stored credential safely untouched.
      self:startLogin(trial.password, generation, self.currentPasswordManual, false)
      return
    end

    -- An unrelated setting change on the same server reuses the active
    -- in-memory credential (including an explicit replacement) instead of
    -- re-reading a possibly superseded keyring entry.
    local safeStoredReload = self.remember_password and previousRemember
      and previousCredentialStored and previousStorageStatus == "saved"
      and not scopeGuard and rateDeadline == nil
    local previousWasForwardTrial = type(previousForwardTrial) == "table"
      and previousForwardTrial.scope == self.base_url
      and type(previousPassword) == "string"
      and previousForwardTrial.password == previousPassword
    local sameServerPassword = previousMode == "password" and mode == "password"
      and previousBaseUrl ~= "" and previousBaseUrl == self.base_url
      and type(previousPassword) == "string" and previousPassword ~= ""
      and not safeStoredReload
      and not (previousWasForwardTrial and not self.remember_password)
    local unfinishedReplacementGuard = previousReplacementGuardPending
      and not serverChanged
      and previousMode == "password" and mode == "password"
      and previousBaseUrl ~= "" and previousBaseUrl == self.base_url
      and type(previousPassword) == "string" and previousPassword ~= ""
    if sameServerPassword then
      self.currentPassword = previousPassword
      self.currentPasswordManual = previousManual == true
      self.eraseOnReject = previousEraseOnReject == true
      local sameAttemptToken = scopeReplacementToken[self.base_url]
      if self.remember_password and type(previousPreLoginCredential) == "table"
        and previousPreLoginCredential.token ~= nil
        and previousPreLoginCredential.token == sameAttemptToken then
        self.preLoginCredential = previousPreLoginCredential
      end
      local sameTokenSaveAttempt = hasSaveAttempt(self.base_url,
        scopeReplacementToken[self.base_url])
      self.saveCleanupPending = previousSaveCleanupPending and sameTokenSaveAttempt
      if self.remember_password and previousStorageStatus == "pending" then
        self.credential_epoch = previousEpoch
        self.saveCleanupPending = false
        self.storage_status = "pending"
        self.remembered = false
        self.credentialStored = false
        if eraseGuard then
          self.storage_warning = guardedStorageWarning(true, false, nil)
        else
          self.storage_warning = nil
        end
      elseif self.remember_password and hadFailedSave and sameTokenSaveAttempt then
        failedSaveScopes[self.base_url] = true
        self.storage_status = "failed"
        self.remembered = false
        self.credentialStored = false
        self.storage_warning = guardedStorageWarning(eraseGuard, true, previousStorageWarning)
      elseif self.remember_password and previousCredentialStored and previousStorageStatus == "saved"
        and not scopeGuard then
        self.credentialStored = true
        self.saveCleanupPending = false
        clearSaveAttempt(self.base_url)
        self.remembered = true
        self.storage_status = "saved"
        self.storage_warning = nil
      elseif scopeGuard then
        self.remembered = false
        self.credentialStored = false
        if eraseGuard or hadFailedSave then
          self.storage_status = "failed"
          self.storage_warning = guardedStorageWarning(eraseGuard, true, previousStorageWarning)
        else
          self.storage_status = "not_requested"
          if guardWriteFailedScopes[self.base_url] == true then
            self.storage_warning = guardedStorageWarning(false, true, previousStorageWarning)
          else
            self.storage_warning = nil
          end
        end
      else
        self.storage_status = "not_requested"
        self.remembered = false
        self.credentialStored = false
        self.saveCleanupPending = false
        self.storage_warning = nil
      end
      self:clearRetry()
      if unfinishedReplacementGuard then
        -- Repeat the original replacement attempt only after re-arming its
        -- unfinished guard; preserve the carried 403 fallback and attempt.
        self.replacementGuardPending = true
        return self:resumeReplacementAttempt()
      end
      local continuationExplicit = previousLoginInFlightManual
        or previousPendingAuthRestartExplicit
        or (type(previousPendingReplacement) == "table"
          and previousPendingReplacement.explicit == true
          and previousPendingReplacement.password == previousPassword)
      local attemptToken = self.replacementAttemptToken
      clearUnqueuedFallbackErase(self.base_url)
      local pendingEraseToken = guardFallbackEraseTokens[self.base_url]
      local continuationSeq = self.loginContinuationSeq
      if pendingEraseToken ~= nil and attemptToken ~= nil
        and pendingEraseToken == attemptToken then
        if hasQueuedFallbackErase(self.base_url, attemptToken) then
          pumpSecretQueue(self.base_url)
          pendingEraseToken = guardFallbackEraseTokens[self.base_url]
        end
      end
      if self.loginContinuationSeq ~= continuationSeq then
        return
      end
      if pendingEraseToken ~= nil and attemptToken ~= nil
        and pendingEraseToken == attemptToken then
        self.replacementGuardPending = false
        pendingReplacementLogins[self.base_url] = {
          password = self.currentPassword,
          manual = self.currentPasswordManual == true,
          explicit = continuationExplicit == true,
          token = pendingEraseToken,
        }
        self:waitForReplacementGuard()
        return
      end
      local guardToken = attemptToken or scopeReplacementToken[self.base_url]
      local needsGuardSettlement = supersededScopes[self.base_url] == true
        or markerGuard or guardWriteFailedScopes[self.base_url] == true
        or failedEraseScopes[self.base_url] == true
      local settled = true
      if needsGuardSettlement then
        if guardToken == nil then guardToken = bumpReplacementToken(self.base_url) end
        self.replacementAttemptToken = guardToken
        settled = self:ensureSupersededGuard(self.base_url, guardToken)
      end
      if settled then
        pendingReplacementLogins[self.base_url] = nil
        self:startLogin(self.currentPassword, generation, self.currentPasswordManual,
          continuationExplicit)
      else
        pendingReplacementLogins[self.base_url] = {
          password = self.currentPassword,
          manual = self.currentPasswordManual,
          explicit = continuationExplicit,
          token = guardToken,
        }
        self:armPendingMarkerRetry()
        self:waitForReplacementGuard()
      end
      return
    end

    if self.remember_password then
      if scopeGuard and not erasePending then
        self:clearRetry()
        self.storage_status = "failed"
        self.storage_warning = guardedStorageWarning(eraseGuard, displaySaveGuard, self.storage_warning)
        self.guardBlockedLookupScope = self.base_url
        self:setUnconfigured("Enter a password to connect")
        return
      end
      if rateDeadline ~= nil then
        self:clearRetry()
        self.retry_at = rateDeadline
        self:setState("connection_error", rateLimitReason[self.base_url] or "Too many login attempts; try again later")
        return
      end
      if type(secretStore.load) == "function" then
        self:setState("connecting", "Checking remembered password")
        local op = self:reserveAuthOp("secret", true)
        if op == nil then
          self.pendingAuthRestart = true
          self:setState("connecting", "Waiting to check remembered password")
          return
        end
        self.pendingSecretOp = op
        local loadGeneration = generation
        local loadEpoch = self.credential_epoch
        local loadScope = self.base_url
        local function lookupOwned()
          return loadGeneration == self.generation and loadEpoch == self.credential_epoch
        end
        local function failLookup()
          self.remembered = false
          self.storage_status = "failed"
          self.storage_warning = READ_FAILURE_WARNING
          self.lookupRetry = true
          self:scheduleRetry()
          self:setState("storage_error", "Waiting for the system secret store")
        end
        local function onLoaded(result)
          self:finishAuthOp(op)
          if not lookupOwned() then
            self:maybeRunPendingAuthOp()
            return
          end
          if type(result) == "table" and result.ok then
            self:clearRetry()
            if type(result.secret) == "string" and result.secret ~= "" then
              self.remembered = true
              self.credentialStored = true
              self.saveCleanupPending = false
              clearSaveAttempt(self.base_url)
              self.eraseOnReject = true
              self.storage_status = "saved"
              self.currentPassword = result.secret
              self.currentPasswordManual = false
              self:startLogin(result.secret, generation, false, false)
              return
            end
            self:setUnconfigured("Enter a password to connect")
            return
          end
          failLookup()
        end
        local function recheckDurableGuardsAtDispatch()
          if tombstoneState(loadScope) ~= "absent" then
            failedEraseScopes[loadScope] = true
          end
          if supersededState(loadScope) ~= "absent" then
            supersededScopes[loadScope] = true
          end
        end
        enqueueSecretOp("load", loadScope, nil, function(result, accepted, skipped)
          if skipped then
            self:finishAuthOp(op)
            if lookupOwned() and storageBlocked(loadScope) then
              self.storage_status = "failed"
              local eraseGuard = failedEraseScopes[loadScope] == true
              local saveGuard = failedSaveScopes[loadScope] == true
                or guardWriteFailedScopes[loadScope] == true
                or supersededScopes[loadScope] == true
              self.storage_warning = guardedStorageWarning(eraseGuard, saveGuard, self.storage_warning)
              self:setUnconfigured("Enter a password to connect")
            else
              self:maybeRunPendingAuthOp()
            end
            return
          end
          if op.finished or not lookupOwned() then
            self:finishAuthOp(op)
            self:maybeRunPendingAuthOp()
            return
          end
          if accepted == false then
            self:finishAuthOp(op)
            if lookupOwned() then
              failLookup()
            end
            self:maybeRunPendingAuthOp()
            return
          end
          onLoaded(result)
        end, {
          op = op,
          shouldSkip = function()
            if op.finished or not lookupOwned() then return true end
            recheckDurableGuardsAtDispatch()
            return storageBlocked(loadScope)
          end,
          onStart = function()
            op.startedAt = self:now()
          end,
          onSettle = function()
            self:settleAuthOpPhysical(op)
          end,
        })
      else
        self:clearRetry()
        self:setUnconfigured("Enter a password to connect")
      end
    else
      self:clearRetry()
      self:setUnconfigured("Enter a password to connect")
    end
  end

  function self:start()
    self.last_update_at = self:now()
    return self:initialize()
  end

  function self:login(password)
    if self.auth_mode ~= "password" then return false end
    if type(password) ~= "string" or password == "" then
      if self.status == "unconfigured" or self.status == "authentication_required" then
        self:setState(self.status, "Password required")
      end
      return false
    end
    if self.loginInFlight and self.loginInFlightManual == true then return false end
    if self.pendingAuthRestart == true and self.pendingAuthRestartExplicit == true then
      return false
    end
    if self.base_url == "" then
      self:setUnconfigured("Server URL is not configured")
      return false
    end
    local attemptNow = self:now()
    local scope = self.base_url
    local previousCredential = nil
    if self.credentialStored == true and self.remembered == true
      and self.storage_status == "saved" and not self.saveCleanupPending then
      previousCredential = {
        scope = scope,
        currentPassword = self.currentPassword,
        currentPasswordManual = self.currentPasswordManual,
        credentialStored = self.credentialStored,
        remembered = self.remembered,
        storage_status = self.storage_status,
        storage_warning = self.storage_warning,
        eraseOnReject = self.eraseOnReject,
        oldEntryState = "present",
      }
    end
    local storageWarning = nil
    if storageBlocked(scope) or guardWriteFailedScopes[scope] == true then
      local eraseGuard = failedEraseScopes[scope] == true
      local saveGuard = failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true
      storageWarning = guardedStorageWarning(eraseGuard, saveGuard, nil)
    end
    -- Disarm stale attempt timers and install the new password, ownership,
    -- and recovery watchdog in a pure commit with no function calls before
    -- any interruptible teardown or guard work. Generation increments last.
    self.retry_at = nil
    self.retry_delay = 0
    self.lookupRetry = false
    self.forwardTrial = nil
    self.guardBlockedLookupScope = nil
    rejectedTrialReasons[scope] = nil
    self.loginInFlightManual = false
    self.currentPassword = password
    self.currentPasswordManual = true
    self.credentialStored = false
    self.saveCleanupPending = false
    self.eraseOnReject = true
    self.credential_epoch = self.credential_epoch + 1
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = storageWarning
    self.loginInFlight = true
    self.pendingAuthRestart = false
    self.pendingAuthRestartExplicit = false
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self.replacementGuardPending = true
    self.pendingAuthAt = attemptNow
    replacementTokenSeq = replacementTokenSeq + 1
    local attemptToken = replacementTokenSeq
    scopeReplacementToken[scope] = attemptToken
    scopeActiveToken[scope] = attemptToken
    self.replacementAttemptToken = attemptToken
    pendingReplacementLogins[scope] = nil
    pendingReplacementHandoffs[scope] = nil
    if previousCredential ~= nil then
      previousCredential.token = attemptToken
    end
    self.preLoginCredential = previousCredential
    self.generation = self.generation + 1
    local generation = self.generation

    -- Interruptible work happens only after the ownership/watchdog commit.
    clearSaveAttempt(scope)
    self.sessionCookie = nil
    self:dropQueuedSecretLoads()
    self:stopDataSession(true)
    -- Persist the replacement guard before publishing the accepted transition.
    local settled, guardToken = self:acceptReplacementGuard(self.base_url, { token = attemptToken })
    self.replacementGuardPending = false
    if self.preLoginCredential ~= nil then
      self.preLoginCredential.token = guardToken
    end
    if settled then
      pendingReplacementLogins[self.base_url] = nil
      self:setState("connecting", "Signing in")
      self:startLogin(password, generation, true, true, { connectingPublished = true })
    else
      pendingReplacementLogins[self.base_url] = {
        password = password,
        manual = true,
        explicit = true,
        token = guardToken,
      }
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self:armPendingMarkerRetry()
      self:waitForReplacementGuard()
    end
    return true
  end

  function self:resumeReplacementAttempt()
    if self.auth_mode ~= "password" then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then return false end
    if self.base_url == "" or self.loginInFlight then return false end
    local scope = self.base_url
    local attemptToken = self.replacementAttemptToken
    clearUnqueuedFallbackErase(scope)
    local pendingEraseToken = guardFallbackEraseTokens[scope]
    local continuationSeq = self.loginContinuationSeq
    if hasQueuedFallbackErase(scope, attemptToken) then
      pumpSecretQueue(scope)
      pendingEraseToken = guardFallbackEraseTokens[scope]
    end
    if self.loginContinuationSeq ~= continuationSeq then
      return true
    end
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    local generation = self.generation
    self.sessionCookie = nil
    self:stopDataSession(true)
    if pendingEraseToken ~= nil and attemptToken ~= nil and pendingEraseToken == attemptToken then
      -- Keep the original attempt identity and wait for the outstanding
      -- fallback erase; its callback records erase outcome before any 403
      -- fallback restoration can happen.
      if type(self.preLoginCredential) == "table" and self.preLoginCredential.scope == scope then
        self.preLoginCredential.token = attemptToken
      end
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthRestart = false
      self.pendingAuthRestartExplicit = false
      self.pendingAuthOp = nil
      self.pendingSecretOp = nil
      self:clearRetry()
      self.replacementGuardPending = false
      pendingReplacementLogins[scope] = {
        password = self.currentPassword,
        manual = self.currentPasswordManual == true,
        explicit = true,
        token = attemptToken,
      }
      self:waitForReplacementGuard()
      return true
    end
    self.loginInFlight = true
    self.loginInFlightManual = false
    self.pendingAuthRestart = false
    self.pendingAuthRestartExplicit = false
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self:clearRetry()
    self.replacementGuardPending = true
    self.pendingAuthAt = self:now()
    local settled, guardToken = self:acceptReplacementGuard(scope, { reuseAttemptToken = true })
    self.replacementGuardPending = false
    if self.preLoginCredential ~= nil then
      self.preLoginCredential.token = guardToken
    end
    if settled then
      pendingReplacementLogins[scope] = nil
      self:setState("connecting", "Signing in")
      self:startLogin(self.currentPassword, generation, self.currentPasswordManual == true, true,
        { connectingPublished = true })
    else
      pendingReplacementLogins[scope] = {
        password = self.currentPassword,
        manual = self.currentPasswordManual == true,
        explicit = true,
        token = guardToken,
      }
      self.loginInFlight = false
      self.loginInFlightManual = false
      self.pendingAuthAt = nil
      self:armPendingMarkerRetry()
      self:waitForReplacementGuard()
    end
    return true
  end

  function self:maybeRunPendingAuthOp()
    if not self.pendingAuthRestart then return false end
    if self.replacementGuardPending then
      if self.loginInFlight or self.pendingAuthAt ~= nil then return false end
      self.pendingAuthRestart = false
      self.pendingAuthRestartExplicit = false
      self:resumeReplacementAttempt()
      return true
    end
    if self.status == "connected" or self.status == "authentication_required"
      or self.status == "unconfigured" then
      self.pendingAuthRestart = false
      return false
    end
    if self.loginInFlight or self.pendingAuthAt ~= nil then return false end
    if self.auth_mode == "cli_token" then
      if self.cliToken == nil then
        self.pendingAuthRestart = false
        return false
      end
      if not self:canReserveAuthOp("probe", false) then return false end
      self.pendingAuthRestart = false
      self:probeCliToken(self.generation)
      return true
    end
    if type(self.currentPassword) == "string" and self.currentPassword ~= "" then
      local manual = self.currentPasswordManual == true
      local explicit = self.pendingAuthRestartExplicit == true
      if self:pendingMarkerRetryEligible() then
        self.pendingAuthRestart = false
        self.pendingAuthRestartExplicit = false
        self:clearRetry()
        self.retry_at = self:now()
        self:retryPendingMarkerGuard()
        return true
      end
      if not self:canReserveAuthOp("login", manual) then return false end
      self.pendingAuthRestart = false
      self.pendingAuthRestartExplicit = false
      if self.replacementGuardPending then
        self:resumeReplacementAttempt()
      else
        self:startLogin(self.currentPassword, self.generation, manual, explicit)
      end
      return true
    end
    if self.remember_password and not self:canReserveAuthOp("secret", false) then return false end
    self.pendingAuthRestart = false
    self:initialize()
    return true
  end

  function self:restartAuthWork()
    local pending = pendingReplacementLogins[self.base_url]
    local explicit = self.loginInFlightManual == true
      or self.pendingAuthRestartExplicit == true
      or (type(pending) == "table" and pending.explicit == true)
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.pendingAuthAt = nil
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self.sessionCookie = nil
    self:clearRetry()
    self.pendingAuthRestart = true
    self.pendingAuthRestartExplicit = explicit
    self:maybeRunPendingAuthOp()
    return true
  end

  function self:expireStalledAuth()
    if self.pendingAuthAt == nil then return false end
    if self:now() - self.pendingAuthAt <= AUTH_REQUEST_TIMEOUT_SECONDS then return false end
    local op = self.pendingAuthOp
    self.pendingAuthOp = nil
    if op ~= nil then
      if op.inFlight then self:holdUnconfirmedAuthOp(op) end
      self:finishAuthOp(op)
    end
    self.pendingAuthAt = nil
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.sessionCookie = nil
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    -- Schedule retry before publishing so a publication abort cannot disable
    -- the timed-out attempt's automatic recovery.
    self:scheduleRetry()
    if self.auth_mode == "cli_token" then
      self:setState("connection_error", "CLI token check timed out")
    else
      self:setState("connection_error", "Login request timed out")
    end
    return true
  end

  function self:tick()
    self:expireStaleAuthOps()
    pumpSecretQueue(self.base_url)
    self:processPendingReplacementHandoffs()
    if self:maybeRunPendingAuthOp() then return true end
    if self:expireStalledAuth() then return false end
    if self.loginInFlight then return false end
    if self:retryPendingMarkerGuard() then return true end
    if self.retry_at == nil or self:now() < self.retry_at then return false end
    self.retry_at = nil
    if self.auth_mode == "cli_token" then
      if self.cliToken == nil then return false end
      self.generation = self.generation + 1
      self:dropQueuedSecretLoads()
      local generation = self.generation
      self:probeCliToken(generation)
      return true
    end
    if self.auth_mode ~= "password" then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then
      if self.remember_password then
        local preserveRetryDelay = self.lookupRetry == true
        self.lookupRetry = false
        self:initialize({ preserveRetryDelay = preserveRetryDelay })
        return true
      end
      return false
    end
    if self.replacementGuardPending then
      self:resumeReplacementAttempt()
      return true
    end
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    local generation = self.generation
    self.sessionCookie = nil
    self:startLogin(self.currentPassword, generation, self.currentPasswordManual == true, false)
    return true
  end

  function self:handleSessionRejected(reason)
    if self.auth_mode ~= "password" or self.loginInFlight then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then
      local willPublish = self.status ~= "authentication_required"
      self:stopDataSession(willPublish)
      self.sessionCookie = nil
      if willPublish then
        self:setState("authentication_required", reason or "Session expired")
      end
      return false
    end
    self:stopDataSession(true)
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    local generation = self.generation
    self.sessionCookie = nil
    self:startLogin(self.currentPassword, generation, self.currentPasswordManual == true, false)
    return true
  end

  function self:handleUnauthorized(reason)
    if self.auth_mode ~= "password" then
      self:stopDataSession(true)
      self.sessionCookie = nil
      self.cliToken = nil
      self:clearRetry()
      self:setState("authentication_required", reason or "Session expired")
      return false
    end
    if self.loginInFlight then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then
      local willPublish = self.status ~= "authentication_required"
      self:stopDataSession(willPublish)
      self.sessionCookie = nil
      if willPublish then
        self:setState("authentication_required", reason or "Session expired")
      end
      return false
    end
    return self:handleSessionRejected(reason)
  end

  function self:onConfigChanged()
    self.last_update_at = self:now()
    return self:initialize()
  end

  function self:retry()
    if self.loginInFlight or self.status == "connecting" then return false end
    self:clearRetry()
    if self.auth_mode == "cli_token" and self.cliToken ~= nil and self.status ~= "unconfigured" then
      self.generation = self.generation + 1
      self:dropQueuedSecretLoads()
      self:probeCliToken(self.generation)
      return true
    end
    if self.auth_mode == "password" and self.status == "connection_error"
      and type(self.currentPassword) == "string" and self.currentPassword ~= "" then
      if self.replacementGuardPending then
        self:resumeReplacementAttempt()
        return true
      end
      self.generation = self.generation + 1
      self:dropQueuedSecretLoads()
      local generation = self.generation
      self.sessionCookie = nil
      self:startLogin(self.currentPassword, generation, self.currentPasswordManual == true, false)
      return true
    end
    return self:initialize()
  end

  function self:refresh()
    if self.status == "connected" and data ~= nil and type(data.refresh) == "function" then
      return data:refresh()
    end
    if self.loginInFlight or self.pendingAuthAt ~= nil or self.pendingSecretOp ~= nil
      or self.status == "connecting" then
      return self:restartAuthWork()
    end
    self:retry()
    return true
  end

  function self:refreshQuotas()
    if data ~= nil and type(data.refreshQuotas) == "function" then
      return data:refreshQuotas()
    end
    return false
  end

  function self:logout()
    self.generation = self.generation + 1
    self:dropQueuedSecretLoads()
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.pendingAuthAt = nil
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self.pendingAuthRestart = false
    self.sessionCookie = nil
    self.currentPassword = nil
    rejectedTrialReasons[self.base_url] = nil
    self.currentPasswordManual = false
    self.credentialStored = false
    self.saveCleanupPending = false
    self.preLoginCredential = nil
    self.forwardTrial = nil
    self.guardBlockedLookupScope = nil
    clearSaveAttempt(self.base_url)
    self.eraseOnReject = false
    self.replacementGuardPending = false
    self.replacementAttemptToken = nil
    self.credential_epoch = self.credential_epoch + 1
    bumpReplacementToken(self.base_url)
    pendingReplacementLogins[self.base_url] = nil
    pendingReplacementHandoffs[self.base_url] = nil
    self:clearRetry()
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    invalidateQueuedStores(self.base_url)
    if supersededScopes[self.base_url] ~= true then
      failedSaveScopes[self.base_url] = nil
    end
    local scope = self.base_url
    local guardedScope = failedEraseScopes[scope] == true
    local wantsErase = self.auth_mode == "password" and self.remember_password and scope ~= ""
    local shouldErase = wantsErase and type(secretStore.erase) == "function"
    if guardedScope then
      self.storage_status = "failed"
      self.storage_warning = guardedStorageWarning(true,
        failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true, nil)
    end
    self:setState("authentication_required", "Signed out")
    self:resetData()
    if wantsErase and not shouldErase then
      self:markFailedErase(scope)
    elseif not wantsErase and self.auth_mode == "password" and failedEraseScopes[scope] == true then
      self.storage_status = "failed"
      self.storage_warning = withEraseWarning(nil, true,
        failedSaveScopes[scope] == true or guardWriteFailedScopes[scope] == true)
      self:emit()
    end
    if shouldErase then
      local eraseToken = scopeReplacementToken[scope]
      writeEraseTombstone(scope)
      enqueueSecretOp("erase", scope, nil, function(result, accepted, skipped)
        if skipped then return end
        if accepted == false then result = { ok = false } end
        if scopeReplacementToken[scope] ~= eraseToken then return end
        if type(result) == "table" and result.ok == true then
          self:clearFailedErase(scope, nil, true)
        else
          self:markFailedErase(scope)
        end
      end)
    end
    return true
  end

  function self:onResume()
    local current = self:now()
    self.last_update_at = current
    if self.status == "connected" then
      if data ~= nil and type(data.refresh) == "function" then
        return data:refresh() ~= false
      end
      return false
    elseif self.status == "connecting" or self.loginInFlight
      or self.pendingAuthAt ~= nil or self.pendingSecretOp ~= nil then
      return self:restartAuthWork()
    elseif self.status == "connection_error" or self.status == "storage_error" then
      self:clearRetry()
      return self:retry()
    end
    return false
  end

  function self:onSuspend()
    self.last_update_at = self:now()
    return true
  end

  function self:onWallClockGap()
    local current = self:now()
    self.last_update_at = current
    if self.status == "connected" then
      if data ~= nil and type(data.onWake) == "function" then
        return data:onWake()
      end
      return false
    elseif self.status == "connection_error" or self.status == "storage_error" then
      self:clearRetry()
      return self:retry()
    elseif self.status == "connecting" or self.loginInFlight
      or self.pendingAuthAt ~= nil or self.pendingSecretOp ~= nil then
      return self:restartAuthWork()
    end
    return false
  end

  function self:update()
    local current = self:now()
    if self.last_update_at ~= nil and current - self.last_update_at > WAKE_GAP_SECONDS then
      self:onWallClockGap()
    end
    self:tick()
    if data ~= nil and type(data.update) == "function" then data:update() end
    self.last_update_at = current
  end

  function self:stop()
    self.generation = self.generation + 1
    pendingReplacementLogins[self.base_url] = nil
    pendingReplacementHandoffs[self.base_url] = nil
    self:dropQueuedSecretLoads()
    self.credential_epoch = self.credential_epoch + 1
    self.loginInFlight = false
    self.loginInFlightManual = false
    self.pendingAuthAt = nil
    self.pendingAuthOp = nil
    self.pendingSecretOp = nil
    self.pendingAuthRestart = false
    self:clearRetry()
    self.sessionCookie = nil
    self.currentPassword = nil
    self.currentPasswordManual = false
    self.credentialStored = false
    self.saveCleanupPending = false
    self.preLoginCredential = nil
    self.forwardTrial = nil
    self.guardBlockedLookupScope = nil
    clearSaveAttempt(self.base_url)
    self.eraseOnReject = false
    self.replacementGuardPending = false
    self.replacementAttemptToken = nil
    self:stopDataSession()
  end

  function self:getBaseUrl()
    return self.base_url
  end

  function self:getState()
    return self:snapshot()
  end

  if data ~= nil then
    if type(data.setOnChange) == "function" then
      data:setOnChange(function() self:emit() end)
    end
    if type(data.setOnUnauthorized) == "function" then
      data:setOnUnauthorized(function(reason) self:handleUnauthorized(reason) end)
    end
  end

  return self
end

M.normalizeBaseUrl = normalizeBaseUrl
M.DEFAULT_BASE_URL = DEFAULT_BASE_URL
M.DEFAULT_CLI_TOKEN_PATH = DEFAULT_CLI_TOKEN_PATH
M.WAKE_GAP_SECONDS = WAKE_GAP_SECONDS
M.MAX_CONCURRENT_AUTH_OPERATIONS = MAX_CONCURRENT_AUTH_OPERATIONS
M.MAX_CONCURRENT_MANUAL_LOGIN_OPERATIONS = MAX_CONCURRENT_MANUAL_LOGIN_OPERATIONS
M.AUTH_REQUEST_TIMEOUT_SECONDS = AUTH_REQUEST_TIMEOUT_SECONDS
return M
