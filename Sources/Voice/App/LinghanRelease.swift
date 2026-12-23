import AppKit
import CryptoKit
import Security

enum UpdateFailure: Error {
    case release, download, incomplete, checksum, invalidPackage
    case installedSignature, missingTeam, teamMismatch, signature, location, busy, recovery
}

struct LinghanRelease: Decodable, Sendable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    struct Asset: Decodable, Sendable {
        let name: String
        let digest: String?
        let size: Int
    }

    static let project = "https://github.com/jeffincn/vibe-voice-oss"
    static let releases = URL(string: "\(project)/releases/latest")!
    static let endpoint = URL(string: "https://api.github.com/repos/jeffincn/vibe-voice-oss/releases/latest")!

    static func version(_ raw: String) throws -> [Int] {
        let pieces = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { throw UpdateFailure.release }
        return try pieces.map {
            guard let value = Int($0), value >= 0, String(value) == $0 else { throw UpdateFailure.release }
            return value
        }
    }

    func update(from current: String) throws -> UpdateDownload? {
        guard !draft, !prerelease, tag_name.hasPrefix("v") else { return nil }
        let number = String(tag_name.dropFirst())
        guard try Self.version(current).lexicographicallyPrecedes(Self.version(number)) else { return nil }
        let filename = "Linghan-\(tag_name).zip"
        guard let asset = assets.first(where: { $0.name == filename }),
              (1...200_000_000).contains(asset.size),
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              digest.count == 71, digest.dropFirst(7).allSatisfy(\.isHexDigit),
              let url = URL(string: "\(Self.project)/releases/download/\(tag_name)/\(filename)") else {
            throw UpdateFailure.invalidPackage
        }
        return UpdateDownload(version: number, url: url, digest: String(digest.dropFirst(7)), size: asset.size)
    }

    static func latest() async throws -> LinghanRelease {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateFailure.release }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

struct UpdateDownload: Sendable {
    let version: String
    let url: URL
    let digest: String
    let size: Int

    func verify(_ archive: URL) throws {
        // A retry can replace the contents at the same URL. Read fresh metadata
        // instead of a cached URLResourceValues size before mapping the file.
        let attributes = try FileManager.default.attributesOfItem(atPath: archive.path)
        guard (attributes[.size] as? NSNumber)?.intValue == size else {
            throw UpdateFailure.incomplete
        }
        let bytes = try Data(contentsOf: archive, options: .mappedIfSafe)
        let computed = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard computed == digest.lowercased() else { throw UpdateFailure.checksum }
    }

    func stage(for app: URL) async throws -> StagedUpdate {
        let (archive, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https" else { throw UpdateFailure.download }
        try verify(archive)
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: app, create: true)
        do {
            try Self.unpack(archive, in: folder)
            let staged = StagedUpdate(folder: folder)
            try staged.verify(for: app, version: version)
            return staged
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func unpack(_ archive: URL, in directory: URL) throws {
        // Only a single, self-contained app is a valid Linghan update.
        let list = Process()
        let output = Pipe()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        list.arguments = ["-Z", "-l", archive.path]
        list.standardOutput = output
        try list.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        list.waitUntilExit()
        let entries = String(decoding: bytes, as: UTF8.self).split(separator: "\n").dropFirst(2).dropLast()
        guard list.terminationStatus == 0, !entries.isEmpty else { throw UpdateFailure.invalidPackage }
        var unpacked = 0
        for entry in entries {
            let fields = entry.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: true)
            guard fields.count == 10, entry.first == "-" || entry.first == "d",
                  let size = Int(fields[3]), (0...500_000_000).contains(size),
                  fields[9].hasPrefix("Linghan.app/"), !fields[9].split(separator: "/").contains("..")
            else { throw UpdateFailure.invalidPackage }
            unpacked += size
            guard unpacked <= 500_000_000 else { throw UpdateFailure.invalidPackage }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, directory.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.invalidPackage }
    }
}

struct StagedUpdate: Sendable {
    let folder: URL
    var app: URL { folder.appendingPathComponent("Linghan.app") }
    private static let imePath = "Contents/Library/Input Methods/VibeVoiceInputMethod.app"
    private static let appID = "app.vibevoice.oss.macos"
    private static let imeID = "app.vibevoice.oss.inputmethod.pinyin"

    private static func code(_ url: URL) throws -> SecStaticCode {
        var result: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &result) == errSecSuccess,
              let result else { throw UpdateFailure.signature }
        return result
    }

    private static func validate(_ url: URL, identifier: String, team: String) throws {
        // Identify the reason for a rejection, but always require full Apple
        // chain, identifier and nested-code validation before installing.
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(try code(url), flags, requirement) == errSecSuccess else {
            throw UpdateFailure.signature
        }
    }

    static func info(_ bundle: URL, _ key: String) throws -> String {
        // Bundle caches Info.plist by URL even across a successful replacement.
        let path = bundle.appendingPathComponent("Contents/Info.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil)
        guard let value = (plist as? [String: Any])?[key] as? String else { throw UpdateFailure.invalidPackage }
        return value
    }

    private static func signingTeam(of bundle: URL) throws -> String {
        var details: CFDictionary?
        guard SecCodeCopySigningInformation(try code(bundle), SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &details) == errSecSuccess else {
            throw UpdateFailure.signature
        }
        guard let team = (details as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            throw UpdateFailure.missingTeam
        }
        return team
    }

    func verify(for installed: URL, version: String) throws {
        let team: String
        do {
            team = try Self.signingTeam(of: installed)
            try Self.validate(installed, identifier: Self.appID, team: team)
        } catch {
            throw UpdateFailure.installedSignature
        }
        let ime = app.appendingPathComponent(Self.imePath)
        for (bundle, identifier) in [(app, Self.appID), (ime, Self.imeID)] {
            guard try Self.signingTeam(of: bundle) == team else { throw UpdateFailure.teamMismatch }
            try Self.validate(bundle, identifier: identifier, team: team)
        }
        guard try Self.info(app, "CFBundleShortVersionString") == version,
              try Self.info(ime, "CFBundleShortVersionString") == version,
              try Self.info(app, "CFBundleIdentifier") == Self.appID,
              try Self.info(ime, "CFBundleIdentifier") == Self.imeID else {
            throw UpdateFailure.invalidPackage
        }
    }

    /// Update the previously installed input source, never install a new one
    /// implicitly. Swap Contents if the parent is managed by macOS.
    func replacements(for installed: URL) throws -> [BundleSwap] {
        let fm = FileManager.default
        let applications = fm.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        guard installed.lastPathComponent == "Linghan.app",
              applications.contains(where: { $0.path == installed.deletingLastPathComponent().path }),
              installed.resolvingSymlinksInPath().path == installed.path else { throw UpdateFailure.location }
        var swaps = [BundleSwap(installed: installed, staged: app)]
        let newInput = app.appendingPathComponent(Self.imePath)
        for library in fm.urls(for: .libraryDirectory, in: [.localDomainMask, .userDomainMask]) {
            let input = library.appendingPathComponent("Input Methods/VibeVoiceInputMethod.app")
            guard fm.fileExists(atPath: input.path) else { continue }
            guard input.resolvingSymlinksInPath().path == input.path,
                  try Self.info(input, "CFBundleIdentifier") == Self.imeID,
                  let newBuild = Int(try Self.info(newInput, "CFBundleVersion")),
                  let oldBuild = Int(try Self.info(input, "CFBundleVersion")) else { throw UpdateFailure.location }
            guard newBuild > oldBuild else { break }
            let stagedInput = folder.appendingPathComponent("Input.app")
            try fm.copyItem(at: newInput, to: stagedInput)
            swaps.append(BundleSwap(installed: input.appendingPathComponent("Contents"),
                                    staged: stagedInput.appendingPathComponent("Contents")))
            break
        }
        return swaps
    }
}

struct BundleSwap: Sendable {
    let installed: URL
    let staged: URL

    func exchange() throws {
        guard renamex_np(installed.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateFailure.location
        }
    }

    /// Keep the old bundles until Launch Services accepts the new instance.
    @MainActor
    static func install(_ swaps: [Self], launch: () async throws -> Void) async throws {
        var applied: [Self] = []
        do {
            for swap in swaps {
                try swap.exchange()
                applied.append(swap)
            }
            try await launch()
        } catch {
            var recovered = true
            for swap in applied.reversed() {
                do { try swap.exchange() } catch { recovered = false }
            }
            if !recovered { throw UpdateFailure.recovery }
            throw error
        }
    }
}
