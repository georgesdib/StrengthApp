import SwiftUI
import StrengthCore

/// The labelled estimates block: "Model estimates — not used for your plan".
///
/// The authoritative value is shown first when the server paired one; the estimate sits beside it
/// and never replaces it. The block hides itself when there is nothing to show or when the athlete
/// switched estimates off in Settings.
public struct ModelEstimateBlock: View {
    private let estimates: [ModelEstimate]
    @AppStorage(ModelEstimate.toggleKey) private var enabled = true

    public init(_ estimates: [ModelEstimate]) {
        self.estimates = estimates
    }

    public var body: some View {
        if enabled, !estimates.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("Model estimates — not used for your plan", systemImage: "sparkles")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(estimates.enumerated()), id: \.offset) { _, estimate in
                    row(estimate)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.secondary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .accessibilityIdentifier("model-estimates")
        }
    }

    @ViewBuilder
    private func row(_ estimate: ModelEstimate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let authoritative = estimate.authoritativeText {
                // The plan's value first: the estimate is never the only number in the row.
                HStack(alignment: .firstTextBaseline) {
                    Text(estimate.label)
                        .font(.caption)
                    Spacer(minLength: 8)
                    Text(authoritative)
                        .font(.caption.monospacedDigit())
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("Model estimate")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(estimate.valueText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(estimate.label)
                        .font(.caption)
                    Spacer(minLength: 8)
                    Text(estimate.valueText)
                        .font(.caption.monospacedDigit())
                }
            }
            Text("\(estimate.model) · \(estimate.generatedAtText)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let basis = estimate.basis, !basis.isEmpty {
                Text(basis)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
