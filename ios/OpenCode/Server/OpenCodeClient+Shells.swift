import Foundation

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestRunningShells(
    _ server: OpenCodeServer,
    directory: String
  ) async throws(OpenCodeClientError) -> [OpenCodeShell] {
    let payload: DataPayload<[ShellInfo]> = try await request(
      path: "/api/shell",
      query: locationQuery(directory),
      server: server
    )
    return payload.data.filter { $0.status == "running" }.map { $0.shell(isListed: true) }
  }

  @concurrent
  static func requestShell(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String
  ) async throws(OpenCodeClientError) -> OpenCodeShell {
    let payload: DataPayload<ShellInfo> = try await request(
      path: "/api/shell/\(shellID)",
      query: locationQuery(directory),
      server: server
    )
    return payload.data.shell(isListed: true)
  }

  @concurrent
  static func requestShellOutput(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String,
    cursor: Int,
    limit: Int
  ) async throws(OpenCodeClientError) -> OpenCodeShellOutputPage {
    let payload: DataPayload<OpenCodeShellOutputPage> = try await request(
      path: "/api/shell/\(shellID)/output",
      query: locationQuery(directory) + [
        URLQueryItem(name: "cursor", value: String(cursor)),
        URLQueryItem(name: "limit", value: String(limit)),
      ],
      timeout: 20,
      server: server
    )
    return payload.data
  }

  /// Running jobs owned by the session or any session below it.
  @concurrent
  static func requestRunningJobs(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> [OpenCodeJob] {
    let payload: DataPayload<[JobInfo]> = try await request(
      path: "/api/experimental/job",
      query: [
        URLQueryItem(name: "sessionID", value: sessionID),
        URLQueryItem(name: "descendants", value: "true"),
        URLQueryItem(name: "status", value: "running"),
      ],
      server: server
    )
    return payload.data.map(\.job).filter(\.isRunning)
  }

  @concurrent
  static func requestCancelJob(
    _ server: OpenCodeServer,
    jobID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(path: "/api/experimental/job/\(jobID)/cancel", method: "POST", idempotency: .idempotent, server: server)
  }

  @concurrent
  static func requestStopShell(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(
      path: "/api/shell/\(shellID)",
      query: locationQuery(directory),
      method: "DELETE",
      server: server
    )
  }
}
