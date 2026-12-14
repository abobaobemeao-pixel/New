import SwiftUI

@main struct LectureStreamApp: App {
    @StateObject private var store = Store()
    var body: some Scene {
        // One window group with an optional request: the first window opens on
        // the Campus home; "New window" opens another with Live or Moodle.
        WindowGroup(id: "campus", for: CampusWindowRequest.self) { $request in
            CampusRoot(start: request.flatMap { CampusRoot.Area(rawValue: $0.area) } ?? .home)
                .environmentObject(store).environmentObject(store.downloads)
                .tint(Color(red: 0.13, green: 0.46, blue: 0.94)).modifier(CampusUSBObserver())
        }
    }
}
struct RootView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject private var window: CampusWindow
    @StateObject private var playback = NativePlayback()
    let moodle: MoodleBrowserModel
    var onCampus: () -> Void
    @State private var tab = "Courses"
    @Environment(\.horizontalSizeClass) private var sizeClass
    // On iPad (regular width) iPadOS shows the tabs as a bar at the top of
    // the screen, which covered the custom bar below. There the tabs are
    // already visible, so only a Campus button is added to each tab's own
    // navigation bar. iPhones and narrow Split View windows keep the bar.
    private var compact: Bool { sizeClass != .regular }
    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { HomeView().campusButton(!compact, action: onCampus) }.tabItem { Label("Home", systemImage: "house.fill") }.tag("Home")
            NavigationStack { CoursesView().campusButton(!compact, action: onCampus) }.tabItem { Label("Courses", systemImage: "rectangle.stack.fill") }.tag("Courses")
            NavigationStack { SearchView().campusButton(!compact, action: onCampus) }.tabItem { Label("Search", systemImage: "magnifyingglass") }.tag("Search")
            NavigationStack { LibraryView().campusButton(!compact, action: onCampus) }.tabItem { Label("Library", systemImage: "bookmark.fill") }.tag("Library")
            NavigationStack { ProfileView().campusButton(!compact, action: onCampus) }.tabItem { Label("You", systemImage: "person.crop.circle") }.tag("You")
        }.safeAreaInset(edge: .top, spacing: 0) {
            if compact { navigationBar }
        }.task {
            await store.start()
            if store.account == nil && CampusUniversityAccount.shared.remembered { window.showLogin = true }
        }
        .sheet(isPresented: $window.showLogin) { LoginScreen() }
        .fullScreenCover(item: $window.player, onDismiss: { playback.stop() }) { video in
            PlayerScreen(playback: playback, video: video, moodle: moodle)
        }
    }
    private var navigationBar: some View {
            HStack {
                Button(action: onCampus) { Label("Campus", systemImage: "square.grid.2x2") }
                Spacer()
                Menu {
                    ForEach(["Courses", "Home", "Search", "Library", "You"], id: \.self) { name in
                        Button { tab = name } label: {
                            if tab == name { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                } label: { Label(tab, systemImage: "chevron.down").font(.subheadline.bold()) }
                Text("TUM Live").font(.subheadline.bold())
            }.padding(.horizontal).padding(.vertical, 8).background(.bar)
    }
}
private struct CampusButtonToolbar: ViewModifier {
    let shown: Bool
    let action: () -> Void
    // Always the same view structure, so resizing a Split View window does
    // not reset the tab's state; only the button inside appears or disappears.
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if shown {
                    Button(action: action) { Label("Campus", systemImage: "square.grid.2x2").labelStyle(.titleAndIcon) }
                }
            }
        }
    }
}
extension View {
    /// Adds a Campus button to the navigation bar of a TUM Live tab.
    func campusButton(_ shown: Bool, action: @escaping () -> Void) -> some View {
        modifier(CampusButtonToolbar(shown: shown, action: action))
    }
}
struct HomeView: View {
    @EnvironmentObject var store: Store
    @State private var filter = "All"
    var filtered: [Video] { store.videos.filter { v in filter == "All" || (filter == "Live" && v.lecture.liveNow == true) || (filter == "My courses" && store.enrolled.contains { $0.slug == v.courseSlug }) || (filter == "Recordings" && v.lecture.liveNow != true) } }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("YOUR CAMPUS, ON DEMAND").font(.caption2.weight(.heavy)).tracking(1.7).foregroundStyle(.tint)
                    Text("Learn at your pace.").font(.largeTitle.bold())
                    Text("Lectures, live streams and recordings.").foregroundStyle(.secondary)
                }.padding(.horizontal)
                if store.account == nil { SignInCard().padding(.horizontal) }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { ForEach(["All", "My courses", "Live", "Recordings"], id: \.self) { item in
                        Button { filter = item } label: { Text(item).font(.subheadline.bold()).padding(.horizontal, 15).padding(.vertical, 9).background(filter == item ? Color.accentColor : Color(uiColor: .secondarySystemBackground), in: Capsule()).foregroundStyle(filter == item ? Color.white : Color.primary) }.buttonStyle(.plain)
                    } }.padding(.horizontal)
                }
                if let error = store.error { ErrorBanner(message: error).padding(.horizontal) }
                if store.loading && store.courses.isEmpty { ProgressView("Loading lectures…").frame(maxWidth: .infinity).padding() }
                else if filter == "My courses" {
                    if store.enrolled.isEmpty {
                        EmptyPanel(icon: "books.vertical", title: "No enrolled courses", detail: "Sign in or select another semester.")
                    }
                    ForEach(store.enrolled) { course in
                        CourseLink(course: course)
                            .padding(12)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal)
                    }
                }
                else if filtered.isEmpty { EmptyPanel(icon: "play.rectangle", title: "No lectures here yet", detail: "Choose another semester, open Courses, or sign in to see enrolled lectures.") }
                else { ForEach(filtered) { VideoCard(video: $0) } }
            }.padding(.vertical)
        }.navigationTitle("LectureStream").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { SemesterMenu() } }
            .refreshable { await store.refresh() }
    }
}
struct SignInCard: View {
    @EnvironmentObject private var window: CampusWindow
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Unlock your lectures", systemImage: "graduationcap.fill").font(.headline)
            Text("Sign in with your TUM account to see your enrolled courses and restricted recordings.").font(.subheadline).foregroundStyle(.secondary)
            Button { window.showLogin = true } label: { Text("Sign in with TUM").bold().frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
        }.padding(16).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}
struct SemesterMenu: View {
    @EnvironmentObject var store: Store
    var body: some View {
        Menu {
            Section("Semester") {
                ForEach(store.semesters) { term in
                    Button { Task { await store.select(term) } } label: {
                        if term == store.selectedSemester { Label(term.label, systemImage: "checkmark") }
                        else if term == store.currentSemester { Label(term.label + " (current)", systemImage: "calendar") }
                        else { Text(term.label) }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "calendar").font(.caption)
                Text(store.selectedSemester?.label ?? "Semester").font(.caption.bold())
                Image(systemName: "chevron.down").font(.caption2)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(store.selectedSemester != nil && store.selectedSemester != store.currentSemester ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
        }.disabled(store.semesters.isEmpty).accessibilityLabel("Semester")
    }
}
struct VideoCard: View {
    let video: Video
    var body: some View {
        VideoRow(video: video)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
    }
}
struct ErrorBanner: View {
    @EnvironmentObject var store: Store
    let message: String
    var body: some View { VStack(alignment: .leading, spacing: 8) { Label(message, systemImage: "exclamationmark.triangle").font(.footnote); Button("Retry") { Task { await store.refresh() } }.font(.footnote.bold()) }.padding().frame(maxWidth: .infinity, alignment: .leading).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12)) }
}
struct EmptyPanel: View {
    let icon: String; let title: String; let detail: String
    var body: some View { VStack(spacing: 12) { Image(systemName: icon).font(.system(size: 36)).foregroundStyle(.secondary); Text(title).font(.headline); Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center) }.padding(28).frame(maxWidth: .infinity) }
}
