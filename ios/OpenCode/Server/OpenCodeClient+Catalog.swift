import Foundation

nonisolated extension OpenCodeClient {
  // MARK: Composer autocomplete

  @concurrent
  static func requestSkills(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteSkill] {
    let payload: DataPayload<[OpenCodeAutocompleteSkill]> = try await request(
      path: "/api/skill",
      query: locationQuery(directory),
      timeout: 20,
      server: server
    )
    return payload.data
  }

  @concurrent
  static func requestAgents(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteAgent] {
    let payload: DataPayload<[OpenCodeAutocompleteAgent]> = try await request(
      path: "/api/agent",
      query: locationQuery(directory),
      timeout: 20,
      server: server
    )
    return payload.data.filter { !$0.hidden && $0.mode != "primary" }
  }

  @concurrent
  static func requestPrimaryAgents(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteAgent] {
    let payload: DataPayload<[OpenCodeAutocompleteAgent]> = try await request(
      path: "/api/agent",
      query: locationQuery(directory),
      timeout: 20,
      server: server
    )
    return OpenCodeAutocompleteAgent.choosable(payload.data)
  }

  @concurrent
  static func requestSwitchAgent(
    _ server: OpenCodeServer,
    sessionID: String,
    agent: String
  ) async throws(OpenCodeClientError) -> Void {
    struct SwitchBody: Encodable { var agent: String }
    _ = try await perform(
      path: "/api/session/\(sessionID)/agent",
      method: "POST",
      body: encodedBody(SwitchBody(agent: agent)),
      idempotency: .idempotent,
      server: server
    )
  }

  @concurrent
  static func requestCommands(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteCommand] {
    let payload: DataPayload<[OpenCodeAutocompleteCommand]> = try await request(
      path: "/api/command",
      query: locationQuery(directory),
      timeout: 20,
      server: server
    )
    return payload.data
  }

  @concurrent
  static func requestFindFiles(
    _ server: OpenCodeServer,
    directory: String,
    query: String,
    limit: Int
  ) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteFile] {
    struct Entry: Decodable, Sendable {
      var path: String
      private enum CodingKeys: String, CodingKey { case path }
      init(from decoder: any Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self),
           let p = try? c.decode(String.self, forKey: .path) {
          self.path = p
          return
        }
        let single = try decoder.singleValueContainer()
        self.path = try single.decode(String.self)
      }
    }
    var items = locationQuery(directory)
    items.append(URLQueryItem(name: "query", value: query))
    items.append(URLQueryItem(name: "type", value: "file"))
    items.append(URLQueryItem(name: "limit", value: String(limit)))
    let payload: DataPayload<[Entry]> = try await request(
      path: "/api/fs/find",
      query: items,
      timeout: 15,
      server: server
    )
    let base = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
    return payload.data.map { entry in
      let rel = entry.path.hasPrefix("/") ? String(entry.path.dropFirst()) : entry.path
      let abs = entry.path.hasPrefix("/") ? entry.path : "\(base)/\(rel)"
      return OpenCodeAutocompleteFile(relativePath: rel, absolutePath: abs, directory: directory)
    }
  }

  @concurrent
  static func requestSendCommand(
    _ server: OpenCodeServer,
    sessionID: String,
    name: String,
    text: String,
    mentions: OpenCodeAutocompleteMentions,
    delivery: OpenCodeDelivery
  ) async throws(OpenCodeClientError) {
    struct CommandBody: Encodable, Sendable {
      var name: String
      var text: String
      var files: [PromptBody.File]?
      var agents: [OpenCodeAgentMention]?
      var skills: [OpenCodeSkillMention]?
      var delivery: String?
    }
    let mentionFiles = mentions.files.map {
      PromptBody.File(uri: $0.uri, name: $0.name, description: $0.description, mention: $0.mention)
    }
    let body = try encodedBody(
      CommandBody(
        name: name,
        text: text,
        files: mentionFiles.isEmpty ? nil : mentionFiles,
        agents: mentions.agents.isEmpty ? nil : mentions.agents,
        skills: mentions.skills.isEmpty ? nil : mentions.skills,
        delivery: delivery.rawValue
      ),
      describing: "command"
    )
    _ = try await perform(
      path: "/api/session/\(sessionID)/command",
      method: "POST",
      body: body,
      timeout: 30,
      idempotency: .unsafe,
      retry: .send,
      server: server
    )
  }

  @concurrent
  static func requestModelCatalog(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> OpenCodeModelCatalog {
    // Catalogs are directory-sensitive and large, so share decoded results
    // between session features in the same server/directory context.
    let key = "\(server.persistenceID)|\(directory ?? "")"
    if let cached = await OpenCodeReadCache.shared.modelCatalog(for: key) {
      LabMarks.mark("model_catalog_cache_hit")
      return cached
    }
    LabMarks.mark("model_catalog_request")
    // V2 ignores a bare `directory` and answers for the server's own working
    // directory. One catalog per opened session keeps the location set bounded.
    let query = locationQuery(directory)
    let timeout = Self.locationBootTimeout
    // All three reads at once, one round trip. Older V2 servers do not expose
    // the default-model route; the catalog stays usable there so explicit
    // session selections still get names. A failed list cancels the others.
    // The config read tells a `model` someone set from the server's own
    // fallback (its newest model), which a new session skips for a recent pick.
    async let defaultPayload: DataPayload<ModelInfoPayload?>? = try? request(
      path: "/api/model/default",
      query: query,
      timeout: timeout,
      server: server
    )
    async let configPayload: [ConfigEntryPayload]? = try? request(
      path: "/api/config",
      query: query,
      timeout: timeout,
      server: server
    )
    let payload: DataPayload<[ModelInfoPayload]> = try await request(path: "/api/model", query: query, timeout: timeout, server: server)
    let models = payload.data
      .filter { $0.enabled && $0.status == "active" }
      .map(\.model)
    let defaultModel = await defaultPayload?.data.map(\.model)
    // An unread config (a cold location's boot timing out) names no model:
    // taking the server's default for it would put its newest model ahead
    // of the person's own picks. A configured model is still that default.
    let configuredModel = await configPayload?.last { $0.model != nil }?.model
    let catalog = OpenCodeModelCatalog(models: models, defaultModel: defaultModel, configuredModel: configuredModel)
    await OpenCodeReadCache.shared.storeModelCatalog(catalog, for: key)
    return catalog
  }

  @concurrent
  static func requestSwitchModel(
    _ server: OpenCodeServer,
    sessionID: String,
    model: OpenCodeModelRef
  ) async throws(OpenCodeClientError) -> Void {
    struct SwitchBody: Encodable { var model: OpenCodeModelRef }
    _ = try await perform(
      path: "/api/session/\(sessionID)/model",
      method: "POST",
      body: encodedBody(SwitchBody(model: model)),
      idempotency: .idempotent,
      server: server
    )
  }
}
