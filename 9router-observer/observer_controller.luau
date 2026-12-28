local sha256 = require("./sha256.luau")

local M = {}

local DEFAULT_BASE_URL = "http://localhost:20128"
local DEFAULT_CLI_TOKEN_PATH = "~/.9router"
local CLI_TOKEN_SALT = "9r-cli-auth"
local INITIAL_RETRY_SECONDS = 2
local MAX_RETRY_SECONDS = 30
local AUTH_REQUEST_TIMEOUT_SECONDS = 35

local function trim(value)
  return tostring(value or ""):match("^%s*(.-)%s*$")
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
  if authority:find("\\", 1, true) then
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

  local self = {
    generation = 0,
    loginInFlight = false,
    sessionCookie = nil,
    currentPassword = nil,
    credentialStored = false,
    eraseOnReject = false,
    credential_epoch = 0,
    pendingAuthAt = nil,
    retry_at = nil,
    retry_delay = 0,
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
        for key, value in pairs(dataState) do snapshot[key] = value end
      end
    end
    return snapshot
  end

  function self:emit()
    self.updated_at = self:now()
    self.state = self:snapshot()
    if type(publish) == "function" then
      publish(self:snapshot())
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

  function self:stopDataSession()
    if data ~= nil and type(data.stop) == "function" then data:stop() end
  end

  function self:resetData()
    if data ~= nil and type(data.reset) == "function" then data:reset() end
  end

  function self:clearRetry()
    self.retry_at = nil
    self.retry_delay = 0
  end

  function self:scheduleRetry()
    if self.retry_delay == 0 then
      self.retry_delay = INITIAL_RETRY_SECONDS
    else
      self.retry_delay = math.min(self.retry_delay * 2, MAX_RETRY_SECONDS)
    end
    self.retry_at = self:now() + self.retry_delay
  end

  function self:startLogin(password, generation)
    self.loginInFlight = true
    self.pendingAuthAt = nil
    self:setState("connecting", "Signing in")
    if type(login) ~= "function" then
      self.loginInFlight = false
      self:setState("connection_error", "Login is unavailable")
      return
    end
    self.pendingAuthAt = self:now()
    local delivered = false
    local function onLoginResult(result)
      delivered = true
      if generation ~= self.generation then return end
      self.loginInFlight = false
      self.pendingAuthAt = nil
      local outcome = type(result) == "table" and result.outcome or "connection_error"
      if outcome == "success" and type(result.cookie) == "string" and result.cookie ~= "" then
        self.sessionCookie = result.cookie
        self.eraseOnReject = true
        local remember = self.remember_password
        if not remember then
          self.credentialStored = false
          self.remembered = false
          self.storage_status = "not_requested"
          self.storage_warning = nil
        elseif self.credentialStored then
          self.remembered = true
          self.storage_status = "saved"
          self.storage_warning = nil
        elseif self.storage_status == "pending" or self.storage_status == "failed" then
          -- Preserve an outstanding or previously reported save outcome.
          self.remembered = self.storage_status == "saved"
        else
          self.storage_status = "pending"
          self.remembered = false
          self.storage_warning = nil
          self:setState("connected", nil)
          self:startData()
          if type(secretStore.store) == "function" then
            local scope = self.base_url
            local epoch = self.credential_epoch
            local delivered = false
            local function onStored(storeResult)
              delivered = true
              if epoch ~= self.credential_epoch or scope ~= self.base_url then return end
              if type(storeResult) == "table" and storeResult.ok == true then
                self.credentialStored = true
                self.remembered = true
                self.storage_status = "saved"
                self.storage_warning = nil
              else
                self.credentialStored = false
                self.remembered = false
                self.storage_status = "failed"
                self.storage_warning = "Could not save password in the system secret store"
              end
              self:emit()
            end
            local accepted = callSecret("store", scope, password, onStored)
            if accepted == false and not delivered and epoch == self.credential_epoch
              and scope == self.base_url then
              self.credentialStored = false
              self.remembered = false
              self.storage_status = "failed"
              self.storage_warning = "Could not save password in the system secret store"
              self:emit()
            end
          else
            self.remembered = false
            self.storage_status = "failed"
            self.storage_warning = "Could not save password in the system secret store"
            self:setState("connected", nil)
          end
          return
        end
        self:setConnected(nil)
        self:startData()
      elseif outcome == "rejected" then
        self.sessionCookie = nil
        self.currentPassword = nil
        self.credentialStored = false
        self.credential_epoch = self.credential_epoch + 1
        self.remembered = false
        self.storage_status = "not_requested"
        self.storage_warning = nil
        self:clearRetry()
        if self.remember_password and self.eraseOnReject and type(secretStore.erase) == "function" then
          callSecret("erase", self.base_url, function() end)
        end
        self.eraseOnReject = false
        self:setState("authentication_required", result.reason or "Authentication required")
      else
        self.sessionCookie = nil
        self:setState("connection_error", result and result.reason or "Unable to reach 9Router")
        self:scheduleRetry()
      end
    end
    local ok, accepted = pcall(login, self.base_url, password, onLoginResult)
    if (not ok or accepted == false) and not delivered and generation == self.generation then
      self.loginInFlight = false
      self.pendingAuthAt = nil
      self.sessionCookie = nil
      self:setState("connection_error", "Could not start login request")
      self:scheduleRetry()
    end
  end

  function self:probeCliToken(generation)
    self:setState("connecting", "Checking CLI token")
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
    self.pendingAuthAt = self:now()
    local called = false
    local function completed(response)
      called = true
      if generation ~= self.generation then return end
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
    local ok, accepted = pcall(http, request, completed)
    if not ok then accepted = false end
    if not called and accepted == false and generation == self.generation then
      self.pendingAuthAt = nil
      self:setState("connection_error", "Unable to start request to 9Router")
      self:scheduleRetry()
    end
  end

  function self:initialize()
    local previousBaseUrl = self.base_url
    local previousMode = self.auth_mode
    local previousPassword = self.currentPassword
    local previousRemember = self.remember_password

    self.generation = self.generation + 1
    local generation = self.generation
    self.loginInFlight = false
    self.pendingAuthAt = nil
    self.sessionCookie = nil
    self.currentPassword = nil
    self.credentialStored = false
    self.eraseOnReject = false
    self.credential_epoch = self.credential_epoch + 1
    self:clearRetry()
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    self.status = "unconfigured"
    self.reason = nil
    self:stopDataSession()

    local mode = trim(self:getConfig("auth_mode"))
    if mode ~= "password" and mode ~= "cli_token" then mode = "password" end
    self.auth_mode = mode
    self.remember_password = self:getConfig("remember_password") ~= false
    self.remember_requested = self.remember_password

    local base, baseErr = normalizeBaseUrl(self:getConfig("base_url") or DEFAULT_BASE_URL)
    if base == nil then
      self.base_url = ""
      if previousBaseUrl ~= "" or previousMode ~= self.auth_mode then self:resetData() end
      self:setUnconfigured(baseErr or "Server URL is invalid")
      return
    end
    self.base_url = base
    if previousBaseUrl ~= "" and (previousBaseUrl ~= self.base_url or previousMode ~= self.auth_mode) then
      self:resetData()
    end

    if mode == "cli_token" then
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

    -- An explicit server-address change authorizes trying the current
    -- remembered password against the new address only. Stored entries remain
    -- scoped to their own server and a successful login saves separately.
    local serverChanged = previousBaseUrl ~= "" and base ~= previousBaseUrl
    if serverChanged and previousRemember and self.remember_password
      and type(previousPassword) == "string" and previousPassword ~= "" then
      self.currentPassword = previousPassword
      self.storage_status = "not_requested"
      self:startLogin(previousPassword, generation)
      return
    end

    if self.remember_password then
      if type(secretStore.load) == "function" then
        self:setState("connecting", "Checking remembered password")
        local delivered = false
        local function onLoaded(result)
          delivered = true
          if generation ~= self.generation then return end
          if type(result) == "table" and result.ok then
            if type(result.secret) == "string" and result.secret ~= "" then
              self.remembered = true
              self.credentialStored = true
              self.eraseOnReject = true
              self.storage_status = "saved"
              self.currentPassword = result.secret
              self:startLogin(result.secret, generation)
              return
            end
            self:setUnconfigured("Enter a password to connect")
            return
          end
          self.remembered = false
          self.storage_status = "failed"
          self.storage_warning = "Could not read the remembered password from the system secret store"
          self:setUnconfigured("Enter a password to connect")
        end
        local accepted = callSecret("load", self.base_url, onLoaded)
        if accepted == false and not delivered and generation == self.generation then
          self.remembered = false
          self.storage_status = "failed"
          self.storage_warning = "Could not read the remembered password from the system secret store"
          self:setUnconfigured("Enter a password to connect")
        end
      else
        self:setUnconfigured("Enter a password to connect")
      end
    else
      self:setUnconfigured("Enter a password to connect")
    end
  end

  function self:start()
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
    if self.loginInFlight then return false end
    if self.base_url == "" then
      self:setUnconfigured("Server URL is not configured")
      return false
    end
    self.generation = self.generation + 1
    local generation = self.generation
    self.sessionCookie = nil
    self:stopDataSession()
    self.loginInFlight = true
    self.currentPassword = password
    self.credentialStored = false
    self.eraseOnReject = true
    self.credential_epoch = self.credential_epoch + 1
    self:clearRetry()
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    self:startLogin(password, generation)
    return true
  end

  function self:expireStalledAuth()
    if self.pendingAuthAt == nil then return false end
    if self:now() - self.pendingAuthAt <= AUTH_REQUEST_TIMEOUT_SECONDS then return false end
    self.pendingAuthAt = nil
    self.loginInFlight = false
    self.sessionCookie = nil
    self.generation = self.generation + 1
    if self.auth_mode == "cli_token" then
      self:setState("connection_error", "CLI token check timed out")
    else
      self:setState("connection_error", "Login request timed out")
    end
    self:scheduleRetry()
    return true
  end

  function self:tick()
    if self:expireStalledAuth() then return false end
    if self.loginInFlight then return false end
    if self.retry_at == nil or self:now() < self.retry_at then return false end
    self.retry_at = nil
    if self.auth_mode == "cli_token" then
      if self.cliToken == nil then return false end
      self.generation = self.generation + 1
      local generation = self.generation
      self:probeCliToken(generation)
      return true
    end
    if self.auth_mode ~= "password" then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then return false end
    self.generation = self.generation + 1
    local generation = self.generation
    self.sessionCookie = nil
    self:startLogin(self.currentPassword, generation)
    return true
  end

  function self:handleSessionRejected(reason)
    if self.auth_mode ~= "password" or self.loginInFlight then return false end
    self:stopDataSession()
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then
      self.sessionCookie = nil
      if self.status ~= "authentication_required" then
        self:setState("authentication_required", reason or "Session expired")
      end
      return false
    end
    self.generation = self.generation + 1
    local generation = self.generation
    self.sessionCookie = nil
    self:startLogin(self.currentPassword, generation)
    return true
  end

  function self:handleUnauthorized(reason)
    if self.auth_mode ~= "password" then
      self:stopDataSession()
      self.sessionCookie = nil
      self.cliToken = nil
      self:clearRetry()
      self:setState("authentication_required", reason or "Session expired")
      return false
    end
    if self.loginInFlight then return false end
    if type(self.currentPassword) ~= "string" or self.currentPassword == "" then
      self:stopDataSession()
      self.sessionCookie = nil
      if self.status ~= "authentication_required" then
        self:setState("authentication_required", reason or "Session expired")
      end
      return false
    end
    return self:handleSessionRejected(reason)
  end

  function self:onConfigChanged()
    return self:initialize()
  end

  function self:retry()
    if self.loginInFlight or self.status == "connecting" then return false end
    self:clearRetry()
    if self.auth_mode == "cli_token" and self.cliToken ~= nil and self.status ~= "unconfigured" then
      self.generation = self.generation + 1
      self:probeCliToken(self.generation)
      return true
    end
    if self.auth_mode == "password" and self.status == "connection_error"
      and type(self.currentPassword) == "string" and self.currentPassword ~= "" then
      self.generation = self.generation + 1
      local generation = self.generation
      self.sessionCookie = nil
      self:startLogin(self.currentPassword, generation)
      return true
    end
    return self:initialize()
  end

  function self:refresh()
    if self.status == "connected" and data ~= nil and type(data.refresh) == "function" then
      return data:refresh()
    end
    if self.loginInFlight or self.pendingAuthAt ~= nil or self.status == "connecting" then
      self.generation = self.generation + 1
      local generation = self.generation
      self.loginInFlight = false
      self.pendingAuthAt = nil
      self.sessionCookie = nil
      self:clearRetry()
      if self.auth_mode == "cli_token" and self.cliToken ~= nil then
        self:probeCliToken(generation)
        return true
      end
      if self.auth_mode == "password" and type(self.currentPassword) == "string"
        and self.currentPassword ~= "" then
        self:startLogin(self.currentPassword, generation)
        return true
      end
      self:initialize()
      return true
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
    local generation = self.generation
    self.loginInFlight = false
    self.pendingAuthAt = nil
    self.sessionCookie = nil
    self.currentPassword = nil
    self.credentialStored = false
    self.eraseOnReject = false
    self.credential_epoch = self.credential_epoch + 1
    self:clearRetry()
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    local scope = self.base_url
    local shouldErase = self.auth_mode == "password" and self.remember_password
      and scope ~= "" and type(secretStore.erase) == "function"
    self:setState("authentication_required", "Signed out")
    self:resetData()
    if shouldErase then
      local delivered = false
      local function onErased(result)
        delivered = true
        if generation ~= self.generation then return end
        if not (type(result) == "table" and result.ok == true) then
          self.storage_status = "failed"
          self.storage_warning = "Could not remove the remembered password from the system secret store"
          self:emit()
        end
      end
      local accepted = callSecret("erase", scope, onErased)
      if accepted == false and not delivered and generation == self.generation then
        self.storage_status = "failed"
        self.storage_warning = "Could not remove the remembered password from the system secret store"
        self:emit()
      end
    end
    return true
  end

  function self:update()
    self:tick()
    if data ~= nil and type(data.update) == "function" then data:update() end
  end

  function self:stop()
    self.generation = self.generation + 1
    self.credential_epoch = self.credential_epoch + 1
    self.loginInFlight = false
    self.pendingAuthAt = nil
    self:clearRetry()
    self.sessionCookie = nil
    self.currentPassword = nil
    self.credentialStored = false
    self.eraseOnReject = false
    self:stopDataSession()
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
return M
