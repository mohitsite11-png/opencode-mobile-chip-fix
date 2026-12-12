import AVFoundation

/// File playback's OS operations, injectable without opening audio hardware.
nonisolated struct MediaPlaybackAudio: Sendable {
  /// `shared` when a call or dictation already holds the session.
  var activate: @Sendable (_ shared: Bool) throws -> Void
  var deactivate: @Sendable () throws -> Void
  /// Where activation and release run, in order. Both can block for a
  /// while, so the live one is never the main thread.
  var perform: @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }

  private static let queue = DispatchQueue(label: "ai.opencode.media-audio", qos: .userInitiated)

  static let live = Self(
    activate: { shared in
      let session = AVAudioSession.sharedInstance()
      // Joins a call's or dictation's play-and-record rather than switching
      // the category under their microphone.
      if !shared { try session.setCategory(.playback, mode: .moviePlayback) }
      try session.setActive(true)
    },
    deactivate: { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) },
    perform: { queue.async(execute: $0) }
  )
}
