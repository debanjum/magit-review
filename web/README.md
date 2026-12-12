# magit-review web

An optional, phone-first web app for magit-review.  From your phone (or
any browser) you can review commits, leave inline comments, read agents'
replies and resolve threads.  It's meant to run on your own machine and
be reached from your phone over Tailscale.

- **One source of truth.**  Every review read and write goes through
  `bin/magit-review --json`: the same storage, locking and anchoring as
  Emacs and agents use.  Commit lists and metadata come from read-only
  `git` commands.  The server never changes a repository: no commits,
  no checkouts, no ref updates.
- **Lean.**  One Bun file (`server.ts`) with no dependencies, plus plain
  HTML, CSS and JS in `public/`.  There's no build step.
- **Explicit allowlist.**  The server only serves the repositories you
  list.  Requests are addressed by repository id, and any path that
  doesn't resolve to an allowlisted repository is refused.

## Requirements

- [Bun](https://bun.sh) 1.1 or newer.
- Everything `bin/magit-review` needs: `emacs` and `git` on `PATH`, or
  `$MAGIT_REVIEW_EMACS` pointing at Emacs.

## Running it

```sh
bun web/server.ts --repo ~/src/project --repo ~/src/other
# magit-review web on http://127.0.0.1:7317
```

Open the printed URL.  With one repository the app goes straight to its
commits; with several it first lists them.

### Options

| Command line | Environment | Config file key | Default |
|---|---|---|---|
| `--repo PATH` (repeatable) | `MAGIT_REVIEW_WEB_REPOS` (paths joined by `:`) | `"repos": [...]` | none: at least one is required |
| `--host HOST` | `MAGIT_REVIEW_WEB_HOST` | `"host"` | `127.0.0.1` |
| `--port PORT` | `MAGIT_REVIEW_WEB_PORT` | `"port"` | `7317` |
| `--author NAME` | `MAGIT_REVIEW_WEB_AUTHOR` | `"author"` | each repo's `git config user.name` |
| `--allowed-host HOST` (repeatable) | | `"allowedHosts": [...]` | localhost, the bound host, `*.ts.net` |
| `--config FILE` | `MAGIT_REVIEW_WEB_CONFIG` | | `~/.config/magit-review/web.json` |
| | `MAGIT_REVIEW_BIN` | | `bin/magit-review` next to `web/` |
| | | `"contextLines"` | `3` |

**Precedence:** command line, then environment, then config file.  The
repository list isn't merged across sources: the first source that
gives any repositories wins.

Example `~/.config/magit-review/web.json`:

```json
{
  "repos": ["~/src/project", "~/src/other"],
  "port": 7317
}
```

The author name decides what counts as "my reply".  It's used for the
`●N ○M ✓` badges and the *Needs my reply* filters, so set `--author` if
your agents use a name that differs from your git `user.name`.

Review stores are found exactly as the CLI finds them, including git
config `magit-review.dir` and `$MAGIT_REVIEW_DIR` (see
[Store location](../CONTRIBUTING.md#store-location)).  So if you set
`$MAGIT_REVIEW_DIR`, set it for the server too.

## Security

The server binds to `127.0.0.1` by default, so nothing else on your
network can reach it.  On top of the repository allowlist:

- **Host check.**  Requests whose `Host` header isn't localhost, the bound
  host, a `*.ts.net` name or an `--allowed-host` are refused.  This
  blocks DNS-rebinding pages from reading your reviews.
- **CSRF.**  Every write needs an `X-Magit-Review: 1` header.  A page on
  another site can't send that header without a CORS preflight, which
  this server never approves.  Writes with a foreign `Origin` are
  refused as well.
- Request parameters are validated (commit and thread ids must be hex,
  line numbers positive), and the CLI is always run with explicit
  arguments, never through a shell.

There is no login.  Anyone who can reach the port can read and write
reviews for the allowlisted repositories.  Keep it on localhost and
reach it through Tailscale as described below.  If you bind to
`0.0.0.0`, add the names you'll use with `--allowed-host`, and only do
it on a network you trust.

## On your phone with Tailscale

Keep the server on `127.0.0.1` and let
[`tailscale serve`](https://tailscale.com/kb/1242/tailscale-serve) proxy
it with HTTPS inside your tailnet:

```sh
tailscale serve --bg 7317           # proxies https://<machine>.<tailnet>.ts.net -> 127.0.0.1:7317
tailscale serve status              # shows the URL
tailscale serve --https=443 off     # stops it again
```

- **Use `serve`, never `funnel`.**  `funnel` would put the app on the
  public internet.
- **Install it on Android.**  On your phone, open the `https://…ts.net`
  URL in Chrome and choose *⋮ → Add to Home screen* (or *Install
  app*).  It then opens full screen like an app (`display:
  standalone`).  HTTPS from `tailscale serve` is what lets Chrome
  install it.
- **Who can reach it.**  Only devices in your tailnet can reach the
  URL; Tailscale ACLs decide which ones.

## Keeping it running (macOS LaunchAgent, optional)

`examples/dev.magit-review.web.plist` is an example LaunchAgent; nothing
installs it for you.

1. Edit the paths: `bun`, this checkout, your repositories, and a `PATH`
   that contains `emacs` and `git`.  LaunchAgents don't read your shell
   profile.
2. Copy it to `~/Library/LaunchAgents/` and load it:

```sh
cp web/examples/dev.magit-review.web.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.magit-review.web.plist
launchctl kickstart -k gui/$(id -u)/dev.magit-review.web      # restart after changes
launchctl bootout gui/$(id -u)/dev.magit-review.web           # stop and unload
```

Logs go to `/tmp/magit-review-web.log`.  `tailscale serve --bg` keeps
proxying across reboots by itself.

## Using it

- **Commits.**  The commit list shows the newest commit first.  Each
  commit has the same badges as Magit:
  - `●N`: threads awaiting your reply
  - `○M`: threads waiting on others
  - `✓`: all resolved

  As in Magit, the list shows where the branch stands against its
  remote counterpart (its upstream, or else `origin/<branch>`).  That
  way you can tell which commits are still to be reviewed before you
  push, and from their badges, where each one's review stands.  The
  header says whether the branch is up to date, ahead, behind or
  diverged.  The commit the remote points at is labelled with its name
  (e.g. `origin/main`) when it is in the list, so the commits above
  it are the unpushed ones.  Unpushed commits that the label doesn't
  cover get an *unpushed* tag instead: all of them when the label
  isn't shown (the branch diverged, the remote's commit is further
  down, or a filter hides it).  The filters at the top are *All*,
  *Open* and *Needs my reply*.
- **Commit page.**  At the top: the full commit message, then a
  collapsible list of changed files with `+/−` counts.  Tap a file
  heading to collapse that file.  Long code lines scroll sideways inside
  the diff, while line numbers and comment threads stay on screen.
- **Commenting.**
  - Tap a line, then tap *Comment*.
  - Tap a second line first to comment on a range.  Ranges can span
    removed and added lines.
  - Use 💬 on a file heading for a file comment, or *Comment on commit*
    for the whole commit.

  Comments are written in a bottom sheet.  Drafts are kept on the
  device until you post or clear them.  On desktop, Ctrl/Cmd+Enter
  posts.
- **Threads.**  Threads have *Reply* and *Resolve*/*Reopen* buttons.
  The ⋯ menu on each comment has *Edit*, *Copy*, *Delete comment* and
  *Delete thread*.  Resolved threads start collapsed; tap a header to
  expand or collapse it.  Outdated threads have a badge and show the
  code they were originally about.  Links in comments are clickable.
- **▲ / ▼** jump between threads.  The chip next to them sets the scope:
  *All*, *Open*, or *Needs my reply*.  After the last thread in scope,
  ▼ previews the next older commit that has threads in scope; tap ▼
  again to open it at its first thread.  ▲ works the same way
  upwards.  Any other tap cancels the jump.
- **Live updates.**  When an agent replies, or Emacs writes, the open
  page updates within about a second, keeping your scroll position.  An
  open comment draft is never touched.

## Development

```sh
bun test web/test            # or: make test-web
bun web/tools/make-icons.ts  # regenerate the PNG icons from the SVG design
```

The server reads `public/` once at startup, so restart it after
changing the client or pulling a new version.  Pages that are open
reload themselves when they reconnect to a server with a different
client.

The tests start the real server against temporary repositories, with
your git config isolated.  All their review writes go through the real
CLI.
