//
//  modlr3dApp.swift
//  modlr3d
//

import SwiftUI
import SwiftData

@main
struct modlr3dApp: App {
    init() {
        #if DEBUG
        if NSClassFromString("XCTestCase") != nil {
            AppSettings.shared.resetToDefaults()
        }
        #endif
        // The AI-assistant control channel: listens only if the person switched
        // it on in Settings ▸ AI Assistant (or, in DEBUG, a developer launched
        // with M3D_AGENT=1). Off by default — see `AgentServer`.
        AIControl.shared.launch()
        // Tapping a number field selects its value, so typing replaces it.
        NumericFieldAutoSelect.install()
        #if targetEnvironment(macCatalyst)
        SpaceMouseHIDMonitor.shared.start()
        #endif
        #if DEBUG
        // Input-latency numbers from the first touch (`GET /v1/latency`).
        // Started once the window exists: it taps the window's touches.
        if ProcessInfo.processInfo.environment["M3D_LATENCY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                InteractionLatencyRecorder.shared.setRecording(true)
            }
        }
        #endif
    }

    @State private var storeState = StoreContainerState.shared

    #if DEBUG
    /// Debug hook (`M3D_RESET_STORE=1`): delete the SwiftData store before it
    /// is opened, so the app starts with ZERO projects.
    ///
    /// This exists for the UI suite. Every test launches with `M3D_FRESH`,
    /// which creates a new document and never removes it, so the store grew by
    /// ~95 projects per full run — it was past 400 when this was written. That
    /// is not just clutter: a bigger store slows launch and save, which shifts
    /// focus and gesture timing, which is what turned fixed `sleep()`s and
    /// caret races into "only fails in the long serial run" flakes.
    ///
    /// It is DESTRUCTIVE and deliberately awkward to reach: `#if DEBUG` (so it
    /// cannot ship, matching the seed hooks) plus an explicit env var. Do not
    /// set it in a shell profile or a scheme you also use for real modelling —
    /// it deletes every saved design in that simulator or device.
    static func resetStoreIfRequested(at url: URL) {
        guard ProcessInfo.processInfo.environment["M3D_RESET_STORE"] != nil else { return }
        // The sidecars are `<store>-wal` / `<store>-shm` (a suffix, not a path
        // extension), and leaving them behind next to a deleted store is how
        // you get a container that opens onto half-migrated garbage.
        let base = url.path
        for path in [base, base + "-wal", base + "-shm", base + "-journal"] {
            try? FileManager.default.removeItem(atPath: path)
        }
        print("[M3D] M3D_RESET_STORE: deleted the store at \(base)")
        // The UI suite shares one app container across launches, so a
        // preference one test flips — circular annotations, snap-to-grid,
        // the anchored-entity order, the palette side — leaks into every
        // later launch and makes the long serial run fail in ways the same
        // test passes alone (2026-09-13: "R1 mm" for "Ø1 mm", a symmetry
        // rail disabled). Start from the shipped defaults as well. Launch
        // arguments (`-mdlr.snapToGrid NO`) live in the argument domain and
        // still apply; a test that relaunches WITHOUT this flag keeps what it
        // set, which is what the persistence tests check.
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            UserDefaults.standard.synchronize()
            print("[M3D] M3D_RESET_STORE: reset the \(domain) defaults")
        }
    }
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if let container = storeState.container {
                    ThemedRoot()
                        .modelContainer(container)
                } else {
                    StoreRecoveryView(
                        errorMessage: storeState.errorMessage ?? L("Unknown storage error."),
                        storeURL: storeState.storeURL,
                        onRetry: { storeState.open() }
                    )
                }
            }
            .macWindowSizing()
        }
    }
}

@MainActor
@Observable
private final class StoreContainerState {
    static let shared = StoreContainerState()

    var container: ModelContainer?
    var errorMessage: String?
    let storeURL: URL

    private static let schema = Schema([
        Project.self,
        ProjectFolder.self,
        PersistedBody.self,
        PersistedSketch.self,
        PersistedPlane.self,
        PersistedAxis.self,
        PersistedImage.self,
        PersistedSymbol.self,
        PersistedFeature.self,
        PersistedVariable.self,
    ])

    private init() {
        let modelConfiguration = ModelConfiguration(schema: Self.schema, isStoredInMemoryOnly: false)
        self.storeURL = modelConfiguration.url
        #if DEBUG
        modlr3dApp.resetStoreIfRequested(at: modelConfiguration.url)
        #endif
        open()
    }

    func open() {
        let modelConfiguration = ModelConfiguration(schema: Self.schema, isStoredInMemoryOnly: false)
        do {
            container = try ModelContainer(for: Self.schema, configurations: [modelConfiguration])
            errorMessage = nil
        } catch {
            container = nil
            errorMessage = error.localizedDescription
        }
    }
}

private struct StoreRecoveryView: View {
    let errorMessage: String
    let storeURL: URL
    let onRetry: () -> Void
    private var settings: AppSettings { AppSettings.shared }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.orange)

                Text(L("Couldn’t Open Designs"))
                    .font(.title2.weight(.semibold))

                Text(L("The saved designs database couldn’t be opened, so the app started in recovery mode without deleting or modifying any files."))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)

                VStack(alignment: .leading, spacing: 8) {
                    Text(L("What you can try"))
                        .font(.subheadline.weight(.semibold))
                    Text(L("• Free up storage space on your device, then tap Try Again."))
                    Text(L("• Update the app if this database was created by a newer version."))
                    Text(L("• Back up the store file before troubleshooting or reinstalling."))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 520, alignment: .leading)
                .padding(16)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Error details"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(errorMessage)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(storeURL.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))

                HStack(spacing: 12) {
                    Button(L("Try Again"), action: onRetry)
                        .buttonStyle(.borderedProminent)
                    Button(L("Copy Error Details")) {
                        UIPasteboard.general.string = "\(errorMessage)\n\(storeURL.path)"
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .preferredColorScheme(settings.theme.colorScheme)
    }
}

private extension View {
    /// Mac Catalyst: give the window a sensible floor and opening size.
    ///
    /// A Catalyst window is freely resizable, and this is a CAD app — squeezed
    /// below iPhone width the bottom bars collapse into their stacked compact
    /// layout and the tool palette starts scrolling, which on a desktop reads
    /// as breakage rather than adaptation. The floor is just above the compact
    /// breakpoint so the regular-width layout always holds.
    @ViewBuilder
    func macWindowSizing() -> some View {
        #if targetEnvironment(macCatalyst)
        onAppear {
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      let restrictions = windowScene.sizeRestrictions
                else { continue }
                // Floor only — `maximumSize` is left at its default so the
                // window can still be zoomed to fill a large display.
                restrictions.minimumSize = CGSize(width: 900, height: 620)
            }
        }
        #else
        self
        #endif
    }
}

/// Applies the user's theme preference app-wide; a separate view so the
/// `@Observable` settings read is tracked and re-themes live.
private struct ThemedRoot: View {
    private var settings = AppSettings.shared

    var body: some View {
        ProjectGalleryView()
            .preferredColorScheme(settings.theme.colorScheme)
    }
}

#if DEBUG
/// Wall-clock marks for the document-open path (2026-09-13 iPad report:
/// "any drawing takes a second or two to open"). Prints only; read them
/// over `devicectl device process launch --console`.
enum OpenTiming {
    nonisolated(unsafe) static var t0: CFAbsoluteTime = 0
    /// Quiet unless M3D_OPEN_TIMING is set, so ordinary Debug runs and the
    /// UI suite's logs stay as they were.
    nonisolated static let enabled = ProcessInfo.processInfo.environment["M3D_OPEN_TIMING"] != nil
    static func reset(_ label: String) {
        guard enabled else { return }
        t0 = CFAbsoluteTimeGetCurrent()
        print("[M3D][open]     0.0 ms  \(label)")
    }
    static func mark(_ label: String) {
        guard enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if t0 == 0 { t0 = now }
        print(String(format: "[M3D][open] %7.1f ms  %@", (now - t0) * 1000, label))
    }
}
#endif
