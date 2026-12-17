import Foundation
import os

public enum Log {
    private static let logger = Logger(subsystem: "com.skillznologic.bigqol", category: "app")
    public static func info(_ s: String) { logger.info("\(s, privacy: .public)") }
    public static func error(_ s: String) { logger.error("\(s, privacy: .public)") }
}
