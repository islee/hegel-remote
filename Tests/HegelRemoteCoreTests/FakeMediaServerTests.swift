import Foundation
import HegelFakeAmp
import HegelStreamer
import Testing

@Suite struct FakeMediaServerTests {
    static func collectAll(_ reader: MediaServerReader, of id: String, count: Int = 100) async throws -> [DIDLObject] {
        var all: [DIDLObject] = []
        var start: Int? = 0
        while let current = start {
            let page = try await reader.browseChildren(of: id, start: current, count: count)
            all += page.objects
            start = page.nextStart(after: current)
        }
        return all
    }

    @Test func treeThroughReader() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        let reader = MediaServerReader(descriptionURL: server.descriptionURL)
        let root = try await reader.browseChildren(of: "0")
        #expect(root.objects.map(\.title) == ["Music"])
        #expect(root.objects[0].isContainer && root.objects[0].childCount == 2)
        #expect(try await reader.browseChildren(of: "c-albums").objects.filter(\.isContainer).count == 2)
        let album = try await reader.browseChildren(of: "a-1")
        #expect(album.objects.count == 3)
        let track = try #require(album.objects.first { $0.id == "t-1-1" })
        #expect(track.resources.map(\.mime) == ["audio/mpeg", "audio/flac"])
        let flac = track.resources[1]
        #expect(flac.bitsPerSample == nil && flac.bitrate == 110250 && flac.sampleFrequency == 44100)
        #expect(FormatLine.make(flac) == "FLAC · 44.1 kHz · 2 ch")
        #expect(server.undeclared.isEmpty)
    }

    @Test func bigContainerPagesInThree() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        let reader = MediaServerReader(descriptionURL: server.descriptionURL)
        let all = try await Self.collectAll(reader, of: FakeMediaServer.bigContainerID)
        #expect(server.browseCalls.map(\.start) == [0, 100, 200])
        #expect(Set(all.map(\.id)).count == 250)
        #expect(server.requestCount == 4)
        #expect(server.undeclared.isEmpty)
    }

    @Test func shortPagesFollowNumberReturned() async throws {
        var options = FakeMediaServer.Options()
        options.maxReturned = 40
        let server = try await FakeMediaServer.start(options: options)
        defer { server.stop() }
        let reader = MediaServerReader(descriptionURL: server.descriptionURL)
        let all = try await Self.collectAll(reader, of: FakeMediaServer.bigContainerID)
        #expect(server.browseCalls.map(\.start) == Array(stride(from: 0, through: 240, by: 40)))
        #expect(Set(all.map(\.id)).count == 250)
        #expect(server.undeclared.isEmpty)
    }

    @Test func tripwireRecordsNonBrowse() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/ctl/s-cds")!)
        post.httpMethod = "POST"
        post.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#DestroyObject\"", forHTTPHeaderField: "SOAPACTION")
        post.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data(("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>"
            + "<u:DestroyObject xmlns:u=\"urn:schemas-upnp-org:service:ContentDirectory:1\"><ObjectID>x</ObjectID></u:DestroyObject>"
            + "</s:Body></s:Envelope>").utf8)
        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(for: post)
        #expect((response as? HTTPURLResponse)?.statusCode == 500)
        #expect(String(decoding: data, as: UTF8.self).contains("<errorCode>401</errorCode>"))
        _ = try await session.data(from: URL(string: "http://127.0.0.1:\(server.port)/other")!)
        #expect(server.undeclared == ["POST /ctl/s-cds DestroyObject", "GET /other"])
    }

    @Test func egressSafeObjectIDs() async throws {
        let server = try await FakeMediaServer.start()
        defer { server.stop() }
        let reader = MediaServerReader(descriptionURL: server.descriptionURL)
        let id = "c &'\"<é 1"
        let page = try await reader.browseChildren(of: id)
        #expect(page.objects.isEmpty && page.totalMatches == 0)
        #expect(server.browseCalls.last?.objectID == id)
        #expect(server.undeclared.isEmpty)
    }
}
