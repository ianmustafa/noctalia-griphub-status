# Noctalia Plugins

A collection of community-maintained plugins for
[Noctalia](https://github.com/noctalia-dev/noctalia), maintained by
[ianmustafa](https://github.com/ianmustafa). The repository follows the layout
of [noctalia-dev/community-plugins](https://github.com/noctalia-dev/community-plugins),
with one self-contained plugin per top-level directory.

These plugins are not produced, maintained, or endorsed by Noctalia.

## Plugins

| Plugin | ID | Description |
| --- | --- | --- |
| **Griphub Status** · [documentation](griphub-status/README.md) | `ianmustafa/griphub-status` | Griphub credits status for the Noctalia bar. |
| **9Router Observer** · [documentation](9router-observer/README.md) | `ianmustafa/9router-observer` | Live 9Router activity, last model, usage, and quotas with fresh authentication. |

Each plugin README documents its setup, settings, compatibility, privacy
behavior, and tests.

## Requirements

- Noctalia with at least the `plugin_api` level required by the plugin's
  `plugin.toml`. See each plugin README for its supported baseline.
- [Griphub Status](griphub-status/README.md) uses `xdg-open` to open the
  Griphub portal.
- [9Router Observer](9router-observer/README.md) assumes Linux and uses `curl`,
  `gdbus`, and `xdg-open`; `secret-tool` is optional at runtime. All external
  commands are declared in `plugin.toml`.

## Installation

Add this repository as a Git plugin source, then enable the plugins you want
to use:

```sh
noctalia msg plugins source add ianmustafa-plugins git https://github.com/ianmustafa/noctalia-plugins
noctalia msg plugins enable ianmustafa/griphub-status
noctalia msg plugins enable ianmustafa/9router-observer
```

`ianmustafa-plugins` is a local source label and can be renamed. To fetch
later repository updates:

```sh
noctalia msg plugins update ianmustafa-plugins
```

### Local development

To work from a checkout instead, add it as a `path` source:

```sh
noctalia msg plugins source add ianmustafa-plugins-dev path /path/to/noctalia-plugins
noctalia msg plugins enable ianmustafa/griphub-status
noctalia msg plugins enable ianmustafa/9router-observer
```

`.luau` edits hot-reload; manifest changes are picked up on the next config
reload.

## Layout

Each plugin is a top-level directory named after the part of its ID that
follows the `/`:

```text
9router-observer/
griphub-status/
```

Inside each plugin directory:

```text
<plugin>/
  plugin.toml            # manifest: id, metadata, entries, settings
  *.luau                 # entry scripts and plugin logic
  README.md              # plugin page
  thumbnail.webp         # plugin card image
  translations/en.json   # strings referenced by the manifest
  tests/                 # offline tests
```

At the repository root:

```text
catalog.toml             # hand-maintained index of the plugins in this repository
docs/                    # agent guides and research notes
```

`catalog.toml` is maintained by hand here. `community-plugins` generates its
own copy in CI, so leave it out of submission PRs.

## Tests

Run each plugin's suites from its directory. All suites are offline and need
no credentials.

```sh
cd griphub-status
lua tests/widget_controller_test.lua
python3 tests/plugin_metadata_test.py

cd ../9router-observer
lua tests/observer_controller_test.lua
lua tests/observer_controller_data_test.lua
lua tests/observer_data_test.lua
lua tests/observer_recovery_test.lua
lua tests/observer_lifecycle_test.lua
lua tests/observer_format_test.lua
lua tests/observer_widget_test.lua
lua tests/observer_panel_test.lua
lua tests/auth_client_test.lua
lua tests/login_handoff_test.lua
lua tests/secret_store_test.lua
lua tests/sha256_test.lua
lua tests/service_wiring_test.lua
lua tests/service_auth_wiring_test.lua
lua tests/service_lookup_retry_test.lua
python3 tests/plugin_metadata_test.py
```

## Contributing

Follow the [community-plugins guidelines](https://github.com/noctalia-dev/community-plugins#readme):
one plugin per directory, `version` bumped on every change, `plugin_api` set to
the oldest API level required, and every external command listed in
`dependencies`.
