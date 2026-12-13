import SwiftUI

@main struct LectureStreamApp: App {
    @StateObject private var store = Store()
    var body: some Scene {
        WindowGroup { CampusRoot().environmentObject(store).environmentObject(store.downloads).tint(Color(red: 0.13, green: 0.46, blue: 0.94)).modifier(CampusUSBObserver()) }
    }
}
struct RootView: View {
    @EnvironmentObject var store: Store
    @StateObject private var playback = NativePlayback()
    let moodle: MoodleBrowserModel
    var onCampus: () -> Void
    @State private var tab = "Courses"
    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { HomeView() }.tabItem { Label("Home", systemImage: "house.fill") }.tag("Home")
            NavigationStack { CoursesView() }.tabItem { Label("Courses", systemImage: "rectangle.stack.fill") }.tag("Courses")
            NavigationStack { SearchView() }.tabItem { Label("Search", systemImage: "magnifyingglass") }.tag("Search")
            NavigationStack { LibraryView() }.tabItem { Label("Library", systemImage: "bookmark.fill") }.tag("Library")
            NavigationStack { ProfileView() }.tabItem { Label("You", systemImage: "person.crop.circle") }.tag("You")
        }.safeAreaInset(edge: .top, spacing: 0) {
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
        }.task {
            await store.start()
            if store.account == nil && CampusUniversityAccount.shared.remembered { store.showLogin = true }
        }
        .sheet(isPresented: $store.showLogin) { LoginScreen() }
        .fullScreenCover(item: $store.player, onDismiss: { playback.stop() }) { video in
            PlayerScreen(playback: playback, video: video, moodle: moodle)
        }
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
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Unlock your lectures", systemImage: "graduationcap.fill").font(.headline)
            Text("Sign in with your TUM account to see your enrolled courses and restricted recordings.").font(.subheadline).foregroundStyle(.secondary)
            Button { store.showLogin = true } label: { Text("Sign in with TUM").bold().frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
        }.padding(16).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}
struct SemesterMenu: View {
    @EnvironmentObject var store: Store
    var body: some View {
        Menu { ForEach(store.semesters) { term in Button { Task { await store.select(term) } } label: { if term == store.selectedSemester { Label(term.label, systemImage: "checkmark") } else { Text(term.label) } } } } label: {
            HStack(spacing: 4) { Text(store.selectedSemester?.label ?? "Semester").font(.caption.bold()); Image(systemName: "chevron.down").font(.caption2) }
        }.disabled(store.semesters.isEmpty)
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
