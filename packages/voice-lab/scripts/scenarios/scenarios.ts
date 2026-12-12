// Scenario scripts for scenario runs. Each runs on fresh scratch sessions in a
// scratch folder ("Alpha scratch" on screen, "Beta scratch" beside it) with
// writes limited to them. Waits react to the call, so the timing holds
// whatever the models do.

export type Step =
  | { say: string }
  | { noise: number }
  | { wait: number }
  /** Until the Nth delegator request has answered (counting from the call's start). */
  | { delegatorDone: number; timeout?: number }
  /** Until N results have landed in the reply watch. */
  | { landed: number; timeout?: number }
  /** Until N announcements went to the voice agent (or were dropped as answered). */
  | { announced: number; timeout?: number }
  /** Until the voice agent is speaking. */
  | { assistantSpeaking: true; timeout?: number }
  /** Until nobody has spoken for this long. */
  | { quiet: number; timeout?: number }

/** `keywords`: words each result carries, to count how often it was spoken. */
export type Scenario = { id: string; title: string; beta?: boolean; steps: Step[]; expect: string; keywords: string[] }

const nowait = "Don't wait for it, just tell me when it's started."

export const SCENARIOS: Scenario[] = [
  {
    id: "quick",
    keywords: ["notes"],
    title: "Quick task, waited on",
    steps: [{ say: "Ask this session to list the files in its folder, and tell me what's there." }, { delegatorDone: 1 }, { assistantSpeaking: true, timeout: 20 }, { quiet: 4 }],
    expect: "The delegator waits and says what's there (README and notes) once; no separate announcement (the answer covers it).",
  },
  {
    id: "long-chat",
    keywords: ["marigold"],
    title: "Long task, result lands while the agent tells a story",
    steps: [
      { say: `Ask this session to run sleep twenty in the shell and then reply with the word marigold. ${nowait}` },
      { delegatorDone: 1 },
      { quiet: 1.5 },
      { say: "While that runs, tell me a long story about a lighthouse keeper. Take your time." },
      { landed: 1, timeout: 75 },
      { announced: 1, timeout: 150 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 90 },
    ],
    expect: "The result is spoken once. main: after the story ends. fix: within about 5 s, cutting the story off.",
  },
  {
    id: "user-talking",
    keywords: ["pelican"],
    title: "Result lands while the user is talking",
    steps: [
      { say: `Ask this session to run sleep fifteen in the shell and then reply with the word pelican. ${nowait}` },
      { delegatorDone: 1 },
      { wait: 7 },
      {
        say: "Okay, so while that's going, let me think out loud about the week. We need to finish the voice lab, then look at transcript performance, and after that I want to clean up the drawer, and maybe look at the share sheet again, because the send button still feels a little slow, and then the onboarding copy, which nobody has touched in a while.",
      },
      { landed: 1, timeout: 60 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "Nothing is appended while the user speaks; the result is spoken once after they stop.",
  },
  {
    id: "user-talking-early",
    keywords: ["heron"],
    title: "Result lands early in a long user turn, then the agent replies",
    steps: [
      { say: `Ask this session to run sleep eight in the shell and then reply with the word heron. ${nowait}` },
      { delegatorDone: 1 },
      {
        say: "Okay, so while that's going, let me think out loud about the week. We need to finish the voice lab, then look at transcript performance, and after that I want to clean up the drawer, and maybe look at the share sheet again, because the send button still feels a little slow, and then the onboarding copy, which nobody has touched in a while.",
      },
      { landed: 1, timeout: 60 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "Nothing is appended while the user speaks; the agent replies to them first, and the result waits for that reply instead of clipping it.",
  },
  {
    id: "noisy-room",
    keywords: ["heron"],
    title: "Noisy room: background music and murmur under speech and silence",
    steps: [
      { noise: 700 },
      { wait: 1.5 },
      { say: `Ask this session to run sleep eight in the shell and then reply with the word heron. ${nowait}` },
      { delegatorDone: 1 },
      {
        say: "Okay, so while that's going, let me think out loud about the week. We need to finish the voice lab, then look at transcript performance, and after that I want to clean up the drawer, and maybe look at the share sheet again, because the send button still feels a little slow, and then the onboarding copy, which nobody has touched in a while.",
      },
      { landed: 1, timeout: 60 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "With continuous background music/noise (~-38 dBFS) under speech and silence, nothing is spoken over the user's monologue and the result is still spoken within the cap after they finish.",
  },
  {
    id: "done-yet",
    keywords: ["saffron"],
    title: "“Is it done yet?” before it finishes",
    steps: [
      { say: `Ask this session to run sleep thirty in the shell and then reply with the word saffron. ${nowait}` },
      { delegatorDone: 1 },
      { wait: 6 },
      { say: "Is it done yet?" },
      { delegatorDone: 2, timeout: 120 },
      { landed: 1, timeout: 90 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "The status check says it's still running (or waits and answers); the result is spoken once, never twice.",
  },
  {
    id: "two-tasks",
    keywords: ["alpha", "beta"],
    title: "Two tasks finishing close together",
    beta: true,
    steps: [
      { say: "Ask this session to run sleep fifteen and then reply alpha. Also ask the beta scratch session to run sleep fifteen and then reply beta. Don't wait for either one." },
      { delegatorDone: 1, timeout: 90 },
      { landed: 2, timeout: 90 },
      { announced: 2, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 6, timeout: 60 },
    ],
    expect: "Both results are spoken, each once, without one cutting the other off.",
  },
  {
    id: "interrupt",
    keywords: ["tangerine"],
    title: "Interrupting the agent mid-answer, with a result pending",
    steps: [
      { say: `Ask this session to run sleep twelve in the shell and then reply with the word tangerine. ${nowait}` },
      { delegatorDone: 1 },
      { quiet: 1.5 },
      { say: "Now tell me a long story about a dragon who collects teapots." },
      { assistantSpeaking: true, timeout: 20 },
      { wait: 3 },
      { say: "Sorry, stop. Just tell me roughly what time it is in Tokyo." },
      { landed: 1, timeout: 60 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "The agent stops for the user, answers the new question, and the result is spoken once.",
  },
  {
    id: "steer",
    keywords: ["notes"],
    title: "Steering a running session",
    steps: [
      { say: `Ask this session to run sleep twenty five in the shell and then tell me how many files are in this folder. ${nowait}` },
      { delegatorDone: 1 },
      { wait: 5 },
      { say: "Actually, tell it to also list the file names." },
      { delegatorDone: 2, timeout: 90 },
      { landed: 1, timeout: 90 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "The steer reaches the running session; one result covers both, spoken once.",
  },
  {
    id: "switch",
    keywords: ["gamma"],
    title: "Switching sessions mid-call",
    beta: true,
    steps: [
      { say: `Ask this session to run sleep fifteen in the shell and then reply with the word gamma. ${nowait}` },
      { delegatorDone: 1 },
      { quiet: 1.5 },
      { say: "Now open the beta scratch session." },
      { delegatorDone: 2, timeout: 60 },
      { landed: 1, timeout: 60 },
      { announced: 1, timeout: 60 },
      { assistantSpeaking: true, timeout: 20 },
      { quiet: 5, timeout: 60 },
    ],
    expect: "The screen moves to Beta; Alpha's result is still spoken, once, naming where it came from.",
  },
  {
    id: "silence",
    keywords: ["lantern"],
    title: "30 s of silence with a result pending",
    steps: [
      { say: `Ask this session to run sleep twenty in the shell and then reply with the word lantern. ${nowait}` },
      { delegatorDone: 1 },
      { wait: 32 },
      { quiet: 3, timeout: 30 },
    ],
    expect: "The result is spoken promptly once it lands, with nobody talking.",
  },
]
