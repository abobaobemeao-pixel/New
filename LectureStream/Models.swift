import Foundation

struct Semester: Codable, Hashable, Identifiable {
    let year: Int
    let teachingTerm: String
    var id: String { "\(year)-\(teachingTerm)" }
    var isWinter: Bool { teachingTerm.uppercased().hasPrefix("W") }
    /// "Winter 2025/26" or "Summer 2025".
    var label: String { isWinter ? "Winter \(year)/" + String(format: "%02d", (year + 1) % 100) : "Summer \(year)" }
    /// Newest first: a winter term starts after the summer term of the same year.
    var order: Int { year * 2 + (isWinter ? 1 : 0) }
    /// Drops impossible or duplicate entries and sorts newest first.
    static func cleaned(_ terms: [Semester], current: Semester) -> [Semester] {
        let latest = Calendar.current.component(.year, from: Date()) + 1
        var seen = Set<Int>()
        return (terms + [current])
            .filter { (2000...latest).contains($0.year) && ["W", "S"].contains($0.teachingTerm.uppercased().prefix(1)) }
            .filter { seen.insert($0.order).inserted }
            .sorted { $0.order > $1.order }
    }
}
/// Enrolled courses of one earlier semester.
struct EarlierSemester: Identifiable {
    let semester: Semester
    let courses: [Course]
    var id: String { semester.id }
}
struct SemestersResponse: Decodable { let current: Semester; let semesters: [Semester]? }
struct Account: Decodable { let id: Int; let name: String?; let lastName: String?; let courses: [Course]?
    var displayName: String { [name, lastName].compactMap { $0 }.joined(separator: " ") }
}
struct AccountResponse: Decodable { let user: Account? }
struct CoursesResponse: Decodable { let courses: [Course]? }
struct CourseResponse: Decodable { let course: Course }
struct LiveCourse: Decodable { let course: Course; let stream: Lecture }
struct LiveCoursesResponse: Decodable { let liveCourses: [LiveCourse]? }
struct Course: Codable, Identifiable, Hashable {
    let id: Int; let name: String; let slug: String
    let semester: Semester?; let streams: [Lecture]?; let lastRecording: Lecture?
    var visibility: String?
    var recordings: [Lecture] {
        var seen = Set<Int>()
        return ((streams ?? []) + [lastRecording].compactMap { $0 }).filter { $0.id > 0 && $0.playable && seen.insert($0.id).inserted }
    }
}
struct Lecture: Codable, Identifiable, Hashable {
    let id: Int; let name: String?
    let start: String?; let end: String?; let duration: Int?
    let liveNow: Bool?; let ended: Bool?; let recording: Bool?
    let playlistUrl: String?; let hlsUrl: String?
    let isPlanned: Bool?; let isComingUp: Bool?
    var title: String { (name?.isEmpty == false ? name : nil) ?? "Lecture \(id)" }
    var playable: Bool { liveNow == true || (isPlanned != true && isComingUp != true && (ended == true || recording == true || !(playlistUrl ?? "").isEmpty || !(hlsUrl ?? "").isEmpty)) }
    var date: Date? {
        guard let start else { return nil }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: start) ?? ISO8601DateFormatter().date(from: start)
    }
    var durationText: String? {
        guard let duration, duration > 0 else { return nil }
        return duration >= 3600 ? String(format: "%d:%02d:%02d", duration/3600, (duration/60)%60, duration%60) : String(format: "%d:%02d", duration/60, duration%60)
    }
}
struct Video: Codable, Identifiable, Hashable {
    let lecture: Lecture; let courseName: String; let courseSlug: String
    var id: Int { lecture.id }
    var localCopy: Video {
        Video(lecture: Lecture(id: lecture.id, name: lecture.name, start: lecture.start, end: lecture.end, duration: lecture.duration, liveNow: lecture.liveNow, ended: lecture.ended, recording: lecture.recording, playlistUrl: nil, hlsUrl: nil, isPlanned: lecture.isPlanned, isComingUp: lecture.isComingUp), courseName: courseName, courseSlug: courseSlug)
    }
    var watchURL: URL { URL(string: "https://tum.live")!.appendingPathComponent("w").appendingPathComponent(courseSlug).appendingPathComponent(String(id)) }
}
struct LibraryData: Codable { var saved: [Video] = []; var history: [Video] = [] }
