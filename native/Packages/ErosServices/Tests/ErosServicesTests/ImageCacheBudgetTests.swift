import Foundation
import XCTest
@testable import ErosServices

final class ImageCacheBudgetTests: XCTestCase {
    func testRepeatedConfigurationDoesNotRescanOrSort() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let roots = ["reader", "preview"].map { root.appendingPathComponent($0) }
        for dir in roots {
            try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true)
            for n in 0..<64 { try Data(repeating:1, count:8192).write(to:dir.appendingPathComponent(String(n))) }
        }
        for _ in 0..<3 {
            let budget = ImageCacheBudget()
            let start = ContinuousClock.now
            for _ in 0...10 {
                try await budget.configure(roots:roots, mebibytes:1)
                _ = try await budget.trimIfManaged(root:roots[0], afterWrite:false)
            }
            let elapsed = start.duration(to:.now)
            try await Task.sleep(for:.milliseconds(1150))
            let scans = await budget.scans, sorts = await budget.sorts
            print("Image cache: 128 files 1048576 bytes scans=\(scans) sorts=\(sorts) setup=\(elapsed)")
            XCTAssertEqual(scans,1)
            XCTAssertEqual(sorts,0)
        }
    }

    func testCreatingConfiguredFolderKeepsBudgetAndDoesNotTriggerReconfiguration() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        defer { try? fm.removeItem(at: root) }
        let budget = ImageCacheBudget()
        try await budget.configure(roots: [root], mebibytes: 1)

        let created = URL(fileURLWithPath: root.path, isDirectory: true)
        try fm.createDirectory(at: created, withIntermediateDirectories: true)
        let managed = try await budget.trimIfManaged(root: created, afterWrite: false)
        XCTAssertTrue(managed)
        try await budget.configure(roots: [created], mebibytes: 1)
        let scans = await budget.scans
        XCTAssertEqual(scans, 1)
    }

    func testCombinedLimitAndUnlimitedPreserveSiblingDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = [root.appendingPathComponent("reader"), root.appendingPathComponent("thumb")]
        for directory in roots { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let files = roots.map { $0.appendingPathComponent("image") }
        for (index,file) in files.enumerated() {
            try Data(repeating: 1,count: 700000).write(to: file)
            try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(index))],ofItemAtPath:file.path)
        }
        let download = root.appendingPathComponent("download"); try Data([7]).write(to: download)
        let budget = ImageCacheBudget()
        try await budget.configure(roots:roots,mebibytes:0)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath:$0.path) })
        try await budget.configure(roots:roots,mebibytes:1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:files[1].path))
        XCTAssertEqual(try Data(contentsOf:download),Data([7]))
    }
}
