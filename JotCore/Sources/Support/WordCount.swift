import Foundation

public extension String {
    /// Words as the system segments them — Chinese and Japanese have no spaces,
    /// so splitting on whitespace counts a whole sentence as one.
    var wordCount: Int {
        var count = 0
        enumerateSubstrings(in: startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return count
    }
}
