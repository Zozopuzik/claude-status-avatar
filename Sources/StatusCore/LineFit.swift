import Foundation

/// Text for a narrow tile, broken into lines by hand: only at spaces, never
/// inside a word (the system breaks "t-261214-124522-040a" at its hyphens and
/// may hyphenate long Russian words). At most `maxLines` lines; when the text
/// does not fit, the last line ends in "…". A single word wider than a line
/// is cut short with "…" instead of being split across lines.
public enum LineFit {
    public static func lines(_ text: String, maxLines: Int, width: Double,
                             measure: (String) -> Double) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard maxLines > 0, !words.isEmpty else { return [] }
        var out: [String] = []
        var i = 0
        while i < words.count, out.count < maxLines {
            var line = ""
            var j = i
            while j < words.count {
                let longer = line.isEmpty ? words[j] : line + " " + words[j]
                guard measure(longer) <= width else { break }
                line = longer
                j += 1
            }
            if line.isEmpty {
                out.append(clip(words[i], width: width, measure: measure))
                i += 1
                continue
            }
            if out.count == maxLines - 1, j < words.count {
                line = ellipsize(line, width: width, measure: measure)
            }
            out.append(line)
            i = j
        }
        return out
    }

    /// `line` with "…" at the end, dropping whole words until it fits.
    static func ellipsize(_ line: String, width: Double, measure: (String) -> Double) -> String {
        var words = line.split(separator: " ").map(String.init)
        while let first = words.first {
            let head = words.joined(separator: " ").trimmingCharacters(in: trailing)
            if !head.isEmpty, measure(head + "…") <= width { return head + "…" }
            if words.count == 1 { return clip(first, width: width, measure: measure) }
            words.removeLast()
        }
        return "…"
    }

    /// As much of `word` as fits with "…" after it. A binary search over
    /// the length: a 300-character path costs 9 measurements, not 300.
    static func clip(_ word: String, width: Double, measure: (String) -> Double) -> String {
        let chars = Array(word)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if measure(String(chars[..<mid]) + "…") <= width { lo = mid } else { hi = mid - 1 }
        }
        return String(chars[..<lo]).trimmingCharacters(in: trailing) + "…"
    }

    private static let trailing = CharacterSet(charactersIn: " ,;:.—-")
}
