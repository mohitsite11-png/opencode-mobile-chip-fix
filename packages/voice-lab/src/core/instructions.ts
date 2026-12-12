// VoiceInstructions (VoiceTranscript.swift), rendered from the Swift templates.
import { render, type Scope, type VoiceSpec } from "./spec.ts"

export type Engine = "gpt-live" | "realtime"

export type InstructionsContext = {
  sessionTitle: string
  directoryName: string
  recentMessages: string[]
  previousTail: string[]
  previousEndedAt?: string
  isNewSession: boolean
  /** GPT-Live with the delegator: it manages every session. */
  managesSessions: boolean
  /** "working" or "idle", when a move knows it. */
  status?: string
  /** The user said they're looking at the screen; calls assume they aren't. */
  userSeesScreen?: boolean
}

function scope(spec: VoiceSpec, context: InstructionsContext): Scope {
  const attachment = () => render(spec.instructions.attachment[context.isNewSession ? 0 : 1]!, { context })
  return {
    // The lab calls Realtime, never Grok Voice, so the voice layer is Realtime's.
    context: { voiceLayer: `the Realtime model (${spec.realtime.model})`, userSeesScreen: false, ...context },
    attachment,
    "@VoiceEngine.gptLive.selfDescription": `GPT-Live (${spec.live.model})`,
    managedTools: spec.instructions.managedTools,
    attachedTools: spec.instructions.attachedTools,
    personalMessagesSection: spec.instructions.personalMessagesSection,
    whatYouHearSection: spec.instructions.whatYouHearSection,
    screenAwayPolicy: spec.instructions.screenAwayPolicy,
    screenLookingPolicy: spec.instructions.screenLookingPolicy,
    multitaskPolicy: spec.instructions.multitaskPolicy,
    lookingDelegation: spec.instructions.lookingDelegation,
    retargetPrefix: spec.instructions.retargetPrefix,
    "@context.recentMessages.joined(separator: \"\\n\")": context.recentMessages.join("\n"),
    "@context.previousTail.joined(separator: \"\\n\")": context.previousTail.join("\n"),
    ended: context.previousEndedAt ?? "earlier",
  }
}

function contextSections(spec: VoiceSpec, context: InstructionsContext, s: Scope): string[] {
  const out: string[] = []
  if (context.recentMessages.length) out.push(render(spec.instructions.contextSections[0]!, s))
  if (context.previousTail.length) out.push(render(spec.instructions.contextSections[1]!, s))
  return out
}

export function buildInstructions(spec: VoiceSpec, context: InstructionsContext, engine: Engine): string {
  const s = scope(spec, context)
  const opening = render(engine === "gpt-live" ? spec.instructions.live : spec.instructions.realtime, s)
  return [opening, ...contextSections(spec, context, s)].join("\n\n")
}

/** GPT-Live's retarget delta (Realtime replaces its instructions instead). */
export function buildRetarget(spec: VoiceSpec, context: InstructionsContext, engine: Engine): string {
  if (engine === "realtime") return buildInstructions(spec, context, engine)
  const [lead, recent, tail, userMove] = spec.instructions.retarget
  // The lab's moves are the user's own, so they get the quiet line.
  const s = { ...scope(spec, context), status: context.status ? ` It is ${context.status}.` : "", move: render(userMove!, {}) }
  const sections = [render(lead!, s)]
  if (context.recentMessages.length) sections.push(render(recent!, s) + context.recentMessages.slice(-6).join("\n"))
  if (context.previousTail.length) sections.push(render(tail!, s) + context.previousTail.slice(-6).join("\n"))
  return sections.join("\n\n")
}
