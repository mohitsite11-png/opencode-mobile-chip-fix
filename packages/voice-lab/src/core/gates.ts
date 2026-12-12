// ReplyWatch.QuietGate (VoiceWorkClient.swift) and VoiceTurnTaking
// (VoiceTurnTaking.swift), with times in milliseconds (performance.now()).

export class QuietGate {
  assistantSpeaking = false
  lastAssistantSpeechAt?: number
  lastUserSpeechAt?: number
  lastUserTranscriptAt?: number
  userTurnStartedAt?: number
  userTurnEnded = false
  heldSince?: number
  assistantSpeechRunStartedAt?: number
  private speakingDurationWhileHeld = 0
  private assistantSpeechStartedAt?: number

  constructor(
    public quietWindow: number,
    public replyWait: number,
    public maxHold: number,
    public userPause = 450,
    public userSilence = 1200,
    public micTranscriptLeash = 2000,
    public userSpeechMaxHold = 20_000,
  ) {}

  get effectiveUserSilence() {
    if (this.replyWait > 0) return Math.max(this.quietWindow, Math.min(this.replyWait, this.userSilence))
    return Math.max(this.quietWindow, Math.min(this.userSilence, this.userPause))
  }

  noteAssistantSpeaking(speaking: boolean, now: number) {
    if (speaking && !this.assistantSpeaking) this.assistantSpeechRunStartedAt = now
    if (speaking) {
      this.userTurnEnded = true
      if (this.heldSince !== undefined && this.assistantSpeechStartedAt === undefined) this.assistantSpeechStartedAt = now
    } else if (this.assistantSpeechStartedAt !== undefined) {
      this.speakingDurationWhileHeld += Math.max(0, now - this.assistantSpeechStartedAt)
      this.assistantSpeechStartedAt = undefined
    }
    this.assistantSpeaking = speaking
    this.lastAssistantSpeechAt = now
  }

  noteUserSpoke(now: number) {
    if (this.lastUserSpeechAt === undefined || now - this.lastUserSpeechAt > this.effectiveUserSilence) {
      this.userTurnStartedAt = now
    }
    if (this.heldSince !== undefined && this.lastUserSpeechAt !== undefined && now - this.lastUserSpeechAt <= this.quietWindow) {
      const segmentStart = Math.max(this.lastUserSpeechAt, this.heldSince)
      if (now > segmentStart) this.speakingDurationWhileHeld += now - segmentStart
    }
    this.userTurnEnded = false
    this.lastUserTranscriptAt = now
    this.lastUserSpeechAt = now
  }

  noteUserMicEnergy(now: number, allowEndedWithinLeash = false): boolean {
    if (this.assistantSpeaking || (this.userTurnEnded && !allowEndedWithinLeash) || this.lastUserTranscriptAt === undefined || now - this.lastUserTranscriptAt > this.micTranscriptLeash) {
      return false
    }
    if (this.heldSince !== undefined && this.lastUserSpeechAt !== undefined && now - this.lastUserSpeechAt <= this.quietWindow) {
      const segmentStart = Math.max(this.lastUserSpeechAt, this.heldSince)
      if (now > segmentStart) this.speakingDurationWhileHeld += now - segmentStart
    }
    this.lastUserSpeechAt = now
    return true
  }

  hasActiveCorroboratedUserTurn(now: number, allowEndedWithinLeash = false): boolean {
    if (this.assistantSpeaking || (this.userTurnEnded && !allowEndedWithinLeash) || this.lastUserTranscriptAt === undefined) return false
    return now - this.lastUserTranscriptAt <= this.micTranscriptLeash
  }

  noteUserTurnEnded() {
    this.userTurnEnded = true
  }

  noteHeld(now: number) {
    if (this.heldSince !== undefined) return
    this.heldSince = now
    this.speakingDurationWhileHeld = 0
    this.assistantSpeechStartedAt = this.assistantSpeaking ? now : undefined
  }

  clearHold() {
    this.heldSince = undefined
    this.speakingDurationWhileHeld = 0
    this.assistantSpeechStartedAt = undefined
  }

  delay(now: number): number | undefined {
    if (this.quietWindow <= 0) return undefined
    if (this.assistantSpeaking) return this.quietWindow
    let mandatory = 0
    if (this.lastAssistantSpeechAt !== undefined) mandatory = Math.max(mandatory, this.quietWindow - (now - this.lastAssistantSpeechAt))
    if (this.lastUserSpeechAt !== undefined) {
      const pause = Math.min(this.quietWindow, this.userPause)
      mandatory = Math.max(mandatory, pause - (now - this.lastUserSpeechAt))
    }
    let full = mandatory
    if (this.lastUserSpeechAt !== undefined) {
      const awaitingReply = this.lastAssistantSpeechAt === undefined || this.lastUserSpeechAt > this.lastAssistantSpeechAt
      const window = awaitingReply ? Math.max(this.replyWait, this.quietWindow) : this.quietWindow
      full = Math.max(full, window - (now - this.lastUserSpeechAt))
    }
    if (this.maxHold > 0 && this.heldSince !== undefined) {
      const active = this.assistantSpeechStartedAt !== undefined ? Math.max(0, now - this.assistantSpeechStartedAt) : 0
      const quietElapsed = Math.max(0, now - this.heldSince - this.speakingDurationWhileHeld - active)
      const remaining = Math.max(0, this.maxHold - quietElapsed)
      full = Math.min(full, Math.max(mandatory, remaining))
    }
    return full > 0 ? full : undefined
  }

  answerDelay(now: number, readyAt: number, pressed: boolean, pressedHold: number): number | undefined {
    if (this.quietWindow <= 0) return undefined
    let userWait = 0
    if (this.lastUserSpeechAt !== undefined) userWait = Math.min(this.quietWindow, this.userPause) - (now - this.lastUserSpeechAt)
    let assistantWait = 0
    if (this.assistantSpeaking) assistantWait = this.quietWindow
    else if (this.lastAssistantSpeechAt !== undefined) assistantWait = this.quietWindow - (now - this.lastAssistantSpeechAt)
    if (pressed && pressedHold > 0 && this.assistantSpeaking) {
      const talking = now - Math.max(readyAt, this.assistantSpeechRunStartedAt ?? readyAt)
      assistantWait = Math.min(assistantWait, Math.max(0, pressedHold - talking))
    }
    const wait = Math.max(userWait, assistantWait)
    return wait > 0 ? wait : undefined
  }

  isUserSpeechHoldCapped(now: number, heldSince?: number): boolean {
    if (this.userSpeechMaxHold <= 0 || this.lastUserSpeechAt === undefined) return false
    const turnStart = this.userTurnStartedAt ?? this.lastUserSpeechAt
    const holdStart = Math.max(heldSince ?? turnStart, turnStart)
    return now - holdStart >= this.userSpeechMaxHold
  }

  /** The user is speaking: how much longer to hold, capped at `userSpeechMaxHold`. */
  userSpeechHold(now: number, useSettledSilence = false, heldSince?: number): number | undefined {
    if (this.quietWindow <= 0 || this.lastUserSpeechAt === undefined) return undefined
    const window = !useSettledSilence || this.userTurnEnded ? Math.min(this.quietWindow, this.userPause) : this.effectiveUserSilence
    let left = window - (now - this.lastUserSpeechAt)
    if (this.userSpeechMaxHold > 0) {
      const turnStart = this.userTurnStartedAt ?? this.lastUserSpeechAt
      const holdStart = Math.max(heldSince ?? turnStart, turnStart)
      left = Math.min(left, this.userSpeechMaxHold - (now - holdStart))
    }
    return left > 0 ? left : undefined
  }

  holdReason(now: number) {
    if (this.assistantSpeaking) return "assistant speaking"
    if (this.lastAssistantSpeechAt !== undefined && now - this.lastAssistantSpeechAt < this.quietWindow) return "assistant finished speaking"
    return "waiting after user speech"
  }
}

export class TurnTaking {
  static serverReplyGrace = 1500
  userSpeaking = false
  responseActive = false
  requestInFlight = false
  playingItemID?: string
  isPlaying = false
  replyOwed = false
  awaitingServerReply = false
  private serverReplyCoversOwed = false
  hasSession = true
  audioInterrupted = false

  get floorIsFree() {
    return !this.userSpeaking && !this.responseActive && !this.isPlaying && !this.awaitingServerReply && !this.audioInterrupted
  }

  replyRequested() {
    this.replyOwed = true
    this.serverReplyCoversOwed = false
    return this.release()
  }

  userStartedSpeaking() {
    this.userSpeaking = true
    this.awaitingServerReply = false
    this.serverReplyCoversOwed = false
    const bargeIn = { truncateItemID: this.isPlaying ? this.playingItemID : undefined, cancelsResponse: this.responseActive && !this.requestInFlight }
    this.isPlaying = false
    this.playingItemID = undefined
    return bargeIn
  }

  userStoppedSpeaking() {
    if (!this.userSpeaking) return false
    this.userSpeaking = false
    this.awaitingServerReply = true
    this.serverReplyCoversOwed = this.replyOwed
    return true
  }

  serverReplyTimedOut() {
    if (!this.awaitingServerReply) return false
    this.awaitingServerReply = false
    return this.release()
  }

  responseCreated() {
    const wasRequested = this.requestInFlight
    this.requestInFlight = false
    this.responseActive = true
    if (this.userSpeaking) {
      if (wasRequested) this.replyOwed = true
      return true
    }
    if (this.awaitingServerReply) {
      this.awaitingServerReply = false
      if (this.serverReplyCoversOwed) this.replyOwed = false
    }
    this.serverReplyCoversOwed = false
    return false
  }

  requestRejected() {
    if (!this.requestInFlight) return
    this.requestInFlight = false
    this.responseActive = false
    this.replyOwed = true
  }

  responseDone() {
    this.responseActive = false
    this.requestInFlight = false
    return this.release()
  }

  audioEnqueued(itemID?: string) {
    this.isPlaying = true
    if (itemID) this.playingItemID = itemID
  }

  playbackDrained() {
    this.isPlaying = false
    this.playingItemID = undefined
    return this.release()
  }

  owe() {
    this.replyOwed = true
  }

  private release() {
    if (!this.replyOwed || !this.hasSession || !this.floorIsFree) return false
    this.replyOwed = false
    this.responseActive = true
    this.requestInFlight = true
    return true
  }
}
