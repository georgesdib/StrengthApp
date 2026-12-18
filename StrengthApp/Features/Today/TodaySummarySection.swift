import SwiftUI
import StrengthCore
import StrengthIntelligence

/// The prose block at the top of Today: one factual passage and one encouragement, from the model
/// the athlete configured for chat.
struct TodaySummarySection: View {
    @ObservedObject var model: AppModel
    @StateObject private var summary: TodaySummaryModel

    init(model: AppModel) {
        self.model = model
        _summary = StateObject(wrappedValue: model.makeTodaySummaryModel())
    }

    var body: some View {
        Section {
            longevityBlock
            content
            footer
        } header: {
            Label("Today at a glance", systemImage: "sparkles")
        }
        // The facts have their own lifetime: tying them to the summary's fingerprint cancelled the
        // request whenever that fingerprint changed, and the cancellation surfaced as "cancelled".
        .task { await model.loadLongevity() }
        .task(id: model.todaySummaryFingerprint) {
            await summary.loadIfNeeded(fingerprint: model.todaySummaryFingerprint)
        }
    }

    /// The deterministic half: the numbers, and the sentence that needs no model.
    @ViewBuilder
    private var longevityBlock: some View {
        if let longevity = model.longevity {
            VStack(alignment: .leading, spacing: 4) {
                Text(longevity.headline)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(longevity.vo2maxLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("today-longevity-card")
        } else if let error = model.longevityError {
            Text("Cardio and fitness: \(error)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("today-longevity-error")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch summary.phase {
        case .idle, .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("Writing today's summary…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .ready(let value):
            VStack(alignment: .leading, spacing: 8) {
                Text("Where you stand")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value.overview)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                Text("Nudge")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value.encouragement)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                ModelEstimateBlock(value.estimates)
            }
            .textSelection(.enabled)
            .accessibilityIdentifier("today-summary-card")
        case .unavailable(let reason), .failed(let reason):
            if let cue = model.today?.coaching {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Nudge")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(cue.title)
                        .font(.subheadline.weight(.semibold))
                    Text(cue.body)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .textSelection(.enabled)
                .accessibilityIdentifier("today-summary-cue")
            } else {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text(sourceText)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                Task { await summary.refresh(fingerprint: model.todaySummaryFingerprint) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("today-summary-refresh")
        }
    }

    private var sourceText: String {
        if summary.sendsFactsOffDevice {
            return "\(summary.modelLabel) · your facts are sent to \(summary.modelLabel)"
        }
        return model.today?.coaching == nil
            ? "\(summary.modelLabel) · nothing leaves this iPhone"
            : "\(summary.modelLabel) · cue from your server"
    }
}
