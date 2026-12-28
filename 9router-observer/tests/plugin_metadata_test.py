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
assert manifest["version"] == "0.1.0"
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
    "auth_client.luau",
    "secret_store.luau",
    "sha256.luau",
):
    assert (ROOT / required_file).is_file(), f"missing plugin file {required_file}"

required_dependencies = {"curl", "secret-tool"}
assert required_dependencies.issubset(set(manifest.get("dependencies", [])))

entries = {
    "service": [(entry["id"], entry["entry"]) for entry in manifest.get("service", [])],
    "widget": [(entry["id"], entry["entry"]) for entry in manifest.get("widget", [])],
    "panel": [(entry["id"], entry["entry"]) for entry in manifest.get("panel", [])],
}
assert entries["service"] == [("service", "service.luau")]
assert entries["widget"] == [("widget", "widget.luau")]
assert entries["panel"] == [("panel", "panel.luau")]

settings = {setting["key"]: setting for setting in manifest["setting"]}
assert set(settings) == {"auth_mode", "base_url", "remember_password", "cli_token_path"}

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
for option in auth_mode["options"]:
    assert isinstance(translations.get(option["label_key"]), str), option["label_key"]

required_translation_keys = (
    "panel.title",
    "panel.settings",
    "panel.password_label",
    "panel.password_placeholder",
    "panel.sign_in",
    "panel.signing_in",
    "panel.password_required",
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
    "status.authentication_required",
    "tooltip.unconfigured",
    "tooltip.connecting",
    "tooltip.connected",
    "tooltip.connection_error",
    "tooltip.authentication_required",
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
        "auth_client.luau",
        "secret_store.luau",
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
    "auth_client.luau",
    "secret_store.luau",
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
