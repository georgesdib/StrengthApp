#if os(iOS) && !targetEnvironment(simulator) && canImport(Evaluations) && canImport(SiriEvaluations)
import AppIntentsTesting
import Evaluations
import SiriEvaluations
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

    private static let readOnlyScenarios = StrengthSiriEvaluation(
        name: "StrengthApp read-only Siri intents",
        dataset: SiriScenarioLoader {
            SiriScenario {
                UserTurn("What was my last workout in StrengthApp?") {
                    Calls { lastWorkout }
                }
            }
            SiriScenario {
                UserTurn("What did I train last time in StrengthApp?") {
                    Calls { lastWorkout }
                }
            }
            SiriScenario {
                UserTurn("How is my training going in StrengthApp?") {
                    Calls { overview }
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
                UserTurn("How did last week go in StrengthApp?") {
                    Calls { weeklyReview }
                }
            }
            SiriScenario {
                UserTurn("How is my trap bar deadlift progressing in StrengthApp?") {
                    Calls {
                        progression.expect(
                            exercise: exercise.expect(name: .contains("Trap Bar"))
                        )
                    }
                }
            }
            SiriScenario {
                UserTurn("Is my trap bar deadlift going up in StrengthApp?") {
                    Calls {
                        progression.expect(
                            exercise: exercise.expect(name: .contains("Trap Bar"))
                        )
                    }
                }
            }
            SiriScenario {
                UserTurn("How long are my workouts in StrengthApp?") {
                    Calls { averageDuration.expect(weeks: 4) }
                }
            }
            SiriScenario {
                UserTurn("What is my average session time in StrengthApp?") {
                    Calls { averageDuration.expect(weeks: 4) }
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

    @Test(
        "Siri selects the read-only training tools and resolves their parameters",
        .evaluates(readOnlyScenarios)
    )
    func selectsReadOnlyTools() {
        #expect(
            EvaluationContext.current.result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0
        )
    }
}
#endif
