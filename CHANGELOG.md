# Changelog

All notable changes to ClaudexBar are documented here. This project follows
[Semantic Versioning](https://semver.org/).

## [0.13.0] — 2026-12-24

### Added
- **A second AI Golden Hour** (Auto-start 5h Session → Add Second Golden
  Hour…): session windows reset to 100% at two times a day. The times must
  be at least one window (5 h) apart in both directions, midnight included;
  the picker says which times are possible.

### Changed
- After sleeping through a golden hour's anchor time, the next window is held
  if starting it now would cost the following golden hour.
- The "can't make it" notifications name the next golden hour that can still
  be reached.

## [0.12.0] — 2026-12-06

### Changed
- **Paranoid Mode: three GeoIP sources, majority decides.** GeoJS
  (`get.geojs.io`, no key, no published limit) joins Cloudflare and IPinfo;
  requests go out when **2 of 3** confirm an allowed country. A failed
  source still counts against, so with one down the other two must both
  agree. Before, both of two had to agree — and when Cloudflare's database
  moved an Amsterdam VPN exit to Germany right after IPinfo had fixed the
  same mistake, requests stayed on hold although the exit never moved.

### Added
- **Paranoid Mode: trusted exit IPs.** Vouch for your VPN's exit address
  (**Trust Current Exit IP** or **Add Trusted Exit IP…**): when most
  sources see it, requests pass whatever country GeoIP reports. A different
  IP (VPN switched node or dropped) falls back to the country rule.
- The **Check Exit IP Now…** dialog shows the IP each service saw and the
  rule applied.
- **The tray says `geo` when Paranoid Mode is holding requests** — from the
  first held-back poll, instead of keeping the figures for 5 polls and then
  dimming them. The tooltip gives the reason and the last known figures with
  their time.

## [0.11.1] — 2026-11-18

### Fixed
- **Paste didn't work in ClaudexBar's dialogs.** ⌘V (and ⌘C, ⌘X, ⌘A, ⌘Z)
  did nothing in the IPinfo token, country code and Claude sign-in fields —
  only right-click → Paste worked. A menu-bar app has no Edit menu for the
  shortcuts to go to; ClaudexBar now installs a hidden one.
- **"Check Exit IP Now" showed nothing.** It now opens a dialog with each
  GeoIP service's answer, the allowed countries and whether Claude/Codex
  requests are sent or on hold — and works with Paranoid Mode off too. With
  the mode on, a passing check lets a held-back poll go out at once.

## [0.11.0] — 2026-11-18

### Added
- **Paranoid Mode** (opt-in, off by default) — Claude and Codex requests are
  sent only while the Mac's exit IP is in a country you allow (default:
  Netherlands). Meant for VPN/proxy users who must never reach these
  services from another location. Guide: [docs/PARANOID_MODE.md](docs/PARANOID_MODE.md).
  - Before every Claude/Codex request — usage, plan, token refresh, the
    in-app sign-in, `codex login`, the auto-start anchor — the country is
    looked up with two independent GeoIP services (`1.1.1.1/cdn-cgi/trace`
    and IPinfo). Both must report an allowed country; a different country,
    a disagreement, a timeout, an error or a used-up quota blocks
    (fail-closed). A held-back request is never sent: a refresh token isn't
    spent and a login isn't marked expired.
  - Allowed countries: NL, DE, LV, FR, GB, FI, NO, DK, PL, ES, IT, US, or
    any ISO 3166-1 code via **Add Country Code…**.
  - A held-back provider shows `geo` in the menu; the tray keeps its last
    figures and dims them after 5 held-back polls in a row.
  - **IPinfo Lite token**: the public `ipinfo.io` endpoint allows 1,000
    checks a day per IP, shared by everyone behind the same VPN exit — less
    than a 1-minute refresh needs. With a free token (Keychain; sent only in
    the Authorization header to `api.ipinfo.io`) there's no daily cap.
  - A GeoIP quota that runs out is named in the menu and tooltip, logged,
    and notified once a day; requests stay on hold.
  - One check covers a polling round (20 s cache); while on hold, countries
    are re-checked at most every 5 minutes; any network change re-checks at
    once. **Check Exit IP Now** shows what the services see.
  - OpenRouter and OpenCode are not affected.

## [0.10.6] — 2026-11-12

### Fixed
- **Rate limits: wait as long as the server asks.** When Claude's or
  Codex's usage endpoint answers "too many requests" with a `Retry-After`,
  ClaudexBar now waits that long (at most an hour, as Claude Code does)
  instead of retrying on its own 2–10 minute schedule, which kept it rate
  limited for over an hour at a time. The log says when the server's wait
  is used. Without a `Retry-After`, the old backoff applies.

## [0.10.5] — 2026-11-12

### Fixed
- **Claude's banked limit resets weren't shown.** Claude's usage endpoint
  reports them ("2 resets") only to Claude Code itself; to anything else it
  answers "not eligible: surface". ClaudexBar reads the same account with
  Claude Code's sign-in, and now identifies as the installed Claude Code
  version when asking. Whether resets are available, or why not, is written
  to the log when it changes.

## [0.10.4] — 2026-11-08

### Fixed
- **The OpenCode Free check no longer uses up the free limit itself.** A
  check that gets an answer is a full opencode request (~12k tokens), and
  confirming "ready" every hour was enough to exhaust the free tier within a
  day even with opencode unused. Now:
  - "ready" is confirmed every 3 hours; while refused, checks stay hourly (a
    refused request costs nothing);
  - the check no longer sends a second request to title its session;
  - it no longer includes `~/.claude/CLAUDE.md` and `~/.claude/skills` in the
    prompt (opencode picks them up by default) — smaller, and nothing of yours
    is sent along.

## [0.10.3] — 2026-11-05

### Fixed
- **OpenCode Free could show "ready" while the free tier was used up.**
  "ready" only meant no refusal was known; the hourly check skipped it, so a
  limit used up elsewhere (another app or Mac behind the same IP, a daily reset
  that didn't happen) stayed hidden until opencode itself was run. With
  "Check OpenCode Free Hourly" on, "ready" is now confirmed at least hourly
  too. While you're using the model, your own answers count as confirmation
  and no check is sent.

## [0.10.2] — 2026-11-04

### Fixed
- **Claude turning "net"/dimmed after switching the tray.** Claude's usage
  endpoint allows only a few calls; clicking the tray to switch providers sent
  an extra request that ran into its rate limit, and a rate limit was shown
  like a lost connection. Now:
  - switching to a provider whose data is from the current polling round
    sends no request;
  - a rate limit keeps the reading current for up to 15 minutes — normal
    opacity in the tray, figures in the menu, "as of HH:mm" in the tooltip;
    network and server errors still dim right away;
  - after rate limits, polling speeds back up one step per success instead of
    jumping straight to every minute and hitting the limit again.

## [0.10.1] — 2026-11-04

The rest of the code-review fixes.

### Fixed
- **AI Golden Hour after sleep.** If the Mac was asleep (or ClaudexBar not
  running) when a window had to start for the golden time, the late start used
  to be counted as on target. Now you get one notification — "won't reset at
  14:00" or "missed the 14:00 reset" — and the window runs on the regular
  schedule until the next golden hour. An anchor more than 10 minutes late is
  never counted as hitting the target, and a window that happens to reset on
  time anyway counts as met.
- **Codex with `CODEX_HOME`.** The login is read from `$CODEX_HOME/auth.json`
  (taken from the app's environment, else from your login shell), not always
  `~/.codex`; re-login, auto-start and CLI updates run `codex` with the same
  directory. If Codex keeps its login in the system keychain
  (`cli_auth_credentials_store = "keyring"`/`"auto"`), the menu says so
  instead of a bare "auth".
- **Plans and reset dates follow the account.** After signing in to another
  Claude or ChatGPT account, the plan label and Codex reset dates of the
  previous account are no longer shown from the cache.

## [0.10.0] — 2026-11-04

Fixes from a full code review (Codex, gpt-6-luna), plus one display change.

### Changed
- **Last known data stays in the tray, dimmed.** When a provider can't be
  reached (network, rate limit, server hiccup), or hasn't answered yet since
  launch, the tray keeps its last numbers drawn semi-transparent instead of
  the status word; full opacity returns with fresh data. Last data now
  survives a restart. The menu still shows the status word, and anything
  needing your action ("auth", "vpn") still shows as a word in the tray too.

### Fixed
- **OpenCode Free tracks limits per model.** The free tier refuses one model
  while another answers, but every refusal and answer used to count for all
  of them, and a paid model's answer could even clear a free model's block.
  Now each free model has its own evidence; only an answer from the same model
  clears its refusal. The headline is the model you use (your latest request);
  other recently refused ones are listed in the tooltip, and the hourly check
  asks your model.
- Free models are recognised by price from opencode's catalog
  (`opencode models opencode --verbose`), not by a `-free` suffix:
  `big-pickle` is free too.
- OpenCode Free's "ready", "?" and refusal are availability states, not quota
  percentages: they no longer trigger "below N% left" or "100% available"
  notifications, feed Smart Auto Switch, or read as "% left" in the tooltip.
- The OpenCode Free check's clean profile can't be overridden by inherited
  `OPENCODE_*` variables (proxy settings are kept), runs with `--pure`, and
  its log is kept bounded.
- Claude: after an automatic token refresh, a 401 no longer triggers a second
  refresh with the already-spent token (which could discard the freshly saved
  session).
- Claude: a usage response without any weekly field no longer shows a made-up
  0% weekly window.
- Self-update: the previous version is kept in
  `~/Library/Application Support/ClaudexBar/Previous` until the new one has
  run for a minute; if the new version won't launch, the previous one is put
  back; if both swap and restore fail, it's never deleted.
- CLIs are found the same way everywhere (checks, updates, auto-start,
  re-auth): usual install locations (Homebrew, MacPorts, ~/.local/bin, Bun,
  Volta, pnpm, nvm, mise/asdf) and your login shell's PATH. Re-auth no longer
  carries a hard-coded path from the original project.
- Commands stopped on timeout or early also stop the processes they started.

## [0.9.0] — 2026-11-04

### Added
- **Check OpenCode Free Hourly** (off by default). The free tier only says
  whether it works when asked, so a block could show for hours after it
  lifted. With this on, while OpenCode Free isn't ready, ClaudexBar asks one of
  its free models once an hour — an hour after the latest refusal or check;
  sooner (15 → 30 → 60 min) after a check that couldn't tell — and the tray
  counts down to the next check ("chk 37m").
  - Uses the installed `opencode` itself, so the request is exactly what your
    opencode sends and takes the same route through any proxy; only the
    `opencode` provider's free models are asked, by explicit model name.
  - Runs in ClaudexBar's own clean opencode profile: none of your plugins (a
    fallback plugin could fake a "ready"), MCP servers or keys, and nothing in
    your history. No custom agent: the free tier refuses clients with basic
    tools disabled, and it keeps the check compatible across versions.
  - Free models change, so the model is picked each time: the one you last
    used, else your most used this week, else any free model in the catalog
    the installed opencode reports — always confirmed against that catalog; a
    model the server says is gone is skipped until the catalog is renewed.
  - Stops opencode as soon as the server answers (opencode 1.x would retry a
    refusal for hours). Not yet available for opencode 2.x.

### Changed
- OpenCode Free shows **"ready"** instead of "ok", which read too much like
  "0%" at a glance.

## [0.8.3] — 2026-11-04

### Fixed
- **OpenCode Free no longer shows a stale 0% for hours.** The free tier only
  answers when something asks, so a refusal is evidence for a while, not
  forever. A logged refusal now means 0% for an hour (apps that keep retrying
  keep it fresh); after that, with nothing tried since, the row shows "?" —
  "last refused at 03:48, nothing tried since; the limit may have reset" —
  until the next request settles it.

## [0.8.2] — 2026-11-02

### Added
- **The subscription next to each provider's name** — "Claude Code Pro"
  (or "Max 5x" / "Max 20x"), "Codex Go". Codex's plan comes with every usage
  response; Claude's from `/api/oauth/profile`, asked with ClaudexBar's own
  sign-in at most every 6 hours (never by reading Claude Code's Keychain item).

### Changed
- A provider that needs an API key you haven't configured (e.g. OpenCode Go
  without a subscription) is no longer listed in the menu. It's still checked
  in the background and appears by itself once a key is added.

## [0.8.1] — 2026-11-01

### Added
- **Claude's included credit** ("Included credit $100, expires Nov 5") under
  Claude Code in the menu — "＄ $100 credit · until 5 Nov 10:59" — and in the
  tooltip and Copy Diagnostics, with a notification when it appears and a day
  before it lapses. It comes from the usage response ClaudexBar already reads.

### Fixed
- **opencode's version badge compares within your major version.** opencode
  publishes 1.x and 2.x releases side by side; a 2.x release is not an update
  for a 1.x install (its `opencode upgrade` never crosses majors without
  `--major`), so a 1.x install now checks against the newest 1.x only.

### Notes
- Claude's banked resets aren't shown for this kind of sign-in: Anthropic
  answers `eligible: false, ineligible_reason: "surface"` to it.

## [0.8.0] — 2026-11-01

### Added
- **Banked rate-limit resets** for Codex and Claude Code. Both now grant
  resets you can apply yourself later to bring a limit straight back to 100%
  — and they expire (Codex: 30 days after they're granted).
  - The menu shows them under the provider: "↺ 2 resets · until 6 Nov 23:44,
    30 Nov 20:53"; the tooltip and Copy Diagnostics include them too.
  - A notification when a new reset appears, and another a day before one
    expires — for every provider, whether or not it's checked for the tray.
  - Codex: the count comes with every usage response, the dates from
    `/wham/rate-limit-reset-credits`, fetched only when there are resets and
    at most every 6 hours unless the count changes. Claude: the usage request
    now asks for the `cedar_ember` block, which Anthropic includes when the
    account holds resets.
  - The identifier that *spends* a reset is never read or stored.

## [0.7.3] — 2026-10-31

### Fixed
- **OpenCode Free showed "ok" while opencode was blocked and waiting to
  retry.** opencode only writes the refusal (with its `Retry-After`) to its
  database once it gives up; while it waits ("retrying in 9h 41m") the block
  exists only in its log. ClaudexBar now also reads the newest free-tier
  refusal from opencode's log and treats it as a block until a free-model
  answer completes successfully afterwards. Without a recorded reset time it
  shows 0% with no countdown (the tooltip says when the limit was hit); once
  opencode stores the refusal, the exact countdown takes over. An unconfirmed
  block stops counting after 24 hours.

## [0.7.2] — 2026-10-31

### Changed
- **Every provider is polled in the background, checked or not**, and the
  menu always shows current limits for all of them. The checkmarks only
  choose which providers the tray cycles through on click (and Smart Auto
  Switch picks from). This replaces 0.7.1's "off" label for unchecked rows.
- A provider with no API key configured shows `no key` (OpenRouter,
  OpenCode Go), or `no opencode` when opencode isn't installed, instead of a
  generic `auth`; a persistent error is logged once rather than every poll.
- README rewritten for the current feature set.

## [0.7.1] — 2026-10-31

### Changed
- Providers are listed alphabetically in every menu.
- A provider that's switched off shows "off" instead of "wait" (it isn't
  polled at all, so "wait" looked like it was loading).
- The menu keeps showing a provider's last known figures through a transient
  error (rate limit, network blip), like the tray already did, instead of
  flashing "net".

### Fixed
- **Polling no longer hammers a rate-limited endpoint.** After an HTTP 429 the
  next poll of that provider waits 2, 4, 8… minutes (capped at 10), and a
  success resets it; "Refresh All" always goes out. Anthropic's usage
  endpoint had started refusing about every other per-minute poll.

## [0.7.0] — 2026-10-31

### Added
- **AI Golden Hour** (Auto-start 5h Session → AI Golden Hour). Pick a time of
  day; every day while it's on, session windows are timed so they reset —
  back to 100% — at that time. A window resets a fixed time after it starts,
  so ClaudexBar anchors it that much earlier (09:00 for a 14:00 golden hour
  with 5-hour windows). Windows that fit before then still start as usual —
  none are skipped; only the one that would still be running at the anchor
  time is held until it. Works for every provider with a session window,
  whatever its length. The picker suggests now + 5 h 01 min; a time less than
  a window away starts working the next day. If a window is already running
  at the anchor time (you were working), you get one notification that
  today's golden hour isn't reachable, and the usual schedule continues. With
  the lid closed the anchor goes out at the next wake, so the reset can come
  late.

### Changed
- Auto-start's cooldown and daily attempt cap follow the window's length
  (one attempt per window, minus 10 minutes for providers that round a
  window's start down), instead of a fixed 5 hours / 5 per day.

## [0.6.1] — 2026-10-30

### Changed
- **Choose which CLIs get updated.** "CLI Updates" now lists Codex, Claude
  Code and opencode with checkboxes; both "Update Selected CLIs Now" (renamed
  from "Update Claude & Codex Now") and the daily auto-update only touch the
  checked ones. Codex and Claude Code are checked by default; opencode is not —
  its releases include major-version jumps. opencode updates with its own
  `opencode upgrade`, which detects brew/npm/curl installs.
- The update result window lists only the CLIs that were actually updated.

## [0.6.0] — 2026-10-30

### Added
- **OpenCode Free** provider — opencode's own free tier (Zen free models).
  It has no usage API: the server only answers "Free usage limit reached"
  (HTTP 429 + `Retry-After`) when a request is refused. opencode stores that
  response, headers included, in its local database; ClaudexBar reads the
  newest one (read-only, no network) and shows 0% with a countdown to the
  reset. Otherwise it shows "ok" — the remaining free allowance is never
  reported, so there's no honest percentage to show. Opt-in in the menu.
- **opencode's version** on the OpenCode Free row, green when current and
  orange when a newer release exists — like Codex and Claude Code. It's
  deliberately **not** auto-updated: opencode releases include major-version
  jumps (1.x → 2.x), which should be your call.

### Changed
- **Usage figures in the menu line up in columns.** The name column is as
  wide as the longest provider name (with its version), the first figure is
  right-aligned and the second follows a common separator, so session values
  sit under session values and weekly under weekly.

## [0.5.0] — 2026-10-30

### Added
- **OpenRouter** provider: the free-model daily request quota (resets at
  00:00 UTC) and the prepaid credit balance — or the key's own spending limit
  when one is set — from `openrouter.ai/api/v1/key` and `/credits`.
- **OpenCode Go** provider: the subscription's rolling 5-hour, weekly and
  monthly limits from the official `opencode.ai/zen/go/v1/usage` endpoint.
  The tray shows the 5-hour window plus whichever of weekly/monthly is closer
  to running out; all three are in the tooltip.
- Both read the API key opencode already stores (`~/.local/share/opencode/
  auth.json`, or `OPENROUTER_API_KEY` / `OPENCODE_API_KEY`), so there's nothing
  extra to configure. They're off by default: turn them on in the menu.
  ⌥ → "Re-auth" runs `opencode auth login`.
- Tooltips use each window's own name ("Free-model requests today", "Credit
  balance", "Monthly limit").

### Notes
- The OpenCode Go response format is taken from its documentation and
  community clients and hasn't been verified against a live Go account yet;
  the parser accepts the documented and alternate field layouts.

## [0.4.3] — 2026-10-29

### Fixed
- **Repeated Keychain password prompts.** Since 0.3.3 every poll read *all*
  credential sources up front, including Claude Code's Keychain item, even
  while ClaudexBar's own session worked. Claude Code rewrites that item when it
  refreshes its token, which resets the item's access list — so each of those
  refreshes cost a password prompt (and the pending prompt stalled Claude
  updates in the tray). Sources are now read lazily: Claude Code's item is only
  touched when ClaudexBar's own session can't be used.

## [0.4.2] — 2026-10-28

### Fixed
- **In-app update failed on a single dropped connection.** Downloads are now
  retried up to three times with a short pause — proxied/VPN connections to
  GitHub drop now and then, and a 404 can briefly appear while a release's
  files are being re-uploaded. A failure now says why (HTTP status or network
  error) instead of just "download failed".
- A successful update no longer leaves its work folder in the temporary
  directory; leftovers from interrupted updates are removed at launch.

## [0.4.1] — 2026-10-28

### Changed
- **A Cloudflare block now shows as "vpn" instead of "err".** chatgpt.com and
  claude.ai sit behind Cloudflare, which can refuse a distrusted IP (often a
  VPN/proxy exit) with an HTML "Unable to load site" page and HTTP 403. That
  used to surface as a generic "err", which looks like an app or CLI bug. It's
  now recognised (403 + HTML + Cloudflare markers only), the tray shows "vpn",
  and the tooltip and log name the blocked IP and suggest another proxy node.
- Hovering a status word ("auth", "net", "vpn", "err") now explains it.

## [0.4.0] — 2026-10-28

### Added
- **In-app updates.** ClaudexBar checks this fork's GitHub releases once a
  day (at launch, after wake, and on an hourly tick once a day has passed —
  the schedule survives sleep and relaunches). A newer version appears at the
  top of the menu as "⬆ Update to x.y.z…", with one notification per release.
  "Install and Relaunch" downloads the release, verifies it against the
  published SHA-256, checks the version and signature of the unpacked app,
  swaps it in (restoring the old one if anything fails) and relaunches.
  "Skip This Version" and "Later" are available; the release page is always
  one click away.

### Fixed
- **Update checks pointed at the upstream repository**, so a future upstream
  release would have been offered as an "update" that drops every patch in
  this fork. They now use this fork's releases.
- Update prompts no longer suggest building from source.

## [0.3.3] — 2026-10-28

### Fixed
- **Stuck on "auth" after re-logging into Claude Code.** ClaudexBar always
  preferred its own stored session, and when that session's refresh token was
  rejected it never looked at Claude Code's login — so `claude login` didn't
  help. All credential sources are now tried in order; a definitively rejected
  own session (HTTP 400/401 on refresh) is discarded so it stops shadowing a
  valid Claude Code login.
- **ClaudexBar no longer refreshes Claude Code's token.** Claude rotates the
  refresh token on every refresh, so refreshing Claude Code's credential (and
  keeping the rotated result) silently invalidated the copy Claude Code holds,
  leaving both apps sharing one session. Claude Code's token is now used
  read-only while it's valid; only ClaudexBar's own session (Re-authenticate
  in the menu) is ever refreshed.

## [0.3.2] — 2026-09-27

### Changed
- **Pace warning can be toggled per window**: Display → "Pace Warning ▲:
  Session (5h)" and "Pace Warning ▲: Weekly / Monthly". Both start from the
  previous single setting, so nothing changes until you flip one.

### Fixed
- **A started window at 100% looked unstarted.** A tiny first message (such
  as the auto-start anchor) rounds to 0% used, and the tray then showed "5h /
  100%" — identical to an idle window — even though the clock was running.
  A full window now shows its countdown once it has started; idle windows
  (Claude's null reset, Codex's "now + full length") still show "5h".

## [0.3.1] — 2026-09-27

### Fixed
- **Auto-start was late after sleeping through a reset.** With the lid
  closed the Mac only wakes for ~45 s about once an hour (Power Nap /
  DarkWake), so the detector's "three observations in a row" rule took three
  such wakes to fire — about two hours of the new window wasted — and the
  timer scheduled for just after the reset can't fire during sleep. The end of
  the last running window is now remembered on disk; once it has passed, the
  first observation of a fresh window anchors immediately (the old
  multi-sample rule still applies when no boundary is known).
- The anchor message now holds an idle-sleep assertion while the CLI runs, so
  a DarkWake doesn't put the Mac back to sleep mid-send.

## [0.3.0] — 2026-09-27

### Added
- **Show used % instead of remaining** (Display → Show Used %), matching the
  Claude and ChatGPT apps, which both show usage consumed.
- **Pace warning.** A ▲ next to a window's countdown means that at the rate
  you've been using it, the limit runs out before the window resets. Needs at
  least 10% of the window elapsed and 10% used before it projects anything,
  so a single early prompt doesn't trigger it. Toggle under Display.
- **Hover tooltip** on the menu-bar item: what each number means (left vs
  used), when each window resets, and the pace projection behind any ▲.
- **Copy Diagnostics** menu item: versions, settings, each provider's last
  response and auto-start state, which CLIs were found, and the log tail —
  secret-redacted and with the home folder shortened to `~`, ready to paste
  into an issue.

### Fixed
- **Unchecking "Launch at Login" quit the app** when it had been started at
  login: it booted out the launchd job the app itself was running under. It
  now only removes the LaunchAgent plist, which is all that's needed to skip
  the next login.

### Changed
- `ProcessRunner` moved into the core library and is now covered by tests
  (exit codes, timeouts, 1 MB output without pipe stalls, launch failures,
  redaction). 64 tests total.

## [0.2.1] — 2026-09-27

Bug-fix release from a full code review of the fork.

### Fixed
- **Auto-start 5h Session could switch itself off permanently after a network
  blip.** A CLI launch that failed before the message left the Mac (no
  network, proxy 403, timeout) was counted as "anchor sent but the window
  didn't start"; two of those tripped the circuit breaker for good, with only
  a menu subtitle as a hint. Launch failures are now rolled back (they no
  longer consume the cooldown, the daily cap or the breaker) and retried with
  a 5 → 60 min exponential backoff. A breaker that does trip now re-arms after
  24 h, posts a notification once, and logs only on state changes instead of
  on every poll. Breakers left tripped by 0.2.0 are cleared on upgrade.
- **Corrupted HTTP cache flooding the error log.** Requests went through
  `URLSession.shared`, whose on-disk SQLite cache got corrupted and then
  logged three errors per poll indefinitely (3.7 MB and growing). All network
  calls now use an ephemeral, cache-less session — nothing token-bearing is
  written to disk — and the old cache is removed at launch.
- CLI version checks and updates now have timeouts (a hung `claude update`
  could previously block every later update until relaunch) and drain their
  output continuously.
- Codex requests send `chatgpt-account-id`, so accounts with several
  workspaces see the limits of the one Codex actually uses.
- Token-refresh form bodies escape `+`, `&` and `=` correctly.
- "Launch at Login" waits for `launchctl` instead of racing bootout/bootstrap.

### Changed
- Failed auto-start and CLI-update runs log a short, secret-redacted excerpt
  of the CLI's stderr, so failures are diagnosable.
- Logs are rotated at 1 MB (one previous generation kept); the launchd stderr
  capture is trimmed at launch when oversized.
- Usage refreshes shortly after the Mac wakes instead of on the next timer tick.
- Keychain read errors other than "not found" are reported to the unified log
  (`log show --predicate 'subsystem == "com.ipang.claudexbar"'`).
- Persisted auto-start state decodes tolerantly, so future fields won't reset
  cooldowns and caps on upgrade.

## [0.2.0] — 2026-09-26

Patched fork ([l0bz1k/claudexbar](https://github.com/l0bz1k/claudexbar)) with
fixes for issues found running this daily on a ChatGPT Go + Claude Pro setup.

### Fixed
- Codex: non-standard rate-limit window durations (e.g. the ChatGPT Go plan's
  30-day/2,592,000s window) no longer throw a decode error ("err" in the
  tray); the window is shown with a dynamically computed label (e.g. "30d")
  instead of the hardcoded "5h"/"1w".
- Countdown labels keep the minute remainder instead of rounding down to
  whole hours (e.g. "4h35m" instead of "4h").
- Tray text no longer clips its trailing character on some values (e.g.
  "3h1m" rendering as "3h1").

### Changed
- Tray rendering switched to a proper template image: fully transparent
  background matching every other menu-bar icon (previously an opaque
  light/dark "pill"), and the provider glyph was removed to save horizontal
  space. Column widths are now measured from the actual text on every
  redraw, so the tray is never wider than its content.

### Added
- Opt-in, per-provider "Auto-start 5h Session" feature: detects an
  idle/unstarted rate-limit window and anchors it by sending one trivial
  message through the real `claude`/`codex` CLI (not a raw API call), so
  idle time before your first prompt of the day isn't wasted. Includes a
  proactive check scheduled ~1 minute after a window's known reset time,
  cooldown/daily caps, and a circuit breaker that disables itself after
  repeated failed anchors. Off by default for both providers.

## Unreleased

### Changed
- Simplified Codex support to a single default account at `~/.codex/auth.json`.
- Removed Codex account hiding, hidden-account restore, manual account rescan,
  account badges, and per-account smart-switch detection.
- Kept provider-level enable/disable, paused/off, smart switching, and re-auth
  for the two supported providers: Codex and Claude Code.
- Redesigned smart auto switch: the pill now follows the provider that is
  actually consuming usage (works for CLI, desktop, web, and remote sessions)
  or the one clearly in the foreground; with no signal it stays on your last
  choice instead of falling back to Codex.
- Removed the filesystem-activity heuristic and its 5-second `~/.codex` /
  `~/.claude` scans.

## [0.1.0] — 2026-06-03

Initial release.

### Added
- Native AppKit menu-bar app (no Dock icon) showing Codex and Claude Code usage.
- Codex usage from `~/.codex/auth.json`; Claude Code usage via the OAuth usage endpoint.
- Claude Code authentication via in-app OAuth (Authorization Code + PKCE): browser
  sign-in, one code paste, full scopes, stored in the Keychain and auto-refreshed
  (8-hour token). See [docs/AUTH.md](docs/AUTH.md).
- Right-click menu: per-provider enable checklist that stays open while toggling;
  hold ⌥ Option to reveal Re-auth and Open Logs; Refresh All; Check for Updates.
- Left-click cycles the active provider; compact two-window pill (session + weekly).
- Threshold notifications (remaining-percentage based) and re-auth failure notifications.
- Lightweight update check against GitHub releases (no third-party dependencies).
- Security hardening: tokens only ever in the Keychain; all log lines routed through
  `SecretScanner` redaction.
