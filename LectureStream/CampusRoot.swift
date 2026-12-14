import SwiftUI

/// State that belongs to one window: the open lecture and the sign-in sheet.
/// App-wide data (courses, library, notes, sync) stays in Store and the shared stores.
@MainActor final class CampusWindow: ObservableObject {
    @Published var player: Video?
    @Published var showLogin = false
}

/// What a new window should show. The ID keeps every request distinct, so
/// iPadOS opens another window instead of bringing an existing one forward.
struct CampusWindowRequest: Codable, Hashable {
    var area: String
    var id = UUID()
}

struct CampusRoot: View {
    enum Area: String { case home, live, moodle }
    @State private var area: Area
    @StateObject private var moodle = MoodleBrowserModel()
    @StateObject private var window = CampusWindow()
    @EnvironmentObject private var store: Store
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow

    init(start: Area = .home) { _area = State(initialValue: start) }

    var body: some View {
        content
            .environmentObject(window)
            // Signing out or switching accounts closes this window's lecture.
            .onChange(of: store.account?.id) { _, _ in window.player = nil }
    }

    private func newWindow(_ area: Area) {
        openWindow(id: "campus", value: CampusWindowRequest(area: area.rawValue))
    }

    @ViewBuilder private var content: some View {
        switch area {
        case .home:
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("YOUR UNIVERSITY, IN ONE PLACE").font(.caption2.weight(.heavy)).tracking(1.6).foregroundStyle(.secondary)
                            Text("CampusStream").font(.largeTitle.bold())
                            Text("What do you want to open?").font(.title3).foregroundStyle(.secondary)
                        }
                        CampusUniversityAccountCard()
                        service(title: "TUM Live", detail: "Live lectures, recordings, watch later and offline video", icon: "play.rectangle.fill", color: .blue) { area = .live }
                        service(title: "TUM Moodle", detail: "My courses, slides, exercises and course materials", icon: "books.vertical.fill", color: .orange) { area = .moodle }
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "lock.shield").font(.title2).foregroundStyle(.secondary)
                            Text("Both services use their official university sign-in. Remembered credentials remain in Apple Keychain.").font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("Independent student app · Not an official TUM product").font(.caption2).foregroundStyle(.secondary)
                    }.padding(22).frame(maxWidth: 620)
                }.navigationTitle("Campus").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if supportsMultipleWindows {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button { newWindow(.home) } label: { Label("Campus", systemImage: "square.grid.2x2") }
                                Button { newWindow(.live) } label: { Label("TUM Live", systemImage: "play.rectangle") }
                                Button { newWindow(.moodle) } label: { Label("TUM Moodle", systemImage: "books.vertical") }
                            } label: { Label("New window", systemImage: "plus.square.on.square") }
                        }
                    }
                }
            }
        case .live:
            RootView(moodle: moodle, onCampus: { area = .home })
        case .moodle:
            MoodleScreen(model: moodle, onCampus: { area = .home })
        }
    }

    private func service(title: String, detail: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon).font(.system(size: 30, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 66, height: 66).background(color.gradient, in: RoundedRectangle(cornerRadius: 16))
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.title2.bold()).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain)
    }
}
