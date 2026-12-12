// magit-review web: a small, phone-first review UI for magit-review stores.
//
// All review reads and writes go through `bin/magit-review --json`, so
// storage, locking and anchoring stay in one place.  Commit lists and
// metadata come from read-only git commands.  The server never runs a
// git command that changes a repository.
//
// Run: bun web/server.ts --repo ~/code/project [--host 127.0.0.1] [--port 7317]
// See web/README.md.

import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, join, resolve } from "node:path";

// ---------------------------------------------------------------- config

export type Config = {
  host: string;
  port: number;
  repos: string[];
  author?: string;
  allowedHosts: string[];
  cli: string;
  contextLines: number;
};

const HERE = dirname(new URL(import.meta.url).pathname);
const PUBLIC = join(HERE, "public");
const DEFAULT_PORT = 7317;
const DEFAULT_CONFIG = join(homedir(), ".config", "magit-review", "web.json");

function expandHome(p: string): string {
  return p === "~" ? homedir() : p.startsWith("~/") ? join(homedir(), p.slice(2)) : p;
}

function usage(): never {
  console.log(`Usage: bun web/server.ts [options]

  --repo PATH          Allow a repository (repeatable).  Required, unless
                       given by $MAGIT_REVIEW_WEB_REPOS or the config file.
  --host HOST          Interface to bind (default 127.0.0.1)
  --port PORT          Port (default ${DEFAULT_PORT})
  --author NAME        Name for your comments (default: git user.name)
  --allowed-host HOST  Extra Host header to accept (repeatable)
  --config FILE        JSON config (default ~/.config/magit-review/web.json)

Environment: MAGIT_REVIEW_WEB_REPOS (paths separated by ':'),
MAGIT_REVIEW_WEB_HOST, MAGIT_REVIEW_WEB_PORT, MAGIT_REVIEW_WEB_AUTHOR,
MAGIT_REVIEW_WEB_CONFIG, MAGIT_REVIEW_BIN (path to bin/magit-review).
Precedence: command line, then environment, then config file.`);
  process.exit(0);
}

export function loadConfig(argv: string[], env: Record<string, string | undefined>): Config {
  const flags: Record<string, string[]> = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") usage();
    const m = arg.match(/^--([a-z-]+)(?:=(.*))?$/);
    if (!m) throw new Error(`Unexpected argument: ${arg}`);
    const value = m[2] ?? argv[++i];
    if (value === undefined) throw new Error(`--${m[1]} needs a value`);
    (flags[m[1]] ??= []).push(value);
  }
  const known = ["repo", "host", "port", "author", "allowed-host", "config"];
  for (const k of Object.keys(flags))
    if (!known.includes(k)) throw new Error(`Unknown option --${k}`);

  const configPath = flags.config?.[0] ?? env.MAGIT_REVIEW_WEB_CONFIG ?? DEFAULT_CONFIG;
  let file: any = {};
  if (existsSync(expandHome(configPath))) {
    file = JSON.parse(readFileSync(expandHome(configPath), "utf8"));
  } else if (flags.config || env.MAGIT_REVIEW_WEB_CONFIG) {
    throw new Error(`Config file not found: ${configPath}`);
  }

  const envRepos = env.MAGIT_REVIEW_WEB_REPOS?.split(":").filter(Boolean);
  const repos = flags.repo ?? (envRepos?.length ? envRepos : undefined) ?? file.repos ?? [];
  const port = Number(flags.port?.[0] ?? env.MAGIT_REVIEW_WEB_PORT ?? file.port ?? DEFAULT_PORT);
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error(`Bad port: ${port}`);
  return {
    host: flags.host?.[0] ?? env.MAGIT_REVIEW_WEB_HOST ?? file.host ?? "127.0.0.1",
    port,
    repos: repos.map(expandHome),
    author: flags.author?.[0] ?? env.MAGIT_REVIEW_WEB_AUTHOR ?? file.author,
    allowedHosts: [...(flags["allowed-host"] ?? []), ...(file.allowedHosts ?? [])],
    cli: env.MAGIT_REVIEW_BIN ?? resolve(HERE, "..", "bin", "magit-review"),
    contextLines: Number(file.contextLines ?? 3),
  };
}

// ---------------------------------------------------------------- processes

export class HttpError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

async function run(cmd: string[], cwd: string, input?: string) {
  const proc = Bun.spawn(cmd, {
    cwd,
    stdin: input === undefined ? "ignore" : new Response(input),
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_TERMINAL_PROMPT: "0" },
  });
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  return { stdout, stderr, code };
}

/** Read-only git.  Callers pass only validated arguments. */
async function git(repo: Repo, args: string[]): Promise<string> {
  const r = await run(["git", "--no-pager", "-c", "core.quotePath=false", ...args], repo.path);
  if (r.code !== 0) throw new HttpError(500, `git ${args[0]} failed: ${r.stderr.trim()}`);
  return r.stdout;
}

async function gitMaybe(repo: Repo, args: string[]): Promise<string | null> {
  const r = await run(["git", "--no-pager", ...args], repo.path);
  return r.code === 0 ? r.stdout.trim() : null;
}

/** The single source of truth for reviews: bin/magit-review --json. */
async function cli(config: Config, repo: Repo, args: string[], input?: string): Promise<any> {
  const r = await run([config.cli, "-C", repo.path, "--json", ...args], repo.path, input);
  if (r.code !== 0) {
    const msg = r.stderr.trim().replace(/^magit-review: /, "").split("\n")[0] || "magit-review failed";
    throw new HttpError(r.code === 2 ? 400 : 422, msg);
  }
  const out = r.stdout.trim();
  return out ? JSON.parse(out) : null;
}

// ---------------------------------------------------------------- repos

export type Repo = { id: string; name: string; path: string; me: string };

async function resolveRepo(path: string, author?: string): Promise<Repo> {
  const abs = resolve(expandHome(path));
  if (!existsSync(abs)) throw new Error(`Repository not found: ${path}`);
  const top = await run(["git", "rev-parse", "--show-toplevel"], abs);
  if (top.code !== 0) throw new Error(`Not a git repository: ${path}`);
  const real = realpathSync(top.stdout.trim());
  const name = basename(real);
  const id = `${name.replace(/[^A-Za-z0-9._-]/g, "_")}-${createHash("sha1").update(real).digest("hex").slice(0, 6)}`;
  const user = await run(["git", "config", "user.name"], real);
  return { id, name, path: real, me: author ?? (user.stdout.trim() || "me") };
}

function findRepo(repos: Repo[], key: string): Repo {
  const byId = repos.find((r) => r.id === key);
  if (byId) return byId;
  // A path is accepted only if it resolves to an allowlisted repository.
  if (key.includes("/")) {
    try {
      const real = realpathSync(resolve(expandHome(key)));
      const hit = repos.find((r) => r.path === real);
      if (hit) return hit;
    } catch {}
  }
  throw new HttpError(403, "Repository is not in the allowlist");
}

// ---------------------------------------------------------------- validation

const HEX = /^[0-9a-f]{4,64}$/;

function hex(value: unknown, what: string): string {
  if (typeof value !== "string" || !HEX.test(value)) throw new HttpError(400, `Invalid ${what}`);
  return value;
}

function lineNo(value: unknown, what: string): number {
  if (!Number.isInteger(value) || (value as number) < 1) throw new HttpError(400, `Invalid ${what}`);
  return value as number;
}

function side(value: unknown): "old" | "new" {
  if (value === undefined || value === "new") return "new";
  if (value === "old") return "old";
  throw new HttpError(400, "Invalid side");
}

function body(value: unknown, optional = false): string | undefined {
  if (optional && (value === undefined || value === null || value === "")) return undefined;
  if (typeof value !== "string" || !value.trim()) throw new HttpError(400, "Comment is empty");
  if (value.length > 200_000) throw new HttpError(400, "Comment is too long");
  return value;
}

// ---------------------------------------------------------------- data

function awaitingReply(thread: any, me: string): boolean {
  const last = thread.comments?.[thread.comments.length - 1]?.author ?? "";
  return last.toLowerCase() !== me.toLowerCase();
}

/** Badge counts per reviewed commit, by the `--needs-reply' rule. */
function countsByCommit(threads: any[], me: string) {
  const counts: Record<string, { awaiting: number; waiting: number; resolved: number }> = {};
  for (const t of threads) {
    if (t.review.includes("..")) continue;
    const c = (counts[t.review] ??= { awaiting: 0, waiting: 0, resolved: 0 });
    if (t.status === "resolved") c.resolved++;
    else if (awaitingReply(t, me)) c.awaiting++;
    else c.waiting++;
  }
  return counts;
}

/**
 * Where BRANCH stands against its remote counterpart: its upstream, else
 * origin/BRANCH.  Null without a counterpart, e.g. on a detached HEAD.
 */
async function upstreamStatus(repo: Repo, branch: string | null) {
  if (!branch) return null;
  const fallback = `refs/remotes/origin/${branch}`;
  const ref =
    (await gitMaybe(repo, ["rev-parse", "--symbolic-full-name", "@{upstream}"])) ||
    ((await gitMaybe(repo, ["show-ref", "--verify", "--quiet", fallback])) === null ? null : fallback);
  if (!ref) return null;
  const [sha, sides] = await Promise.all([
    gitMaybe(repo, ["rev-parse", "--verify", "--quiet", `${ref}^{commit}`]),
    gitMaybe(repo, ["rev-list", "--left-right", `${ref}...HEAD`]),
  ]);
  if (!sha || sides === null) return null;
  const lines = sides.split("\n").filter(Boolean);
  const unpushed = lines.filter((l) => l.startsWith(">")).map((l) => l.slice(1));
  const name = ref.replace(/^refs\/(remotes|heads)\//, "");
  return {
    upstream: { name, sha, ahead: unpushed.length, behind: lines.length - unpushed.length },
    unpushed: new Set(unpushed),
  };
}

async function listCommits(config: Config, repo: Repo, limit: number) {
  const [log, threads, branch] = await Promise.all([
    git(repo, ["log", `-n${limit}`, "--format=%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1f%P%x1e", "HEAD"]).catch(
      () => "",
    ),
    cli(config, repo, ["threads", "--all"]),
    gitMaybe(repo, ["symbolic-ref", "--short", "--quiet", "HEAD"]),
  ]);
  const sync = await upstreamStatus(repo, branch);
  const counts = countsByCommit(threads ?? [], repo.me);
  const commits = log
    .split("\x1e")
    .map((r) => r.trim())
    .filter(Boolean)
    .map((r) => {
      const [sha, short, subject, author, date, parents] = r.split("\x1f");
      return {
        sha, short, subject, author, date,
        parents: parents ? parents.split(" ") : [],
        unpushed: sync ? sync.unpushed.has(sha) : null,
        counts: counts[sha] ?? null,
      };
    });
  return { repo: publicRepo(repo), branch, upstream: sync?.upstream ?? null, me: repo.me, commits };
}

async function commitView(config: Config, repo: Repo, sha: string) {
  const meta = await git(repo, ["show", "-s", "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%P%x1f%B", sha, "--"])
    .catch(() => {
      throw new HttpError(404, "Unknown commit");
    });
  const [full, short, author, email, date, parents, ...msg] = meta.split("\x1f");
  const diff = await cli(config, repo, ["diff", full, "--context", String(config.contextLines)]);
  const files = (diff.files ?? []).map((f: any) => {
    let added = 0, deleted = 0;
    for (const h of f.hunks ?? []) for (const l of h.lines ?? []) {
      if (l.kind === "+") added++;
      else if (l.kind === "-") deleted++;
    }
    return { ...f, added: f.binary ? null : added, deleted: f.binary ? null : deleted };
  });
  return {
    repo: publicRepo(repo),
    me: repo.me,
    commit: {
      sha: full, short, author, email, date,
      parents: parents ? parents.split(" ") : [],
      message: msg.join("\x1f").trim(),
    },
    review: diff.review,
    target: diff.target,
    files,
    threads: diff.threads ?? [],
  };
}

function publicRepo(repo: Repo) {
  return { id: repo.id, name: repo.name, path: repo.path, me: repo.me };
}

// ---------------------------------------------------------------- live refresh

/** Watches review stores by polling their directory stamp. */
class StoreWatcher {
  private stamps = new Map<string, string>();
  private stores = new Map<string, { dir: string; resolvedAt: number }>();
  private listeners = new Map<string, Set<(stamp: string) => void>>();
  private timer: ReturnType<typeof setInterval> | null = null;

  constructor(private config: Config, private repos: Repo[], private interval = 1000) {}

  subscribe(repo: Repo, fn: (stamp: string) => void): () => void {
    const set = this.listeners.get(repo.id) ?? new Set();
    set.add(fn);
    this.listeners.set(repo.id, set);
    this.timer ??= setInterval(() => this.tick(), this.interval);
    return () => {
      set.delete(fn);
      if (![...this.listeners.values()].some((s) => s.size)) {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
      }
    };
  }

  private async storeDir(repo: Repo): Promise<string | null> {
    const cached = this.stores.get(repo.id);
    // Re-resolve now and then: the configured location may change.
    if (cached && Date.now() - cached.resolvedAt < 30_000) return cached.dir;
    try {
      const path = await cli(this.config, repo, ["path"]);
      this.stores.set(repo.id, { dir: path.path, resolvedAt: Date.now() });
      return path.path;
    } catch {
      return cached?.dir ?? null;
    }
  }

  async stamp(repo: Repo): Promise<string> {
    const dir = await this.storeDir(repo);
    try {
      const st = statSync(dir!);
      return `${dir}:${st.mtimeMs}`;
    } catch {
      return `${dir}:none`;
    }
  }

  private async tick() {
    for (const repo of this.repos) {
      const subs = this.listeners.get(repo.id);
      if (!subs?.size) continue;
      const stamp = await this.stamp(repo);
      const prev = this.stamps.get(repo.id);
      this.stamps.set(repo.id, stamp);
      if (prev !== undefined && prev !== stamp) for (const fn of subs) fn(stamp);
    }
  }

  async prime(repo: Repo) {
    if (!this.stamps.has(repo.id)) this.stamps.set(repo.id, await this.stamp(repo));
  }
}

// ---------------------------------------------------------------- http

const MIME: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".webmanifest": "application/manifest+json",
  ".svg": "image/svg+xml",
  ".png": "image/png",
};

/**
 * The client in web/public, read once at startup so that pages always
 * match this server's API.  Its version changes whenever any file does.
 */
function loadClient() {
  const files = new Map<string, { body: Buffer; type: string }>();
  const hash = createHash("sha1");
  for (const rel of (readdirSync(PUBLIC, { recursive: true }) as string[]).sort()) {
    const path = join(PUBLIC, rel);
    if (statSync(path).isDirectory()) continue;
    const body = readFileSync(path);
    hash.update(rel).update(body);
    files.set(rel, { body, type: MIME[extname(rel)] ?? "application/octet-stream" });
  }
  return { files, version: hash.digest("hex").slice(0, 12) };
}

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

function hostAllowed(config: Config, host: string | null): boolean {
  if (!host) return false;
  const name = host.replace(/:\d+$/, "").replace(/^\[(.*)\]$/, "$1").toLowerCase();
  const allowed = new Set(["localhost", "127.0.0.1", "::1", config.host.toLowerCase(),
                           ...config.allowedHosts.map((h) => h.toLowerCase())]);
  // Tailscale MagicDNS names, as used by `tailscale serve`.
  return allowed.has(name) || name.endsWith(".ts.net");
}

async function readJson(req: Request): Promise<any> {
  try {
    return await req.json();
  } catch {
    throw new HttpError(400, "Expected a JSON body");
  }
}

export async function createServer(config: Config) {
  if (!config.repos.length)
    throw new Error("No repositories allowed: pass --repo PATH, $MAGIT_REVIEW_WEB_REPOS or a config file");
  const repos: Repo[] = [];
  for (const p of config.repos) {
    const repo = await resolveRepo(p, config.author);
    if (!repos.some((r) => r.path === repo.path)) repos.push(repo);
  }
  const watcher = new StoreWatcher(config, repos);
  const client = loadClient();

  async function api(req: Request, url: URL): Promise<Response> {
    const parts = url.pathname.split("/").filter(Boolean).map(decodeURIComponent); // ["api", ...]
    const method = req.method;

    if (parts[1] === "repos" && parts.length === 2 && method === "GET")
      return json({ repos: repos.map(publicRepo) });

    if (parts[1] === "events" && method === "GET") {
      const repo = findRepo(repos, url.searchParams.get("repo") ?? "");
      await watcher.prime(repo);
      let unsubscribe = () => {};
      let heartbeat: ReturnType<typeof setInterval> | undefined;
      const stream = new ReadableStream({
        start(controller) {
          const enc = new TextEncoder();
          const send = (s: string) => {
            try {
              controller.enqueue(enc.encode(s));
            } catch {}
          };
          send(`retry: 2000\nevent: hello\ndata: ${JSON.stringify({ repo: repo.id, client: client.version })}\n\n`);
          unsubscribe = watcher.subscribe(repo, (stamp) =>
            send(`event: change\ndata: ${JSON.stringify({ repo: repo.id, stamp })}\n\n`),
          );
          heartbeat = setInterval(() => send(`: ping\n\n`), 15_000);
        },
        cancel() {
          unsubscribe();
          clearInterval(heartbeat);
        },
      });
      return new Response(stream, {
        headers: {
          "Content-Type": "text/event-stream",
          "Cache-Control": "no-store",
          "X-Accel-Buffering": "no",
        },
      });
    }

    if (parts[1] !== "repos" || parts.length < 3) throw new HttpError(404, "Not found");
    const repo = findRepo(repos, parts[2]);
    const rest = parts.slice(3);

    if (method === "GET") {
      if (rest.length === 1 && rest[0] === "commits") {
        const limit = Math.min(Math.max(Number(url.searchParams.get("limit") ?? 60) || 60, 1), 500);
        return json(await listCommits(config, repo, limit));
      }
      if (rest.length === 2 && rest[0] === "commits")
        return json(await commitView(config, repo, hex(rest[1], "commit")));
      if (rest.length === 2 && rest[0] === "threads")
        return json(await cli(config, repo, ["show", hex(rest[1], "thread id")]));
      throw new HttpError(404, "Not found");
    }

    // Everything below writes review data (never git).
    const me = repo.me;
    if (method === "POST" && rest.length === 1 && rest[0] === "comments") {
      const b = await readJson(req);
      const args = ["comment", hex(b.rev, "commit"), "--author", me, "--stdin"];
      if (b.file !== undefined) {
        if (typeof b.file !== "string" || !b.file || b.file.length > 4096 || b.file.includes("\0"))
          throw new HttpError(400, "Invalid file");
        args.push("--file", b.file);
        if (b.start !== undefined) {
          const start = lineNo(b.start, "start line");
          const end = b.end === undefined ? start : lineNo(b.end, "end line");
          args.push("--lines", `${side(b.startSide)}:${start}-${side(b.endSide ?? b.startSide)}:${end}`);
        }
      } else if (b.start !== undefined) {
        throw new HttpError(400, "A line needs a file");
      }
      return json(await cli(config, repo, args, body(b.body)), 201);
    }
    if (rest[0] === "threads" && rest.length === 3 && method === "POST") {
      const id = hex(rest[1], "thread id");
      const b = await readJson(req);
      if (rest[2] === "replies")
        return json(await cli(config, repo, ["reply", id, "--author", me, "--stdin"], body(b.body)), 201);
      if (rest[2] === "resolve" || rest[2] === "reopen") {
        const text = body(b.body, true);
        const args = [rest[2], id, "--author", me];
        if (text !== undefined) args.push("--stdin");
        return json(await cli(config, repo, args, text));
      }
    }
    if (rest[0] === "comments" && rest.length === 2 && method === "PUT") {
      const b = await readJson(req);
      return json(await cli(config, repo, ["edit", hex(rest[1], "comment id"), "--stdin"], body(b.body)));
    }
    if ((rest[0] === "threads" || rest[0] === "comments") && rest.length === 2 && method === "DELETE")
      return json(await cli(config, repo, ["delete", hex(rest[1], "id")]));
    throw new HttpError(404, "Not found");
  }

  async function handle(req: Request): Promise<Response> {
    const url = new URL(req.url);
    // DNS rebinding: only answer for names we expect.
    if (!hostAllowed(config, req.headers.get("host")))
      return json({ error: "Host not allowed; see --allowed-host" }, 403);

    if (url.pathname.startsWith("/api/")) {
      if (req.method !== "GET") {
        // CSRF: browsers cannot send this header cross-site without a
        // CORS preflight, which this server never approves.
        if (req.headers.get("x-magit-review") !== "1")
          return json({ error: "Missing X-Magit-Review header" }, 403);
        const origin = req.headers.get("origin");
        if (origin && new URL(origin).host !== req.headers.get("host"))
          return json({ error: "Cross-origin request refused" }, 403);
      }
      try {
        return await api(req, url);
      } catch (e: any) {
        if (e instanceof HttpError) return json({ error: e.message }, e.status);
        console.error(e);
        return json({ error: String(e?.message ?? e) }, 500);
      }
    }

    // Static files: only the startup snapshot of web/public.
    const file = client.files.get(url.pathname === "/" ? "index.html" : url.pathname.slice(1));
    if (!file) return new Response("Not found", { status: 404 });
    return new Response(file.body, { headers: { "Content-Type": file.type, "Cache-Control": "no-cache" } });
  }

  const server = Bun.serve({ hostname: config.host, port: config.port, idleTimeout: 60, fetch: handle });
  return { server, repos, url: `http://${config.host.includes(":") ? `[${config.host}]` : config.host}:${server.port}` };
}

if (import.meta.main) {
  try {
    const config = loadConfig(process.argv.slice(2), process.env);
    const { url, repos } = await createServer(config);
    console.log(`magit-review web on ${url}`);
    for (const r of repos) console.log(`  ${r.id}  ${r.path}  (you: ${r.me})`);
  } catch (e: any) {
    console.error(`magit-review web: ${e?.message ?? e}`);
    process.exit(1);
  }
}
