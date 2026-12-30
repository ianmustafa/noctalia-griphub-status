#!/usr/bin/env python3
"""Offline acceptance checks for the 9Router Observer plugin metadata and docs."""
from pathlib import Path
import json
import subprocess
import tomllib

ROOT = Path(__file__).resolve().parent.parent
REPO = ROOT.parent
manifest = tomllib.loads((ROOT / "plugin.toml").read_text())
translations = json.loads((ROOT / "translations/en.json").read_text())
readme = (ROOT / "README.md").read_text()

assert manifest["id"] == "ianmustafa/9router-observer"
assert manifest["name"] == "9Router Observer"
assert manifest["plugin_api"] == 43
assert manifest["version"] == "0.2.21"
assert manifest["author"] == "ianmustafa"
assert manifest["license"] == "MIT"
assert manifest["icon"] == "route"
assert "community" in manifest["description"].lower()

for required_file in (
    "README.md",
    "thumbnail.webp",
    "translations/en.json",
    "service.luau",
    "widget.luau",
    "panel.luau",
    "observer_controller.luau",
    "observer_data.luau",
    "observer_format.luau",
    "auth_client.luau",
    "secret_store.luau",
    "login_handoff.luau",
    "sha256.luau",
):
    assert (ROOT / required_file).is_file(), f"missing plugin file {required_file}"

required_dependencies = {"curl", "secret-tool", "gdbus", "xdg-open"}
assert required_dependencies.issubset(set(manifest.get("dependencies", [])))

entries = {
    "service": [(entry["id"], entry["entry"]) for entry in manifest.get("service", [])],
    "widget": [(entry["id"], entry["entry"]) for entry in manifest.get("widget", [])],
}
assert entries["service"] == [("service", "service.luau")]
assert entries["widget"] == [("widget", "widget.luau")]
panels = {
    entry["id"]: (entry["entry"], entry["width"], entry["height"], entry["dismiss_on_outside_click"])
    for entry in manifest["panel"]
}
assert panels == {
    "panel": ("panel.luau", 480, 600, False),
    "dismissible-panel": ("panel.luau", 480, 600, True),
    "compact-panel": ("panel.luau", 420, 420, False),
    "compact-dismissible-panel": ("panel.luau", 420, 420, True),
}

settings = {setting["key"]: setting for setting in manifest["setting"]}
assert set(settings) == {
    "auth_mode", "base_url", "remember_password", "cli_token_path",
    "refresh_seconds", "show_model_label", "busy_hold_seconds", "close_on_outside_click", "popup_size",
}

auth_mode = settings["auth_mode"]
assert auth_mode["type"] == "select"
assert auth_mode["default"] == "password"
assert [(option["value"], option["label_key"]) for option in auth_mode["options"]] == [
    ("password", "settings.auth_mode.options.password"),
    ("cli_token", "settings.auth_mode.options.cli_token"),
]

base_url = settings["base_url"]
assert base_url["type"] == "string"
assert base_url["default"] == "http://localhost:20128"

remember = settings["remember_password"]
assert remember["type"] == "bool"
assert remember["default"] is True

cli_path = settings["cli_token_path"]
assert cli_path["type"] == "folder"
assert cli_path["default"] == "~/.9router"
assert cli_path["visible_when"] == {"key": "auth_mode", "values": ["cli_token"]}

refresh = settings["refresh_seconds"]
assert refresh["type"] == "int"
assert refresh["default"] == 5
assert (refresh["min"], refresh["max"]) == (2, 120)

show_model = settings["show_model_label"]
assert show_model["type"] == "bool"
assert show_model["default"] is True

popup_size = settings["popup_size"]
assert popup_size["type"] == "select"
assert popup_size["default"] == "roomy"
assert [option["value"] for option in popup_size["options"]] == ["roomy", "compact"]

assert settings["close_on_outside_click"]["type"] == "bool"
assert settings["close_on_outside_click"]["default"] is False

busy_hold = settings["busy_hold_seconds"]
assert busy_hold["type"] == "int"
assert busy_hold["default"] == 12
assert (busy_hold["min"], busy_hold["max"]) == (3, 60)

# API 43 cannot use secret settings (API 47); the password must not be a plain
# settings value either. Observer accepts passwords through the masked panel input
# and optionally stores them in the OS secret store.
for setting in settings.values():
    assert "secret" not in setting
assert "dashboard_password" not in settings
assert "password" not in settings

for setting in settings.values():
    assert isinstance(translations.get(setting["label_key"]), str), setting["label_key"]
    assert isinstance(translations.get(setting["description_key"]), str), setting["description_key"]
    for option in setting.get("options", []):
        assert isinstance(translations.get(option["label_key"]), str), option["label_key"]

required_translation_keys = (
    "panel.title",
    "panel.settings",
    "panel.password_label",
    "panel.password_placeholder",
    "panel.sign_in",
    "panel.signing_in",
    "panel.password_required",
    "panel.update_password_title",
    "panel.update_password_hint",
    "panel.update_password_label",
    "panel.update_password_placeholder",
    "panel.update_password_submit",
    "panel.cancel",
    "panel.remember_on",
    "panel.remember_off",
    "panel.storage_warning",
    "panel.cli_token_note",
    "panel.retry",
    "panel.open_settings",
    "panel.close",
    "status.unconfigured",
    "status.connecting",
    "status.connected",
    "status.connection_error",
    "status.storage_error",
    "status.authentication_required",
    "tooltip.unconfigured",
    "tooltip.connecting",
    "tooltip.connected",
    "tooltip.connection_error",
    "tooltip.storage_error",
    "tooltip.authentication_required",
    "status.unavailable",
    "status.no_requests",
    "status.idle",
    "status.stale",
    "status.reconnecting",
    "status.request_in_flight",
    "tooltip.last_model",
    "tooltip.provider",
    "tooltip.activity",
    "tooltip.usage",
    "tooltip.quotas",
    "tooltip.updated",
    "tooltip.status",
    "panel.stale",
    "panel.reconnecting",
    "panel.stale_suffix",
    "panel.stale_detail",
    "panel.activity_stale",
    "panel.usage_stale",
    "panel.quotas_stale",
    "panel.last_updated_at",
    "panel.unavailable",
    "panel.usage_unavailable",
    "panel.activity_unavailable",
    "panel.models_usage",
    "panel.no_models_period",
    "panel.quota_tracker",
    "panel.quotas_unavailable",
    "panel.quota_account_unavailable",
    "panel.no_quotas",
    "panel.quota_used",
    "panel.unlimited",
    "panel.open_dashboard",
    "panel.refresh",
    "panel.logout",
    "panel.updated_at",
    "panel.not_updated_yet",
    "tab.activity",
    "tab.models",
    "tab.quotas",
    "period.today",
    "period.24h",
    "period.7d",
    "period.30d",
    "period.60d",
    "time.just_now",
    "time.seconds_ago",
    "time.minutes_ago",
    "time.hours_ago",
    "time.days_ago",
)
for key in required_translation_keys:
    value = translations.get(key)
    assert isinstance(value, str) and value, f"missing translation {key}"

# Fresh setup is independent from Monitor: no Monitor ids, state keys, data files
# or keyring service names may be referenced by Observer runtime code.
runtime_sources = "\n".join(
    (ROOT / name).read_text()
    for name in (
        "service.luau",
        "widget.luau",
        "panel.luau",
        "observer_controller.luau",
        "observer_data.luau",
        "observer_format.luau",
        "auth_client.luau",
        "secret_store.luau",
        "login_handoff.luau",
        "sha256.luau",
    )
)
for forbidden in (
    "bardiz12/9router-monitor",
    "9router-monitor",
    "9router.status",
    "9router.command",
    "9router.active_tab",
    "cookies.json",
):
    assert forbidden not in runtime_sources, f"Observer must not reuse Monitor data: {forbidden}"

# Every Lua entry/module must at least parse with the local Lua interpreter.
for name in (
    "service.luau",
    "widget.luau",
    "panel.luau",
    "observer_controller.luau",
    "observer_data.luau",
    "observer_format.luau",
    "auth_client.luau",
    "secret_store.luau",
    "login_handoff.luau",
    "sha256.luau",
):
    parsed = subprocess.run(
        ["lua", "-e", f"assert(loadfile([[{name}]]))"],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    assert parsed.returncode == 0, f"{name} failed to parse: {parsed.stderr}"

required_documentation = (
    "Noctalia v5.4.0",
    "plugin_api = 43",
    "9Router 0.6.5",
    "baseline",
    "does not import",
    "9Router Monitor",
    "system secret store",
    "secret-tool",
    "session-only",
    "CLI token",
    "remote",
    "HTTP and HTTPS",
    "not official Noctalia",
    "curl",
    "Linux",
    "xdg-open",
    "Activity",
    "Models",
    "Quota Tracker",
    "Unavailable",
    "right-click",
    "middle-click",
    "refresh_seconds",
    "show_model_label",
    "busy_hold_seconds",
    "last model",
    "Provider quota",
    "system secret store",
    "Log out",
    "Update sign-in password",
    "revoke",
    "heartbeat",
    "stale",
    "reconnecting",
    "watchdog",
    "backoff",
    "boot",
    "wake",
    "one-minute",
    "onResume",
    "API 48",
)
for phrase in required_documentation:
    assert phrase.lower() in readme.lower(), f"README missing {phrase!r}"

catalog_path = REPO / "catalog.toml"
catalog = tomllib.loads(catalog_path.read_text())
rows = [row for row in catalog.get("plugin", []) if row.get("id") == manifest["id"]]
assert len(rows) == 1, "catalog must list 9router-observer exactly once"
row = rows[0]
assert row["name"] == manifest["name"]
assert row["version"] == manifest["version"]
assert row["plugin_api"] == manifest["plugin_api"]
assert row["author"] == manifest["author"]
assert row["license"] == manifest["license"]
assert row["icon"] == manifest["icon"]

root_readme = (REPO / "README.md").read_text()
assert "9router-observer" in root_readme
assert "9Router Observer" in root_readme

print("9router-observer metadata acceptance passed")
