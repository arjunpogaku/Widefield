import Foundation
import os

let log = Logger(subsystem: "local.xreal-workspace", category: "app")

/// Where the app keeps its own files.
enum Store {
    static var testFolder: URL?
    static var folder: URL {
        let base =
            testFolder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "XREAL Home")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let d = try? Data(contentsOf: folder.appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }
    static func save<T: Encodable>(_ value: T, _ name: String) {
        guard let d = try? JSONEncoder().encode(value) else { return }
        try? d.write(to: folder.appending(path: name), options: .atomic)
    }
}
