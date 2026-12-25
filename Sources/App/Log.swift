import Foundation

/// Лог в файл: приложение живёт в строке меню без консоли, а stderr при запуске
/// через launchd (open / автозапуск) никуда не виден.
enum Log {
    private static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ClaudeX.log")
    }()

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func write(_ message: String) {
        let line = "[\(stamp.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        append(data, to: url)
    }

    /// Файл больше maxSize становится ClaudeX.log.1 (прежний .1 удаляется).
    static func append(_ data: Data, to url: URL, maxSize: UInt64 = 1_000_000) {
        if let handle = try? FileHandle(forWritingTo: url) {
            let size = (try? handle.seekToEnd()) ?? 0
            if size < maxSize {
                try? handle.write(contentsOf: data)
                try? handle.close()
                return
            }
            try? handle.close()
            let previous = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: previous)
            // Не переименовался - очищаем: предел важнее старых строк.
            try? FileManager.default.moveItem(at: url, to: previous)
        }
        try? data.write(to: url)
    }
}
