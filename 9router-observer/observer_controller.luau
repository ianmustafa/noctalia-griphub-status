local sha256 = require("./sha256.luau")

local M = {}

local DEFAULT_BASE_URL = "http://localhost:20128"
local DEFAULT_CLI_TOKEN_PATH = "~/.9router"
local CLI_TOKEN_SALT = "9r-cli-auth"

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

  local self = {
    generation = 0,
    loginInFlight = false,
    sessionCookie = nil,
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

  function self:handleUnauthorized(reason)
    if self.status ~= "connected" then return end
    self.generation = self.generation + 1
    self.loginInFlight = false
    self.sessionCookie = nil
    self.cliToken = nil
    self:setState("authentication_required", reason or "Session expired")
    if data ~= nil and type(data.reset) == "function" then data:reset() end
  end

  function self:startLogin(password, fromStored, remember, generation)
    self.loginInFlight = true
    self:setState("connecting", "Signing in")
    if type(login) ~= "function" then
      self.loginInFlight = false
      self:setState("connection_error", "Login is unavailable")
      return
    end
    login(self.base_url, password, function(result)
      if generation ~= self.generation then return end
      self.loginInFlight = false
      local outcome = type(result) == "table" and result.outcome or "connection_error"
      if outcome == "success" and type(result.cookie) == "string" and result.cookie ~= "" then
        self.sessionCookie = result.cookie
        if fromStored and remember then
          self.remembered = true
          self.storage_status = "saved"
          self.storage_warning = nil
        elseif remember then
          self.storage_status = "pending"
          self.remembered = false
          self:setState("connected", nil)
          self:startData()
          if type(secretStore.store) == "function" then
            secretStore.store(self.base_url, password, function(storeResult)
              if generation ~= self.generation then return end
              if type(storeResult) == "table" and storeResult.ok == true then
                self.remembered = true
                self.storage_status = "saved"
                self.storage_warning = nil
              else
                self.remembered = false
                self.storage_status = "failed"
                self.storage_warning = "Could not save password in the system secret store"
              end
              self:emit()
            end)
          else
            self.remembered = false
            self.storage_status = "failed"
            self.storage_warning = "Could not save password in the system secret store"
          end
          return
        else
          self.remembered = false
          self.storage_status = "not_requested"
          self.storage_warning = nil
        end
        self:setConnected(nil)
        self:startData()
      elseif outcome == "rejected" then
        self.sessionCookie = nil
        self:setState("authentication_required", result.reason or "Authentication required")
      else
        self.sessionCookie = nil
        self:setState("connection_error", result and result.reason or "Unable to reach 9Router")
      end
    end)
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
    local called = false
    local function completed(response)
      called = true
      if generation ~= self.generation then return end
      local status = type(response) == "table" and tonumber(response.status) or nil
      if type(response) ~= "table" or response.ok == false then
        self:setState("connection_error", "Unable to reach 9Router")
      elseif status == 401 or status == 403 then
        self:setState("authentication_required", "CLI token rejected")
      elseif status ~= nil and status >= 200 and status < 300 then
        self:setConnected(nil)
        self:startData()
      elseif status == 429 then
        self:setState("connection_error", "9Router is rate limiting requests")
      elseif status == 404 or status == 405 or status == 501 then
        self:setState("connection_error", "9Router usage API is unavailable")
      elseif status ~= nil and status >= 500 and status < 600 then
        self:setState("connection_error", "9Router server error (HTTP " .. tostring(status) .. ")")
      else
        self:setState("connection_error", "Unexpected response from 9Router")
      end
    end
    local ok, accepted = pcall(http, request, completed)
    if not ok then accepted = false end
    if not called and accepted == false and generation == self.generation then
      self:setState("connection_error", "Unable to start request to 9Router")
    end
  end

  function self:initialize()
    local previousBase = self.base_url
    local previousMode = self.auth_mode
    self.generation = self.generation + 1
    local generation = self.generation
    self.loginInFlight = false
    self.sessionCookie = nil
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    self.status = "unconfigured"
    self.reason = nil
    if data ~= nil and type(data.stop) == "function" then data:stop() end

    local mode = trim(self:getConfig("auth_mode"))
    if mode ~= "password" and mode ~= "cli_token" then mode = "password" end
    self.auth_mode = mode
    self.remember_password = self:getConfig("remember_password") ~= false
    self.remember_requested = self.remember_password

    local base, baseErr = normalizeBaseUrl(self:getConfig("base_url") or DEFAULT_BASE_URL)
    if base == nil then
      self.base_url = ""
      if data ~= nil and type(data.reset) == "function" and previousBase ~= "" then data:reset() end
      self:setUnconfigured(baseErr or "Server URL is invalid")
      return
    end
    self.base_url = base
    if data ~= nil and type(data.reset) == "function"
      and previousBase ~= "" and (previousBase ~= self.base_url or previousMode ~= self.auth_mode) then
      data:reset()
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

    if self.remember_password then
      if type(secretStore.load) == "function" then
        self:setState("connecting", "Checking remembered password")
        secretStore.load(self.base_url, function(result)
          if generation ~= self.generation then return end
          if type(result) == "table" and result.ok then
            if type(result.secret) == "string" and result.secret ~= "" then
              self.remembered = true
              self.storage_status = "saved"
              self:startLogin(result.secret, true, true, generation)
              return
            end
            self:setUnconfigured("Enter a password to connect")
            return
          end
          self.remembered = false
          self.storage_status = "failed"
          self.storage_warning = "Could not read the remembered password from the system secret store"
          self:setUnconfigured("Enter a password to connect")
        end)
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
    self.loginInFlight = true
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    self:startLogin(password, false, self.remember_password, generation)
    return true
  end

  function self:onConfigChanged()
    return self:initialize()
  end

  function self:retry()
    return self:initialize()
  end

  function self:refresh()
    if self.status == "connected" and data ~= nil and type(data.refresh) == "function" then
      return data:refresh()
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
    self.sessionCookie = nil
    self.cliToken = nil
    self.remembered = false
    self.storage_status = "not_requested"
    self.storage_warning = nil
    local scope = self.base_url
    self:setState("authentication_required", "Signed out")
    if data ~= nil and type(data.reset) == "function" then data:reset() end
    if self.auth_mode == "password" and self.remember_password and scope ~= ""
      and type(secretStore.clear) == "function" then
      secretStore.clear(scope, function(result)
        if generation ~= self.generation then return end
        if not (type(result) == "table" and result.ok == true) then
          self.storage_status = "failed"
          self.storage_warning = "Could not remove the remembered password from the system secret store"
          self:emit()
        end
      end)
    end
    return true
  end

  function self:update()
    if data ~= nil and type(data.update) == "function" then data:update() end
  end

  function self:stop()
    self.generation = self.generation + 1
    self.loginInFlight = false
    if data ~= nil and type(data.stop) == "function" then data:stop() end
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
