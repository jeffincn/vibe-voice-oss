import Darwin
import Foundation

public struct NgramWordInfo: Equatable, Sendable {
    public static let flagAllHan: UInt16 = 1 << 0
    public static let flagEnglishOrMixed: UInt16 = 1 << 1
    public static let flagFunctionWord: UInt16 = 1 << 2
    public static let flagSentenceEnding: UInt16 = 1 << 3

    public let id: UInt32
    public let unigramLogProb: Double
    public let flags: UInt16

    public var isAllHan: Bool { (flags & Self.flagAllHan) != 0 }
    public var isEnglishOrMixed: Bool { (flags & Self.flagEnglishOrMixed) != 0 }
    public var isFunctionWord: Bool { (flags & Self.flagFunctionWord) != 0 }
    public var isSentenceEnding: Bool { (flags & Self.flagSentenceEnding) != 0 }
}

public struct NgramPostingHit: Equatable, Sendable {
    public let text: String
    public let logProb: Double
    public let pmi: Double
    public let domain: AppSceneBucket
    public let isEnglishOrMixed: Bool
    public let isCuratedOverride: Bool
    public let isFunctionWord: Bool
}

/// Zero-dependency read-only POSIX `mmap` reader for the `LHAN` v1 compressed
/// 2-gram / 3-gram association binary built by `scripts/association/compile_ngram_bin.py`.
///
/// Cold start is sub-millisecond with lazy paging; unaligned reads are used so
/// arbitrary mmap offsets can never trap on Apple Silicon.
public final class MmapNgramStore: @unchecked Sendable {
    public static let shared = MmapNgramStore()

    static let headerSize = 88
    static let vocabHashEntrySize = 16
    static let bigramIndexEntrySize = 8
    static let trigramIndexEntrySize = 16
    static let postingSize = 8
    private static let magic: UInt32 = 0x4E41_484C // "LHAN" little-endian
    private static let supportedVersion: UInt16 = 1

    private static let postFlagEnglishOrMixed: UInt8 = 1 << 2
    private static let postFlagCuratedOverride: UInt8 = 1 << 3
    private static let postFlagFunctionWord: UInt8 = 1 << 4

    private final class MappedFile: @unchecked Sendable {
        let base: UnsafeRawPointer
        let length: Int
        let vocabCount: Int
        let bigramPostingCount: Int
        let trigramKeyCount: Int
        let trigramPostingCount: Int
        let vocabHashTableOffset: Int
        let vocabOffsetsOffset: Int
        let vocabBlobOffset: Int
        let vocabBlobLength: Int
        let bigramIndexOffset: Int
        let bigramPostingsOffset: Int
        let trigramIndexOffset: Int
        let trigramPostingsOffset: Int

        init?(url: URL) {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size >= MmapNgramStore.headerSize else {
                return nil
            }
            let fileLength = Int(st.st_size)
            guard let ptr = mmap(nil, fileLength, PROT_READ, MAP_PRIVATE, fd, 0),
                  ptr != MAP_FAILED else {
                return nil
            }
            let raw = UnsafeRawPointer(ptr)

            let magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            let version = raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian
            guard magic == MmapNgramStore.magic, version == MmapNgramStore.supportedVersion else {
                munmap(ptr, fileLength)
                return nil
            }

            let vocabCount = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian)
            let bigramPostingCount = Int(raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian)
            let trigramKeyCount = Int(raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian)
            let trigramPostingCount = Int(raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian)

            let vHashOff = Int(raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self).littleEndian)
            let vOffOff = Int(raw.loadUnaligned(fromByteOffset: 32, as: UInt64.self).littleEndian)
            let vBlobOff = Int(raw.loadUnaligned(fromByteOffset: 40, as: UInt64.self).littleEndian)
            let biIdxOff = Int(raw.loadUnaligned(fromByteOffset: 48, as: UInt64.self).littleEndian)
            let biPostOff = Int(raw.loadUnaligned(fromByteOffset: 56, as: UInt64.self).littleEndian)
            let triIdxOff = Int(raw.loadUnaligned(fromByteOffset: 64, as: UInt64.self).littleEndian)
            let triPostOff = Int(raw.loadUnaligned(fromByteOffset: 72, as: UInt64.self).littleEndian)

            // Strict bounds validation against file length (prevent OOB reads on corrupted files).
            func fits(_ offset: Int, _ count: Int, _ stride: Int) -> Bool {
                guard offset >= MmapNgramStore.headerSize, count >= 0, stride >= 0 else { return false }
                let (byteLen, ov1) = count.multipliedReportingOverflow(by: stride)
                guard !ov1 else { return false }
                let (end, ov2) = offset.addingReportingOverflow(byteLen)
                return !ov2 && end <= fileLength
            }

            guard vocabCount >= 0,
                  fits(vHashOff, vocabCount, MmapNgramStore.vocabHashEntrySize),
                  fits(vOffOff, vocabCount + 1, 4),
                  fits(biIdxOff, vocabCount, MmapNgramStore.bigramIndexEntrySize),
                  fits(biPostOff, bigramPostingCount, MmapNgramStore.postingSize),
                  fits(triIdxOff, trigramKeyCount, MmapNgramStore.trigramIndexEntrySize),
                  fits(triPostOff, trigramPostingCount, MmapNgramStore.postingSize),
                  vBlobOff >= MmapNgramStore.headerSize,
                  vBlobOff <= biIdxOff else {
                munmap(ptr, fileLength)
                return nil
            }

            self.base = raw
            self.length = fileLength
            self.vocabCount = vocabCount
            self.bigramPostingCount = bigramPostingCount
            self.trigramKeyCount = trigramKeyCount
            self.trigramPostingCount = trigramPostingCount
            self.vocabHashTableOffset = vHashOff
            self.vocabOffsetsOffset = vOffOff
            self.vocabBlobOffset = vBlobOff
            self.vocabBlobLength = biIdxOff - vBlobOff
            self.bigramIndexOffset = biIdxOff
            self.bigramPostingsOffset = biPostOff
            self.trigramIndexOffset = triIdxOff
            self.trigramPostingsOffset = triPostOff

            // Validate final vocab offset stays inside the blob.
            if vocabCount > 0 {
                let endOff = Int(raw.loadUnaligned(fromByteOffset: vOffOff + vocabCount * 4, as: UInt32.self).littleEndian)
                if endOff > self.vocabBlobLength {
                    munmap(ptr, fileLength)
                    return nil
                }
            }
        }

        deinit {
            munmap(UnsafeMutableRawPointer(mutating: base), length)
        }

        @inline(__always)
        private func fnv1a64(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
            var hash: UInt64 = 14695981039346656037
            for byte in bytes {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            return hash
        }

        @inline(__always)
        func wordBytes(id: UInt32) -> (ptr: UnsafeRawPointer, count: Int)? {
            let idx = Int(id)
            guard idx >= 0, idx < vocabCount else { return nil }
            let start = Int(base.loadUnaligned(fromByteOffset: vocabOffsetsOffset + idx * 4, as: UInt32.self).littleEndian)
            let end = Int(base.loadUnaligned(fromByteOffset: vocabOffsetsOffset + (idx + 1) * 4, as: UInt32.self).littleEndian)
            guard start >= 0, end >= start, end <= vocabBlobLength else { return nil }
            return (base.advanced(by: vocabBlobOffset + start), end - start)
        }

        func wordString(id: UInt32) -> String? {
            guard let slice = wordBytes(id: id) else { return nil }
            let buffer = UnsafeRawBufferPointer(start: slice.ptr, count: slice.count)
            return String(decoding: buffer, as: UTF8.self)
        }

        func wordInfo(for text: String) -> NgramWordInfo? {
            guard vocabCount > 0, !text.isEmpty else { return nil }
            var query = text
            return query.withUTF8 { utf8 -> NgramWordInfo? in
                let rawQuery = UnsafeRawBufferPointer(utf8)
                let targetHash = fnv1a64(rawQuery)
                var lo = 0
                var hi = vocabCount - 1
                while lo <= hi {
                    let mid = (lo + hi) >> 1
                    let entryOff = vocabHashTableOffset + mid * MmapNgramStore.vocabHashEntrySize
                    let midHash = base.loadUnaligned(fromByteOffset: entryOff, as: UInt64.self).littleEndian
                    if midHash < targetHash {
                        lo = mid + 1
                    } else if midHash > targetHash {
                        hi = mid - 1
                    } else {
                        var cursor = mid
                        while cursor > 0 {
                            let prevOff = vocabHashTableOffset + (cursor - 1) * MmapNgramStore.vocabHashEntrySize
                            let prevHash = base.loadUnaligned(fromByteOffset: prevOff, as: UInt64.self).littleEndian
                            if prevHash != targetHash { break }
                            cursor -= 1
                        }
                        while cursor < vocabCount {
                            let curOff = vocabHashTableOffset + cursor * MmapNgramStore.vocabHashEntrySize
                            let curHash = base.loadUnaligned(fromByteOffset: curOff, as: UInt64.self).littleEndian
                            if curHash != targetHash { break }
                            let wid = base.loadUnaligned(fromByteOffset: curOff + 8, as: UInt32.self).littleEndian
                            if let slice = wordBytes(id: wid), slice.count == rawQuery.count {
                                if memcmp(slice.ptr, rawQuery.baseAddress, slice.count) == 0 {
                                    let lpQ16 = base.loadUnaligned(fromByteOffset: curOff + 12, as: Int16.self).littleEndian
                                    let wflags = base.loadUnaligned(fromByteOffset: curOff + 14, as: UInt16.self).littleEndian
                                    return NgramWordInfo(
                                        id: wid,
                                        unigramLogProb: Double(lpQ16) / 2500.0,
                                        flags: wflags
                                    )
                                }
                            }
                            cursor += 1
                        }
                        return nil
                    }
                }
                return nil
            }
        }

        private func readPostings(baseOffset: Int, start: Int, count: Int, totalCount: Int, limit: Int) -> [NgramPostingHit] {
            guard count > 0, limit > 0, start >= 0, start + count <= totalCount else { return [] }
            let n = min(count, limit)
            var out: [NgramPostingHit] = []
            out.reserveCapacity(n)
            for i in 0..<n {
                let off = baseOffset + (start + i) * MmapNgramStore.postingSize
                let nextID = base.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian
                let lpQ16 = base.loadUnaligned(fromByteOffset: off + 4, as: Int16.self).littleEndian
                let pmiQ8 = Int8(bitPattern: base.loadUnaligned(fromByteOffset: off + 6, as: UInt8.self))
                let flags = base.loadUnaligned(fromByteOffset: off + 7, as: UInt8.self)
                guard let word = wordString(id: nextID) else { continue }
                out.append(NgramPostingHit(
                    text: word,
                    logProb: Double(lpQ16) / 2500.0,
                    pmi: Double(pmiQ8) / 10.0 + 6.3,
                    domain: AppSceneBucket(domainTag: flags),
                    isEnglishOrMixed: (flags & MmapNgramStore.postFlagEnglishOrMixed) != 0,
                    isCuratedOverride: (flags & MmapNgramStore.postFlagCuratedOverride) != 0,
                    isFunctionWord: (flags & MmapNgramStore.postFlagFunctionWord) != 0
                ))
            }
            return out
        }

        func bigramCandidates(after w1: String, limit: Int) -> [NgramPostingHit] {
            guard let info = wordInfo(for: w1) else { return [] }
            let idxOff = bigramIndexOffset + Int(info.id) * MmapNgramStore.bigramIndexEntrySize
            let postOff = Int(base.loadUnaligned(fromByteOffset: idxOff, as: UInt32.self).littleEndian)
            let postCount = Int(base.loadUnaligned(fromByteOffset: idxOff + 4, as: UInt16.self).littleEndian)
            return readPostings(
                baseOffset: bigramPostingsOffset,
                start: postOff,
                count: postCount,
                totalCount: bigramPostingCount,
                limit: limit
            )
        }

        func trigramCandidates(after w2: String, _ w1: String, limit: Int) -> [NgramPostingHit] {
            guard trigramKeyCount > 0,
                  let info2 = wordInfo(for: w2),
                  let info1 = wordInfo(for: w1) else { return [] }
            let pairKey = (UInt64(info2.id) << 32) | UInt64(info1.id)
            var lo = 0
            var hi = trigramKeyCount - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let entryOff = trigramIndexOffset + mid * MmapNgramStore.trigramIndexEntrySize
                let midKey = base.loadUnaligned(fromByteOffset: entryOff, as: UInt64.self).littleEndian
                if midKey < pairKey {
                    lo = mid + 1
                } else if midKey > pairKey {
                    hi = mid - 1
                } else {
                    let postOff = Int(base.loadUnaligned(fromByteOffset: entryOff + 8, as: UInt32.self).littleEndian)
                    let postCount = Int(base.loadUnaligned(fromByteOffset: entryOff + 12, as: UInt16.self).littleEndian)
                    return readPostings(
                        baseOffset: trigramPostingsOffset,
                        start: postOff,
                        count: postCount,
                        totalCount: trigramPostingCount,
                        limit: limit
                    )
                }
            }
            return []
        }
    }

    private let lock = NSLock()
    private var mapped: MappedFile?
    private var loadedURL: URL?
    private var loading = false

    public var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return mapped != nil
    }

    public var vocabCount: Int {
        lock.lock(); defer { lock.unlock() }
        return mapped?.vocabCount ?? 0
    }

    public var bigramPostingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return mapped?.bigramPostingCount ?? 0
    }

    public var trigramPostingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return mapped?.trigramPostingCount ?? 0
    }

    public init() {}

    public static func defaultUserOverrideURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/Lexicon/associations.ngram.bin")
    }

    public static func bundledBinaryURL(bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "associations", withExtension: "ngram.bin", subdirectory: "Lexicon")
            ?? bundle.url(forResource: "associations", withExtension: "ngram.bin")
    }

    public func ensureLoaded(bundle: Bundle = .main) {
        lock.lock()
        if mapped != nil || loading {
            lock.unlock()
            return
        }
        loading = true
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.loadDefault(bundle: bundle)
        }
    }

    @discardableResult
    public func prepareForUse(bundle: Bundle = .main) -> Bool {
        if isReady { return true }
        loadDefault(bundle: bundle)
        return isReady
    }

    @discardableResult
    public func loadSynchronously(from url: URL) -> Bool {
        let next = MappedFile(url: url)
        lock.lock()
        mapped = next
        loadedURL = next != nil ? url : nil
        loading = false
        lock.unlock()
        return next != nil
    }

    public func unload() {
        lock.lock()
        mapped = nil
        loadedURL = nil
        loading = false
        lock.unlock()
    }

    private func loadDefault(bundle: Bundle) {
        let candidates = [Self.defaultUserOverrideURL(), Self.bundledBinaryURL(bundle: bundle)].compactMap { $0 }
        var loaded: MappedFile?
        var chosen: URL?
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let file = MappedFile(url: url) {
                loaded = file
                chosen = url
                break
            }
        }
        lock.lock()
        mapped = loaded
        loadedURL = chosen
        loading = false
        lock.unlock()
    }

    public func wordInfo(for text: String) -> NgramWordInfo? {
        let snapshot: MappedFile?
        lock.lock(); snapshot = mapped; lock.unlock()
        return snapshot?.wordInfo(for: text)
    }

    public func bigramCandidates(after w1: String, limit: Int = 24) -> [NgramPostingHit] {
        let snapshot: MappedFile?
        lock.lock(); snapshot = mapped; lock.unlock()
        return snapshot?.bigramCandidates(after: w1, limit: limit) ?? []
    }

    public func trigramCandidates(after w2: String, _ w1: String, limit: Int = 12) -> [NgramPostingHit] {
        let snapshot: MappedFile?
        lock.lock(); snapshot = mapped; lock.unlock()
        return snapshot?.trigramCandidates(after: w2, w1, limit: limit) ?? []
    }
}
