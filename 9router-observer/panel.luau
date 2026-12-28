--!nonstrict
-- 9Router Observer setup panel: status, safe failure details and fresh password login.

local STATUS_KEY = "9router-observer.status"
local COMMAND_KEY = "9router-observer.command"

local status = {
  status = "connecting",
  reason = nil,
  base_url = "",
  auth_mode = "password",
  remember_password = true,
  storage_warning = nil,
}

local password = ""
local passwordKey = 0
local formError = ""

local function tr(key)
  local value = noctalia.tr(key)
  if type(value) == "string" and value ~= "" then return value end
  return key
end

local function statusLabel(overall)
  local key = "status." .. tostring(overall or "connecting")
  local text = tr(key)
  if text == key then
    return tr("panel.unknown")
  end
  return text
end

local function statusColor(overall)
  if overall == "connected" then return "primary" end
  if overall == "authentication_required" then return "error" end
  if overall == "connection_error" then return "error" end
  return "on_surface_variant"
end

local function authModeLabel(mode)
  if mode == "cli_token" then return tr("panel.auth_mode_cli_token") end
  return tr("panel.auth_mode_password")
end

local function render()
  local overall = tostring(status.status or "connecting")
  local content = {}

  table.insert(content, ui.row({ key = "observer-header", align = "center", justify = "space_between", gap = 8 }, {
    ui.row({ align = "center", gap = 8 }, {
      ui.glyph({ name = overall == "authentication_required" and "lock" or "route", size = 20, color = statusColor(overall) }),
      ui.label({ text = tr("panel.title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    }),
    ui.row({ align = "center", gap = 4 }, {
      ui.button({
        glyph = "settings",
        variant = "ghost",
        glyphSize = 15,
        tooltip = tr("panel.settings"),
        onClick = "onOpenSettings",
      }),
      ui.button({
        glyph = "x",
        variant = "ghost",
        glyphSize = 16,
        tooltip = tr("panel.close"),
        onClick = "onClosePanel",
      }),
    }),
  }))

  local statusChildren = {
    ui.row({ align = "center", gap = 6 }, {
      ui.label({
        text = statusLabel(overall),
        fontSize = 12,
        fontWeight = "heavy",
        color = statusColor(overall),
      }),
    }),
  }
  if status.reason and status.reason ~= "" then
    table.insert(statusChildren, ui.label({
      text = tostring(status.reason),
      fontSize = 12,
      color = "on_surface",
    }))
  end
  table.insert(statusChildren, ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.label({ text = tr("panel.server"), fontSize = 11, color = "on_surface_variant" }),
    ui.label({
      text = (status.base_url and status.base_url ~= "") and tostring(status.base_url) or "—",
      fontSize = 11,
      color = "on_surface",
      maxLines = 1,
    }),
  }))
  table.insert(statusChildren, ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.label({ text = tr("panel.auth_mode"), fontSize = 11, color = "on_surface_variant" }),
    ui.label({ text = authModeLabel(status.auth_mode), fontSize = 11, color = "on_surface" }),
  }))

  table.insert(content, ui.column({
    key = "observer-status",
    fill = "surface_container/0.4",
    border = statusColor(overall) .. "/0.3",
    borderWidth = 1,
    radius = 10,
    padding = 12,
    gap = 6,
  }, statusChildren))

  if status.storage_warning and status.storage_warning ~= "" then
    table.insert(content, ui.column({
      key = "observer-storage-warning",
      fill = "error/0.12",
      border = "error/0.4",
      borderWidth = 1,
      radius = 8,
      padding = 10,
      gap = 4,
    }, {
      ui.label({ text = tr("panel.storage_warning"), fontSize = 11, fontWeight = "bold", color = "error" }),
      ui.label({ text = tostring(status.storage_warning), fontSize = 11, color = "on_surface" }),
    }))
  end

  if status.auth_mode == "cli_token" then
    table.insert(content, ui.column({
      key = "observer-cli-token",
      fill = "surface_container/0.25",
      radius = 8,
      padding = 10,
      gap = 4,
    }, {
      ui.label({ text = tr("panel.cli_token_note"), fontSize = 11, color = "on_surface" }),
      ui.label({
        text = tr("panel.cli_token_path") .. ": " .. tostring(noctalia.getConfig("cli_token_path") or "~/.9router"),
        fontSize = 11,
        color = "on_surface_variant",
      }),
    }))
  elseif overall == "connected" then
    table.insert(content, ui.label({
      key = "observer-connected-message",
      text = tr("panel.connected_message"),
      fontSize = 12,
      color = "primary",
    }))
  else
    local rememberOn = status.remember_password ~= false
    local passwordChildren = {
      ui.label({ text = tr("panel.password_label"), fontSize = 12, fontWeight = "medium", color = "on_surface" }),
      ui.input({
        key = "observer-password-" .. tostring(passwordKey),
        value = "",
        placeholder = tr("panel.password_placeholder"),
        password = true,
        focus = true,
        enabled = overall ~= "connecting",
        onChange = "onPasswordChange",
        onSubmit = "onLogin",
      }),
      ui.row({ align = "center", gap = 8 }, {
        ui.button({
          text = overall == "connecting" and tr("panel.signing_in") or tr("panel.sign_in"),
          variant = "primary",
          enabled = overall ~= "connecting",
          onClick = "onLogin",
        }),
      }),
      ui.label({
        text = rememberOn and tr("panel.remember_on") or tr("panel.remember_off"),
        fontSize = 11,
        color = "on_surface_variant",
      }),
    }
    if formError ~= "" then
      passwordChildren[#passwordChildren + 1] = ui.label({
        text = formError,
        fontSize = 11,
        color = "error",
      })
    end
    table.insert(content, ui.column({
      key = "observer-password-form",
      fill = "surface_container/0.25",
      radius = 8,
      padding = 10,
      gap = 8,
    }, passwordChildren))
  end

  if overall == "connection_error" or (status.auth_mode == "cli_token" and overall ~= "connecting") then
    table.insert(content, ui.row({ align = "center", gap = 8 }, {
      ui.button({
        text = tr("panel.retry"),
        variant = "default",
        glyph = "refresh",
        onClick = "onRetry",
      }),
    }))
  end

  table.insert(content, ui.separator({ key = "observer-footer-sep" }))
  table.insert(content, ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.button({
      text = tr("panel.open_settings"),
      variant = "ghost",
      glyph = "settings",
      onClick = "onOpenSettings",
    }),
    ui.button({
      text = tr("panel.close"),
      variant = "ghost",
      onClick = "onClosePanel",
    }),
  }))

  panel.render(ui.column({
    flexGrow = 1,
    gap = 10,
    align = "stretch",
  }, content))
end

function onPasswordChange(value)
  password = type(value) == "string" and value or ""
  if formError ~= "" then
    formError = ""
    render()
  end
end

function onLogin()
  if status.status == "connecting" then return end
  if password == "" then
    formError = tr("panel.password_required")
    render()
    return
  end
  local submitted = password
  password = ""
  passwordKey = passwordKey + 1
  formError = ""
  noctalia.state.set(COMMAND_KEY, { action = "login", password = submitted })
  render()
end

function onRetry()
  formError = ""
  noctalia.state.set(COMMAND_KEY, { action = "retry" })
end

function onOpenSettings()
  noctalia.openSettings()
end

function onClosePanel()
  password = ""
  passwordKey = passwordKey + 1
  formError = ""
  panel.close()
end

function onOpen(_context)
  local current = noctalia.state.get(STATUS_KEY)
  if type(current) == "table" then status = current end
  password = ""
  passwordKey = passwordKey + 1
  formError = ""
  render()
end

function onClose()
  password = ""
  formError = ""
end

noctalia.state.watch(STATUS_KEY, function(value)
  if type(value) == "table" then
    status = value
    render()
  end
end)
