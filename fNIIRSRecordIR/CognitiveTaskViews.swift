import Foundation
import Combine
import SwiftData
import SwiftUI
import UIKit

enum GoNoGoPhase: Equatable {
    case instructions
    case rest
    case active
    case complete
}

enum MemoryStage: Equatable {
    case rest
    case study
    case delay
    case recall
}

enum MemoryLevel: String, Codable, CaseIterable, Hashable, Identifiable {
    case easy
    case difficult

    var id: String { rawValue }
    var title: String { self == .easy ? "Easy" : "Difficult" }
}

enum MemoryShape: String, Codable, CaseIterable, Hashable {
    case circle
    case square
    case triangle
    case star
    case rectangle
    case oval
    case diamond
    case heart

}

enum MemoryColor: String, Codable, CaseIterable, Hashable {
    case red
    case blue
    case green
    case yellow
    case purple
    case orange

    var color: Color {
        switch self {
        case .red: .red
        case .blue: .blue
        case .green: .green
        case .yellow: .yellow
        case .purple: .purple
        case .orange: .orange
        }
    }
}

struct MemoryObject: Codable, Hashable, Identifiable {
    let identifier: String
    let text: String?
    let shape: MemoryShape?
    let color: MemoryColor?

    var id: String { identifier }

    static func symbol(_ value: String) -> MemoryObject {
        MemoryObject(identifier: "symbol:\(value)", text: value, shape: nil, color: nil)
    }

    static func shape(_ shape: MemoryShape, color: MemoryColor) -> MemoryObject {
        MemoryObject(
            identifier: "shape:\(shape.rawValue):\(color.rawValue)",
            text: nil,
            shape: shape,
            color: color
        )
    }
}

struct MemoryBlockEvent: Codable {
    let blockNumber: Int
    let startSeconds: Double
    let studyObjects: [MemoryObject]
}

struct MemoryTrialEvent: Codable, Identifiable {
    var id: Int { trialNumber }
    let trialNumber: Int
    let blockNumber: Int
    let presentedObject: MemoryObject
    let isTarget: Bool
    let onsetSeconds: Double
    var stimulusDurationSeconds: Double
    var responseSeconds: Double?
    var reactionTimeMilliseconds: Double?
    var correct: Bool?
}

struct MemoryTaskPerformance: Codable {
    let taskType: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
    let level: MemoryLevel
    let totalTrials: Int
    let targetTrials: Int
    let correctTrials: Int
    let averageReactionTimeMilliseconds: Double?
    let percentCorrect: Double
    let phases: [GoNoGoPhaseEvent]
    let blocks: [MemoryBlockEvent]
    let trials: [MemoryTrialEvent]
}

@MainActor
final class MemoryGameController: ObservableObject {
    static let totalBlocks = 4
    static let restDuration: TimeInterval = 20
    static let blockDuration: TimeInterval = 30
    static let studyDuration: TimeInterval = 3
    static let delayDuration: TimeInterval = 5
    static let recallDuration: TimeInterval = 22
    static let stimulusDuration: TimeInterval = 0.75
    static let interStimulusInterval: TimeInterval = 0.75
    static let trialsPerBlock = 14

    @Published private(set) var phase: GoNoGoPhase = .instructions
    @Published private(set) var stage: MemoryStage = .rest
    @Published private(set) var blockNumber = 0
    @Published private(set) var initialRestMessageVisible = false
    @Published private(set) var studyObjects: [MemoryObject] = []
    @Published private(set) var currentObject: MemoryObject?
    @Published private(set) var trials: [MemoryTrialEvent] = []
    @Published private(set) var performance: MemoryTaskPerformance?

    private var startedAt: Date?
    private var phaseDeadline: Date?
    private var currentTrialIndex: Int?
    private var phases: [GoNoGoPhaseEvent] = []
    private var blocks: [MemoryBlockEvent] = []
    private var runner: Task<Void, Never>?
    private var initialRestMessageTask: Task<Void, Never>?
    private var level: MemoryLevel = .easy

    var scoreText: String {
        let scored = trials.filter { $0.correct != nil }
        guard !scored.isEmpty else { return "—" }
        return "\(Int((Double(scored.filter { $0.correct == true }.count) / Double(scored.count) * 100).rounded()))%"
    }

    var scoredTrialCount: Int { trials.filter { $0.correct != nil }.count }
    var isShowingRecallObject: Bool { currentObject != nil }

    func start(level: MemoryLevel) {
        guard phase == .instructions else { return }
        self.level = level
        startedAt = .now
        trials.removeAll()
        phases.removeAll()
        blocks.removeAll()
        performance = nil
        initialRestMessageVisible = true
        initialRestMessageTask?.cancel()
        initialRestMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.initialRestMessageVisible = false
        }
        beginPhase(.rest, block: nil, duration: Self.restDuration)
        runner = Task { [weak self] in
            await self?.runTask()
        }
    }

    func registerResponse() {
        guard phase == .active,
              stage == .recall,
              currentObject != nil,
              let currentTrialIndex,
              trials.indices.contains(currentTrialIndex),
              trials[currentTrialIndex].responseSeconds == nil,
              let startedAt
        else { return }
        let responseDate = Date.now
        trials[currentTrialIndex].responseSeconds = responseDate.timeIntervalSince(startedAt)
        trials[currentTrialIndex].reactionTimeMilliseconds = responseDate.timeIntervalSince(
            startedAt.addingTimeInterval(trials[currentTrialIndex].onsetSeconds)
        ) * 1_000
    }

    func stopEarly() -> MemoryTaskPerformance? {
        guard phase == .rest || phase == .active else { return performance }
        runner?.cancel()
        runner = nil
        initialRestMessageTask?.cancel()
        initialRestMessageTask = nil
        initialRestMessageVisible = false
        currentObject = nil
        studyObjects = []
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
        return performance
    }

    private func runTask() async {
        guard let startedAt else { return }
        await wait(until: startedAt.addingTimeInterval(Self.restDuration))
        guard !Task.isCancelled else { return }

        for block in 1...Self.totalBlocks {
            blockNumber = block
            let blockStartedAt = Date.now
            let blockDeadline = blockStartedAt.addingTimeInterval(Self.blockDuration)
            beginPhase(.active, block: block, duration: Self.blockDuration)
            await runBlock(block, from: blockStartedAt, until: blockDeadline)
            guard !Task.isCancelled else { return }
            beginPhase(.rest, block: block, duration: Self.restDuration)
            await wait(until: Date.now.addingTimeInterval(Self.restDuration))
            guard !Task.isCancelled else { return }
        }
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
    }

    private func runBlock(_ block: Int, from start: Date, until deadline: Date) async {
        let selectedObjects = Self.makeStudySet(level: level)
        studyObjects = selectedObjects
        blocks.append(
            MemoryBlockEvent(
                blockNumber: block,
                startSeconds: startedAt.map { start.timeIntervalSince($0) } ?? 0,
                studyObjects: selectedObjects
            )
        )
        stage = .study
        await wait(until: start.addingTimeInterval(Self.studyDuration))
        guard !Task.isCancelled else { return }

        studyObjects = []
        stage = .delay
        await wait(until: start.addingTimeInterval(Self.studyDuration + Self.delayDuration))
        guard !Task.isCancelled else { return }

        stage = .recall
        let sequence = Self.makeRecallSequence(level: level, studySet: selectedObjects)
        for (offset, item) in sequence.enumerated() {
            let onset = start.addingTimeInterval(Self.studyDuration + Self.delayDuration)
                .addingTimeInterval(Double(offset) * (Self.stimulusDuration + Self.interStimulusInterval))
            guard onset.addingTimeInterval(Self.stimulusDuration) <= deadline else { break }
            await wait(until: onset)
            guard !Task.isCancelled else { return }
            let actualOnset = Date.now
            trials.append(
                MemoryTrialEvent(
                    trialNumber: trials.count + 1,
                    blockNumber: block,
                    presentedObject: item.object,
                    isTarget: item.isTarget,
                    onsetSeconds: startedAt.map { actualOnset.timeIntervalSince($0) } ?? 0,
                    stimulusDurationSeconds: 0,
                    responseSeconds: nil,
                    reactionTimeMilliseconds: nil,
                    correct: nil
                )
            )
            currentTrialIndex = trials.count - 1
            currentObject = item.object
            await wait(until: actualOnset.addingTimeInterval(Self.stimulusDuration))
            guard !Task.isCancelled else { return }
            currentObject = nil
            if let currentTrialIndex, trials.indices.contains(currentTrialIndex) {
                let responded = trials[currentTrialIndex].responseSeconds != nil
                trials[currentTrialIndex].stimulusDurationSeconds = Self.stimulusDuration
                trials[currentTrialIndex].correct = item.isTarget ? responded : !responded
            }
            self.currentTrialIndex = nil
            await wait(until: onset.addingTimeInterval(Self.stimulusDuration + Self.interStimulusInterval))
            guard !Task.isCancelled else { return }
        }
        stage = .rest
        await wait(until: deadline)
    }

    private func beginPhase(_ newPhase: GoNoGoPhase, block: Int?, duration: TimeInterval) {
        finishCurrentPhase()
        let now = Date.now
        phase = newPhase
        phaseDeadline = now.addingTimeInterval(duration)
        phases.append(
            GoNoGoPhaseEvent(
                phase: newPhase == .rest ? "rest" : "active",
                block: block,
                startSeconds: startedAt.map { now.timeIntervalSince($0) } ?? 0,
                durationSeconds: 0
            )
        )
    }

    private func finishCurrentPhase() {
        guard let phaseDeadline, let currentPhase = phases.indices.last else { return }
        phases[currentPhase].durationSeconds = max(
            0,
            Date.now.timeIntervalSince(
                startedAt?.addingTimeInterval(phases[currentPhase].startSeconds) ?? phaseDeadline
            )
        )
        self.phaseDeadline = nil
    }

    private func wait(until deadline: Date) async {
        while !Task.isCancelled, Date.now < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func makePerformance(completedAt: Date) -> MemoryTaskPerformance {
        let scored = trials.filter { $0.correct != nil }
        let correctCount = scored.filter { $0.correct == true }.count
        let reactionTimes = trials.compactMap { trial -> Double? in
            guard trial.isTarget, trial.correct == true else { return nil }
            return trial.reactionTimeMilliseconds
        }
        return MemoryTaskPerformance(
            taskType: "memory",
            startedAt: startedAt ?? completedAt,
            completedAt: completedAt,
            durationSeconds: startedAt.map { completedAt.timeIntervalSince($0) } ?? 0,
            level: level,
            totalTrials: scored.count,
            targetTrials: trials.filter { $0.isTarget }.count,
            correctTrials: correctCount,
            averageReactionTimeMilliseconds: reactionTimes.isEmpty
                ? nil
                : reactionTimes.reduce(0, +) / Double(reactionTimes.count),
            percentCorrect: scored.isEmpty ? 0 : Double(correctCount) / Double(scored.count) * 100,
            phases: phases,
            blocks: blocks,
            trials: trials
        )
    }

    private struct RecallItem {
        let object: MemoryObject
        let isTarget: Bool
    }

    private static func makeStudySet(level: MemoryLevel) -> [MemoryObject] {
        switch level {
        case .easy:
            let symbols = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789").map(String.init).shuffled()
            return symbols.prefix(5).map(MemoryObject.symbol)
        case .difficult:
            return Array(MemoryShape.allCases.flatMap { shape in
                MemoryColor.allCases.map { MemoryObject.shape(shape, color: $0) }
            }.shuffled().prefix(5))
        }
    }

    private static func makeRecallSequence(level: MemoryLevel, studySet: [MemoryObject]) -> [RecallItem] {
        let targetIndices = Set((0..<trialsPerBlock).shuffled().prefix(trialsPerBlock / 2))
        let studyIDs = Set(studySet.map(\.identifier))
        let nonTargets: [MemoryObject]
        switch level {
        case .easy:
            let symbols = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789").map(String.init)
            nonTargets = symbols.map(MemoryObject.symbol).filter { !studyIDs.contains($0.identifier) }
        case .difficult:
            nonTargets = MemoryShape.allCases.flatMap { shape in
                MemoryColor.allCases.map { MemoryObject.shape(shape, color: $0) }
            }.filter { !studyIDs.contains($0.identifier) }
        }
        return (0..<trialsPerBlock).map { index in
            if targetIndices.contains(index) {
                return RecallItem(object: studySet.randomElement() ?? studySet[0], isTarget: true)
            }
            return RecallItem(object: nonTargets.randomElement() ?? studySet[0], isTarget: false)
        }
    }
}

enum TrailMakingLevel: String, Codable, CaseIterable, Hashable, Identifiable {
    case easy
    case difficult

    var id: String { rawValue }
    var title: String { self == .easy ? "Easy · Trails A" : "Difficult · Trails B" }
}

struct TrailPoint: Codable, Hashable, Identifiable {
    let label: String
    let order: Int
    let x: Double
    let y: Double

    var id: String { label }
}

struct TrailTapEvent: Codable {
    let selectedLabel: String
    let expectedLabel: String
    let responseSeconds: Double
    let correct: Bool
}

struct TrailPuzzleEvent: Codable, Identifiable {
    var id: Int { puzzleNumber }
    let puzzleNumber: Int
    let blockNumber: Int
    let startLabel: String
    let expectedOrder: [String]
    let points: [TrailPoint]
    let onsetSeconds: Double
    let durationSeconds: Double
    let completed: Bool
    let completionReactionTimeMilliseconds: Double?
    let incorrectResponses: Int
    let taps: [TrailTapEvent]
}

struct TrailMakingTaskPerformance: Codable {
    let taskType: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
    let level: TrailMakingLevel
    let totalPuzzles: Int
    let completedPuzzles: Int
    let incorrectResponses: Int
    let averageCompletionTimeMilliseconds: Double?
    let percentComplete: Double
    let phases: [GoNoGoPhaseEvent]
    let puzzles: [TrailPuzzleEvent]
}

@MainActor
final class TrailMakingGameController: ObservableObject {
    static let totalBlocks = 4
    static let puzzlesPerBlock = 2
    static let restDuration: TimeInterval = 20
    static let puzzleTimeLimit: TimeInterval = 15

    @Published private(set) var phase: GoNoGoPhase = .instructions
    @Published private(set) var blockNumber = 0
    @Published private(set) var puzzleNumber = 0
    @Published private(set) var completedPuzzleCount = 0
    @Published private(set) var currentPuzzle: [TrailPoint] = []
    @Published private(set) var expectedPointIndex = 0
    @Published private(set) var errorCount = 0
    @Published private(set) var initialRestMessageVisible = false
    @Published private(set) var performance: TrailMakingTaskPerformance?

    private var startedAt: Date?
    private var puzzleStartedAt: Date?
    private var currentPuzzleTaps: [TrailTapEvent] = []
    private var puzzles: [TrailPuzzleEvent] = []
    private var phases: [GoNoGoPhaseEvent] = []
    private var phaseStartedAt: Date?
    private var runner: Task<Void, Never>?
    private var initialRestMessageTask: Task<Void, Never>?
    private var level: TrailMakingLevel = .easy
    private var activePuzzleCompleted = false
    private var activePuzzleErrors = 0
    private var activePuzzleRecorded = false

    var nextExpectedLabel: String? {
        currentPuzzle.first(where: { $0.order == expectedPointIndex })?.label
    }

    var startLabel: String? {
        currentPuzzle.first(where: { $0.order == 0 })?.label
    }

    func start(level: TrailMakingLevel) {
        guard phase == .instructions else { return }
        self.level = level
        startedAt = .now
        puzzles.removeAll()
        phases.removeAll()
        performance = nil
        completedPuzzleCount = 0
        errorCount = 0
        initialRestMessageVisible = true
        initialRestMessageTask?.cancel()
        initialRestMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.initialRestMessageVisible = false
        }
        beginPhase("rest", block: nil)
        runner = Task { [weak self] in
            await self?.runTask()
        }
    }

    func registerTap(pointLabel: String) {
        guard phase == .active,
              let startedAt,
              let puzzleStartedAt,
              let expectedLabel = nextExpectedLabel
        else { return }

        let isCorrect = pointLabel == expectedLabel
        currentPuzzleTaps.append(
            TrailTapEvent(
                selectedLabel: pointLabel,
                expectedLabel: expectedLabel,
                responseSeconds: Date.now.timeIntervalSince(startedAt),
                correct: isCorrect
            )
        )
        if isCorrect {
            expectedPointIndex += 1
            if expectedPointIndex == currentPuzzle.count {
                activePuzzleCompleted = true
                finishPuzzle(
                    completed: true,
                    startedAt: puzzleStartedAt,
                    taskStartedAt: startedAt
                )
            }
        } else {
            errorCount += 1
            activePuzzleErrors += 1
        }
    }

    func stopEarly() -> TrailMakingTaskPerformance? {
        guard phase == .rest || phase == .active else { return performance }
        runner?.cancel()
        runner = nil
        initialRestMessageTask?.cancel()
        initialRestMessageTask = nil
        initialRestMessageVisible = false
        if phase == .active, let puzzleStartedAt, let startedAt {
            finishPuzzle(completed: false, startedAt: puzzleStartedAt, taskStartedAt: startedAt)
        }
        currentPuzzle = []
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
        return performance
    }

    private func runTask() async {
        guard let startedAt else { return }
        await wait(until: startedAt.addingTimeInterval(Self.restDuration))
        guard !Task.isCancelled else { return }

        for block in 1...Self.totalBlocks {
            blockNumber = block
            beginPhase("active", block: block)
            for puzzleInBlock in 1...Self.puzzlesPerBlock {
                guard !Task.isCancelled else { return }
                puzzleNumber = puzzleInBlock
                let points = Self.makePuzzle(level: level)
                currentPuzzle = points
                expectedPointIndex = 0
                currentPuzzleTaps = []
                activePuzzleCompleted = false
                activePuzzleErrors = 0
                activePuzzleRecorded = false
                let puzzleStart = Date.now
                puzzleStartedAt = puzzleStart
                await waitForPuzzle(until: puzzleStart.addingTimeInterval(Self.puzzleTimeLimit))
                guard !Task.isCancelled else { return }
                if !activePuzzleCompleted {
                    finishPuzzle(completed: false, startedAt: puzzleStart, taskStartedAt: startedAt)
                }
                currentPuzzle = []
                puzzleStartedAt = nil
            }
            finishCurrentPhase()
            beginPhase("rest", block: block)
            await wait(until: Date.now.addingTimeInterval(Self.restDuration))
            guard !Task.isCancelled else { return }
        }
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
    }

    private func waitForPuzzle(until deadline: Date) async {
        while !Task.isCancelled, !activePuzzleCompleted, Date.now < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func finishPuzzle(completed: Bool, startedAt: Date, taskStartedAt: Date) {
        guard let currentBlock = phases.last?.block,
              !currentPuzzle.isEmpty,
              !activePuzzleRecorded
        else { return }
        activePuzzleRecorded = true
        let duration = max(0, Date.now.timeIntervalSince(startedAt))
        puzzles.append(
            TrailPuzzleEvent(
                puzzleNumber: puzzles.count + 1,
                blockNumber: currentBlock,
                startLabel: currentPuzzle.first(where: { $0.order == 0 })?.label ?? "",
                expectedOrder: currentPuzzle.sorted { $0.order < $1.order }.map(\.label),
                points: currentPuzzle,
                onsetSeconds: startedAt.timeIntervalSince(taskStartedAt),
                durationSeconds: duration,
                completed: completed,
                completionReactionTimeMilliseconds: completed ? duration * 1_000 : nil,
                incorrectResponses: activePuzzleErrors,
                taps: currentPuzzleTaps
            )
        )
        if completed { completedPuzzleCount += 1 }
    }

    private func beginPhase(_ name: String, block: Int?) {
        finishCurrentPhase()
        let now = Date.now
        phase = name == "rest" ? .rest : .active
        phaseStartedAt = now
        phases.append(
            GoNoGoPhaseEvent(
                phase: name,
                block: block,
                startSeconds: startedAt.map { now.timeIntervalSince($0) } ?? 0,
                durationSeconds: 0
            )
        )
    }

    private func finishCurrentPhase() {
        guard let phaseStartedAt, let currentPhase = phases.indices.last else { return }
        phases[currentPhase].durationSeconds = max(0, Date.now.timeIntervalSince(phaseStartedAt))
        self.phaseStartedAt = nil
    }

    private func wait(until deadline: Date) async {
        while !Task.isCancelled, Date.now < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func makePerformance(completedAt: Date) -> TrailMakingTaskPerformance {
        let completed = puzzles.filter(\.completed)
        let completionTimes = completed.compactMap(\.completionReactionTimeMilliseconds)
        return TrailMakingTaskPerformance(
            taskType: "trailMaking",
            startedAt: startedAt ?? completedAt,
            completedAt: completedAt,
            durationSeconds: startedAt.map { completedAt.timeIntervalSince($0) } ?? 0,
            level: level,
            totalPuzzles: puzzles.count,
            completedPuzzles: completed.count,
            incorrectResponses: errorCount,
            averageCompletionTimeMilliseconds: completionTimes.isEmpty
                ? nil
                : completionTimes.reduce(0, +) / Double(completionTimes.count),
            percentComplete: puzzles.isEmpty ? 0 : Double(completed.count) / Double(puzzles.count) * 100,
            phases: phases,
            puzzles: puzzles
        )
    }

    private static func makePuzzle(level: TrailMakingLevel) -> [TrailPoint] {
        let canonicalOrder = level == .easy
            ? (1...10).map(String.init)
            : ["1", "A", "2", "B", "3", "C", "4", "D", "5", "E"]
        let order = canonicalOrder
        var locations: [(Double, Double)] = []
        for _ in 0..<order.count {
            var candidate: (Double, Double)?
            for _ in 0..<500 {
                let point = (Double.random(in: 0.12...0.88), Double.random(in: 0.16...0.84))
                if locations.allSatisfy({
                    hypot($0.0 - point.0, $0.1 - point.1) >= 0.18
                }) {
                    candidate = point
                    break
                }
            }
            if let candidate {
                locations.append(candidate)
            } else {
                let columns = 5
                let index = locations.count
                let column = index % columns
                let row = index / columns
                locations.append((0.12 + Double(column) * 0.19, 0.25 + Double(row) * 0.38))
            }
        }
        return order.enumerated().map { index, label in
            TrailPoint(label: label, order: index, x: locations[index].0, y: locations[index].1)
        }
    }
}

enum GoNoGoDifficulty: String, Codable, CaseIterable, Hashable, Identifiable {
    case easy
    case difficult

    var id: String { rawValue }

    var title: String {
        switch self {
        case .easy: "Easy"
        case .difficult: "Difficult"
        }
    }
}

enum GoNoGoResponse: String, Codable {
    case car
    case gas
    case brake
}

enum GoNoGoCondition: String, Codable {
    case greenRedIncongruent
    case redGreenIncongruent
    case redRedCongruent
    case greenGreenGo

    var leftIsGreen: Bool {
        self == .greenRedIncongruent || self == .greenGreenGo
    }

    var rightIsGreen: Bool {
        self == .redGreenIncongruent || self == .greenGreenGo
    }

    func expectedResponse(for difficulty: GoNoGoDifficulty) -> GoNoGoResponse? {
        switch (difficulty, self) {
        case (.easy, .greenGreenGo): .car
        case (.difficult, .greenGreenGo): .gas
        case (.difficult, .redRedCongruent): .brake
        case (.easy, .greenRedIncongruent),
             (.easy, .redGreenIncongruent),
             (.easy, .redRedCongruent),
             (.difficult, .greenRedIncongruent),
             (.difficult, .redGreenIncongruent):
            nil
        }
    }
}

struct GoNoGoPhaseEvent: Codable {
    let phase: String
    let block: Int?
    let startSeconds: Double
    var durationSeconds: Double
}

struct GoNoGoTrialEvent: Codable, Identifiable {
    var id: Int { trialNumber }
    let trialNumber: Int
    let blockNumber: Int
    let condition: GoNoGoCondition
    let expectedResponse: GoNoGoResponse?
    let onsetSeconds: Double
    var stimulusDurationSeconds: Double
    var responseType: GoNoGoResponse?
    var responseSeconds: Double?
    var reactionTimeMilliseconds: Double?
    var correct: Bool?

    var isGo: Bool {
        expectedResponse != nil || (expectedResponse == nil && condition == .greenGreenGo)
    }
}

struct CognitiveTaskPerformance: Codable {
    let taskType: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
    let totalTrials: Int
    let correctTrials: Int
    let goTrials: Int
    let noGoTrials: Int
    let averageReactionTimeMilliseconds: Double?
    let percentCorrect: Double
    let phases: [GoNoGoPhaseEvent]
    let trials: [GoNoGoTrialEvent]
    var difficulty: GoNoGoDifficulty? = nil
}

enum NBackLevel: Int, Codable, CaseIterable, Hashable, Identifiable {
    case one = 1
    case two = 2

    var id: Int { rawValue }

    var title: String {
        self == .one ? "One-back (Easy)" : "Two-back (Difficult)"
    }
}

struct NBackTrialEvent: Codable, Identifiable {
    var id: Int { trialNumber }
    let trialNumber: Int
    let blockNumber: Int
    let letter: String
    let nBackLetter: String?
    let isTarget: Bool
    let onsetSeconds: Double
    var stimulusDurationSeconds: Double
    var responseSeconds: Double?
    var reactionTimeMilliseconds: Double?
    var correct: Bool?
}

struct NBackTaskPerformance: Codable {
    let taskType: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
    let level: NBackLevel
    let totalTrials: Int
    let targetTrials: Int
    let correctTrials: Int
    let averageReactionTimeMilliseconds: Double?
    let percentCorrect: Double
    let phases: [GoNoGoPhaseEvent]
    let trials: [NBackTrialEvent]
}

@MainActor
final class NBackGameController: ObservableObject {
    static let totalBlocks = 4
    static let trialsPerBlock = 30
    static let restDuration: TimeInterval = 20
    static let blockDuration: TimeInterval = 30
    static let letterDuration: TimeInterval = 0.5
    static let interLetterInterval: TimeInterval = 0.5

    @Published private(set) var phase: GoNoGoPhase = .instructions
    @Published private(set) var blockNumber = 0
    @Published private(set) var currentLetter: String?
    @Published private(set) var initialRestMessageVisible = false
    @Published private(set) var trials: [NBackTrialEvent] = []
    @Published private(set) var performance: NBackTaskPerformance?

    private var startedAt: Date?
    private var phaseDeadline: Date?
    private var currentTrialIndex: Int?
    private var phases: [GoNoGoPhaseEvent] = []
    private var runner: Task<Void, Never>?
    private var initialRestMessageTask: Task<Void, Never>?
    private var level: NBackLevel = .one

    var scoreText: String {
        let scored = trials.filter { $0.correct != nil }
        guard !scored.isEmpty else { return "—" }
        let correct = scored.filter { $0.correct == true }.count
        return "\(Int((Double(correct) / Double(scored.count) * 100).rounded()))%"
    }

    var scoredTrialCount: Int {
        trials.filter { $0.correct != nil }.count
    }

    var isShowingLetter: Bool { currentLetter != nil }

    func start(level: NBackLevel) {
        guard phase == .instructions else { return }
        self.level = level
        startedAt = .now
        trials.removeAll()
        phases.removeAll()
        performance = nil
        initialRestMessageVisible = true
        initialRestMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.initialRestMessageVisible = false
        }
        beginPhase(.rest, block: nil, duration: Self.restDuration)
        runner = Task { [weak self] in
            await self?.runTask()
        }
    }

    func registerResponse() {
        guard phase == .active,
              currentLetter != nil,
              let currentTrialIndex,
              trials.indices.contains(currentTrialIndex),
              trials[currentTrialIndex].responseSeconds == nil,
              let startedAt
        else { return }
        let responseDate = Date.now
        trials[currentTrialIndex].responseSeconds = responseDate.timeIntervalSince(startedAt)
        trials[currentTrialIndex].reactionTimeMilliseconds = responseDate.timeIntervalSince(
            startedAt.addingTimeInterval(trials[currentTrialIndex].onsetSeconds)
        ) * 1_000
    }

    func stopEarly() -> NBackTaskPerformance? {
        guard phase == .rest || phase == .active else { return performance }
        runner?.cancel()
        runner = nil
        initialRestMessageTask?.cancel()
        initialRestMessageTask = nil
        initialRestMessageVisible = false
        currentLetter = nil
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
        return performance
    }

    private func runTask() async {
        guard let startedAt else { return }
        await wait(until: startedAt.addingTimeInterval(Self.restDuration))
        guard !Task.isCancelled else { return }

        for block in 1...Self.totalBlocks {
            blockNumber = block
            let blockStartedAt = Date.now
            let blockDeadline = blockStartedAt.addingTimeInterval(Self.blockDuration)
            beginPhase(.active, block: block, duration: Self.blockDuration)
            await runBlock(block, from: blockStartedAt, until: blockDeadline)
            guard !Task.isCancelled else { return }
            beginPhase(.rest, block: block, duration: Self.restDuration)
            await wait(until: Date.now.addingTimeInterval(Self.restDuration))
            guard !Task.isCancelled else { return }
        }

        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
    }

    private func runBlock(_ block: Int, from start: Date, until deadline: Date) async {
        let sequence = Self.makeSequence(level: level)
        for (offset, item) in sequence.enumerated() {
            let onset = start.addingTimeInterval(
                Double(offset) * (Self.letterDuration + Self.interLetterInterval)
            )
            guard onset.addingTimeInterval(Self.letterDuration) <= deadline else { break }
            await wait(until: onset)
            guard !Task.isCancelled else { return }
            let actualOnset = Date.now
            let trial = NBackTrialEvent(
                trialNumber: trials.count + 1,
                blockNumber: block,
                letter: item.letter,
                nBackLetter: item.nBackLetter,
                isTarget: item.isTarget,
                onsetSeconds: startedAt.map { actualOnset.timeIntervalSince($0) } ?? 0,
                stimulusDurationSeconds: 0,
                responseSeconds: nil,
                reactionTimeMilliseconds: nil,
                correct: nil
            )
            trials.append(trial)
            currentTrialIndex = trials.count - 1
            currentLetter = item.letter
            await wait(until: actualOnset.addingTimeInterval(Self.letterDuration))
            guard !Task.isCancelled else { return }
            currentLetter = nil
            if let currentTrialIndex, trials.indices.contains(currentTrialIndex) {
                let responded = trials[currentTrialIndex].responseSeconds != nil
                trials[currentTrialIndex].stimulusDurationSeconds = Self.letterDuration
                trials[currentTrialIndex].correct = item.isTarget ? responded : !responded
            }
            self.currentTrialIndex = nil
            await wait(until: onset.addingTimeInterval(Self.letterDuration + Self.interLetterInterval))
            guard !Task.isCancelled else { return }
        }
        await wait(until: deadline)
    }

    private func beginPhase(_ newPhase: GoNoGoPhase, block: Int?, duration: TimeInterval) {
        finishCurrentPhase()
        let now = Date.now
        phase = newPhase
        phaseDeadline = now.addingTimeInterval(duration)
        phases.append(
            GoNoGoPhaseEvent(
                phase: newPhase == .rest ? "rest" : "active",
                block: block,
                startSeconds: startedAt.map { now.timeIntervalSince($0) } ?? 0,
                durationSeconds: 0
            )
        )
    }

    private func finishCurrentPhase() {
        guard let phaseDeadline, let currentPhase = phases.indices.last else { return }
        phases[currentPhase].durationSeconds = max(
            0,
            Date.now.timeIntervalSince(
                startedAt?.addingTimeInterval(phases[currentPhase].startSeconds) ?? phaseDeadline
            )
        )
        self.phaseDeadline = nil
    }

    private func wait(until deadline: Date) async {
        while !Task.isCancelled, Date.now < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func makePerformance(completedAt: Date) -> NBackTaskPerformance {
        let scored = trials.filter { $0.correct != nil }
        let validReactionTimes = trials.compactMap { trial -> Double? in
            guard trial.isTarget, trial.correct == true else { return nil }
            return trial.reactionTimeMilliseconds
        }
        let duration = startedAt.map { completedAt.timeIntervalSince($0) } ?? 0
        return NBackTaskPerformance(
            taskType: "nBack",
            startedAt: startedAt ?? completedAt,
            completedAt: completedAt,
            durationSeconds: duration,
            level: level,
            totalTrials: scored.count,
            targetTrials: trials.filter(\.isTarget).count,
            correctTrials: scored.filter { $0.correct == true }.count,
            averageReactionTimeMilliseconds: validReactionTimes.isEmpty
                ? nil
                : validReactionTimes.reduce(0, +) / Double(validReactionTimes.count),
            percentCorrect: scored.isEmpty
                ? 0
                : Double(scored.filter { $0.correct == true }.count) / Double(scored.count) * 100,
            phases: phases,
            trials: trials
        )
    }

    private struct SequenceItem {
        let letter: String
        let nBackLetter: String?
        let isTarget: Bool
    }

    private static func makeSequence(level: NBackLevel) -> [SequenceItem] {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ").map(String.init)
        let possibleTargetIndices = Array(level.rawValue..<trialsPerBlock)
        let targetCount = Int((Double(trialsPerBlock) * 0.25).rounded())
        let targetIndices = Set(possibleTargetIndices.shuffled().prefix(targetCount))
        var sequence: [SequenceItem] = []
        for index in 0..<trialsPerBlock {
            let nBackLetter = index >= level.rawValue ? sequence[index - level.rawValue].letter : nil
            let isTarget = targetIndices.contains(index)
            let letter: String
            if isTarget, let nBackLetter {
                letter = nBackLetter
            } else {
                let choices = alphabet.filter { $0 != nBackLetter }
                letter = choices.randomElement() ?? "A"
            }
            sequence.append(SequenceItem(letter: letter, nBackLetter: nBackLetter, isTarget: isTarget))
        }
        return sequence
    }
}

@MainActor
final class GoNoGoGameController: ObservableObject {
    static let totalBlocks = 4
    static let restDuration: TimeInterval = 20
    static let blockDuration: TimeInterval = 30
    static let stimulusDuration: TimeInterval = 0.75
    static let interStimulusInterval: TimeInterval = 0.75

    @Published private(set) var phase: GoNoGoPhase = .instructions
    @Published private(set) var blockNumber = 0
    @Published private(set) var initialRestMessageVisible = false
    @Published private(set) var isShowingStimulus = false
    @Published private(set) var currentCondition: GoNoGoCondition?
    @Published private(set) var trials: [GoNoGoTrialEvent] = []
    @Published private(set) var performance: CognitiveTaskPerformance?

    private var startedAt: Date?
    private var phaseDeadline: Date?
    private var currentTrialIndex: Int?
    private var phases: [GoNoGoPhaseEvent] = []
    private var runner: Task<Void, Never>?
    private var initialRestMessageTask: Task<Void, Never>?
    private var difficulty: GoNoGoDifficulty = .easy

    var currentLeftGreen: Bool { currentCondition?.leftIsGreen ?? false }
    var currentRightGreen: Bool { currentCondition?.rightIsGreen ?? false }

    var scoreText: String {
        let scored = trials.filter { $0.correct != nil }
        guard !scored.isEmpty else { return "—" }
        let correct = scored.filter { $0.correct == true }.count
        return "\(Int((Double(correct) / Double(scored.count) * 100).rounded()))%"
    }

    var instructionTitle: String {
        switch phase {
        case .instructions: "Watch the stop lights"
        case .rest: "Rest"
        case .active: "Go-No-Go"
        case .complete: "Task complete"
        }
    }

    var phaseDescription: String {
        switch phase {
        case .instructions:
            difficulty == .easy
                ? "Tap the car only when BOTH lights are green. If just one light is green—or both are red—do not tap."
                : "Press GAS when both lights are green, press BRAKE when both lights are red, and do not respond when the lights mismatch."
        case .rest:
            "Relax and keep still. The next block will begin shortly."
        case .active:
            difficulty == .easy
                ? "Tap the car only for Green / Green. Hold still for all other light combinations."
                : "Green / Green: GAS. Red / Red: BRAKE. Mismatched lights: no response."
        case .complete:
            "Your Go-No-Go results are ready."
        }
    }

    func start(difficulty: GoNoGoDifficulty) {
        guard phase == .instructions else { return }
        self.difficulty = difficulty
        startedAt = .now
        phases.removeAll()
        trials.removeAll()
        performance = nil
        initialRestMessageVisible = true
        initialRestMessageTask?.cancel()
        initialRestMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.initialRestMessageVisible = false
        }
        beginPhase(.rest, block: nil, duration: Self.restDuration)
        runner = Task { [weak self] in
            await self?.runTask()
        }
    }

    func registerResponse(_ response: GoNoGoResponse) {
        guard phase == .active,
              isShowingStimulus,
              let currentTrialIndex,
              trials.indices.contains(currentTrialIndex),
              trials[currentTrialIndex].responseSeconds == nil,
              let startedAt,
              let trialStartedAt = trialStartDate
        else { return }

        let responseDate = Date.now
        let reactionTime = responseDate.timeIntervalSince(trialStartedAt)
        trials[currentTrialIndex].responseType = response
        trials[currentTrialIndex].responseSeconds = responseDate.timeIntervalSince(startedAt)
        trials[currentTrialIndex].reactionTimeMilliseconds = reactionTime * 1_000
    }

    func stopEarly() -> CognitiveTaskPerformance? {
        guard phase == .rest || phase == .active else { return performance }
        runner?.cancel()
        runner = nil
        initialRestMessageTask?.cancel()
        initialRestMessageTask = nil
        initialRestMessageVisible = false
        isShowingStimulus = false
        currentCondition = nil
        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
        return performance
    }

    private var trialStartDate: Date?

    private func runTask() async {
        guard let startedAt else { return }
        await wait(until: startedAt.addingTimeInterval(Self.restDuration))
        guard !Task.isCancelled else { return }

        for block in 1...Self.totalBlocks {
            blockNumber = block
            let blockStartedAt = Date.now
            let blockEndsAt = blockStartedAt.addingTimeInterval(Self.blockDuration)
            beginPhase(.active, block: block, duration: Self.blockDuration)
            await runBlock(block, from: blockStartedAt, until: blockEndsAt)
            guard !Task.isCancelled else { return }

            beginPhase(.rest, block: block, duration: Self.restDuration)
            await wait(until: Date.now.addingTimeInterval(Self.restDuration))
            guard !Task.isCancelled else { return }
        }

        finishCurrentPhase()
        performance = makePerformance(completedAt: .now)
        phase = .complete
    }

    private func runBlock(_ block: Int, from start: Date, until deadline: Date) async {
        var onsets: [Date] = []
        var onset = start
        while onset.addingTimeInterval(Self.stimulusDuration) <= deadline {
            onsets.append(onset)
            onset = onset.addingTimeInterval(Self.stimulusDuration + Self.interStimulusInterval)
        }
        let conditions = Self.balancedConditions(count: onsets.count, difficulty: difficulty)
        for (onset, condition) in zip(onsets, conditions) {
            await wait(until: onset)
            guard !Task.isCancelled else { return }
            let stimulusStartedAt = Date.now
            let trial = GoNoGoTrialEvent(
                trialNumber: trials.count + 1,
                blockNumber: block,
                condition: condition,
                expectedResponse: condition.expectedResponse(for: difficulty),
                onsetSeconds: startedAt.map { stimulusStartedAt.timeIntervalSince($0) } ?? 0,
                stimulusDurationSeconds: 0,
                responseType: nil,
                responseSeconds: nil,
                reactionTimeMilliseconds: nil,
                correct: nil
            )
            trials.append(trial)
            currentTrialIndex = trials.count - 1
            currentCondition = condition
            trialStartDate = stimulusStartedAt
            isShowingStimulus = true

            let stimulusEndsAt = stimulusStartedAt.addingTimeInterval(Self.stimulusDuration)
            await wait(until: stimulusEndsAt)
            guard !Task.isCancelled else { return }
            isShowingStimulus = false
            if let currentTrialIndex, trials.indices.contains(currentTrialIndex) {
                let response = trials[currentTrialIndex].responseSeconds != nil
                let expectedResponse = trials[currentTrialIndex].expectedResponse
                let actualResponse = trials[currentTrialIndex].responseType
                trials[currentTrialIndex].stimulusDurationSeconds = Self.stimulusDuration
                trials[currentTrialIndex].correct = expectedResponse.map { actualResponse == $0 } ?? !response
            }
            self.currentTrialIndex = nil
            currentCondition = nil
            trialStartDate = nil
        }
        await wait(until: deadline)
    }

    private func beginPhase(_ newPhase: GoNoGoPhase, block: Int?, duration: TimeInterval) {
        finishCurrentPhase()
        let now = Date.now
        phase = newPhase
        phaseDeadline = now.addingTimeInterval(duration)
        phases.append(
            GoNoGoPhaseEvent(
                phase: newPhase == .rest ? "rest" : "active",
                block: block,
                startSeconds: startedAt.map { now.timeIntervalSince($0) } ?? 0,
                durationSeconds: 0
            )
        )
    }

    private func finishCurrentPhase() {
        guard let phaseDeadline,
              let currentPhase = phases.indices.last
        else { return }
        phases[currentPhase].durationSeconds = max(
            0,
            Date.now.timeIntervalSince(
                startedAt?.addingTimeInterval(phases[currentPhase].startSeconds) ?? phaseDeadline
            )
        )
        self.phaseDeadline = nil
    }

    private func wait(until deadline: Date) async {
        while !Task.isCancelled, Date.now < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func makePerformance(completedAt: Date) -> CognitiveTaskPerformance {
        let scored = trials.filter { $0.correct != nil }
        let correctCount = scored.filter { $0.correct == true }.count
        let goTrials = trials.filter(\.isGo)
        let noGoTrials = trials.filter { !$0.isGo }
        let validReactionTimes = trials.compactMap { trial -> Double? in
            guard trial.isGo, trial.correct == true else { return nil }
            return trial.reactionTimeMilliseconds
        }
        let duration = startedAt.map { completedAt.timeIntervalSince($0) } ?? 0
        return CognitiveTaskPerformance(
            taskType: CognitiveTaskKind.goNoGo.rawValue,
            startedAt: startedAt ?? completedAt,
            completedAt: completedAt,
            durationSeconds: duration,
            totalTrials: scored.count,
            correctTrials: correctCount,
            goTrials: goTrials.count,
            noGoTrials: noGoTrials.count,
            averageReactionTimeMilliseconds: validReactionTimes.isEmpty
                ? nil
                : validReactionTimes.reduce(0, +) / Double(validReactionTimes.count),
            percentCorrect: scored.isEmpty ? 0 : Double(correctCount) / Double(scored.count) * 100,
            phases: phases,
            trials: trials,
            difficulty: difficulty
        )
    }

    private static func balancedConditions(
        count: Int,
        difficulty: GoNoGoDifficulty
    ) -> [GoNoGoCondition] {
        guard count > 0 else { return [] }
        let goCount = count / 2 + (count.isMultiple(of: 2) || Bool.random() ? 0 : 1)
        var conditions: [GoNoGoCondition] = []
        switch difficulty {
        case .easy:
            conditions += Array(repeating: .greenGreenGo, count: goCount)
            conditions += distributedConditions(
                [.greenRedIncongruent, .redGreenIncongruent, .redRedCongruent],
                count: count - goCount
            )
        case .difficult:
            conditions += balancedPair(.greenGreenGo, .redRedCongruent, count: goCount)
            conditions += balancedPair(
                .greenRedIncongruent,
                .redGreenIncongruent,
                count: count - goCount
            )
        }
        return conditions.shuffled()
    }

    private static func balancedPair(
        _ first: GoNoGoCondition,
        _ second: GoNoGoCondition,
        count: Int
    ) -> [GoNoGoCondition] {
        let firstCount = count / 2 + (count.isMultiple(of: 2) || Bool.random() ? 0 : 1)
        return Array(repeating: first, count: firstCount)
            + Array(repeating: second, count: count - firstCount)
    }

    private static func distributedConditions(
        _ candidates: [GoNoGoCondition],
        count: Int
    ) -> [GoNoGoCondition] {
        let order = candidates.shuffled()
        return (0..<count).map { order[$0 % order.count] }
    }
}

enum CognitiveTaskKind: String, CaseIterable, Hashable, Identifiable {
    case goNoGo
    case nBack
    case memory
    case trailMaking

    var id: String { rawValue }

    var title: String {
        switch self {
        case .goNoGo: "Go-No-Go"
        case .nBack: "N-back"
        case .memory: "Memory"
        case .trailMaking: "Trails"
        }
    }

    var subtitle: String {
        switch self {
        case .goNoGo: "Focus and response control"
        case .nBack: "Track a sequence of letters"
        case .memory: "Remember a group of numbers"
        case .trailMaking: "Connect numbers and letters in order"
        }
    }

    var description: String {
        switch self {
        case .goNoGo:
            "Watch the two traffic lights. Respond when both lights are green, and hold back if either light is red."
        case .nBack:
            "Follow a stream of letters and respond when the current letter matches the one shown one or two places earlier."
        case .memory:
            "Study a short group of numbers. When a number appears later, decide whether it was in the group."
        case .trailMaking:
            "Connect ten randomly placed points in order. Difficult mode alternates between numbers and letters."
        }
    }

    var imageIndex: Int {
        switch self {
        case .goNoGo: 0
        case .nBack: 1
        case .memory: 2
        case .trailMaking: 3
        }
    }

    var availability: String {
        switch self {
        case .goNoGo, .nBack, .memory, .trailMaking: "Available"
        }
    }
}

struct CognitiveTaskSelectionScreen: View {
    let profileName: String
    let device: CaptureDevice?
    var isDebugMode = false
    let onSelect: (CognitiveTaskKind) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Choose a task")
                            .font(.largeTitle.bold())
                        ProfileNameLabel(name: profileName, suffix: isDebugMode
                                         ? " · cognitive tasks without a device"
                                         : " · \(device?.title ?? "Device unavailable")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if !isDebugMode, let device {
                        DeviceBatteryStatusView(device: device)
                    }

                    Text(isDebugMode
                         ? "Choose a cognitive game. The results will be saved under this profile."
                         : "Choose a cognitive game to play while brain activity is recorded.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(CognitiveTaskKind.allCases) { task in
                        Button {
                            onSelect(task)
                        } label: {
                            taskCard(task)
                        }
                        .buttonStyle(.plain)
                        .opacity(1)
                    }

                    Text(isDebugMode
                         ? "Task timing, accuracy, and reaction times are saved to this profile. No device data is collected."
                         : "Task events and performance are saved with the device recording.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 4)
                }
                .padding()
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Cognitive tasks")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func taskCard(_ task: CognitiveTaskKind) -> some View {
        HStack(spacing: 14) {
            CognitiveTaskArtwork(index: task.imageIndex)
                .frame(width: 116, height: 116)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(task.title)
                        .font(.headline)
                    Spacer(minLength: 3)
                    Text(task.availability)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(task != .memory ? AppPalette.green : AppPalette.cyan)
                }
                Text(task.subtitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppPalette.cyan)
                Text(task.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(4)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct GoNoGoDifficultySelectionScreen: View {
    let profileName: String
    let device: CaptureDevice?
    var isDebugMode = false
    let onSelect: (GoNoGoDifficulty) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose your level")
                        .font(.largeTitle.bold())
                    ProfileNameLabel(name: profileName, suffix: isDebugMode
                                     ? " · cognitive tasks without a device"
                                     : " · \(device?.title ?? "Device unavailable")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if !isDebugMode, let device {
                        DeviceBatteryStatusView(device: device)
                    }

                    Text("Choose the version that feels right for you. In both versions, respond to the lights according to the instructions.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(GoNoGoDifficulty.allCases) { difficulty in
                        Button {
                            onSelect(difficulty)
                        } label: {
                            VStack(alignment: .leading, spacing: 11) {
                                HStack {
                                    Text(difficulty.title)
                                        .font(.title2.bold())
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                                Text(difficulty == .easy
                                     ? "Tap the car for Green / Green. Do not tap for every other light combination."
                                     : "Press GAS for Green / Green, BRAKE for Red / Red, and do not respond when the lights mismatch.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                Label(
                                    difficulty == .easy
                                        ? "One response: tap the car"
                                        : "Two responses: gas and brake pedals",
                                    systemImage: difficulty == .easy ? "car.fill" : "rectangle.split.2x1"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppPalette.cyan)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(AppPalette.cyan.opacity(0.25), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Go-No-Go level")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct GoNoGoDebugExport: Codable {
    let formatVersion: Int
    let debugRun: Bool
    let taskPerformance: CognitiveTaskPerformance
}

struct GoNoGoTaskScreen: View {
    let profileID: UUID?
    let participantSessionID: UUID?
    let profileName: String
    let device: CaptureDevice?
    let qualityPassed: Bool
    let qualityWarning: String
    let isDebugMode: Bool
    let difficulty: GoNoGoDifficulty
    var runAnotherScan: () -> Void = {}
    var returnWelcome: () -> Void = {}

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingSession.startedAt) private var allSessions: [RecordingSession]
    @StateObject private var game = GoNoGoGameController()
    @StateObject private var recording = QuickSessionController()
    @State private var didPersistResults = false
    @State private var debugExportPath: String?
    @State private var persistenceError: String?

    private var taskHistory: [CognitiveTaskPerformance] {
        guard let profileID, let participantSessionID else { return [] }
        return allSessions
            .filter {
                $0.profileID == profileID &&
                    $0.participantSessionID == participantSessionID &&
                $0.cognitiveTask?.taskType == CognitiveTaskKind.goNoGo.rawValue &&
                $0.cognitiveTask?.difficulty == difficulty
            }
            .sorted { $0.startedAt < $1.startedAt }
            .compactMap(\.cognitiveTask)
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            Group {
                switch game.phase {
                case .instructions:
                    instructions
                case .rest, .active:
                    gameBoard
                case .complete:
                    results
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Go-No-Go")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: game.phase) { _, phase in
            if phase == .complete, let performance = game.performance {
                persist(performance)
            }
        }
        .onChange(of: recording.savedSessionID) { _, sessionID in
            if sessionID != nil {
                didPersistResults = true
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            guard !didPersistResults,
                  let performance = game.stopEarly()
            else { return }
            persist(performance)
        }
    }

    private var instructions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CognitiveTaskArtwork(index: CognitiveTaskKind.goNoGo.imageIndex)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityLabel("Go-No-Go traffic light game illustration")

                Text("Go-No-Go")
                    .font(.largeTitle.bold())
                Text("\(difficulty.title) level")
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                ProfileNameLabel(name: profileName, suffix: isDebugMode
                                 ? " · cognitive tasks without a device"
                                 : " · \(device?.title ?? "Device")")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.cyan)

                Text(difficulty == .easy
                     ? "Watch both stop lights. Tap the car only when BOTH lights are green. If only one light is green, do not tap. If both lights are red, do not tap."
                     : "Watch both stop lights. Press the gas pedal when BOTH lights are green. Press the brake pedal when BOTH lights are red. If one light is green and the other is red, do not respond.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    if difficulty == .easy {
                        conditionRow(leftGreen: true, rightGreen: true, label: "Green / Green — GO: tap the car")
                        conditionRow(leftGreen: true, rightGreen: false, label: "Green / Red — NO-GO: do not tap")
                        conditionRow(leftGreen: false, rightGreen: true, label: "Red / Green — NO-GO: do not tap")
                        conditionRow(leftGreen: false, rightGreen: false, label: "Red / Red — NO-GO: do not tap")
                    } else {
                        conditionRow(leftGreen: true, rightGreen: true, label: "Green / Green — GO: press GAS (left)")
                        conditionRow(leftGreen: false, rightGreen: false, label: "Red / Red — GO: press BRAKE (right)")
                        conditionRow(leftGreen: true, rightGreen: false, label: "Green / Red — NO-GO: no response")
                        conditionRow(leftGreen: false, rightGreen: true, label: "Red / Green — NO-GO: no response")
                    }
                }
                .padding()
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))

                if !isDebugMode, let device {
                    DeviceBatteryStatusView(device: device)
                    Text("\(device.subtitle) recording will be saved with your responses and results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !qualityPassed, !qualityWarning.isEmpty {
                        Label(qualityWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                    }
                } else {
                    Text("Task timing, accuracy, and reaction times will be saved to this profile. No device data will be collected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = recording.errorMessage ?? persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button(action: startGame) {
                    Label("Start Game", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            }
            .padding(22)
        }
    }

    private var gameBoard: some View {
        VStack(spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(game.instructionTitle)
                        .font(.title.bold())
                    Text(game.phase == .rest
                         ? "Rest before block \(min(game.blockNumber + 1, GoNoGoGameController.totalBlocks)) of \(GoNoGoGameController.totalBlocks)"
                         : "Block \(game.blockNumber) of \(GoNoGoGameController.totalBlocks)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("Correct")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(game.scoreText)
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(AppPalette.cyan)
                }
            }

            if let device {
                DeviceBatteryStatusView(device: device)
            }

            Text(game.phase == .rest && game.initialRestMessageVisible
                 ? "The game will begin with a 20-second rest period. Please remain still."
                 : game.phaseDescription)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.3), value: game.initialRestMessageVisible)

            HStack(spacing: 22) {
                TrafficLight(
                    isGreen: game.currentLeftGreen,
                    isActive: game.isShowingStimulus
                )
                TrafficLight(
                    isGreen: game.currentRightGreen,
                    isActive: game.isShowingStimulus
                )
            }
            .opacity(game.phase == .active ? 1 : 0.45)
            .frame(maxWidth: .infinity)

            if difficulty == .easy {
                Button {
                    game.registerResponse(.car)
                } label: {
                    Image(systemName: "car.fill")
                        .font(.system(size: 72, weight: .semibold))
                        .foregroundStyle(game.isShowingStimulus ? .white : .secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 130)
                        .background(game.isShowingStimulus ? AppPalette.cyan.opacity(0.25) : AppPalette.card,
                                    in: RoundedRectangle(cornerRadius: 24))
                        .overlay(RoundedRectangle(cornerRadius: 24).stroke(
                            game.isShowingStimulus ? AppPalette.cyan : AppPalette.card,
                            lineWidth: 2
                        ))
                }
                .buttonStyle(.plain)
                .disabled(!game.isShowingStimulus)
                .accessibilityLabel("Tap the car for the Go condition")
            } else {
                HStack(spacing: 18) {
                    PedalButton(
                        title: "GAS",
                        symbol: "arrow.up",
                        tint: AppPalette.green,
                        isEnabled: game.isShowingStimulus
                    ) {
                        game.registerResponse(.gas)
                    }
                    PedalButton(
                        title: "BRAKE",
                        symbol: "stop.fill",
                        tint: .red,
                        isEnabled: game.isShowingStimulus
                    ) {
                        game.registerResponse(.brake)
                    }
                }
            }

            Text("Trials completed: \(game.trials.filter { $0.correct != nil }.count)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !qualityPassed && !qualityWarning.isEmpty {
                Text("Recording with a signal-quality warning.")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
            }

            Spacer(minLength: 0)
        }
        .padding(22)
    }

    private var results: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58))
                    .foregroundStyle(AppPalette.green)
                Text("Go-No-Go complete")
                    .font(.largeTitle.bold())
                if isDebugMode {
                    Text("Cognitive task completed without a device")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(device?.subtitle ?? "Cognitive task") data and task events have been saved.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if let performance = game.performance {
                    Text("\(performance.difficulty?.title ?? difficulty.title) level")
                        .font(.headline)
                        .foregroundStyle(AppPalette.cyan)
                    HStack(spacing: 12) {
                        resultCard(
                            title: "Average reaction",
                            value: performance.averageReactionTimeMilliseconds.map {
                                String(format: "%.0f ms", $0)
                            } ?? "—"
                        )
                        resultCard(
                            title: "Correct",
                            value: String(format: "%.0f%%", performance.percentCorrect)
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Task details")
                            .font(.headline)
                        resultLine("Completed trials", value: "\(performance.totalTrials)")
                        resultLine("Correct responses", value: "\(performance.correctTrials)")
                        resultLine("Go trials", value: "\(performance.goTrials)")
                        resultLine("No-Go trials", value: "\(performance.noGoTrials)")
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))

                    sessionTrend(for: performance)
                }

                TaskGLMSummaryView(
                    analysis: recording.taskGLMAnalysis,
                    errorMessage: recording.taskGLMAnalysisError,
                    device: device,
                    isDeviceFree: isDebugMode
                )

                if let debugExportPath {
                    Text("Results saved for \(debugExportPath).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let error = recording.errorMessage ?? persistenceError {
                    Label("Results are visible, but saving failed: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PostScanNavigationActions(
                    runAnotherScan: isDebugMode ? nil : runAnotherScan,
                    returnWelcome: returnWelcome
                )
            }
            .padding(22)
        }
    }

    private func conditionRow(leftGreen: Bool, rightGreen: Bool, label: String) -> some View {
        HStack(spacing: 12) {
            TrafficLight(isGreen: leftGreen, width: 42)
            TrafficLight(isGreen: rightGreen, width: 42)
            Text(label)
                .font(.caption.weight(.medium))
            Spacer(minLength: 0)
        }
    }

    private func resultCard(title: String, value: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func resultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func sessionTrend(for performance: CognitiveTaskPerformance) -> some View {
        let previous = taskHistory.filter { $0.startedAt < performance.startedAt }
        VStack(alignment: .leading, spacing: 8) {
            Text("Change across \(difficulty.title.lowercased()) Go-No-Go tasks in this session")
                .font(.headline)
            if let baseline = previous.first {
                if let initialRT = baseline.averageReactionTimeMilliseconds,
                   let currentRT = performance.averageReactionTimeMilliseconds {
                    let delta = currentRT - initialRT
                    resultLine(
                        "Reaction time vs first task",
                        value: String(format: "%+.0f ms", delta)
                    )
                }
                resultLine(
                    "Accuracy vs first task",
                    value: String(format: "%+.1f percentage points", performance.percentCorrect - baseline.percentCorrect)
                )
                Text("\(previous.count + 1) Go-No-Go task\(previous.count == 0 ? "" : "s") recorded in this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("This is the first Go-No-Go task in this session; it will be the reference for future tasks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func startGame() {
        persistenceError = nil
        if !isDebugMode {
            guard let profileID, let participantSessionID, let device else {
                persistenceError = "The selected profile, session, or recording device is unavailable."
                return
            }
            recording.start(
                device: device,
                profileID: profileID,
                participantSessionID: participantSessionID,
                profileName: profileName,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                modelContext: modelContext,
                duration: 0,
                taskName: "go-no-go"
            )
            guard recording.isRunning else { return }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        game.start(difficulty: difficulty)
    }

    private func persist(_ performance: CognitiveTaskPerformance) {
        guard !didPersistResults else { return }
        didPersistResults = true
        if isDebugMode {
            do {
                guard let profileID, let participantSessionID else {
                    throw NSError(
                        domain: "fNIIRSRecordIRCognitiveTasks",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Select a profile before saving cognitive task results."]
                    )
                }
                try saveCognitiveOnlySession(
                    performance: performance,
                    taskKind: .goNoGo,
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    startedAt: performance.startedAt,
                    durationSeconds: performance.durationSeconds,
                    modelContext: modelContext
                )
                debugExportPath = profileName
            } catch {
                persistenceError = "The debug task results could not be saved: \(error.localizedDescription)"
            }
        } else {
            recording.stopWithCognitiveTask(performance)
            if let errorMessage = recording.errorMessage {
                persistenceError = errorMessage
            }
        }
    }

    private func saveDebugExport(_ performance: CognitiveTaskPerformance) throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = documents.appendingPathComponent("fNIIRSDebugTasks", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("go-no-go-\(UUID().uuidString).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(
            GoNoGoDebugExport(formatVersion: 1, debugRun: true, taskPerformance: performance)
        ).write(to: url, options: .atomic)
        return url
    }
}

struct NBackLevelSelectionScreen: View {
    let profileName: String
    let device: CaptureDevice?
    var isDebugMode = false
    let onSelect: (NBackLevel) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose your N-back level")
                        .font(.largeTitle.bold())
                    ProfileNameLabel(name: profileName, suffix: isDebugMode
                                     ? " · cognitive tasks without a device"
                                     : " · \(device?.title ?? "Device unavailable")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !isDebugMode, let device {
                        DeviceBatteryStatusView(device: device)
                    }
                    Text("Respond when the letter matches the letter shown N positions earlier. About one in four letters is a target.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(NBackLevel.allCases) { level in
                        Button {
                            onSelect(level)
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(level.title)
                                        .font(.title2.bold())
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                                Text(level == .one
                                     ? "Respond when the current letter matches the immediately previous letter."
                                     : "Respond when the current letter matches the letter from two positions earlier.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(AppPalette.cyan.opacity(0.25), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("N-back level")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NBackDebugExport: Codable {
    let formatVersion: Int
    let debugRun: Bool
    let taskPerformance: NBackTaskPerformance
}

struct NBackTaskScreen: View {
    let profileID: UUID?
    let participantSessionID: UUID?
    let profileName: String
    let device: CaptureDevice?
    let qualityPassed: Bool
    let qualityWarning: String
    let isDebugMode: Bool
    let level: NBackLevel
    var runAnotherScan: () -> Void = {}
    var returnWelcome: () -> Void = {}

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingSession.startedAt) private var allSessions: [RecordingSession]
    @StateObject private var game = NBackGameController()
    @StateObject private var recording = QuickSessionController()
    @State private var didPersistResults = false
    @State private var debugExportPath: String?
    @State private var persistenceError: String?

    private var taskHistory: [NBackTaskPerformance] {
        guard let profileID, let participantSessionID else { return [] }
        return allSessions
            .filter {
                $0.profileID == profileID &&
                    $0.participantSessionID == participantSessionID &&
                    $0.nBackTask?.level == level
            }
            .sorted { $0.startedAt < $1.startedAt }
            .compactMap(\.nBackTask)
            .filter { $0.level == level }
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            Group {
                switch game.phase {
                case .instructions:
                    instructions
                case .rest, .active:
                    gameBoard
                case .complete:
                    results
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("N-back")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: game.phase) { _, phase in
            if phase == .complete, let performance = game.performance {
                persist(performance)
            }
        }
        .onChange(of: recording.savedSessionID) { _, sessionID in
            if sessionID != nil { didPersistResults = true }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            guard !didPersistResults, let performance = game.stopEarly() else { return }
            persist(performance)
        }
    }

    private var instructions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CognitiveTaskArtwork(index: CognitiveTaskKind.nBack.imageIndex)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityLabel("N-back task illustration")
                Text("N-back")
                    .font(.largeTitle.bold())
                Text(level.title)
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(level == .one
                     ? "Watch the letters. Tap when the current letter matches the one you just saw. Do not tap when it is different."
                     : "Watch the letters. Tap when the current letter matches the one shown before the last letter. Do not tap when it is different.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Example")
                        .font(.headline)
                    Text(level == .one
                         ? "A – B – A – C – C (tap) – D – A – A (tap)"
                         : "A – B – A (tap) – C – D – A – D (tap) – A (tap)")
                        .font(.subheadline.monospaced())
                        .foregroundStyle(AppPalette.cyan)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))

                if !isDebugMode, let device {
                    DeviceBatteryStatusView(device: device)
                    Text("Brain-signal recording will be saved with your responses and results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !qualityPassed && !qualityWarning.isEmpty {
                        Label(qualityWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                    }
                } else {
                    Text("Task timing, accuracy, and reaction times are saved to this profile. No device data is collected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = recording.errorMessage ?? persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }

                Button(action: startGame) {
                    Label("Start N-back", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            }
            .padding(22)
        }
    }

    private var gameBoard: some View {
        VStack(spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(game.phase == .rest ? "Rest" : "N-back")
                        .font(.title.bold())
                    Text(game.phase == .rest
                         ? "Rest before block \(min(game.blockNumber + 1, NBackGameController.totalBlocks)) of \(NBackGameController.totalBlocks)"
                         : "\(level.title) · Block \(game.blockNumber) of \(NBackGameController.totalBlocks)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("Accuracy")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(game.scoreText)
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(AppPalette.cyan)
                }
            }

            if let device {
                DeviceBatteryStatusView(device: device)
            }

            Text(game.phase == .rest && game.initialRestMessageVisible
                 ? "The task begins with a 20-second rest period. Please remain still."
                 : game.phase == .rest ? "Relax and keep still. The next block begins shortly."
                 : "Tap the letter only when it matches \(level.rawValue) back.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .animation(.easeInOut(duration: 0.3), value: game.initialRestMessageVisible)

            Button(action: game.registerResponse) {
                Text(game.currentLetter ?? "")
                    .font(.system(size: 110, weight: .bold, design: .rounded))
                    .foregroundStyle(game.isShowingLetter ? .white : .clear)
                    .frame(maxWidth: .infinity)
                    .frame(height: 210)
                    .background(game.isShowingLetter ? AppPalette.cyan.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 24))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24)
                            .stroke(game.isShowingLetter ? AppPalette.cyan.opacity(0.7) : .clear, lineWidth: 2)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!game.isShowingLetter)
            .accessibilityLabel(game.currentLetter.map { "Respond to letter \($0)" } ?? "Waiting for next letter")

            Text("Tap the letter when it matches \(level.rawValue) back.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Trials completed: \(game.scoredTrialCount)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !qualityPassed && !qualityWarning.isEmpty {
                Text("Recording with a signal-quality warning.")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
    }

    private var results: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58))
                    .foregroundStyle(AppPalette.green)
                Text("N-back complete")
                    .font(.largeTitle.bold())
                Text(level.title)
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(isDebugMode
                     ? "Cognitive task completed without a device"
                     : "\(device?.subtitle ?? "Device") data and N-back trial events have been saved.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                if let performance = game.performance {
                    HStack(spacing: 12) {
                        resultCard(
                            title: "Accuracy",
                            value: String(format: "%.0f%%", performance.percentCorrect)
                        )
                        resultCard(
                            title: "Average target reaction",
                            value: performance.averageReactionTimeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                        )
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Task details").font(.headline)
                        resultLine("Completed trials", value: "\(performance.totalTrials)")
                        resultLine("Target trials", value: "\(performance.targetTrials)")
                        resultLine("Correct responses", value: "\(performance.correctTrials)")
                        resultLine("Task duration", value: String(format: "%.0f seconds", performance.durationSeconds))
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
                    sessionTrend(for: performance)
                }
                TaskGLMSummaryView(
                    analysis: recording.taskGLMAnalysis,
                    errorMessage: recording.taskGLMAnalysisError,
                    device: device,
                    isDeviceFree: isDebugMode
                )
                if let debugExportPath {
                    Text("Results saved for \(debugExportPath).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let error = recording.errorMessage ?? persistenceError {
                    Label("Results are visible, but saving failed: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PostScanNavigationActions(
                    runAnotherScan: isDebugMode ? nil : runAnotherScan,
                    returnWelcome: returnWelcome
                )
            }
            .padding(22)
        }
    }

    private func resultCard(title: String, value: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func resultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func sessionTrend(for performance: NBackTaskPerformance) -> some View {
        let previous = taskHistory.filter { $0.startedAt < performance.startedAt }
        VStack(alignment: .leading, spacing: 8) {
            Text("Change across \(level.title.lowercased()) tasks in this session")
                .font(.headline)
            if let baseline = previous.first {
                resultLine(
                    "Accuracy vs first task",
                    value: String(format: "%+.1f percentage points", performance.percentCorrect - baseline.percentCorrect)
                )
                if let firstRT = baseline.averageReactionTimeMilliseconds,
                   let currentRT = performance.averageReactionTimeMilliseconds {
                    resultLine("Reaction vs first task", value: String(format: "%+.0f ms", currentRT - firstRT))
                }
                Text("\(previous.count + 1) tasks at this level recorded in the session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("This is the first N-back task at this level in this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func startGame() {
        persistenceError = nil
        if !isDebugMode {
            guard let profileID, let participantSessionID, let device else {
                persistenceError = "The selected profile, session, or recording device is unavailable."
                return
            }
            recording.start(
                device: device,
                profileID: profileID,
                participantSessionID: participantSessionID,
                profileName: profileName,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                modelContext: modelContext,
                duration: 0,
                taskName: "n-back"
            )
            guard recording.isRunning else { return }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        game.start(level: level)
    }

    private func persist(_ performance: NBackTaskPerformance) {
        guard !didPersistResults else { return }
        didPersistResults = true
        if isDebugMode {
            do {
                guard let profileID, let participantSessionID else {
                    throw NSError(
                        domain: "fNIIRSRecordIRCognitiveTasks",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Select a profile before saving cognitive task results."]
                    )
                }
                try saveCognitiveOnlySession(
                    performance: performance,
                    taskKind: .nBack,
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    startedAt: performance.startedAt,
                    durationSeconds: performance.durationSeconds,
                    modelContext: modelContext
                )
                debugExportPath = profileName
            } catch {
                persistenceError = "The debug N-back results could not be saved: \(error.localizedDescription)"
            }
        } else {
            recording.stopWithNBackTask(performance)
            if let errorMessage = recording.errorMessage { persistenceError = errorMessage }
        }
    }
}

struct MemoryLevelSelectionScreen: View {
    let profileName: String
    let device: CaptureDevice?
    var isDebugMode = false
    let onSelect: (MemoryLevel) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose your Memory level")
                        .font(.largeTitle.bold())
                    ProfileNameLabel(name: profileName, suffix: isDebugMode
                                     ? " · cognitive tasks without a device"
                                     : " · \(device?.title ?? "Device unavailable")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !isDebugMode, let device {
                        DeviceBatteryStatusView(device: device)
                    }
                    Text("Remember five objects, then identify them in a rapid sequence of test objects.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(MemoryLevel.allCases) { level in
                        Button {
                            onSelect(level)
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(level.title)
                                        .font(.title2.bold())
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                                Text(level == .easy
                                     ? "Study five unique letters and numbers. Tap a test item if it was in the study set."
                                     : "Study five colored shapes. A test item is a match only when BOTH its shape and color match.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(AppPalette.cyan.opacity(0.25), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Memory level")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MemoryDebugExport: Codable {
    let formatVersion: Int
    let debugRun: Bool
    let taskPerformance: MemoryTaskPerformance
}

struct MemoryTaskScreen: View {
    let profileID: UUID?
    let participantSessionID: UUID?
    let profileName: String
    let device: CaptureDevice?
    let qualityPassed: Bool
    let qualityWarning: String
    let isDebugMode: Bool
    let level: MemoryLevel
    var runAnotherScan: () -> Void = {}
    var returnWelcome: () -> Void = {}

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingSession.startedAt) private var allSessions: [RecordingSession]
    @StateObject private var game = MemoryGameController()
    @StateObject private var recording = QuickSessionController()
    @State private var didPersistResults = false
    @State private var debugExportPath: String?
    @State private var persistenceError: String?

    private var taskHistory: [MemoryTaskPerformance] {
        guard let profileID, let participantSessionID else { return [] }
        return allSessions
            .filter {
                $0.profileID == profileID &&
                    $0.participantSessionID == participantSessionID &&
                    $0.memoryTask?.level == level
            }
            .sorted { $0.startedAt < $1.startedAt }
            .compactMap(\.memoryTask)
            .filter { $0.level == level }
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            Group {
                switch game.phase {
                case .instructions:
                    instructions
                case .rest, .active:
                    gameBoard
                case .complete:
                    results
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: game.phase) { _, phase in
            if phase == .complete, let performance = game.performance {
                persist(performance)
            }
        }
        .onChange(of: recording.savedSessionID) { _, sessionID in
            if sessionID != nil { didPersistResults = true }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            guard !didPersistResults, let performance = game.stopEarly() else { return }
            persist(performance)
        }
    }

    private var instructions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CognitiveTaskArtwork(index: CognitiveTaskKind.memory.imageIndex)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityLabel("Memory task illustration")
                Text("Memory")
                    .font(.largeTitle.bold())
                Text(level == .easy ? "Easy · Letters and numbers" : "Difficult · Colored shapes")
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(level == .easy
                     ? "Study the letters and numbers in the box. When individual items appear, tap an item if you remember seeing it. Do not tap if it was not in the set."
                     : "Study the colored shapes in the box. When individual shapes appear, tap only if both the shape and its color were in the set.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)

                if !isDebugMode, let device {
                    DeviceBatteryStatusView(device: device)
                    Text("Brain-signal recording will be saved with your responses and results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !qualityPassed && !qualityWarning.isEmpty {
                        Label(qualityWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                    }
                } else {
                    Text("Task timing, accuracy, and reaction times are saved to this profile. No device data is collected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = recording.errorMessage ?? persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }
                Button(action: startGame) {
                    Label("Start Memory Game", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            }
            .padding(22)
        }
    }

    private var gameBoard: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(stageTitle)
                        .font(.title.bold())
                    Text(game.phase == .rest
                         ? "Rest before block \(min(game.blockNumber + 1, MemoryGameController.totalBlocks)) of \(MemoryGameController.totalBlocks)"
                         : "\(level.title) · Block \(game.blockNumber) of \(MemoryGameController.totalBlocks)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("Accuracy")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(game.scoreText)
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(AppPalette.cyan)
                }
            }
            if let device { DeviceBatteryStatusView(device: device) }
            Text(game.phase == .rest && game.initialRestMessageVisible
                 ? "The task begins with a 20-second rest period. Please remain still."
                 : instructionText)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(minHeight: 42)
                .animation(.easeInOut(duration: 0.3), value: game.initialRestMessageVisible)

            Group {
                switch game.phase {
                case .rest:
                    memoryBox {
                        Text("Rest")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                case .active:
                    switch game.stage {
                    case .study:
                        memoryBox {
                            HStack(spacing: 12) {
                                ForEach(game.studyObjects) { object in
                                    MemoryObjectView(object: object, size: 48)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    case .delay:
                        memoryBox {
                            Color.clear
                        }
                    case .recall:
                        Button(action: game.registerResponse) {
                            memoryBox {
                                if let currentObject = game.currentObject {
                                    MemoryObjectView(object: currentObject, size: 104)
                                } else {
                                    Color.clear
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(!game.isShowingRecallObject)
                        .accessibilityLabel(game.currentObject.map {
                            "Respond to \($0.text ?? "\($0.color?.rawValue ?? "") \($0.shape?.rawValue ?? "shape")")"
                        } ?? "Wait for the next object")
                    case .rest:
                        memoryBox { Color.clear }
                    }
                case .instructions, .complete:
                    EmptyView()
                }
            }

            Text(game.phase == .active && game.stage == .recall
                 ? "Tap if this object was in the study set."
                 : "Trials completed: \(game.scoredTrialCount)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !qualityPassed && !qualityWarning.isEmpty {
                Text("Recording with a signal-quality warning.")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
    }

    private var stageTitle: String {
        guard game.phase == .active else { return "Rest" }
        return switch game.stage {
        case .rest: "Rest"
        case .study: "Memorize"
        case .delay: "Get ready"
        case .recall: "Recall"
        }
    }

    private var instructionText: String {
        guard game.phase == .active else { return "Relax and keep still. The next block begins shortly." }
        return switch game.stage {
        case .rest: "Relax and keep still."
        case .study: "Remember all five objects."
        case .delay: "Keep the objects in mind."
        case .recall: level == .easy
            ? "Tap if this letter or number was in the study set."
            : "Tap only if both shape and color match an object in the study set."
        }
    }

    private func memoryBox<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity)
            .frame(height: 190)
            .background(AppPalette.card.opacity(0.65), in: RoundedRectangle(cornerRadius: 22))
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(AppPalette.cyan.opacity(0.55), lineWidth: 2)
            )
            .accessibilityElement(children: .combine)
    }

    private var results: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58))
                    .foregroundStyle(AppPalette.green)
                Text("Memory game complete")
                    .font(.largeTitle.bold())
                Text(level == .easy ? "Easy · Letters and numbers" : "Difficult · Colored shapes")
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(isDebugMode
                     ? "Cognitive task completed without a device"
                     : "\(device?.subtitle ?? "Device") data and Memory task events have been saved.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                if let performance = game.performance {
                    HStack(spacing: 12) {
                        resultCard("Accuracy", value: String(format: "%.0f%%", performance.percentCorrect))
                        resultCard(
                            "Average target reaction",
                            value: performance.averageReactionTimeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                        )
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Task details").font(.headline)
                        resultLine("Completed trials", value: "\(performance.totalTrials)")
                        resultLine("Target objects", value: "\(performance.targetTrials)")
                        resultLine("Correct responses", value: "\(performance.correctTrials)")
                        resultLine("Study sets", value: "\(performance.blocks.count)")
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
                    sessionTrend(for: performance)
                }
                TaskGLMSummaryView(
                    analysis: recording.taskGLMAnalysis,
                    errorMessage: recording.taskGLMAnalysisError,
                    device: device,
                    isDeviceFree: isDebugMode
                )
                if let debugExportPath {
                    Text("Results saved for \(debugExportPath).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let error = recording.errorMessage ?? persistenceError {
                    Label("Results are visible, but saving failed: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PostScanNavigationActions(
                    runAnotherScan: isDebugMode ? nil : runAnotherScan,
                    returnWelcome: returnWelcome
                )
            }
            .padding(22)
        }
    }

    private func resultCard(_ title: String, value: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func resultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func sessionTrend(for performance: MemoryTaskPerformance) -> some View {
        let previous = taskHistory.filter { $0.startedAt < performance.startedAt }
        VStack(alignment: .leading, spacing: 8) {
            Text("Change across \(level.title.lowercased()) Memory games in this session")
                .font(.headline)
            if let baseline = previous.first {
                resultLine(
                    "Accuracy vs first game",
                    value: String(format: "%+.1f percentage points", performance.percentCorrect - baseline.percentCorrect)
                )
                if let firstRT = baseline.averageReactionTimeMilliseconds,
                   let currentRT = performance.averageReactionTimeMilliseconds {
                    resultLine("Reaction vs first game", value: String(format: "%+.0f ms", currentRT - firstRT))
                }
                Text("\(previous.count + 1) games at this level recorded in this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("This is the first Memory game at this level in this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func startGame() {
        persistenceError = nil
        if !isDebugMode {
            guard let profileID, let participantSessionID, let device else {
                persistenceError = "The selected profile, session, or recording device is unavailable."
                return
            }
            recording.start(
                device: device,
                profileID: profileID,
                participantSessionID: participantSessionID,
                profileName: profileName,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                modelContext: modelContext,
                duration: 0,
                taskName: "memory"
            )
            guard recording.isRunning else { return }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        game.start(level: level)
    }

    private func persist(_ performance: MemoryTaskPerformance) {
        guard !didPersistResults else { return }
        didPersistResults = true
        if isDebugMode {
            do {
                guard let profileID, let participantSessionID else {
                    throw NSError(
                        domain: "fNIIRSRecordIRCognitiveTasks",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Select a profile before saving cognitive task results."]
                    )
                }
                try saveCognitiveOnlySession(
                    performance: performance,
                    taskKind: .memory,
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    startedAt: performance.startedAt,
                    durationSeconds: performance.durationSeconds,
                    modelContext: modelContext
                )
                debugExportPath = profileName
            } catch {
                persistenceError = "The debug Memory results could not be saved: \(error.localizedDescription)"
            }
        } else {
            recording.stopWithMemoryTask(performance)
            if let errorMessage = recording.errorMessage { persistenceError = errorMessage }
        }
    }
}

private struct MemoryObjectView: View {
    let object: MemoryObject
    let size: CGFloat

    var body: some View {
        Group {
            if let text = object.text {
                Text(text)
                    .font(.system(size: size, weight: .bold, design: .rounded))
                    .foregroundStyle(AppPalette.cyan)
            } else if let shape = object.shape {
                MemorySymbolShape(shape: shape)
                    .fill(object.color?.color ?? AppPalette.cyan)
                    .frame(width: size, height: size)
                    .accessibilityLabel("\(object.color?.rawValue ?? "") \(shape.rawValue)")
            }
        }
        .frame(minWidth: size * 0.85, minHeight: size * 0.9)
        .accessibilityElement(children: .combine)
    }
}

private struct MemorySymbolShape: Shape {
    let shape: MemoryShape

    func path(in rect: CGRect) -> Path {
        switch shape {
        case .circle, .oval:
            return Path(ellipseIn: rect.insetBy(dx: rect.width * 0.08, dy: rect.height * 0.08))
        case .square:
            return Path(roundedRect: rect.insetBy(dx: rect.width * 0.08, dy: rect.height * 0.08), cornerRadius: 3)
        case .rectangle:
            return Path(roundedRect: rect.insetBy(dx: rect.width * 0.04, dy: rect.height * 0.28), cornerRadius: 3)
        case .triangle:
            return polygon(in: rect, points: [
                CGPoint(x: 0.5, y: 0.04),
                CGPoint(x: 0.96, y: 0.94),
                CGPoint(x: 0.04, y: 0.94)
            ])
        case .diamond:
            return polygon(in: rect, points: [
                CGPoint(x: 0.5, y: 0.02),
                CGPoint(x: 0.98, y: 0.5),
                CGPoint(x: 0.5, y: 0.98),
                CGPoint(x: 0.02, y: 0.5)
            ])
        case .star:
            let points = (0..<10).map { index -> CGPoint in
                let angle = Double(index) * .pi / 5 - .pi / 2
                let radius = index.isMultiple(of: 2) ? 0.48 : 0.21
                return CGPoint(x: 0.5 + cos(angle) * radius, y: 0.5 + sin(angle) * radius)
            }
            return polygon(in: rect, points: points)
        case .heart:
            var path = Path()
            let width = rect.width
            let height = rect.height
            path.move(to: CGPoint(x: rect.minX + width * 0.5, y: rect.minY + height * 0.9))
            path.addCurve(
                to: CGPoint(x: rect.minX + width * 0.08, y: rect.minY + height * 0.32),
                control1: CGPoint(x: rect.minX + width * 0.08, y: rect.minY + height * 0.68),
                control2: CGPoint(x: rect.minX + width * 0.04, y: rect.minY + height * 0.12)
            )
            path.addCurve(
                to: CGPoint(x: rect.minX + width * 0.5, y: rect.minY + height * 0.25),
                control1: CGPoint(x: rect.minX + width * 0.25, y: rect.minY + height * 0.02),
                control2: CGPoint(x: rect.minX + width * 0.43, y: rect.minY + height * 0.08)
            )
            path.addCurve(
                to: CGPoint(x: rect.minX + width * 0.92, y: rect.minY + height * 0.32),
                control1: CGPoint(x: rect.minX + width * 0.57, y: rect.minY + height * 0.08),
                control2: CGPoint(x: rect.minX + width * 0.75, y: rect.minY + height * 0.02)
            )
            path.addCurve(
                to: CGPoint(x: rect.minX + width * 0.5, y: rect.minY + height * 0.9),
                control1: CGPoint(x: rect.minX + width * 0.96, y: rect.minY + height * 0.12),
                control2: CGPoint(x: rect.minX + width * 0.92, y: rect.minY + height * 0.68)
            )
            path.closeSubpath()
            return path
        }
    }

    private func polygon(in rect: CGRect, points: [CGPoint]) -> Path {
        var path = Path()
        for (index, point) in points.enumerated() {
            let mappedPoint = CGPoint(
                x: rect.minX + point.x * rect.width,
                y: rect.minY + point.y * rect.height
            )
            if index == 0 {
                path.move(to: mappedPoint)
            } else {
                path.addLine(to: mappedPoint)
            }
        }
        path.closeSubpath()
        return path
    }
}

private struct TrafficLight: View {
    let isGreen: Bool
    var isActive = true
    var width: CGFloat = 90

    var body: some View {
        VStack(spacing: 9) {
            Circle()
                .fill(isActive && !isGreen ? Color.red : Color.red.opacity(0.2))
            Circle()
                .fill(isActive && isGreen ? Color.green : Color.green.opacity(0.2))
        }
        .padding(width * 0.12)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.22), lineWidth: 2))
        .frame(width: width, height: width * 1.6)
        .shadow(
            color: isActive ? (isGreen ? Color.green.opacity(0.25) : Color.red.opacity(0.25)) : .clear,
            radius: 12
        )
        .accessibilityLabel(isGreen ? "Green light" : "Red light")
    }
}

private struct PedalButton: View {
    let title: String
    let symbol: String
    let tint: Color
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .bold))
                Text(title)
                    .font(.headline.bold())
                    .tracking(1)
                RoundedRectangle(cornerRadius: 3)
                    .fill(.white.opacity(0.35))
                    .frame(height: 5)
                    .padding(.horizontal, 16)
            }
            .foregroundStyle(isEnabled ? .white : .secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 140)
            .background(
                isEnabled ? tint.opacity(0.3) : AppPalette.card,
                in: RoundedRectangle(cornerRadius: 22)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(isEnabled ? tint : AppPalette.card, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel("\(title) pedal")
    }
}

struct TrailMakingLevelSelectionScreen: View {
    let profileName: String
    let device: CaptureDevice?
    var isDebugMode = false
    let onSelect: (TrailMakingLevel) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose your Trails level")
                        .font(.largeTitle.bold())
                    ProfileNameLabel(name: profileName, suffix: isDebugMode
                                     ? " · cognitive tasks without a device"
                                     : " · \(device?.title ?? "Device unavailable")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !isDebugMode, let device {
                        DeviceBatteryStatusView(device: device)
                    }
                    Text("Tap the dots in the order shown for each level.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(TrailMakingLevel.allCases) { level in
                        Button {
                            onSelect(level)
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(level.title)
                                        .font(.title2.bold())
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                                Text(level == .easy
                                     ? "Tap the numbered dots from 1 to 10 in order."
                                     : "Tap the numbers and letters in alternating order.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(AppPalette.cyan.opacity(0.25), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Trails level")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TrailMakingDebugExport: Codable {
    let formatVersion: Int
    let debugRun: Bool
    let taskPerformance: TrailMakingTaskPerformance
}

struct TrailMakingTaskScreen: View {
    let profileID: UUID?
    let participantSessionID: UUID?
    let profileName: String
    let device: CaptureDevice?
    let qualityPassed: Bool
    let qualityWarning: String
    let isDebugMode: Bool
    let level: TrailMakingLevel
    var runAnotherScan: () -> Void = {}
    var returnWelcome: () -> Void = {}

    @Environment(\.modelContext) private var modelContext
    @StateObject private var game = TrailMakingGameController()
    @StateObject private var recording = QuickSessionController()
    @State private var didPersistResults = false
    @State private var debugExportPath: String?
    @State private var persistenceError: String?

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            Group {
                switch game.phase {
                case .instructions:
                    instructions
                case .rest, .active:
                    gameBoard
                case .complete:
                    results
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Trails")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: game.phase) { _, phase in
            if phase == .complete, let performance = game.performance {
                persist(performance)
            }
        }
        .onChange(of: recording.savedSessionID) { _, sessionID in
            if sessionID != nil { didPersistResults = true }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            guard !didPersistResults, let performance = game.stopEarly() else { return }
            persist(performance)
        }
    }

    private var instructions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                TrailMakingArtwork(level: level)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityLabel("Trails connect-the-dots task illustration")
                Text("Trails")
                    .font(.largeTitle.bold())
                Text(level.title)
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(level == .easy
                     ? "Tap the numbered dots in order, from 1 to 10."
                     : "Tap the dots in order, alternating between numbers and letters. Follow the order shown, wrapping around to the beginning when needed.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)

                if !isDebugMode, let device {
                    DeviceBatteryStatusView(device: device)
                    Text("Brain-signal recording will be saved with your responses and results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !qualityPassed && !qualityWarning.isEmpty {
                        Label(qualityWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                    }
                } else {
                    Text("Task timing, accuracy, and reaction times are saved to this profile. No device data is collected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = recording.errorMessage ?? persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }
                Button(action: startGame) {
                    Label("Start Trails", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            }
            .padding(22)
        }
    }

    private var gameBoard: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(game.phase == .rest ? "Rest" : "Connect the dots")
                        .font(.title.bold())
                    Text(game.phase == .rest
                         ? "Rest before block \(min(game.blockNumber + 1, TrailMakingGameController.totalBlocks)) of \(TrailMakingGameController.totalBlocks)"
                         : "\(level.title) · Block \(game.blockNumber) of \(TrailMakingGameController.totalBlocks) · Puzzle \(game.puzzleNumber) of \(TrailMakingGameController.puzzlesPerBlock)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("Errors")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\(game.errorCount)")
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(AppPalette.warning)
                }
            }
            if let device { DeviceBatteryStatusView(device: device) }
            Text(game.phase == .rest && game.initialRestMessageVisible
                 ? "The task begins with a 20-second rest period. Please remain still."
                 : game.phase == .rest
                    ? "Relax and keep still. The next block begins shortly."
                    : "Start here: \(game.startLabel ?? "—")")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(minHeight: 40)

            if game.phase == .rest {
                RoundedRectangle(cornerRadius: 22)
                    .fill(AppPalette.card.opacity(0.65))
                    .overlay {
                        Text("Rest")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .frame(height: 390)
            } else {
                trailBoard
                    .frame(height: 390)
            }

            Text("Completed puzzles: \(game.completedPuzzleCount) · Incorrect selections: \(game.errorCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !qualityPassed && !qualityWarning.isEmpty {
                Text("Recording with a signal-quality warning.")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var trailBoard: some View {
        GeometryReader { geometry in
            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .fill(AppPalette.card.opacity(0.65))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(AppPalette.cyan.opacity(0.55), lineWidth: 2)
                    )
                Path { path in
                    let connected = game.currentPuzzle
                        .filter { $0.order < game.expectedPointIndex }
                        .sorted { $0.order < $1.order }
                    guard let first = connected.first else { return }
                    path.move(to: pointLocation(first, in: geometry.size))
                    for dot in connected.dropFirst() {
                        path.addLine(to: pointLocation(dot, in: geometry.size))
                    }
                }
                .stroke(AppPalette.cyan, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))

                ForEach(game.currentPuzzle) { dot in
                    let isStart = dot.order == 0
                    Button {
                        game.registerTap(pointLabel: dot.label)
                    } label: {
                        Text(dot.label)
                            .font(.headline.bold().monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(
                                isStart ? Color.red
                                    : dot.order < game.expectedPointIndex ? AppPalette.green : AppPalette.background,
                                in: Circle()
                            )
                            .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isStart ? "\(dot.label), start here" : "Dot \(dot.label)")
                    .position(pointLocation(dot, in: geometry.size))
                }
            }
        }
    }

    private var results: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58))
                    .foregroundStyle(AppPalette.green)
                Text("Trails complete")
                    .font(.largeTitle.bold())
                Text(level.title)
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text(isDebugMode
                     ? "Cognitive task completed without a device"
                     : "\(device?.subtitle ?? "Device") data and Trails task events have been saved.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                if let performance = game.performance {
                    HStack(spacing: 12) {
                        trailResultCard(
                            "Puzzles completed",
                            value: "\(performance.completedPuzzles) / \(performance.totalPuzzles)"
                        )
                        trailResultCard("Completion rate", value: String(format: "%.0f%%", performance.percentComplete))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Task details").font(.headline)
                        trailResultLine("Incorrect selections", value: "\(performance.incorrectResponses)")
                        trailResultLine(
                            "Average completion time",
                            value: performance.averageCompletionTimeMilliseconds.map { String(format: "%.2f s", $0 / 1_000) } ?? "—"
                        )
                        trailResultLine("Completed / timed-out puzzles", value: "\(performance.completedPuzzles) / \(performance.totalPuzzles - performance.completedPuzzles)")
                        trailResultLine("Total duration", value: String(format: "%.1f s", performance.durationSeconds))
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
                }

                TaskGLMSummaryView(
                    analysis: recording.taskGLMAnalysis,
                    errorMessage: recording.taskGLMAnalysisError,
                    device: device,
                    isDeviceFree: isDebugMode
                )

                if let error = recording.errorMessage ?? persistenceError {
                    Label("Results are visible, but saving failed: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let debugExportPath {
                    Text("Results saved for \(debugExportPath).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                PostScanNavigationActions(
                    runAnotherScan: isDebugMode ? nil : runAnotherScan,
                    returnWelcome: returnWelcome
                )
            }
            .padding(22)
        }
    }

    private func startGame() {
        persistenceError = nil
        if !isDebugMode {
            guard let profileID, let participantSessionID, let device else {
                persistenceError = "The selected profile, session, or recording device is unavailable."
                return
            }
            recording.start(
                device: device,
                profileID: profileID,
                participantSessionID: participantSessionID,
                profileName: profileName,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                modelContext: modelContext,
                duration: 0,
                taskName: "trails"
            )
            guard recording.isRunning else { return }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        game.start(level: level)
    }

    private func persist(_ performance: TrailMakingTaskPerformance) {
        guard !didPersistResults else { return }
        didPersistResults = true
        if isDebugMode {
            do {
                guard let profileID, let participantSessionID else {
                    throw NSError(
                        domain: "fNIIRSRecordIRCognitiveTasks",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Select a profile before saving cognitive task results."]
                    )
                }
                try saveCognitiveOnlySession(
                    performance: performance,
                    taskKind: .trailMaking,
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    startedAt: performance.startedAt,
                    durationSeconds: performance.durationSeconds,
                    modelContext: modelContext
                )
                debugExportPath = profileName
            } catch {
                persistenceError = "The debug Trails results could not be saved: \(error.localizedDescription)"
            }
        } else {
            recording.stopWithTrailMakingTask(performance)
            if let errorMessage = recording.errorMessage { persistenceError = errorMessage }
        }
    }

    private func trailResultCard(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.bold().monospacedDigit())
                .foregroundStyle(AppPalette.cyan)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func trailResultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }

    private func pointLocation(_ dot: TrailPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: dot.x * size.width, y: dot.y * size.height)
    }
}

private struct TrailMakingArtwork: View {
    var level: TrailMakingLevel = .easy

    private var points: [(String, CGFloat, CGFloat)] {
        if level == .easy {
            return [
                ("1", 0.17, 0.25), ("2", 0.39, 0.18), ("3", 0.72, 0.25),
                ("4", 0.84, 0.47), ("5", 0.67, 0.75), ("6", 0.42, 0.65),
                ("7", 0.22, 0.82), ("8", 0.12, 0.54), ("9", 0.48, 0.39),
                ("10", 0.89, 0.83)
            ]
        }
        return [
        ("1", 0.17, 0.25), ("A", 0.39, 0.18), ("2", 0.72, 0.25),
        ("B", 0.84, 0.47), ("3", 0.67, 0.75), ("C", 0.42, 0.65),
        ("4", 0.22, 0.82), ("D", 0.12, 0.54), ("5", 0.48, 0.39),
        ("E", 0.89, 0.83)
        ]
    }

    private var pathOrder: [String] {
        level == .easy
            ? (1...10).map { String($0) }
            : ["1", "A", "2", "B", "3", "C", "4", "D", "5", "E"]
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                AppPalette.background
                Path { path in
                    for (index, label) in pathOrder.enumerated() {
                        guard let point = points.first(where: { $0.0 == label }) else { continue }
                        let location = CGPoint(x: point.1 * geometry.size.width, y: point.2 * geometry.size.height)
                        if index == 0 {
                            path.move(to: location)
                        } else {
                            path.addLine(to: location)
                        }
                    }
                }
                .stroke(AppPalette.cyan.opacity(0.65), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                ForEach(points.indices, id: \.self) { index in
                    let point = points[index]
                    Text(point.0)
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(point.0 == "1" ? Color.red : AppPalette.card, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
                        .position(x: point.1 * geometry.size.width, y: point.2 * geometry.size.height)
                }
            }
        }
    }
}

struct CognitiveTaskDetailsScreen: View {
    let task: CognitiveTaskKind
    let profileName: String
    let device: CaptureDevice

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    CognitiveTaskArtwork(index: task.imageIndex)
                        .frame(width: 230, height: 230)
                        .clipShape(RoundedRectangle(cornerRadius: 22))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("\(task.title) task illustration")

                    Text(task.title)
                        .font(.largeTitle.bold())
                    Text(task.subtitle)
                        .font(.headline)
                        .foregroundStyle(AppPalette.cyan)
                    Text(task.description)
                        .font(.body)
                        .foregroundStyle(.secondary)

                    if task == .goNoGo {
                        Label(
                            "Respond to green lights; do not respond if either light is red.",
                            systemImage: "hand.tap"
                        )
                        .font(.subheadline.weight(.medium))
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 14))
                    }

                    DeviceBatteryStatusView(device: device)

                    ProfileNameLabel(name: profileName, suffix: " · \(device.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Label(
                        "This task will be available in a later update.",
                        systemImage: "clock"
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.warning)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Task details")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CognitiveTaskArtwork: View {
    let index: Int

    @ViewBuilder
    var body: some View {
        if index == 3 {
            TrailMakingArtwork()
        } else {
            GeometryReader { geometry in
                Image("CognitiveTasksTriptych")
                    .resizable()
                    .frame(width: geometry.size.width * 3, height: geometry.size.height)
                    .offset(x: -CGFloat(index) * geometry.size.width)
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                    .clipped()
            }
        }
    }
}
