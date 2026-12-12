import Foundation

/// A step of an edit script between two sequences, as indexes into them.
public enum DiffOp: Equatable {
    case equal(old: Int, new: Int, len: Int)
    case delete(old: Int, oldLen: Int, new: Int)
    case insert(old: Int, new: Int, newLen: Int)
    case replace(old: Int, oldLen: Int, new: Int, newLen: Int)
}

public enum Diff {
    /// The edit script from `old` to `new` (Myers, via CollectionDifference);
    /// a deletion right before an insertion becomes a replacement.
    public static func ops<T: Hashable>(_ old: [T], _ new: [T]) -> [DiffOp] {
        let diff = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for c in diff {
            switch c {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var out: [DiffOp] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if (i < old.count && removed.contains(i)) || (j < new.count && inserted.contains(j)) {
                var di = i, dj = j
                while di < old.count, removed.contains(di) { di += 1 }
                while dj < new.count, inserted.contains(dj) { dj += 1 }
                let dl = di - i, il = dj - j
                if dl > 0 && il > 0 {
                    out.append(.replace(old: i, oldLen: dl, new: j, newLen: il))
                } else if dl > 0 {
                    out.append(.delete(old: i, oldLen: dl, new: j))
                } else if il > 0 {
                    out.append(.insert(old: i, new: j, newLen: il))
                }
                i = di
                j = dj
            } else {
                var n = 0
                while i + n < old.count, j + n < new.count, !removed.contains(i + n), !inserted.contains(j + n) { n += 1 }
                if n == 0 { break }
                if case let .equal(o, nw, len)? = out.last, o + len == i, nw + len == j {
                    out[out.count - 1] = .equal(old: o, new: nw, len: len + n)
                } else {
                    out.append(.equal(old: i, new: j, len: n))
                }
                i += n
                j += n
            }
        }
        return out
    }

    /// Lines with their line breaks, as `similar` splits them.
    public static func lines(_ text: String) -> [Substring] {
        var out: [Substring] = []
        var start = text.startIndex
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if text[i] == "\n" || text[i] == "\r\n" {
                out.append(text[start..<next])
                start = next
            }
            i = next
        }
        if start < text.endIndex { out.append(text[start...]) }
        return out
    }

    /// Words and runs of whitespace.
    public static func words(_ text: String) -> [Substring] {
        var out: [Substring] = []
        var start = text.startIndex
        var i = text.startIndex
        var space: Bool?
        while i < text.endIndex {
            let s = text[i].isWhitespace
            if let sp = space, sp != s {
                out.append(text[start..<i])
                start = i
            }
            space = s
            i = text.index(after: i)
        }
        if start < text.endIndex { out.append(text[start...]) }
        return out
    }

    /// 2 × matches / (old + new), in elements.
    public static func ratio(_ ops: [DiffOp], oldCount: Int, newCount: Int) -> Double {
        let total = oldCount + newCount
        if total == 0 { return 1 }
        let matches = ops.reduce(0) { n, op in if case let .equal(_, _, len) = op { return n + len }; return n }
        return 2 * Double(matches) / Double(total)
    }

    /// A unified diff with 3 lines of context, headed `a/name` and `b/name`.
    public static func unified(_ old: String, _ new: String, name: String) -> String {
        let a = lines(old), b = lines(new)
        let script = ops(a.map(String.init), b.map(String.init))
        if script.allSatisfy({ if case .equal = $0 { return true }; return false }) { return "" }
        var out = "--- a/\(name)\n+++ b/\(name)\n"
        // expand to per-line tags
        enum Tag { case eq, del, ins }
        var tagged: [(Tag, Int, Int)] = [] // tag, old index, new index
        for op in script {
            switch op {
            case let .equal(o, n, len): for k in 0..<len { tagged.append((.eq, o + k, n + k)) }
            case let .delete(o, len, n): for k in 0..<len { tagged.append((.del, o + k, n)) }
            case let .insert(o, n, len): for k in 0..<len { tagged.append((.ins, o, n + k)) }
            case let .replace(o, ol, n, nl):
                for k in 0..<ol { tagged.append((.del, o + k, n)) }
                for k in 0..<nl { tagged.append((.ins, o + ol, n + k)) }
            }
        }
        let ctx = 3
        var i = 0
        while i < tagged.count {
            guard let firstChange = tagged[i...].firstIndex(where: { $0.0 != .eq }) else { break }
            var start = max(i, firstChange - ctx)
            if start < 0 { start = 0 }
            var end = firstChange
            // extend while changes are within 2*ctx of each other
            var k = firstChange
            while k < tagged.count {
                if tagged[k].0 != .eq { end = k; k += 1; continue }
                var run = 0
                while k + run < tagged.count, tagged[k + run].0 == .eq { run += 1 }
                if k + run >= tagged.count || run > 2 * ctx { break }
                k += run
            }
            let stop = min(tagged.count, end + ctx + 1)
            let hunk = tagged[start..<stop]
            let oldLines = hunk.filter { $0.0 != .ins }
            let newLines = hunk.filter { $0.0 != .del }
            let oStart = oldLines.first.map { $0.1 + 1 } ?? (hunk.first.map { $0.1 } ?? 0)
            let nStart = newLines.first.map { $0.2 + 1 } ?? (hunk.first.map { $0.2 } ?? 0)
            func range(_ s: Int, _ n: Int) -> String { n == 1 ? "\(s)" : "\(s),\(n)" }
            out += "@@ -\(range(oStart, oldLines.count)) +\(range(nStart, newLines.count)) @@\n"
            for (tag, o, n) in hunk {
                var text: String
                switch tag {
                case .eq: text = " " + a[o]
                case .del: text = "-" + a[o]
                case .ins: text = "+" + b[n]
                }
                if !text.hasSuffix("\n") { text += "\n\\ No newline at end of file\n" }
                out += text
            }
            i = stop
        }
        return out
    }
}
