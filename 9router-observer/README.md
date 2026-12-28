# 9Router Observer

`ianmustafa/9router-observer` is a community-maintained Noctalia plugin. It is
not official Noctalia, and is not produced, maintained, or endorsed by
Noctalia.

Observer is a separate plugin from `bardiz12/9router-monitor`. It provides a
fresh authentication setup and Monitor-derived activity, last-model, usage and
quota views. It does not import or modify Monitor settings, cookies, secrets,
state or keyring entries.

## Compatibility

- **9Router 0.6.5** is the supported baseline. Password login
  (`POST /api/auth/login` with its `auth_token` cookie) and the authenticated
  probe follow 0.6.5. Data views use `/api/usage/stream` for live activity,
  `/api/usage/stats?period=...` for period usage and model breakdowns,
  `/api/providers` plus `/api/usage/<connectionId>` for provider quotas.
  Older 9Router versions are best-effort only, not a release requirement.
  Compatibility has been checked against source and offline fixtures, not yet
  against a live VPS. The stream liveness and reconciliation details below
  follow the documented 0.6.5 `: ping` heartbeat (25 s) and unnamed stats
  snapshots, named `event: activity` frames, and REST usage/quota routes.
- **Noctalia v5.4.0** or newer is required by `plugin_api = 43`. This is the
  target baseline, not a silent raise to API 47/48. Password input uses the
  panel's masked input and the optional keyring uses `secret-tool`, so no API 47
  `secret = true` setting is needed. API 48 sleep callbacks are not used in this
  slice; recovery follows in its own slice.
- **HTTP and HTTPS** are both supported without a security warning, as agreed.
- **Linux** is assumed for `secret-tool`, `curl`, `xdg-open` and typical 9Router
  CLI data files. Missing tools or keyring failures are reported and do not
  block a session-only login. `xdg-open` is only used by the Open dashboard
  control.

## Setup

1. Install or enable `ianmustafa/9router-observer` separately from the Monitor
   plugin. Observer starts with fresh settings and does not import Monitor data.
2. Open **Noctalia Settings → Plugins → 9Router Observer** and set **Server
   URL** (default `http://localhost:20128`), **Authentication mode**
   (`Dashboard password` or `CLI token`), and optionally **Remember password**
   (default on). Monitor-derived settings are also available: **Refresh
   interval (s)** (default 5, bounded 2–120), **Show model name in bar**
   (default on) and **Active hold duration (s)** (default 12, bounded 3–60).
3. Click the bar widget to open the Observer panel and enter the 9Router
   dashboard password in the masked password field. The password is never put
   in plugin settings, the bar, tooltips, logs or notifications.
4. On success Observer requests `/api/auth/login` with `curl`, keeps the
   resulting session cookie in memory for the current run only, and reports
   **Connected**. If **Remember password** is enabled, Observer stores the
   password in the system secret store using `secret-tool` under its own
   `9router-observer` keyring service, scoped by server URL. This keeps
   credentials separate from Monitor and from other server addresses.

### Remembering passwords and storage failures

Remembering is optional. With it disabled, login is **session-only**: the
password is only used for that login request and is not stored. With it
enabled, startup looks up the remembered password for the configured server
and tries to sign in automatically.

If the system secret store is unavailable or refuses a save, Observer shows a
visible storage warning in the panel and tooltip, and the successful login
still continues for the current run. A password save failure never turns a
valid session into a failed login. Secret-store errors and process output are
not shown with credential material.

Fresh setup keeps credentials scoped to the configured server URL. An explicit
server-address change authorizes trying the current remembered password against
the newly configured address; login redirects and discovered addresses are
never followed or given credentials. Stored credentials remain separately
scoped: success saves the password under the new server's own keyring entry
when remembering is enabled, and the old server's entry is left untouched.
Without a current remembered password, only the new server's own stored entry
is loaded. Login uses `curl` with redirects disabled (`-L` is not passed), and
the JSON password payload is passed through an owner-only temporary file in the
plugin data directory rather than argv.

### Session recovery and password changes

Session rejection (for example HTTP 401/403 from an authenticated request) starts
a fresh login with the current remembered password when one is available. If it
is unavailable, Observer asks for a password instead of inventing credentials.
Transport failures are treated as connection problems: the session stays in
`connection_error` rather than `authentication_required`, and periodic service
updates retry with short bounded backoff (2 seconds initially, capped at 30
seconds). Connected sessions are not retried.

An explicitly rejected password stops automatic submission and leaves the panel
prompting for correction. Entering a replacement password starts a fresh login
and replaces any previous in-memory or remembered credential; an old cookie or
password is never used as a fallback after rejection. A successful replacement
is saved under the same server scope when remembering is enabled, and the old
stored entry is cleared if the replacement is rejected. A failed substitution
of the password still leaves the connection usable for the current run and
keeps its storage warning visible after session renewal.

### Stalled work recovery and independent freshness

Observer keeps stream liveness separate from activity and from server
reachability:

- **Idle heartbeats are healthy.** Every received stream line, including the
  9Router `: ping` comment and blank SSE frame separators, resets the line
  liveness clock. An idle stream that only receives heartbeats stays connected
  and is never treated as failed just because no request activity occurred.
- **Silent streams are replaced.** A stream that receives no line for 65 s
  after its last line (or 75 s before its first line, to allow the initial heavy
  snapshot) is stopped and replaced with bounded reconnect backoff (2 s,
  doubling to 30 s, reset by a received line). This is also the conservative
  fallback when a server or proxy provides no usable heartbeat evidence. If
  stream support is unavailable, Observer reports reconnecting and keeps using
  periodic REST polls.
- **Requests have watchdogs.** Usage and quota HTTP requests are abandoned
  after 35 s without a callback and retried with the same 2–30 s paced backoff.
  Per-cycle work is sequential (five usage periods, then active quota accounts)
  and data HTTP concurrency is capped at 6 requests. Superseded results are
  rejected by generation invalidation; repeated refreshes coalesce queued work
  so only the latest generation runs. A manual Refresh restarts stream, usage
  and quota work immediately.
- **Supported 0.6.5 frames are reconciled.** Unnamed `data:` frames overlay only
  live `activeRequests`/`recentRequests` fields; stream all-period totals never
  overwrite period REST totals. `event: activity` provider arrays are parsed
  separately, comments/blank separators are liveness only, and unknown named
  events are ignored. Usage totals/models and provider quotas are refreshed
  independently by REST polling, so one failing kind does not hide or stale the
  others.
- **Freshness is per kind.** Published state carries
  `activity_freshness`, `usage_freshness` and `quotas_freshness` (`fresh`,
  `stale`, or `unavailable`), per-kind reasons and last-success times
  (`activity_updated_at`, `usage_updated_at`, `quota_fetched_at` /
  `quotas_updated_at`), per-period `period_freshness`/`period_updated_at`, and a
  `reconnecting` flag. Failed refreshes preserve last-known values marked stale;
  never-fetched values stay unavailable rather than becoming zero. Stale
  active requests are cleared so the bar never appears busy on stale activity.
  The panel and tooltips show stale/reconnecting details and reasons; stale
  quota accounts keep their last-known values marked stale.

These timing defaults are internal and are not user settings. They are chosen
for the 9Router 0.6.5 25 s heartbeat and the one-minute freshness target; a
buffering reverse proxy can withhold pings and cause stream replacement until
`proxy_buffering off` is configured, and live VPS/Tailscale validation is
tracked separately.

## Authentication modes

### Dashboard password

Recommended for a remote 9Router server (for example a VPS reached over
Tailscale). Observer reads the server status from:

- `unconfigured`: no usable server/password setup yet (or missing CLI files).
- `connecting`: a login, remembered-password lookup or connection probe is in
  progress.
- `connection_error`: the server could not be reached or returned a transport
  or server error. This is distinct from rejected credentials.
- `authentication_required`: the server was reached but rejected the
  credentials (for example HTTP 401) or requires login. Session rejection renews
  automatically when a remembered password is available; an explicit credential
  rejection is not resubmitted and asks for a replacement password.
- `connected`: login succeeded or the authenticated probe succeeded.

### CLI token

Choose **CLI token** in Settings for a local 9Router installation. Observer
reads `machine-id` and `auth/cli-secret` from **CLI secrets folder** (default
`~/.9router`), derives the CLI token as the first 16 hex characters of
`sha256(machine-id .. "9r-cli-auth" .. cli-secret)`, and sends it in the
`x-9r-cli-token` header.

Limitations: this mode only works when the 9Router server's `machine-id` and
`auth/cli-secret` files are readable on the computer running Noctalia (the same
host, or a deliberately mounted copy). It does not work for a remote VPS over
Tailscale unless those files are available locally; use dashboard password
mode for remote servers. Missing or unreadable files leave Observer in the
unconfigured state with a clear reason. The derived token is never shown in the
UI or published state and no secrets are written to disk for this mode.

## Bar and panel

- **Bar pill**: shows live activity with an accent while a request is in flight
  and the last/active model (shortened after the provider prefix). Right-click
  opens the 9Router dashboard, middle-click requests a refresh, and left-click
  toggles the panel. Turning off **Show model name in bar** keeps the glyph-only
  pill with the full tooltip.
- **Panel tabs**: **Activity** has the live hero status, Overview totals with a
  `today`, `24h`, `7d`, `30d`, `60d` period selector, active in-flight requests,
  recent requests and Open dashboard / Refresh / Log out controls. **Models**
  shows per-period model usage with tokens, requests, cost and last-used time.
  **Quota Tracker** shows active provider connections in dashboard order with
  Antigravity aggregation, progress bars, remaining percentages, used/total
  detail, reset countdowns, unlimited quotas and a provider filter when more
  than one provider is connected.
- **IPC**: `panel-toggle ianmustafa/9router-observer:panel` toggles the panel.
  `noctalia msg plugin ianmustafa/9router-observer:panel all set-tab models`
  (also `activity`, `quotas`, `next-tab`, `prev-tab`) switches tabs.
  `noctalia msg plugin ianmustafa/9router-observer:service all refresh`
  refreshes data, and `open-dashboard` or `logout` work on the service entry.
- **Unavailable versus zero**: values that have not been fetched yet are shown
  as **Unavailable** (bar, tooltip and panel), never as zero. A fetched `0`
  request count or `$0.00` cost is displayed only after a successful snapshot.
  A quota account whose request failed is labelled unavailable instead of
  showing fabricated `0%` usage.
- **Live data**: stream data is treated as a best-effort live overlay for
  active/recent requests and the last model, while period usage and quotas come
  from periodic REST snapshots. Heartbeats (`: ping`) keep the stream alive
  without being mistaken for activity, and named `event: activity` frames are
  parsed separately rather than overwriting stats. During a stream or request
  outage, previously fetched values remain visible but are labelled stale, and
  the panel shows reconnecting details and failure reasons.

## States and privacy

The widget and panel distinguish unconfigured, connecting, connected,
connection problem and login-needed states. Failure details stay in the panel
and tooltip; the bar stays compact. No password, cookie or CLI token is
included in rendered UI, published plugin state, logs, tests or diagnostics.
Observer does not persist the login cookie; a remembered password is optional
and lives only in the system secret store outside Monitor's keyring entries.
Logging out clears the in-memory session and the remembered password for the
configured server when present.

HTTP and HTTPS are both accepted without a security-trade-off warning. Observer
does not use `secret = true` settings because that requires plugin API 47 and
would silently raise the API 43 target.

## Intentional differences from 9Router Monitor

- Observer is a separate plugin id, directory, state namespace, plugin data
  directory and keyring service. There is no automatic import or migration of
  Monitor settings, cookies, secrets or preferences; Monitor is left untouched.
- Observer's password is entered through the masked panel input rather than a
  plain plugin setting, and Observer does not persist cookies. Remembered
  passwords live in the separate Observer keyring entry and can be forgotten
  with Log out.
- Last model is not persisted to a local file. After a restart, last-model and
  activity values remain **Unavailable** until the first successful update,
  rather than showing saved Monitor-era state.
- Bar right-click follows Monitor and opens the dashboard; Settings are reached
  from the gear button in the panel header (and **Open settings** in setup
  states) instead of the old right-click setup shortcut.
- Settings keep Monitor's `refresh_seconds`, `show_model_label` and
  `busy_hold_seconds` names and defaults where practical, while authentication
  settings remain Observer's fresh setup (`auth_mode`, `base_url`,
  `remember_password`, `cli_token_path`) and the password itself is not a
  setting.
- Stalled-stream and request recovery, independent stale marking, paced data
  retry/backoff, and repeated-refresh bounds are included in Observer. Boot and
  wake recovery (resume callbacks and no-callback lifecycle checks) remains a
  follow-up slice; the periodic watchdogs and backoff defaults already run from
  service updates.

## Tests

Run the offline checks from the `9router-observer/` directory (no network or
credentials required):

```sh
lua tests/observer_controller_test.lua
lua tests/observer_controller_data_test.lua
lua tests/observer_data_test.lua
lua tests/observer_recovery_test.lua
lua tests/observer_format_test.lua
lua tests/observer_widget_test.lua
lua tests/observer_panel_test.lua
lua tests/auth_client_test.lua
lua tests/secret_store_test.lua
lua tests/service_wiring_test.lua
lua tests/service_auth_wiring_test.lua
python3 tests/plugin_metadata_test.py
```

Tests use injected HTTP, subprocess, stream, clock and secret-store adapters
and checked-in fixtures. Recovery tests cover idle heartbeats, silent stream
stalls, request watchdogs, late/superseded responses, partial usage and quota
failures, paced retry backoff, supported stream frames and repeated refreshes
with bounded concurrency. External commands declared in `plugin.toml` are
`curl`, `secret-tool` and `xdg-open`; `secret-tool` is optional at runtime.
