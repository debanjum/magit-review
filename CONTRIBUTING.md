# Contributing to magit-review

Thanks for your interest!  This guide covers working on magit-review, how
it's built and why, and the full reference that the [README](README.md)
leaves out.

- [Development](#development)
- [Architecture](#architecture)
- [Reference](#reference): [Emacs](#emacs), [options](#options),
  [CLI](#cli), [store location](#store-location) and
  [store format](#store-format-v1)

## Development

```sh
make compile    # byte-compile with warnings as errors
make test       # ERT: core, CLI (spawns bin/magit-review), Magit UI in batch
make lint       # checkdoc and package-lint, failing on any finding
make test-web   # Bun integration tests for web/
```

The Makefile finds Magit and its dependencies in a straight.el build
tree (`~/.emacs.d/straight/build`, or `STRAIGHT_BUILD=...`), else among
the packages installed with package.el.  Set `MAGIT_LOAD_PATH="-L ..."`
to point it elsewhere.

`make lint` needs a current
[package-lint](https://github.com/purcell/package-lint): install it with
package.el, or pass `LINT_LOAD_PATH="-L /path/to/package-lint"`.

CI runs all of these on every push and pull request, on Emacs 30.1 and
31.1 (see `.github/workflows/ci.yml`).

A few conventions keep the project easy to change:

- `magit-review-core.el` must not depend on Magit.  The CLI loads it in
  `emacs -Q --batch`, where it has to start fast.
- Tests run against real temporary git repositories (see
  `test/magit-review-test-helpers.el`), and CLI tests spawn the real
  `bin/magit-review`.  Fake only external boundaries.
- Magit buffers are only ever decorated with overlays; their text never
  changes (see [Overlay-only rendering](#overlay-only-rendering)).
- Everything writes to the store through the core, under its lock.
  Nothing edits `.review/*.json` directly.

Files:

- `magit-review-core.el`: storage, locking, JSON, diff parsing, anchors,
  re-anchoring, CLI launcher and hook management.  It needs no Magit.
- `magit-review-cli.el` and `bin/magit-review`: the agent CLI and its
  launcher for checkouts.
- `magit-review.el`: the Magit UI, including rendering, commands, the
  compose buffer, log badges, live refresh and the thread list.
- `test/`: ERT suites for the core, the CLI and the Magit UI.
- `web/`: the optional web app.  It isn't part of the Emacs package.
- `.github/workflows/ci.yml`: continuous integration.

## Architecture

### One core, no daemon

```mermaid
flowchart LR
    ui["Magit UI<br/>magit-review.el"] --> core
    agents["Agents and scripts"] --> cli
    hook["git post-rewrite hook"] --> cli
    web["Web app<br/>web/server.ts"] --> cli
    cli["magit-review CLI<br/>magit-review-cli.el<br/>in emacs -Q --batch"] --> core
    core["magit-review-core.el<br/>store · locks · anchors · re-anchoring"] --> store[(".review/*.json")]
    core --> git[("git")]
```

Everything that reads or writes the store lives in
`magit-review-core.el`, which depends only on Emacs and git.  The Magit
UI loads it directly.  Every other client goes through the CLI:
a shell launcher (`bin/magit-review` in a checkout, or the one
`magit-review-install-cli` writes) runs `magit-review-cli.el` in
`emacs -Q --batch`, in about 0.1s per call.

Because the UI and the CLI share one implementation, they can't drift
apart on format, anchoring or locking.  There is no review daemon to
keep alive: Emacs, agents, git hooks and the web app coordinate only
through files on disk.  The web app is just another CLI client.  It runs
`magit-review --json` for every review read and write, and plain
read-only `git` for commit lists.

### Overlay-only rendering

Threads, fringe markers and log badges are overlays only.  The buffer
text never changes, so hunk staging, applying and reversing, region
selection, `magit-diff-refine-hunk` and section collapsing all behave as
before.  The test suite checks this, including reversing a hunk from a
revision buffer that has threads on it.  Threads in a collapsed hunk are
hidden along with it.

Overlays are rebuilt from `magit-refresh-buffer-hook` after every Magit
refresh.  When another process writes to the store, a timer
(`magit-review-poll-interval`, default 1 second) notices and re-renders
the visible review buffers.  That only touches overlays, so Magit
doesn't refresh.

The price is that point can't enter a thread and its text can't be
selected.  The thread buffer (`; v`) shows a thread as real text instead.

### Why the store lives in the worktree

By default the store is a plain `.review/` directory at the top of the
worktree.  On first use, `/.review/` is added to `.git/info/exclude`.
That file is local and never committed, so `.gitignore` is left alone and
`git status`, `git add -A` and `git stash -u` all ignore the store.

It lives there rather than in `.git/review/` because agents need to
reach it:

- **Agent sandboxes protect `.git/`.**  Recent Codex releases keep `.git/`
  read-only in workspace-write mode, and other agents commonly gate writes
  there behind extra permission prompts.  A store inside `.git/` would get
  in the way of the agents this tool exists for.  `.review/` is an
  ordinary workspace path.
- **It's easy to find.**  Agents and people can `ls .review` and read
  its README, and jump to the files from dired.
- **It doesn't clutter searches.**  ripgrep and most agent search tools
  respect `info/exclude`, so review JSON doesn't show up in code
  searches.

The trade-offs:

- **`git clean -x` deletes it** (including `-fdx` and `-X`); plain
  `git clean -fd` does not.
- **Each linked worktree has its own `.review/`.**  This matches the
  single-checkout workflow.

If either of these is a problem, or an agent's sandbox may only write to
a specific directory outside your repositories, keep stores outside
instead; see [Store location](#store-location).

### Locking and concurrency

Every write is a read-modify-write under a repository-wide lock: a
`.lock` directory in the store, taken with `mkdir`, which is atomic
across processes.  The lock records its owner (host, process id and a
random token).  A lock whose owner process has died on this host is
broken at once; any other lock is treated as stale after 60 seconds.
Breakers serialize on a short-lived `.lock.break` lock and only remove
the lock if it still carries the owner token they found stale, so a lock
that was released and taken again in the meantime is never touched.

Files are replaced by writing a temp file in the store and renaming it
over the target, so readers (Emacs, an agent running `cat`, or another
CLI call) only ever see a complete old or new file.  Parallel agents
can't clobber each other's writes.  The tests run 8 concurrent CLI
writers against one thread and check that every reply lands.

Reading the JSON directly is always safe.  Writes should go through the
CLI.

### Amend and rebase

When commit `X` is rewritten into `X'`, every review whose tip (or, for
ranges, base) is `X` moves to `X'`.  Each anchored range is then mapped
through `git diff -U0` between the old and new version of the same file:

- tip-side lines map through `X:path` → `X':path`
- base-side lines map through `X^:path` → `X'^:path`
- renames are followed

Lines that only moved are shifted, and the thread stays current.  A thread
becomes *outdated* only if one of its own lines changed or was deleted, or
something was inserted inside a multi-line range.  Outdated threads keep
their best-guess position and show the code they were originally about.
When commits are squashed, their threads are merged into one review.

How rewrites are detected:

1. **With the hook** (`magit-review install-hook`): git's `post-rewrite`
   hook passes old→new pairs straight to `magit-review reanchor --stdin`.
   This is exact, and covers `commit --amend`, `rebase` (including
   `--autosquash`, fixups and squashes) and Magit's commands built on
   them.  The installer respects `core.hooksPath`.  It won't overwrite a
   hook it didn't create unless you pass `--force` (or `C-u` in Emacs),
   and then it appends its block.
2. **Without the hook**: whenever HEAD changes, Emacs checks for reviewed
   commits that no ref reaches anymore.  It matches each one to the commit
   on HEAD or a branch with the same author, author date and, to break
   ties, subject.  Amend and rebase keep all three.
   `magit-review reanchor` (no arguments) runs the same check for agents
   and scripts.  If a match is ambiguous, nothing moves; run
   `magit-review reanchor --from OLD --to NEW` (or `C-u ; R`) instead.

## Reference

### Emacs

Enable `magit-review-mode`, then open any commit (`RET` on a commit,
`magit-show-commit`) or range diff (`d r` with `A..B`).  The buffer shows
a `Review:` summary above the diff, and each thread appears below the
line it is anchored to.

| Key | Command | |
|-----|---------|---|
| `;` | `magit-review-dispatch` | Review menu (Transient) |
| `; ;` | `magit-review-comment` | Comment on the region, line, hunk (on its `@@` heading), file (on its heading) or commit (anywhere else) |
| `; f` / `; c` | `magit-review-comment-file` / `-commit` | Comment on the file or on the whole commit/range |
| `; r` | `magit-review-reply` | Reply to the thread at point |
| `; x` | `magit-review-toggle-resolved` | Resolve or reopen |
| `; e` / `; k` | `magit-review-edit` / `magit-review-delete` | Edit or delete a comment or a whole thread |
| `; TAB` | `magit-review-toggle-thread` | Expand or collapse a thread (resolved threads start collapsed) |
| `; v` | `magit-review-view-thread` | Open the thread in a read-only buffer as real text (see below); clicking a thread's header does the same |
| `; w` | `magit-review-copy-comment` | Copy a comment's body to the kill ring (asks which if there are several, defaulting to the latest) |
| `; o` | `magit-review-open-link` | Open a URL or existing file path mentioned in the thread (asks which if there are several) |
| `; t` | `magit-review-toggle-display` | Hide or show all threads (hidden threads show as `[N threads]`) |
| `}` / `{` | `magit-review-next-thread` / `-previous-thread` | Next or previous thread in the current scope, continuing into adjacent reviewed commits (see below) |
| `; s` | `magit-review-cycle-navigation-scope` | Cycle the navigation scope: `all` → `open` → `needs my reply` |
| `; l` | `magit-review-list` | List open threads in the repo (`RET` visits, `x` resolves, `a` shows resolved too, `r` shows only threads awaiting your reply) |
| `; i` | `magit-review-store-info` | Show where this repository's review store lives and which setting chose it |
| `; R` | `magit-review-reanchor` | Carry threads of rewritten commits forward now (`C-u` asks for the old and new commit) |
| `; H` | `magit-review-install-hook` | Install the post-rewrite hook |

Point is "on" a thread when it is on any line the thread covers.  If
several threads are there, you're asked which one you mean.  Any line kind
can be commented on: added, removed or context.  A region may span removed
and added lines, and then it anchors to both sides.

Comments are written in a separate buffer: Markdown mode if it's
available, otherwise text mode.  Press `C-c C-c` to submit and `C-c C-k`
to cancel.

Long comment lines are wrapped to fit the window, and re-wrapped when the
window is resized.  Only prose is wrapped: fenced and indented code blocks
and Markdown tables are shown verbatim.  List items wrap with a hanging
indent and blockquotes keep their `>`.  Line breaks the author wrote are
always kept; wrapping only splits lines that are too long.

Log and status buffers show a badge after each reviewed commit's hash.
It uses the same rule as `magit-review threads --needs-reply`:

- `●N` (highlighted): N open threads await your reply, because someone
  else wrote the latest comment.
- `○M` (muted): M open threads where you wrote last, waiting on an agent
  or a colleague.
- `●N ○M`: the commit has both kinds.
- `✓`: every thread is resolved.

Hover over a badge to see the counts spelled out.  "You" is
`magit-review-author`, or git's `user.name` if that isn't set.

#### Moving across commits

`}` and `{` visit the threads in `magit-review-navigation-scope`:

- `all` (default): every thread.  Resolved threads are included; they
  are collapsed, so they're quick to pass.
- `open`: only open threads.
- `needs-reply`: only open threads whose latest comment isn't yours.
  This is the same rule as the `●` badge and `threads --needs-reply`.

Cycle the scope with `; s`; the menu shows the current value.  It
applies everywhere: within a commit and when moving between commits.

In a commit buffer, pressing `}` after the last thread in scope doesn't
move.  Instead, the echo area previews the next reviewed commit that has
threads in scope, for example
`Next commit: 9d810a7 ●1  Add b file — press } again to open it`.
Pressing the same key again right away (as the very next command) opens
that commit in the revision buffer at its first thread in scope.  `{`
works the same way upward: it opens the previous commit at its last
thread in scope.  Any other command in between cancels the jump, and the
next press previews again.

Commits are ordered as in Magit's log and status buffers: newest first,
following history reachable from HEAD and your branches.  So `}` moves
down to older commits and `{` up to newer ones.  Commits without
threads in scope are skipped.  Range diff buffers (`A..B`) don't cross
into other commits: `{` and `}` stop at the range's first and last
thread.

#### Reading and copying threads

Inline threads are overlays, so point can't move into them and you can't
select their text.  Instead:

- **Click links.**  In inline threads, URLs (`https://`, `http://`,
  `file://`) and paths to files that exist (absolute, `~/…`, or relative
  to the repo, optionally with `:LINE`) are underlined.  `mouse-1` or
  `mouse-2` opens them: URLs in your browser, files in Emacs at the
  line.  `; o` does the same from the keyboard.
- **Click the header** (`┌─ ● open · <id>`) to open the thread buffer.
- **`; v` thread buffer.**  This shows the snippet and every comment as
  real text, in `markdown-view-mode` if it's available (otherwise
  read-only `text-mode`).  You can move, search, drag-select and copy
  normally, and links work there too.  Keys:

  | Key | Action |
  |-----|--------|
  | `r` | reply |
  | `x` | resolve / reopen |
  | `e` | edit the comment at point |
  | `k` | delete |
  | `w` | copy the comment at point |
  | `o` / `RET` | open the link at point, or choose one from the thread |
  | `n` / `p` | next / previous comment |
  | `g` | reload |
  | `q` | quit and restore your windows |

  The buffer updates on its own when the thread changes, whether you
  change it or an agent does.

#### Reloading after an update

package.el reloads magit-review when it upgrades it.  After updating it
any other way (pulling a clone, `straight-rebuild-package`, …), run
`M-x magit-review-reload` in your running Emacs.  It loads the newest
code, rebuilds the keymaps and the `;` menu, clears cached badge counts,
restarts live refresh, and re-renders every open Magit and thread
buffer.

### Options

Customize them with `M-x customize-group RET magit-review`.

- `magit-review-author`: your name for comments (defaults to git's
  `user.name`).
- `magit-review-show-resolved`: how resolved threads show in diff
  buffers: `collapsed` (default), `t` or `nil`.
- `magit-review-navigation-scope`: which threads `}` and `{` visit:
  `all` (default), `open` or `needs-reply`.
- `magit-review-store-directory`: `nil` (default; defers to git config,
  then `in-repo`), `in-repo`, or a base directory for external stores
  (see [Store location](#store-location)).
- `magit-review-wrap-width`: `window` (default) fits comments to the
  window, an integer N caps rows at N columns, and `nil` disables
  wrapping.
- `magit-review-indent`: columns to indent inline threads (default 2).
- `magit-review-log-counts`: whether log and status buffers show badges
  (default `t`).
- `magit-review-auto-reanchor`: whether to detect amended and rebased
  commits when HEAD changes and carry their threads forward, for
  repositories without the hook (default `t`).
- `magit-review-poll-interval`: seconds between checks for changes by
  other processes; `nil` disables live refresh (default 1).
- `magit-review-edit-major-mode`: major mode for the compose buffer
  (default: `markdown-mode` if available, else `text-mode`).
- `magit-review-cli-program`: where `magit-review-install-cli` writes
  the command line launcher, and what installed hooks run (default
  `~/.local/bin/magit-review`).
- `magit-review-git-executable`: the git program (default `"git"`).
- `magit-review-lock-timeout`: seconds to wait for the store lock
  (default 10).
- `magit-review-lock-stale-seconds`: age after which a leftover lock is
  treated as stale (default 60).

### CLI

Run `magit-review help` for the built-in summary.

```
magit-review [-C DIR] [--json] [--store-dir DIR] COMMAND [ARGS]

list                         reviews with open/resolved/outdated counts
threads [TARGET] [--status open|resolved|all] [--all] [--needs-reply]
show THREAD [--context N] [--max-lines N]
                             thread plus what it is about (see below)
diff [TARGET]                numbered diff with threads inline
comment TARGET [--file PATH [--line N | --lines A-B] [--old]] BODY
reply THREAD BODY            resolve THREAD [BODY]     reopen THREAD [BODY]
edit COMMENT BODY            delete THREAD|COMMENT
reanchor [--from OLD --to NEW | --stdin]
install-hook [--force]       uninstall-hook            path
BODY: -m TEXT | --body-file FILE | --stdin
```

- `TARGET` is a commit (`HEAD`, `abc123`) or a range (`A..B`, `A...B`).
  A one-commit range such as `X^..X` is the same review as `X`.
- Thread and comment ids can be shortened to any unique prefix of at least
  4 characters.
- The author comes from `--author`, then `$MAGIT_REVIEW_AUTHOR`, then
  `git config user.name`.  Agents should always pass `--author`.
- Line numbers refer to the new side (the tip) by default.  Use `--old`
  for removed lines.  Prefix an endpoint to choose its side, for a range
  from a removed line to an added one: `--lines old:12-new:14`.
  `magit-review diff` prints both columns, so agents don't have to count
  lines.
- `threads --needs-reply` keeps only threads whose latest comment is by
  someone other than you.  "You" is taken from `--author`, then
  `$MAGIT_REVIEW_AUTHOR`, then `git config user.name`, and names compare
  case-insensitively.  After a few review rounds this skips everything
  you've already answered: a thread drops off once you reply and comes
  back when someone else does.  It combines with `TARGET` and
  `--status` (open by default).  In `--json` output each thread also
  carries `last_author`.
- `show` is self-contained, so agents don't need a separate `git show`.
  What it adds depends on what the thread is anchored to:
  - **A line or region:** the surrounding diff, with anchored lines marked
    `>` (or the file's content, if the lines aren't in the diff).  JSON:
    `context_kind` is `"diff"` or `"file"`, with the lines in `context`.
  - **A file:** the file's status and `+/-` totals, then its hunks with
    line numbers, up to `--max-lines` diff lines (default 120; `0` means
    no limit).  Past the budget, the remaining hunks keep their header
    and counts, so the overall shape of the change is still visible.
    JSON: `context_kind` is `"file_diff"`, and `file` holds `status`,
    `added`, `deleted`, `truncated` and `hunks` (each with its header,
    ranges, counts and `lines`).
  - **A commit or range:** the full message of every commit and the
    diffstat.  JSON: `context_kind` is `"commit"`, and `commit` holds
    `commits` (`sha`, `author`, `author_date`, `subject`, `message`),
    `stat` (per file `status`, `added`, `deleted`, `binary`),
    `files_changed`, `insertions` and `deletions`.
- With `--json`, every command prints JSON.  Exit codes: `0` ok, `1`
  error, `2` usage error.

### Store layout

By default each worktree keeps its threads in `<worktree>/.review/`.
[Store location](#store-location) moves them elsewhere.

```
<store>/
  README.md                         format notes for anyone who finds the folder
  <commit-sha>.json                 threads on one commit
  <base-sha>..<tip-sha>.json        threads on a range
  .lock/                            exists only while a write is in progress
```

### Store location

The location is either `in-repo` (the default `.review/` described above)
or a **base directory**, given as an absolute or `~/` path.  Under a base
directory, each repository gets its own subdirectory:

```
~/.emacs.d/magit-review/
  magit-review-3f2a9c1b0e/      <name>-<hash>, one per repository
  proj-81c0d24a77/
  proj-5e19b3f0c2/              a different repository also named "proj"
```

- The name comes from the repository's directory, so the folder is easy
  to recognise.
- The hash is of the repository's absolute git directory (after
  resolving symlinks).  Two repositories with the same name never
  collide, and every linked worktree of a repository shares its store.
  Threads are per commit, and commits are shared across worktrees.
- Each store's `README.md` records which repository it belongs to.
- `.git/info/exclude` is only touched when the store is inside the
  worktree.

These settings choose the location, highest precedence first:

| Setting | Seen by | Typical use |
|---------|---------|-------------|
| `--store-dir DIR` | that CLI call | one-off overrides, scripts |
| `$MAGIT_REVIEW_DIR` | any process with it in its environment | an agent sandbox that may only write to one path |
| git config `magit-review.dir` | Emacs, the CLI, git hooks | **recommended**; repo-local config beats global, as usual in git |
| `magit-review-store-directory` (Emacs option) | Emacs, and processes Emacs starts | Emacs-only setups |
| `$MAGIT_REVIEW_DEFAULT_DIR` | processes started by Emacs | set by Emacs from the option above, not by hand |
| default | | `in-repo` |

Prefer git config.  It's the one setting Emacs, `emacs -Q --batch` (the
CLI) and git hooks all read, so nothing can drift:

```sh
git config --global magit-review.dir ~/.emacs.d/magit-review   # all repos
git config magit-review.dir in-repo                            # but keep this one in-repo
git config magit-review.dir ~/agent-sandbox/reviews            # or this one elsewhere
magit-review path                    # where this repo's store is
magit-review --json path             # ...and which setting decided it
```

`M-x magit-review-store-info` (`; i`) shows the same in Emacs.

**The Emacs option alone can drift.**  The CLI runs `emacs -Q` and never
reads your `init.el`, so it can't see `magit-review-store-directory`.  To
cover most cases, Emacs exports the option as `$MAGIT_REVIEW_DEFAULT_DIR`
to every process it starts: git hooks run by Magit, and agents launched
inside Emacs (vterm, agent-shell, …).  Agents and git commands started
from another terminal don't get it, so use git config if you work that
way.

**The hook.**  `install-hook` (or `; H`) checks where the location came
from.  If git config or the default decided it, the hook reads git
config itself whenever it runs.  If `--store-dir`, `$MAGIT_REVIEW_DIR` or
the Emacs option decided it, the hook may run without that setting, so
the location is written into the hook as `--store-dir`.  In that case,
re-run `install-hook` after changing the location.

**Trade-offs of external stores:**

- They survive `git clean -x`.
- They're shared by all linked worktrees.
- They can live in a directory an agent sandbox is allowed to write to.
- But they are no longer next to the code: `ls .review` won't find
  them.  Use `magit-review path` instead.
- If you move or rename a repository, its git directory changes, so it
  gets a new, empty store.  Move the old one over as described below.

#### Moving a store

Find the old location before changing the setting, then copy the review
files across while nothing is writing:

```sh
old=$(magit-review path)                              # current store
git config --global magit-review.dir ~/.emacs.d/magit-review
new=$(magit-review path)                              # new store
mkdir -p "$new" && cp -p "$old"/*.json "$new"/ && rm -r "$old"
```

The JSON files are self-contained, and the store's README is recreated
on the next write.  When moving out of the worktree, the old
`/.review/` line in `.git/info/exclude` is harmless; delete it if you
like.  To move back, do the same in reverse.  To carry a store over
after moving a repository, use `magit-review --store-dir <base> path`
from the new location to find the destination.  The old store is the
`<name>-<hash>` directory whose README names the old path.

### Store format (v1)

```jsonc
{
  "version": 1,
  "target": {
    "type": "commit",            // or "range"
    "tip": "<sha>",
    "base": "<sha>",             // the first parent for commits (null for a root commit)
    "subject": "Fix parser"
  },
  "threads": [
    {
      "id": "3f9a1c2e",
      "status": "open",          // "open" | "resolved"
      "outdated": false,         // true once the anchored lines changed in a rewrite
      "anchor": {
        "kind": "line",          // "line" | "file" | "commit"
        "path": "src/parser.el", // path at the tip
        "old_path": "src/parser.el", // path at the base (differs after renames)
        "old": {"start": 41, "end": 41},  // base-side lines, or null
        "new": {"start": 41, "end": 42}   // tip-side lines, or null
      },
      "snippet": ["-    (when tok", "+    (when-let* ((tok tok)"],
      "created_at": "2026-12-07T14:03:22Z",
      "updated_at": "2026-12-07T15:10:02Z",
      "resolved_by": null, "resolved_at": null,
      "comments": [
        {"id": "a1b2c3d4", "author": "Kali", "body": "markdown…",
         "created_at": "…", "edited_at": null}
      ],
      "history": [
        {"event": "reanchored", "from": "<old sha>", "to": "<new sha>",
         "at": "…", "outdated": false}
      ]
    }
  ],
  "updated_at": "…"
}
```

A line anchor has an `old` range, a `new` range, or both:

- an added line has only `new`
- a removed line has only `old`
- a context line, or a region that crosses sides, has both

### Limits

- **Uncommitted changes can't be reviewed.**  Staged and unstaged diffs
  have no stable identity, so threads only render in commit and
  commit-range buffers.
- **Merge commits** support commit- and file-level threads.  Magit shows
  their combined diff, which has no single old side, so line threads
  aren't available.
- **A thread on a line outside the visible diff** is listed under its
  file's heading with its line number.  This happens when an agent
  anchors to unchanged code, or when a rewrite moved the line out of
  the hunk.  A thread on a file that isn't shown at all (for example
  under a file filter) goes above the diff.
- **Terminal frames** show no fringe markers.  Threads render normally.

## License

Contributions are accepted under the Apache License 2.0; see
[LICENSE](LICENSE).
