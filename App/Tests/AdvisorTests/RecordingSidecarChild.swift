import Foundation

@testable import Advisor

/// A shell child that stands in for the sidecar and records its stdin, so a
/// test can read back what a `SidecarManager` sends (as SidecarAuthenticationTests
/// does).
@MainActor
final class RecordingSidecarChild {
    private(set) var children: [Process] = []
    private var outputWriters: [FileHandle] = []
    private let inputFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-sidecar-child-\(UUID().uuidString)")

    /// A manager over `store` that launches this child as its sidecar.
    func manager(
        store: TranscriptStore,
        loadConfig: @escaping () -> AdvisorConfig = { AdvisorConfig() },
        readKey: @escaping (Keychain.Key) -> String? = { _ in nil }
    ) -> SidecarManager {
        SidecarManager(
            store: store,
            loadConfig: loadConfig,
            readKey: readKey,
            launchProcess: { [unowned self] process in try self.launch(process) },
            environment: [:]
        )
    }

    private func launch(_ process: Process) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while IFS= read -r line; do printf '%s\\n' \"$line\" >> \"$ADVISOR_TEST_INPUT\"; done",
        ]
        var environment = process.environment ?? [:]
        environment["ADVISOR_TEST_INPUT"] = inputFile.path
        process.environment = environment
        // Hold the child's stdout open past its exit, as the auth harness does.
        let outputPipe = process.standardOutput as! Pipe
        outputWriters.append(
            FileHandle(fileDescriptor: dup(outputPipe.fileHandleForWriting.fileDescriptor), closeOnDealloc: true))
        try process.run()
        children.append(process)
    }

    /// The frames the child has recorded so far.
    func sent() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: inputFile) else { return [] }
        return SidecarManager.ndjsonFrames(data).frames.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
    }

    /// Stop every child and remove the recording. Stop the manager first.
    func close() {
        for child in children {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        for output in outputWriters { try? output.close() }
        try? FileManager.default.removeItem(at: inputFile)
    }
}
