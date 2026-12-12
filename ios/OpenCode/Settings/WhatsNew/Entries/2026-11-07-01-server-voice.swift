nonisolated extension WhatsNewShipped {
  static let serverVoice: WhatsNewEntry = .feature(
    id: "server-voice", day: "2026-11-07", title: "Calls on Your Server’s Keys", symbol: "waveform", tint: .green,
    summary: "Server Voice is now on for everyone, with no switch. Calls can use your OpenCode server’s keys, so this iPhone doesn’t need its own OpenAI key.",
    details: [
      "With Choose Automatically on, calls use the server you’re on, then your OpenAI key on this iPhone, then another saved server that’s ready.",
      "If this iPhone and your server both have an OpenAI key, calls now use the server’s. To keep using yours, open Your OpenAI Account in Voice Provider and tap Use for Calls.",
      "Gemini Live is now a provider too, on servers with a key for Gemini.",
      "A call that can’t start says why and shows the button that fixes it.",
    ],
    example: "Open Settings › Voice and tap Voice Provider",
    tryIt: .open(.voice)
  )
}
