# tmux inside Ghostty

Clicking a notification sent from a tmux pane inside Ghostty switches the right tmux client to the pane that sent it, and brings that Ghostty window, tab, and split to the front.

## How it works

`TmuxAdapter` applies when tmux markers (`TMUX` or `TMUX_PANE`) are present and `TERM_PROGRAM` is `tmux`, `ghostty`, or unset. It is mutually exclusive with the plain Ghostty adapter, so tmux sessions never use the focused-terminal fallback.

1. **At send time**, growlrrr reads the tmux server socket, server PID, start time, UID, and the sender's pane ID/process. It records the session link that contains the pane (using the session hint from `TMUX` when it is still valid) and, if that session has exactly one interactive client, a preferred-client hint. It does not store the currently focused Ghostty terminal.
2. The click action is a generated shell wrapper that runs a hidden growlrrr helper (`__reactivate-tmux`) with the base64-encoded, versioned location data. The helper only accepts typed data, never shell text.
3. **At click time**, the helper re-checks the tmux server and pane identity (so a restarted server, closed pane, or respawn does not match), finds which sessions still contain the pane, lists tmux clients, and enumerates Ghostty terminals through AppleScript (`terminal id` and `terminal.tty`).
4. A tmux client is mapped to a Ghostty terminal only when `client_tty` equals `terminal.tty`, exactly and uniquely. Viewers already connected to the target session are preferred; otherwise, if the server has exactly one usable Ghostty viewer, it is switched to the target session. Ties are broken with the captured preferred client (matching TTY, PID, and creation time); otherwise the result is ambiguous and nothing is switched.
5. All read queries and the viewer mapping are re-verified immediately before `tmux -N -S <socket> switch-client -E -c <client_tty> -t <session>:<window>.<pane>`. A post-check reads the client's session/window/pane via `list-clients`; only after that does the helper focus the Ghostty terminal and verify the target window is frontmost.
6. If anything is missing or ambiguous, tmux is not changed. When the sending environment carried a Ghostty hint (or a Ghostty viewer was found), the wrapper activates Ghostty as an app-level fallback; otherwise it leaves the click without an action or uses a known parent app.

## Requirements

- **Ghostty 1.4.0+** (the AppleScript `terminal.tty` and `terminal.id` properties are required). Older versions fall back to plain app activation; no UI scripting or window-title guessing is used.
- **tmux 3.8+** with `-N`, `-S`, `list-panes -a -F`, `list-clients -F`, and fully qualified `switch-client -E -c ... -t session:window.pane`. Tested with Ghostty 1.4.0 and tmux 3.8a on macOS 26.7.3. tmux 3.8 removed the legacy per-client `active-pane` flag; releases that still use that flag are not validated for exact reactivation.
- The notification must be sent with `--reactivate` (or `grrr hook notify`, which enables it by default). `grrr activate` replays the same stored command.
- Custom notification apps (for example a `Pi` app made with `grrr apps add`) need their own permission in System Settings > Privacy & Security > Automation to control Ghostty; the first click may prompt for it. Without permission, only the app-level Ghostty fallback can run. A direct `--appId Pi --reactivate` send embeds the `Pi.app` executable as the helper, while `grrr hook notify --appId Pi` prepares the command in the main app and embeds the main growlrrr executable; macOS attributes Automation permission to the responsible app, so check the entry you use.

## Limits

- Only one level of local tmux inside Ghostty is supported. Other terminals, nested tmux, SSH, remote tmux servers, and other users' sockets are out of scope.
- No new tmux session, window, pane, or client is created. If no Ghostty viewer can be chosen, the click only activates Ghostty when the sending environment carried a Ghostty hint (or other Ghostty evidence); otherwise it does nothing or uses a known parent app. It never automatically attaches a detached session.
- Switching a client changes the active window/pane for other clients attached to the same tmux session, because tmux shares that state per session. Clients attached to other sessions are not touched.
- If tmux reports a pane in several linked windows and the recorded session link is gone, the helper does not guess between the remaining sessions.
- External detach/kill/restart between queries and the switch cannot be made atomic across processes. The helper narrows the race window with re-verification and a post-check, and stops instead of retrying another client.
- Known limitation: `--reactivate --wait` still follows the pre-existing wait interaction path, which does not run the stored command on click. Use a normal send or `hook notify` for reactivation.
- The notification identifier follows the normal rules (`hook notify` uses the hook session id; direct sends use a random UUID unless `--identifier`/`--replace` is passed). Two agents sharing one identifier can still replace each other's notifications, which no adapter can fix.

## Diagnostics

`grrr list --json --details` shows the stored click command containing `__reactivate-tmux`. The hidden helper writes a one-line diagnostic to stderr such as `tmux-reactivate: exact`, `unavailable(ambiguousViewer)`, or `partial(focusFailed)`; `grrr activate --verbose` prints that output and the exit status. The helper's own exit codes are `0` for exact positioning, `10` for a non-exact fallback with Ghostty evidence (or a viewer), and `11` when there is no such evidence. The generated shell wrapper consumes those codes and runs the fallback itself, so the wrapper's (and `grrr activate`'s) exit status is usually `0` even when a fallback ran; rely on the stderr diagnostic to tell `exact` from a fallback.

If a notification sent before upgrading does not jump precisely, send a new notification: old notifications keep the command generated when they were sent. After installing a new growlrrr, run `grrr apps update` so custom apps (including `Pi`) carry the same helper.

## Implementation

- `TmuxAdapter` — applicability and mutual exclusion with `GhosttyAdapter`
- `TmuxOrigin` — environment parsing, tmux/path/socket validation, pane capture, payload encoding
- `TmuxReactivation` — viewer selection, re-verification, `switch-client`, post-check, focus, hidden entry
- `GhosttyFocus` — fixed AppleScript enumeration/focus and Ghostty running check
- `BoundedCommand` — deadline- and output-bounded subprocess runner
- `Sources/growlrrr/TmuxReactivateCommand.swift` — early dispatch of the hidden `__reactivate-tmux` command
