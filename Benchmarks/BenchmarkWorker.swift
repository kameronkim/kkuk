import Foundation
import Darwin

// Compiled together with the unchanged production Kkuk/Core sources.
@main
struct BenchmarkWorker {
    static func emit(_ value: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
    }
    static func describe(_ snapshot: InputSnapshot) -> [String: Any] {
        let budget = MemoryBudget.current()
        let current = CompressionPreset.select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: budget)
        return ["input_bytes": snapshot.totalBytes, "file_count": snapshot.fileCount,
                "excluded_paths": snapshot.excludedPaths, "memory_budget_bytes": budget,
                "current_dictionary_mib": current.dictionaryMiB]
    }
    static func stage(_ source: URL, into container: URL) throws -> [String: Any] {
        let snapshot = try InputScanner.scan(source)
        let parent = snapshot.input.deletingLastPathComponent()
        let fm = FileManager.default
        // Mirror the scanner's exact accepted entries. Only its existing socket
        // exclusions are omitted; unsupported inputs are rejected before copying.
        for entry in snapshot.entries {
            let from = parent.appendingPathComponent(entry.path)
            let to = container.appendingPathComponent(entry.path)
            if entry.isDirectory {
                try fm.createDirectory(at: to, withIntermediateDirectories: true)
            } else {
                try fm.copyItem(at: from, to: to)
            }
        }
        // Directory creation changes mtimes. Restore archive-relevant attributes
        // after copying children so every candidate sees the same metadata.
        for entry in snapshot.entries.reversed() where entry.isDirectory {
            let attrs = try fm.attributesOfItem(atPath: parent.appendingPathComponent(entry.path).path)
            try fm.setAttributes([.modificationDate: attrs[.modificationDate]!,
                                  .posixPermissions: attrs[.posixPermissions]!],
                                 ofItemAtPath: container.appendingPathComponent(entry.path).path)
        }
        let after = try InputScanner.scan(source)
        guard after.entries == snapshot.entries, after.excludedPaths == snapshot.excludedPaths else {
            throw KkukError.sourceChanged
        }
        let input = container.appendingPathComponent(snapshot.input.lastPathComponent)
        let staged = try InputScanner.scan(input)
        var info = describe(staged)
        info["excluded_paths"] = snapshot.excludedPaths
        info["staged_input"] = input.path
        return info
    }
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.count == 3 && args[0] == "stage" {
                emit(try stage(URL(fileURLWithPath: args[1]), into: URL(fileURLWithPath: args[2])))
                return
            }
            guard args.count == 5, args[0] == "run", let dictionary = Int(args[3]),
                  let method = CompressionMethod(rawValue: args[4]),
                  [16, 32, 64, 128, 256, 512, 1024].contains(dictionary) else {
                throw NSError(domain: "Benchmark", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Invalid worker arguments"])
            }
            let input = URL(fileURLWithPath: args[1]), engine = URL(fileURLWithPath: args[2])
            let totalStart = DispatchTime.now().uptimeNanoseconds
            let snapshot = try InputScanner.scan(input)
            let scanned = DispatchTime.now().uptimeNanoseconds
            let preset = CompressionPreset(dictionaryMiB: dictionary)
            var result = describe(snapshot)
            result["estimated_memory_bytes"] = method.requiredBudget(for: preset)
            result["method"] = method.rawValue
            guard method.requiredBudget(for: preset) <= MemoryBudget.current() else {
                result["status"] = "skipped_insufficient_memory"; emit(result); return
            }
            func seconds(_ start: UInt64, _ end: UInt64) -> Double {
                Double(end - start) / 1_000_000_000
            }
            var verifying: UInt64 = 0, listing: UInt64 = 0, rescanning: UInt64 = 0, rescanned: UInt64 = 0
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                let archive = try ArchiveJob(engine: engine).executeBesideInput(
                    snapshot: snapshot, preset: preset, method: method,
                    progress: { stage, _ in
                        switch stage {
                        case .verifying: verifying = DispatchTime.now().uptimeNanoseconds
                        case .checkingContents: listing = DispatchTime.now().uptimeNanoseconds
                        default: break
                        }
                    },
                    onRescanStart: { rescanning = DispatchTime.now().uptimeNanoseconds },
                    onRescanEnd: { rescanned = DispatchTime.now().uptimeNanoseconds })
                let end = DispatchTime.now().uptimeNanoseconds
                result["status"] = "ok"
                result["archive_path"] = archive.url.path
                result["archive_bytes"] = archive.archiveBytes
                result["scan_seconds"] = seconds(totalStart, scanned)
                result["verify_seconds"] = seconds(verifying, listing)
                result["listing_seconds"] = seconds(listing, rescanning)
                result["rescan_seconds"] = seconds(rescanning, rescanned)
                result["elapsed_seconds"] = seconds(start, end)
                result["total_seconds"] = seconds(totalStart, end)
                result["verification"] = "7zz test + path comparison + source rescan"
            } catch KkukError.insufficientMemory {
                result["status"] = "skipped_insufficient_memory"
            } catch {
                result["status"] = "error"
                result["error"] = error.localizedDescription
            }
            emit(result)
        } catch {
            emit(["status": "error", "error": error.localizedDescription])
            exit(1)
        }
    }
}
