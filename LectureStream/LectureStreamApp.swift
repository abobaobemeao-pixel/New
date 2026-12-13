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
    var body: some View {
        TabView {
            NavigationStack { HomeView() }.tabItem { Label("Home", systemImage: "house.fill") }
            NavigationStack { CoursesView() }.tabItem { Label("Courses", systemImage: "rectangle.stack.fill") }
            NavigationStack { SearchView() }.tabItem { Label("Search", systemImage: "magnifyingglass") }
            NavigationStack { LibraryView() }.tabItem { Label("Library", systemImage: "bookmark.fill") }
            NavigationStack { ProfileView() }.tabItem { Label("You", systemImage: "person.crop.circle") }
        }.safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Button(action: onCampus) { Label("Campus", systemImage: "square.grid.2x2") }
                Spacer()
                Text("TUM Live").font(.subheadline.bold())
            }.padding(.horizontal).padding(.vertical, 8).background(.bar)
        }.task { await store.start() }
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
    @EnvironmentObject var store: Store
    let video: Video
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { store.open(video) } label: {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack(alignment: .bottomTrailing) {
                        RoundedRectangle(cornerRadius: 16).fill(LinearGradient(colors: [Color(red: 0.08, green: 0.19, blue: 0.38), Color(red: 0.12, green: 0.38, blue: 0.62)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        VStack(alignment: .leading, spacing: 8) {
                            Text("LECTURESTREAM").font(.system(size: 10, weight: .heavy, design: .monospaced)).tracking(2).foregroundStyle(.white.opacity(0.7))
                            Text(video.courseName).font(.title2.bold()).lineLimit(3).foregroundStyle(.white)
                            Spacer(minLength: 3)
                            Image(systemName: "play.circle.fill").font(.system(size: 35)).foregroundStyle(.white)
                        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        if video.lecture.liveNow == true { Text("● LIVE").font(.caption2.bold()).padding(7).background(.red, in: RoundedRectangle(cornerRadius: 5)).foregroundStyle(.white).padding(12) }
                        else if let duration = video.lecture.durationText { Text(duration).font(.caption.bold().monospacedDigit()).padding(6).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5)).foregroundStyle(.white).padding(12) }
                    }.aspectRatio(16/9, contentMode: .fit)
                    Text(video.lecture.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                    Text(video.courseName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
            HStack {
                if let date = video.lecture.date { Text(date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button { store.toggle(video) } label: { Image(systemName: store.isSaved(video) ? "bookmark.fill" : "bookmark").font(.subheadline).frame(width: 44, height: 36) }.accessibilityLabel(store.isSaved(video) ? "Remove saved lecture" : "Save lecture")
            }
        }.padding(.horizontal)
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
