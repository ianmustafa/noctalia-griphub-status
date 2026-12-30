# Glossary

Terms used across this repository's plugins and docs.

## Refresh Tick

The scheduled fetch the shell triggers every refresh interval. A tick is skipped,
never queued, while another request is already in flight. A tick that finds a
request outstanding past its watchdog deadline replaces that request.

_Avoid_: poll, timer, update.

## Force Refresh

A fetch that starts immediately and is not subject to the in-flight gate. It
abandons any outstanding request by invalidating it, so the older response is
ignored and cannot overwrite the newer one. Triggered by right-clicking the
widget, and used by a Refresh Tick that encounters an expired request.

Every Force Refresh is therefore also a recovery step, not merely a convenience.

_Avoid_: manual refresh, hard refresh, reload.

## Watchdog Deadline

The maximum age a request may reach before a Refresh Tick treats it as lost. It
is three refresh intervals, with a floor of 30 seconds. The floor exists so that
short intervals do not produce a deadline tight enough to kill healthy slow
responses.

A request at exactly the deadline is still considered in flight.

_Avoid_: timeout, retry limit.

## Placeholder

The `🗘` glyph shown in place of a balance when there is no value to show: no
token configured, a first fetch pending, or a first fetch that failed. It never
represents zero credits.

_Avoid_: empty state, null state, dash.

## Quota Window

The period over which a provider measures an account's usage against a limit.
Providers may call it Rolling, Session, Weekly, Monthly, or Credits. One
account can have several Quota Windows at once.
