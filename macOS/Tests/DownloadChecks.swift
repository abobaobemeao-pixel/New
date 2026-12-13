// Standalone macOS regression checks. Compile only with Models.swift and Downloads.swift.
// From the project folder run
// xcrun swiftc -swift-version 5 Sources/{Models,Downloads}.swift Tests/DownloadChecks.swift -o /tmp/CampusStreamChecks && /tmp/CampusStreamChecks
import Foundation
import WebKit
import AVFoundation
import SwiftUI

enum APIError: LocalizedError { case refused }
@MainActor final class Store: ObservableObject { let api = TUMAPI() }
@MainActor final class TUMAPI {
    static let base = URL(string: "https://example.invalid")!
    static let dataStore = WKWebsiteDataStore.nonPersistent()
    var calls = 0
    func get<T: Decodable>(_ path: String) async throws -> T {
        calls += 1
        guard calls == 1 else { throw APIError.refused }
        let json = #"{"course":{"downloadsEnabled":true},"stream":{"id":17,"downloads":[{"friendlyName":"MP4","downloadURL":"/video.mp4"}],"playlistUrlPres":"/v/quality/index.m3u8?quality=hd&signature=quality%2B1"}}"#
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
}

@main struct DownloadChecks {
    @MainActor static func main() async throws {
        let api = TUMAPI()
        let store = DownloadStore()
        let json = #"{"lecture":{"id":17},"courseName":"Test","courseSlug":"test"}"#
        let video = try JSONDecoder().decode(Video.self, from: Data(json.utf8))
        let choices = try await store.options(for: video, api: api)
        precondition(choices.count == 2 && choices.first?.downloadUrl == "/video.mp4")
        precondition(choices.last?.downloadUrl == "https://example.invalid/v/index.m3u8?quality=hd&signature=quality%2B1")
        // Simulate a refused permission refresh before transfer.
        let invalid = DownloadOption(friendlyName: "Test", downloadUrl: "http://example.invalid")
        store.begin(video: video, choice: invalid, api: api)
        precondition(store.activeVideo?.id == video.id)
        try await waitForStop(store)
        precondition(api.calls == 2 && store.failedVideo?.id == video.id && store.errorMessage != nil)
        store.retry(api: api)
        precondition(store.activeVideo != nil && store.failedVideo == nil)
        try await waitForStop(store)
        precondition(api.calls == 3 && store.failedVideo?.id == video.id)
        store.retry(api: api)
        store.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(store.activeVideo == nil && store.failedVideo == nil && store.errorMessage == nil)
        if CommandLine.arguments.count == 3 {
            let helper = URL(fileURLWithPath: CommandLine.arguments[1])
            let input = URL(fileURLWithPath: CommandLine.arguments[2])
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            for inputs in [[input], [input, input]] {
                try await DownloadStore.remux(inputs: inputs, destination: output, helper: helper)
                let asset = AVURLAsset(url: output)
                let playable = try await asset.load(.isPlayable)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration)
                precondition(playable && videoTracks.count == 1 && audioTracks.count == 1)
                precondition(abs(duration.seconds - 2) < 0.2)
                try FileManager.default.removeItem(at: output)
            }
            print("Joined HLS segments → playable MP4 with video and audio passed")
        }
        print("Download checks passed")
    }

    @MainActor static func waitForStop(_ store: DownloadStore) async throws {
        for _ in 0..<200 {
            if store.activeVideo == nil { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        fatalError("Transfer did not stop")
    }
}

