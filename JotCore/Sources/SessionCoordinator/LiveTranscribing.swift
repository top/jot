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

import Foundation

/// Recognition that runs while the user is still talking.
///
/// `partials` feed the HUD bubble. `finish` may return the finished dictation —
/// or nil, and then the recording on disk goes through `TranscriptionServicing`
/// as if there had been no live session.
public protocol LiveTranscribing: AnyObject, Sendable {
    /// Called from the audio write queue for every converted buffer.
    /// **Must not block and must not await** — that queue owns the CAF file
    /// handle and the waiter `stop()` parks on.
    nonisolated func enqueue(_ pcm: Data)

    /// The speaker stopped a moment ago, judged against this room's own noise.
    var isPaused: Bool { get }

    /// The recording is over and `frames` were written to disk. nil unless every
    /// one of them was heard here too: the file is the truth.
    func finish(frames: Int64) async throws -> TranscriptionResult?

    /// Tear down without waiting. Idempotent; called from every path that
    /// abandons a session.
    func abort() async

    /// What has been heard so far. Each value replaces the last.
    var partials: AsyncStream<String> { get }
}
