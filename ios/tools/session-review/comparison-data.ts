export const competitors = [
  {
    id: "chatgpt",
    name: "Codex · ChatGPT",
    source: "https://openai.com/index/work-with-codex-from-anywhere/",
    scope:
      "Codex runs inside ChatGPT. Store imagery is general chat, not proof of the Codex UI.",
  },
  {
    id: "claude",
    name: "Claude Code · Claude",
    source: "https://code.claude.com/docs/en/mobile",
    scope:
      "Code tab: cloud sessions and Remote Control. Store imagery is general Claude, not Code.",
  },
  {
    id: "cursor",
    name: "Cursor for iOS",
    source: "https://cursor.com/docs/cloud-agent/mobile",
    scope:
      "Dedicated agent app. Local tools with cloud agent orchestration, or cloud workers.",
  },
  {
    id: "happy",
    name: "Happy",
    source: "https://happy.engineering/",
    scope:
      "Open-source companion for local coding agents. Publisher screenshots; no hands-on run.",
  },
];
type Cell = { text: string; images?: number[] };
type Feature = {
  id: string;
  title: string;
  checkpoint?: string;
  ours: string;
  inspect: string;
  cells: Record<string, Cell>;
};
export const features: Feature[] = [
  {
    id: "code",
    title: "Code & syntax highlighting",
    checkpoint: "markdown",
    ours: "Native captured: pale cyan and pink tokens on a light surface; Kit flagged poor readability. Blockquotes also retain a literal >.",
    inspect:
      "Read keywords, types, strings, comments, and punctuation at phone scale. Compare contrast, copy affordance, wrapping, and horizontal scrolling. No same-snippet competitor capture yet.",
    cells: {
      chatgpt: {
        text: "Coding-specific palette not evidenced by these store screenshots. Official Codex docs confirm terminal output and diffs, not the precise code-block treatment.",
      },
      claude: {
        text: "Code-tab syntax treatment still needs a screen capture. General Claude typography is not evidence of its code palette.",
      },
      cursor: {
        text: "PR review is shown, but the downloaded review screen does not expose an actual syntax-highlighted hunk. Keep palette comparison open.",
      },
      happy: {
        text: "Visible code and inline changes. Red/green hunk backgrounds provide a second cue beyond token colors; some small text is still faint. This is a diff reference, not an identical Markdown block.",
        images: [1, 3],
      },
    },
  },
  {
    id: "conversation",
    title: "Conversation & response hierarchy",
    checkpoint: "complete",
    ours: "Native captured: plain assistant prose, rounded user bubble, persistent bottom composer.",
    inspect:
      "Compare message width, role separation, headings, completion status, and room reserved for the composer.",
    cells: {
      chatgpt: {
        text: "General-chat reference: rounded user bubble, rich media, compact floating composer. Codex docs describe live screenshots, output and results.",
        images: [1],
      },
      claude: {
        text: "General-chat reference: warm user surface and serif answer typography. Code docs confirm monitoring and follow-up messages; Code styling unverified.",
        images: [1],
      },
      cursor: {
        text: "Finished status, Walkthrough heading, embedded video, Review and Squash & Merge actions are visible together.",
        images: [4],
      },
      happy: {
        text: "Compact technical transcript interleaves prose, file rows and inline changes.",
        images: [1],
      },
    },
  },
  {
    id: "composer",
    title: "Composer, keyboard & voice",
    checkpoint: "intro",
    ours: "Keyboard capture available. On-device dictation exists; conversational voice is planned, not implemented.",
    inspect:
      "Compare attachment access, send/stop states, keyboard clearance, transcript editing, and dictation versus a two-way voice call.",
    cells: {
      chatgpt: {
        text: "General ChatGPT shows separate microphone and voice buttons; do not assume voice delegates into Codex.",
        images: [1],
      },
      claude: {
        text: "General Claude voice controls are shown in store imagery; Code-specific voice routing remains unverified.",
        images: [9],
      },
      cursor: {
        text: "Voice transcription in the composer is shown with the keyboard. Docs describe dictating instructions with live transcription.",
        images: [2],
      },
      happy: {
        text: "Publisher advertises realtime voice with multiple sessions; screenshot shows a voice control next to the composer.",
        images: [2],
      },
    },
  },
  {
    id: "tools",
    title: "Tool activity & output",
    checkpoint: "tool-completed",
    ours: "Native captured: collapsible shell card, command input and output; contrast is a current review finding.",
    inspect:
      "Compare collapsed summary, running/completed/error cues, output expansion and whether tool details overwhelm the response.",
    cells: {
      chatgpt: {
        text: "Docs confirm terminal output, test results, screenshots and approvals. Exact collapsed/expanded treatment lacks a captured reference.",
      },
      claude: {
        text: "Remote Control exposes local session work. Exact tool card treatment needs hands-on or Code-tab screenshots.",
      },
      cursor: {
        text: "Docs confirm live work and tappable subagent transcripts; current store imagery emphasizes results rather than raw shell output.",
      },
      happy: {
        text: "File tool rows and expanded inline changes appear within the conversation.",
        images: [1],
      },
    },
  },
  {
    id: "requests",
    title: "Approvals & questions",
    checkpoint: "question",
    ours: "Native question and permission sheets captured. Second-question keyboard layout has excessive blank space.",
    inspect:
      "Compare approve once/always, deny, multi-select, free text, keyboard behavior, owner identity and expired-request recovery.",
    cells: {
      chatgpt: {
        text: "Docs explicitly support command approvals and clarifying decisions from the phone. Dialog layout not captured.",
      },
      claude: {
        text: "Docs support answering questions and Remote Control permissions. Mobile permission modes differ for cloud and local sessions; no Auto for Remote Control.",
      },
      cursor: {
        text: "Docs cover PR approvals; this is not proof of tool-permission dialogs. The exact tool/question interaction remains unknown.",
      },
      happy: {
        text: "Official site describes approving work and unblocking input from the phone. Exact dialog layout not captured.",
      },
    },
  },
  {
    id: "sessions",
    title: "Session list & parallel work",
    checkpoint: "long",
    ours: "Source-reviewed home/session-family navigation. Long transcript captured; a matched home-list checkpoint is still needed.",
    inspect:
      "Compare active versus previous sessions, unread state, project grouping, search, pinned items and switching back to active work.",
    cells: {
      chatgpt: {
        text: "Docs support all threads, new tasks and model switching across connected machines; list screenshot missing.",
      },
      claude: {
        text: "Code tab lists cloud and local sessions. Remote Control connects an existing session via QR or session list.",
      },
      cursor: {
        text: "Pinned and Today groups, project labels, working/check/merge state and change counts in rows.",
        images: [1],
      },
      happy: {
        text: "Active and Previous sections, path labels, online state and recency.",
        images: [4],
      },
    },
  },
  {
    id: "diffs",
    title: "Diffs, results & pull requests",
    checkpoint: "complete",
    ours: "Text/tool results are present. A dedicated PR review/merge workflow was not found in this audit.",
    inspect:
      "Compare file list, line numbers, additions/deletions, comments, checks, preview evidence and the handoff to merge.",
    cells: {
      chatgpt: {
        text: "Docs explicitly describe reviewing the resulting diff from the phone. Precise diff UI not captured.",
      },
      claude: {
        text: "Mobile docs describe cloud PR monitoring and asking the agent to resolve CI/review issues. Exact mobile diff/merge controls unverified.",
      },
      cursor: {
        text: "Dedicated PR summary with change counts, checks, merge action, deployments and demos. Docs also confirm full diffs and review management.",
        images: [6, 4],
      },
      happy: {
        text: "Full-height diff screenshot includes file path, line numbers and red/green changes. PR merge controls not evidenced.",
        images: [3],
      },
    },
  },
  {
    id: "attachments",
    title: "Attachments & visual direction",
    ours: "Photo/file/camera input exists in source. Annotation is currently in this developer gallery, not the native composer.",
    inspect:
      "Compare adding an image, drawing/pinning feedback, referring to a region and returning from the keyboard.",
    cells: {
      chatgpt: {
        text: "General ChatGPT screenshot shows an attached image and generated result. Codex-specific annotation workflow unverified.",
        images: [1],
      },
      claude: {
        text: "Mobile docs explicitly forward photos and files into the local Remote Control session.",
      },
      cursor: {
        text: "Numbered pins, drawn marks, inline annotation text and keyboard are visible. Docs call this Design Mode.",
        images: [3],
      },
      happy: {
        text: "Composer shows an attachment affordance; drawing and point annotations are not established by the reviewed evidence.",
        images: [2],
      },
    },
  },
  {
    id: "notifications",
    title: "Notifications & Live Activities",
    ours: "Push and aggregate Live Activity implementations exist; real APNs behavior was not exercised in this review.",
    inspect:
      "Compare completion versus needs-input alerts, lock-screen density, multiple agents, deep links and stale activity cleanup.",
    cells: {
      chatgpt: {
        text: "This reviewed Codex announcement does not establish mobile push or Live Activity details. Unknown, not absent.",
      },
      claude: {
        text: "Docs describe completion/decision push notifications for Remote Control and Dispatch; Live Activities not established.",
      },
      cursor: {
        text: "Lock-screen active/finished cards with Review action and change counts. Docs support up to eight agents in Live Activities.",
        images: [5],
      },
      happy: {
        text: "Site describes notifying when input is needed. iOS delivery details and Live Activities need verification.",
      },
    },
  },
  {
    id: "recovery",
    title: "Connection & recovery",
    checkpoint: "error",
    ours: "Tool error captured. Transport recovery is a separate concern: audit found an open session can retain its previous server address after Home failover.",
    inspect:
      "Separate tool failure from transport failure. Test airplane mode, reconnect, preserved draft, stale approvals and resuming the same session.",
    cells: {
      chatgpt: {
        text: "Docs describe secure relay and live state loaded from a connected environment. Offline/reconnect UI not captured.",
      },
      claude: {
        text: "Docs say Remote Control reconnects when the host returns online. A local host must remain available.",
      },
      cursor: {
        text: "Docs describe cache-first inbox/conversations and sync on reconnection. Local-tool host must stay awake.",
      },
      happy: {
        text: "Publisher describes encrypted relay and continuity with the same terminal session. Recovery UI not captured.",
      },
    },
  },
];
