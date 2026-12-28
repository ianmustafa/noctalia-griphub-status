# Griphub Status

`ianmustafa/griphub-status` is a community-maintained Noctalia plugin. It is
not official Noctalia, and is not produced, maintained, or endorsed by
Noctalia. This repository does not claim official catalog inclusion. It is
structured for review and submission to `noctalia-dev/community-plugins`.

## Setup

1. Install the plugin from a local checkout or the community-plugin review
   workflow.
2. Open **Noctalia Settings → Plugins → Griphub Status**.
3. Enter your Griphub token in **Griphub token** and save the settings. The
   token is a plain string setting, so a Noctalia configuration export includes
   it; remove it before sharing your config. The `secret` setting flag needs
   plugin API 47 and is not used, to keep the plugin compatible with older
   shells.
4. Place the bar widget wherever you want it. An empty token keeps the widget
   neutral and shows 🗘 instead of a balance; it does not make a request or
   display a fabricated zero balance.

The plugin reads the token only through the Noctalia settings API and sends it
only as an HTTP `Authorization` header. It never puts the token in a URL,
command argument, notification, tooltip, bar text, ordinary file, or plugin
state. No live credential or service is needed for the repository's offline
acceptance tests.

## Settings

- **Refresh interval**: 1 second through 24 hours, default 30 seconds. A
  one-time warning appears when the interval is below 15 seconds because that
  setting increases API traffic. Refresh ticks never overlap an in-flight
  request, and the first fetch runs immediately at startup.
- **Decimal precision**: 0 through 4 decimal places, default 1. Values below
  1,000 use fixed-point notation; larger values use readable K/M/B/T suffixes.
  Hover always retains the exact, un-compacted balance.
- **Glyph**: the bar glyph, default `lightning`.

## Data and states

The widget tries `/api/user-usage` first and falls back to `/v1/credits` only
when the primary contract is unsupported. It remembers the first successful
contract for later refreshes. The request and response contracts are exercised
with local fixtures; Griphub Router and Noctalia are not modified or required
for verification.

Hover and bar output make state explicit:

- `Authentication failed`, `Rate limited`, `Service unavailable`, and
  `Invalid response` identify errors without showing response bodies.
- After a successful fetch, a refresh error retains the last known balance and
  marks it **stale**, including the failure class and last-success timestamp.
  Before the first success, an error remains neutral rather than showing zero.
- A suspended account is shown as **Suspended**, preserves its supplied
  balance, and includes `suspendedUntil` when the API provides one.
- Active positive credit batches appear in hover details, ordered by earliest
  expiry and formatted in local time. Expired, zero, negative, and malformed
  batches are omitted.

## Portal click

Clicking the widget opens the fixed Griphub portal:

`https://griphubrouter.web.id/portal`

The click carries no token, query string, or fragment. The only external
command used for this action is `xdg-open`, declared in `plugin.toml`.

## Force refresh (right-click)

Right-clicking the widget forces a refresh immediately, without waiting for the
next scheduled tick:

- `🗘` is the placeholder glyph meaning "no value to show yet" — an
  unconfigured token, a first fetch still pending, or a first fetch that
  failed. The configured `glyph` is always shown alongside it.
- While a forced refresh is running, the bar appends `🗘` to the current value
  (`⚡32.6🗘`), so the last known balance stays readable while the request is in
  flight.
- The hover shows `Refreshing...` on its own line below the balance, when a
  balance is already known.

A forced refresh abandons any in-flight request: the earlier response is
ignored rather than allowed to overwrite the newer one. It therefore recovers
the widget even when a previous request never completed.

## Recovering after sleep

Some shells stop delivering `update()` ticks, or drop an HTTP callback, after
the machine wakes from sleep. Two mechanisms cover this:

- **Watchdog**: if a request is still outstanding after `3 × refresh interval`,
  with a floor of 30 seconds, the next tick replaces it with a fresh request.
- **Right-click**: always issues a request, even when the request latch is
  stuck, so it is the reliable manual escape hatch.

The watchdog only runs while the shell keeps calling `update()`. If the shell
stops ticking entirely, right-click is the recovery path. A widget-level
suspend/resume hook would be the complete fix, but that requires plugin API 48
and is unavailable on older shells.

## Development and catalog posture

Run the deterministic checks from the `griphub-status/` plugin directory:

```sh
lua tests/widget_controller_test.lua
python3 tests/plugin_metadata_test.py
```

Both suites use injected adapters and checked-in fixtures; they do not contact
Griphub or require credentials. The manifest keeps the required `plugin_api =
24` baseline (compatible with plugin API 43 and later), the
`ianmustafa/griphub-status` identity, and community-maintainer attribution. The package is ready to submit for
community review; inclusion in the official Noctalia catalog has not been
claimed.
