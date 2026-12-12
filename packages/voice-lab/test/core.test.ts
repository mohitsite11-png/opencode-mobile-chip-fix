import { describe, expect, test } from "bun:test"
import { QuietGate } from "../src/core/gates.ts"
import { buildInstructions, buildRetarget } from "../src/core/instructions.ts"
import { expressions } from "../src/core/spec.ts"
import { TranscriptTail, captureText } from "../src/core/tail.ts"
import { chunks, claimsUnstartedWork, commentaryChunks, formatHandoff, framing, hasUserSpeechEnergy, hasWords, parseHandoff } from "../src/core/text.ts"
import { readSpec } from "../src/server/spec.ts"

const spec = readSpec()

describe("spec read from Swift", () => {
  test("has no problems", () => expect(spec.problems).toEqual([]))
  test("reads the delegator's tools and the Realtime tools", () => {
    expect(spec.delegator.tools.map((t) => t.name)).toContain("send_message")
    expect(spec.instructions.realtimeTools.map((t) => t.name)).toEqual(["delegate", "end_voice_session"])
  })
  test("templates only use expressions the lab can render", () => {
    const context = { sessionTitle: "T", directoryName: "d", recentMessages: ["user: a"], previousTail: ["user: b"], isNewSession: false, managesSessions: true, status: "idle" }
    for (const engine of ["gpt-live", "realtime"] as const) expect(buildInstructions(spec, context, engine)).toContain("You are OpenCode")
    const retarget = buildRetarget(spec, context, "gpt-live")
    expect(retarget).toStartWith("Session changed.")
    expect(retarget).toContain(`It is idle. The user switched screens themselves and knows where they are: don't announce or mention the move. Otherwise nothing changes`)
    expect(expressions(spec.instructions.live)).toContain("attachment(context)")
  })
})

describe("handoff", () => {
  test("formats and parses back", () => {
    const text = formatHandoff(spec, { instruction: "Run the tests", transcriptDelta: ["user: run the tests"], framing: "Running the tests." })
    expect(text.startsWith(spec.handoff.header)).toBe(true)
    expect(text).toContain('"instruction" : "Run the tests"')
    expect(parseHandoff(text)).toMatchObject({ instruction: "Run the tests", framing: "Running the tests." })
  })
  test("framing that names nothing is dropped", () => {
    expect(framing(spec, "Let me look into that.")).toBeUndefined()
    expect(framing(spec, "Checking the README.")).toBe("Checking the README.")
  })
})

describe("chunking", () => {
  test("splits at sentence boundaries under the limit", () => {
    const text = "One sentence here. ".repeat(200)
    const parts = chunks(text, 1400)
    expect(parts.every((p) => p.length <= 1400)).toBe(true)
    expect(parts[0]!.endsWith(".")).toBe(true)
  })
  test("commentary drops [COMPLETE] and code blocks", () => {
    expect(commentaryChunks("[COMPLETE] Done.\n```\ncode\n```\nAll good.", spec)).toEqual(["Done.\n\nAll good."])
  })
  test("tags are not words", () => {
    expect(hasWords("[gasp")).toBe(false)
    expect(hasWords("[gasp Okay")).toBe(true)
  })
})

describe("tail", () => {
  test("a capture is the user's words since the last delegation", () => {
    const tail = new TranscriptTail(spec.tail)
    tail.record("user", "Open the upload", "u1")
    tail.accept(tail.capture())
    tail.record("user", "Open the upload session", "u1")
    tail.record("assistant", "Opening it.")
    const capture = tail.capture()
    expect(captureText(capture)).toBe("session")
    expect(capture.lines).toEqual(["user (updated utterance): Open the upload session", "assistant: Opening it."])
  })
})

describe("quiet gate", () => {
  test("holds while the assistant speaks and for the quiet window after", () => {
    const gate = new QuietGate(900, 1500, 5000)
    gate.noteAssistantSpeaking(true, 0)
    expect(gate.delay(100)).toBe(900)
    gate.noteAssistantSpeaking(false, 1000)
    expect(gate.delay(1500)).toBe(400)
    expect(gate.delay(2000)).toBeUndefined()
  })
  test("after the user speaks, waits for the reply", () => {
    const gate = new QuietGate(900, 1500, 5000)
    gate.noteUserSpoke(0)
    expect(gate.delay(1000)).toBe(500)
  })
  test("settled user silence holds past 450 ms until the turn ends", () => {
    const gate = new QuietGate(900, 1500, 5000, 450, 1200)
    gate.noteUserSpoke(0)
    expect(gate.userSpeechHold(600, false)).toBeUndefined()
    expect(gate.userSpeechHold(600, true)).toBe(600)
    expect(gate.userSpeechHold(1200, true)).toBeUndefined()
    gate.noteUserSpoke(2000)
    gate.noteUserTurnEnded()
    expect(gate.userSpeechHold(2300, true)).toBe(150)
    expect(gate.userSpeechHold(2500, true)).toBeUndefined()
  })
  test("claimsUnstartedWork and hasUserSpeechEnergy distinguish speech and work claims", () => {
    expect(claimsUnstartedWork("Okay, starting that now.")).toBe(true)
    expect(claimsUnstartedWork("Sure, switching to the beta scratch session.")).toBe(true)
    expect(claimsUnstartedWork("Out on the chop, she caught sight of a figure on the freighter's deck, waving like their life depended on it.")).toBe(false)
    expect(claimsUnstartedWork("Less context switching that way.")).toBe(false)
    expect(claimsUnstartedWork("It's going well.")).toBe(false)
    expect(claimsUnstartedWork("I think it's going to work.")).toBe(false)
    expect(claimsUnstartedWork("Let me ask you one thing first.")).toBe(false)
    expect(claimsUnstartedWork("Tell me which session you want and I'll open it.")).toBe(false)
    expect(claimsUnstartedWork("Checking the logs is usually first.")).toBe(false)
    const room = new Int16Array(2400).fill(10)
    const speech = new Int16Array(2400).fill(2000)
    expect(hasUserSpeechEnergy(room)).toBe(false)
    expect(hasUserSpeechEnergy(speech)).toBe(true)
  })
})
