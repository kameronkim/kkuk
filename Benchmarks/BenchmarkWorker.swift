import Foundation
import Darwin

// Compiled together with the unchanged production Kkuk/Core sources.
@main
struct BenchmarkWorker {
    // The command-line spelling is only needed by the benchmark driver.
    private static let methods: [String: CompressionMethod] = {
        var values: [String: CompressionMethod] = [
            "lzma2": .lzma2, "lzma2-lc4": .lzma2LC4, "lzma2-text": .lzma2Text,
            "lzma2-4byte": .lzma2FourByte, "lzma2-font": .lzma2Font,
            "ppmd6": .ppmd6, "ppmd10": .ppmd10, "ppmd10-256": .ppmd10Large, "ppmd16": .ppmd16
        ]
        for distance in CompressionMethod.deltaDistances {
            values["delta-\(distance)"] = .delta(distance)
        }
        return values
    }()

    static func emit(_ value: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
    }
    static func describe(_ snapshot: InputSnapshot, budget: UInt64 = MemoryBudget.current()) -> [String: Any] {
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
        // Match the app's execution queue. Waiting for 7zz on the main thread
        // adds run-loop latency to every process launch.
        DispatchQueue.global(qos: .userInitiated).async {
            run()
            exit(0)
        }
        dispatchMain()
    }

    static func run() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.count == 3 && args[0] == "stage" {
                emit(try stage(URL(fileURLWithPath: args[1]), into: URL(fileURLWithPath: args[2])))
                return
            }
            guard args.count == 5, args[0] == "run", let dictionary = Int(args[3]),
                  args[4] == "auto" || methods[args[4]] != nil,
                  [16, 32, 64, 128, 256, 512, 1024].contains(dictionary) else {
                throw NSError(domain: "Benchmark", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Invalid worker arguments"])
            }
            let input = URL(fileURLWithPath: args[1]), engine = URL(fileURLWithPath: args[2])
            let totalStart = DispatchTime.now().uptimeNanoseconds
            let snapshot = try InputScanner.scan(input)
            let scanned = DispatchTime.now().uptimeNanoseconds
            let method = methods[args[4]]
            let budget = MemoryBudget.current()
            let preset = method == nil
                ? CompressionPreset.select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: budget)
                : CompressionPreset(dictionaryMiB: dictionary)
            var result = describe(snapshot, budget: budget)
            result["method"] = args[4]
            func seconds(_ start: UInt64, _ end: UInt64) -> Double {
                Double(end - start) / 1_000_000_000
            }
            var add = 0.0, verify = 0.0, listing = 0.0, rescan = 0.0
            var runs = 0
            let start = DispatchTime.now().uptimeNanoseconds
            var started = start
            var step: ArchiveJob.Step?
            do {
                let archive = try ArchiveJob(engine: engine).execute(
                    snapshot: snapshot, preset: preset, method: method,
                    memoryBudget: {
                        let final = MemoryBudget.current()
                        result["memory_budget_bytes"] = final
                        if method == nil {
                            result["current_dictionary_mib"] = preset.fitted(to: final).dictionaryMiB
                        }
                        return final
                    },
                    onProgress: { event in
                        switch event.stage {
                        case .verifying:
                            started = DispatchTime.now().uptimeNanoseconds
                        case .checkingContents:
                            let now = DispatchTime.now().uptimeNanoseconds
                            verify = seconds(started, now)
                            started = now
                        default: break
                        }
                    },
                    onStep: { next in
                        let now = DispatchTime.now().uptimeNanoseconds
                        if next == .compression { runs += 1 }
                        if next == .rescan { listing = seconds(started, now) }
                        if step == .compression { add += seconds(started, now) }
                        if step == .rescan { rescan = seconds(started, now) }
                        started = now
                        step = next
                    })
                let end = DispatchTime.now().uptimeNanoseconds
                result["status"] = "ok"
                result["archive_path"] = archive.url.path
                result["archive_bytes"] = archive.archiveBytes
                result["scan_seconds"] = seconds(totalStart, scanned)
                result["verify_seconds"] = verify
                result["listing_seconds"] = listing
                result["rescan_seconds"] = rescan
                result["add_seconds"] = add
                result["elapsed_seconds"] = seconds(start, end)
                result["total_seconds"] = seconds(totalStart, end)
                result["verification"] = "7zz test + path comparison + source rescan"
                result["compression_runs"] = runs
                result["selected_method"] = archive.hasBinaryGroup ? "mixed" : methods.first { $0.value == archive.method }?.key
                result["selected_dictionary_mib"] = archive.dictionaryMiB
                result["selected_order"] = archive.method.order
                result["selected_model_mib"] = archive.method.modelMiB
                result["estimated_memory_bytes"] = archive.plan.requiredBudget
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
