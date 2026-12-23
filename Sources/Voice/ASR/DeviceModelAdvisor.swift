import Foundation

struct DeviceHardwareProfile: Equatable, Sendable {
    let chipName: String
    let memoryGB: Int
    let isAppleSilicon: Bool
    let cpuCores: Int

    static func detect() -> DeviceHardwareProfile {
        #if arch(arm64)
        let isArm64 = true
        #else
        let isArm64 = false
        #endif
        let rawBytes = ProcessInfo.processInfo.physicalMemory
        let memoryGB = max(1, Int((Double(rawBytes) / 1_073_741_824.0).rounded()))
        let cpuCores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let chipName = sysctlString("machdep.cpu.brand_string")
            ?? (isArm64 ? "Apple Silicon" : "Intel Mac")
        return DeviceHardwareProfile(
            chipName: chipName,
            memoryGB: memoryGB,
            isAppleSilicon: isArm64,
            cpuCores: cpuCores
        )
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let trimmed = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct WhisperModelPreset: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let hudBadgeName: String
    let estimatedMB: Int
    let isFastForLivePartials: Bool

    static let catalog: [WhisperModelPreset] = [
        WhisperModelPreset(
            id: "tiny",
            displayName: "tiny (~75 MB · 极速轻量)",
            hudBadgeName: "Whisper tiny",
            estimatedMB: 75,
            isFastForLivePartials: true
        ),
        WhisperModelPreset(
            id: "base",
            displayName: "base (~145 MB · 快速)",
            hudBadgeName: "Whisper base",
            estimatedMB: 145,
            isFastForLivePartials: true
        ),
        WhisperModelPreset(
            id: "small",
            displayName: "small (~490 MB · 均衡)",
            hudBadgeName: "Whisper small",
            estimatedMB: 490,
            isFastForLivePartials: true
        ),
        WhisperModelPreset(
            id: "large-v3-v20240930_turbo_632MB",
            displayName: "large-v3-turbo 632MB（推荐）",
            hudBadgeName: "Whisper turbo-632M",
            estimatedMB: 632,
            isFastForLivePartials: true
        ),
        WhisperModelPreset(
            id: "large-v3_turbo_954MB",
            displayName: "large-v3-turbo 954MB（高精度）",
            hudBadgeName: "Whisper turbo-954M",
            estimatedMB: 954,
            isFastForLivePartials: true
        ),
        WhisperModelPreset(
            id: "large-v3_turbo",
            displayName: "large-v3-turbo (~1.6 GB)",
            hudBadgeName: "Whisper turbo",
            estimatedMB: 1_600,
            isFastForLivePartials: true
        ),
    ]
}

enum ModelCeilingAssessment: Equatable, Sendable {
    case withinCeiling(estimatedMB: Int, ceilingMB: Int)
    case exceedsCeiling(estimatedMB: Int, ceilingMB: Int, recommendedModel: String)

    var isOversized: Bool {
        if case .exceedsCeiling = self { return true }
        return false
    }
}

struct DeviceModelAdvisor: Sendable {
    let profile: DeviceHardwareProfile

    static let current = DeviceModelAdvisor(profile: .detect())

    /// Upper bound for interactive dictation models on this Mac.
    /// Non-turbo `large-v3` (~2.9 GB, 32 decoder layers) is always capped above this line
    /// because it stalls real-time dictation even on high-memory Apple Silicon.
    var maxInteractiveModelMB: Int {
        if !profile.isAppleSilicon || profile.memoryGB <= 8 {
            return 500
        }
        if profile.memoryGB < 32 {
            return 1_000
        }
        return 1_600
    }

    var allowedWhisperPresets: [WhisperModelPreset] {
        WhisperModelPreset.catalog.filter { $0.estimatedMB <= maxInteractiveModelMB }
    }

    var recommendedWhisperModel: String {
        maxInteractiveModelMB >= 1_000 ? "large-v3-v20240930_turbo_632MB" : "small"
    }

    var hardwareSummaryLine: String {
        "当前设备：\(profile.chipName) · \(profile.memoryGB) GB · 交互模型上限 \(Self.formatSizeMB(maxInteractiveModelMB))"
    }

    func assess(engine: IntegratedASREngine, whisperModel: String) -> ModelCeilingAssessment {
        let estimatedMB = Self.estimatedEngineMB(engine, whisperModel: whisperModel)
        if estimatedMB > maxInteractiveModelMB {
            let recommended = engine == .whisperMLX
                ? recommendedWhisperModel
                : SenseVoiceModelManifest.directoryName
            return .exceedsCeiling(
                estimatedMB: estimatedMB,
                ceilingMB: maxInteractiveModelMB,
                recommendedModel: recommended
            )
        }
        return .withinCeiling(estimatedMB: estimatedMB, ceilingMB: maxInteractiveModelMB)
    }

    static func estimatedEngineMB(_ engine: IntegratedASREngine, whisperModel: String) -> Int {
        switch engine {
        case .senseVoiceOnnx: 230
        case .qwen3MLX: 850
        case .whisperMLX: estimatedWhisperModelMB(whisperModel)
        }
    }

    static func estimatedWhisperModelMB(_ modelName: String) -> Int {
        let normalized = AppSettings.normalizeWhisperKitModel(modelName)
        if let preset = WhisperModelPreset.catalog.first(where: { $0.id.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return preset.estimatedMB
        }
        let lower = normalized.lowercased()
        if let match = lower.range(of: #"\d{2,4}(?=mb)"#, options: .regularExpression),
           let parsed = Int(lower[match]) {
            return parsed
        }
        if lower.contains("tiny") { return 75 }
        if lower.contains("base") { return 145 }
        if lower.contains("small") { return 490 }
        if lower.contains("distil") { return 600 }
        if lower.contains("medium") { return 1_500 }
        if lower.contains("turbo") { return 1_600 }
        if lower.contains("large") { return 2_900 }
        return 1_000
    }

    static func hudBadge(for configuration: TranscriptionConfiguration) -> String {
        switch configuration.backend {
        case .api:
            let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
            return model.isEmpty ? "API ASR" : model
        case .integrated:
            switch configuration.integratedEngine {
            case .senseVoiceOnnx:
                return "SenseVoice 230M"
            case .qwen3MLX:
                let repo = NativeASRClient.effectiveQwenRepoID(configuration)
                let tail = repo.components(separatedBy: "/").last ?? repo
                if tail.contains("Qwen3-ASR-0.6B") {
                    return "Qwen3-ASR 0.6B"
                }
                return tail
            case .whisperMLX:
                let normalized = AppSettings.normalizeWhisperKitModel(configuration.whisperKitModel)
                let effective = normalized.isEmpty ? IntegratedASREngine.whisperMLX.defaultModel : normalized
                if let preset = WhisperModelPreset.catalog.first(where: { $0.id.caseInsensitiveCompare(effective) == .orderedSame }) {
                    return preset.hudBadgeName
                }
                return "Whisper \(effective)"
            }
        }
    }

    static func formatSizeMB(_ mb: Int) -> String {
        if mb >= 1_000 {
            return String(format: "%.1f GB", Double(mb) / 1_000.0)
        }
        return "\(mb) MB"
    }
}
