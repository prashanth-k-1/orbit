import Foundation
import AppKit

/// Runs a command-line tool and returns its exit code and output (off the main thread).
enum Sh {
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 15,
                    env: [String: String] = [:]) async -> (code: Int32, out: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                if !env.isEmpty {
                    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
                }
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: (-1, "")); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if p.isRunning { p.terminate() }
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    /// Starts a process without waiting for it. Output goes to `logTo` (or is discarded).
    @discardableResult
    static func launch(_ exe: String, _ args: [String], env: [String: String] = [:], logTo: URL? = nil,
                       onExit: (@Sendable () -> Void)? = nil) -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: exe).deletingLastPathComponent()
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        if let logTo {
            try? FileManager.default.createDirectory(at: logTo.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: logTo.path, contents: nil)
            let h = try? FileHandle(forWritingTo: logTo)
            p.standardOutput = h ?? FileHandle.nullDevice
            p.standardError = h ?? FileHandle.nullDevice
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { _ in onExit?() }
        do { try p.run() } catch { return nil }
        return p
    }
}
