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

/// The coordinator's view of a live preview.
///
/// Display only, by contract: nothing here can reach the cursor, History or
/// `rawTranscript`. The final text always comes from the whole recording via
/// `TranscriptionServicing` — text transcribed from pause-cut pieces breaks
/// sentences wherever the speaker paused, so it is never trusted as the result.
public protocol LiveTranscribing: AnyObject, Sendable {
    /// Called from the audio write queue for every converted buffer.
    /// **Must not block and must not await** — that queue owns the CAF file
    /// handle and the waiter `stop()` parks on.
    nonisolated func enqueue(_ pcm: Data)

    /// Tear down without waiting. Idempotent; called from every path that
    /// abandons a session, and at key-up.
    func abort() async

    /// Speculative text, for display only. Each value replaces the last.
    var partials: AsyncStream<String> { get }
}
