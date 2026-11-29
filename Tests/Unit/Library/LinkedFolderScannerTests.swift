import Foundation
import XCTest

@testable import WallpaperMachine

/// `LinkedFolderScanner` on a folder in the temporary directory.
final class LinkedFolderScannerTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "linked-folder-scanner-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let folder {
      if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
        for name in names {
          try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
      }
      try? FileManager.default.removeItem(at: folder)
    }
  }

  private func project(_ name: String, manifest: String = "{}", files: [String: Int] = [:]) throws -> URL {
    let url = folder.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data(manifest.utf8).write(to: url.appendingPathComponent("project.json"))
    for (file, size) in files { try Data(count: size).write(to: url.appendingPathComponent(file)) }
    return url
  }

  private func contents() throws -> LinkedFolderScan.Contents {
    guard case .contents(let contents) = LinkedFolderScanner.scanNow(at: folder) else {
      XCTFail("the folder could not be scanned")
      throw CocoaError(.fileReadUnknown)
    }
    return contents
  }

  func testWorkshopCopyIsFiledUnderItsManifestsID() throws {
    _ = try project("My copy", manifest: #"{"workshopid": "123456"}"#)
    XCTAssertEqual(try contents().items.map(\.libraryID), ["123456"])
  }

  func testSwappingTwoFilesNamesChangesAProjectsStamp() throws {
    let url = try project("Day", files: ["day.png": 10, "night.png": 20])
    let before = try XCTUnwrap(LinkedFolderScanner.projectStamp(url))
    let files = FileManager.default
    try files.moveItem(at: url.appendingPathComponent("day.png"), to: url.appendingPathComponent("swap"))
    try files.moveItem(at: url.appendingPathComponent("night.png"), to: url.appendingPathComponent("day.png"))
    try files.moveItem(at: url.appendingPathComponent("swap"), to: url.appendingPathComponent("night.png"))
    let after = try XCTUnwrap(LinkedFolderScanner.projectStamp(url))
    XCTAssertEqual(before.size, after.size)
    XCTAssertEqual(before.modified, after.modified)
    XCTAssertNotEqual(before, after)
  }

  func testUnreadableProjectIsStillPresent() throws {
    let url = try project("Ocean")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
    let contents = try contents()
    XCTAssertEqual(contents.items, [])
    XCTAssertTrue(contents.present.contains("Ocean"))
  }

  func testEvictedNestedAssetKeepsTheCompleteInstalledProject() throws {
    let url = try project("Ocean")
    let nested = url.appendingPathComponent("assets")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let asset = nested.appendingPathComponent("ocean.png")
    try Data([1]).write(to: asset)
    let before = try contents()
    let item = try XCTUnwrap(before.items.first)
    var record = LinkedFolderRecord(entries: [.init(path: item.path, libraryID: item.libraryID, stamp: item.stamp,
                                                    owned: true)])
    try FileManager.default.moveItem(at: asset, to: nested.appendingPathComponent(".ocean.png.icloud"))
    for _ in 0..<2 {
      let scan = try contents()
      XCTAssertEqual(scan.items, [])
      XCTAssertTrue(scan.present.contains("Ocean"))
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(scan), mirrorsDeletions: true, installed: ["Ocean"])
      XCTAssertEqual(plan.imports, [])
      XCTAssertEqual(plan.removals, [])
      record = plan.record
    }
    try FileManager.default.moveItem(at: nested.appendingPathComponent(".ocean.png.icloud"), to: asset)
    XCTAssertEqual(try contents().items.map(\.libraryID), ["Ocean"])
  }

  func testExternalVolumeTrashIsUnavailableEvenWhenReadable() throws {
    let trashed = folder.appendingPathComponent(".Trashes/501/Ocean")
    try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
    XCTAssertEqual(LinkedFolderScanner.scanNow(at: trashed), .unavailable)
  }

  func testUnresolvableBookmarkNeverFallsBackToReadablePath() async throws {
    let root = try XCTUnwrap(LinkedFolderSourceIdentity.read(folder))
    let link = LinkedFolder(path: folder.path, bookmark: Data([1, 2, 3]), sourceRoot: root)
    let scan = await LinkedFolderScanner().scan(link)
    XCTAssertEqual(scan, .unavailable)
  }

  func testRootReceiptFollowsOriginalButRejectsAReplacementEvenWithAResolvingBookmark() async throws {
    let files = FileManager.default
    let source = folder.appendingPathComponent("source")
    let moved = folder.appendingPathComponent("moved")
    try files.createDirectory(at: source, withIntermediateDirectories: true)
    let receipt = try XCTUnwrap(LinkedFolderSourceIdentity.read(source))
    var link = LinkedFolder(path: source.path, bookmark: try source.bookmarkData(), sourceRoot: receipt, mirrorsDeletions: true)
    link.record.pendingRemovals = ["previous"]
    let scanner = LinkedFolderScanner()
    guard case .contents(let before) = await scanner.scan(link) else { return XCTFail("original was not found") }
    let removal = LinkedFolderRemoval(link: link, scan: before)
    XCTAssertTrue(removal.sourceStillAllowsTrash("previous"))

    try files.moveItem(at: source, to: moved)
    guard case .contents(let renamed) = await scanner.scan(link) else { return XCTFail("original bookmark lost the renamed directory") }
    XCTAssertEqual(renamed.sourceRoot, receipt)
    try files.createDirectory(at: source, withIntermediateDirectories: false)
    XCTAssertFalse(removal.sourceStillAllowsTrash("previous"))
    link.bookmark = try source.bookmarkData()
    let wrongBookmark = await scanner.scan(link)
    XCTAssertEqual(wrongBookmark, .unavailable)
    link.bookmark = nil
    let wrongPath = await scanner.scan(link)
    XCTAssertEqual(wrongPath, .unavailable)
    guard case .contents(let replacement) = LinkedFolderScanner.scanNow(at: source) else { return XCTFail("replacement is readable") }
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: replacement).sourceStillAllowsTrash("previous"))
  }

  func testLegacyLinkDoesNotUseItsPathBookmarkOrOldInodeToAdoptARoot() async throws {
    let json: [String: Any] = [
      "id": UUID().uuidString, "path": folder.path, "bookmark": try folder.bookmarkData().base64EncodedString(), "mirrorsDeletions": true,
      "record": ["entries": [["path": "a.mp4", "libraryID": "local-a.mp4", "stamp": ["size": 1, "modified": 2],
                              "fileID": 42, "owned": true, "state": "leaving"]],
                 "pending": [:], "failed": [:], "pendingRemovals": ["old"], "heldRemovals": []]
    ]
    let link = try JSONDecoder().decode(LinkedFolder.self, from: JSONSerialization.data(withJSONObject: json))
    let scan = await LinkedFolderScanner().scan(link)
    XCTAssertEqual(scan, .unavailable)
    let plan = LinkedFolderPlanner.plan(record: link.record, scan: scan, mirrorsDeletions: true, installed: ["local-a.mp4", "old"])
    XCTAssertEqual(plan.record, link.record)
    XCTAssertEqual(plan.removals, [])
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: try contents()).sourceStillAllowsTrash("old"))
  }

  func testTrackedFileMovingOntoDeletedFilesNameKeepsItsOwnCopyAcrossScans() throws {
    let a = folder.appendingPathComponent("a.mp4"), b = folder.appendingPathComponent("b.mp4")
    try Data([1]).write(to: a)
    try Data([2]).write(to: b)
    let first = try contents()
    var link = LinkedFolder(path: folder.path, sourceRoot: first.sourceRoot, mirrorsDeletions: true)
    let installed = Set(first.items.map(\.libraryID))
    for item in first.items {
      LinkedFolderPlanner.recordImport(item, importedID: item.libraryID, owned: true, mirrorsDeletions: true,
                                       installedBefore: [], in: &link.record)
    }
    try FileManager.default.removeItem(at: a)
    try FileManager.default.moveItem(at: b, to: a)
    for _ in 0..<3 {
      let scan = try contents()
      let plan = LinkedFolderPlanner.plan(record: link.record, scan: .contents(scan), mirrorsDeletions: true, installed: installed)
      XCTAssertEqual(plan.record.entries.map(\.path), ["a.mp4"])
      XCTAssertEqual(plan.record.entries.map(\.libraryID), ["local-b.mp4"])
      XCTAssertEqual(plan.record.entries.map(\.owned), [true])
      XCTAssertEqual(plan.imports, [])
      XCTAssertEqual(plan.removals, [])
      link.record = plan.record
      let removal = LinkedFolderRemoval(link: link, scan: scan)
      XCTAssertFalse(removal.sourceStillAllowsTrash("local-a.mp4"))
      XCTAssertFalse(removal.sourceStillAllowsTrash("local-b.mp4"))
    }
  }

  func testEqualSizeAndDateAtomicReplacementsMustSettleIndividually() throws {
    let file = folder.appendingPathComponent("rain.mp4")
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    func replace(_ byte: UInt8) throws -> LinkedFolderScan.Item {
      try Data([byte]).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      return try XCTUnwrap(contents().items.first)
    }
    let original = try replace(1)
    var record = LinkedFolderRecord()
    LinkedFolderPlanner.recordImport(original, importedID: original.libraryID, owned: true, mirrorsDeletions: true, installedBefore: [], in: &record)
    func look() throws -> LinkedFolderPlanner.Plan {
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [original.libraryID])
      record = plan.record
      XCTAssertEqual(plan.removals, [])
      return plan
    }
    XCTAssertFalse(try look().needsRecheck)
    for byte: UInt8 in [2, 3] {
      let replacement = try replace(byte)
      XCTAssertEqual(replacement.stamp.size, original.stamp.size)
      XCTAssertEqual(replacement.stamp.modified, original.stamp.modified)
      let changing = try look()
      XCTAssertEqual(changing.imports, [])
      XCTAssertTrue(changing.needsRecheck)
    }
    let settled = try XCTUnwrap(look().imports.first)
    LinkedFolderPlanner.recordImport(settled, importedID: settled.libraryID, owned: true, mirrorsDeletions: true, installedBefore: [original.libraryID], in: &record)
    XCTAssertFalse(try look().needsRecheck)
    XCTAssertEqual(try look().imports, [])
  }

  func testUnidentifiedRenamedPlaceholderDefersDepartureUntilTheOriginalIsIdentifiable() throws {
    let old = folder.appendingPathComponent("before.mp4"), renamed = folder.appendingPathComponent("after.mp4")
    let placeholder = folder.appendingPathComponent(".after.mp4.icloud")
    try Data([7]).write(to: old)
    let item = try XCTUnwrap(contents().items.first)
    var record = LinkedFolderRecord(entries: [.init(path: item.path, libraryID: item.libraryID, stamp: item.stamp, owned: true)])
    try FileManager.default.moveItem(at: old, to: placeholder)
    for _ in 0..<2 {
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [item.libraryID])
      XCTAssertEqual(plan.record.entries.map(\.state), [.present])
      XCTAssertEqual(plan.removals, [])
      record = plan.record
    }
    try FileManager.default.moveItem(at: placeholder, to: renamed)
    let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [item.libraryID])
    XCTAssertEqual(plan.record.entries.map(\.path), ["after.mp4"])
    XCTAssertEqual(plan.record.entries.map(\.libraryID), [item.libraryID])
    XCTAssertEqual(plan.removals, [])
  }
}
