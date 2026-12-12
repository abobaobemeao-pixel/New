import Foundation
import WebKit

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
enum APIError: LocalizedError {
    case status(Int), invalidResponse
    var errorDescription: String? {
        switch self { case .status(let n): return n == 401 || n == 403 ? "Your TUM session may have expired. Please sign in again." : "TUM Live returned HTTP \(n)."; case .invalidResponse: return "TUM Live returned an unexpected response." }
    }
}
@MainActor final class TUMAPI {
    static let base = URL(string: "https://tum.live")!
    static let dataStore = WKWebsiteDataStore.default()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 25
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var components = URLComponents(url: Self.base.appendingPathComponent("api/v2/" + path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        let url = components.url!
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let cookies = await Self.dataStore.httpCookieStore.allCookies()
        let eligible = cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let host = url.host ?? ""
            let pathMatches = url.path == cookie.path || (url.path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || url.path.dropFirst(cookie.path.count).first == "/"))
            return (domain == host || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) && pathMatches && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
        for (key, value) in HTTPCookie.requestHeaderFields(with: eligible) { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw APIError.status(http.statusCode) }
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { result, pair in if let key = pair.key as? String, let value = pair.value as? String { result[key] = value } }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "tum.live" {
            await Self.dataStore.httpCookieStore.setCookie(cookie)
        }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }
    func account() async throws -> Account? { let r: AccountResponse = try await get("users/me"); return r.user.flatMap { $0.id > 0 ? $0 : nil } }
    func semesters() async throws -> SemestersResponse { try await get("semesters") }
    func live() async throws -> [LiveCourse] { let response: LiveCoursesResponse = try await get("courses/live"); return response.liveCourses ?? [] }
    func courses(_ semester: Semester, enrolled: Bool) async throws -> [Course] {
        let r: CoursesResponse = try await get(enrolled ? "courses/enrolled" : "courses", query: query(semester)); return r.courses ?? []
    }
    func details(_ course: Course, fallback: Semester) async throws -> Course {
        let r: CourseResponse = try await get("courses/" + course.slug, query: query(course.semester ?? fallback)); return r.course
    }
    private func query(_ semester: Semester) -> [URLQueryItem] { [.init(name: "year", value: String(semester.year)), .init(name: "term", value: semester.teachingTerm)] }
    func clearSession() async { await Self.dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) }
}
