// Integration tests for web/server.ts against real repositories and the
// real bin/magit-review CLI.  Run: bun test web/test
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createServer, loadConfig } from "../server.ts";

const CLI = resolve(import.meta.dir, "..", "..", "bin", "magit-review");
const tmp = realpathSync(mkdtempSync(join(tmpdir(), "mr-web-test-")));

// Isolate git and magit-review from the user's configuration.
const gitconfig = join(tmp, "gitconfig");
writeFileSync(gitconfig, "[user]\n\tname = Tester\n\temail = t@example.com\n[init]\n\tdefaultBranch = main\n");
Object.assign(process.env, {
  GIT_CONFIG_GLOBAL: gitconfig,
  GIT_CONFIG_NOSYSTEM: "1",
  MAGIT_REVIEW_DIR: "",
  MAGIT_REVIEW_DEFAULT_DIR: "",
  MAGIT_REVIEW_AUTHOR: "",
});

let date = 1_700_000_000;
function sh(cwd: string, ...cmd: string[]): string {
  date += 60;
  const r = Bun.spawnSync(cmd, {
    cwd,
    env: { ...process.env, GIT_AUTHOR_DATE: `@${date} +0000`, GIT_COMMITTER_DATE: `@${date} +0000` },
  });
  if (r.exitCode !== 0) throw new Error(`${cmd.join(" ")}: ${r.stderr.toString()}`);
  return r.stdout.toString().trim();
}
function commit(repo: string, file: string, content: string, msg: string) {
  writeFileSync(join(repo, file), content);
  sh(repo, "git", "add", "-A");
  sh(repo, "git", "commit", "-q", "-m", msg);
  return sh(repo, "git", "rev-parse", "HEAD");
}
function cliJson(repo: string, ...args: string[]) {
  return JSON.parse(sh(repo, CLI, "--json", ...args) || "null");
}

const repo = join(tmp, "proj");
const peer = join(tmp, "peer");
const other = join(tmp, "not-allowed");
let base: string, pushed: string, head: string, server: any, url: string, id: string, peerId: string;

beforeAll(async () => {
  const remote = join(tmp, "remote.git");
  sh(tmp, "git", "init", "-q", "--bare", remote);
  sh(tmp, "git", "init", "-q", repo);
  base = commit(repo, "a.txt", "one\ntwo\nthree\n", "Base");
  pushed = commit(repo, "b.txt", "b\n", "Pushed commit");
  sh(repo, "git", "remote", "add", "origin", remote);
  sh(repo, "git", "push", "-q", "-u", "origin", "main");
  head = commit(repo, "a.txt", "one\nTWO\nthree\nfour\n", "Unpushed change\n\nWith a body.");
  sh(tmp, "git", "clone", "-q", remote, peer);
  sh(tmp, "git", "init", "-q", other);
  commit(other, "x.txt", "x\n", "Other");

  const config = loadConfig(["--repo", repo, "--repo", peer, "--port", "0", "--allowed-host", "review.example"], {});
  const s = await createServer(config);
  server = s.server;
  url = s.url;
  [id, peerId] = s.repos.map((r) => r.id);
});

afterAll(() => {
  server?.stop(true);
  Bun.spawnSync(["rm", "-rf", tmp]);
});

const W = { "X-Magit-Review": "1", "Content-Type": "application/json" };
const get = (path: string, headers: Record<string, string> = {}) => fetch(url + path, { headers });
const send = (method: string, path: string, body?: unknown, headers: Record<string, string> = W) =>
  fetch(url + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });

/** A raw HTTP request, to control the Host header exactly. */
async function rawStatus(host: string, path = "/api/repos"): Promise<number> {
  const port = new URL(url).port;
  return await new Promise((resolveStatus, reject) => {
    let buf = "";
    Bun.connect({
      hostname: "127.0.0.1",
      port: Number(port),
      socket: {
        open(s) { s.write(`GET ${path} HTTP/1.1\r\nHost: ${host}\r\nConnection: close\r\n\r\n`); },
        data(_s, d) { buf += d.toString(); },
        close() { resolveStatus(Number(buf.split(" ")[1])); },
        error(_s, e) { reject(e); },
      },
    });
  });
}

describe("configuration", () => {
  test("command line beats environment beats config file", () => {
    const file = join(tmp, "web.json");
    writeFileSync(file, JSON.stringify({ host: "0.0.0.0", port: 9000, repos: ["/f"], author: "File" }));
    const env = { MAGIT_REVIEW_WEB_CONFIG: file, MAGIT_REVIEW_WEB_PORT: "9100", MAGIT_REVIEW_WEB_REPOS: "/e1:/e2" };
    const c1 = loadConfig([], env);
    expect([c1.host, c1.port, c1.repos, c1.author]).toEqual(["0.0.0.0", 9100, ["/e1", "/e2"], "File"]);
    const c2 = loadConfig(["--repo", "/c", "--port=9200", "--host", "127.0.0.1"], env);
    expect([c2.host, c2.port, c2.repos]).toEqual(["127.0.0.1", 9200, ["/c"]]);
    const c3 = loadConfig([], {});
    expect(c3.host).toBe("127.0.0.1");
  });

  test("bad options and repositories are rejected", async () => {
    expect(() => loadConfig(["--frob", "x"], {})).toThrow(/Unknown option/);
    expect(() => loadConfig(["--port", "99999"], {})).toThrow(/Bad port/);
    await expect(createServer(loadConfig(["--repo", tmp, "--port", "0"], {}))).rejects.toThrow(/Not a git/);
    await expect(createServer({ ...loadConfig(["--port", "0"], {}), repos: [] })).rejects.toThrow(/No repositories/);
  });
});

describe("security", () => {
  test("only allowlisted repositories are reachable", async () => {
    const repos = await (await get("/api/repos")).json();
    expect(repos.repos.map((r: any) => r.path)).toEqual([repo, peer]);
    expect((await get(`/api/repos/${encodeURIComponent(other)}/commits`)).status).toBe(403);
    expect((await get(`/api/repos/nope-123456/commits`)).status).toBe(403);
    expect((await get(`/api/repos/${encodeURIComponent(repo + "/../not-allowed")}/commits`)).status).toBe(403);
    // A path that resolves to an allowlisted repository is accepted.
    expect((await get(`/api/repos/${encodeURIComponent(repo + "/")}/commits`)).status).toBe(200);
  });

  test("unknown Host headers are refused (DNS rebinding)", async () => {
    expect(await rawStatus("evil.example")).toBe(403);
    expect(await rawStatus("localhost:1234")).toBe(200);
    expect(await rawStatus("box.tail1234.ts.net")).toBe(200);
    expect(await rawStatus("review.example")).toBe(200);
  });

  test("writes need the X-Magit-Review header and a same-origin Origin", async () => {
    const body = { rev: head, body: "csrf?" };
    const plain = await send("POST", `/api/repos/${id}/comments`, body, { "Content-Type": "application/json" });
    expect(plain.status).toBe(403);
    const cross = await send("POST", `/api/repos/${id}/comments`, body, { ...W, Origin: "https://evil.example" });
    expect(cross.status).toBe(403);
    expect(cliJson(repo, "threads", "--all")).toEqual([]);
  });

  test("only files under public/ are served", async () => {
    expect((await get("/")).headers.get("content-type")).toContain("text/html");
    expect((await get("/manifest.webmanifest")).headers.get("content-type")).toContain("manifest+json");
    const manifest = await (await get("/manifest.webmanifest")).json();
    expect(manifest.display).toBe("standalone");
    expect((await get("/../server.ts")).status).toBe(404);
    expect((await get("/%2e%2e/server.ts")).status).toBe(404);
  });
});

describe("reviewing", () => {
  test("commit stack: newest first, unpushed marked, badges counted", async () => {
    const r = await (await get(`/api/repos/${id}/commits`)).json();
    expect(r.branch).toBe("main");
    expect(r.upstream).toEqual({ name: "origin/main", sha: pushed, ahead: 1, behind: 0 });
    expect(r.commits.map((c: any) => c.sha)).toEqual([head, pushed, base]);
    expect(r.commits.map((c: any) => c.unpushed)).toEqual([true, false, false]);
    expect(r.commits[0].counts).toBe(null);
  });

  test("commit stack: ahead, behind and diverged against the remote counterpart", async () => {
    const stack = async () => {
      const r = await (await get(`/api/repos/${peerId}/commits`)).json();
      return { branch: r.branch, upstream: r.upstream, unpushed: r.commits.map((c: any) => c.unpushed) };
    };
    const origin = (ahead: number, behind: number) => ({ name: "origin/main", sha: pushed, ahead, behind });
    expect(await stack()).toEqual({ branch: "main", upstream: origin(0, 0), unpushed: [false, false] });
    sh(peer, "git", "reset", "-q", "--hard", base);
    expect(await stack()).toEqual({ branch: "main", upstream: origin(0, 1), unpushed: [false] });
    const local = commit(peer, "c.txt", "c\n", "Local change");
    expect(await stack()).toEqual({ branch: "main", upstream: origin(1, 1), unpushed: [true, false] });
    // Pushed without -u: origin/<branch> still counts.
    sh(peer, "git", "branch", "-q", "--unset-upstream");
    expect(await stack()).toEqual({ branch: "main", upstream: origin(1, 1), unpushed: [true, false] });
    // Neither a local-only branch nor a detached HEAD (despite origin/HEAD) has one.
    sh(peer, "git", "checkout", "-q", "-b", "topic");
    expect(await stack()).toEqual({ branch: "topic", upstream: null, unpushed: [null, null] });
    sh(peer, "git", "checkout", "-q", "--detach", local);
    expect(await stack()).toEqual({ branch: null, upstream: null, unpushed: [null, null] });
  });

  test("commit view: message, files with stats, threads", async () => {
    const r = await (await get(`/api/repos/${id}/commits/${head}`)).json();
    expect(r.commit.message).toBe("Unpushed change\n\nWith a body.");
    expect(r.files.map((f: any) => [f.path, f.added, f.deleted])).toEqual([["a.txt", 2, 1]]);
    expect(r.files[0].hunks[0].lines.map((l: any) => l.kind).join("")).toBe(" -+ +");
    expect((await get(`/api/repos/${id}/commits/deadbeef`)).status).toBe(404);
    expect((await get(`/api/repos/${id}/commits/HEAD`)).status).toBe(400);
  });

  test("comments, replies, resolve, edit and delete all go through the CLI", async () => {
    const refsBefore = sh(repo, "git", "for-each-ref");
    const indexBefore = sh(repo, "git", "status", "--porcelain");

    // Line: the removed line "two" through the added line "TWO".
    let r = await send("POST", `/api/repos/${id}/comments`, {
      rev: head, file: "a.txt", start: 2, startSide: "old", end: 2, endSide: "new", body: "Why uppercase?",
    });
    expect(r.status).toBe(201);
    const line = await r.json();
    expect(line.anchor).toMatchObject({ kind: "line", old: { start: 2, end: 2 }, new: { start: 2, end: 2 } });
    expect(line.comments[0].author).toBe("Tester");

    const file = await (await send("POST", `/api/repos/${id}/comments`, { rev: head, file: "a.txt", body: "File note" })).json();
    expect(file.anchor.kind).toBe("file");
    const whole = await (await send("POST", `/api/repos/${id}/comments`, { rev: head, body: "Commit note" })).json();
    expect(whole.anchor.kind).toBe("commit");

    // An agent replies through the CLI; the badge says it awaits me.
    sh(repo, CLI, "reply", line.id, "--author", "Agent", "-m", "Because constants.");
    let stack = await (await get(`/api/repos/${id}/commits`)).json();
    expect(stack.commits[0].counts).toEqual({ awaiting: 1, waiting: 2, resolved: 0 });

    r = await send("POST", `/api/repos/${id}/threads/${line.id}/replies`, { body: "Fair, thanks." });
    expect(r.status).toBe(201);
    r = await send("POST", `/api/repos/${id}/threads/${line.id}/resolve`, { body: "Done." });
    expect((await r.json()).status).toBe("resolved");
    let t = cliJson(repo, "show", line.id);
    expect(t.comments.map((c: any) => c.body)).toEqual(["Why uppercase?", "Because constants.", "Fair, thanks.", "Done."]);
    expect(t.resolved_by).toBe("Tester");
    r = await send("POST", `/api/repos/${id}/threads/${line.id}/reopen`, {});
    expect((await r.json()).status).toBe("open");

    r = await send("PUT", `/api/repos/${id}/comments/${file.comments[0].id}`, { body: "File note, edited" });
    expect(r.status).toBe(200);
    expect(cliJson(repo, "show", file.id).comments[0].body).toBe("File note, edited");

    r = await send("DELETE", `/api/repos/${id}/comments/${t.comments[1].id}`);
    expect((await r.json()).deleted).toBe("comment");
    r = await send("DELETE", `/api/repos/${id}/threads/${whole.id}`);
    expect((await r.json()).deleted).toBe("thread");
    stack = await (await get(`/api/repos/${id}/commits`)).json();
    expect(stack.commits[0].counts).toEqual({ awaiting: 0, waiting: 2, resolved: 0 });

    // Strictly review data: no ref, index or worktree changes.
    expect(sh(repo, "git", "for-each-ref")).toBe(refsBefore);
    expect(sh(repo, "git", "status", "--porcelain")).toBe(indexBefore);
    expect(sh(repo, "git", "rev-parse", "HEAD")).toBe(head);
  });

  test("bad input is rejected before reaching the CLI", async () => {
    const post = (b: unknown) => send("POST", `/api/repos/${id}/comments`, b);
    expect((await post({ rev: "HEAD", body: "x" })).status).toBe(400);
    expect((await post({ rev: head, body: "  " })).status).toBe(400);
    expect((await post({ rev: head, start: 1, body: "x" })).status).toBe(400);
    expect((await post({ rev: head, file: "a.txt", start: 0, body: "x" })).status).toBe(400);
    expect((await post({ rev: head, file: "a.txt", start: 1, startSide: "left", body: "x" })).status).toBe(400);
    expect((await send("POST", `/api/repos/${id}/threads/--help/replies`, { body: "x" })).status).toBe(400);
    // The CLI's own validation errors come back as messages.
    const r = await post({ rev: head, file: "a.txt", start: 99, body: "x" });
    expect(r.status).toBe(422);
    expect((await r.json()).error).toMatch(/only 4 lines/);
  });

  test("live refresh: an external write is pushed to subscribers", async () => {
    const res = await fetch(`${url}/api/events?repo=${id}`);
    const reader = res.body!.getReader();
    const dec = new TextDecoder();
    let text = "";
    const until = async (pattern: RegExp, ms: number) => {
      const end = Date.now() + ms;
      while (!pattern.test(text) && Date.now() < end) {
        const chunk = await Promise.race([reader.read(), Bun.sleep(end - Date.now()).then(() => null)]);
        if (!chunk || chunk.done) break;
        text += dec.decode(chunk.value);
      }
      return pattern.test(text);
    };
    // The client version lets open pages notice a restart with new code.
    expect(await until(/event: hello\ndata: \{[^\n]*"client":"[0-9a-f]{12}"/, 3000)).toBe(true);
    await Bun.sleep(300);
    sh(repo, CLI, "comment", head, "--author", "Agent", "-m", "From an agent");
    expect(await until(/event: change/, 5000)).toBe(true);
    await reader.cancel();
  });
});
