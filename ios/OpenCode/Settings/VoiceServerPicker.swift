import ComposableArchitecture
import SwiftUI

/// Settings › Voice › Voice Provider: which provider calls use. Automatic by default (the connected server, this
/// iPhone's key, then another saved server that's ready), or one picked.
extension VoiceSettingsFeature.State {
  /// The server calls start from: Home's, else the last one used.
  var connectedServer: OpenCodeServer? { server ?? savedServer }

  var hasOpenAIKey: Bool { !(openAIAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var readiness: VoiceReadiness {
    VoiceReadiness(
      answers: voiceModelsByServer, support: serverVoiceSupportByServer, hasPhoneKey: hasOpenAIKey, engine: voiceEngine
    )
  }

  var broker: VoiceBroker {
    VoiceBroker(
      choice: voiceServer, provider: serverVoiceProvider, connected: connectedServer,
      saved: savedServers + [savedServer].compactMap { $0 }, readiness: readiness
    )
  }

  /// Every saved server but the connected one, each once, the last used first.
  var otherSavedServers: [OpenCodeServer] {
    var seen = Set([connectedServer?.persistenceID].compactMap { $0 })
    return (savedServers + [savedServer].compactMap { $0 }).filter { seen.insert($0.persistenceID).inserted }
  }

  /// The Voice Provider row and its page.
  var providerCatalog: VoiceProviderCatalog {
    VoiceProviderCatalog(
      choice: voiceServer, provider: serverVoiceProvider,
      connected: connectedServer, others: otherSavedServers, readiness: readiness
    )
  }

  /// Where calls' credentials live. A broker that lists the call's model as
  /// OpenCode's starts it through its OpenCode Console connection.
  var keySource: VoiceKeySource {
    guard case let .server(call) = route, let broker = broker.server,
      ServerVoiceModels.hostedByOpenCode(call, in: voiceModelsByServer[broker.persistenceID]?.models ?? [])
    else { return route.keySource }
    return .openCode
  }
}

extension VoiceSettingsFeature {
  /// Asks saved servers which voice models they hold keys for, so Voice
  /// Provider can say which are ready and Automatic can move on to them. A
  /// server that doesn't answer reads as offline; one without the list (a
  /// 404) as needing an update. Settings › Voice asks the connected server;
  /// the others only when Voice Provider's page, which lists them, opens: a
  /// saved server may be asleep, and asking one that won't answer is traffic
  /// into a dead route.
  func checkVoiceServers(_ servers: [OpenCodeServer]) -> Effect<Action> {
    .merge(servers.map { server in
      let epoch = VoiceModelsCache.epoch(of: server.persistenceID)
      return .run { [serverVoice] send in
        let models = await serverVoice.models(server)
        await send(.voiceModelsLoaded(serverID: server.persistenceID, asked: epoch, models.map { .listed($0) } ?? .noAnswer))
      }
      .cancellable(id: CancelID.voiceModels(serverID: server.persistenceID), cancelInFlight: true)
    })
  }
}
