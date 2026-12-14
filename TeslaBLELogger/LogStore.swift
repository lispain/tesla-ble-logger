import Foundation

/// 앱 안에서 최근 진단 로그를 보관한다. VIN과 키는 기록하지 않는다.
final class LogStore {
    private(set) var lines: [String] = []
    private let fileURL: URL
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = documents.appendingPathComponent("diagnostic-log.txt")
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            lines = text.split(separator: "\n").map(String.init).suffix(300).map { $0 }
        }
    }

    func add(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)"
        lines.append(line)
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        try? lines.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
    }

    func clear() {
        lines = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    var text: String { lines.joined(separator: "\n") }
}
