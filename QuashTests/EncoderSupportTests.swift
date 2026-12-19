import Foundation
import Testing
@testable import Quash

@Suite("EncoderSupport file helpers")
struct EncoderSupportTests {

    @Test("fileSize reports bytes, nil for a missing file")
    func fileSize() throws {
        let dir = try TemporaryDirectory()
        let url = dir.file("a.bin")
        try Data(count: 12_345).write(to: url)
        #expect(EncoderSupport.fileSize(url) == 12_345)
        #expect(EncoderSupport.fileSize(dir.file("missing.bin")) == nil)
    }

    /// The encoder polls a growing work file through one URL, then measures it when
    /// the pass ends. A cached size made every pass look tiny, so the search accepted
    /// an 11.69 MB file for a 1 MB target.
    @Test("fileSize sees a file grow when asked through the same URL")
    func fileSizeIsNotCached() throws {
        let dir = try TemporaryDirectory()
        let url = dir.file("growing.bin")
        try Data(count: 1_000).write(to: url)
        #expect(EncoderSupport.fileSize(url) == 1_000)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: 49_000))
        try handle.close()
        #expect(EncoderSupport.fileSize(url) == 50_000)
    }

    @Test("copyFile copies contents and replaces an existing destination")
    func copyReplaces() throws {
        let dir = try TemporaryDirectory()
        let src = dir.file("src.bin"), dst = dir.file("dst.bin")
        let payload = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: src)
        try Data("stale".utf8).write(to: dst)

        try EncoderSupport.copyFile(from: src, to: dst)

        #expect(try Data(contentsOf: dst) == payload)
        #expect(try Data(contentsOf: src) == payload)   // source untouched
    }

    /// The temporary directory is on APFS, so the clone path should be taken:
    /// it reports progress exactly once, at 1.0 (the chunked fallback reports per chunk).
    @Test("copyFile clones on APFS")
    func copyClonesOnAPFS() throws {
        let dir = try TemporaryDirectory()
        let src = dir.file("src.bin"), dst = dir.file("dst.bin")
        let size: Int64 = 12 * 1024 * 1024                  // larger than one 4 MB chunk
        try Data(count: Int(size)).write(to: src)

        var reports: [Double] = []
        try EncoderSupport.copyFile(from: src, to: dst) { reports.append($0) }

        #expect(reports == [1.0])
        #expect(EncoderSupport.fileSize(dst) == size)
    }

    @Test("copyFile throws for a missing source and leaves no partial file")
    func copyMissingSource() throws {
        let dir = try TemporaryDirectory()
        let dst = dir.file("dst.bin")
        #expect(throws: (any Error).self) {
            try EncoderSupport.copyFile(from: dir.file("missing.bin"), to: dst)
        }
        #expect(!FileManager.default.fileExists(atPath: dst.path))
    }
}
