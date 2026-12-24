import SwiftUI
import StrengthCore

/// Read-only review of the issued plan. Start lives here, not on Today, so the owner always sees
/// the exercises before consuming the plan.
struct PrescriptionPreviewView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var offline: OfflineCaptureCoordinator
    @ObservedObject private var mutations: PendingMutationCoordinator
    var onStarted: () -> Void

    init(model: AppModel, onStarted: @escaping () -> Void) {
        _model = ObservedObject(wrappedValue: model)
        _offline = ObservedObject(wrappedValue: model.offline)
        _mutations = ObservedObject(wrappedValue: model.mutations)
        self.onStarted = onStarted
    }

    @Environment(\.dismiss) private var dismiss
    @State private var startKey = UUID().uuidString.lowercased()
    @State private var localError: String?
    @State private var suggestionTarget: PlanSuggestionTarget?

    private var issued: IssuedPlanResponse? {
        if case .issued(let issued) = model.prescriptionState {
            return issued
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if let issued {
                    review(issued)
                } else {
                    ContentUnavailableView(
                        "No prescription",
                        systemImage: "list.bullet.clipboard",
                        description: Text("Issue a prescription from Today first.")
                    )
                }
            }
            .navigationTitle("Review workout")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .sheet(item: $suggestionTarget) { target in
                PlanSuggestionSheet(model: model, issuedPlanID: target.id)
            }
        }
    }

    /// The review form. Sections appear in the order the owner reads them: what the session
    /// is, why it looks the way it does, the exercises, then any reason Start is refused.
    @ViewBuilder
    private func review(_ issued: IssuedPlanResponse) -> some View {
        Form {
            sessionSection(issued)
            techniqueThrottleSection(issued)
            topSetSection(issued)
            planSection(issued)
            constraintsSection(issued)
            modificationSection(issued)
            warningsSection(issued)
            suggestionSection(issued)
            errorSection
            startSection(issued)
        }
    }

    /// Session type, plan date, and the server's expiry for the issued plan.
    private func sessionSection(_ issued: IssuedPlanResponse) -> some View {
        Section("Session") {
            LabeledContent("Type", value: issued.plan.sessionLabel ?? Self.label(issued.sessionType))
            LabeledContent("Date", value: issued.forDate)
            LabeledContent("Expires", value: issued.expiresAt)
        }
    }

    /// Explains a MOD-TECH-001 throttle: the server lowered main-work loads before issuing.
    @ViewBuilder
    private func techniqueThrottleSection(_ issued: IssuedPlanResponse) -> some View {
        if issued.techniqueThrottleInForce {
            Section("Technique throttle") {
                Label("MOD-TECH-001 is in force for this session", systemImage: "gauge.with.dots.needle.33percent")
                    .font(.subheadline)
                Text("Main-work loads are lower than a full session because you asked for a technique throttle. The server applied it when this plan was built; accessory work is unchanged. Every affected exercise is marked below.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("technique-throttle-in-force")
        }
    }

    /// The server's top-set outcome; hidden when the top set was not intended.
    @ViewBuilder
    private func topSetSection(_ issued: IssuedPlanResponse) -> some View {
        if let topSet = issued.plan.topSet, topSet.reasonCode != "intent_off" {
            Section("Top set") {
                LabeledContent("Outcome", value: topSet.statusLabel)
                if let reason = topSet.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if topSet.isApplied,
                   let load = topSet.topSetLoadKg,
                   let rir = topSet.topSetRir {
                    LabeledContent(
                        "Heaviest set",
                        value: String(format: "%.1f kg · RIR %d", load, rir)
                    )
                }
            }
            .accessibilityIdentifier("top-set-status")
        }
    }

    /// The issued exercises, in the server's order.
    private func planSection(_ issued: IssuedPlanResponse) -> some View {
        Section("Plan") {
            ForEach(issued.plan.items) { item in
                planItemRow(item)
            }
        }
    }

    /// One exercise: name and set count, its target, then any warm-ups.
    private func planItemRow(_ item: PrescriptionItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.label(item.exerciseId ?? "exercise"))
                    .font(.headline)
                Spacer()
                if let sets = item.sets {
                    Text("\(sets) sets")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            planItemTargets(item)
            if let warmups = item.warmup, !warmups.isEmpty {
                Text("Warm-ups: " + warmups.map { "\(Self.load($0.loadKg))×\($0.reps)" }.joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    /// Per-group targets when the server sent set groups, otherwise the single target row.
    @ViewBuilder
    private func planItemTargets(_ item: PrescriptionItem) -> some View {
        if let groups = item.setGroups, !groups.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(groups.enumerated()), id: \.offset) {
                    groupIndex, group in
                    Text(group.rowLabel)
                        .accessibilityIdentifier(
                            "preview-plan-group-\(item.id)-\(groupIndex)"
                        )
                }
                HStack(spacing: 8) {
                    if (item.refs ?? []).contains("MOD-TECH-001") {
                        Text("throttled")
                            .foregroundStyle(.orange)
                    }
                    if let velocity = item.velocityTargetLabel {
                        Text("target \(velocity)")
                    }
                    Text("rest \(item.restS ?? 120)s")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                Text(item.repsLabel)
                Text(item.loadLabel)
                Text(item.effortLabel)
                if (item.refs ?? []).contains("MOD-TECH-001") {
                    Text("throttled")
                        .foregroundStyle(.orange)
                }
                if let velocity = item.velocityTargetLabel {
                    Text("target \(velocity)")
                }
                Text("rest \(item.restS ?? 120)s")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// Why Start is refused: a constraint recorded after issue, otherwise the plan's issues.
    @ViewBuilder
    private func constraintsSection(_ issued: IssuedPlanResponse) -> some View {
        // A stored constraint is why Start is refused; name the items and the reason, not
        // just "cannot start".
        if issued.plan.blockedByConstraintVeto {
            Section("Blocked by a recorded constraint") {
                ForEach(issued.plan.constraintVetoes, id: \.self) { exerciseID in
                    Label(Self.humanize(exerciseID), systemImage: "hand.raised")
                        .font(.footnote)
                }
                Text("This plan was issued before the constraint was recorded. Resolve or retire it, then request again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let issues = issued.plan.issues, !issues.isEmpty {
            Section("Issues") {
                ForEach(issues, id: \.self) { issue in
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                }
            }
        }
    }

    /// The server's note that slots were omitted, worded for an injury or a neutral cause.
    @ViewBuilder
    private func modificationSection(_ issued: IssuedPlanResponse) -> some View {
        if let modified = Self.modification(for: issued.plan), modified.applied == true,
           let slots = modified.omittedSlots, !slots.isEmpty {
            let injury = Self.isInjuryModified(issued.plan)
            Section(injury ? "Injury-modified session" : (modified.label ?? "Modified session")) {
                Label(
                    "Omitted: \(slots.map { Self.label($0.slot) }.joined(separator: ", "))",
                    systemImage: injury ? "bandage.fill" : "exclamationmark.triangle.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                Text(
                    injury
                        ? "The main lift is unchanged. The omitted work has no eligible exercise under an active injury link."
                        : "The main lift is unchanged. The omitted work had no eligible exercise under the current constraints and preferences."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                ForEach(slots, id: \.slot) { slot in
                    if let reason = slot.reason, !reason.isEmpty {
                        Text("\(Self.label(slot.slot)): \(reason)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// The plan's and the response's warnings, de-duplicated and sorted.
    @ViewBuilder
    private func warningsSection(_ issued: IssuedPlanResponse) -> some View {
        let warnings = issued.warnings + (issued.plan.warnings ?? [])
        if !warnings.isEmpty {
            Section("Warnings") {
                ForEach(Array(Set(warnings)).sorted(), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                }
            }
        }
    }

    /// Entry to the server-side AI amendment. The server only amends a live, unstarted plan.
    @ViewBuilder
    private func suggestionSection(_ issued: IssuedPlanResponse) -> some View {
        Section("AI") {
            Button {
                suggestionTarget = PlanSuggestionTarget(id: issued.issuedPlanId)
            } label: {
                Label("Modify with AI…", systemImage: "sparkles")
            }
            .accessibilityIdentifier("preview-ai-suggest")
            .disabled(model.isSaving || offline.isOffline || offline.hasPendingCapture)
            if offline.isOffline {
                Text("Changing the plan needs the server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if offline.hasPendingCapture {
                Text("Resolve the pending capture before changing the plan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The start failure: this view's own, else the model's last mutation error.
    @ViewBuilder
    private var errorSection: some View {
        if let error = localError ?? mutations.mutationError {
            Section {
                Text(error).foregroundStyle(.red)
            }
        }
    }

    /// Start and the single reason it is currently refused, in the same order the guard checks.
    private func startSection(_ issued: IssuedPlanResponse) -> some View {
        Section {
            Button {
                start()
            } label: {
                HStack {
                    Spacer()
                    if model.isSaving {
                        ProgressView()
                    } else {
                        Text("Start workout")
                    }
                    Spacer()
                }
            }
            .accessibilityIdentifier("preview-start")
            .disabled(
                model.isSaving
                    || offline.hasPendingCapture
                    || (offline.isOffline && issued.executionID == nil)
                    || issued.plan.blockedByConstraintVeto
            )
            // The constraint veto is reported first because no other reason can override it.
            if issued.plan.blockedByConstraintVeto {
                Text("Starting is refused: a constraint recorded since this plan was issued forbids part of it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if offline.hasPendingCapture {
                Text("Resolve the pending capture before starting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if offline.isOffline && issued.executionID != nil {
                Text("Offline. The start is saved and binds the plan's execution id when the server is reachable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if offline.isOffline {
                Text("Starting requires the server for this plan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// `trap_bar_deadlift` reads better as "trap bar deadlift" than as an id.
    private static func humanize(_ exerciseID: String) -> String {
        exerciseID.replacingOccurrences(of: "_", with: " ")
    }

    private func start() {
        guard case .issued = model.prescriptionState else { return }
        localError = nil
        Task {
            if await model.startWorkout(idempotencyKey: startKey) {
                onStarted()
                dismiss()
            } else {
                localError = mutations.mutationError
            }
        }
    }

    /// Either omission note: `injury_modified` only for an active injury cause, otherwise the
    /// server's neutral `modified_session`.
    private static func modification(for plan: PrescriptionPlan) -> SessionModification? {
        plan.injuryModified ?? plan.modifiedSession
    }

    private static func isInjuryModified(_ plan: PrescriptionPlan) -> Bool {
        if let injury = plan.injuryModified {
            return injury.cause == nil || injury.isInjuryCaused
        }
        return plan.modifiedSession?.isInjuryCaused == true
    }

    nonisolated private static func label(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }

    nonisolated private static func load(_ value: Double) -> String {
        value == value.rounded()
            ? "\(Int(value))kg"
            : String(format: "%.1fkg", value)
    }
}
