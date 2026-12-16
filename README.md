# Terminal client for Mattermost

A full-screen terminal client for [Mattermost](https://mattermost.com) written as one
self-contained PowerShell 7 script, `client.ps1`: channels and users on the left, the
conversation in the middle, in the style of Matterhorn. Copy the file anywhere and run
it; no modules or other files. Needs `pwsh` (`winget install Microsoft.PowerShell`).
Tested against Mattermost 12. Not affiliated with or endorsed by Mattermost, Inc.

```powershell
pwsh -File client.ps1                 # asks for server address, then login; window at least 40x8
pwsh -File client.ps1 -ReadOnly       # nothing can be changed on the server
pwsh -File client.ps1 -NoRemember     # ask for the login every time, store nothing
pwsh -File client.ps1 -NoLive         # no WebSocket; requests only when you act
pwsh -File client.ps1 -Logout         # end the saved session and delete it
pwsh -File client.ps1 -Server https://example.com -Count 50   # skip the address prompt
```

If Windows blocks a downloaded copy: `Unblock-File .\client.ps1`, or run with
`pwsh -ExecutionPolicy Bypass -File .\client.ps1`.

## Files

| File | Purpose |
|---|---|
| `client.ps1` | the client (full-screen, Matterhorn-style) |
| `check.ps1` | optional True/False connection check (public URLs, login, `/users/me`, WebSocket `hello`); `-SkipLogin`, `-Detail`. It runs as a script, so it cannot see anything that happens only inside a web browser |
| `tests/regression.ps1` | regression tests (see below) |

## Login

The first run asks for the server address, then username/email and password. The address, username and password are saved to
`%APPDATA%\tc\session.xml`; the session token and password are Windows-encrypted (DPAPI), usable only by the
same Windows user on the same machine; the file holds neither in plain text. Later
runs start without a prompt; an expired session signs in again silently with the saved
password, and asks once if that no longer works. The session is left open on quit so
the next run can reuse it. Anyone who can run code as your Windows user on this
machine could decrypt the saved password. Skipped on non-Windows systems.

## Layout

```
──Channels──────────│Town Square ─ Welcome to the lab
#off-topic          │──────────── 2026-12-16 ────────────
#Town Square      3 │ [12:27] bob: This is a message that
──Users─────────────│          wraps under the time column
+alice              │          :+1:x2*  :tada:x1
-bob              !1│ [12:40] me: see attached
 sam                 │          [file 1] report.pdf (2.0 KB)
 ──────────────────────────────── Tab select  PgUp/PgDn scroll  Ctrl+G go to ...
> type here
```

**Left.** Channels, then every team member (presence: `+` online, `-` away, `*`
do-not-disturb, blank offline) and group conversations. Unread ones are bold yellow
with a count; red `!n` means mentions or direct messages.

**Middle.** Messages wrap to the window, with a date divider and a red "new messages"
marker where you last read. Replies show `>`, edits `(edited)`; reactions appear as
`:name:xN` (`*` = you reacted); attachments as `[file N] name (size)`. Live edits,
deletes and reactions update in place. Scrolled-up views stay put when messages
arrive.

## Keys

| Key | Action |
|---|---|
| Ctrl+N / Ctrl+P | next / previous conversation |
| Alt+A | jump to an unread conversation (mentions first) |
| Ctrl+G | go to: type part of a name; `──Channels` then `──Users`; Up/Down, Enter, Esc |
| PageUp / PageDown | scroll; reaching the top loads older messages |
| Enter | send the line |
| Left, Right, Home, End, Delete, Backspace | edit the line |
| Up / Down | earlier / later sent messages |
| Esc | clear the line, or cancel an edit/reply; on an empty line, close the thread |
| Tab | **select mode** (below) |
| `/r text` | reply in the thread of the newest message |
| `/j name` | jump to a conversation |
| `/join [text]` | list public channels you have not joined; Enter joins |
| `/leave` | leave the current channel (asks y/n) |
| `/reconnect`, `/q` | retry live updates, quit |
| `//text` | send a message that starts with `/` |

**Select mode** (Tab; a yellow bar marks the chosen message; Esc or Tab leaves):

| Key | Action |
|---|---|
| Up / Down (or k / j) | choose a message; going past the top loads older ones |
| Enter or `t` | open the thread (replies in it go to the thread; Esc closes it) |
| `e` | edit your own single-line message into the input line, Enter saves |
| `d` | delete your own message (asks y/n) |
| `r` | reply to it (the status line shows who; Esc cancels) |
| `+` / `-` | add / remove your reaction (type the name, e.g. `+1`, `tada`) |
| `f` | download its attachment(s) |

Downloads go to `%USERPROFILE%\Downloads`. The name is sanitised (no path parts,
invalid or reserved Windows names fixed, length limited), an existing file is never
overwritten (`name (1).ext`), files over 100 MB are refused, and nothing is opened or
run.

## Behaviour

- **Network.** One open WebSocket plus requests only when you act; no polling.
  Reconnects with 1, 2, 4... up to 60 second waits, resumes without losing events,
  reloads if some may have been missed, stops after 10 failures or a 401/403/429
  (`/reconnect` retries).
- **Reading** marks a conversation viewed (when opened, and while messages arrive and
  you are active, at most every 5 seconds). `-ReadOnly` turns that off and blocks send,
  edit, delete, reactions, join, leave and starting new direct conversations.
- **Safety.** Control characters in server text are removed before display. The
  password is never printed or logged.
- **Trade-offs.** The program owns the window, so the terminal's own scrollback and
  mouse selection do not apply (use the terminal's Shift/Alt+select to copy). Very wide
  characters are estimated and may shift a column. Mouse-wheel scrolling and desktop
  notifications and sounds are not included. Edit supports single-line messages only. Reactions are shown by name, not
  as emoji.

## Drafts, refresh and recovery

- **Drafts are kept per conversation and per thread.** Text, cursor position, reply
  target and an in-progress edit stay together. Switching away saves them and coming
  back restores them; text typed in one conversation is never sent to another. If the
  thread or message a draft was for is deleted, the draft is not sent anywhere: the
  text goes into the input history (Up arrow) and a notice says so. Starting an edit
  or a reply while a different draft is in progress is refused instead of replacing it.
- **Opening a conversation needs its history.** If loading fails (for example HTTP
  503), you stay where you are, unread and mention counts are kept, and no
  "viewed" receipt is sent. Select it again to retry. A conversation is only marked
  viewed after its messages loaded, and the last confirmed view time is kept if the
  receipt fails.
- **Without live updates** (`-NoLive`, or while disconnected) a revisited conversation
  is refreshed from the server: the latest page is reconciled, so edits, deletions and
  new posts show up while older pages you already loaded are kept. There is still no
  background polling.
- **Failed live events** no longer vanish. A post from an author whose name cannot be
  looked up is shown with `?` and the name is retried a few times in the background of
  your own session; an event that cannot be applied triggers a refresh that retries
  with increasing waits and gives up after six tries with a message.
- **Saved password** is only tried after the server answers 401 to the saved session.
  Any other failure (403, 429, 5xx, timeout, certificate error) is reported, nothing
  is submitted, and the saved login is left alone.
- **Access removed.** When a refresh confirms you are no longer in the open
  conversation, its content, thread and drafts are dropped, unsent input moves to the
  history, and Town Square (or another conversation) opens. A failed refresh does not
  count as removal.
- **Logout** (`-Logout`) ends the saved session on its server and deletes the local
  file, reporting each step separately. If the server cannot be reached, the local login
  is still removed, a warning says the server session was not confirmed ended, and the
  exit code is 1.

## Running the regression tests

```powershell
pwsh -NoProfile -File .\tests\regression.ps1
```

The tests load the functions from `client.ps1` and use mocked REST responses, a fake
WebSocket, synthetic credentials and a temporary folder for session files. They
never touch your real saved login, the network or a server. The exit code is 0 when
everything passes.

## Testing status

Automated tests use mocked responses only (`tests/regression.ps1`). The author has used
the client by hand against one Mattermost 12 server in Windows Terminal. Other server
versions, terminals and platforms are untested; `-Logout` and the saved login need
Windows (DPAPI), and other systems ask for the login every time. Try edit and delete on
your own test messages first.

## License

MIT, see [LICENSE](LICENSE).
