import AppKit
import CryptoKit
import OSLog
import Security

private let updaterLogger = Logger(subsystem: "app.vibevoice.oss.macos", category: "Updater")

enum UpdateFailure: Error {
    case release, download, incomplete, checksum, invalidPackage
    case installedSignature, missingTeam, teamMismatch, signature, location, busy, recovery, cancelled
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
        process.arguments = ["-x", "-k", "--norsrc", archive.path, directory.path]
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

    enum SwapError: Error {
        case permissionDenied
    }

    typealias PrivilegedExecutor = @Sendable ([BundleSwap], Bool) async throws -> Void

    func exchange() throws {
        guard renamex_np(installed.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            if code == EACCES || code == EPERM {
                updaterLogger.info("Unprivileged swap denied (errno=\(code)) for \(self.installed.path, privacy: .public); administrator privileges required")
                throw SwapError.permissionDenied
            }
            updaterLogger.error("Bundle swap failed (errno=\(code)) for \(self.installed.path, privacy: .public)")
            throw UpdateFailure.location
        }
    }

    /// Keep the old bundles until Launch Services accepts the new instance.
    /// Falls back to a single administrator-authorized swap when targets are
    /// root-owned (such as bundles installed by `.pkg` under `/Applications`
    /// or `/Library/Input Methods`).
    @MainActor
    static func install(
        _ swaps: [Self],
        elevate: PrivilegedExecutor? = Self.runPrivilegedSwaps,
        launch: () async throws -> Void
    ) async throws {
        var applied: [Self] = []
        var usedElevation = false

        for swap in swaps {
            do {
                try swap.exchange()
                applied.append(swap)
            } catch SwapError.permissionDenied {
                try rollbackUnprivileged(applied)
                applied.removeAll()
                usedElevation = true
                break
            } catch {
                try rollbackUnprivileged(applied)
                throw error
            }
        }

        if usedElevation {
            guard let elevate else { throw UpdateFailure.location }
            try await elevate(swaps, false)
        }

        do {
            try await launch()
        } catch {
            if usedElevation {
                guard let elevate else { throw UpdateFailure.recovery }
                do {
                    try await elevate(swaps, true)
                } catch {
                    throw UpdateFailure.recovery
                }
            } else {
                try rollbackUnprivileged(applied)
            }
            throw error
        }
    }

    private static func rollbackUnprivileged(_ applied: [Self]) throws {
        var recovered = true
        for swap in applied.reversed() {
            do { try swap.exchange() } catch { recovered = false }
        }
        if !recovered { throw UpdateFailure.recovery }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func buildPrivilegedSwapScript(
        _ swaps: [Self],
        rollback: Bool,
        userOwner: String
    ) throws -> String {
        guard !swaps.isEmpty else { throw UpdateFailure.location }
        for swap in swaps {
            for path in [swap.installed.path, swap.staged.path] {
                guard path.hasPrefix("/"),
                      !path.contains("\0"),
                      !path.contains("\n"),
                      !path.contains("\r") else {
                    throw UpdateFailure.location
                }
            }
        }

        let installedArray = swaps.map { shellQuote($0.installed.path) }.joined(separator: " ")
        let stagedArray = swaps.map { shellQuote($0.staged.path) }.joined(separator: " ")
        let quotedUserOwner = shellQuote(userOwner)

        if rollback {
            return """
            #!/bin/zsh
            set -uo pipefail
            INSTALLED=(\(installedArray))
            STAGED=(\(stagedArray))
            LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
            RECOVERY_OK=1

            for (( i=${#INSTALLED}; i>=1; i-- )); do
                inst="${INSTALLED[i]}"
                stg="${STAGED[i]}"
                tmp="${stg}.swap-tmp"
                owner_file="${stg}.orig-owner"
                owner=""
                if [[ -f "$owner_file" ]]; then
                    owner=$(<"$owner_file")
                fi
                if [[ "$inst" == *"/Input Methods/"* ]]; then
                    /usr/bin/killall VibeVoiceInputMethod 2>/dev/null || true
                fi
                /bin/rm -rf "$tmp"
                if /bin/mv "$inst" "$tmp" && /bin/mv "$stg" "$inst" && /bin/mv "$tmp" "$stg"; then
                    if [[ "$(/usr/bin/id -u)" == "0" && -n "$owner" ]]; then
                        /usr/sbin/chown -R "$owner" "$inst" || RECOVERY_OK=0
                    fi
                    /bin/rm -f "$owner_file"
                    target_app="$inst"
                    [[ "$target_app" == */Contents ]] && target_app="${target_app:h}"
                    "$LSREGISTER" -f "$target_app" >/dev/null 2>&1 || true
                else
                    RECOVERY_OK=0
                fi
            done

            if [[ "$RECOVERY_OK" != "1" ]]; then
                echo "LINGHAN_SWAP_RECOVERY_FAILED" >&2
                exit 42
            fi
            exit 0
            """
        }

        return """
        #!/bin/zsh
        set -uo pipefail
        INSTALLED=(\(installedArray))
        STAGED=(\(stagedArray))
        USER_OWNER=\(quotedUserOwner)
        LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        typeset -a APPLIED
        typeset -a OWNERS

        rollback_all() {
            local failed_index="$1"
            local inst="${INSTALLED[failed_index]}"
            local stg="${STAGED[failed_index]}"
            local tmp="${stg}.swap-tmp"
            local ok=1

            if [[ ! -e "$inst" && -e "$tmp" ]]; then
                /bin/mv "$tmp" "$inst" || ok=0
            elif [[ -e "$inst" && -e "$tmp" && ! -e "$stg" ]]; then
                /bin/mv "$inst" "$stg" && /bin/mv "$tmp" "$inst" || ok=0
            fi

            for (( j=${#APPLIED}; j>=1; j-- )); do
                local idx="${APPLIED[j]}"
                local r_inst="${INSTALLED[idx]}"
                local r_stg="${STAGED[idx]}"
                local r_tmp="${r_stg}.swap-tmp"
                local r_owner="${OWNERS[j]}"
                /bin/rm -rf "$r_tmp"
                if /bin/mv "$r_inst" "$r_tmp" && /bin/mv "$r_stg" "$r_inst" && /bin/mv "$r_tmp" "$r_stg"; then
                    if [[ "$(/usr/bin/id -u)" == "0" && -n "$r_owner" ]]; then
                        /usr/sbin/chown -R "$r_owner" "$r_inst" || ok=0
                    fi
                else
                    ok=0
                fi
            done

            if [[ "$ok" != "1" ]]; then
                echo "LINGHAN_SWAP_RECOVERY_FAILED" >&2
                exit 42
            fi
            exit 1
        }

        for (( i=1; i<=${#INSTALLED}; i++ )); do
            inst="${INSTALLED[i]}"
            stg="${STAGED[i]}"
            tmp="${stg}.swap-tmp"
            owner_file="${stg}.orig-owner"

            if [[ ! -e "$inst" || ! -e "$stg" ]]; then
                rollback_all "$i"
            fi

            owner=$(/usr/bin/stat -f '%u:%g' "$inst") || rollback_all "$i"
            printf '%s' "$owner" > "$owner_file" || rollback_all "$i"

            if [[ "$inst" == *"/Input Methods/"* ]]; then
                /usr/bin/killall VibeVoiceInputMethod 2>/dev/null || true
            fi

            /bin/rm -rf "$tmp"
            if ! /bin/mv "$inst" "$tmp" || ! /bin/mv "$stg" "$inst" || ! /bin/mv "$tmp" "$stg"; then
                rollback_all "$i"
            fi

            APPLIED+=("$i")
            OWNERS+=("$owner")

            if [[ "$(/usr/bin/id -u)" == "0" ]]; then
                /usr/sbin/chown -R "$owner" "$inst" || rollback_all "$i"
                /usr/sbin/chown -R "$USER_OWNER" "$stg" "$owner_file" || true
            fi

            target_app="$inst"
            [[ "$target_app" == */Contents ]] && target_app="${target_app:h}"
            /usr/bin/xattr -cr "$target_app" 2>/dev/null || true
            "$LSREGISTER" -f "$target_app" >/dev/null 2>&1 || true
        done
        exit 0
        """
    }

    @Sendable
    static func runPrivilegedSwaps(_ swaps: [Self], rollback: Bool) async throws {
        let userOwner = "\(getuid()):\(getgid())"
        let script = try buildPrivilegedSwapScript(swaps, rollback: rollback, userOwner: userOwner)
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linghan-update-\(UUID().uuidString).zsh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let command = "/bin/zsh " + shellQuote(scriptURL.path)
        let (status, stderr) = try await Task.detached(priority: .userInitiated) { () throws -> (Int32, String) in
            let process = Process()
            let errPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with administrator privileges",
                "-e", "end run",
                "--", command,
            ]
            process.standardError = errPipe
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: errData, as: UTF8.self))
        }.value

        guard status == 0 else {
            if stderr.contains("(-128)") {
                updaterLogger.info("User cancelled administrator authorization for update")
                throw UpdateFailure.cancelled
            }
            if stderr.contains("LINGHAN_SWAP_RECOVERY_FAILED") {
                updaterLogger.error("Privileged swap rollback failed: \(stderr, privacy: .public)")
                throw UpdateFailure.recovery
            }
            updaterLogger.error("Privileged swap failed (status=\(status)): \(stderr, privacy: .public)")
            throw UpdateFailure.location
        }
    }
}
