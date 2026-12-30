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
  Source and offline acceptance checks exist, and issue #33 (closed) is the
  acceptance verification record for live checks on Noctalia 5.8.0 /
  9Router 0.6.5 over Tailscale. That record documents both verified behavior
  and limitations, including recovery timings measured from Tailscale
  reconnection or reconstructed from estimates/logs rather than independently
  measured from server reachability. Later post-fix live smoke checks verified
  connected password-update recovery and idle status without global
  `Reconnecting` (see Recorded live checks). The stream liveness and
  reconciliation details below follow the documented 0.6.5 `: ping` heartbeat
  (25 s) and unnamed stats snapshots, named `event: activity` frames, and REST
  usage/quota routes.
- **Noctalia v5.4.0** or newer is required by `plugin_api = 43`. This is the
  target baseline, not a silent raise to API 47/48. Password input uses the
  panel's masked input and the optional keyring uses `secret-tool`, so no API 47
  `secret = true` setting is needed. The service defines `onSuspend()` and
  `onResume()`, but Noctalia only dispatches those service callbacks when the
  manifest declares `plugin_api >= 48` (Noctalia v5.5.0+, with logind/system
  D-Bus). Observer keeps API 43 so v5.4.x remains supported; on API 43 hosts and
  hosts without logind, boot/wake recovery uses the periodic watchdogs and
  wall-clock wake fallback described below. The resume handlers are already
  wired for hosts that deliver them; raising the manifest minimum to API 48 was
  rejected because the one-minute target is feasible at API 43, and this
  incompatibility is stated rather than hidden.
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

A failed remembered-password lookup is reported as `storage_error`
(**Storage unavailable**, not fresh setup) and retried automatically while
Remember password is enabled, with the same bounded 2–20 s paced backoff. This
lets a cold boot recover when the plugin service starts before the desktop
secret service is ready: each failed attempt shows the read warning and keeps
manual sign-in available, and a later successful lookup clears the warning and
signs in with the stored password. A cleanly missing entry remains
`unconfigured` (**Setup needed**). `secret-tool` uses exit code 1 for both a missing entry
and execution errors, so Observer treats exit 1 as a genuine missing entry
only when both stdout and stderr are empty (verified against libsecret
0.21.8.2 and local command/D-Bus failure checks); exit 1 with any diagnostic
output, a D-Bus/bus failure, or a timeout is a storage failure that retries
without exposing stderr. Because Noctalia strips trailing CR/LF from captured
stdout, lookup runs through a static `sh -c` wrapper that hex-frames the raw
`secret-tool` stdout bytes plus a fixed-width exit-status footer; the scope is
passed as a positional argv value and the password never appears in argv or as
plaintext subprocess output. `secret-tool` writes stored bytes verbatim when
stdout is a pipe (no synthetic trailing LF), so Observer consumes every decoded
byte without stripping a trailing LF; multiline and trailing CR/LF secrets are
therefore preserved losslessly. An abnormal environment with no session bus at all
can make libsecret 0.21.8.2 exit 1 without output, which is not distinguishable
from absence from the command result alone. `secret-tool clear` is ambiguous too: exit 1 can mean an already-absent entry
or a locked/unavailable Secret Service, and exit 0 only removes unlocked
matches. Observer therefore confirms absence after either exit 0 or 1 through
a metadata-only `gdbus call --session` to
`org.freedesktop.Secret.Service.SearchItems` for the Observer service/server
attributes, which reports both unlocked and locked item object paths and never
returns secret values. Only a bounded, successful query whose trimmed output
is exactly the empty unlocked-and-locked result `(@ao [], @ao [])` counts as
absence; a present unlocked or locked match, command/D-Bus failure, malformed
output or timeout stays fail-safe and does not infer erase success. No
`secret-tool search --all` output (which can print secret values) is requested
or exposed. A genuine missing lookup entry is not a failure and is not retried. Manual login, configuration changes, logout, explicit credential
rejection, or a pending erase guard supersedes the lookup retry; Observer does
not bypass the guard to reload an old credential.

Fresh setup keeps credentials scoped to the configured server URL. On an
explicit server-address change, Observer tries the current remembered
credentials against the newly configured server first (issue #21), before
consulting any keyring entry belonging to the new server. Only a remembered and
confirmed-saved credential is forwarded; a session-only credential or one whose
save failed is not forwarded. The trial writes no superseded marker or erase
guard for the new server and never erases or overwrites the new server's own
stored entry on failure; failures preserve that entry safely. Transient
connection failures retry the trial with the normal escalating backoff, while a
successful trial remembers the credentials under the new server's own scope
when remembering is enabled. The authorized trial is retained in memory across
transient retries scoped to that same server, and discarded on server switch,
manual login, logout, rejection, success, policy denial or turning remember off.
Turning remember off during a trial also gates same-server reload reuse so the
revoked trial password is never re-sent. If a forwarded credential receives a
403 policy denial, the trial is discarded so the next retry consults the new
server's preserved own keyring entry instead of retrying the old server's
password. An explicit rejection of the forwarded trial stays
correction-required across same-server settings reloads and refreshes: the new
server's keyring entry is preserved even when it has the same value as the
rejected trial, is not auto-resubmitted, and only an explicit manual correction
clears the correction-required state. Starting a forwarded trial binds a unique
active trial UI identity without invalidating the previously committed
credential's write token or queued save before the new trial authenticates.
Only a successful trial commits its identity as the superseding persistence
token; a policy-denied or rejected trial preserves the previously authenticated
credential's queued write and restores its saved state when that write has
completed (including when it completes while the trial is still in flight).
Forwarded rejections skip erasure entirely so they cannot delete that preserved
keyring entry even when the restored saved UI state would otherwise mark the
credential for rejection erasure. An authorized forwarded trial already in
progress is retained across same-server reloads even if an older B save fails
and introduces a keyring guard while the trial is in transport failure; the
guard remains in place for B's stored keyring. A prior save failure suppressed
while the trial was active restores its truthful failure warning on forwarded
rejection or policy denial without resubmitting the failed save or accessing
the keyring. Forwarded policy denial and rejection also recheck durable erase and
superseded markers before restoring any cached committed identity: an active
guard keeps remembered/credentialStored false with a truthful failed warning
and no keyring access. Refreshing after forwarded rejection performs the same
durable guard check before restoring cached saved state: when no durable guard
exists it restores the known prior B saved/remembered state and warnings
without loading the keyring or submitting a credential, while an active durable
guard keeps correction-required with a truthful failure warning and no
load/submit. A
delayed earlier A->B store completion arriving either before or after a newer
C->B trial login result therefore cannot mark the newer trial stored, suppress
its save, or erase the committed C credential on trial failure. Manual
validated replacement supersedes an in-flight automatic login attempt,
including automatic renewals of a password originally entered manually;
request origin is tracked separately from password provenance, survives
same-server settings reloads and auth restarts for pending explicit manual
continuations, and stays automatic for renewals so explicit replacement can
still supersede them using the reserved slot. Delayed callbacks from superseded
automatic attempts are ignored. Login redirects
and discovered addresses are never followed or given credentials. Stored
credentials remain separately scoped: success saves the password under the new
server's own keyring entry when remembering is enabled, and the old server's
entry is left untouched. Without a current remembered
password, only the new server's own stored entry is loaded. Login uses `curl` with `--disable` and
`--globoff` as its first options so the user's default curl configuration
cannot inject redirects/options and URL globbing cannot expand one login URL
into multiple endpoints; both configured and direct login URLs are validated
as a single HTTP(S) authority with optional port/subpath (bracketed IPv6
supported), no username/password, query, fragment or second authority, and no
`-L` redirect following. The JSON password payload is passed through an
owner-only temporary file in the plugin data directory rather than argv. Temporary login files use
uniquely generated per-runtime paths (an instance token plus a counter), never
reusing a filename across runtime reloads or unconfirmed detached processes,
and are tracked before writing so a failed or partial write is still cleaned.
On Linux, Noctalia v5.4.0–v5.8.0 `writeFile` opens with
`O_WRONLY|O_CREAT|O_TRUNC` and is not exclusive, so the service additionally
allocates each path through the supported `runAsync` argv API with
`/bin/sh -c 'umask 077; set -C; : > "$1"'` (shell no-clobber) before writing
the secret; a collision retries a fresh path. AuthClient hosts without that
allocator adapter fall back to unique paths plus `fileExists` and do not claim
an OS-exclusive guarantee. The controller generation is rechecked before
writing the payload and again before launching `curl`, so an allocator or
write that completes after logout or a newer login releases its placeholder
and never starts a stale login or writes a stale secret. Payload TTL starts
when the payload is actually written (not when asynchronous allocation
began), so a slow placeholder cannot make a newly written payload immediately
expire. Files are removed on completion, launch failure, timeout sweep, plugin
exit, or the next login call. A removal failure keeps the
file tracked for retry on later sweeps; if `removeFile` reports false because
the file is already absent, `fileExists` confirms absence and frees the tracking
entry. Aged `.login-*` orphan files (mtime at least 60 s old, exceeding the 20 s
process timeout) are reclaimed through the supported `listDir`/`fileInfo`/
`removeFile` APIs while tracked pending files and recent files are skipped, so
active detached authentication is not disturbed. Hosts without those APIs or
listing permission cannot enumerate old files, and a host or process failure
that stops callbacks and updates before cleanup can still leave an owner-only
file behind. Those limits are stated rather than hidden.

### Session recovery and password changes

Session rejection (for example HTTP 401/403 from an authenticated request) starts
a fresh login with the current remembered password when one is available. If it
is unavailable, Observer asks for a password instead of inventing credentials.
9Router 0.6.5 does not revoke existing session cookies/JWTs when the dashboard
password is rotated, so a connected Observer can keep working on its old
session. In connected password mode, the panel header offers an explicit
**Update sign-in password** control with a masked input. It reuses the normal
fresh-login path without logging out first, replaces the in-memory session
cookie and (when remembering is enabled) saves the replacement under the same
server scope, and leaves Monitor-derived settings untouched. A rejected update
clears the stale stored credential and asks for correction instead of falling
back to the old cookie or password. Server-scope marker digests are cached per
runtime and the service reads the configured base URL without building a data
snapshot. A connected password replacement arms watchdog recovery before guard
persistence and publication, persists its replacement guard before publishing
the `connecting` transition, and publishes that transition once before login
dispatch; silent data stop is opt-in only for transitions that immediately
publish a replacement auth state, while service exit keeps the normal stop
publish that clears active requests and busy state. Same-server configuration
reloads honor an unfinished replacement guard and resume the original attempt
with its 403 policy-denial fallback intact; wake/manual refresh prioritizes an
unfinished replacement even from the unconfigured screen. A replacement
disarms stale timers and commits its new password, credential epoch, unique
attempt identity, recovery watchdog, and ownership state with no function calls
in that commit block, incrementing its generation last before any interruptible
teardown, save-attempt cleanup, guard, or publication work; older pending
replacement records are invalidated at acceptance and ownership is checked
before resuming. Remembered-lookup callbacks also validate credential-epoch
ownership independently of generation, so an interrupted pre-increment commit
cannot be overridden by an old lookup.
Resuming reuses only that attempt's token and awaits any outstanding fallback
erase so its completion is recorded before a 403 fallback decision. Fallback
erase reservations track whether an erase was actually enqueued versus merely
reserved, clearing phantom reservations on recovery, pumping registered idle
queues, rechecking whether a synchronous erase completion already consumed the
login continuation, and executing queued fallback erases normally. Marker
persistence confirms marker presence or retries once after an interrupted
write, only falls back to erasing the old entry when absence is confirmed, and
treats unreadable marker state as fail-closed without destructive erasure;
unreadable marker persistence retries automatically with bounded backoff,
arming the next retry before interruptible guard work while erase-in-flight
waits for its callback. Erase failure or
metadata-confirmation failure marks the old entry outcome unknown so a later
403 cannot restore saved state without confirmed presence, and retains durable
guards across reload and restart. Secret-queue completion persists its result,
callback, and accounting/callback phase before detaching the active item, keeps
the queue registered and active through its callback, and updates pending-erase
accounting together with its phase flag in one call-free block so a loop call
checkpoint cannot double-decrement on retry; accounting, callback, and release
settle idempotently on later ticks and only drain the next item after release,
so an interrupted asynchronous completion resumes without re-dispatching the
physical operation, reentrant operations queue safely, and queue removal only
matches the registered queue identity. A successful fallback-erase completion
persists its pending replacement-login handoff before invoking the callback;
cleanup and login dispatch are replayed from ticks/retries with watchdog
support, and the handoff retires without duplicate dispatch when login is
already active. Draining keeps the item registered/reachable until active
dispatch ownership is recorded, and an interrupted pre-dispatch drain can be
pumped again from recovery without losing the item. Timeout processing scans expired
operations, arms its paced retry before finishing auth operations, and records
timed-out queued cancellations durably until their cancellations demonstrably
settle across ticks; cancellation completion is resumable and publication
happens after cancellation, so a publication/cancellation interrupt cannot
disable automatic recovery or wedge the secret queue; injected aborts during
guard/publication are recovered by updates while keeping the transition within
the host's callback CPU budget. The host may still interrupt between individual
Lua instructions inside pure commit/cleanup blocks; ordering and persisted
obligations make interruption points recoverable rather than claiming
instruction-level atomicity. The initial digest and CLI-token hashing use the
inlined `bit32` SHA-256 path where available.
An HTTP 403 login response is classified separately as a 9Router tunnel/SSO or
password-policy denial rather than a wrong-password rejection; it preserves
the stored/remembered credential without erasing it while showing the policy
reason. A replacement login keeps its pre-login saved/remembered state per
attempt across transient connection or `429` retries and ignores callbacks
from stale generations; on a 403 policy denial that prior state is restored
only when the old stored entry survived any fallback erase and superseded-marker
cleanup is confirmed. If the old entry was already erased or cleanup is
unconfirmed, the old credential is not reported as saved/remembered and the
truthful storage failure/warning persists. Rejected and successful terminal
outcomes clear that fallback, and turning remember off during an attempt
discards it so a later 403 cannot restore remembered/saved fallback state.
Transport failures are treated as connection problems: the
session stays in `connection_error` rather than `authentication_required`, and periodic service
updates retry with short bounded backoff (2 seconds initially, doubling and
capped at 20 seconds). Connected sessions are not retried. A 9Router `429` login
response is treated as rate limiting rather than rejected credentials:
credentials are preserved and the next attempt waits at least the server's
`Retry-After` seconds or HTTP-date (or JSON retry hint when present), bounded to
one hour before normal backoff resumes. That deadline is tracked per server
scope so wake/resume, wall-clock wake fallback and same-server configuration
reloads cannot retry early, while another server is not blocked; a stale `429`
callback arriving after switching servers records the cooldown for its original
dispatch scope without mutating the current server's credentials or UI; a
shorter current `429` never shortens an already longer recorded cooldown. A
late `429` from a curl that was already dispatched before logout or a newer
generation keeps its generic rate-limit metadata (never response bodies,
cookies or credentials), and the controller records that cooldown before
resuming any pending login. The scope deadline is rechecked after asynchronous
temporary-file allocation and again immediately before curl dispatch; if a
cooldown arrived during allocation, the login is deferred without sending and
its temporary payload is released. An overlapping successful login preserves
any still-unexpired cooldown rather than clearing it. A manual replacement accepted during the deadline still replaces the in-memory
credential and guard but waits to be submitted until the deadline, rather than
being lost. A same-server configuration reload reuses the current in-memory
credential when no saved credential can safely be reloaded, including an
unsaved replacement; accepting any explicit replacement writes a non-secret
superseded-credential marker before the login request, including remember-off,
timeout and `429` paths, so the old keyring entry stays blocked across
recreations until a replacement store or erase is confirmed. Replacement login
is gated until that marker is durable or the old stored credential is confirmed
erased; if neither can be confirmed, a truthful persistent storage error is
shown and the replacement is not submitted. Guard settlement uses per-scope
tokens: a stale fallback erase cannot clear a newer replacement's guard and a
queued stale store is skipped. Durable erase/superseded markers are rechecked
at the actual lookup dispatch, and in-memory guards survive pending erases,
CLI/password mode switches and reloads until a matching marker/erase/store
resolution clears them; a stale erase failure cannot clear or bypass a newer
guard. A successful store for its latest replacement
scope settles that scope's guard even after switching to another server,
without updating the current server's UI; a late store after remember is turned
off or auth mode changes also settles only the scope guard and never updates
current UI state. If the user returns to a server whose guarded save is still
pending, the guard-blocked lookup resumes automatically after that pending
store succeeds and marker cleanup is confirmed, including when returning from
another server with remembered credentials: the guard defers the trial and the
successful B store still restores B's own lookup/login. Save attempts are tracked independently from warning/display
status and scoped to the replacement token: a same-server reload with an
existing erase warning still attempts to save a successful replacement login,
a prior credential's failed save is not conflated with a newer replacement, and
a genuinely pending or failed save for the same credential is not duplicated.
If the keyring write succeeds but erase/superseded marker removal cannot be
confirmed, the credential is not reported as stored or remembered and the
failed warning persists; renewal or a same-server reload preserves that pending
cleanup state, retries marker cleanup without rewriting the password, and
reports saved only after marker absence is confirmed. Durable erase/superseded
markers are rechecked at actual lookup dispatch, and policy-denial restoration
clears them only when absence is confirmed and restores the prior stored state
only then; otherwise the guard and truthful failure warning remain.

An explicitly rejected password stops automatic submission and leaves the panel
prompting for correction. Entering a replacement password starts a fresh login
and replaces any previous in-memory or remembered credential; an old cookie or
password is never used as a fallback after rejection. A successful replacement
is saved under the same server scope when remembering is enabled, and the old
stored entry is cleared if the replacement is rejected. A failed substitution
of the password still leaves the connection usable for the current run and
keeps its storage warning visible after session renewal.

### Boot, wake and stalled-work recovery

Observer treats boot, wake and network interruption as normal connection
conditions rather than requiring a Noctalia restart or manual refresh:

- **Boot and delayed connectivity.** The service starts immediately without
  waiting for Tailscale, DNS or 9Router. A remembered-password login or CLI
  probe that cannot reach the server stays in `connection_error` (never
  `authentication_required`) and retries with 2 s backoff, doubling to 20 s.
  A remembered-password lookup that races a not-yet-ready desktop secret store
  stays in `storage_error` (never `unconfigured`/Setup needed) with the same
  paced retry. Once connectivity or the secret store returns, the same retry
  establishes the session, stream, usage and quotas automatically.
- **Resume callback where delivered.** The service defines `onSuspend()` and
  `onResume()`. When a host delivers `onResume()`, disconnected or connecting
  auth work retries immediately instead of waiting for its backoff deadline,
  and a connected session stops the old stream and starts fresh stream, usage
  and quota checks. It does not assume the network is ready on resume; failed
  checks enter the normal paced retry path.
- **No-resume fallback.** On API 43 hosts and hosts without logind, `update()`
  also compares wall-clock time between ticks. A gap over 80 s is treated as a
  wake fallback: connection errors and stuck connection attempts retry
  immediately, and for a connected session a stream with no recent line is
  replaced immediately while usage/quota checks are made due and retry backoff
  is reset for non-running cycles. A stream that delivered a line in the last
  5 s is left alone. Shorter sleeps and ordinary network interruptions are
  handled by the periodic watchdogs and retry timers below, which work without
  any lifecycle callback. Wall-clock changes such as an NTP adjustment can
  trigger the same bounded checks harmlessly; a buffering proxy that withholds
  heartbeats is still covered by conservative stream replacement.
- **Idle heartbeats are healthy.** Every received stream line, including the
  9Router `: ping` comment and blank SSE frame separators, resets the line
  liveness clock before a stream callback is dispatched. Stream `onLine` and
  `onClose` enforce the same line/snapshot deadlines before processing their
  payload: a callback arriving after 35 s but before the update tick cannot
  revive a stalled stream with a late snapshot or notify stale 401 session
  loss; it is handled as a deadline failure and retried. Healthy heartbeats
  within the deadline keep a confirmed idle stream alive. An idle stream that
  only receives heartbeats stays connected and is never treated as failed just
  because no request activity occurred.
- **Silent streams are replaced.** A stream that receives no line for 35 s
  after its last line (still above the 25 s heartbeat with 10 s slack; healthy
  heartbeats at 25 s keep an idle stream alive), or does not receive its first
  line within 35 s, or does not deliver a valid
  `activeRequests`-bearing activity snapshot within 35 s of stream start, is
  stopped and replaced with bounded reconnect backoff (2 s, doubling to 20 s,
  reset by a received line). The snapshot deadline is independent of line
  liveness: heartbeats or named provider frames keep a stream alive but do not
  extend it, so a heartbeat-only replacement cannot remain indefinitely masked.
  Once a valid activity snapshot has arrived, the snapshot deadline no longer
  applies and idle heartbeats keep that stream healthy. A stream that never
  delivers its first line resets a previously escalated backoff before the
  reconnect delay. Even when a capped 20 s reconnect wait was scheduled just
  before connectivity returned, the 35 s first-line/snapshot deadline plus one
  1 s update tick plus the initial 2 s retry reaches the replacement stream at
  58 s (20 + 35 + 1 + 2 = 58 s). That arithmetic covers stream deadlines and
  reconnect scheduling only; the replacement snapshot or HTTP response still
  takes response time after that. With 2 s simulated HTTP and snapshot latency,
  the lifecycle regression observes activity, usage and quotas all fresh at the
  60 s one-minute boundary, so slower server, network, proxy or lifecycle
  latency can exceed one minute; configure `proxy_buffering off` and treat slow
  external responses as an external limitation rather than a guarantee. The
  35 s deadline still leaves 10 s beyond the 25 s heartbeat interval for a
  first line. This is also the conservative fallback when a server
  or proxy provides no usable heartbeat evidence. If stream support is
  unavailable, Observer reports reconnecting and keeps using periodic REST
  polls.
- **Requests have watchdogs and real concurrency bounds.** Usage and quota HTTP
  requests are abandoned logically after 35 s without a callback. Immediate
  transport failures retry with the same 2–20 s paced backoff, while a request
  actually abandoned by the 35 s watchdog resets that kind's retry delay to the
  initial 2 s because the watchdog already paced the attempt, avoiding a capped
  backoff stacked on top of the timeout. Usage periods run sequentially, while
  active quota accounts are fetched with bounded parallelism of 4 (within the
  existing physical cap of 6) so 12 accounts with 2 s latency still finish
  inside the one-minute target; generation checks ignore stale callbacks and
  partial/transport failures preserve successful accounts and last-known stale
  values. Queued HTTP work is strictly first-in/first-out, so quota
  replenishment cannot jump ahead of a queued usage request, and usage
  activity sequence/epoch capture occurs when the request actually dispatches
  rather than when it was enqueued behind a saturated pool. A transport
  failure cancels quota requests that are queued but not yet started so their
  callbacks cannot dispatch later. Quota account requests are expired
  individually on their own 35 s deadline: an older timed-out request is marked
  stale when prior data exists (unavailable otherwise) while a newer in-flight
  healthy account request continues and can still finish fresh; the partial
  snapshot retries with normal backoff and late expired callbacks are ignored.
  Queued-but-never-started quota accounts also carry a bounded queue wait
  deadline; when all six physical slots stay blocked, their queued entries
  expire without touching blocked slots and any completed partial results still
  publish. The queue deadline is also checked immediately before dispatch when
  a physical slot opens, so an expired queued account is rejected without
  starting and remaining queued accounts for that cycle are cancelled. If an
  older queued account expires during a synchronous submission pump, the
  dispatch predicate rejects work after the cycle aborts and the just-submitted
  account is safely settled so the cycle finalizes and retries instead of
  leaking in-flight state. A queued usage stats request has the same bounded 35 s queue wait as quota
  work: expiry on update or before dispatch when a physical slot opens rejects
  the stale usage request without touching occupied physical slots and
  schedules a timeout retry. A completion callback that arrives after its own
  35 s deadline but before the next update tick is rejected as timed out and
  its physical slot is released by the callback path. A usage stats callback that arrives after its own 35 s deadline but before
  the update watchdog tick is likewise rejected as a timeout before processing
  its status: a late success cannot commit fresh totals and a late 401/403
  cannot trigger stale session loss, and the timed-out cycle retries with the
  initial delay. Expired physical requests remain counted until the host
  callback releases their slot, preserving the concurrency cap. The provider
  list request has the same 35 s queue-wait and post-dispatch deadline checks:
  expiry fails the quota cycle without dispatching an expired queued provider
  request or launching account requests from a late provider response. At most 6 real data HTTP requests may
  be outstanding at once across sessions and generations. Superseded callbacks
  are ignored by generation invalidation, and their physical slots stay
  occupied until the host request callback arrives (or dispatch is rejected);
  the watchdog does not free them early. `noctalia.http()` only returns a
  boolean and exposes no cancellation handle or per-request timeout option
  (`noctalia.httpStream()` is the only API with `stop()`). Noctalia's own
  native HTTP client applies a 30 s total / 10 s connect libcurl timeout in the
  reviewed v5.4.0–v5.8.0 sources, which normally releases a stalled physical
  request before the 35 s watchdog, but that timeout is an implementation
  detail rather than a documented plugin API guarantee. If a host adapter never
  calls back, the remaining slots stay occupied and newer HTTP work waits
  rather than exceeding the physical concurrency cap; that is a stated
  limitation, not silently bypassed. Automatic auth operations (password
  login, CLI-token probe and remembered-password lookup) are capped at 2 real
  operations with the latest refresh queued, so repeated refreshes or wakes
  cannot accumulate ignored login processes. One additional slot, reserved for
  an explicit password login entered by the user (and retries or renewals of
  that manual credential), is allowed only when the two normal slots are
  occupied and no login operation is active or already using the reserved
  slot; total real auth operations never exceed 3. The reserved slot is not
  available to remembered-password logins, probes, or concurrent refresh
  replacements. Replacing a stream always stops the previous handle first,
  leaving at most one active stream. A manual Refresh restarts stuck stream,
  usage, quota or auth work immediately without exceeding these caps.
- **Supported 0.6.5 frames are reconciled.** Unnamed `data:` frames overlay only
  live `activeRequests`/`recentRequests` fields; stream all-period totals never
  overwrite period REST totals. `event: activity` provider arrays are parsed
  separately; named activity events also clear stale active-request rows for
  known providers no longer listed, while conservatively preserving
  unknown/blank-provider rows because 0.6.5 `getActiveProviders()` omits falsy
  providers. Comments/blank separators are liveness only, and unknown named
  events are ignored. Usage totals/models and provider quotas are refreshed
  independently by REST polling, so one failing kind does not hide or stale the
  others. REST stats snapshots also reconcile live activity even after the
  stream has delivered a snapshot, clearing a dropped stream completion event
  and stale busy state; full snapshot sequence numbers captured at each
  individual REST request dispatch prevent an older REST response from
  overwriting a newer stream full snapshot, while named provider events use a
  separate provider ordering sequence. When a named provider event arrives
  after a REST request was dispatched, REST active details are applied only for
  providers still listed that also appeared in every named snapshot since
  dispatch (retaining valid remaining-model details); known providers no longer
  listed are not resurrected, and a provider removed and re-added since dispatch
  is excluded even if it was previously unknown to observer state so a finished
  old model cannot come back from the ambiguous response. The ambiguous older
  recent-feed view is conservatively discarded and a fresh REST reconciliation
  refresh is scheduled, coalesced into at most one pending reconciliation. Its
  polling-interval cooldown starts only when that forced cycle's first usage
  request is actually accepted by the HTTP adapter (onAccepted), not merely at
  onStart or fetchStats invocation; a rejected start preserves the pending
  reconciliation intent and consumes no cooldown, and any synchronous callback
  is buffered until acceptance notifications finish so completion observes the
  correct state. The cycle-local flag is consumed exactly once on that first
  accepted dispatch, so if the first period exceeds the cooldown any newly
  scheduled ambiguity stays pending for the follow-up cycle instead of being
  consumed by later periods of the same cycle. If the queued request expires
  before dispatch the pending reconciliation intent is retained for
  retry/coalescing. This keeps saturated-slot delays and named-event storms
  from launching back-to-back five-period stats cycles; a stream outage advances
  an activity epoch so a pre-outage REST callback can still apply usage totals
  but cannot restore stale activity.
  The first confirmed replacement stream snapshot after an outage re-primes the
  recent-request baseline so a historical completion does not create a false
  busy hold, while a non-empty active request list still marks the bar busy.
  After priming, a busy hold is triggered by a newly seen recent completion
  entry (tracked as a multiset across the bounded supported 20-entry server
  feed, separate from the 15 displayed rows), not merely a changed first row,
  so same-millisecond historical row reordering across the display cutoff does
  not create false busy. A strictly older unseen row can be either historical
  reordering/window shifting or a genuine completion published late; because
  the feed alone cannot distinguish those cases, Observer conservatively avoids
  a false busy hold even in an unsaturated feed while still displaying the row
  and recording it in seen coverage so repeats remain quiet. Same-millisecond
  new rows in an unsaturated feed still count as completions. When the 20-row window is saturated, a
  same-timestamp unseen row can also be a historical window shift between
  0.6.5 full-stats and lightweight snapshot orderings; detection is
  conservative in that ambiguity and only treats strictly newer timestamps as
  unambiguous completions. Once a saturated history has been observed, the
  timestamp guard remains in force through short 19-row windows so a
  20-to-19-to-20 same-history sequence stays quiet. A detected stream outage forces usage and quota refreshes even
  with a long
  refresh interval, once per outage episode; if an outage coincides with an
  active usage or quota cycle, one follow-up per kind is queued and its due time
  is preserved through completion. A scheduled poll that comes due during an
  active usage or quota cycle waits instead of superseding that cycle.
- **Freshness is per kind.** Published state carries
  `activity_freshness`, `usage_freshness` and `quotas_freshness` (`fresh`,
  `stale`, or `unavailable`), per-kind reasons and last-success times
  (`activity_updated_at`, `usage_updated_at`, `quota_fetched_at` /
  `quotas_updated_at`), per-period `period_freshness`/`period_updated_at`, a
  global `reconnecting` flag and an `activity_reconnecting` stream flag.
  Failed refreshes preserve last-known values marked stale; never-fetched
  values stay unavailable rather than becoming zero, and a failed quota or
  partially failed usage cycle does not advance the displayed aggregate
  last-successful-update time. Quota availability is derived from actual values
  in the currently retained account rows, not from a historical display
  timestamp: provider-list failures after all-new accounts never fetched keep
  quotas unavailable (not stale), and a removed account's old
  `quota_fetched_at` is preserved separately for display without flipping new
  never-fetched accounts to stale. Availability follows actual retained period
  data, so a partial first usage cycle with at least one valid period is stale
  (not unavailable) while its aggregate success time can remain unset. Stream
  failure or
  reconnection masks live activity and stale active requests are cleared so the
  bar never appears busy on stale activity. Usage/quota retries alone keep a
  healthy stream's live activity visible while still reporting stale usage and
  quota data. The panel and tooltips show stale/reconnecting details and
  reasons; stale quota accounts keep their last-known values marked stale.
- **Unsupported quota accounts stay local to the account.** Verified against
  9Router v0.6.5 source, `/api/usage/<connectionId>` answers HTTP 200
  `{ message: "Usage not available for this connection" }` for ineligible
  connection auth types, `{ message: "Usage API not implemented for <provider>" }`
  when the provider has no usage handler, and the exact ChatGPT
  `OpenAI exposes no quota API for Sign in with ChatGPT...` message for that
  provider. Observer classifies only those known static unsupported messages
  (and keeps transient or unrecognized provider messages as failures that mark
  stale and retry). The MiniMax Code provider reuses `Usage API not implemented
  for minimax-code` / `minimax-code-global` when its desktop broker lease is
  temporarily unavailable, so those providers and messages are deliberately
  treated as retriable failures preserving last-known quota values rather than
  as known unsupported. 9Router 0.6.5 can also return HTTP 200 with a valid
  Credits balance plus a nested `M Plan windows` row carrying an upstream error
  `message`; for MiniMax Code providers Observer detects that nested error row,
  preserves the previous rows as stale, and retries instead of committing the
  error row. Top-level transient/error quota messages are classified before
  accepting a quotas table, so 9Router OpenRouter HTTP 200 responses shaped as
  `quotas: {}` plus a transient top-level `message` preserve stale rows and
  retry rather than reporting fresh empty quotas; the exact Antigravity 403
  message (`Antigravity quota API access forbidden. Chat may still work.`) is
  likewise classified as a transient failure preserving stale rows and retrying;
  genuinely empty success responses without an error message can still be
  fresh. 9Router 0.6.5 can also report a Codex upstream 401 as HTTP 200
  `{ message: "Codex connected. Usage API temporarily unavailable (401)." }`
  (a forced OAuth refresh attempt may still be failing transiently). Observer
  keeps that response account-local and retriable: a previously fetched
  account preserves its last-known rows and timestamp marked stale while a
  never-fetched account remains unavailable, the quota snapshot is stale or
  unavailable and retries use paced backoff, but this account-local retry does
  not set global reconnecting while activity, usage and other quotas remain
  healthy; a later successful poll restores fresh quota values. Other status
  codes in that message (for example 503) keep ordinary failure behavior and
  global reconnecting. Unsupported
  connections stay listed as unavailable without marking the quota snapshot
  stale, recording a failure reason or entering reconnecting backoff;
  supported accounts in the same cycle stay fresh. The
  panel's stale-usage detail uses `usage_updated_at`, falling back only to the
  selected period's update time for the visible view (the Models tab uses its
  own selected period), never activity `last_fetch_at`.

These timing defaults are internal and are not user settings. They are chosen
for the 9Router 0.6.5 25 s heartbeat and the one-minute fresh-status target after
9Router is reachable with valid authentication:

- Auth and logical request retry waits cap at 20 s; login `curl` is bounded at
  15 s (20 s subprocess timeout) and the plugin cycle watchdog is 35 s, so the
  bounded callback-loss path including one 1 s update tick is 35 + 1 + 20 =
  56 s, under one minute. Normal reachable responses finish much sooner. This
  assumes the host eventually delivers a callback (the reviewed native client's
  30 s transport timeout normally does); a host that never completes or calls
  back an HTTP request cannot be cancelled or timed out by the plugin and will
  block queued HTTP work once the six physical slots are occupied.
- Request-watchdog abandonment already waited 35 s, so timeout retry resets to
  the initial 2 s delay rather than stacking a capped 20 s backoff. The
  controlled nonzero-latency all-kind regression covers a stalled usage period
  across reachability followed by five sequential 2 s period responses plus
  delayed activity snapshot and quota-provider responses: 35 s watchdog + 1 s
  update tick + 2 s timeout retry + 5 x 2 s stats latency = 48 s, inside one
  minute. Slower external response latency can still exceed one minute; that is
  an external condition rather than a tightened guarantee.
- Silent-stream liveness is 35 s plus the initial 2 s reconnect delay = 37 s
  from the last line, or at most 38 s including the 1 s update tick; this leaves
  room for sequential nonzero-latency usage and bounded-parallel quota requests
  (including a 12-account, 2 s-latency regression where all three kinds become
  fresh within one minute) while 25 s heartbeats keep idle streams alive.
  Reconnect waits cap at 20 s after repeated failures.
- The stream-start and initial-valid-snapshot deadlines are both 35 s, still
  above the 25 s heartbeat interval with 10 s slack. Either deadline works with
  a capped 20 s reconnect wait, the 1 s update tick and the initial 2 s retry
  (heartbeats reset reconnect backoff without extending the snapshot deadline)
  to start the replacement stream at 20 + 35 + 1 + 2 = 58 s. That budget does
  not include response latency for the replacement line/snapshot or HTTP data:
  in the controlled all-kind regression with 2 s simulated HTTP and snapshot
  latency, activity, usage and quotas become fresh at the 60 s one-minute
  boundary. A slow server, buffering reverse proxy, rate limiting or slower
  external response latency can prevent any line or snapshot from arriving on
  every attempt or exceed one minute; configure `proxy_buffering off` and treat
  that as an external limitation rather than weakening the deadlines or
  claiming a guarantee for abnormal external conditions.
- Automated controlled-clock checks assert fresh status within 60 s of
  reachability for delayed boot connectivity, sustained outage retry, silent
  stream replacement (including a healthy server with nonzero latency and 12
  quota accounts where activity, usage and quotas must all become fresh),
  a silent initial stream start and a silent stream after a capped reconnect
  wait scheduled just before reachability (including a nonzero 2 s
  HTTP/snapshot-latency scenario where all three kinds become fresh at the
  60 s boundary), a request-watchdog stall with nonzero 2 s HTTP/snapshot
  latency (all three kinds fresh after reachability including delayed activity
  and quota responses), and cover wake recovery with `onResume()` and with no
  resume callback at all. They account for the 1 s update tick in the watchdog and
  deadline budgets and also assert the physical HTTP concurrency cap while
  watchdogs and repeated refreshes run.

### Recorded live checks

Issue #33 (closed) is the acceptance verification record for live checks on a
VPS over Tailscale with Noctalia 5.8.0 and 9Router 0.6.5. It documents both
verified behavior and limitations: timings were measured from Tailscale
reconnection or reconstructed from estimates/logs rather than from an
independently verified server-reachability timestamp, and the injected 401,
password-rotation, cold-boot and suspend/resume caveats below remain
limitations of those specific runs. Later post-fix live smoke checks are
recorded after the #33 runs.

- **Suspend/resume.** After Tailscale/9Router reconnection and resuming a
  session, the bar, Activity and Models behaved correctly; request
  start/finish/model updates were observed within about 1 s once activity was
  flowing. That is event propagation latency, not the time from network
  reachability to recovery. Recovery timing against the one-minute target was
  not measured in this run, and no claim is made about quota/usage freshness
  or accuracy after interruption.
- **Tailscale disconnect/reconnect.** After the outage-indicator/activity
  recovery fixes, a connection outage showed `Reconnecting…`. Once Tailscale
  reconnected, active models returned about 10 s later, and a follow-up
  confirmed usage and quotas were current, with no manual refresh or Noctalia
  restart. An earlier test had a last-model outage-indicator issue; the retest
  covered that fix. The ~10 s was measured from Tailscale reconnection, not
  independently verified server reachability; the #33 record notes that
  limitation.
- **Password rotation.** After rotating the dashboard password, the existing
  Observer session stayed connected until the Observer service was
  hot-reloaded for a fix. After the hot reload, Observer displayed
  `Login needed`; entering the new password brought it back up. A Noctalia
  restart was not reported, and the existing session staying connected until hot
  reload does not demonstrate automatic session rejection. Session storage
  persistence and usage/quotas/warnings were not verified in that run;
  password rotation and session recovery were recorded there as not fully
  verified.
- **Cold boot.** After a reboot, Observer connected automatically without
  manual refresh or an additional Noctalia restart, and usage and quotas
  became current after recovery; the last active model was observed in the
  UI. The user's approximate estimate was ~20 s, while sanitized logs showed
  secret-service readiness ~25 s after Observer startup and a successful
  login around ~30 s. These are reconstructed approximate timings, not a
  measured server-reachability-to-freshness recovery time. The status-wording
  fix `f85d677` was hot-reloaded after this boot, so live boot behavior of the
  updated label has not been retested.
- **Automatic session recovery after HTTP 401 (injected test).** With user
  approval, a temporary Observer-only test hook in a patched build corrupted
  the in-memory session to simulate an expired session; the hook was removed
  afterward and the restored offline tests pass. This was not natural password
  expiry or server-side session revocation. On the next normal scheduled
  request, a genuine HTTP 401 was received; Observer automatically logged in
  with the remembered credential and returned connected with fresh activity,
  usage and quotas, without manual refresh, Noctalia restart or password
  entry. Reported timings were ~0.38 s from 401 to fresh data, ~3.1 s for the
  full quota/data cycle, and ~14.8 s from hook injection to fresh data
  (including waiting for the scheduled poll). These timings reflect this
  injected failure path, not natural expiry or server revocation; the ~14.8 s
  includes scheduled-poll wait rather than pure recovery, and does not by
  itself establish measured server-reachability-to-recovery timing.
- **Connected password update (post-fix smoke check).** An earlier connected
  update after a server-side password rotation stopped the old data session
  but left statuses stuck `Stale`: the replacement callback exceeded
  Noctalia's CPU budget before it could start the new login, and manual refresh
  did not recover it. After the callback-budget and interruption fixes, a
  connected **Update sign-in password** retry using the current valid password
  (no second server-side rotation) completed. Both bar and panel briefly showed
  `Stale` (~400 ms, user-observed and not logged) while the old data session
  was replaced, then all statuses updated normally; logs showed no new Observer
  or CPU-budget errors. This run verifies connected replacement with the
  current valid password, not natural rejection of a live session after
  server-side rotation.
- **Idle status and single-account quota failure (post-fix smoke check).**
  After the password-update retry, the bar later showed stuck `Reconnecting`
  even after manual refresh, and the user reported it happened only while
  idle. The activity stream was healthy; one Codex account's quota endpoint
  returned 9Router 0.6.5's HTTP 200
  `{ message: "Codex connected. Usage API temporarily unavailable (401)." }`
  and Observer treated that single-account failure as a global reconnecting
  condition. It appeared mainly while idle because active activity takes
  priority on the bar. The fix keeps this response account-local and
  retriable: previously fetched rows remain last-known and stale, a
  never-fetched account remains unavailable, and that account retries with
  paced backoff without setting global `Reconnecting` while activity, usage
  and other quota accounts remain healthy. After hot reload the user confirmed
  the bar no longer showed `Reconnecting` while idle. The reload cleared
  in-memory quota history, so the affected account showed unavailable and
  retries; the response does not establish that server-side reauthorization is
  required.

## Authentication modes

### Dashboard password

Recommended for a remote 9Router server (for example a VPS reached over
Tailscale). Observer reads the server status from:

- `unconfigured`: no usable server/password setup yet (or missing CLI files).
- `connecting`: a login, remembered-password lookup or connection probe is in
  progress.
- `connection_error`: the server could not be reached or returned a transport
  or server error. This is distinct from rejected credentials.
- `storage_error`: the remembered-password lookup could not complete against
  the system secret store (for example while the store is still starting after
  a cold boot) and an automatic retry is scheduled. Manual password sign-in and
  Retry remain available, and a cleanly missing entry still uses `unconfigured`.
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
  and the last/active model (shortened after the provider prefix) while stream
  activity is fresh. A usage or quota retry alone does not hide a live stream's
  active model. During a stream reconnect, stale activity or an unavailable
  activity state the bar replaces the model text with a compact
  **Reconnecting…**, **Stale** or **Unavailable** indicator; an idle pill also
  shows the compact global outage label. The last model remains in the tooltip
  and panel. Right-click opens the 9Router dashboard, middle-click requests a
  refresh, and left-click toggles the panel. Turning off **Show model name in
  bar** keeps the glyph-only pill with the full tooltip. **Popup size** offers
  **Roomy** (480 × 600, default) and **Compact** (420 × 420). Enable **Close on
  outside click** to dismiss the popup by clicking elsewhere (off by default).
- **Panel tabs**: **Activity** has the live hero status, Overview totals with a
  `today`, `24h`, `7d`, `30d`, `60d` period selector, active in-flight requests,
  and recent requests. **Models**
  shows per-period model usage with tokens, requests, cost and last-used time.
  **Quota Tracker** shows active provider connections in dashboard order with
  Antigravity aggregation, progress bars, remaining percentages, used/total
  detail, reset countdowns, unlimited quotas and a provider filter when more
  than one provider is connected. Each account shows its shortest quota windows
  first. All tabs share a fixed footer with the last update time on the left and
  the 9Router URL as plain text on the right. **Open dashboard** and **Log out**
  are icon buttons in the header. Refresh is beside the tabs.
- **IPC**: `panel-toggle ianmustafa/9router-observer:panel` toggles the panel.
  `noctalia msg plugin ianmustafa/9router-observer:panel all set-tab models`
  (also `activity`, `quotas`, `next-tab`, `prev-tab`) switches tabs. In both
  commands, use the panel entry that matches your settings:

  | Popup size | Outside-click dismissal off | Outside-click dismissal on |
  | --- | --- | --- |
  | Roomy | `:panel` | `:dismissible-panel` |
  | Compact | `:compact-panel` | `:compact-dismissible-panel` |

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
  parsed separately rather than overwriting stats. Stream lines including
  heartbeats and named activity provider frames maintain liveness and reset
  retry backoff, but after a stream failure activity masking clears only when
  the replacement stream delivers a valid unnamed snapshot containing an
  `activeRequests` list. Validation uses Luau length/`next` semantics for the
  JSON decoder's plain tables and is bounded to the retained prefix
  (`MAX_ACTIVE`/`MAX_RECENT`), so normal 9Router snapshots larger than the UI
  caps are accepted and truncated without scanning oversized tails. Non-empty
  object-shaped values are rejected. Empty `[]` and `{}` both decode to the
  same empty plain Lua table, so an empty `activeRequests` is accepted as an
  empty list. A partial `recentRequests`-only snapshot cannot confirm live
  activity; it clears stale active requests and busy holds, publishes those
  changes, and keeps masking. An unconfirmed partial or malformed snapshot
  received after a previously healthy stream marks activity stale and restarts
  the bounded valid-snapshot deadline until a confirmed `activeRequests`
  snapshot arrives. REST fallback alone cannot unmask a recovering stream.
  While masked, the bar tooltip and panel hero use the genuine `last_model`
  field rather than a masked REST-fallback active model exposed as
  `display_model`. During a stream outage the bar shows its compact reconnecting
  or stale indicator and active requests are masked. Usage/quota retries with a
  healthy stream keep current activity visible while stale data is labelled,
  and the panel shows the global reconnecting details and failure reasons.

## States and privacy

The widget and panel distinguish unconfigured, connecting, connected,
connection problem, storage-unavailable and login-needed states. Failure details stay in the panel
and tooltip; the bar stays compact. No password, cookie or CLI token is
included in rendered UI, published plugin state, logs, tests or diagnostics.
Observer does not persist the login cookie; a remembered password is optional
and lives only in the system secret store outside Monitor's keyring entries.
The panel clears and rekeys the visible password/update draft on any configured
`base_url` change, including disconnected setup states, on auth-mode changes,
and on every draft reset. Because Noctalia API 43 dispatches queued callbacks
by node path against the latest render, the input, submit button and form
container node keys are all rekeyed together and old closures carry a form
token; a delayed A-form input/submit event therefore cannot resolve to the
latest render, populate a B draft, or submit one server's draft to another. A
draft also records the server it belongs to, preventing an A password from
being bound to B. Input `onSubmit` uses the actual API 43 snapshot payload
after validating the form token and server binding, rather than relying only on
the cached `onChange` value, so pressing Enter submits the current input value
and stale queued payloads are rejected before changing the draft. The password entered in the
panel is not placed in `noctalia.state`: entries
exchange only plain JSON state, so the panel instead writes it to a unique
owner-only handoff file (`.login-handoff-*`) in Noctalia's mode-0700
`pluginDataDir` (new files mode 0600) and sends only filename/issued/expiry
metadata with a 15-second TTL. The file content is the panel-shown target
server URL, a newline, then the password. The service validates the
filename/TTL, reads and deletes the file once (failing closed if deletion is
not confirmed), requires the bound server to equal the controller's active
base URL, and discards mismatches from stale server-switch races without
logging the address or accepting a legacy `password` field from shared state. Stale handoff files
are swept after 60 seconds on service update/panel open and all pending
handoff files are removed on service exit. Limits are stated rather than
hidden: Noctalia exposes no encrypted/direct panel-to-service IPC beyond the
plain per-plugin memory state channel and files, so same-user processes (or
root) and plugin runtime memory can still observe secrets; if both panel and
service stop before consumption/cleanup, an owner-only file can remain until a
later cleanup or manual/OS removal. Logging out clears the in-memory session
and the remembered password for the configured server when present. Secret-store operations, including
remembered-password loads, are serialized per server scope, so an asynchronous
logout or rejection erase completes before a later credential save or same-scope
remembered-password lookup, and a pending save cannot land after logout. A
rejected replacement whose stored-credential erase fails shows the generic
storage warning. Failed erasure records a per-server-scope guard that blocks
automatic loading of the old saved password and keeps that warning visible
across reloads, generation changes and switch-back until a later erase succeeds
or an explicit replacement credential is saved. Before attempting an erase,
Observer writes a non-secret tombstone (`1`) to an owner-only file in the
plugin data directory named from the SHA-256 hash of the server scope, using
Noctalia's `pluginDataDir`/`writeFile`/`readFile`/`fileExists`/`removeFile`
APIs (reviewed v5.4.0 and v5.8.0: owner-only data directory, `writeFile`
creates mode `0600`). The host's `readFile` returns nil with the same
`cannot open file` message for a missing file, an unreadable file, or another
open error, so it cannot distinguish absence alone; Observer confirms absence
only when `readFile` opened successfully with a nil result and
`fileExists(path)` is false, while a present/unreadable result or an unavailable
or failing `fileExists` is treated as an unreadable barrier and fails closed.
A restart checks that tombstone and stays fail-closed if an erase was
interrupted or failed. Successful erase or replacement store removes the
tombstone and only clears the guard after confirmed absence; if removal fails
or cannot be verified the tombstone remains conservatively fail-closed. If the
host filesystem refuses the tombstone write or the plugin data directory is
unavailable, Observer still keeps the in-memory guard and attempts the erase,
but a fail-closed guarantee across recreation is impossible without a persisted
marker; that limitation is stated rather than hidden. The host's `fileExists`
also collapses stat errors into false, so an unsearchable parent directory that
makes both `readFile` and `fileExists` look absent remains a host API limitation
rather than a claimed guarantee.
A failed replacement save preserves and combines the outstanding erase warning
with the generic save warning until an erase or replacement store succeeds. A
separate non-secret superseded-credential marker (`1` under `.superseded-` plus
the hashed server scope) is written as soon as an explicit replacement is
accepted, before its login request, including remember-off, timeout and `429`
outcomes; while present, unreadable, or unavailable, automatic loading of the
old keyring entry stays blocked across recreation until a replacement store or
an erase is confirmed, with the same fail-closed marker and persistence
limitations as the erase tombstone. If marker persistence fails, Observer
immediately attempts to confirm the old stored credential gone by erasing it;
replacement login is gated until that erase or the marker is confirmed, and if
neither can be confirmed it keeps the in-memory guard, reports a truthful
persistent storage error, retries marker persistence on reload if the
filesystem recovers, and otherwise a hard restart without either persisted
guard or successful erase remains a host-storage limitation rather than a
silent pass. Erase callbacks and queued stores carry per-scope tokens so stale
settlement cannot clear a newer guard or run an older credential store.
Queued remembered-password lookups are dropped when a generation change
invalidates them. Pending (non-active) mutations are coalesced to at most one
erase followed by the newest store for that scope, preserving final ordering
while clearing superseded plaintext passwords and skipped callbacks; a
replacement store queued with the same fallback-erase scope token is preserved
after that erase instead of being dropped. Turning Remember password off or
changing auth mode invalidates queued stores that have not yet been dispatched,
so they cannot save a password after the user disabled remembering; an
already-running store still settles only its scope guard without mutating the
current UI. If the host never delivers a callback for an active mutation, later
operations for that scope wait rather than racing.

Noctalia v5.4.0–v5.8.0 `noctalia.runAsync(argv, callback, timeoutMs)` clamps
timeouts to 50 ms–60 s, runs the command on a detached worker thread, and on
timeout sends `SIGTERM` then `SIGKILL` to the child process group before
delivering a `timedOut` result (`src/scripting/luau_host.cpp` and the process
runner). The plugin API returns only whether the command was accepted and
exposes no cancellation handle or PID. Observer passes host timeouts for
`secret-tool` (lookup 5 s, store 10 s, erase 5 s); the 12 s controller lookup
deadline is only a fallback beyond the host's 5 s lookup timeout. Noctalia's
documented contract calls the `runAsync` callback once, and the v5.8.0 process
runner kills the child process group at its timeout before the worker thread
reports its result. However the worker enqueues that result onto the plugin
runtime's script event queue, which can drop completed async results if the
runtime is marked unhealthy, is reloading/stopping, or the queue is full; the
plugin therefore cannot prove that an unconfirmed operation's callback will
arrive. A timed-out lookup releases its queue slot so it cannot block logout
or replacement saves, and any late callback is ignored, but the unconfirmed
physical operation keeps counting against the auth cap until a callback
arrives. The one reserved explicit-manual-login slot lets the user recover
when the two normal slots are held by lost background callbacks, while still
bounding total real auth operations to 3. If the reserved slot's callback is
also lost, further auth work waits for a callback or a plugin reload rather
than launching unbounded processes; that is an unavoidable limitation without
host cancellation or PID access. Mutations are never logically abandoned on timeout
because doing so could reorder keyring writes; the store helper removes its
temporary secret file on shell exit/signal as well as callback cleanup, but a
completely lost host/kernel failure can still leave cleanup to OS process
termination. Password-login temporary files use bounded expiry (the 20 s host
timeout plus one second) and are swept by the service's periodic update tick,
the next login call, and service exit even when the subprocess callback is
dropped; if the host stops delivering updates and never calls exit, or is
killed before the sweep, the owner-only temporary file can remain until aged
orphan reclamation or manual/OS cleanup.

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
- Boot and wake recovery (optional resume callbacks plus no-callback wall-clock
  and periodic watchdogs), stalled-stream/request recovery, independent stale
  marking, paced data/auth retry backoff, real concurrency bounds and
  repeated-refresh bounds are included in Observer. The manifest stays at API
  43; resume callbacks become active only if the host's manifest gate allows
  them, while the baseline fallback does not depend on them.

## Tests

Run the offline checks from the `9router-observer/` directory (no network or
credentials required):

```sh
lua tests/sha256_test.lua
lua tests/observer_controller_test.lua
lua tests/observer_controller_data_test.lua
lua tests/observer_data_test.lua
lua tests/observer_recovery_test.lua
lua tests/observer_lifecycle_test.lua
lua tests/observer_format_test.lua
lua tests/observer_widget_test.lua
lua tests/observer_panel_test.lua
lua tests/auth_client_test.lua
lua tests/secret_store_test.lua
lua tests/login_handoff_test.lua
lua tests/service_wiring_test.lua
lua tests/service_auth_wiring_test.lua
lua tests/service_lookup_retry_test.lua
python3 tests/plugin_metadata_test.py
```

Tests use injected HTTP, subprocess, stream, clock and secret-store adapters
and checked-in fixtures. SHA-256 known vectors cover both the arithmetic fallback
and bit32 hot path. Recovery and lifecycle tests cover idle heartbeats,
silent stream stalls, request watchdogs, late/superseded responses, partial
usage and quota failures (including watchdog-finalized quota partials, FIFO
queued work, transport abort of queued quota requests, fresh-dispatch usage
activity capture, 20-entry recent-feed cutoff reordering, MiniMax nested
M Plan error rows, per-request quota request expiry with newer in-flight success,
queued quota-account wait bounds with all physical slots blocked including
dispatch-time expiry and synchronous-pump abort settlement, queued
provider-list timeout bounds and late provider-completion rejection, late
quota-completion rejection, saturated equal-timestamp recent-window ambiguity
including 20-to-19-to-20 short windows, ambiguous strictly older recent-feed
timestamps (displayed late-published coverage with conservative quiet busy),
OpenRouter transient 200 classification, exact Antigravity 403 quota messages,
named-activity stale-row clearing, separate provider/full REST ordering with
remaining-model preservation, removed-then-readded and unknown-provider
exclusion from stale REST detail unless present in every named snapshot since
dispatch, actual-usage-dispatch reconciliation cooldown (single cycle-flag
consumption with first period exceeding cooldown) retaining pending intent across
queue expiry, rejected HTTP start/retry boundary and saturation under an event
storm, synchronous-callback acceptance ordering, late stream
line/close deadline rejection while healthy heartbeats stay alive, late usage-callback deadline rejection for both fresh success and stale
401, bounded queued usage expiry before dispatch and on update, and
removed-account display timestamp isolation from never-fetched quota
availability), nonzero 2 s-latency all-kind recovery at the one-minute boundary
and after request-watchdog timeout, paced retry
backoff, failed remembered-password
lookup recovery when secret storage becomes available after cold boot,
`secret-tool` exit-1 service-error retries and clean missing-entry non-retry,
lost lookup-callback timeout backoff and reserved manual-login capacity
bounds, supported stream frames, delayed boot connectivity, onResume-driven checks,
wall-clock no-resume wake fallback, wakes, network interruptions and
capped-backoff recovery across reachability against the one-minute
fresh-status target including update-tick granularity, repeated refreshes with
bounded real HTTP/auth concurrency, metadata-only secret absence confirmation,
late rate-limit preservation/ordering, dispatch-time cooldown deferral,
overlapping-success cooldown retention, token-scoped save attempts, marker
cleanup retry without password rewrite, durable guard rechecks, and save-attempt
tracking, 403 policy denial preservation only when fallback erase/cleanup
conditions hold and not after remember-off, per-attempt fallback across
transient retries and stale callbacks, trial-first remembered A->B login before
new-server keyring preference with B entry preservation on failure,
remember-off same-server trial reuse gating, trial backoff retention,
authenticated trial discard on switch/manual/logout/403, rejection remains
correction-required across reload/refresh while preserving same-valued B
keyring, separate active-trial UI identity vs committed write supersession
preserving prior authenticated queued writes and saved state across trial policy
denial/rejection and delayed store callback orders, manual validated replacement
superseding automatic renewals/login with stale callbacks ignored while preserving
password provenance reservation and explicit continuation origin across
same-server reload/auth restart, forwarded rejection keyring preservation with
in-flight prior save completion and truthful saved UI, retained authorized trial
across prior-save guard acquisition, restored suppressed save-failure warning
without resubmission on rejection and policy denial, durable-marker guard
checks before policy/rejection cached-identity restoration and refresh
restoration of known saved/remembered state without keyring access or
load/submit (including erase-pending-only and superseded-only tombstone guard
regressions), exact rejected-start connection-failure reason in reconciliation
regression, guarded pending-save return auto-resume even from a remembered A
server, forwarded 403 trial discard followed by B keyring retry, guard-cleanup
reload continuation, panel password draft clearing and input/submit/container
node rekeying on any base URL, auth-mode change, or draft reset with real
node-path stale-event rejection and onSubmit snapshot payload handling,
lossless piped secret-tool lookup frames, URL authority validation with
`--globoff`, and server-bound one-shot password handoffs that discard
stale-server races. External commands
declared in `plugin.toml` are `curl`, `secret-tool`, `gdbus` and `xdg-open`;
`secret-tool` is optional at runtime.
