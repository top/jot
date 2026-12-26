// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import XCTest
@testable import JotCore

final class HistoryStoreTests: XCTestCase {
    private var root: URL!
    private var store: HistoryStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("recordings", isDirectory: true),
            withIntermediateDirectories: true
        )
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSession(status: SessionMeta.Status, transcript: String?, onDisk: Bool) throws -> SessionMeta {
        var meta = SessionMeta(id: UUID(), startedAt: Date(), status: status)
        meta.rawTranscript = transcript
        let folder = root
            .appendingPathComponent("recordings", isDirectory: true)
            .appendingPathComponent(meta.id.uuidString, isDirectory: true)
        if onDisk {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            meta.write(to: folder)
        }
        store.upsert(meta: meta, folder: folder)
        return meta
    }

    /// Rows whose folders vanished must be pruned even when the visibility
    /// filter hides them (silent / short-cancelled) — otherwise they linger as
    /// invisible ghosts forever and the DB stops mirroring the disk.
    func testReindexPrunesInvisibleOrphans() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        _ = try makeSession(status: .silent, transcript: nil, onDisk: false)
        _ = try makeSession(status: .cancelled, transcript: nil, onDisk: false)
        let keptVisible = try makeSession(status: .inserted, transcript: "hello there", onDisk: true)
        let keptInvisible = try makeSession(status: .silent, transcript: nil, onDisk: true)

        store.reindex(recordingsRoot: recordings)

        let remaining = Set(store.allIDsForTesting())
        XCTAssertEqual(remaining, [keptVisible.id.uuidString, keptInvisible.id.uuidString])
    }

    func testReindexKeepsRowsWithFolders() throws {
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        let kept = try makeSession(status: .inserted, transcript: "still here", onDisk: true)
        store.reindex(recordingsRoot: recordings)
        XCTAssertEqual(store.allIDsForTesting(), [kept.id.uuidString])
    }

    func testWordCountHandlesChinese() {
        XCTAssertEqual("Let's meet at 3.".wordCount, 4)
        XCTAssertGreaterThan("我们明天下午开会讨论方案".wordCount, 3)
    }
}

@MainActor
final class RetryQueueTests: XCTestCase {
    private struct Service: TranscriptionServicing {
        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            if durationSeconds == 99 { throw TranscriptionError.network("http_500") }
            return TranscriptionResult(rawTranscript: "ok", cleanedTranscript: "ok", modelID: "t")
        }
    }

    private var root: URL!
    private var store: HistoryStore!
    private var queue: RetryQueue!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RetryQueueTests-\(UUID().uuidString)", isDirectory: true)
        store = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
        queue = RetryQueue(store: store, transcription: Service())
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func addSession(_ status: SessionMeta.Status, at seconds: Double, duration: Double) throws -> URL {
        var meta = SessionMeta(id: UUID(), startedAt: Date(timeIntervalSince1970: seconds), status: status)
        meta.audioDurationSeconds = duration
        let folder = root.appendingPathComponent(meta.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        meta.write(to: folder)
        try Data([1]).write(to: FileLayout.audioCAF(in: folder))
        store.upsert(meta: meta, folder: folder)
        return folder
    }

    func testRowTheServerRejectsDoesNotBlockTheRest() async throws {
        let bad = try addSession(.queuedForRetry, at: 1, duration: 99)
        let good = try addSession(.queuedForRetry, at: 2, duration: 5)
        await queue.drain()
        XCTAssertEqual(store.retryableRecords().count, 2, "service may be down: keep the queue as it is")
        await queue.drain(serviceIsUp: true)
        XCTAssertEqual(SessionMeta.read(from: bad)?.status, .failed)
        XCTAssertEqual(SessionMeta.read(from: good)?.status, .recovered)
    }

    func testInterruptedSessionIsRecoveredButALiveOneIsLeftAlone() async throws {
        let crashed = try addSession(.recording, at: 1, duration: 5)
        let live = try addSession(.recording, at: 100, duration: 5)
        queue.requeueInterrupted(before: Date(timeIntervalSince1970: 50))
        await queue.drain()
        XCTAssertEqual(SessionMeta.read(from: crashed)?.status, .recovered)
        XCTAssertEqual(SessionMeta.read(from: live)?.status, .recording)
    }
}
