import XCTest
import StrengthCore
import StrengthIntelligence

/// Records what the chooser sent to the provider and replays canned replies.
private actor StubExerciseAPI: DeepSeekCompleting {
    var responses: [DeepSeekChatResult]
    private(set) var calls: [[DeepSeekMessage]] = []
    private(set) var offeredTools: [[DeepSeekTool]] = []

    init(responses: [DeepSeekChatResult]) {
        self.responses = responses
    }

    func complete(
        messages: [DeepSeekMessage],
        tools: [DeepSeekTool]
    ) async throws -> DeepSeekChatResult {
        calls.append(messages)
        offeredTools.append(tools)
        return responses.removeFirst()
    }

    func validateKey() async throws {}
}

@MainActor
final class ExerciseChoiceTests: XCTestCase {
    private let squat = ExerciseChoiceCandidate(
        id: "competition_squat", display: "Competition Squat", pattern: "squat"
    )
    private let cableRow = ExerciseChoiceCandidate(
        id: "cable_row", display: "Cable Row", pattern: "horizontal_pull"
    )
    private let bench = ExerciseChoiceCandidate(
        id: "bench_press", display: "Bench Press", pattern: "horizontal_push"
    )

    func testCandidatesExcludeReplacementAndUnpricedExercises() {
        let exercises = [
            ExerciseOption(id: "competition_squat", display: "Competition Squat", pattern: "squat"),
            ExerciseOption(id: "cable_row", display: "Cable Row", pattern: "horizontal_pull"),
            ExerciseOption(id: "bench_press", display: "Bench Press", pattern: "horizontal_push"),
        ]
        let catalogue = LoadCatalogue(exercises: [
            "competition_squat": LoadCatalogueEntry(),
            "cable_row": LoadCatalogueEntry(),
        ])

        let candidates = ExerciseChoiceCandidates.build(
            exercises: exercises,
            replacing: "competition_squat",
            loadCatalogue: catalogue
        )

        XCTAssertEqual(candidates.map(\.id), ["cable_row"])
    }

    func testCandidatesExcludeCatalogueRefusedExercises() {
        // V2 availability (issue #137): a refused entry is never offered a load.
        let exercises = [
            ExerciseOption(id: "competition_squat", display: "Competition Squat", pattern: "squat"),
            ExerciseOption(id: "cable_row", display: "Cable Row", pattern: "horizontal_pull"),
            ExerciseOption(id: "bench_press", display: "Bench Press", pattern: "horizontal_push"),
        ]
        let catalogue = LoadCatalogue(
            catalogueVersion: "load-catalogue/v2",
            exercises: [
                "competition_squat": LoadCatalogueEntry(available: true),
                "cable_row": LoadCatalogueEntry(
                    available: false, unavailableReason: "cannot_do"
                ),
                "bench_press": LoadCatalogueEntry(available: true),
            ]
        )

        let candidates = ExerciseChoiceCandidates.build(
            exercises: exercises,
            replacing: "competition_squat",
            loadCatalogue: catalogue
        )

        XCTAssertEqual(candidates.map(\.id), ["bench_press"])
    }

    func testCandidatesOfferEverythingWhenNoLoadCatalogueIsShipped() {
        let exercises = [
            ExerciseOption(id: "competition_squat", display: "Competition Squat", pattern: "squat"),
            ExerciseOption(id: "cable_row", display: "Cable Row", pattern: "horizontal_pull"),
        ]

        let candidates = ExerciseChoiceCandidates.build(
            exercises: exercises,
            replacing: "competition_squat",
            loadCatalogue: nil
        )

        XCTAssertEqual(candidates.map(\.id), ["cable_row"])
    }

    func testPromptNamesTheReplacedExerciseAndEveryCandidate() {
        let message = ExerciseChoicePrompt.message(
            replacing: squat,
            request: "  I want a cable based alternative  ",
            candidates: [cableRow, bench]
        )

        XCTAssertTrue(message.contains("Exercise being replaced: competition_squat: Competition Squat"))
        XCTAssertTrue(message.contains("Athlete's request: I want a cable based alternative"))
        XCTAssertTrue(message.contains("- cable_row: Cable Row (pattern: horizontal pull)"))
        XCTAssertTrue(message.contains("- bench_press: Bench Press (pattern: horizontal push)"))
        XCTAssertTrue(ExerciseChoicePrompt.instructions.contains("equipment"))
    }

    func testDeepSeekToolCallChoosesAnOfferedId() async throws {
        let api = StubExerciseAPI(responses: [
            DeepSeekChatResult(
                content: nil,
                toolCalls: [
                    DeepSeekToolCall(
                        id: "call-1",
                        function: .init(
                            name: "choose_exercise",
                            arguments: "{\"exercise_id\":\"cable_row\"}"
                        )
                    ),
                ]
            ),
        ])
        let chooser = DeepSeekExerciseChooser(api: api, keyPresent: true)

        let chosen = try await chooser.choose(
            replacing: squat,
            request: "I want a cable based alternative",
            candidates: [cableRow, bench]
        )

        XCTAssertEqual(chosen, "cable_row")
        let offered = await api.offeredTools
        let calls = await api.calls
        XCTAssertEqual(offered.first?.map(\.function.name), ["choose_exercise"])
        XCTAssertEqual(calls.first?.last?.role, "user")
        XCTAssertTrue(calls.first?.last?.content?.contains("cable_row") == true)
    }

    func testDeepSeekReadsAJSONChoiceWhenNoToolCallIsReturned() async throws {
        let api = StubExerciseAPI(responses: [
            DeepSeekChatResult(
                content: "{\"exercise_id\": \"bench_press\"}",
                toolCalls: []
            ),
        ])
        let chooser = DeepSeekExerciseChooser(api: api, keyPresent: true)

        let chosen = try await chooser.choose(
            replacing: squat,
            request: "a pressing alternative",
            candidates: [cableRow, bench]
        )

        XCTAssertEqual(chosen, "bench_press")
        let calls = await api.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testDeepSeekAsksAgainAfterAnUnknownId() async throws {
        let api = StubExerciseAPI(responses: [
            DeepSeekChatResult(content: "I cannot pick one.", toolCalls: []),
            DeepSeekChatResult(
                content: nil,
                toolCalls: [
                    DeepSeekToolCall(
                        id: "call-2",
                        function: .init(
                            name: "choose_exercise",
                            arguments: "{\"exercise_id\":\"bench_press\"}"
                        )
                    ),
                ]
            ),
        ])
        let chooser = DeepSeekExerciseChooser(api: api, keyPresent: true)

        let chosen = try await chooser.choose(
            replacing: squat,
            request: "something similar",
            candidates: [cableRow, bench]
        )

        XCTAssertEqual(chosen, "bench_press")
        let calls = await api.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[1].last?.content?.contains("choose_exercise") == true)
    }

    func testDeepSeekRefusesAnInventedExerciseAfterTheRetry() async {
        let invented = DeepSeekChatResult(
            content: nil,
            toolCalls: [
                DeepSeekToolCall(
                    id: "call-1",
                    function: .init(
                        name: "choose_exercise",
                        arguments: "{\"exercise_id\":\"invented_exercise\"}"
                    )
                ),
            ]
        )
        let api = StubExerciseAPI(responses: [invented, invented])
        let chooser = DeepSeekExerciseChooser(api: api, keyPresent: true)

        do {
            _ = try await chooser.choose(
                replacing: squat,
                request: "something cable based",
                candidates: [cableRow, bench]
            )
            XCTFail("An id that was not offered must not be accepted")
        } catch {
            XCTAssertEqual(
                (error as? LocalizedError)?.errorDescription,
                ExerciseChoiceError.invalidSelection.errorDescription
            )
        }
    }

    func testDeepSeekWithoutAKeyReportsTheMissingKey() async {
        let api = StubExerciseAPI(responses: [])
        let chooser = DeepSeekExerciseChooser(api: api, keyPresent: false)

        XCTAssertEqual(
            chooser.availability(),
            .unavailable("Add a DeepSeek API key in Settings to use this model.")
        )
        do {
            _ = try await chooser.choose(
                replacing: squat,
                request: "something cable based",
                candidates: [cableRow]
            )
            XCTFail("A missing key must fail before any provider call")
        } catch {
            XCTAssertEqual(
                (error as? LocalizedError)?.errorDescription,
                "Add a DeepSeek API key in Settings to use this model."
            )
        }
        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty)
    }
}
