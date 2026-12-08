import Foundation

/// Case-insensitive subsequence matching with a score, for the jump palette (§7.2 item 3).
///
/// Every query character must appear in the candidate in order. The best alignment is chosen by
/// dynamic programming: matches at word starts and runs of consecutive matches score higher, skipped
/// characters between matches and before the first match cost a little, and a candidate that starts
/// with the whole query gets a bonus.
public enum FuzzyMatcher {
    static let matchScore = 16
    static let wordStartBonus = 24
    static let consecutiveBonus = 16
    static let gapPenalty = 1
    static let maxLeadingPenalty = 12
    static let prefixBonus = 64

    /// The score of the best alignment of `query` in `candidate`, or nil when `query` is not a
    /// subsequence of it. An empty (or all-whitespace) query matches everything with score 0.
    public static func score(_ query: String, in candidate: String) -> Int? {
        let needle = folded(query.filter { !$0.isWhitespace })
        guard !needle.isEmpty else { return 0 }
        let haystack = folded(candidate)
        let original = Array(candidate)
        guard needle.count <= haystack.count else { return nil }

        let unmatched = Int.min / 4
        // best[j]: best score with the current query character matched at candidate position j.
        var previous = [Int](repeating: unmatched, count: haystack.count)
        for (i, character) in needle.enumerated() {
            var current = [Int](repeating: unmatched, count: haystack.count)
            // Running max over k < j - 1 of previous[k] + k, for the linear gap penalty.
            var bestBeforeGap = unmatched
            for j in haystack.indices {
                if j >= 2, previous[j - 2] > unmatched {
                    bestBeforeGap = max(bestBeforeGap, previous[j - 2] + (j - 2))
                }
                guard haystack[j] == character else { continue }
                let local = matchScore + (isWordStart(original, j) ? wordStartBonus : 0)
                if i == 0 {
                    current[j] = local - min(j, maxLeadingPenalty) * gapPenalty
                    continue
                }
                var from = unmatched
                if j >= 1, previous[j - 1] > unmatched { from = previous[j - 1] + consecutiveBonus }
                if bestBeforeGap > unmatched {
                    // previous[k] - (j - k - 1) * gapPenalty, with gapPenalty 1.
                    from = max(from, bestBeforeGap - (j - 1) * gapPenalty)
                }
                if from > unmatched { current[j] = from + local }
            }
            previous = current
        }
        guard let best = previous.max(), best > unmatched else { return nil }
        let isPrefix = haystack.starts(with: needle)
        return best + (isPrefix ? prefixBonus : 0)
    }

    /// Lowercased characters, one entry per candidate character so positions line up.
    static func folded(_ text: String) -> [String] {
        text.map { String($0).lowercased() }
    }

    /// The first character, one after a non-alphanumeric character, or an uppercase letter after a
    /// lowercase one.
    static func isWordStart(_ characters: [Character], _ index: Int) -> Bool {
        guard index > 0 else { return true }
        let before = characters[index - 1], here = characters[index]
        if !(before.isLetter || before.isNumber) { return true }
        return before.isLowercase && here.isUppercase
    }
}
