// VoiceTranscriptTail (VoiceTranscript.swift): the conversation tail that
// travels with each delegation. Undelivered user words are the next request.

type Role = "user" | "assistant"

type Entry = {
  key: number
  providerID?: string
  role: Role
  text: string
  version: number
  sent: number
  sentText?: string
  reserved?: number
  reservedText?: string
}

export type Capture = {
  lines: string[]
  versions: Map<number, number>
  texts: Map<number, string>
  userWords: string[]
  omitted: boolean
}

export const captureText = (capture: Capture) => capture.userWords.join(" ")

export class TranscriptTail {
  private entries: Entry[] = []
  private nextKey = 0
  private evictedIDs = new Set<string>()
  private omittedUndelivered = false

  constructor(
    private readonly limits = { maxLines: 12, maxCharacters: 2000, omittedNote: "[earlier conversation omitted]" },
    private readonly maxUndeliveredEntries = 60,
    private readonly maxUndeliveredCharacters = 20_000,
  ) {}

  private delivered = (e: Entry) => e.version <= e.sent && e.reserved === undefined
  private pending = (e: Entry) => e.version > Math.max(e.sent, e.reserved ?? 0)

  record(role: Role, raw: string, providerID?: string): "added" | "updated" | "duplicate" | "outsideTail" | "empty" {
    const text = raw.trim()
    if (!text) return "empty"
    if (providerID) {
      const existing = this.entries.find((e) => e.providerID === providerID)
      if (existing) {
        if (existing.text === text) return "duplicate"
        existing.text = text
        existing.version++
        this.evict()
        return "updated"
      }
      if (this.evictedIDs.has(providerID)) return "outsideTail"
    }
    this.entries.push({ key: this.nextKey++, providerID, role, text, version: 1, sent: 0 })
    this.evict()
    return "added"
  }

  capture(): Capture {
    const capture: Capture = { lines: [], versions: new Map(), texts: new Map(), userWords: [], omitted: false }
    for (const entry of this.entries) {
      const delivered = Math.max(entry.sent, entry.reserved ?? 0)
      if (entry.version <= delivered) continue
      const label = entry.sent > 0 ? `${entry.role} (updated utterance)` : entry.role
      capture.lines.push(`${label}: ${entry.text}`)
      capture.versions.set(entry.key, entry.version)
      capture.texts.set(entry.key, entry.text)
      if (entry.role === "user") {
        let words = entry.text
        const previous = entry.reservedText ?? entry.sentText
        if (previous !== undefined && entry.text.startsWith(previous)) words = entry.text.slice(previous.length).trim()
        if (words) capture.userWords.push(words)
      }
      entry.reserved = entry.version
      entry.reservedText = entry.text
    }
    if (this.omittedUndelivered && capture.lines.length) {
      this.omittedUndelivered = false
      capture.omitted = true
      capture.lines.unshift(this.limits.omittedNote)
      if (capture.userWords.length) capture.userWords.unshift(this.limits.omittedNote)
    }
    return capture
  }

  accept(capture: Capture) {
    for (const entry of this.entries) {
      const version = capture.versions.get(entry.key)
      if (version === undefined) continue
      if (version > entry.sent) {
        entry.sent = version
        entry.sentText = capture.texts.get(entry.key)
      }
      if (entry.reserved === version) {
        entry.reserved = undefined
        entry.reservedText = undefined
      }
    }
    this.evict()
  }

  release(capture: Capture) {
    if (capture.omitted) this.omittedUndelivered = true
    for (const entry of this.entries) {
      const version = capture.versions.get(entry.key)
      if (version !== undefined && entry.reserved === version) {
        entry.reserved = undefined
        entry.reservedText = undefined
      }
    }
  }

  /** The continuity tail: newest lines within the bounds. */
  get lines(): string[] {
    const { maxLines, maxCharacters } = this.limits
    const kept: string[] = []
    let characters = 0
    let keptUser = false
    for (const entry of [...this.entries].reverse()) {
      const line = `${entry.role}: ${entry.text}`
      const separator = kept.length ? 1 : 0
      if (kept.length >= maxLines || characters + separator + line.length > maxCharacters) {
        const prefix = `${entry.role}: …`
        const room = maxCharacters - characters - separator - prefix.length
        if (kept.length < maxLines && (!kept.length || (entry.role === "user" && !keptUser)) && room > 0) {
          kept.push(prefix + entry.text.slice(-room))
        }
        break
      }
      kept.push(line)
      characters += separator + line.length
      keptUser ||= entry.role === "user"
    }
    return kept.reverse()
  }

  private get characterCount() {
    return this.entries.reduce((t, e) => t + e.role.length + 2 + e.text.length, Math.max(0, this.entries.length - 1))
  }

  private evict() {
    const newestUser = [...this.entries].reverse().find((e) => e.role === "user")?.key
    while (this.entries.length > this.limits.maxLines || this.characterCount > this.limits.maxCharacters) {
      const index = this.entries.findIndex((e) => this.delivered(e) && e.key !== newestUser)
      if (index < 0) break
      this.remove(index)
    }
    for (;;) {
      const pending = this.entries.map((e, i) => [e, i] as const).filter(([e]) => this.pending(e)).map(([, i]) => i)
      const characters = pending.reduce((t, i) => t + this.entries[i]!.text.length, 0)
      const userPending = pending.filter((i) => this.entries[i]!.role === "user")
      const keep = userPending.length ? userPending[userPending.length - 1] : pending[pending.length - 1]
      const oldest = pending[0]
      if (oldest === undefined || keep === undefined || oldest >= keep) break
      if (!(pending.length > this.maxUndeliveredEntries || characters > this.maxUndeliveredCharacters)) break
      this.remove(oldest)
      this.omittedUndelivered = true
    }
  }

  private remove(index: number) {
    const [removed] = this.entries.splice(index, 1)
    if (removed?.providerID) this.evictedIDs.add(removed.providerID)
  }
}
