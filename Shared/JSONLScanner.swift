import Foundation

/// 巨大な JSONL ファイルをチャンク読みして 1 行ずつ処理する。
/// `needle` を含む行だけを handler に渡す(高速な事前フィルタ)。
enum JSONLScanner {
    static func scan(
        url: URL,
        fromOffset offset: UInt64 = 0,
        needle: String,
        handler: (Data) -> Void
    ) -> UInt64 {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return offset }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return offset
        }

        let needleData = Data(needle.utf8)
        let chunkSize = 4 * 1024 * 1024
        var buffer = Data()
        var consumed = offset

        while true {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            buffer.append(chunk)

            var searchStart = buffer.startIndex
            while let newlineIndex = buffer[searchStart...].firstIndex(of: 0x0A) {
                let line = buffer[searchStart..<newlineIndex]
                if !line.isEmpty, line.range(of: needleData) != nil {
                    handler(Data(line))
                }
                consumed += UInt64(newlineIndex - searchStart + 1)
                searchStart = buffer.index(after: newlineIndex)
            }
            buffer = Data(buffer[searchStart...])
        }
        // 末尾の改行なし断片は未消費として次回に持ち越す
        return consumed
    }
}

enum ISO8601 {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ string: String) -> Date? {
        fractional.date(from: string) ?? plain.date(from: string)
    }
}
