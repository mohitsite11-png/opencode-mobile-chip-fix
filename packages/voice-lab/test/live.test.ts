import { expect, test } from "bun:test"
import { LiveCoordinator } from "../src/core/live.ts"
import { readSpec } from "../src/server/spec.ts"

const spec = readSpec()
const timing = { ...spec.timing, liveResultMaxHold: 5000, liveAnswerSpeakingHold: 15_000, liveAnswerStartWait: 1200 }

function coordinator(policy: "main" | "branch") {
  let now = 0
  const c = new LiveCoordinator(spec, timing, { event() {}, wire() {}, append() {}, marker() {} }, { enqueue() {}, flush: () => 0 }, () => ({}) as any, () => now, policy)
  const any = c as any
  return { c: any, at: (t: number) => (now = t) }
}

// A result lands during a long user turn; the agent then replies for 12 s.
function scenario(policy: "main" | "branch") {
  const { c, at } = coordinator(policy)
  at(10_000)
  c.gate.noteUserSpoke(10_000)
  c.idleAnnouncements.push({ record: { queuedAt: 10_000 } })
  at(20_000)
  c.gate.noteUserSpoke(20_000) // last words
  at(21_000)
  c.noteAssistantSpeech(true) // the reply to the user starts
  at(26_500) // 6.5 s after the user stopped, 5.5 s into the reply
  return c.announcementDelay(26_500)
}

test("main: the limit lets a held result clip the reply to the user", () => {
  expect(scenario("main")).toBeUndefined()
})

test("branch: a result held since before the reply waits while it's spoken", () => {
  expect(scenario("branch")).toBe(900)
})

test("branch: the reply's protection ends 15 s after it began", () => {
  const { c, at } = coordinator("branch")
  at(10_000)
  c.gate.noteUserSpoke(10_000)
  c.idleAnnouncements.push({ record: { queuedAt: 10_000 } })
  at(21_000)
  c.noteAssistantSpeech(true)
  at(36_100)
  expect(c.announcementDelay(36_100)).toBeUndefined()
})

test("branch: mic speech and settled 1.2 s silence hold across a 600 ms transcript gap", () => {
  const { c: main, at: atMain } = coordinator("main")
  const { c: branch, at: atBranch } = coordinator("branch")
  main.ready = true
  branch.ready = true
  main.ws = { readyState: 1, send() {}, close() {} }
  branch.ws = { readyState: 1, send() {}, close() {} }
  const speech = new Int16Array(2400).fill(2000)

  // Result queued at t=10s; last transcript delta at t=15s; mic speech continues through t=15.6s (600 ms transcript gap).
  for (const [c, at] of [[main, atMain], [branch, atBranch]] as const) {
    at(10_000)
    c.gate.noteUserSpoke(10_000)
    c.idleAnnouncements.push({ record: { queuedAt: 10_000 } })
    at(15_000)
    c.gate.noteUserSpoke(15_000)
    at(15_300)
    c.sendAudio(speech)
    at(15_600)
  }

  // main only saw the t=15s transcript delta (600 ms > 450 ms userPause, and 5.6s > 5s maxHold) -> releases mid-sentence!
  expect(main.announcementDelay(15_600)).toBeUndefined()
  // branch updated lastUserSpeechAt from mic audio at 15.3s -> holds (1200 ms replyWait left, 900 ms userSpeechHold left).
  expect(branch.gate.userSpeechHold(15_600, true)).toBe(900)
  expect(branch.announcementDelay(15_600)).toBe(1200)
  // Even 600 ms without mic speech (at 15.9s) is still held under the 1.2s settled silence (600 ms userSpeechHold, 900 ms replyWait).
  atBranch(15_900)
  expect(branch.gate.userSpeechHold(15_900, true)).toBe(600)
  expect(branch.announcementDelay(15_900)).toBe(900)
  // Once 1.5s replyWait / 1.2s settled silence passes (at 16.8s), the result is released.
  atBranch(16_800)
  expect(branch.announcementDelay(16_800)).toBeUndefined()
})

test("branch: uncorroborated mic energy never holds results, and mid-story backchannels never promote mid-story results", () => {
  const { c, at } = coordinator("branch")
  c.ready = true
  c.ws = { readyState: 1, send() {}, close() {} }
  const speech = new Int16Array(2400).fill(5000)

  // 1. Mic energy with no ASR transcript does not hold the result:
  at(1000)
  c.sendAudio(speech)
  c.idleAnnouncements.push({ record: { queuedAt: 1000 } })
  expect(c.announcementDelay(1000)).toBeUndefined()

  // 2. Story starts at t=5000 (after user spoke at 4000); result lands mid-story at t=6000;
  // user backchannels at t=7000 while story continues -> still expires at 5s from 7000 (t=12000), not 15s!
  c.idleAnnouncements = []
  at(4000)
  c.gate.noteUserSpoke(4000)
  at(5000)
  c.noteAssistantSpeech(true)
  at(6000)
  c.idleAnnouncements.push({ record: { queuedAt: 6000 } })
  at(7000)
  c.gate.noteUserSpoke(7000)
  at(7100)
  c.noteAssistantSpeech(true, true)
  at(12_100)
  expect(c.announcementDelay(12_100)).toBeUndefined()
})


