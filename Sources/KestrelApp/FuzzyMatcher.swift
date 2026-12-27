import Foundation

/// Lightweight ordered-subsequence fuzzy scorer for CommandPaletteController.
/// Rewards consecutive runs, start-of-string, and word-boundary matches; returns nil when unmatched.
enum FuzzyMatcher {
    static func score(query rawQuery: String, target rawTarget: String) -> Int? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return 0 }
        let target = rawTarget.lowercased()
        let qChars = Array(query)
        let tChars = Array(target)

        var qi = 0
        var total = 0
        var prevMatchIdx = -2
        var lastGapPenalty = 0

        for (ti, tc) in tChars.enumerated() {
            guard qi < qChars.count else { break }
            if tc == qChars[qi] {
                var pts = 5
                if ti == 0 {
                    pts += 12
                } else {
                    let prev = tChars[ti - 1]
                    if prev == " " || prev == "/" || prev == "." || prev == "-" || prev == "_" || prev == ":" {
                        pts += 8
                    }
                }
                if ti == prevMatchIdx + 1 {
                    pts += 10
                } else if prevMatchIdx >= 0 {
                    lastGapPenalty += (ti - prevMatchIdx - 1)
                }
                total += pts
                prevMatchIdx = ti
                qi += 1
            }
        }

        guard qi == qChars.count else { return nil }
        return total - min(lastGapPenalty, 24)
    }
}
