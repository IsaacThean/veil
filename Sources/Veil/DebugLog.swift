import Foundation

/// File-based debug log (NSLog doesn't reliably reach unified logging here).
enum DebugLog {
    static let url = URL(fileURLWithPath: "/tmp/veil_debug.log")

    static func write(_ message: String) {
        let ts = DateFormatter.debugFormatter.string(from: Date())
        let line = "\(ts) \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                }
            } else {
                try? data.write(to: url)
            }
        }
    }
}

extension DateFormatter {
    static let debugFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}