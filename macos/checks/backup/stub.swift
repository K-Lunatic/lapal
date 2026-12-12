import Combine
import Foundation

// What Backup.swift needs from the app, for the standalone check.
var lapalDirectory: String { ProcessInfo.processInfo.environment["LAPAL_DATA_DIR"]! }
@MainActor final class RecordingController: ObservableObject { var isRecording = false }
