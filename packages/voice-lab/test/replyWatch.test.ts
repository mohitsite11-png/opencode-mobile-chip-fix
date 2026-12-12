import { describe, expect, test } from "bun:test"
import { ReplyWatch, type Effect } from "../src/core/replyWatch.ts"
import { readSpec } from "../src/server/spec.ts"

const spec = readSpec()
const prompt = (id: string, sessionID = "ses_a") => ({ promptID: id, sessionID, title: "Scratch" })
const types = (effects: Effect[]) => effects.map((e) => e.type).filter((t) => t !== "log")

function landedWhileRunning(policy: "main" | "prefix") {
  const watch = new ReplyWatch(policy, spec)
  watch.step({ type: "sent", prompts: [prompt("p1")] })
  watch.step({ type: "delegatorStarted", requestID: "r1" })
  return { watch, effects: watch.step({ type: "waitSucceeded", promptID: "p1", reply: "Done." }) }
}

describe("prefix", () => {
  test("a result waits until no delegator request runs", () => {
    const { watch, effects } = landedWhileRunning("prefix")
    expect(types(effects)).toEqual(["cancelWatch", "landed"])
    expect(types(watch.step({ type: "delegatorFinished", requestID: "r1", spoken: "Something else." }))).toEqual(["announce"])
  })
})

describe("main", () => {
  test("an unclaimed result gets a short grace, then speaks", () => {
    const { watch, effects } = landedWhileRunning("main")
    expect(effects).toContainEqual({ type: "expireDeferral", key: "p1", after: 2000, claimed: false })
    expect(types(watch.step({ type: "deferralExpired", key: "p1", claimed: false }))).toEqual(["announce"])
  })

  test("a request waiting on the session holds it, and its answer covers it", () => {
    const watch = new ReplyWatch("main", spec)
    watch.step({ type: "sent", prompts: [prompt("p1")] })
    watch.step({ type: "delegatorStarted", requestID: "r1" })
    watch.step({ type: "delegatorWaiting", sessionID: "ses_a", requestID: "r1", isWaiting: true })
    const landed = watch.step({ type: "waitSucceeded", promptID: "p1", reply: "Done." })
    expect(landed).toContainEqual({ type: "expireDeferral", key: "p1", after: 20_000, claimed: true })
    watch.step({ type: "delegatorAnswered", sessionID: "ses_a", reply: "Done.", promptIDs: ["p1"], requestID: "r1" })
    const finished = watch.step({ type: "delegatorFinished", requestID: "r1", spoken: "It's done." })
    expect(types(finished)).not.toContain("announce")
    expect(types(finished)).toContain("cancelWireAnnouncements")
  })

  test("claimed during its grace, it speaks within 20 s of arriving", () => {
    const { watch } = landedWhileRunning("main")
    const effects = watch.step({ type: "delegatorAnswered", sessionID: "ses_a", reply: "Done.", promptIDs: [], requestID: "r1" })
    expect(effects).toContainEqual({ type: "expireDeferral", key: "p1", after: 18_000, claimed: true })
  })

  test("a finished request's read doesn't count", () => {
    const watch = new ReplyWatch("main", spec)
    watch.step({ type: "sent", prompts: [prompt("p1")] })
    expect(watch.step({ type: "delegatorAnswered", sessionID: "ses_a", reply: "x", promptIDs: ["p1"], requestID: "gone" })).toEqual([])
  })

  test("another request finishing doesn't end a grace while one still runs", () => {
    const { watch } = landedWhileRunning("main")
    watch.step({ type: "delegatorStarted", requestID: "r2" })
    expect(types(watch.step({ type: "delegatorFinished", requestID: "r2", spoken: "x" }))).not.toContain("announce")
  })
})

test("a result for an earlier request names it", () => {
  const watch = new ReplyWatch("main", spec)
  watch.step({ type: "sent", prompts: [prompt("p1")] })
  watch.noteUserActed()
  const announce = watch.step({ type: "waitSucceeded", promptID: "p1", reply: "Done." }).find((e) => e.type === "announce")
  expect(announce?.type === "announce" && announce.text.startsWith(spec.handoff.earlierRequestLead)).toBe(true)
  expect(announce?.type === "announce" && announce.text.includes(spec.handoff.earlierTopicLead)).toBe(false)

  const topical = new ReplyWatch("main", spec)
  topical.step({ type: "sent", prompts: [{ ...prompt("p2"), topic: "Redo the Opticon icon" }] })
  topical.noteUserActed()
  const named = topical.step({ type: "waitSucceeded", promptID: "p2", reply: "Done." }).find((e) => e.type === "announce")
  expect(named?.type === "announce" && named.text.startsWith(`${spec.handoff.earlierRequestLead}${spec.handoff.earlierTopicLead}Redo the Opticon icon”. `)).toBe(true)
})

describe("branch: backgrounded work", () => {
  // The steer run from 2026-10-12: the run idles with an interim line, the shell's notice starts the real reply.
  const items: any[] = [
    { kind: "user", id: "msg_p1", text: "run sleep 25 then count files", raw: "run sleep 25 then count files" },
    { kind: "text", id: "a1-text-0", messageID: "a1", text: "Running the 25-second wait." },
    { kind: "tool", id: "a1-tool-1", messageID: "a1", call: { name: "shell", status: "completed", input: { command: "sleep 25; ls" }, output: [], movedToBackgroundKey: "shell:sh_1" } },
    { kind: "user", id: "msg_p2", text: "also list the names", raw: "also list the names" },
    { kind: "text", id: "a2-text-0", messageID: "a2", text: "Got it, I'll include the names when it finishes." },
  ]
  const done = [...items, { kind: "notice", id: "n1", text: "Shell finished", workID: "shell:sh_1" }, { kind: "text", id: "a3-text-0", messageID: "a3", text: "Done: 2 files, README.md and notes.txt." }]

  test("the interim reply is pending, not the answer", async () => {
    const { replyAfterPromptBackground, backgroundWorkPending } = await import("../src/core/text.ts")
    expect(backgroundWorkPending(items)).toBe(true)
    expect(replyAfterPromptBackground(items, "msg_p2", spec)).toEqual({ reply: "Got it, I'll include the names when it finishes.", pending: true })
  })

  test("the notice's run is the reply", async () => {
    const { replyAfterPromptBackground, backgroundWorkPending, newestReplyBackground } = await import("../src/core/text.ts")
    expect(backgroundWorkPending(done)).toBe(false)
    expect(replyAfterPromptBackground(done, "msg_p2", spec).reply).toBe("Done: 2 files, README.md and notes.txt.")
    expect(replyAfterPromptBackground(done, "msg_p1", spec).reply).toBe("Done: 2 files, README.md and notes.txt.")
    expect([...newestReplyBackground(done, ["msg_p1", "msg_p2"], spec).backgroundPromptIDs].sort()).toEqual(["msg_p1", "msg_p2"])
  })

  test("the watch announces the result, not the placeholder", () => {
    const watch = new ReplyWatch("branch", spec)
    watch.step({ type: "sent", prompts: [prompt("p1")] })
    watch.step({ type: "backgroundPending", promptID: "p1" })
    const effects = watch.step({ type: "waitSucceeded", promptID: "p1", reply: "Done: 2 files." })
    const announce = effects.find((e) => e.type === "announce")
    expect(announce?.type === "announce" && announce.text.includes("Done: 2 files.")).toBe(true)
  })
})
