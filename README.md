# magit-review

**Review your AI agent's commits before you push them.**

magit-review brings local, per-commit code review to Magit.  You and your
coding agents (Claude Code, Codex,
[Pipali](https://github.com/khoj-ai/pipali)) leave threaded inline
comments on commits and commit ranges.  Threads render right inside
Magit's diff buffers and on your phone, and they follow your commits
through `git commit --amend` and `git rebase`.  Everything is plain JSON
in a hidden `.review/` directory: no hosted service, no account, no
daemon.

![A Magit revision buffer with an open review thread under the changed lines: the reviewer's question and Claude's reply](docs/images/emacs-threads.png)

## Why

Pull requests are built for reviewing code *after* you push it.  With
coding agents you need a review loop *before* you push.  Otherwise
external reviewers become first-pass editors for code you haven't really
read, and you end up maintaining code you don't fully understand.

```text
  Agent commits ──► You review in Magit / phone ──► git push
        ▲                        │
        │  amend / rebase        │ inline threads
        │  (threads follow)      ▼
        └───────── Agent replies & fixes via CLI
```

- **Understand what you ship.**  Read each commit, question assumptions
  right where they are, and have your agent answer in the thread or fix
  the commit.
- **Iterate privately.**  Threads live only on your machine.  Your agent
  amends and rebases freely, and each thread stays attached to the code
  it's about.
- **Publish deliberate commits.**  By the time you push, reviewers see
  clean, intentional commits you stand behind, not a rough draft.

## Install

You need Emacs 30.1 or newer, Magit 4 with Transient, and git 2.20 or
newer.

**1. The package.**  Install it from GitHub with `straight.el`:

```elisp
(use-package magit-review
  :straight (magit-review :type git :host github :repo "debanjum/magit-review")
  :after magit
  :config (magit-review-mode 1))
```

Elpaca and `package-vc-install` work too.  Once magit-review is on MELPA,
so will `:ensure t`.

**2. The command line tool.**  Your agents, scripts and the git hook use
the `magit-review` command.  Run `M-x magit-review-install-cli` once: it
writes a small launcher to `~/.local/bin/magit-review` (see
`magit-review-cli-program`).  Make sure that directory is on your `PATH`
and on your agents' `PATH`.  The launcher runs the installed package, so
it stays in step with Emacs and keeps working across package upgrades.

**3. The git hook (optional).**  In each repository, a `post-rewrite`
hook carries threads through amend and rebase as they happen.  Without
it, the same happens lazily the next time Emacs or the CLI notices a
rewritten commit.

```sh
magit-review install-hook        # or M-x magit-review-install-hook
```

## Review in Emacs

![A Magit log with review badges next to commits: ●1 for threads awaiting your reply, ○1 for threads waiting on others, ✓ once every thread is resolved](docs/images/emacs-log-badges.png)

Open a commit (`RET` on it in a log, or `magit-show-commit`) or a range
diff (`d r` with `A..B`), then press `;` for the review menu.

| Key | Action |
|-----|--------|
| `;` | Review menu |
| `; ;` | Comment on the region, line, hunk, file or commit at point |
| `; r` | Reply to the thread at point |
| `; x` | Resolve or reopen it |
| `}` / `{` | Next / previous thread, continuing into neighbouring reviewed commits |
| `; s` | Choose which threads `}` and `{` visit: all, open, or awaiting your reply |
| `; v` | Open the thread as plain text to select, copy and follow links |
| `; l` | List the repository's open threads (`r` keeps those awaiting your reply) |

Log and status buffers badge every reviewed commit, so you can scan a
stack of commits for what still needs you:

| Badge | Meaning |
|-------|---------|
| `●N` | N open threads are waiting on **you**: someone else wrote last |
| `○M` | M open threads are waiting on an agent or colleague: you wrote last |
| `✓` | Every thread is resolved |

Comments are Markdown, written in their own buffer (`C-c C-c` posts).
When an agent writes, visible review buffers update within a second.
Every key and option is in the [reference](CONTRIBUTING.md#emacs).

## Bring in your agents

Agents work on the same threads through the CLI.  Paste this into your
agent's instructions (`AGENTS.md`, `CLAUDE.md`):

```text
Code review threads for this repo live in .review/ and are managed with
the magit-review CLI.

- Run `magit-review threads --needs-reply --author <your-name>` to see
  open threads waiting on you, and `magit-review show <id>` for context.
- After addressing a thread, reply with
  `magit-review reply <id> --author <your-name> -m "..."`.
  Resolve it only if asked to.
- To review a commit, run `magit-review diff <rev>` for line numbers, then
  `magit-review comment <rev> --file <path> --line <n> --author <your-name> -m "..."`.
- Use `--json` when parsing output.  Don't edit `.review/*.json` by hand.
```

## Review from your phone

Your agents keep working when you step away from your desk, and so can
your review.  The phone-first web app in [`web/`](web/) lets you read
each commit's diff, comment on lines and ranges, read your agents'
replies and resolve threads from your phone, over
[Tailscale](https://tailscale.com).  It runs on your own machine and
does every review read and write through the `magit-review` CLI, so
Emacs, your agents and your phone share one store.  When an agent
replies, the open page updates within a second.

<p align="center">
  <img src="docs/images/web-phone-log.png" width="320" alt="Commit list in the web app on a phone, showing review badges and All, Open, and Needs my reply filters">
  &nbsp;&nbsp;&nbsp;
  <img src="docs/images/web-phone.png" width="320" alt="The web app on a phone: a commit's diff with an open thread, the reviewer's question, Claude's reply, and Reply and Resolve buttons">
</p>

From a clone of this repository (straight.el keeps one in
`~/.emacs.d/straight/repos/magit-review`), with [Bun](https://bun.sh) 1.1
or newer:

```sh
bun web/server.ts --repo ~/src/project   # http://127.0.0.1:7317
tailscale serve --bg 7317                # https://<machine>.<tailnet>.ts.net
```

Open that `https://` address on your phone and add it to your home
screen.  There's no login, so keep the server on localhost and reach it
only through your tailnet: `tailscale serve`, never `funnel`.
[web/README.md](web/README.md) covers configuration, security, the
home-screen install and keeping the server running.

## Learn more

[CONTRIBUTING.md](CONTRIBUTING.md) explains how magit-review works and why
(the `.review/` store, overlay-only rendering, the shared daemonless
core, locking and re-anchoring) and holds the full reference: every key,
CLI command and JSON shape, where stores live, the file format and every
option.

## License

Copyright (C) 2026 Debanjum.  Licensed under the Apache License,
Version 2.0.  See [LICENSE](LICENSE).
