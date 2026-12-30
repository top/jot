import JotCore
import SwiftUI

/// The landing page's "You said" chip, floating above the pill: the live words
/// while speaking, the edit being made after key-up, then what Jot writes.
struct TranscriptBubble: View {
    @ObservedObject var model: PillModel

    static let font = GTFont.sansCode(12, weight: 400).italic()
    static let maxWidth: CGFloat = 560

    private var visible: Bool {
        switch model.state {
        case .listening, .processing, .success:
            return !model.partial.isEmpty || !model.corrected.isEmpty
        default:
            return false
        }
    }

    var body: some View {
        // Caps the bubble; inside it everything hugs its text.
        ZStack {
            if visible {
                // Keyed on the final text so each dictation replays its beats.
                BubbleContent(partial: model.partial, corrected: model.corrected, correction: model.correction)
                    .id(model.corrected)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
            }
        }
        .frame(maxWidth: Self.maxWidth)
        .animation(JotMotion.defaultSpatial, value: visible)
        .accessibilityHidden(true) // a moving guess; the pill announces the outcome
    }
}

private struct BubbleContent: View {
    let partial: String
    let corrected: String
    let correction: [TranscriptDiff.Segment]

    @State private var writes = false

    var body: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            Text(writes ? "JOT WRITES" : "YOU SAID")
                .font(GTFont.sansCode(9, weight: 500))
                .tracking(0.8)
                .foregroundStyle(JotUI.Colors.outline)
                .fixedSize()
            text
        }
        .padding(.horizontal, JotUI.Spacing.s)
        .frame(height: 28)
        .clipShape(Capsule())
        .gtGlassCapsule()
        .animation(JotMotion.defaultSpatial, value: writes)
        .onAppear {
            guard !corrected.isEmpty else { return }
            // With an edit to show, let it play out before the answer replaces it.
            let delay = correction.isEmpty ? 0 : CorrectionView.total + 0.15
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { writes = true }
        }
    }

    @ViewBuilder
    private var text: some View {
        if writes {
            line(corrected)
                .foregroundStyle(JotUI.Colors.onSurface)
                .geminiSweep(trigger: corrected)
                .transition(.opacity)
        } else if !correction.isEmpty {
            CorrectionView(segments: correction)
        } else {
            line("“\(partial)”")
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .animation(nil, value: partial) // updates per segment; don't jitter
        }
    }

    private func line(_ string: String) -> some View {
        // One line shows ~70 characters; laying out an hour of text to clip it is waste.
        Text(string.count > 200 ? "…" + string.suffix(200) : string)
            .font(TranscriptBubble.font)
            .lineLimit(1)
            .truncationMode(.head) // the newest words matter most
    }
}
