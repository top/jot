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

import SwiftUI

/// M3 motion tokens mapped to SwiftUI springs (response ≈ 2π/√stiffness,
/// dampingFraction = M3 damping ratio). Contract: docs/design/experience.md §0.
///
/// Hard rules:
///  - SPATIAL springs move/resize/morph things (overshoot allowed).
///  - EFFECTS springs (damping 1.0) fade/recolor things — NEVER bounce opacity or color.
///  - Expressive springs are reserved for hero moments: pill appear, lock, success,
///    onboarding celebration.
enum JotMotion {
    // Standard spatial (damping 0.9 / stiffness 1400·700·300)
    static let defaultSpatial = Animation.spring(response: 0.24, dampingFraction: 0.9)

    // Effects (damping 1.0 / stiffness 3800·1600·800) — fades & color, no bounce
    static let defaultEffects = Animation.spring(response: 0.16, dampingFraction: 1.0)

    // M3 Expressive spatial (visible overshoot; hero moments only)
    static let expressiveFastSpatial = Animation.spring(response: 0.22, dampingFraction: 0.6)
    static let expressiveDefaultSpatial = Animation.spring(response: 0.32, dampingFraction: 0.8)
}
