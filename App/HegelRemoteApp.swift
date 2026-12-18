// HegelRemoteApp.swift: app entry for iOS and macOS.
//
// Purpose: create the shared `SettingsStore` and `AmpController`, hand them to the views through the
//   environment, and wire the app lifecycle (connect on foreground, drop on background on iOS). On macOS it
//   also declares the menu bar extra (volume readout + popover), a Settings scene and the Library window; the
//   `LibraryBrowser` (read-only media library) is created here and shared through the environment.
// Context: thin by design; all logic lives in the HegelRemoteCore package target. Fonts are registered here once.
// Dependencies: SwiftUI, Core.
import HegelRemoteCore
import SwiftUI

@main
struct HegelRemoteApp: App {
    @State private var settings: SettingsStore
    @State private var controller: AmpController
    @State private var iconApplier: AppIconApplier
    @State private var library: LibraryBrowser
    @Environment(\.scenePhase) private var scenePhase

    init() {
        FontRegistry.registerBundledFonts()
        let settings = SettingsStore.shared
        _settings = State(initialValue: settings)
        _controller = State(initialValue: AmpController(settings: settings))
        _iconApplier = State(initialValue: AppIconApplier(settings: settings))
        _library = State(initialValue: LibraryBrowser(settings: settings))
    }

    var body: some Scene {
        mainWindow
        #if os(macOS)
        // Menu bar extra: the volume readout as the label, the compact remote as a popover.
        MenuBarExtra {
            MenuBarView()
                .environment(settings)
                .environment(controller)
                .environment(iconApplier)
        } label: {
            Text(controller.displayVolume.map(String.init) ?? "–")
                .monospacedDigit()
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .followsTheme()
                .frame(minWidth: 480, minHeight: 520)
                .environment(settings)
                .environment(controller)
                .environment(iconApplier)
        }

        Window("Library", id: "library") {
            LibraryView()
                .followsTheme()
                .frame(minWidth: 420, minHeight: 520)
                .environment(settings)
                .environment(controller)
                .environment(library)
        }
        #endif
    }

    private var root: some View {
        RootView()
            .environment(settings)
            .environment(controller)
            .environment(iconApplier)
            .environment(library)
            // Apply on launch and whenever the choice (or, on the Mac, the appearance setting) changes.
            .onChange(of: settings.effectiveIconChoice, initial: true) { iconApplier.apply() }
            .onChange(of: settings.appearance) { iconApplier.apply() }
    }

    private func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            controller.appDidBecomeActive()
        case .background:
            #if os(iOS)
            controller.appDidEnterBackground()
            #endif
        default:
            break
        }
    }

    #if os(macOS)
    private var mainWindow: some Scene {
        WindowGroup {
            root.frame(minWidth: 380, idealWidth: 400, minHeight: 700, idealHeight: 820)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in scenePhaseChanged(phase) }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 400, height: 820)
    }
    #else
    private var mainWindow: some Scene {
        WindowGroup { root }
            .onChange(of: scenePhase, initial: true) { _, phase in scenePhaseChanged(phase) }
    }
    #endif
}
