// LibraryView.swift: the Library: saved media servers, and their containers and tracks, read-only.
//
// Purpose: a window on macOS and a sheet on iOS. The root list holds the saved servers and an add field (a host, or a
//   full description URL); a server opens to its containers, a container to its next page of rows, a page at a time.
// Context: views only: all logic is in `LibraryBrowser` / `LibraryPage`, which this file calls and nothing else; no
//   network and no model branch here. Read-only: a track row has no button, tap or context action. Device text
//   (names, titles, reasons) arrives cleaned from Core and is shown with `Text(verbatim:)`. Rows are identified by
//   position, because a server's object ids are untrusted and may repeat. The pager row loads on `.task(id:)`, not
//   `.onAppear`: that does not fire again while the row stays on screen, which would stall a short page.
// Dependencies: SwiftUI, Core.
import HegelRemoteCore
import SwiftUI

struct LibraryView: View {
    @Environment(LibraryBrowser.self) private var browser
    @State private var typed = ""
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    var body: some View {
        NavigationStack {
            List {
                Section("Media servers") {
                    ForEach(browser.servers) { server in
                        NavigationLink(value: LibraryRoute.root(server)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: server.name)
                                Text(verbatim: URL(string: server.descriptionURL)?.host(percentEncoded: false) ?? "")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { Button("Remove", role: .destructive) { browser.removeServer(server) } }
                        .contextMenu { Button("Remove", role: .destructive) { browser.removeServer(server) } }
                    }
                }
                Section {
                    TextField("Host or description URL", text: $typed)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    Button("Add") {
                        Task { if await browser.addServer(typed) { typed = "" } }
                    }
                    .disabled(browser.isAdding || typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let error = browser.addError {
                        Text(verbatim: error).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("Add a server")
                } footer: {
                    Text("Read-only. A DLNA or UPnP media server on your network: type its host, or its full description URL. Plex's DLNA server is found by host.")
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: LibraryRoute.self) { ContainerView(page: browser.page($0)) }
            #if os(iOS)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            #endif
        }
    }
}

private struct ContainerView: View {
    @Environment(LibraryBrowser.self) private var browser
    @State private var page: LibraryPage

    init(page: LibraryPage) {
        _page = State(initialValue: page)
    }

    var body: some View {
        List {
            if let note = browser.sinkNote {
                Text(verbatim: note).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(page.nodes.enumerated()), id: \.offset) { _, node in
                switch node {
                case .container(let container):
                    NavigationLink(value: LibraryRoute(server: page.route.server, objectID: container.objectID, title: container.title)) {
                        HStack {
                            Text(verbatim: container.title)
                            Spacer()
                            if let count = container.childCount {
                                Text(verbatim: String(count)).foregroundStyle(.secondary)
                            }
                        }
                    }
                case .track(let track):
                    trackRow(track)
                }
            }
            if page.canLoadMore {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading more…").foregroundStyle(.secondary)
                }
                .task(id: page.nodes.count) { await page.loadMore() }
            }
            if let note = page.ceilingNote {
                Text(verbatim: note).font(.footnote).foregroundStyle(.secondary)
            }
            if let error = page.error {
                Text(verbatim: error).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(Text(verbatim: page.route.title))
        .task { if page.nodes.isEmpty { await page.loadMore() } }
    }

    private func trackRow(_ track: LibraryTrack) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: track.title)
            if let subtitle = track.subtitle {
                Text(verbatim: subtitle).font(.footnote).foregroundStyle(.secondary)
            }
            if let detail = track.detail {
                Text(verbatim: detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let reason = track.unavailableReason {
                Text(verbatim: reason).font(.footnote)
            }
        }
        .foregroundStyle(track.unavailableReason == nil ? .primary : .secondary)
    }
}
