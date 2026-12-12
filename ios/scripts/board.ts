#!/usr/bin/env bun
// The team board from the terminal: sets up this checkout once, then calls the board's MCP tools.
//   bun scripts/board.ts setup --name "Ryan"     join the board, save .board.local.json (gitignored), print a sign-in link
//   bun scripts/board.ts join '{"task":"Voice call captions"}'
//   bun scripts/board.ts brief '{"as":"Zorbleflax"}'
//   bun scripts/board.ts tools                  list tools and their arguments
//   bun scripts/board.ts link [path|OC-12]      a signed-in link for this person (/, /shipped, a feature)
//   bun scripts/board.ts link --revoke <link>   revoke one link (--revoke-all: every link of this person)
//   bun scripts/board.ts upload <file> --feature OC-12 --role before|after|prototype [--title "…"] [--as <agent>]
//   bun scripts/board.ts scrawl-link [--project opencode-ios] --person <id> [--no-forward] [--label "…"] | list | --revoke <ct_…>
// Never prints the token.
import { existsSync, writeFileSync } from 'node:fs'
import { basename, dirname, extname, join } from 'node:path'

const DEFAULT_URL = 'https://opencode-team-board.anomalyco.workers.dev'
const FILE = '.board.local.json'
type Local = { url: string; name: string; token: string }

const root = join(dirname(new URL(import.meta.url).pathname), '..')
// Worktrees share the main checkout's file, so each new worktree doesn't need its own setup.
const common = Bun.spawnSync(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], { cwd: root }).stdout.toString().trim()
const main = common ? dirname(common) : root
// BOARD_LOCAL points somewhere else, e.g. for a throwaway test identity.
const paths = process.env.BOARD_LOCAL ? [process.env.BOARD_LOCAL] : [...new Set([join(root, FILE), join(main, FILE)])]

const [command, ...rest] = Bun.argv.slice(2)
const flag = (name: string) => {
  const i = rest.indexOf(`--${name}`)
  return i >= 0 ? rest[i + 1] : undefined
}
const positional = rest.filter((a, i) => !a.startsWith('--') && !rest[i - 1]?.startsWith('--'))
const fail = (message: string, code = 1): never => {
  console.error(message)
  process.exit(code)
}

async function load(): Promise<Local | undefined> {
  const path = paths.find((p) => existsSync(p))
  return path ? ((await Bun.file(path).json()) as Local) : undefined
}

async function api(local: Local, path: string, init: RequestInit = {}): Promise<any> {
  const res = await fetch(`${local.url}${path}`, { ...init, headers: { Authorization: `Bearer ${local.token}`, 'Content-Type': 'application/json', ...init.headers } })
  if (res.status === 401) fail(`The board rejected the token in ${FILE}. Run: bun scripts/board.ts setup --name "${local.name}" --force`)
  const json = (await res.json().catch(() => ({}))) as any
  if (!res.ok) fail(`${path}: ${json.error ?? res.status}`)
  return json
}

/** "OC-12" or "R-12" opens that card/review; anything else is a board path. */
const boardPath = (arg?: string) => (!arg ? '/' : /^[A-Z]+-\d+$/i.test(arg) ? `/?open=${arg.toUpperCase()}` : arg.startsWith('/') ? arg : `/${arg}`)
const signInLink = async (local: Local, path?: string) => (await api(local, '/api/login-link', { method: 'POST', body: JSON.stringify({ path: boardPath(path) }) })).url as string

if (!command) fail('usage: bun scripts/board.ts setup --name "<Person>" | <tool> [json-args] | tools | link [path] | upload <file> --feature OC-x --role <role> | whoami', 64)

if (command === 'setup') {
  const name = flag('name')?.trim()
  if (!name) fail('usage: bun scripts/board.ts setup --name "<Person>"', 64)
  const existing = await load()
  if (existing && !rest.includes('--force')) {
    console.log(`Already set up as ${existing.name} on ${existing.url}. Pass --force to set up again.`)
    process.exit(0)
  }
  const url = (flag('url') ?? DEFAULT_URL).replace(/\/$/, '')
  const invite = flag('invite') ?? (await Bun.file(join(root, 'AGENTS.md')).text()).match(/Team board invite code: `([^`]+)`/)?.[1]
  if (!invite) fail('No invite code: pass --invite <code> (it’s in AGENTS.md under Team Board).')
  const res = await fetch(`${url}/api/join`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ name, inviteCode: invite }) })
  const json = (await res.json().catch(() => ({}))) as { person?: { id: string; name: string }; created?: boolean; token?: string; error?: string }
  if (!res.ok || !json.token || !json.person) fail(`Couldn’t join the board: ${json.error ?? res.status}`)
  const local = { url, name: json.person!.name, token: json.token! }
  const path = process.env.BOARD_LOCAL ?? join(main, FILE)
  writeFileSync(path, JSON.stringify(local, null, 2) + '\n', { mode: 0o600 })
  console.log(`${json.created ? 'Added' : 'Found'} ${local.name} on the board. Saved ${path}.`)
  console.log(`Sign in to the board (this link is for ${local.name} only): ${await signInLink(local)}`)
  console.log(`Next: bun scripts/board.ts join '{"task":"<what you’re working on>"}'`)
  process.exit(0)
}

const found = await load()
if (!found) {
  fail(
    [
      `This checkout isn’t set up for the team board (no ${FILE}).`,
      'Ask the user once: “Want me to set you up on the team board? What name should I use?”',
      'Then run: bun scripts/board.ts setup --name "<their name>"',
    ].join('\n'),
    2,
  )
}
const local = found!

if (command === 'whoami') {
  console.log(`${local.name} on ${local.url}`)
  process.exit(0)
}

if (command === 'link') {
  if (rest.includes('--revoke-all')) {
    console.log(`Revoked ${(await api(local, '/api/login-link/revoke', { method: 'POST', body: JSON.stringify({ all: true }) })).revoked} sign-in links.`)
  } else if (rest.includes('--revoke')) {
    const code = flag('revoke') ?? fail('usage: bun scripts/board.ts link --revoke <link or code>', 64)
    await api(local, '/api/login-link/revoke', { method: 'POST', body: JSON.stringify({ code }) })
    console.log('Revoked that sign-in link.')
  } else {
    console.log(await signInLink(local, positional[0]))
  }
  process.exit(0)
}

if (command === 'scrawl-link' || command === 'team-link') {
  if (positional[0] === 'list') {
    const { tokens } = await api(local, '/api/admin/scrawl-tokens')
    console.log(
      tokens.length
        ? tokens
            .map((t: any) => `${t.id} ${t.person} on ${t.project}${t.forward ? '' : ' (no forward)'}${t.label ? ` · ${t.label}` : ''} · ${new Date(t.createdAt).toISOString().slice(0, 10)}${t.revokedAt ? ' · revoked' : ''}`)
            .join('\n')
        : 'No Scrawl links.',
    )
  } else if (rest.includes('--revoke')) {
    const id = flag('revoke') ?? fail('usage: bun scripts/board.ts scrawl-link --revoke <ct_…>', 64)
    const { token } = await api(local, `/api/admin/scrawl-tokens/${encodeURIComponent(id!)}`, { method: 'DELETE' })
    console.log(`Revoked ${token.id} (${token.person} on ${token.project}).`)
  } else {
    const person = flag('person') ?? flag('member') ?? fail('usage: bun scripts/board.ts scrawl-link [--project <id>] --person <id> [--no-forward] [--label "…"] | list | --revoke <ct_…>', 64)
    const targetProject = flag('project') ?? 'opencode-ios'
    const minted = await api(local, '/api/admin/scrawl-tokens', {
      method: 'POST',
      body: JSON.stringify({ project: targetProject, person, forward: !rest.includes('--no-forward'), label: flag('label') }),
    })
    const personName = flag('name') ?? minted.personName ?? `${person.charAt(0).toUpperCase()}${person.slice(1)}`
    const teamJoin =
      targetProject === 'opencode-ios'
        ? `opencode://team/join?${new URLSearchParams({ member: minted.record.person, name: personName, url: minted.base, t: minted.token }).toString()}`
        : undefined
    console.log(minted.joinLink ?? teamJoin ?? minted.link ?? `${minted.base} with token ${minted.token}`)
    console.error(`${minted.record.id}: ${minted.record.person} on ${minted.record.project}${minted.record.forward ? '' : ', not forwarded'}`)
  }
  process.exit(0)
}

if (command === 'upload') {
  const TYPES: Record<string, string> = {
    '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.avif': 'image/avif', '.gif': 'image/gif',
    '.mp4': 'video/mp4', '.mov': 'video/quicktime', '.webm': 'video/webm',
  }
  const file = positional[0]
  const feature = flag('feature')?.toUpperCase()
  const role = flag('role') ?? 'other'
  if (!file || !feature) fail('usage: bun scripts/board.ts upload <file> --feature OC-12 --role before|after|prototype [--title "…"] [--as <agent>]', 64)
  if (!existsSync(file!)) fail(`No such file: ${file}`)
  const type = TYPES[extname(file!).toLowerCase()] ?? fail(`Unsupported file type ${extname(file!)}: use png, jpg, webp, avif, gif, mp4, mov or webm.`)
  const put = async (path: string, contentType: string) =>
    (await api(local, '/api/media', { method: 'POST', headers: { 'Content-Type': contentType, 'X-Filename': basename(path) }, body: Bun.file(path) })).url as string
  // A poster frame for videos, so the board shows a still before playing.
  let poster: string | undefined
  if (type.startsWith('video/') && Bun.which('ffmpeg')) {
    const still = join(process.env.TMPDIR ?? '/tmp', `board-poster-${Date.now()}.jpg`)
    const r = Bun.spawnSync(['ffmpeg', '-loglevel', 'error', '-y', '-ss', '0.5', '-i', file!, '-frames:v', '1', '-vf', "scale='min(1280,iw)':-2", '-q:v', '3', still])
    if (r.exitCode === 0 && existsSync(still)) poster = await put(still, 'image/jpeg')
  }
  const url = await put(file!, type!)
  const title = flag('title') ?? basename(file!, extname(file!))
  const as = flag('as')
  const review = flag('review')?.toUpperCase()
  const link = { feature, title, url, role, ...(poster ? { poster } : {}), ...(review ? { ref: { review } } : {}) }
  if (as) {
    await call('attach', { as, ...link })
    console.log(`Media URL: ${url}`)
  } else {
    const a = await api(local, `/api/features/${encodeURIComponent(feature!)}/attachments`, { method: 'POST', body: JSON.stringify(link) })
    console.log(`Attached to ${a.feature}: [${a.role} · ${a.kind}${a.round ? ` · round ${a.round}` : ''}] ${a.title} — ${a.url}`)
  }
  process.exit(0)
}

async function call(tool: string, args?: unknown) {
  const body = tool === 'tools' ? { jsonrpc: '2.0', id: 1, method: 'tools/list' } : { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: tool, arguments: args ?? {} } }
  const res = await fetch(`${local.url}/mcp`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${local.token}`, 'Content-Type': 'application/json', Accept: 'application/json, text/event-stream' },
    body: JSON.stringify(body),
  })
  if (res.status === 401) fail(`The board rejected the token in ${FILE}. Run: bun scripts/board.ts setup --name "${local.name}" --force`)
  const text = await res.text()
  const line = text.startsWith('{') ? text : text.split('\n').find((l) => l.startsWith('data:'))?.slice(5)
  if (!line) fail(`Unexpected reply from the board (${res.status}).`)
  const msg = JSON.parse(line!)
  if (msg.error) fail(msg.error.message)
  if (tool === 'tools') {
    for (const t of msg.result.tools) console.log(`${t.name}(${Object.keys(t.inputSchema?.properties ?? {}).join(', ')}): ${t.description}`)
  } else {
    console.log(msg.result.content.map((c: { text: string }) => c.text).join('\n'))
    if (msg.result.isError) process.exit(1)
  }
}

await call(command, command === 'tools' ? undefined : JSON.parse(rest[0] ?? '{}'))
