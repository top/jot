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

/// The single source of truth for every network deadline in the app.
/// (Critic reconciliation #9 — no other file may define timeout constants.)
public enum TimeoutPolicy {
    /// When the HUD flips to the "Still working…" slow state.
    public static let slowStateUI: TimeInterval = 3

    /// The optional polish pass; past this the raw transcript is used.
    public static let cleanup: TimeInterval = 60

    /// The polish must show signs of life, or the raw transcript is used: this
    /// long for the first byte, then this long between any two lines. A model
    /// server that is still loading would otherwise hold the words for `cleanup`.
    public static let cleanupFirstByte: TimeInterval = 10
    public static let cleanupStall: TimeInterval = 5

    /// Loading a local model can take minutes; nobody is waiting on this one.
    public static let warmUp: TimeInterval = 180

    /// Overall per-request deadline. Scales gently with audio length:
    /// 5s clip → 31s; 10min clip → 2.5min. Never the unbounded 2×duration formula.
    public static func overallDeadline(audioDuration: TimeInterval) -> TimeInterval {
        30 + audioDuration / 4
    }
}
