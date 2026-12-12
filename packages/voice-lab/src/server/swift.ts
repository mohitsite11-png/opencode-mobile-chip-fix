// A small reader for the Swift literals the voice code is built from: string
// literals (with their interpolations kept as expressions), and the
// dictionary/array/RealtimeJSON literals its tool schemas are written in.
// It reads source text only; it never runs Swift.

export type Segment = string | { expr: string }
export type Template = Segment[]

export class SwiftReadError extends Error {}

const isIdent = (c: string | undefined) => !!c && /[A-Za-z0-9_]/.test(c)

/** Skips whitespace and comments from `i`. */
export function skipTrivia(src: string, i: number): number {
  for (;;) {
    while (i < src.length && /\s/.test(src[i]!)) i++
    if (src.startsWith("//", i)) {
      const nl = src.indexOf("\n", i)
      i = nl < 0 ? src.length : nl + 1
      continue
    }
    if (src.startsWith("/*", i)) {
      const close = src.indexOf("*/", i + 2)
      i = close < 0 ? src.length : close + 2
      continue
    }
    return i
  }
}

/** Parses a string literal starting at `i` (`"`, `"""`, `#"`). */
export function parseString(src: string, i: number): { template: Template; end: number } {
  let hashes = 0
  while (src[i] === "#") {
    hashes++
    i++
  }
  if (src[i] !== '"') throw new SwiftReadError(`Expected a string at ${i}`)
  const multiline = src.startsWith('"""', i)
  const closer = (multiline ? '"""' : '"') + "#".repeat(hashes)
  const escape = "\\" + "#".repeat(hashes)
  let body: string
  let end: number
  if (multiline) {
    const open = i + 3
    const firstNewline = src.indexOf("\n", open)
    // Find the closing delimiter on its own line.
    let search = firstNewline + 1
    let close = -1
    for (;;) {
      const nl = src.indexOf("\n", search)
      const line = src.slice(search, nl < 0 ? src.length : nl)
      const trimmed = line.trimStart()
      if (trimmed.startsWith(closer)) {
        close = search + (line.length - trimmed.length)
        break
      }
      if (nl < 0) throw new SwiftReadError("Unterminated multi-line string")
      search = nl + 1
    }
    const indent = src.slice(src.lastIndexOf("\n", close) + 1, close)
    const lines = src.slice(firstNewline + 1, src.lastIndexOf("\n", close)).split("\n")
    body = lines.map((line) => (line.startsWith(indent) ? line.slice(indent.length) : line.trimStart())).join("\n")
    // A backslash at a line's end joins it to the next.
    body = body.replace(new RegExp(escapeRegex(escape) + "\\n", "g"), "")
    end = close + closer.length
    // Interpolations may span lines in theory; we scan `body` as one string.
    return { template: scanContent(body, escape), end }
  }
  // Single line: find the closing quote, skipping escapes and interpolations.
  let j = i + 1
  const start = j
  while (j < src.length) {
    if (src.startsWith(escape + "(", j)) {
      j = skipInterpolation(src, j + escape.length + 1)
      continue
    }
    if (src.startsWith(escape, j)) {
      j += escape.length + 1
      continue
    }
    if (src.startsWith(closer, j)) break
    if (src[j] === "\n") throw new SwiftReadError("Unterminated string")
    j++
  }
  body = src.slice(start, j)
  end = j + closer.length
  return { template: scanContent(body, escape), end }
}

const escapeRegex = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")

/** From just inside `\(`, returns the index after its closing `)`. */
function skipInterpolation(src: string, i: number): number {
  let depth = 1
  while (i < src.length) {
    const c = src[i]!
    if (c === '"' || (c === "#" && src[i + 1] === '"')) {
      i = parseString(src, i).end
      continue
    }
    if (c === "(") depth++
    if (c === ")") {
      depth--
      if (depth === 0) return i + 1
    }
    i++
  }
  throw new SwiftReadError("Unterminated interpolation")
}

function scanContent(body: string, escape: string): Template {
  const out: Template = []
  let text = ""
  let i = 0
  while (i < body.length) {
    if (body.startsWith(escape, i)) {
      const k = i + escape.length
      const c = body[k]
      if (c === "(") {
        const close = skipInterpolation(body, k + 1)
        if (text) out.push(text)
        text = ""
        out.push({ expr: body.slice(k + 1, close - 1).trim() })
        i = close
        continue
      }
      const simple: Record<string, string> = { n: "\n", t: "\t", r: "\r", "0": "\0", '"': '"', "'": "'", "\\": "\\" }
      if (c && c in simple) {
        text += simple[c]
        i = k + 1
        continue
      }
      if (c === "u" && body[k + 1] === "{") {
        const close = body.indexOf("}", k)
        text += String.fromCodePoint(parseInt(body.slice(k + 2, close), 16))
        i = close + 1
        continue
      }
      text += escape
      i = k
      continue
    }
    text += body[i]
    i++
  }
  if (text) out.push(text)
  return out
}

/** A template without interpolations, as text. */
export function plain(template: Template, what = "string"): string {
  return template
    .map((s) => {
      if (typeof s !== "string") throw new SwiftReadError(`${what} has an interpolation \\(${s.expr}); expected plain text`)
      return s
    })
    .join("")
}

/** The `{ … }` body after the first match of `signature`, as [start, end). */
export function bodyOf(src: string, signature: string | RegExp, from = 0): [number, number] {
  let at: number
  if (typeof signature === "string") at = src.indexOf(signature, from)
  else {
    const re = new RegExp(signature.source, signature.flags.includes("g") ? signature.flags : signature.flags + "g")
    re.lastIndex = from
    at = re.exec(src)?.index ?? -1
  }
  if (at < 0) throw new SwiftReadError(`Couldn't find ${signature}`)
  let i = at
  // Skip to the opening brace, past strings in a default argument or signature.
  while (i < src.length && src[i] !== "{") {
    if (src[i] === '"') i = parseString(src, i).end
    else i++
  }
  const open = i
  let depth = 0
  while (i < src.length) {
    i = skipTrivia(src, i)
    const c = src[i]
    if (c === '"' || (c === "#" && src[i + 1] === '"')) {
      i = parseString(src, i).end
      continue
    }
    if (c === "{") depth++
    if (c === "}") {
      depth--
      if (depth === 0) return [open + 1, i]
    }
    i++
  }
  throw new SwiftReadError(`Unbalanced body for ${signature}`)
}

/** Every string literal in [start, end), in order. */
export function literalsIn(src: string, start: number, end: number): Template[] {
  const out: Template[] = []
  let i = start
  while (i < end) {
    i = skipTrivia(src, i)
    if (i >= end) break
    const c = src[i]
    if (c === '"' || (c === "#" && src[i + 1] === '"' && !isIdent(src[i - 1]))) {
      const parsed = parseString(src, i)
      out.push(parsed.template)
      i = parsed.end
      continue
    }
    i++
  }
  return out
}

/** `static let NAME = <string literal>` (or `let`/`var`), within [from, to). */
export function constantTemplate(src: string, name: string, from = 0, to = src.length): Template {
  const re = new RegExp(`(?:static\\s+)?(?:let|var)\\s+${escapeRegex(name)}\\s*(?::\\s*String\\s*)?=\\s*`, "g")
  re.lastIndex = from
  const match = re.exec(src)
  if (!match || match.index >= to) throw new SwiftReadError(`Couldn't find constant ${name}`)
  return parseString(src, match.index + match[0].length).template
}

/** `NAME = <number>` / `NAME: Int = <number>` / `NAME: TimeInterval = 30 * 60`. */
export function constantNumber(src: string, name: string, from = 0): number {
  const re = new RegExp(`(?:let|var)\\s+${escapeRegex(name)}\\s*(?::\\s*[A-Za-z0-9]+\\s*)?=\\s*([0-9_.\\s*]+)`, "g")
  re.lastIndex = from
  const match = re.exec(src)
  if (!match) throw new SwiftReadError(`Couldn't find number ${name}`)
  return match[1]!
    .split("*")
    .map((part) => Number(part.replace(/_/g, "").trim()))
    .reduce((a, b) => a * b, 1)
}

/** A Swift `Duration` literal (`.milliseconds(180)`, `.seconds(1)`, `.zero`) in milliseconds. */
export function durationMs(text: string): number {
  const t = text.trim()
  if (t === ".zero") return 0
  const match = t.match(/^\.(milliseconds|seconds)\(([0-9_.]+)\)$/)
  if (!match) throw new SwiftReadError(`Unreadable duration ${text}`)
  const n = Number(match[2]!.replace(/_/g, ""))
  return match[1] === "seconds" ? n * 1000 : n
}

// MARK: Values

export type SwiftValue = string | number | boolean | null | SwiftValue[] | { [key: string]: SwiftValue }

/** Parses a literal value: strings, numbers, booleans, arrays, dictionaries, and RealtimeJSON cases. */
export function parseValue(src: string, i: number): { value: SwiftValue; end: number } {
  i = skipTrivia(src, i)
  const c = src[i]
  let result: { value: SwiftValue; end: number }
  if (c === '"' || (c === "#" && src[i + 1] === '"')) {
    const parsed = parseString(src, i)
    result = { value: plain(parsed.template), end: parsed.end }
  } else if (c === "[") {
    result = parseCollection(src, i)
  } else if (c === ".") {
    const match = /^\.([a-z]+)/.exec(src.slice(i))!
    const name = match[1]!
    let j = i + match[0].length
    if (name === "null") result = { value: null, end: j }
    else {
      j = skipTrivia(src, j)
      if (src[j] !== "(") throw new SwiftReadError(`Unexpected .${name} at ${i}`)
      const inner = parseValue(src, j + 1)
      const close = skipTrivia(src, inner.end)
      if (src[close] !== ")") throw new SwiftReadError(`Expected ) after .${name}(…) at ${close}`)
      result = { value: inner.value, end: close + 1 }
    }
  } else if (/[0-9-]/.test(c ?? "")) {
    const match = /^-?[0-9_]+(\.[0-9_]+)?/.exec(src.slice(i))!
    result = { value: Number(match[0].replace(/_/g, "")), end: i + match[0].length }
  } else if (src.startsWith("true", i) && !isIdent(src[i + 4])) result = { value: true, end: i + 4 }
  else if (src.startsWith("false", i) && !isIdent(src[i + 5])) result = { value: false, end: i + 5 }
  else if (src.startsWith("nil", i) && !isIdent(src[i + 3])) result = { value: null, end: i + 3 }
  else throw new SwiftReadError(`Unreadable value at ${i}: ${src.slice(i, i + 40)}`)
  // A trailing cast (`as [String: Any]`) says nothing about the value.
  const after = skipTrivia(src, result.end)
  if (src.startsWith("as", after) && !isIdent(src[after + 2])) {
    let j = after + 2
    let depth = 0
    while (j < src.length) {
      const d = src[j]
      if (d === "[" || d === "(") depth++
      else if (d === "]" || d === ")") {
        if (depth === 0) break
        depth--
      } else if (d === "," && depth === 0) break
      j++
    }
    result.end = j
  }
  return result
}

function parseCollection(src: string, i: number): { value: SwiftValue; end: number } {
  let j = skipTrivia(src, i + 1)
  if (src[j] === ":") {
    j = skipTrivia(src, j + 1)
    return { value: {}, end: j + 1 }
  }
  if (src[j] === "]") return { value: [], end: j + 1 }
  const items: SwiftValue[] = []
  const dict: Record<string, SwiftValue> = {}
  let isDict: boolean | undefined
  for (;;) {
    j = skipTrivia(src, j)
    if (src[j] === "]") return { value: isDict ? dict : items, end: j + 1 }
    const first = parseValue(src, j)
    j = skipTrivia(src, first.end)
    if (src[j] === ":") {
      isDict = true
      const value = parseValue(src, j + 1)
      dict[String(first.value)] = value.value
      j = skipTrivia(src, value.end)
    } else {
      isDict = false
      items.push(first.value)
    }
    if (src[j] === ",") j++
    else if (src[j] !== "]") throw new SwiftReadError(`Expected , or ] at ${j}: ${src.slice(j, j + 40)}`)
  }
}

export type Argument = { label?: string; value: SwiftValue }

/** Parses a call's arguments from just after its `(`. */
export function parseArguments(src: string, i: number): { args: Argument[]; end: number } {
  const args: Argument[] = []
  let j = skipTrivia(src, i)
  if (src[j] === ")") return { args, end: j + 1 }
  for (;;) {
    j = skipTrivia(src, j)
    const label = /^([a-zA-Z_][a-zA-Z0-9_]*)\s*:(?!:)/.exec(src.slice(j))
    let name: string | undefined
    if (label && !src.slice(j).startsWith("true") && !src.slice(j).startsWith("false")) {
      name = label[1]
      j += label[0].length
    }
    const value = parseValue(src, j)
    args.push({ label: name, value: value.value })
    j = skipTrivia(src, value.end)
    if (src[j] === ",") {
      j++
      continue
    }
    if (src[j] === ")") return { args, end: j + 1 }
    throw new SwiftReadError(`Expected , or ) at ${j}: ${src.slice(j, j + 40)}`)
  }
}

/** Every call `name(` in [start, end), with its parsed arguments. */
export function callsIn(src: string, name: string, start: number, end: number): Argument[][] {
  const calls: Argument[][] = []
  let i = start
  while (i < end) {
    i = skipTrivia(src, i)
    if (i >= end) break
    const c = src[i]
    if (c === '"') {
      i = parseString(src, i).end
      continue
    }
    if (src.startsWith(name + "(", i) && !isIdent(src[i - 1]) && src[i - 1] !== ".") {
      const parsed = parseArguments(src, i + name.length + 1)
      calls.push(parsed.args)
      i = parsed.end
      continue
    }
    i++
  }
  return calls
}
