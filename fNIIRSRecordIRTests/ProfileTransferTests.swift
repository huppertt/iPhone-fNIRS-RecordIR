import XCTest
import ZIPFoundation
@testable import fNIIRSRecordIR

@MainActor
final class ProfileTransferTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TransferTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func record(profile: UUID, path: String? = nil) -> RecordingSession {
        RecordingSession(
            profileID: profile, device: .museFNIRSEEG, startedAt: .now, durationSeconds: 120,
            qualityPassed: false, qualityWarning: "Test quality warning", recordingKind: .quick,
            nirsFilePath: path, eegFilePath: path, summaryMetricsJSON: "{\"test\":1}",
            summaryError: "Test analysis error", cognitiveTaskJSON: "{\"accuracy\":80}",
            nBackTaskJSON: "{\"accuracy\":90}", memoryTaskJSON: "{\"accuracy\":70}",
            trailMakingTaskJSON: "{\"time\":15}", taskGLMAnalysisJSON: "{\"test\":2}", taskGLMAnalysisError: "Test GLM error"
        )
    }

    func testZIPIncludesOnlySelectedProfileAndPreservesAllResults() throws {
        let root = try temporaryDirectory()
        let documents = root.appendingPathComponent("Documents")
        let profile = ParticipantProfile(name: "Synthetic Transfer")
        let foreign = ParticipantProfile(name: "Must not export")
        let folder = documents.appendingPathComponent("fNIIRSRecordings/\(profile.id.uuidString)")
        let raw = folder.appendingPathComponent("session/recording/session.json")
        try FileManager.default.createDirectory(at: raw.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("{\"raw\":\"synthetic-only\"}".utf8)
        try bytes.write(to: raw)
        let foreignFile = documents.appendingPathComponent("fNIIRSRecordings/\(foreign.id.uuidString)/secret.json")
        try FileManager.default.createDirectory(at: foreignFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("PRIVATE_OTHER_PROFILE".utf8).write(to: foreignFile)
        // Old sandbox prefixes are rebased onto the current profile folder.
        let storedPath = "/old/sandbox/Documents/fNIIRSRecordings/\(profile.id.uuidString)/session/recording/session.json"
        let snapshot = try ProfileDataSnapshot(
            profile: profile,
            sessions: [ParticipantSession(profileID: profile.id), ParticipantSession(profileID: foreign.id)],
            recordings: [record(profile: profile.id, path: storedPath), record(profile: foreign.id)]
        )
        XCTAssertEqual(snapshot.recordings.count, 1)
        XCTAssertEqual(snapshot.sessions.count, 1)
        let package = try ProfileDataPackage.build(snapshot: snapshot, documents: documents, temporaryRoot: root)
        defer { try? package.remove() }
        let archive = try Archive(url: package.zipURL, accessMode: .read)
        let paths = archive.map(\.path)
        XCTAssertTrue(paths.contains("ProfileData/data/session/recording/session.json"), paths.joined(separator: "\n"))
        XCTAssertEqual(paths.filter { $0.hasSuffix("session.json") }.count, 1)
        XCTAssertFalse(paths.contains { $0.contains(foreign.id.uuidString) || $0.contains("secret") })
        let extraction = root.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: true)
        try FileManager.default.unzipItem(at: package.zipURL, to: extraction)
        let exported = extraction.appendingPathComponent("ProfileData")
        XCTAssertEqual(try Data(contentsOf: exported.appendingPathComponent("data/session/recording/session.json")), bytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ProfileDataSnapshot.self, from: Data(contentsOf: exported.appendingPathComponent("profile.json")))
        let saved = try XCTUnwrap(decoded.recordings.first)
        XCTAssertEqual(decoded.profileID, profile.id)
        XCTAssertEqual(saved.nirsFile, saved.eegFile)
        XCTAssertEqual(saved.cognitiveTaskJSON, "{\"accuracy\":80}")
        XCTAssertEqual(saved.nBackTaskJSON, "{\"accuracy\":90}")
        XCTAssertEqual(saved.memoryTaskJSON, "{\"accuracy\":70}")
        XCTAssertEqual(saved.trailMakingTaskJSON, "{\"time\":15}")
        XCTAssertEqual(saved.summaryMetricsJSON, "{\"test\":1}")
        XCTAssertEqual(saved.summaryError, "Test analysis error")
        XCTAssertEqual(saved.taskGLMAnalysisJSON, "{\"test\":2}")
        XCTAssertEqual(saved.taskGLMAnalysisError, "Test GLM error")
        XCTAssertTrue(package.missingFiles.isEmpty, package.missingFiles.joined(separator: "\n"))
        XCTAssertEqual(try Data(contentsOf: raw), bytes)
    }

    func testMissingRawFilesAreExplicitAndDeviceFreeResultsStillExport() throws {
        let root = try temporaryDirectory()
        let profile = ParticipantProfile(name: "Synthetic Missing File")
        let path = "/Documents/fNIIRSRecordings/\(profile.id.uuidString)/missing.json"
        let snapshot = try ProfileDataSnapshot(profile: profile, sessions: [], recordings: [record(profile: profile.id, path: path)])
        let package = try ProfileDataPackage.build(snapshot: snapshot, documents: root, temporaryRoot: root)
        defer { try? package.remove() }
        XCTAssertEqual(package.missingFiles, ["missing.json"])
        let archive = try Archive(url: package.zipURL, accessMode: .read)
        let entry = try XCTUnwrap(archive["ProfileData/manifest.json"])
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        let manifest = try JSONDecoder().decode(ProfileDataPackage.Manifest.self, from: data)
        XCTAssertEqual(manifest.missingReferencedFiles, ["missing.json"])
        XCTAssertTrue(manifest.files.isEmpty)
    }

    func testRejectsForeignReferencesAndSymbolicLinksWithoutLeavingPackages() throws {
        let root = try temporaryDirectory()
        let profile = ParticipantProfile(name: "Synthetic Link Test")
        XCTAssertThrowsError(try ProfileDataSnapshot(
            profile: profile, sessions: [],
            recordings: [record(profile: profile.id, path: "/Documents/fNIIRSRecordings/\(UUID().uuidString)/file.json")]
        ))
        let folder = root.appendingPathComponent("fNIIRSRecordings/\(profile.id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside.json")
        try Data("do not export".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.json"), withDestinationURL: outside)
        let snapshot = try ProfileDataSnapshot(profile: profile, sessions: [], recordings: [])
        XCTAssertThrowsError(try ProfileDataPackage.build(snapshot: snapshot, documents: root, temporaryRoot: root))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("fNIIRSRecordIR-Transfer") })
    }

    func testRequestParserHandlesSplitBodiesAndRejectsUnsafeRequests() throws {
        let code = String(repeating: "a", count: 32)
        let header = "POST /download HTTP/1.1\r\nHost: 192.168.1.2:8080\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 37\r\n\r\n"
        XCTAssertNil(try LocalTransferRequest.parse(Data((header + "code=aa").utf8)))
        let request = try XCTUnwrap(LocalTransferRequest.parse(Data((header + "code=" + code).utf8)))
        XCTAssertTrue(request.authorized(code: code, host: "192.168.1.2:8080"))
        XCTAssertFalse(request.authorized(code: String(repeating: "b", count: 32), host: "192.168.1.2:8080"))
        XCTAssertFalse(request.authorized(code: code, host: "foreign.example"))
        for unsafe in [
            "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
            "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n",
            "POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
            "GET / HTTP/1.1\r\n\r\nunexpected",
            String(repeating: "x", count: 8_449)
        ] {
            XCTAssertThrowsError(try LocalTransferRequest.parse(Data(unsafe.utf8)))
        }
        let crossOrigin = header.replacingOccurrences(of: "Content-Length", with: "Origin: http://evil.example\r\nContent-Length")
        let denied = try XCTUnwrap(LocalTransferRequest.parse(Data((crossOrigin + "code=" + code).utf8)))
        XCTAssertFalse(denied.authorized(code: code, host: "192.168.1.2:8080"))
    }

    func testRealHTTPPageAuthenticationZIPDownloadAndShutdown() async throws {
        let transfer = LocalProfileTransfer()
        defer { transfer.stop() }
        for _ in 0..<50 {
            if transfer.wifiAvailable { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard transfer.wifiAvailable else { throw XCTSkip("A local IPv4 Wi-Fi connection is required for the real server test.") }
        let profile = ParticipantProfile(name: "Synthetic HTTP Test")
        transfer.start(snapshot: try ProfileDataSnapshot(profile: profile, sessions: [], recordings: [record(profile: profile.id)]))
        for _ in 0..<200 {
            if transfer.running || transfer.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let address = try XCTUnwrap(transfer.address, transfer.errorMessage ?? transfer.status)
        XCTAssertEqual(transfer.accessCode.count, 8)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.connectionProxyDictionary = [:]
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        let pageURL = try XCTUnwrap(URL(string: address + "/"))
        let (page, response) = try await client.data(from: pageURL)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("Download Data ZIP"))
        XCTAssertFalse(String(decoding: page, as: UTF8.self).contains(profile.name))
        var request = URLRequest(url: try XCTUnwrap(URL(string: address + "/download")))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("code=wrong".utf8)
        let (_, denied) = try await client.data(for: request)
        XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 403)
        request.httpBody = Data("code=\(transfer.accessCode)".utf8)
        let (zip, allowed) = try await client.data(for: request)
        XCTAssertEqual((allowed as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((allowed as? HTTPURLResponse)?.mimeType, "application/zip")
        XCTAssertEqual(zip.prefix(2), Data([0x50, 0x4b]))
        let directory = try temporaryDirectory()
        let downloaded = directory.appendingPathComponent("download.zip")
        try zip.write(to: downloaded)
        let archive = try Archive(url: downloaded, accessMode: .read)
        XCTAssertNotNil(archive["ProfileData/profile.json"])
        XCTAssertNotNil(archive["ProfileData/manifest.json"])
        transfer.stop()
        XCTAssertNil(transfer.address)
        XCTAssertTrue(transfer.accessCode.isEmpty)
        do {
            _ = try await client.data(from: pageURL)
            XCTFail("The listener must stop accepting downloads after End Transfer.")
        } catch { /* A closed listener is expected. */ }
    }

    func testTooManyInvalidRequestsEndTransfer() async throws {
        let transfer = LocalProfileTransfer()
        defer { transfer.stop() }
        for _ in 0..<50 {
            if transfer.wifiAvailable { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard transfer.wifiAvailable else { throw XCTSkip("Local Wi-Fi required.") }
        let profile = ParticipantProfile(name: "Synthetic Rate Limit")
        transfer.start(snapshot: try ProfileDataSnapshot(profile: profile, sessions: [], recordings: []))
        for _ in 0..<200 {
            if transfer.running || transfer.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let address = try XCTUnwrap(transfer.address, transfer.errorMessage ?? transfer.status)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        for index in 0..<10 {
            do {
                _ = try await client.data(from: try XCTUnwrap(URL(string: address + "/not-a-route")))
            } catch {
                if index < 9 { throw error }
            }
        }
        XCTAssertFalse(transfer.running)
        XCTAssertTrue(transfer.status.contains("too many"))
        XCTAssertTrue(transfer.accessCode.isEmpty)
    }
}
