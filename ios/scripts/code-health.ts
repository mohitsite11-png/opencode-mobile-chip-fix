#!/usr/bin/env bun
// Code-health ledger: which Swift files a simplify or review pass last covered, and how much they've changed since.
// Records live on the shared remote's `code-health` branch, never on main, so a record can't trigger a build.
//   bun scripts/code-health.ts pass start <area>[,<area>…] [--kind review] [--model <m>] [--days 2] [--take-over]
//   bun scripts/code-health.ts pass finish [--unchecked <path>…] [--finding <text>]… [--resolved <text>]…
//                                          [--notes <text>] [--base <sha>] [--take-over]
//   bun scripts/code-health.ts report [--json]   per-area rollup, never-covered and stalest files, open findings
//   bun scripts/code-health.ts render            publish the report as README.md on the records branch
//   bun scripts/code-health.ts check             validate every record (--self-test: fixture repo)
//   bun scripts/code-health.ts import <ref|file>… [--dry-run]   move hand-written docs/code-health/passes records in
// Areas and their scopes: scripts/code-health-areas.json. Contract: docs/code-health.md.

import { spawnSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { basename, dirname, join } from "node:path"

let root = spawnSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" }).stdout.trim()
const recordsBranch = "code-health"
const universe = ["OpenCode/", "OpenCodeShare/", "OpenCodeWidgets/", "OpenCodeNotifications/", "OpenCodeTests/"]
const kinds = ["simplify", "review"] as const
const statuses = ["changed", "clean", "skipped"] as const
const staleShare = 0.3
const staleLines = 200
const uncheckedReason = "not read in this pass"

type Kind = (typeof kinds)[number]
type Status = (typeof statuses)[number]
export type PassRecord = {
  date: string
  kind: Kind
  area: string
  model: string
  owner: string
  base: string
  head: string
  headPatch?: string
  takeover?: { from: string; at: string }
  scope: string[]
  files: Record<string, Status>
  skipped: { path: string; reason: string }[]
  findings: string[]
  resolved: string[]
  notes: string
}
const requiredKeys = ["date", "kind", "area", "model", "owner", "base", "head", "scope", "files", "skipped", "findings", "resolved", "notes"]
const optionalKeys = ["headPatch", "takeover"]

class Fail extends Error {}

type Run = { status: number; stdout: string; stderr: string }
function run(args: string[], opts: { input?: string; env?: Record<string, string>; cwd?: string } = {}): Run {
  const r = spawnSync("git", args, {
    cwd: opts.cwd ?? root,
    encoding: "utf8",
    maxBuffer: 1024 * 1024 * 1024,
    input: opts.input,
    env: opts.env ? { ...process.env, ...opts.env } : process.env,
  })
  return { status: r.status ?? 1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" }
}

function git(args: string[], allowFail = false, opts: Parameters<typeof run>[1] = {}): string {
  const r = run(args, opts)
  if (r.status !== 0 && !allowFail) throw new Error(`git ${args.join(" ")}: ${r.stderr.trim()}`)
  return r.status === 0 ? r.stdout : ""
}

function isSwift(path: string) {
  return path.endsWith(".swift") && universe.some((u) => path.startsWith(u))
}

function areaOf(path: string): string {
  if (path.startsWith("OpenCodeTests/")) return "Tests"
  if (/^OpenCode(Share|Widgets|Notifications)\//.test(path)) return "Extensions"
  return path.split("/")[1] ?? "OpenCode"
}

function inScope(path: string, scope: string[]) {
  return scope.some((s) => (s.endsWith("/") ? path.startsWith(s) : path === s))
}

function reachable(sha: string) {
  return (
    /^[0-9a-f]{7,40}$/.test(sha) &&
    run(["cat-file", "-e", `${sha}^{commit}`]).status === 0 &&
    run(["merge-base", "--is-ancestor", sha, "HEAD"]).status === 0
  )
}

// One schema, one validator: `pass finish` refuses a record it rejects and `report` skips one.
export function validate(record: unknown): string[] {
  const errors: string[] = []
  const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v)
  const text = (v: unknown) => typeof v === "string" && v.trim() !== ""
  const texts = (v: unknown) => Array.isArray(v) && v.every(text)
  if (!isObject(record)) return ["isn't a JSON object"]
  const r = record
  for (const key of Object.keys(r)) if (![...requiredKeys, ...optionalKeys].includes(key)) errors.push(`unknown key "${key}"`)
  for (const key of requiredKeys) if (!(key in r)) errors.push(`missing ${key}`)
  const date = typeof r.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(r.date) ? new Date(`${r.date}T00:00:00Z`) : undefined
  if (!date || Number.isNaN(date.getTime()) || date.toISOString().slice(0, 10) !== r.date) errors.push(`date ${JSON.stringify(r.date)} isn't a YYYY-MM-DD date`)
  if (!kinds.includes(r.kind as Kind)) errors.push(`kind "${r.kind}" isn't simplify or review`)
  for (const key of ["area", "model", "owner"]) if (!text(r[key])) errors.push(`${key} must be a non-empty string`)
  const hex = (v: unknown, n: string) => typeof v === "string" && new RegExp(`^[0-9a-f]{${n}}$`).test(v)
  for (const key of ["base", "head"]) if (!hex(r[key], "7,40")) errors.push(`${key} isn't a commit sha`)
  if ("headPatch" in r && !hex(r.headPatch, "40")) errors.push("headPatch isn't a patch id")
  if ("takeover" in r && !(isObject(r.takeover) && text(r.takeover.from) && text(r.takeover.at)))
    errors.push("takeover must be {from, at}")
  const scopeOk = texts(r.scope) && (r.scope as string[]).length > 0
  if (!scopeOk) errors.push("scope must be a non-empty list of paths")
  for (const key of ["findings", "resolved"]) if (!texts(r[key])) errors.push(`${key} must be a list of non-empty strings`)
  if (typeof r.notes !== "string") errors.push("notes must be a string")
  if (!isObject(r.files) || Object.keys(r.files).length === 0) {
    errors.push("files must map each path to changed, clean or skipped")
    return errors
  }
  const files = r.files
  for (const [path, status] of Object.entries(files)) {
    if (!statuses.includes(status as Status)) errors.push(`${path}: status "${status}" isn't changed, clean or skipped`)
    if (scopeOk && !inScope(path, r.scope as string[])) errors.push(`${path} is outside scope`)
  }
  if (!Array.isArray(r.skipped) || !r.skipped.every((s) => isObject(s) && text(s.path) && text(s.reason))) {
    errors.push("skipped must be a list of {path, reason}")
    return errors
  }
  const reasons = new Set((r.skipped as { path: string }[]).map((s) => s.path))
  for (const path of reasons) if (files[path] !== "skipped") errors.push(`${path}: in skipped but not marked skipped in files`)
  for (const [path, status] of Object.entries(files))
    if (status === "skipped" && !reasons.has(path)) errors.push(`${path}: skipped without a reason`)
  return errors
}

// Records branch: `git fetch` into the remote-tracking ref, and commit with plumbing so no worktree is touched.
function remote(): string {
  if (process.env.CODE_HEALTH_REMOTE) return process.env.CODE_HEALTH_REMOTE
  const remotes = git(["remote"]).split("\n")
  return remotes.includes("anomaly") ? "anomaly" : "origin"
}
const recordsRef = () => `refs/remotes/${remote()}/${recordsBranch}`
const mainRef = () => `refs/remotes/${remote()}/main`

function fetchRecords(): string | undefined {
  const r = run(["fetch", "-q", remote(), `+refs/heads/${recordsBranch}:${recordsRef()}`])
  if (r.status === 0) return
  if (r.stderr.includes("couldn't find remote ref")) return void run(["update-ref", "-d", recordsRef()])
  return r.stderr.trim() || `git fetch exited ${r.status}`
}

function readRecords(): { name: string; text: string }[] {
  const tip = git(["rev-parse", "--verify", "-q", recordsRef()], true).trim()
  if (!tip) return []
  return git(["ls-tree", "-z", "--name-only", tip])
    .split("\0")
    .filter((name) => name.endsWith(".json"))
    .sort()
    .map((name) => ({ name, text: git(["show", `${tip}:${name}`]) }))
}

export function commitFiles(parent: string | undefined, files: Record<string, string>, message: string): string {
  const dir = mkdtempSync(join(tmpdir(), "code-health-index-"))
  const env = { GIT_INDEX_FILE: join(dir, "index") }
  try {
    git(parent ? ["read-tree", parent] : ["read-tree", "--empty"], false, { env })
    for (const [name, text] of Object.entries(files)) {
      const blob = git(["hash-object", "-w", "--stdin"], false, { input: text }).trim()
      git(["update-index", "--add", "--cacheinfo", `100644,${blob},${name}`], false, { env })
    }
    const tree = git(["write-tree"], false, { env }).trim()
    return git(["commit-tree", tree, ...(parent ? ["-p", parent] : []), "-m", `${message} [ci skip]`]).trim()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

// One file per pass, so a push that lost a race just rebuilds the same file on the new tip.
function publish(build: (existing: Set<string>) => Record<string, string>, message: string): string[] {
  let last = ""
  for (let attempt = 0; attempt < 5; attempt++) {
    const fetchError = fetchRecords()
    if (fetchError) throw new Fail(`couldn't fetch ${remote()}/${recordsBranch}: ${fetchError}`)
    const parent = git(["rev-parse", "--verify", "-q", recordsRef()], true).trim() || undefined
    const existing = new Set(parent ? git(["ls-tree", "-z", "--name-only", parent]).split("\0") : [])
    const files = build(existing)
    if (!Object.keys(files).length) return []
    const commit = commitFiles(parent, files, message)
    const push = run(["push", "-q", remote(), `${commit}:refs/heads/${recordsBranch}`])
    if (push.status === 0) {
      git(["update-ref", recordsRef(), commit])
      return Object.keys(files)
    }
    last = push.stderr.trim()
    if (!/rejected|fetch first|non-fast-forward|stale info/.test(last)) break
  }
  throw new Fail(`couldn't push to ${remote()}/${recordsBranch}: ${last}`)
}

// --- pass start / finish ---

type Opts = { positional: string[]; flags: Record<string, string[]> }
function parseArgs(args: string[], known: string[], bools: string[]): Opts {
  const opts: Opts = { positional: [], flags: {} }
  let key: string | undefined
  for (const arg of args) {
    if (arg.startsWith("--")) {
      key = arg.slice(2)
      if (!known.includes(key) && !bools.includes(key)) throw new Fail(`unknown flag ${arg}`)
      opts.flags[key] ??= []
      if (bools.includes(key)) key = undefined
    } else if (key) opts.flags[key]!.push(arg)
    else opts.positional.push(arg)
  }
  return opts
}
function single(opts: Opts, key: string): string | undefined {
  const values = opts.flags[key]
  if (values && values.length !== 1) throw new Fail(`--${key} takes one value`)
  return values?.[0]
}

const draftPath = () => join(git(["rev-parse", "--absolute-git-dir"]).trim(), "code-health-pass.json")
// The lock is only as good as the name, so there's no shared fallback like $USER.
function owner(): string {
  const name = process.env.OPENCODE_SESSION_ID || process.env.CODE_HEALTH_OWNER
  if (!name) throw new Fail("set OPENCODE_SESSION_ID (agents get it from OpenCode) or CODE_HEALTH_OWNER to a name unique to you")
  return name
}
const today = () => new Date().toLocaleDateString("en-CA")

export function loadAreas(): Record<string, string[]> {
  return JSON.parse(readFileSync(join(root, "scripts/code-health-areas.json"), "utf8"))
}

// A same-named test-tier area when every area has one; otherwise the changed-files tier, never a near match.
export function testCommand(areas: string[]): string {
  const tiers = Object.keys(JSON.parse(readFileSync(join(root, "TestPlans/tiers.json"), "utf8")).areas)
  const tier = areas.every((a) => tiers.includes(a)) ? `area ${areas.join(",")}` : "changed"
  return `~/bin/mac-sim-lease -- scripts/test-tier.sh ${tier}`
}

function swiftFilesAt(rev: string, scope: string[]): string[] {
  return git(["ls-tree", "-r", "-z", "--name-only", rev, "--", ...scope])
    .split("\0")
    .filter((p) => isSwift(p) && inScope(p, scope))
}

// Files other work is editing: unshipped commits (as the release train sees them) on the remote's branches and on
// this clone's other worktrees (detached ones too), those worktrees' uncommitted edits and open passes, active
// within `days`. Anything HEAD already contains isn't other work.
export function openBranchFiles(days: number): Map<string, Set<string>> {
  const owners = new Map<string, Set<string>>()
  const add = (path: string, label: string) => owners.set(path, (owners.get(path) ?? new Set()).add(label))
  const cutoff = Date.now() / 1000 - days * 86400
  const here = git(["symbolic-ref", "-q", "--short", "HEAD"], true).trim()
  const refs = new Map<string, string>()
  for (const block of git(["worktree", "list", "--porcelain"]).split("\n\n")) {
    const path = block.match(/^worktree (.+)$/m)?.[1]
    const branch = block.match(/^branch refs\/heads\/(.+)$/m)?.[1]
    if (!path || !existsSync(path) || realpathSync(path) === realpathSync(root)) continue
    const name = branch ?? `${basename(path)} (detached)`
    if (branch !== undefined ? branch !== here : /^detached$/m.test(block))
      refs.set(branch ? `refs/heads/${branch}` : block.match(/^HEAD ([0-9a-f]+)$/m)![1]!, name)
    const draftFile = join(git(["rev-parse", "--absolute-git-dir"], true, { cwd: path }).trim(), "code-health-pass.json")
    try {
      const draft = JSON.parse(readFileSync(draftFile, "utf8")) as PassRecord
      if (statSync(draftFile).mtimeMs / 1000 >= cutoff)
        for (const [file, status] of Object.entries(draft.files)) if (status !== "skipped") add(file, `open ${draft.area} pass in ${name}`)
    } catch {}
    const label = `${name} (uncommitted)`
    for (const entry of run(["status", "--porcelain", "-z", "-uno", "--no-renames"], { cwd: path }).stdout.split("\0")) {
      const file = entry.slice(3)
      const full = join(path, file)
      if (isSwift(file) && (!existsSync(full) || statSync(full).mtimeMs / 1000 >= cutoff)) add(file, label)
    }
  }
  const prefix = `refs/remotes/${remote()}/`
  for (const ref of git(["for-each-ref", "--format=%(refname)", prefix]).split("\n").filter(Boolean)) {
    const name = ref.slice(prefix.length)
    if (![here, "HEAD", "main", recordsBranch].includes(name)) refs.set(ref, name)
  }
  for (const [ref, label] of refs) {
    if (!(Number(git(["log", "-1", "--format=%ct", ref], true).trim()) >= cutoff)) continue
    if (run(["merge-base", "--is-ancestor", ref, "HEAD"]).status === 0) continue
    const files = git(
      ["log", "--cherry-pick", "--right-only", "--no-merges", "--no-renames", "--name-only", "--format=", `${mainRef()}...${ref}`],
      true,
    )
    for (const file of files.split("\n")) if (isSwift(file)) add(file, label)
  }
  return owners
}

function readDraft(): PassRecord | undefined {
  return existsSync(draftPath()) ? JSON.parse(readFileSync(draftPath(), "utf8")) : undefined
}

export function passStart(args: string[]): { record: PassRecord; test: string; replaced?: string } {
  const opts = parseArgs(args, ["kind", "model", "days"], ["take-over"])
  const names = (opts.positional[0] ?? "").split(",").filter(Boolean)
  const areas = loadAreas()
  const unknown = names.filter((n) => !areas[n])
  if (!names.length || unknown.length || opts.positional.length > 1)
    throw new Fail(`name an area (or a,b): ${Object.keys(areas).join(", ")}${unknown.length ? ` (unknown: ${unknown.join(", ")})` : ""}`)
  const kind = (single(opts, "kind") ?? "simplify") as Kind
  if (!kinds.includes(kind)) throw new Fail(`--kind is simplify or review`)
  const days = Number(single(opts, "days") ?? 2)
  if (!(days >= 0)) throw new Fail("--days takes a number")
  const previous = readDraft()
  if (previous && !opts.flags["take-over"])
    throw new Fail(
      `this worktree already has an open ${previous.area} pass owned by ${previous.owner}. Finish it (pass finish, with --take-over if its owner is gone) or replace it (pass start ${names.join(",")} --take-over).`,
    )
  const fetched = run(["fetch", "-q", remote(), `+refs/heads/main:${mainRef()}`])
  if (fetched.status !== 0) console.warn(`warning: couldn't fetch ${remote()}/main; open branches are compared with the last fetch`)
  const head = git(["rev-parse", "HEAD"]).trim()
  const scope = [...new Set(names.flatMap((n) => areas[n]!))]
  const inScopeFiles = swiftFilesAt(head, scope)
  if (!inScopeFiles.length) throw new Fail(`no Swift files in ${scope.join(" ")} at HEAD`)
  const open = openBranchFiles(days)
  const skipped = inScopeFiles
    .filter((f) => open.has(f))
    .map((path) => {
      const branches = [...open.get(path)!].sort()
      const more = branches.length > 3 ? ` and ${branches.length - 3} more` : ""
      return { path, reason: `open branch${branches.length > 1 ? "es" : ""} ${branches.slice(0, 3).join(", ")}${more}` }
    })
  const skippedPaths = new Set(skipped.map((s) => s.path))
  const record: PassRecord = {
    date: today(),
    kind,
    area: names.join("-"),
    model: single(opts, "model") ?? "unknown",
    owner: owner(),
    base: head,
    head,
    ...(previous && previous.owner !== owner() ? { takeover: { from: previous.owner, at: new Date().toISOString() } } : {}),
    scope,
    files: Object.fromEntries(inScopeFiles.map((f) => [f, skippedPaths.has(f) ? "skipped" : "clean"])),
    skipped,
    findings: [],
    resolved: [],
    notes: "",
  }
  const errors = validate(record)
  if (errors.length) throw new Error(`pass start built an invalid record: ${errors.join("; ")}`)
  writeFileSync(draftPath(), JSON.stringify(record, null, 2) + "\n")
  return { record, test: testCommand(names), replaced: previous?.owner }
}

// Code only: a branch may still carry hand-written records the train drops before landing it.
const codePaths = () => ["--", ":/", `:(top,exclude)${legacyDir}`]

function patchId(sha: string): string | undefined {
  const diff = git(["show", "--no-renames", "--no-ext-diff", "--no-color", "--format=commit %H", sha, ...codePaths()])
  return git(["patch-id", "--stable"], false, { input: diff }).split(" ")[0] || undefined
}

export function passFinish(args: string[]): { name: string; record: PassRecord; warnings: string[] } {
  const opts = parseArgs(args, ["unchecked", "finding", "resolved", "notes", "base"], ["take-over"])
  if (opts.positional.length) throw new Fail(`unexpected argument ${opts.positional[0]}`)
  const draft = readDraft()
  if (!draft) throw new Fail("no open pass in this worktree; run pass start <area> first")
  const draftErrors = validate(draft)
  if (draftErrors.length) throw new Fail(`the open pass is corrupt (${draftErrors.join("; ")}); start over with pass start <area> --take-over`)
  let takeover = draft.takeover
  if (draft.owner !== owner()) {
    if (!opts.flags["take-over"])
      throw new Fail(`this pass belongs to ${draft.owner}, not ${owner()}. Pass --take-over only if that session is gone.`)
    takeover = { from: draft.owner, at: new Date().toISOString() }
  }
  const base = git(["rev-parse", "--verify", "-q", `${single(opts, "base") ?? draft.base}^{commit}`], true).trim()
  if (!base) throw new Fail(`--base ${single(opts, "base")} isn't a commit`)
  if (run(["merge-base", "--is-ancestor", base, "HEAD"]).status !== 0)
    throw new Fail(`HEAD isn't based on the pass base ${base.slice(0, 9)} (rebased?); pass --base <the commit you rebased onto>`)
  const dirty = git(["status", "--porcelain", "--", ...draft.scope]).trim()
  if (dirty) throw new Fail(`commit or discard your edits in scope first:\n${dirty}`)
  const head = git(["rev-parse", "HEAD"]).trim()
  const changed = new Set(
    git(["diff", "--name-only", "--no-renames", "-z", base, head, "--", ...draft.scope])
      .split("\0")
      .filter((p) => isSwift(p) && inScope(p, draft.scope)),
  )
  const all = new Set([...swiftFilesAt(head, draft.scope), ...changed])
  const reasons = new Map(draft.skipped.map((s) => [s.path, s.reason]))
  for (const path of opts.flags.unchecked ?? []) {
    if (!all.has(path)) throw new Fail(`--unchecked ${path} isn't a Swift file in this pass's scope`)
    if (changed.has(path)) throw new Fail(`--unchecked ${path} was changed by this pass`)
    reasons.set(path, uncheckedReason)
  }
  const warnings = [...changed]
    .filter((p) => draft.files[p] === "skipped")
    .map((p) => `${p} changed although ${reasons.get(p)} edits it; the train parks a real conflict`)
  const files: Record<string, Status> = {}
  for (const path of [...all].sort()) files[path] = changed.has(path) ? "changed" : reasons.has(path) ? "skipped" : "clean"
  const headPatch = patchId(head)
  const record: PassRecord = {
    ...draft,
    owner: owner(),
    base,
    head,
    ...(headPatch ? { headPatch } : {}),
    ...(takeover ? { takeover } : {}),
    files,
    skipped: Object.entries(files)
      .filter(([, s]) => s === "skipped")
      .map(([path]) => ({ path, reason: reasons.get(path)! })),
    findings: opts.flags.finding ?? [],
    resolved: opts.flags.resolved ?? [],
    notes: single(opts, "notes") ?? "",
  }
  const errors = validate(record)
  if (errors.length) throw new Fail(`refusing to publish an invalid record:\n  ${errors.join("\n  ")}`)
  const stem = `${record.date}-${record.area}-${record.kind}`
  const [name] = publish(
    (existing) => {
      let name = `${stem}.json`
      for (let n = 2; existing.has(name); n++) name = `${stem}-${n}.json`
      return { [name]: JSON.stringify(record, null, 2) + "\n" }
    },
    `${record.area} ${record.kind} by ${record.owner}`,
  )
  rmSync(draftPath())
  return { name: name!, record, warnings }
}

// --- import: hand-written records from docs/code-health/passes (main before the ledger, or open branches) ---

const legacyDir = "docs/code-health/passes"
type Legacy = { source: string; name: string; text: string; tip?: string; landed?: boolean; added?: string }

function findingText(entry: unknown): string {
  if (typeof entry === "string") return entry
  const e = entry as Record<string, unknown>
  const str = (v: unknown): string => (Array.isArray(v) ? v.map(str).join(", ") : typeof v === "object" && v !== null ? JSON.stringify(v) : String(v))
  const tags = ["severity", "kind", "status"].filter((k) => e[k] != null).map((k) => str(e[k]))
  const place = [e.path ?? e.files, e.lines].filter((v) => v != null).map(str).join(" ")
  const body = [e.text, e.summary].find((v) => typeof v === "string") as string
  const rest = Object.entries(e)
    .filter(([k, v]) => v != null && !["severity", "kind", "status", "path", "files", "lines", "text", "summary"].includes(k))
    .map(([k, v]) => `${k}: ${str(v)}`)
  return [(tags.length ? `[${tags.join("/")}] ` : "") + (place ? `${place}: ` : "") + body, ...rest].join(" — ")
}

const isAncestor = (a: string, b: string, cwd?: string) => run(["merge-base", "--is-ancestor", a, b], { cwd }).status === 0

// Each argument is a record file, or a commit. Main's tip yields every record under docs/code-health/passes; a
// branch only the ones it adds or edits, since the rest it inherited from main. An older commit already on main
// yields nothing: main has each of its records, or a corrected copy.
function legacyRecords(args: string[]): Legacy[] {
  const main = git(["rev-parse", "--verify", "-q", mainRef()], true).trim()
  if (!main) throw new Fail(`no ${mainRef()}; git fetch ${remote()} first`)
  const out: Legacy[] = []
  for (const arg of args) {
    if (existsSync(arg) && statSync(arg).isFile()) {
      // A file committed in some worktree anchors like a ref: on that worktree's HEAD and the commit that added it.
      const cwd = dirname(realpathSync(arg))
      const tip = git(["rev-parse", "HEAD"], true, { cwd }).trim() || undefined
      const added = tip && git(["log", "--diff-filter=A", "--format=%H", "-1", "HEAD", "--", basename(arg)], true, { cwd }).trim()
      const landed = !!tip && isAncestor(tip, main)
      out.push({ source: arg, name: basename(arg), text: readFileSync(arg, "utf8"), tip, landed, added: added || undefined })
      continue
    }
    const tip = git(["rev-parse", "--verify", "-q", `${arg}^{commit}`], true).trim()
    if (!tip) throw new Fail(`${arg} is neither a file nor a commit`)
    const landed = isAncestor(tip, main)
    if (landed && tip !== main) {
      console.warn(`${arg} is already on ${remote()}/main; import ${remote()}/main instead`)
      continue
    }
    const paths = landed
      ? git(["ls-tree", "-z", "--name-only", `${tip}:${legacyDir}`], true).split("\0").map((n) => `${legacyDir}/${n}`)
      : git(["diff", "--name-only", "-z", "--no-renames", "--diff-filter=AM", `${main}...${tip}`, "--", legacyDir]).split("\0")
    for (const path of paths.filter((p) => p.endsWith(".json"))) {
      const added = git(["log", "--diff-filter=A", "--format=%H", "-1", tip, "--", path]).trim()
      out.push({ source: `${arg}:${path}`, name: basename(path), text: git(["show", `${tip}:${path}`]), tip, landed, added })
    }
  }
  return out
}

// Brings a hand-written record to the schema: object findings become text, extra keys and misfiled skip reasons
// fold into notes, directory scopes get their trailing slash. Anchoring when the recorded head isn't on the source:
// a landed source uses the commit that added the record (it's on main); an unlanded one keeps the recorded head if
// this clone has it (its headPatch finds the cherry-pick once it lands), else the report anchors on base, the fork
// point. Throws on anything the one validator still rejects.
export function normalizeLegacy(l: Legacy): PassRecord {
  let old: Record<string, any>
  try {
    old = JSON.parse(l.text)
    if (typeof old !== "object" || old === null || Array.isArray(old)) throw new Error("not an object")
  } catch (e) {
    throw new Fail(`${l.source}: invalid JSON (${(e as Error).message})`)
  }
  const isCommit = (sha: unknown): sha is string =>
    typeof sha === "string" && /^[0-9a-f]{7,40}$/.test(sha) && run(["cat-file", "-e", `${sha}^{commit}`]).status === 0
  const onTip = (sha: unknown): sha is string => isCommit(sha) && (!l.tip || isAncestor(sha, l.tip))
  const resolve = (rev: string) => git(["rev-parse", "--verify", "-q", `${rev}^{commit}`], true).trim()
  const head = onTip(old.head)
    ? resolve(old.head)
    : l.landed && l.added
      ? l.added
      : isCommit(old.head)
        ? resolve(old.head)
        : (l.added ?? "")
  const base = onTip(old.base)
    ? resolve(old.base)
    : l.landed && l.added
      ? resolve(`${l.added}^1`)
      : l.tip
        ? git(["merge-base", l.tip, mainRef()], true).trim()
        : ""
  const headPatch = head ? patchId(head) : undefined
  const list = (v: unknown) => (Array.isArray(v) ? v : (v ?? []))
  const files = typeof old.files === "object" && old.files !== null && !Array.isArray(old.files) ? Object.fromEntries(Object.entries(old.files).sort()) : old.files
  const skipped = list(old.skipped)
  const misfiled = Array.isArray(skipped) && files ? skipped.filter((s: any) => files[s?.path] !== "skipped") : []
  const notes = [
    old.notes,
    old.summary,
    old.branch && `branch: ${old.branch}`,
    ...misfiled.map((s: any) => `${s?.path}: ${s?.reason}`),
    head && head !== resolve(String(old.head)) && `recorded head ${old.head} isn't on ${l.source}; anchored at the commit that added this record`,
  ]
  const record: PassRecord = {
    date: old.date,
    kind: old.kind,
    area: old.area,
    model: old.model || "unknown",
    owner: old.owner || "unknown",
    base,
    head,
    ...(headPatch ? { headPatch } : {}),
    scope: Array.isArray(old.scope) ? old.scope.map((p: unknown) => (typeof p === "string" && !p.endsWith("/") && !p.endsWith(".swift") ? `${p}/` : p)) : old.scope,
    files,
    skipped: Array.isArray(skipped) ? skipped.filter((s: any) => !misfiled.includes(s)) : skipped,
    findings: Array.isArray(old.findings) ? old.findings.map(findingText) : list(old.findings),
    resolved: Array.isArray(old.resolved) ? old.resolved.map(findingText) : list(old.resolved),
    notes: notes.filter((n) => typeof n === "string" && n.trim()).join("; "),
  }
  const errors = validate(record)
  if (!head || !base) errors.push("head and base must be commits in this clone (git fetch first)")
  if (errors.length) throw new Fail(`${l.source}: ${errors.join("; ")}`)
  return record
}

// The same pass imported from its branch and later from main resolves to different heads, so identity is content.
const passKey = (r: PassRecord) =>
  JSON.stringify([r.date, r.kind, r.area, Object.entries(r.files).sort(), [...r.findings].sort(), [...r.resolved].sort()])

export function importRecords(args: string[]): { imported: string[]; already: string[] } {
  const opts = parseArgs(args, [], ["dry-run"])
  if (!opts.positional.length) throw new Fail(`usage: import <ref or file>… (e.g. anomaly/main, or a branch that adds ${legacyDir}/*.json)`)
  if (run(["fetch", "-q", remote(), `+refs/heads/main:${mainRef()}`]).status !== 0)
    console.warn(`warning: couldn't fetch ${remote()}/main; comparing with the last fetch`)
  const incoming = legacyRecords(opts.positional).map((l) => ({ name: l.name, record: normalizeLegacy(l) }))
  let already: string[] = []
  const build = (existing: Set<string>) => {
    const keys = new Set<string>()
    for (const { text } of readRecords())
      try {
        keys.add(passKey(JSON.parse(text)))
      } catch {}
    already = []
    const files: Record<string, string> = {}
    for (const { name, record } of incoming) {
      if (keys.has(passKey(record))) {
        already.push(name)
        continue
      }
      keys.add(passKey(record))
      const stem = name.replace(/\.json$/, "")
      let unique = name
      for (let n = 2; existing.has(unique) || unique in files; n++) unique = `${stem}-${n}.json`
      files[unique] = JSON.stringify(record, null, 2) + "\n"
    }
    return files
  }
  if (opts.flags["dry-run"]) {
    const fetchError = fetchRecords()
    if (fetchError) throw new Fail(`couldn't fetch ${remote()}/${recordsBranch}: ${fetchError}`)
    const tip = git(["rev-parse", "--verify", "-q", recordsRef()], true).trim()
    return { imported: Object.keys(build(new Set(tip ? git(["ls-tree", "-z", "--name-only", tip]).split("\0") : []))), already }
  }
  const imported = publish(build, "import hand-written pass records")
  return { imported, already }
}

// --- report ---

type LoadedPass = PassRecord & { file: string; anchor: string; order: number }
type Coverage = { pass: LoadedPass; since: number }
type FileHealth = {
  path: string
  area: string
  lines: number
  simplify?: Coverage
  review?: Coverage
  bucket: Bucket
}
type Bucket = "never" | "stale" | "fresh"

// The release train cherry-picks, so a pass's head usually lands under another sha. Anchor on head if it's on
// HEAD, else on the commit with head's patch id, else on base (not landed yet). Bad records are reported, not fatal.
function loadPasses(): { passes: LoadedPass[]; problems: string[]; fallbacks: string[] } {
  const problems: string[] = []
  const fallbacks: string[] = []
  const records: (PassRecord & { file: string })[] = []
  for (const { name, text } of readRecords()) {
    try {
      const record = JSON.parse(text)
      const errors = validate(record)
      if (errors.length) problems.push(`${name}: ${errors.join("; ")}`)
      else records.push({ ...record, file: name })
    } catch (e) {
      problems.push(`${name}: invalid JSON (${(e as Error).message})`)
    }
  }
  let landed: Map<string, string> | undefined
  const earliest = records.map((r) => r.date).sort()[0] ?? today()
  const since = new Date(Date.parse(earliest) - 86400000).toISOString().slice(0, 10)
  const byPatch = (patch: string) => {
    if (!landed) {
      landed = new Map()
      const log = git(["log", "-p", "--no-merges", "--no-renames", "--no-ext-diff", "--no-color", "--format=commit %H", `--since=${since}`, "HEAD", ...codePaths()])
      for (const line of git(["patch-id", "--stable"], false, { input: log }).split("\n")) {
        const [id, commit] = line.split(" ")
        if (id && commit && !landed.has(id)) landed.set(id, commit)
      }
    }
    return landed.get(patch)
  }
  const passes: LoadedPass[] = []
  for (const record of records) {
    try {
      let anchor = reachable(record.head) ? record.head : record.headPatch ? byPatch(record.headPatch) : undefined
      if (!anchor && reachable(record.base)) {
        anchor = record.base
        fallbacks.push(`${record.file}: head ${record.head.slice(0, 9)} hasn't landed on HEAD; anchored at base`)
      }
      if (!anchor) {
        problems.push(`${record.file}: neither head nor base is on HEAD`)
        continue
      }
      anchor = git(["rev-parse", anchor]).trim()
      passes.push({ ...record, anchor, order: Number(git(["log", "-1", "--format=%ct", anchor]).trim()) })
    } catch (e) {
      problems.push(`${record.file}: ${(e as Error).message}`)
    }
  }
  passes.sort((a, b) => a.date.localeCompare(b.date) || a.order - b.order)
  return { passes, problems, fallbacks }
}

// For one anchor: where each file it knew went (renames), and lines added + deleted since.
type Drift = { renamed: Map<string, string>; deleted: Set<string>; changed: Map<string, number> }
const driftCache = new Map<string, Drift>()

function driftSince(head: string): Drift {
  const cached = driftCache.get(head)
  if (cached) return cached
  const drift: Drift = { renamed: new Map(), deleted: new Set(), changed: new Map() }
  const args = ["-c", "core.quotePath=false", "diff", "-M", "-l99999", "-z", head, "HEAD", "--", ...universe]
  const status = git([...args.slice(0, 3), "--name-status", ...args.slice(3)]).split("\0")
  for (let i = 0; i < status.length - 1; ) {
    const code = status[i]!
    if (code.startsWith("R")) {
      drift.renamed.set(status[i + 1]!, status[i + 2]!)
      i += 3
    } else {
      if (code === "D") drift.deleted.add(status[i + 1]!)
      i += 2
    }
  }
  const numstat = git([...args.slice(0, 3), "--numstat", ...args.slice(3)]).split("\0")
  for (let i = 0; i < numstat.length - 1; ) {
    const [added, deleted, path] = numstat[i]!.split("\t")
    const lines = (Number(added) || 0) + (Number(deleted) || 0)
    if (path === "") {
      drift.changed.set(numstat[i + 2]!, lines)
      i += 3
    } else {
      drift.changed.set(path!, lines)
      i += 1
    }
  }
  driftCache.set(head, drift)
  return drift
}

function currentFiles(): { path: string; lines: number }[] {
  return git(["ls-files", "-z", "--", ...universe])
    .split("\0")
    .filter(isSwift)
    .filter((p) => existsSync(join(root, p)))
    .map((path) => ({ path, lines: readFileSync(join(root, path), "utf8").split("\n").length }))
}

function bucketFor(cov: Coverage | undefined, lines: number): Bucket {
  if (!cov) return "never"
  return cov.since >= staleLines || cov.since > staleShare * lines ? "stale" : "fresh"
}

type Finding = { text: string; pass: LoadedPass; areas: string[] }

export function buildReport() {
  const fetchError = fetchRecords()
  if (fetchError) console.warn(`warning: couldn't fetch ${remote()}/${recordsBranch} (${fetchError}); using the last fetch`)
  driftCache.clear()
  const { passes, problems, fallbacks } = loadPasses()
  const files = currentFiles()
  const byPath = new Map<string, FileHealth>(
    files.map((f) => [f.path, { path: f.path, area: areaOf(f.path), lines: f.lines, bucket: "never" as Bucket }]),
  )
  for (const pass of passes) {
    const drift = driftSince(pass.anchor)
    for (const [path, status] of Object.entries(pass.files)) {
      if (status === "skipped" || drift.deleted.has(path)) continue
      const now = drift.renamed.get(path) ?? path
      const health = byPath.get(now)
      if (!health) continue
      health[pass.kind] = { pass, since: drift.changed.get(now) ?? 0 }
    }
  }
  for (const h of byPath.values()) {
    const latest = [h.simplify, h.review].filter(Boolean).sort((a, b) => a!.since - b!.since)[0]
    h.bucket = bucketFor(latest, h.lines)
  }
  const resolved = new Set(passes.flatMap((p) => p.resolved))
  const findings: Finding[] = passes.flatMap((pass) => {
    const passAreas = [...new Set(Object.keys(pass.files).filter(isSwift).map(areaOf))]
    return pass.findings
      .filter((text) => !resolved.has(text))
      .map((text) => {
        const named = [...new Set((text.match(/OpenCode[A-Za-z]*\/[\w+./-]+/g) ?? []).map(areaOf))]
        return { text, pass, areas: named.length ? named : passAreas }
      })
  })
  return { passes, problems, fallbacks, files: [...byPath.values()], findings }
}

type Report = ReturnType<typeof buildReport>

function rollup(report: Report) {
  const areas = new Map<string, FileHealth[]>()
  for (const f of report.files) areas.set(f.area, [...(areas.get(f.area) ?? []), f])
  const pct = (part: number, whole: number) => (whole ? Math.round((100 * part) / whole) : 0)
  return [...areas.entries()]
    .map(([area, files]) => {
      const lines = files.reduce((n, f) => n + f.lines, 0)
      const sum = (keep: (f: FileHealth) => boolean) => files.filter(keep).reduce((n, f) => n + f.lines, 0)
      return {
        area,
        files: files.length,
        lines,
        fresh: pct(sum((f) => f.bucket === "fresh"), lines),
        never: pct(sum((f) => f.bucket === "never"), lines),
        simplifyFresh: pct(sum((f) => bucketFor(f.simplify, f.lines) === "fresh"), lines),
        simplifyNever: pct(sum((f) => !f.simplify), lines),
        reviewFresh: pct(sum((f) => bucketFor(f.review, f.lines) === "fresh"), lines),
        reviewNever: pct(sum((f) => !f.review), lines),
        findings: report.findings.filter((x) => x.areas.includes(area)).length,
      }
    })
    .sort((a, b) => b.lines - a.lines)
}

function staleness(f: FileHealth) {
  const latest = [f.simplify, f.review].filter(Boolean).sort((a, b) => a!.since - b!.since)[0]
  return latest ? latest.since : 0
}

function lastLabel(cov: Coverage | undefined) {
  return cov ? `${cov.pass.date} (+${cov.since})` : "never"
}

function markdown(report: Report): string {
  const rows = rollup(report)
  const total = rows.reduce(
    (t, r) => ({ files: t.files + r.files, lines: t.lines + r.lines }),
    { files: 0, lines: 0 },
  )
  const pct = (b: Bucket) =>
    Math.round((100 * report.files.filter((f) => f.bucket === b).reduce((n, f) => n + f.lines, 0)) / total.lines)
  const never = report.files.filter((f) => f.bucket === "never").sort((a, b) => b.lines - a.lines).slice(0, 20)
  const stale = report.files
    .filter((f) => f.bucket === "stale")
    .sort((a, b) => staleness(b) - staleness(a))
    .slice(0, 20)
  const out = [
    "# Code health",
    "",
    "Which Swift files a simplify or review pass has covered, and how much each has changed since.",
    `Generated by \`bun scripts/code-health.ts render\` from the pass records on this branch, against`,
    `\`${git(["rev-parse", "--short=9", "HEAD"]).trim()}\`. Passes record themselves with \`pass start\` and \`pass finish\``,
    "(docs/code-health.md on main); never edit this branch by hand.",
    "",
    "A file is **covered** by the last pass that marked it `changed` or `clean`. It's **stale** once more",
    `than ${staleShare * 100}% of its lines or ${staleLines}+ lines have changed since that pass landed`,
    "(`git diff --numstat`, following renames), **fresh** otherwise, and **never covered** if no pass has",
    "read it. Percentages are weighted by lines. Earlier passes were seeded from commit history and the",
    "simplify audits: seeded simplify passes list only the files their commits touched.",
    "",
    "## By area",
    "",
    `${total.files} files, ${total.lines.toLocaleString("en-US")} lines: ${pct("fresh")}% fresh, ${pct("stale")}% stale, ${pct("never")}% never covered by either kind of pass.`,
    "",
    "Simplified and Reviewed show fresh / never for that kind of pass alone.",
    "",
    "| Area | Files | Lines | Fresh | Never | Simplified | Reviewed | Findings |",
    "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ...rows.map(
      (r) =>
        `| ${r.area} | ${r.files} | ${r.lines.toLocaleString("en-US")} | ${r.fresh}% | ${r.never}% | ${r.simplifyFresh}% / ${r.simplifyNever}% | ${r.reviewFresh}% / ${r.reviewNever}% | ${r.findings} |`,
    ),
    "",
    "## Biggest never-covered files",
    "",
    "| File | Lines |",
    "| --- | ---: |",
    ...never.map((f) => `| ${f.path} | ${f.lines} |`),
    "",
    "## Stalest files",
    "",
    "Lines changed since the most recent pass that covered them.",
    "",
    "| File | Lines | Changed since | Last simplify | Last review |",
    "| --- | ---: | ---: | --- | --- |",
    ...stale.map(
      (f) => `| ${f.path} | ${f.lines} | ${staleness(f)} | ${lastLabel(f.simplify)} | ${lastLabel(f.review)} |`,
    ),
    "",
    "## Open findings",
    "",
    ...(report.findings.length
      ? report.findings.map((x) => `- ${x.text} (${x.pass.date} ${x.pass.area} ${x.pass.kind})`)
      : ["None recorded."]),
    "",
    ...(report.problems.length ? ["## Unreadable records", "", ...report.problems.map((p) => `- ${p}`), ""] : []),
    "## Passes",
    "",
    "| Record | Kind | Area | Model | Head | Changed | Clean | Skipped |",
    "| --- | --- | --- | --- | --- | ---: | ---: | ---: |",
    ...[...report.passes].reverse().map((p) => {
      const count = (s: Status) => Object.values(p.files).filter((v) => v === s).length
      return `| ${p.file} | ${p.kind} | ${p.area} | ${p.model} | \`${p.head.slice(0, 9)}\` | ${count("changed")} | ${count("clean")} | ${count("skipped")} |`
    }),
    "",
  ]
  return out.join("\n")
}

function check(): number {
  const fetchError = fetchRecords()
  if (fetchError) console.warn(`warning: couldn't fetch ${remote()}/${recordsBranch} (${fetchError}); using the last fetch`)
  const { passes, problems, fallbacks } = loadPasses()
  for (const w of fallbacks) console.warn(`warning: ${w}`)
  for (const e of problems) console.error(`error: ${e}`)
  console.log(`${passes.length + problems.length} records, ${problems.length} errors, ${fallbacks.length} warnings`)
  return problems.length ? 1 : 0
}

// Fixture repo with a bare remote: start → finish round trip (open-branch skips, owner lock, take-over, unique
// names, detached and draft-holding worktrees, upstream deletions), malformed records rejected by validate and by
// finish, report surviving bad records, a pass whose head the train cherry-picked anchoring on the landed commit,
// and import from main, from a branch and from a file in either order.
function selfTest(): number {
  const saved = { root, remote: process.env.CODE_HEALTH_REMOTE, session: process.env.OPENCODE_SESSION_ID, owner: process.env.CODE_HEALTH_OWNER }
  const dir = mkdtempSync(join(tmpdir(), "code-health-"))
  const failures: string[] = []
  const expect = (name: string, ok: boolean, detail: unknown = "") => ok || failures.push(`${name}: ${JSON.stringify(detail)}`)
  const throws = (fn: () => unknown, pattern: RegExp) => {
    try {
      fn()
      return "no error"
    } catch (e) {
      return pattern.test((e as Error).message) ? true : (e as Error).message
    }
  }
  try {
    delete process.env.CODE_HEALTH_REMOTE
    delete process.env.CODE_HEALTH_OWNER
    delete process.env.OPENCODE_SESSION_ID
    root = join(realpathSync(dir), "work")
    const wt = join(realpathSync(dir), "other")
    const write = (path: string, text: string, base = root) => {
      mkdirSync(join(base, path, ".."), { recursive: true })
      writeFileSync(join(base, path), text)
    }
    const commit = (message: string, cwd = root) => {
      git(["add", "-A"], false, { cwd })
      git(["commit", "-qm", message], false, { cwd })
    }
    git(["init", "-q", "--bare", join(dir, "remote.git")], false, { cwd: dir })
    mkdirSync(root)
    git(["init", "-q", "-b", "main"])
    for (const [k, v] of [["user.email", "t@t"], ["user.name", "t"], ["commit.gpgsign", "false"]]) git(["config", k!, v!])
    git(["remote", "add", "anomaly", join(dir, "remote.git")])
    write("scripts/code-health-areas.json", JSON.stringify({ voice: ["OpenCode/Voice/"], tuning: ["OpenCode/Tuning/"] }))
    write("TestPlans/tiers.json", JSON.stringify({ areas: { voice: { paths: [] } } }))
    for (const f of ["A", "B", "C", "E"]) write(`OpenCode/Voice/${f}.swift`, `${f}\n`)
    write("OpenCode/Tuning/T.swift", "t\n")
    commit("code")
    git(["push", "-q", "anomaly", "main"])
    git(["worktree", "add", "-q", wt, "-b", "fix/other"])
    write("OpenCode/Voice/C.swift", "C2\n", wt)
    commit("other work", wt)
    git(["checkout", "-q", "-b", "pass"])

    expect("tuning has no tier, so it runs changed", testCommand(["tuning"]).endsWith("test-tier.sh changed"))
    expect("voice runs its own area", testCommand(["voice"]).endsWith("test-tier.sh area voice"))

    expect("start refuses without an owner name", throws(() => passStart(["voice"]), /OPENCODE_SESSION_ID/) === true)
    process.env.OPENCODE_SESSION_ID = "ses_a"
    const started = passStart(["voice", "--model", "m"])
    expect("start skips what an open branch edits", started.record.skipped[0]?.reason === "open branch fix/other", started.record.skipped)
    expect("start records the owner", started.record.owner === "ses_a")
    expect("a second start refuses", throws(() => passStart(["voice"]), /already has an open voice pass/) === true)
    write("OpenCode/Voice/A.swift", "A2\n")
    expect("finish refuses uncommitted edits", throws(() => passFinish([]), /commit or discard/) === true)
    commit("simplify A")
    process.env.OPENCODE_SESSION_ID = "ses_b"
    expect("finish refuses another owner", throws(() => passFinish([]), /belongs to ses_a/) === true)
    process.env.OPENCODE_SESSION_ID = "ses_a"
    expect("finish rejects --unchecked outside scope", throws(() => passFinish(["--unchecked", "OpenCode/Nope.swift"]), /isn't a Swift file/) === true)
    expect("finish rejects --unchecked on a changed file", throws(() => passFinish(["--unchecked", "OpenCode/Voice/A.swift"]), /was changed/) === true)
    const finished = passFinish(["--finding", "split OpenCode/Voice/B.swift"])
    const files = finished.record.files
    expect("finish fills statuses from git", files["OpenCode/Voice/A.swift"] === "changed" && files["OpenCode/Voice/B.swift"] === "clean" && files["OpenCode/Voice/C.swift"] === "skipped", files)
    expect("finish records the patch id", typeof finished.record.headPatch === "string")
    const pushed = git(["show", `refs/heads/${recordsBranch}:${finished.name}`], true, { cwd: join(dir, "remote.git") })
    expect("record is pushed to the records branch", validate(JSON.parse(pushed || "null")).length === 0 && finished.name === `${today()}-voice-simplify.json`, finished.name)
    expect("draft is cleared", !existsSync(draftPath()))
    const recordsCommit = git(["log", "-1", "--format=%s", `refs/heads/${recordsBranch}`], false, { cwd: join(dir, "remote.git") })
    expect("records-branch commits skip CI", recordsCommit.includes("[ci skip]"), recordsCommit)

    const detached = join(realpathSync(dir), "detached")
    git(["worktree", "add", "-q", "--detach", detached, "main"])
    write("OpenCode/Voice/B.swift", "B2\n", detached)
    commit("detached work", detached)
    writeFileSync(join(git(["rev-parse", "--absolute-git-dir"], false, { cwd: wt }).trim(), "code-health-pass.json"), JSON.stringify(started.record))
    git(["push", "-q", "anomaly", "HEAD:refs/heads/mine"])
    git(["fetch", "-q", "anomaly"])
    git(["checkout", "-q", "--detach"])
    const open = openBranchFiles(2)
    git(["checkout", "-q", "pass"])
    expect("a detached worktree's commits count as open work", [...(open.get("OpenCode/Voice/B.swift") ?? [])].includes("detached (detached)"), [...open])
    expect("another worktree's open pass counts as open work", [...(open.get("OpenCode/Voice/A.swift") ?? [])].includes("open voice pass in fix/other"), [...open])
    expect("a branch HEAD already contains isn't other work", ![...open.values()].some((labels) => labels.has("mine")), [...open])
    git(["worktree", "remove", "--force", detached])
    rmSync(join(git(["rev-parse", "--absolute-git-dir"], false, { cwd: wt }).trim(), "code-health-pass.json"))

    passStart(["voice"])
    git(["checkout", "-q", "main"])
    rmSync(join(root, "OpenCode/Voice/E.swift"))
    commit("upstream drops E")
    git(["push", "-q", "anomaly", "main"])
    git(["checkout", "-q", "pass"])
    git(["rebase", "-q", "main"])
    process.env.OPENCODE_SESSION_ID = "ses_c"
    const taken = passFinish(["--take-over", "--base", "main", "--unchecked", "OpenCode/Voice/B.swift"])
    expect("files deleted upstream drop out of the record", !("OpenCode/Voice/E.swift" in taken.record.files), taken.record.files)
    expect("take-over is noted", taken.record.takeover?.from === "ses_a" && taken.record.owner === "ses_c", taken.record)
    expect("unchecked files are skipped", taken.record.files["OpenCode/Voice/B.swift"] === "skipped", taken.record.files)
    expect("a second record gets a unique name", taken.name === `${today()}-voice-simplify-2.json`, taken.name)
    passStart(["voice"])
    expect("restarting your own pass isn't a take-over", passStart(["voice", "--take-over"]).record.takeover === undefined)
    writeFileSync(draftPath(), JSON.stringify({ ...readDraft(), files: ["OpenCode/Voice/A.swift"] }))
    expect("finish refuses a corrupt draft", throws(() => passFinish(["--take-over"]), /corrupt/) === true)
    rmSync(draftPath())

    const good = JSON.parse(pushed)
    const bad: [string, unknown][] = [
      ["files array", { ...good, files: ["OpenCode/Voice/A.swift"] }],
      ["object findings", { ...good, findings: [{ text: "x" }] }],
      ["unknown key", { ...good, branch: "fix/x" }],
      ["skipped without reason", { ...good, skipped: [] }],
      ["outside scope", { ...good, files: { ...good.files, "OpenCode/Core/X.swift": "clean" } }],
      ["glob scope", { ...good, scope: [] }],
      ["no kind", { ...good, kind: undefined }],
      ["array date", { ...good, date: [good.date] }],
      ["impossible date", { ...good, date: "2026-02-30" }],
      ["out-of-range date", { ...good, date: "2026-99-99" }],
      ["number head", { ...good, head: 1234567 }],
      ["array base", { ...good, base: [good.base] }],
    ]
    for (const [name, record] of bad) expect(`validate rejects ${name}`, validate(JSON.parse(JSON.stringify(record))).length > 0)
    expect("validate accepts the pushed record", validate(good).length === 0, validate(good))

    const tip = git(["rev-parse", recordsRef()]).trim()
    const broken = commitFiles(
      tip,
      {
        "zz-bad-json.json": "{nope",
        "zz-bad-shape.json": JSON.stringify(bad[0]![1]),
        "zz-bad-date.json": JSON.stringify({ ...good, date: [good.date] }),
        "zz-bad-head.json": JSON.stringify({ ...good, head: 1234567 }),
      },
      "bad",
    )
    git(["push", "-q", "anomaly", `${broken}:refs/heads/${recordsBranch}`])
    git(["checkout", "-q", "main"])
    write("OpenCode/Voice/D.swift", "d\n")
    commit("main moves on")
    git(["cherry-pick", "pass"])
    const report = buildReport()
    expect("report lists every bad record", report.problems.length === 4 && report.problems.every((p) => p.startsWith("zz-bad-")), report.problems)
    expect("render survives bad records", throws(() => markdown(report), /^$/) === "no error")
    const landed = git(["rev-parse", "HEAD"]).trim()
    expect("cherry-picked heads anchor on the landed commit", report.passes.length === 2 && report.passes.every((p) => p.anchor === landed), report.passes.map((p) => p.anchor))
    const a = report.files.find((f) => f.path === "OpenCode/Voice/A.swift")
    expect("report still covers good records", a?.simplify?.since === 0 && a.bucket === "fresh", a)

    const legacy = {
      date: "2026-01-01",
      kind: "simplify",
      area: "voice",
      base: "0000000",
      head: "deadbeef1",
      scope: ["OpenCode/Voice"],
      files: { "OpenCode/Voice/B.swift": "clean", "OpenCode/Voice/A.swift": "changed" },
      skipped: [{ path: "OpenCode/Voice/A.swift", reason: "open branch fix/x" }],
      findings: [{ severity: "high", path: "OpenCode/Voice/A.swift", text: "split it" }],
      summary: "old summary",
    }
    write(`${legacyDir}/2026-01-01-voice-simplify.json`, JSON.stringify(legacy))
    commit("hand-written record")
    git(["push", "-q", "anomaly", "main"])
    const addedOnMain = git(["rev-parse", "HEAD"]).trim()
    expect("import --dry-run pushes nothing", importRecords(["main", "--dry-run"]).imported.length === 1 && !readRecords().some((r) => r.name.startsWith("2026-01-01")))
    const first = importRecords(["main"])
    const imported = JSON.parse(git(["show", `${recordsRef()}:2026-01-01-voice-simplify.json`], true) || "null")
    expect("import publishes the record", first.imported.length === 1 && validate(imported).length === 0, first)
    expect("import flattens findings and folds extra keys", imported?.findings[0] === "[high] OpenCode/Voice/A.swift: split it" && imported.notes.startsWith("old summary"), imported)
    expect("import fixes directory scopes and misfiled skips", imported?.scope[0] === "OpenCode/Voice/" && imported.skipped.length === 0 && imported.notes.includes("OpenCode/Voice/A.swift: open branch fix/x"), imported)
    expect("a landed record with a lost head anchors on the commit that added it", imported?.head === addedOnMain && imported.base === git(["rev-parse", `${addedOnMain}^`]).trim(), imported)
    const reordered = join(root, "reordered.json")
    writeFileSync(reordered, JSON.stringify({ ...legacy, head: addedOnMain, files: { "OpenCode/Voice/A.swift": "changed", "OpenCode/Voice/B.swift": "clean" } }))
    const again = importRecords(["main", reordered])
    expect("import skips records already there, whatever their key order", again.imported.length === 0 && again.already.length === 2, again)

    write(`${legacyDir}/2025-12-31-voice-simplify.json`, JSON.stringify({ ...legacy, kind: "tidy" }))
    commit("malformed hand-written record")
    git(["push", "-q", "anomaly", "main"])
    expect("import refuses a malformed record", throws(() => importRecords(["main"]), /kind "tidy"/) === true)
    const malformedOnMain = git(["rev-parse", "HEAD"]).trim()

    git(["checkout", "-q", "-b", "orig", "main"])
    write("OpenCode/Tuning/T.swift", "t2\n")
    commit("simplify T")
    const recordedHead = git(["rev-parse", "HEAD"]).trim()
    git(["checkout", "-q", "-b", "legacy", "main"])
    write("OpenCode/Tuning/U.swift", "u\n")
    commit("unrelated")
    git(["cherry-pick", "orig"])
    const rebasedHead = git(["rev-parse", "HEAD"]).trim()
    const branchRecord = { ...legacy, area: "tuning", scope: ["OpenCode/Tuning/"], files: { "OpenCode/Tuning/T.swift": "changed" }, skipped: [], head: recordedHead }
    write(`${legacyDir}/2026-01-02-tuning-simplify.json`, JSON.stringify(branchRecord))
    commit("branch record")
    const fromBranch = importRecords(["legacy"])
    const tuning = JSON.parse(git(["show", `${recordsRef()}:2026-01-02-tuning-simplify.json`], true) || "null")
    expect("a branch imports only its own records, not ones inherited from main", fromBranch.imported.join() === "2026-01-02-tuning-simplify.json", fromBranch)
    expect("an unlanded record keeps its rebased-away head and falls back to the fork point", tuning?.head === recordedHead && tuning.headPatch === patchId(rebasedHead) && tuning.base === git(["rev-parse", "main"]).trim(), tuning)
    git(["checkout", "-q", "main"])
    git(["cherry-pick", rebasedHead])
    git(["push", "-q", "anomaly", "main"])
    const trained = buildReport().passes.find((p) => p.file === "2026-01-02-tuning-simplify.json")
    expect("the train's landed copy anchors the imported pass", trained?.anchor === git(["rev-parse", "HEAD"]).trim(), trained)
    const warn = console.warn
    console.warn = () => {}
    const stale = throws(() => importRecords([malformedOnMain]), /^$/)
    console.warn = warn
    expect("an older commit already on main imports nothing", stale === "no error", stale)
  } catch (e) {
    failures.push(`threw: ${(e as Error).stack}`)
  } finally {
    root = saved.root
    for (const [key, value] of [["CODE_HEALTH_REMOTE", saved.remote], ["OPENCODE_SESSION_ID", saved.session], ["CODE_HEALTH_OWNER", saved.owner]] as const)
      if (value === undefined) delete process.env[key]
      else process.env[key] = value
    rmSync(dir, { recursive: true, force: true })
  }
  for (const f of failures) console.error(`self-test failed: ${f}`)
  console.log(failures.length ? `self-test: ${failures.length} failed` : "self-test: ok")
  return failures.length ? 1 : 0
}

function printReport(report: Report) {
  const rows = rollup(report)
  console.log("area            files    lines  fresh  never  simp-fresh  simp-never  rev-fresh  rev-never  findings")
  for (const r of rows)
    console.log(
      [
        r.area.padEnd(14),
        String(r.files).padStart(6),
        String(r.lines).padStart(8),
        `${r.fresh}%`.padStart(6),
        `${r.never}%`.padStart(6),
        `${r.simplifyFresh}%`.padStart(11),
        `${r.simplifyNever}%`.padStart(11),
        `${r.reviewFresh}%`.padStart(10),
        `${r.reviewNever}%`.padStart(10),
        String(r.findings).padStart(9),
      ].join(" "),
    )
  console.log("\nbiggest never covered:")
  for (const f of report.files.filter((f) => f.bucket === "never").sort((a, b) => b.lines - a.lines).slice(0, 20))
    console.log(`  ${String(f.lines).padStart(5)}  ${f.path}`)
  console.log("\nstalest:")
  for (const f of report.files.filter((f) => f.bucket === "stale").sort((a, b) => staleness(b) - staleness(a)).slice(0, 20))
    console.log(`  +${String(staleness(f)).padEnd(5)} ${String(f.lines).padStart(5)}  ${f.path}`)
  console.log(`\nopen findings: ${report.findings.length}`)
  for (const p of report.problems) console.error(`skipped record ${p}`)
}

function printPass(record: PassRecord) {
  const count = (s: Status) => Object.values(record.files).filter((v) => v === s).length
  console.log(`${record.area} ${record.kind}: ${count("changed")} changed, ${count("clean")} clean, ${count("skipped")} skipped`)
  for (const s of record.skipped) console.log(`  skip ${s.path}: ${s.reason}`)
}

function main(command: string | undefined, rest: string[]): number {
  switch (command) {
    case "pass": {
      const [sub, ...args] = rest
      if (sub === "start") {
        const { record, test, replaced } = passStart(args)
        if (replaced) console.log(`replaced the open pass owned by ${replaced}`)
        printPass(record)
        console.log(`scope: ${record.scope.join(" ")}  owner: ${record.owner}`)
        console.log(`test:  ${test}`)
        console.log("Don't edit skipped files. When done, commit, then: bun scripts/code-health.ts pass finish [--unchecked <path>…] [--finding <text>]…")
        return 0
      }
      if (sub === "finish") {
        const { name, record, warnings } = passFinish(args)
        for (const w of warnings) console.warn(`warning: ${w}`)
        printPass(record)
        console.log(`recorded ${remote()}/${recordsBranch}:${name}`)
        return 0
      }
      throw new Fail("usage: pass start <area> | pass finish")
    }
    case "report": {
      const report = buildReport()
      if (rest.includes("--json"))
        console.log(
          JSON.stringify(
            {
              areas: rollup(report),
              files: report.files.map((f) => ({
                path: f.path,
                area: f.area,
                lines: f.lines,
                bucket: f.bucket,
                simplify: f.simplify && { date: f.simplify.pass.date, file: f.simplify.pass.file, since: f.simplify.since },
                review: f.review && { date: f.review.pass.date, file: f.review.pass.file, since: f.review.since },
              })),
              findings: report.findings.map((x) => ({ text: x.text, pass: x.pass.file, areas: x.areas })),
              problems: report.problems,
            },
            null,
            2,
          ),
        )
      else printReport(report)
      return 0
    }
    case "render": {
      const report = buildReport()
      publish(() => ({ "README.md": markdown(report) }), "render report")
      console.log(`published ${remote()}/${recordsBranch}:README.md`)
      return 0
    }
    case "check":
      return rest.includes("--self-test") ? selfTest() : check()
    case "import": {
      const { imported, already } = importRecords(rest)
      const dry = rest.includes("--dry-run") ? "would import" : "imported"
      for (const name of imported) console.log(`${dry} ${remote()}/${recordsBranch}:${name}`)
      for (const name of already) console.log(`already there: ${name}`)
      if (imported.length || already.length)
        console.log(`Now delete ${legacyDir} from the source branch; correct-check rejects it on main.`)
      return 0
    }
    default:
      console.error("usage: bun scripts/code-health.ts pass start <area> | pass finish | report [--json] | render | check [--self-test] | import <ref|file>… [--dry-run]")
      return 2
  }
}

if (import.meta.main) {
  try {
    process.exit(main(process.argv[2], process.argv.slice(3)))
  } catch (e) {
    console.error(`code-health: ${e instanceof Fail ? e.message : (e as Error).stack}`)
    process.exit(1)
  }
}
