// Postbox history arrives oldest first. Telegram's regular order walks
// backwards through groups but plays each contiguous album forwards.
enum TideQueueOrder {
    static func history(_ groups: [Int64?], reversed: Bool) -> [Int] {
        if reversed { return Array(groups.indices) }
        var result: [Int] = []
        var end = groups.endIndex
        while end > 0 {
            var start = end - 1
            if let group = groups[start] {
                while start > 0 && groups[start - 1] == group { start -= 1 }
            }
            result.append(contentsOf: start..<end)
            end = start
        }
        return result
    }
}
