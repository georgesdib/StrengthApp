#if os(iOS) && !targetEnvironment(simulator) && canImport(Evaluations) && canImport(SiriEvaluations)
import AppIntentsTesting
import Evaluations
import Foundation
import SiriEvaluations
import TabularData
import Testing

private struct StrengthSiriEvaluation: Evaluation {
    let name: String
    let dataset: SiriScenarioLoader

    func subject(from sample: SiriScenario) async throws -> SiriScenarioSubject {
        try await SiriService.run(scenario: sample)
    }

    var evaluators: Evaluators {
        SiriExpectationEvaluator()
    }

    func aggregateMetrics(using aggregator: inout MetricsAggregator) {
        Self.computeSiriMetrics(into: &aggregator)
    }
}

@Suite("StrengthApp - Siri", .serialized)
struct StrengthAppSiriEvaluations {
    private static let app = IntentDefinitions(
        bundleIdentifier: "com.georgesdibpersonalteam.StrengthApp"
    )
    private static let overview = app.intents["TrainingOverviewToolIntent"]
    private static let lastWorkout = app.intents["LastWorkoutToolIntent"]
    private static let weeklyReview = app.intents["WeeklyReviewToolIntent"]
    private static let averageDuration = app.intents["AverageSessionDurationToolIntent"]
    private static let progression = app.intents["ExerciseProgressionToolIntent"]
    private static let exercise = app.entities["ExerciseEntity"]

    private static let canonicalScenarios = StrengthSiriEvaluation(
        name: "StrengthApp canonical read-only Siri intents",
        dataset: SiriScenarioLoader {
            SiriScenario {
                UserTurn("What was my last workout in StrengthApp?") {
                    Calls { lastWorkout }
                }
            }
            SiriScenario {
                UserTurn("How is my training going in StrengthApp?") {
                    Calls { overview }
                }
            }
            SiriScenario {
                UserTurn("How did last week go in StrengthApp?") {
                    Calls { weeklyReview }
                }
            }
            SiriScenario {
                UserTurn("How is my trap bar deadlift progressing in StrengthApp?") {
                    Calls {
                        progression.expect(
                            exercise: exercise.expectIdentifier("trap_bar_deadlift")
                        )
                    }
                }
            }
            SiriScenario {
                UserTurn("What is my average session time in StrengthApp over the last 4 weeks?") {
                    Calls {
                        averageDuration.expect(weeks: .matches(#Predicate<Int> { $0 == 4 }))
                    }
                }
            }
            SiriScenario {
                UserTurn("How is my Jefferson curl progressing in StrengthApp?") {
                    Calls {
                        progression.expect(exercise: nil)
                    }
                }
            }
        }
    )

    private static let paraphraseProbes = StrengthSiriEvaluation(
        name: "StrengthApp non-gating Siri paraphrase probes",
        dataset: SiriScenarioLoader {
            SiriScenario {
                UserTurn("What did I train last time in StrengthApp?") {
                    Calls { lastWorkout }
                }
            }
            SiriScenario {
                UserTurn("Give me an overview of my training in StrengthApp.") {
                    Calls { overview }
                }
            }
            SiriScenario {
                UserTurn("Review my week in StrengthApp.") {
                    Calls { weeklyReview }
                }
            }
            SiriScenario {
                UserTurn("Is my trap bar deadlift going up in StrengthApp?") {
                    Calls {
                        progression.expect(
                            exercise: exercise.expectIdentifier("trap_bar_deadlift")
                        )
                    }
                }
            }
            SiriScenario {
                UserTurn("How long are my workouts in StrengthApp?") {
                    Calls {
                        averageDuration.expect(weeks: .matches(#Predicate<Int> { $0 == 4 }))
                    }
                }
            }
        }
    )

    private static func scenarioSummary(
        _ result: EvaluationResult,
        for evaluation: StrengthSiriEvaluation
    ) -> String {
        let detailedResults = result.detailed
        let scenarios = detailedResults[evaluation.inputColumn]
        guard let intentResults = detailedResults.columns.first(
            where: { $0.name == Metric.intentsAllPass.name }
        ) else {
            let columns = detailedResults.columns.map(\.name).joined(separator: ", ")
            return "Per-scenario intent results unavailable. Result columns: \(columns)"
        }

        return scenarios.indices.compactMap { index in
            guard let scenario = scenarios[index] else { return nil }
            return "\(scenario.input): \(intentStatus(intentResults[index]))"
        }
        .joined(separator: "\n")
    }

    private static func intentStatus(_ value: Any?) -> String {
        guard let value else { return "MISSING" }

        let metricValue: Metric.Value?
        if let metric = value as? Metric {
            metricValue = metric.value
        } else {
            metricValue = value as? Metric.Value
        }

        switch metricValue {
        case .some(.passing):
            return "PASS"
        case .some(.failing):
            return "FAIL"
        case .some(.ignore):
            return "IGNORED"
        case .some(.scoring(let score)):
            return "SCORE \(score)"
        case .none:
            if let score = value as? Double {
                return score == 1 ? "PASS" : "SCORE \(score)"
            }
            return "UNAVAILABLE"
        @unknown default:
            return "UNKNOWN"
        }
    }

    /// Gates only one unambiguous canonical utterance per read-only capability.
    @Test("Siri selects canonical read-only tools", .evaluates(canonicalScenarios))
    func selectsCanonicalTools() {
        let result = EvaluationContext.current.result
        #expect(
            result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0,
            """
            Evaluation summary:
            \(result.groupedSummary)
            Canonical intent results:
            \(Self.scenarioSummary(result, for: Self.canonicalScenarios))
            """
        )
    }

    /// Reports paraphrase selection without turning model variability into a suite failure.
    @Test("Siri paraphrase probes are reported separately", .evaluates(paraphraseProbes))
    func reportsParaphraseProbes() {
        let result = EvaluationContext.current.result
        print(
            """
            Non-gating Siri paraphrase probe results:
            \(Self.scenarioSummary(result, for: Self.paraphraseProbes))
            """
        )
    }
}
#endif
