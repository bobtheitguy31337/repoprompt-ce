import Dispatch
import Foundation
#if canImport(os)
    import os
#endif

package class OptimalLineFinderUtility {
    package static func findOptimalLine(for change: FileChange, in content: [String], around startLine: Int, searchRadius: Int = 5) -> Int {
        // Check if the first context line has high similarity
        if let firstContextLine = change.diffChunk.lines.first(where: { $0.type == .context }) {
            if startLine < content.count,
               firstContextLine.content.similarity(to: content[startLine]) > 0.99
            {
                return startLine // Return original line if similarity is very high
            }
        }

        let lowerBound = max(0, startLine - searchRadius)
        let upperBound = min(content.count - 1, startLine + searchRadius)

        guard lowerBound <= upperBound else { return startLine } // Return original line if bounds are invalid

        let searchRange = lowerBound ... upperBound

        let queue = DispatchQueue(label: "com.repoprompt.linesearch", attributes: .concurrent)
        let group = DispatchGroup()

        let best = OSAllocatedUnfairLock(initialState: (score: -1, line: startLine))

        for line in searchRange {
            queue.async(group: group) {
                let score = self.scoreMatch(diffChunk: change.diffChunk, in: content, startingAt: line)
                best.withLock { result in
                    if score > result.score {
                        result = (score, line)
                    }
                }
            }
        }

        group.wait()
        return best.withLock { $0.line }
    }

    private static func scoreMatch(diffChunk: DiffChunk, in content: [String], startingAt line: Int) -> Int {
        var score = 0
        var contentIndex = line
        var maxScore = 0 // To normalize the score

        for diffLine in diffChunk.lines {
            guard contentIndex < content.count else { break }

            switch diffLine.type {
            case .context, .removal:
                let distance = diffLine.content.levenshteinDistance(to: content[contentIndex])
                let lineScore = max(diffLine.content.count, content[contentIndex].count) - distance
                score += lineScore
                maxScore += max(diffLine.content.count, content[contentIndex].count)

                // Increment contentIndex for both context and removal lines
                contentIndex += 1

            case .addition:
                // Skip additions entirely
                continue
            }
        }

        // Normalize the score to be between 0 and 100
        return maxScore > 0 ? Int((Double(score) / Double(maxScore)) * 100) : 0
    }

    package static func findOptimalLinesInParallel(for changes: [FileChange], in content: [String], searchRadius: Int = 5) -> [UUID: Int] {
        let queue = DispatchQueue(label: "com.repoprompt.optimallinefinder", attributes: .concurrent)
        let group = DispatchGroup()

        let optimalLines = OSAllocatedUnfairLock(initialState: [UUID: Int]())
        for change in changes {
            queue.async(group: group) {
                let optimalLine = self.findOptimalLine(for: change, in: content, around: change.startLine, searchRadius: searchRadius)
                optimalLines.withLock { $0[change.id] = optimalLine }
            }
        }

        group.wait()
        return optimalLines.withLock { $0 }
    }
}
