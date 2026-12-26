import Foundation

// Dock's UI error wording is outside the log reader under test.
enum MadeiraDock {
    struct Report {
        let fields: [String: String]
        var failure: String? { nil }
        static func launchRefusal(_ error: Int, waited: Bool) -> String? { nil }
    }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        print("FAIL: \(message)")
        exit(1)
    }
    print("ok:   \(message)")
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let log = directory.appendingPathComponent("madeira-log.txt")

func append(_ data: Data) throws {
    let handle = try FileHandle(forWritingTo: log)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

var cursor = LogSummary.SnapshotReader()
try Data(#"0010:err:process:NtCreateUserProcess image=L"C:\\Game.exe""#.utf8 + [0x0a]).write(to: log)
let spawn = cursor.facts(from: log)!
check(spawn.processes.count == 1, "finds the initial spawn")
let spawnOffset = cursor.offset
check(cursor.facts(from: log)?.processes.count == 1 && cursor.offset == spawnOffset,
      "an unchanged file does not reprocess the spawn")

let added = Data("""
    [srv-own] new_thread tid=0020 pid=0030 requester=0010
    0020:err:process:NtTerminateProcess handle=0xffffffffffffffff exit_code=0x42
    [exit-report] status=완료
    """.utf8)
try append(added.dropLast(4))
let beforeFinish = cursor.facts(from: log)!
check(beforeFinish.processes.first?.pid == "0030" && beforeFinish.processes.first?.exitCode == 0x42,
      "keeps the process-to-thread association across reads")
try append(added.suffix(4))
let finished = cursor.facts(from: log)!
check(finished.exitReport == "완료", "joins an unterminated UTF-8 line across appends")
check(cursor.offset == spawnOffset + UInt64(added.count), "advances the cursor by the appended byte count")
check(LogSummary.text(finished, source: "fixture") ==
      LogSummary.text(LogSummary.facts(fromFileAt: log)!, source: "fixture"),
      "incremental and one-pass summaries agree")

let replacement = Data("[WineProc] Target exe: New.exe\n".utf8)
try replacement.write(to: log, options: .atomic)
let rotated = cursor.facts(from: log)!
check(rotated.target == "New.exe" && rotated.processes.isEmpty, "resets state after atomic replacement")

let handle = try FileHandle(forWritingTo: log)
try handle.truncate(atOffset: 0)
try handle.close()
check(cursor.facts(from: log)?.sawSession == false && cursor.offset == 0, "resets state after in-place truncation")
try append(replacement)
check(cursor.facts(from: log)?.target == "New.exe", "can read after truncation")

func writeSummary() {
    let done = DispatchSemaphore(value: 0)
    LogSummary.writeLater(from: log, source: "fixture") { done.signal() }
    check(done.wait(timeout: .now() + 5) == .success, "finishes the background summary")
}

writeSummary()
let backup = directory.appendingPathComponent(LogSummary.gameLogName)
let firstBackup = try Data(contentsOf: backup)
check(firstBackup == replacement, "retains the first raw game log")
let exitLine = Data("[exit-report] status=done\n".utf8)
try append(exitLine)
let beforeReplace = try Data(contentsOf: backup)
check(beforeReplace == firstBackup, "retains a separate snapshot of an active log")
writeSummary()
let replaced = try Data(contentsOf: backup)
check(replaced == replacement + exitLine, "replaces the backup with the latest raw log")
