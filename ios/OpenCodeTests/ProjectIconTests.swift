import ComposableArchitecture
import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct ProjectIconTests {
  /// OC-578 (D-137 Lit Glass Edge): one shared bitmap per look, lit from the
  /// top, with an edge that fades toward the bottom.
  @Test @MainActor func tileLightingIsBrightAtTheTopAndShared() throws {
    let key = ProjectTileLighting.Key(side: 20, radius: 5.5, scale: 3, highlight: 0.3, edgeOpacity: 0.6)
    let image = try #require(ProjectTileLighting.image(key))
    #expect(ProjectTileLighting.image(key) === image)
    #expect(image.size == CGSize(width: 20, height: 20))
    #expect(image.scale == 3)
    let cg = try #require(image.cgImage)
    let alpha = { (x: Int, y: Int) -> UInt8 in
      var pixel = [UInt8](repeating: 0, count: 4)
      let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.draw(cg, in: CGRect(x: -x, y: y - cg.height + 1, width: cg.width, height: cg.height))
      return pixel[3]
    }
    // Highlight: strong near the top, gone by the bottom.
    #expect(alpha(30, 6) > 30)
    #expect(alpha(30, 50) == 0)
    // Edge: brighter on the top row than the bottom row, both drawn.
    #expect(alpha(30, 0) > alpha(30, 59))
    #expect(alpha(30, 59) > 0)
    // Nothing to draw (Increase Contrast with Reduce Transparency): no bitmap.
    #expect(ProjectTileLighting.image(.init(side: 20, radius: 5.5, scale: 3, highlight: 0, edgeOpacity: 0)) == nil)
  }

  @Test func derivesDisplayNameAndDisambiguatedInitials() {
    // Explicit name wins over repository and canonical folder.
    #expect(
      ProjectMark.displayName(
        name: "Board",
        repository: "team-board",
        canonical: "/src/rewrite"
      ) == "Board"
    )
    // Repository name from git remote wins when no custom name is set (fixes HEX voice-control -> hex, PROBLEMS rewrite -> team-board).
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "team-board",
        canonical: "/src/rewrite"
      ) == "team-board"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "git@github.com:anomalyco/hex.git",
        canonical: "/Users/kit/code/open-source/voice-control"
      ) == "hex"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "https://github.com/kitlangton/team-board.git",
        canonical: "/Users/kit/code/worktrees/team-board/rewrite"
      ) == "team-board"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "ssh://git@gitlab.com/group/sub/tool.git/",
        canonical: "/src/checkout"
      ) == "tool"
    )
    // Known gaps (`file:` remotes, `host:path` without `user@`, or no remote) fall back to the folder basename.
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "file:///tmp/repo.git",
        canonical: "/src/rewrite/"
      ) == "rewrite"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: "github.com:acme/team-board.git",
        canonical: "/src/rewrite/"
      ) == "rewrite"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: nil,
        canonical: "/src/rewrite/"
      ) == "rewrite"
    )
    #expect(
      ProjectMark.displayName(
        name: nil,
        repository: nil,
        canonical: "/Users/kit/code/open-source/scrawl"
      ) == "scrawl"
    )

    // Org prefixes (`opencode-`, `anomaly-`) strip only when followed by a disambiguating suffix.
    #expect(ProjectMark.initial(for: "opencode") == "O")
    #expect(ProjectMark.initial(for: "OpenCode") == "O")
    #expect(ProjectMark.initial(for: "opencode-console") == "C")
    #expect(ProjectMark.initial(for: "OpenCode Console") == "C")
    #expect(ProjectMark.initial(for: "opencode-ios") == "I")
    #expect(ProjectMark.initial(for: "opencode-ios-sf-picks") == "I")
    #expect(ProjectMark.initial(for: "opencode-slack") == "S")
    #expect(ProjectMark.initial(for: "anomaly") == "A")
    #expect(ProjectMark.initial(for: "anomaly-ramp") == "R")
    #expect(ProjectMark.initial(for: "hex") == "H")
    #expect(ProjectMark.initial(for: "team-board") == "T")
    #expect(ProjectMark.initial(for: "knobs") == "K")
    #expect(ProjectMark.initial(for: "") == "?")
  }

  @Test func decodesProjectIconSchemaAndFollowsDesktopPrecedence() throws {
    // Current V2 schema, as served by /openapi.json and desktop beta.
    let discoveredJSON = Data(#"""
    {
      "url": "data:image/svg+xml;base64,PHN2Zy8+"
    }
    """#.utf8)
    let discovered = try JSONDecoder().decode(OpenCodeProjectIcon.self, from: discoveredJSON)
    #expect(discovered.url == "data:image/svg+xml;base64,PHN2Zy8+")
    #expect(discovered.resolvedSource == discovered.url)

    // Round-trip through Codable (as used by cachedHomeSnapshots).
    let encoded = try JSONEncoder().encode(discovered)
    let roundTripped = try JSONDecoder().decode(OpenCodeProjectIcon.self, from: encoded)
    #expect(roundTripped == discovered)
    #expect(roundTripped.resolvedSource == discovered.url)

    // Explicit color choice suppresses automatic URL and OpenCode icons.
    let colored = OpenCodeProjectIcon(
      url: "https://example.com/icon.png",
      color: "blue"
    )
    #expect(colored.resolvedSource == nil)
    #expect(ProjectMark.avatarSource(projectID: "012780c4098d08caa4ea8c479ed0a4690489f38d", icon: colored) == nil)

    // User override wins over color, the built-in OpenCode icon, and URL.
    let overridden = OpenCodeProjectIcon(
      url: "https://example.com/icon.png",
      override: "data:image/png;base64,iVBORw0KGgo=",
      color: "blue"
    )
    #expect(overridden.resolvedSource == "data:image/png;base64,iVBORw0KGgo=")
    #expect(ProjectMark.avatarSource(projectID: "012780c4098d08caa4ea8c479ed0a4690489f38d", icon: overridden) == "data:image/png;base64,iVBORw0KGgo=")

    // Built-in OpenCode project IDs win over URL when not overridden or colored.
    for openCodeID in [
      "012780c4098d08caa4ea8c479ed0a4690489f38d",
      "476fbfe6befa9e63ddd7f9ae71655999a0104256",
      "4b0ea68d7af9a6031a7ffda7ad66e0cb83315750",
    ] {
      #expect(ProjectMark.avatarSource(projectID: openCodeID, icon: nil) == "https://opencode.ai/favicon.svg")
      #expect(ProjectMark.avatarSource(projectID: openCodeID, icon: discovered) == "https://opencode.ai/favicon.svg")
    }

    // The superseded discovery proposal must not override the shipped URL or hit a nonexistent route.
    let obsolete = Data(#"{"url":"data:current","discovered":{"url":"/api/project/abc/icon?v=1"}}"#.utf8)
    let current = try JSONDecoder().decode(OpenCodeProjectIcon.self, from: obsolete)
    #expect(ProjectMark.avatarSource(projectID: "abc", icon: current) == "data:current")
  }

  @Test func decodesProjectUpdatedStreamFrame() throws {
    let frame = Data(#"""
    {"type":"project.updated","data":{"id":"prj_hex","canonical":"/Users/kit/code/open-source/voice-control","vcs":"git","repository":"hex","icon":{"url":"data:image/svg+xml;base64,PHN2Zy8+"},"time":{"created":1,"updated":2,"active":3},"sandboxes":[]}}
    """#.utf8)
    let event = try OpenCodeClient.decodeStreamFrame(frame, decoder: JSONDecoder())
    #expect(
      event == .projectUpdated(
        OpenCodeProject(
          id: "prj_hex",
          name: "hex",
          directory: "/Users/kit/code/open-source/voice-control",
          repository: "hex",
          icon: OpenCodeProjectIcon(
            url: "data:image/svg+xml;base64,PHN2Zy8+"
          )
        )
      )
    )
  }

  @MainActor
  @Test func homeFeatureAppliesProjectUpdatedEvent() async {
    let server = OpenCodeServer(url: "https://box.example.com:4096", username: "opencode", password: "secret")
    let initialProject = OpenCodeProject(id: "prj_1", name: "voice-control", directory: "/code/voice-control")
    let session = OpenCodeSession(
      id: "ses_1",
      title: "Fix audio route",
      projectID: "prj_1",
      directory: "/code/voice-control",
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let store = TestStore(
      initialState: HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [initialProject],
          sessions: [session],
          activeSessionIDs: []
        )
      )
    ) {
      HomeFeature()
    }

    let updatedProject = OpenCodeProject(
      id: "prj_1",
      name: "hex",
      directory: "/code/voice-control",
      repository: "hex",
      icon: OpenCodeProjectIcon(url: "data:image/svg+xml;base64,PHN2Zy8+")
    )
    await store.send(.serverEvent(.projectUpdated(updatedProject))) {
      $0.projects = [updatedProject]
      $0.sessionDetail?.projects = [updatedProject]
      $0.sessionDetail?.draftProject = updatedProject
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = CachedHomeSnapshot(
          serverID: server.persistenceID,
          snapshot: OpenCodeHomeSnapshot(
            projects: [updatedProject],
            sessions: [session],
            activeSessionIDs: []
          ),
          capturedAt: Date(timeIntervalSince1970: 0)
        )
      }
    }
  }

  @Test func rasterizesSVGAndClassifiesFullBleedAndTransparentGlyphs() {
    // 1. Full-bleed OpenCode SVG -> `.fullBleed`.
    let openCodeSVG = """
    data:image/svg+xml;utf8,<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
    <rect width="512" height="512" fill="#131010"/>
    <path d="M320 224V352H192V224H320Z" fill="#5A5858"/>
    <path fill-rule="evenodd" clip-rule="evenodd" d="M384 416H128V96H384V416ZM320 160H192V352H320V160Z" fill="white"/>
    </svg>
    """
    let fullBleed = ProjectIcon(dataURL: openCodeSVG)
    #expect(fullBleed != nil)
    #expect(fullBleed?.backing == .fullBleed)
    #expect(fullBleed?.image.cgImage?.width == ProjectIcon.maximumPixels)

    // 2. Transparent light glyph with offset viewBox (`opencode-ios` logo) -> `.paddedDark`.
    let transparentLightSVG = """
    data:image/svg+xml;utf8,<svg width="820" height="820" viewBox="46 46 420 420" fill="none" xmlns="http://www.w3.org/2000/svg">
    <path d="M320 224V352H192V224H320Z" fill="#5A5858"/>
    <path fill-rule="evenodd" clip-rule="evenodd" d="M384 416H128V96H384V416ZM320 160H192V352H320V160Z" fill="white"/>
    </svg>
    """
    let paddedDark = ProjectIcon(dataURL: transparentLightSVG)
    #expect(paddedDark != nil)
    #expect(paddedDark?.backing == .paddedDark)

    // 3. Transparent dark glyph -> `.paddedLight`.
    let transparentDarkSVG = """
    data:image/svg+xml;utf8,<svg viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">
    <path fill-rule="evenodd" clip-rule="evenodd" d="M48 52H16V12H48V52ZM40 20H24V44H40V20Z" fill="#111111"/>
    </svg>
    """
    let paddedLight = ProjectIcon(dataURL: transparentDarkSVG)
    #expect(paddedLight != nil)
    #expect(paddedLight?.backing == .paddedLight)

    // 4. Flat single-color or empty image is rejected so the fallback initial renders instead.
    let flatSVG = """
    data:image/svg+xml;utf8,<svg viewBox="0 0 32 32" xmlns="http://www.w3.org/2000/svg"><rect width="32" height="32" fill="#111111"/></svg>
    """
    #expect(ProjectIcon(dataURL: flatSVG) == nil)
    #expect(ProjectIcon(data: Data("not an image".utf8)) == nil)

    // 5. Non-finite or huge SVG numbers and oversized radii never trap in CGPath.
    let extremeSVG = """
    data:image/svg+xml;utf8,<svg viewBox="0 0 64 64" xmlns="http://www.w3.org/2000/svg">
    <rect x="0" y="0" width="64" height="64" rx="999999" ry="1e999" fill="#0b0c0e"/>
    <circle cx="1e999" cy="NaN" r="1e999" fill="#ffffff"/>
    <path d="M 16 16 L 48 16 L 1e999 48 L 48 48 Z" stroke="#ffffff" stroke-width="6"/>
    </svg>
    """
    let extremeDecoded = ProjectIcon(dataURL: extremeSVG)
    #expect(extremeDecoded != nil)

    // 6. Raster images larger than maximumPixels are always thumbnailed to maximumPixels,
    // and dimensions > 4096 are rejected without full-decoding.
    let renderer256 = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256))
    let png256 = renderer256.pngData { ctx in
      UIColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1).setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
      UIColor.white.setFill()
      ctx.fill(CGRect(x: 64, y: 64, width: 128, height: 128))
    }
    let thumbnailed = ProjectIcon(data: png256)
    #expect(thumbnailed != nil)
    #expect(thumbnailed?.image.cgImage?.width == ProjectIcon.maximumPixels)
    #expect(thumbnailed?.image.cgImage?.height == ProjectIcon.maximumPixels)

    // Patch PNG IHDR width/height (bytes 16..23) to 8192×8192 (> maximumSourceDimension 4096).
    var oversizedPNG = png256
    if oversizedPNG.count >= 24 {
      let bigDim: [UInt8] = [0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x20, 0x00]
      oversizedPNG.replaceSubrange(16..<24, with: bigDim)
      #expect(ProjectIcon(data: oversizedPNG) == nil)
    }
  }

  @Test func composerWrapperRendersItsLayerAndBackground() throws {
    // Exact layer and wrapper shape emitted for opencode-ios by core PR #57671.
    let layer = """
    <svg width="820" height="820" viewBox="46 46 420 420" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M320 224V352H192V224H320Z" fill="#5A5858"/><path fill-rule="evenodd" clip-rule="evenodd" d="M384 416H128V96H384V416ZM320 160H192V352H320V160Z" fill="white"/></svg>
    """
    let source = "data:image/svg+xml;base64," + Data(layer.utf8).base64EncodedString()
    for background in [
      #"<rect width="128" height="128" rx="28" fill="color(display-p3 0.075 0.063 0.063 / 1)"/>"#,
      #"<defs><linearGradient id="bg" x2="0" y2="1"><stop offset="0" stop-color="color(srgb 1 0 0 / 1)"/><stop offset="1" stop-color="color(srgb 0 0 1 / 1)"/></linearGradient></defs><rect width="128" height="128" rx="28" fill="url(#bg)"/>"#,
    ] {
      let data = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 128 128\">\(background)<image width=\"128\" height=\"128\" href=\"\(source)\"/></svg>".utf8)
      let image = try #require(ProjectSVGRasterizer.rasterize(data: data, side: 96))
      let bytes = try #require(image.dataProvider?.data)
      let pixels = [UInt8](bytes as Data)
      // The white logo must survive, not just its flat or gradient backdrop.
      let whitePixels = stride(from: 0, to: pixels.count, by: 4).filter {
        pixels[$0] > 240 && pixels[$0 + 1] > 240 && pixels[$0 + 2] > 240
      }.count
      #expect(whitePixels > 500)
      if background.contains("linearGradient") {
        // Mid-edge samples outside the logo prove both gradient stops are applied.
        let top = 4 * (2 * 96 + 48)
        let bottom = 4 * (93 * 96 + 48)
        #expect(pixels[top] > pixels[top + 2])
        #expect(pixels[bottom + 2] > pixels[bottom])
      }
      #expect(ProjectIcon(data: data) != nil)
    }
  }

  @Test func embeddedImagesStayLocalAndBounded() throws {
    func wrapper(_ source: String) -> Data {
      Data("<svg viewBox=\"0 0 128 128\"><image width=\"128\" height=\"128\" href=\"\(source)\"/></svg>".utf8)
    }
    for source in ["https://example.com/logo.svg", "file:///etc/passwd", "data:image/svg+xml;base64,invalid"] {
      #expect(ProjectSVGRasterizer.rasterize(data: wrapper(source), side: 96) == nil)
    }
    var data = Data(#"<svg viewBox="0 0 128 128"><rect width="64" height="128" fill="white"/></svg>"#.utf8)
    for _ in 0..<3 {
      data = wrapper("data:image/svg+xml;base64," + data.base64EncodedString())
    }
    #expect(ProjectSVGRasterizer.rasterize(data: data, side: 96) == nil)
    #expect(ProjectSVGPaint.color("color(srgb nan 0 0 / 1)") == nil)
    #expect(ProjectSVGPaint.color("color(display-p3 2 0 0 / 1)") == nil)

    // An asymmetric embedded bitmap catches a vertically flipped <image>.
    let png = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 16, width: 32, height: 16))
    }
    let image = try #require(ProjectSVGRasterizer.rasterize(data: wrapper("data:image/png;base64," + png.base64EncodedString()), side: 96))
    let pixels = [UInt8](try #require(image.dataProvider?.data) as Data)
    #expect(pixels[4 * (10 * 96 + 48)] > 240)
    #expect(pixels[4 * (85 * 96 + 48) + 2] > 240)
  }

  @Test func serverDataURLsCacheLocallyAndRefreshWhenContentChanges() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fetches = LockIsolated(0)
    let loader = ProjectIconLoader(fetch: { _, _, _ in
      fetches.withValue { $0 += 1 }
      throw URLError(.notConnectedToInternet)
    }, directory: directory, isConstrained: { true })
    let client = ProjectIconClient(loader: loader)
    let server = OpenCodeServer(url: "https://example.com", username: "opencode", password: "")
    let old = OpenCodeProject(id: "p", name: "Project", directory: "/code", icon: .init(url: Self.cachedSVG))
    let request = try #require(old.iconRequest(on: server))
    let loaded = await client.load(request)
    #expect(loaded.icon != nil)
    #expect(client.cached(request) == loaded)
    let cold = ProjectIconLoader(fetch: { _, _, _ in
      fetches.withValue { $0 += 1 }
      throw URLError(.notConnectedToInternet)
    }, directory: directory)
    #expect(await cold.load(request) == loaded)
    var changed = old
    let markup = String(decoding: try #require(ProjectIcon.decodeDataURL(Self.cachedSVG)), as: UTF8.self)
    changed.icon?.url = "data:image/svg+xml;base64," + Data(markup.replacingOccurrences(of: "white", with: "#00ff00").utf8).base64EncodedString()
    let next = try #require(changed.iconRequest(on: server))
    #expect(next.cacheKey != request.cacheKey)
    #expect(await client.load(next) != loaded)
    #expect(fetches.value == 0)
  }

  private static let cachedSVG = "data:image/svg+xml;base64," + Data(##"<svg viewBox="0 0 64 64"><rect width="64" height="64" fill="#111111"/><rect x="16" y="16" width="32" height="32" fill="white"/></svg>"##.utf8).base64EncodedString()

  @Test func loaderCachesOnDiskCoalescesAndRespectsLowDataMode() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(component: "project-icons-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let svgBytes = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
      <rect width="64" height="64" rx="14" fill="#0b0c0e"/>
      <path d="M17 16v32M47 16v32M17 32h30" fill="none" stroke="#f2f2ef" stroke-width="6" stroke-linecap="round"/>
    </svg>
    """.utf8)

    let server = OpenCodeServer(
      url: "https://studio.tail.ts.net:4096",
      username: "opencode",
      password: "secret-password",
      headers: [.init(name: "CF-Access-Client-Id", value: "id-1")]
    )
    let request = ProjectIconRequest(
      server: server,
      projectID: "prj_hex",
      source: "/assets/hex.svg?v=hash1"
    )

    let fetchCount = LockIsolated(0)
    let constrained = LockIsolated(true)
    let capturedAuth = LockIsolated<String?>(nil)
    let capturedHeader = LockIsolated<String?>(nil)

    let loader = ProjectIconLoader(
      fetch: { urlRequest, _, isServerRoute in
        fetchCount.withValue { $0 += 1 }
        capturedAuth.setValue(urlRequest.value(forHTTPHeaderField: "Authorization"))
        capturedHeader.setValue(urlRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"))
        #expect(isServerRoute)
        try await Task.sleep(for: .milliseconds(20))
        let response = HTTPURLResponse(
          url: urlRequest.url!,
          statusCode: 200,
          httpVersion: nil,
          headerFields: ["Content-Type": "image/svg+xml"]
        )!
        return (svgBytes, response)
      },
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_700_000_000) },
      isConstrained: { constrained.value }
    )

    // Under Low Data Mode, network fetches defer without hitting the network or caching `.missing`.
    let deferredResult = await loader.load(request)
    #expect(deferredResult == .deferred)
    #expect(fetchCount.value == 0)
    #expect(loader.cached(request) == nil)

    // Once unconstrained, concurrent loads coalesce into one authenticated server request.
    constrained.setValue(false)
    async let first = loader.load(request)
    async let second = loader.load(request)
    let (r1, r2) = await (first, second)
    #expect(r1.icon != nil)
    #expect(r1 == r2)
    #expect(fetchCount.value == 1)
    #expect(capturedAuth.value != nil)
    #expect(capturedHeader.value == "id-1")
    #expect(loader.cached(request)?.icon != nil)

    // A fresh loader over the same disk directory reads from disk without fetching again.
    let coldLoader = ProjectIconLoader(
      fetch: { _, _, _ in
        fetchCount.withValue { $0 += 1 }
        throw URLError(.notConnectedToInternet)
      },
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_700_000_100) }
    )
    let fromDisk = await coldLoader.load(request)
    #expect(fromDisk == r1)
    #expect(fetchCount.value == 1)

    // External URLs never receive the server's Authorization or custom headers,
    // and scheme-relative `//host` URLs are rejected outright.
    let externalBuilt = ProjectIconLoader.buildURLRequest(
      for: "https://opencode.ai/favicon.svg",
      server: server
    )
    #expect(externalBuilt?.isServerRoute == false)
    #expect(externalBuilt?.request.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(externalBuilt?.request.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)

    #expect(ProjectIconLoader.buildURLRequest(for: "//evil.example.com/icon.svg", server: server) == nil)
    let schemeRelativeReq = ProjectIconRequest(server: server, projectID: "prj_1", source: "//evil.example.com/icon.svg?v=1")
    #expect(!schemeRelativeReq.isVersioned)
    #expect(schemeRelativeReq.resolvedURLString == "//evil.example.com/icon.svg?v=1")

    // Cached `.missing` (e.g. 404) is returned synchronously by `cached(_:)` so
    // `DrawerListProjectTile` does not spawn an async load on every appear.
    let missingLoader = ProjectIconLoader(
      fetch: { urlRequest, _, _ in
        fetchCount.withValue { $0 += 1 }
        let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return (Data(), response)
      },
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_700_000_150) }
    )
    let missingRequest = ProjectIconRequest(server: server, projectID: "prj_404", source: "/assets/missing.svg?v=none")
    let before404 = fetchCount.value
    let loadedMissing = await missingLoader.load(missingRequest)
    #expect(loadedMissing == .missing)
    #expect(fetchCount.value == before404 + 1)
    #expect(missingLoader.cached(missingRequest) == .missing)

    // Built-in OpenCode project IDs resolve without network access even when constrained.
    constrained.setValue(true)
    let beforeOpenCode = fetchCount.value
    let openCodeRequest = OpenCodeProject(
      id: "012780c4098d08caa4ea8c479ed0a4690489f38d",
      name: "opencode",
      directory: "/code/opencode"
    ).iconRequest(on: server)!
    let openCodeResult = await loader.load(openCodeRequest)
    #expect(openCodeResult.icon != nil)
    #expect(fetchCount.value == beforeOpenCode)

    // Unversioned image URLs (`private, no-cache` + `ETag`) send `If-None-Match` and reuse on 304.
    constrained.setValue(false)
    let ifNoneMatch = LockIsolated<String?>(nil)
    let unversionedCalls = LockIsolated(0)
    let etagLoader = ProjectIconLoader(
      fetch: { urlRequest, _, _ in
        let call = unversionedCalls.withValue {
          $0 += 1
          return $0
        }
        ifNoneMatch.setValue(urlRequest.value(forHTTPHeaderField: "If-None-Match"))
        if call == 1 {
          let response = HTTPURLResponse(
            url: urlRequest.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
              "Content-Type": "image/svg+xml",
              "ETag": "\"etag-v1\"",
              "Cache-Control": "private, no-cache",
            ]
          )!
          return (svgBytes, response)
        } else {
          let response = HTTPURLResponse(
            url: urlRequest.url!,
            statusCode: 304,
            httpVersion: nil,
            headerFields: [
              "ETag": "\"etag-v1\"",
              "Cache-Control": "private, no-cache",
            ]
          )!
          return (Data(), response)
        }
      },
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_700_000_200) }
    )
    let unversionedRequest = ProjectIconRequest(
      server: server,
      projectID: "prj_unversioned",
      source: "/assets/unversioned.svg"
    )
    let firstUnversioned = await etagLoader.load(unversionedRequest)
    #expect(firstUnversioned.icon != nil)
    #expect(ifNoneMatch.value == nil)
    let secondUnversioned = await etagLoader.load(unversionedRequest)
    #expect(secondUnversioned == firstUnversioned)
    #expect(ifNoneMatch.value == "\"etag-v1\"")
    #expect(unversionedCalls.value == 2)
  }
}
