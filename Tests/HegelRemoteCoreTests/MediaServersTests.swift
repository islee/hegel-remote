import Foundation
import HegelFakeAmp
import HegelProtocol
import HegelStreamer
import Testing
@testable import HegelRemoteCore

@Suite struct MediaServersTests {
    static let http = URLSessionHTTPClient()

    static func closedPort() async throws -> UInt16 {
        let listener = try await FakeHTTPListener.start { _ in .init(status: 404) }
        let port = listener.port
        listener.stop()
        return port
    }

    static func strictRenderer() async throws -> FakeRenderer {
        var options = FakeRenderer.Options()
        options.declaredWrites = []
        return try await FakeRenderer.start(options: options)
    }

    @Test func urlModeAddsServer() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        let saved = try await MediaServers.resolve("HTTP://127.0.0.1:\(server.port)/DeviceDescription.xml", ampAddress: nil, http: Self.http)
        #expect(saved.descriptionURL == "http://127.0.0.1:\(server.port)/DeviceDescription.xml")
        #expect(saved.name == "Fixture Media Server")
        #expect(server.requestCount == 1)
        #expect(server.undeclared.isEmpty)
    }

    @Test func credentialsRefusedBeforeAnyRequest() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        await #expect(throws: MediaServerRefusal.notAnAddress) {
            _ = try await MediaServers.resolve("http://u:p@127.0.0.1:\(server.port)/DeviceDescription.xml", ampAddress: nil, http: Self.http)
        }
        #expect(server.requestCount == 0)
        #expect(server.undeclared.isEmpty)
    }

    @Test func nonHttpRefused() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        for scheme in ["https", "ftp"] {
            await #expect(throws: MediaServerRefusal.notAnAddress) {
                _ = try await MediaServers.resolve("\(scheme)://127.0.0.1:\(server.port)/DeviceDescription.xml", ampAddress: nil, http: Self.http)
            }
        }
        #expect(server.requestCount == 0)
        #expect(server.undeclared.isEmpty)
    }

    @Test func rendererDescriptionRejected() async throws {
        let renderer = try await Self.strictRenderer()
        defer { renderer.stop() }
        await #expect(throws: MediaServerRefusal.notAMediaServer("urn:schemas-upnp-org:device:MediaRenderer:1")) {
            _ = try await MediaServers.resolve(renderer.descriptionURL.absoluteString, ampAddress: nil, http: Self.http)
        }
        #expect(renderer.events.entries.filter { $0.source == .renderer && $0.kind == .received }.isEmpty)
        #expect(renderer.undeclared.isEmpty)
    }

    @Test func hostProbeStopsAtFirstMediaServer() async throws {
        let renderer = try await Self.strictRenderer()
        let a = try await FakeMediaServer.start()
        let b = try await FakeMediaServer.start()
        defer { renderer.stop(); a.stop(); b.stop() }
        let paths = [
            KnownServerPath(label: "renderer", port: Int(renderer.port), path: "/description.xml"),
            KnownServerPath(label: "a", port: Int(a.port), path: FakeMediaServer.descriptionPath),
            KnownServerPath(label: "b", port: Int(b.port), path: FakeMediaServer.descriptionPath),
        ]
        let saved = try await MediaServers.resolve("127.0.0.1", ampAddress: nil, http: Self.http, paths: paths)
        #expect(saved.descriptionURL == "http://127.0.0.1:\(a.port)/DeviceDescription.xml")
        #expect(a.requestCount == 1 && b.requestCount == 0)
        #expect(renderer.undeclared.isEmpty && a.undeclared.isEmpty && b.undeclared.isEmpty)
    }

    @Test func hostProbeNothingFound() async throws {
        let closed = try await Self.closedPort()
        let a = try await FakeMediaServer.start()
        defer { a.stop() }
        let paths = [KnownServerPath(label: "closed", port: Int(closed), path: "/DeviceDescription.xml"),
                     KnownServerPath(label: "a", port: Int(a.port), path: "/nope.xml")]
        await #expect(throws: MediaServerRefusal.noServerFound) {
            _ = try await MediaServers.resolve("127.0.0.1", ampAddress: nil, http: Self.http, paths: paths)
        }
        #expect(a.requestCount == 1)
        #expect(a.undeclared == ["GET /nope.xml"])
    }

    @Test func ampHostRefused() async throws {
        let a = try await FakeMediaServer.start()
        defer { a.stop() }
        let amp = AmpAddress(host: "127.0.0.1", port: a.port)
        let paths = [KnownServerPath(label: "a", port: Int(a.port), path: FakeMediaServer.descriptionPath)]
        await #expect(throws: MediaServerRefusal.ampHost) {
            _ = try await MediaServers.resolve("127.0.0.1", ampAddress: amp, http: Self.http, paths: paths)
        }
        await #expect(throws: MediaServerRefusal.ampHost) {
            _ = try await MediaServers.resolve("http://127.0.0.1:\(a.port)/DeviceDescription.xml", ampAddress: amp, http: Self.http)
        }
        await #expect(throws: MediaServerRefusal.ampHost) {
            _ = try await MediaServers.resolve("LOCALHOST.", ampAddress: AmpAddress(host: "localhost"), http: Self.http, paths: paths)
        }
        #expect(a.requestCount == 0)
        #expect(a.undeclared.isEmpty)
    }

    @Test func noAmpConfiguredRefusesDefaultControlPort() async throws {
        let a = try await FakeMediaServer.start()
        defer { a.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:50001/DeviceDescription.xml"))
        #expect(MediaServers.refusal(for: url, ampAddress: nil) == .ampHost)
        await #expect(throws: MediaServerRefusal.ampHost) {
            _ = try await MediaServers.resolve(url.absoluteString, ampAddress: nil, http: Self.http)
        }
        #expect(a.requestCount == 0 && a.undeclared.isEmpty)
    }

    @Test func queryRefusedBeforeAnyRequest() async throws {
        let a = try await FakeMediaServer.start()
        defer { a.stop() }
        await #expect(throws: MediaServerRefusal.hasQuery) {
            _ = try await MediaServers.resolve("http://127.0.0.1:\(a.port)/DeviceDescription.xml?token=x", ampAddress: nil, http: Self.http)
        }
        #expect(a.requestCount == 0 && a.undeclared.isEmpty)
    }

    @Test func ampHostOtherPortAllowed() async throws {
        let a = try await FakeMediaServer.start()
        defer { a.stop() }
        let saved = try await MediaServers.resolve("http://127.0.0.1:\(a.port)/DeviceDescription.xml",
                                                   ampAddress: AmpAddress(host: "127.0.0.1", port: 50001), http: Self.http)
        #expect(saved.name == "Fixture Media Server")
        #expect(a.undeclared.isEmpty)
    }

    @Test func hostInputValidated() async {
        for typed in ["nas/x", "a b", "u@nas", "nas:8200", "", "nas?x", "fe80::1"] {
            await #expect(throws: MediaServerRefusal.notAnAddress) {
                _ = try await MediaServers.resolve(typed, ampAddress: nil, http: Self.http)
            }
        }
    }

    @MainActor @Test func savedServersRoundTrip() async throws {
        let defaults = makeDefaults()
        let first = SavedMediaServer(descriptionURL: "http://192.0.2.5/d.xml", name: "One")
        let second = SavedMediaServer(descriptionURL: "http://192.0.2.6:32469/DeviceDescription.xml", name: "Two")
        let a = SettingsStore(defaults: defaults)
        a.mediaServers = [first, second]
        #expect(SettingsStore(defaults: defaults).mediaServers == [first, second])

        let raw = """
        [{"descriptionURL":"http://192.0.2.7/d.xml","name":"Valid"},{"descriptionURL":"http://192.0.2.8/d.xml"},
         {"descriptionURL":"HTTP://192.0.2.5/d.xml","name":"Not normalised"}]
        """
        defaults.set(Data(raw.utf8), forKey: "mediaServers")
        #expect(SettingsStore(defaults: defaults).mediaServers == [SavedMediaServer(descriptionURL: "http://192.0.2.7/d.xml", name: "Valid")])

        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        let settings = SettingsStore(defaults: makeDefaults())
        let browser = LibraryBrowser(settings: settings, http: Self.http)
        let typed = "http://127.0.0.1:\(server.port)/DeviceDescription.xml"
        #expect(await browser.addServer(typed))
        #expect(await browser.addServer(typed))
        #expect(settings.mediaServers.count == 1 && browser.addError == nil)
        #expect(server.undeclared.isEmpty)
    }
}
