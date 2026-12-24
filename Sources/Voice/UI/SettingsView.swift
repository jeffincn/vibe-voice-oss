import AppKit
import SwiftUI
import VibeVoicePinyin
import VibeVoiceShared

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        SettingsForm(settings: appState.settings)
            .environmentObject(appState)
    }
}

private enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case recognition
    case audio
    case translation
    case roles
    case prompt
    case shortcuts
    case performance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: L10n.t(.paneGeneral)
        case .recognition: L10n.t(.paneRecognition)
        case .audio: L10n.t(.paneAudio)
        case .translation: L10n.t(.paneTranslation)
        case .roles: "角色"
        case .prompt: L10n.t(.panePrompt)
        case .shortcuts: L10n.t(.paneShortcuts)
        case .performance: L10n.t(.panePerformance)
        }
    }

    var symbol: String {
        switch self {
        case .general: "globe"
        case .recognition: "waveform"
        case .audio: "slider.horizontal.3"
        case .translation: "character.book.closed"
        case .roles: "person.3.fill"
        case .prompt: "text.book.closed"
        case .shortcuts: "keyboard"
        case .performance: "stopwatch"
        }
    }
}

private struct SettingsForm: View {
    @ObservedObject var settings: AppSettings
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    @State private var pane: SettingsPane = .general
    @State private var inputDevices = AudioInputDevices.all()
    @State private var outputDeviceName = AudioInputDevices.defaultOutputName()
    @State private var projectVocabularyMessage: String?
    @State private var personalLearning = PersonalVocabulary.shared.enabled
    @State private var bilingualIDEAssociations = AssociationPreferences.isBilingualIDEEnabled()
    @State private var autoFocusAssociationBar = AssociationPreferences.isAutoFocusBarEnabled()
    @State private var spaceCommitAssociations = AssociationPreferences.isSpaceCommitEnabled()
    @State private var asyncSemanticAssociations = AssociationPreferences.isAsyncSemanticEnabled()
    @State private var confirmClear = false
    @State private var clearMessage: String?

    var body: some View {
        let _ = settings.uiLanguageID
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)

            detailPanel
                .padding(.trailing, 16)
                .padding(.vertical, 16)
        }
        .background(AppChrome.canvas)
        .frame(minWidth: 820, idealWidth: 860, minHeight: 560, idealHeight: 640)
        .onAppear { refreshAudioDevices() }
        .onReceive(NotificationCenter.default.publisher(for: .audioHardwareDevicesChanged)) { _ in
            refreshAudioDevices()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t(.voiceAppName))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppChrome.ink)
                    Text(AppVersion.fullLabel)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(AppChrome.muted)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 28)

            VStack(spacing: 4) {
                ForEach(SettingsPane.allCases) { item in
                    sidebarRow(item)
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(AppChrome.canvas)
    }

    private func sidebarRow(_ item: SettingsPane) -> some View {
        let selected = pane == item
        return Button {
            pane = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 18)
                Text(item.title)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? AppChrome.ink : AppChrome.sidebarIdle)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? AppChrome.sidebarActiveFill : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail

    private var detailPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text(pane.title)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(AppChrome.ink)
                Spacer(minLength: 12)
                detailHeaderAction
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 18)

            Divider()
                .overlay(AppChrome.hairline)
                .padding(.horizontal, 8)

            ScrollView {
                detailContent
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(AppChrome.panel)
                .shadow(color: Color.black.opacity(0.04), radius: 12, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(AppChrome.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var detailHeaderAction: some View {
        switch pane {
        case .performance:
            pillButton(L10n.t(.settingsOpenTiming)) {
                openWindow(id: "stage-timing-report")
                AppActivation.promoteForUserWindows()
            }
        case .recognition:
            pillButton(settings.asrBackend == .integrated ? L10n.t(.settingsCheckASR) : L10n.t(.settingsTestASR)) {
                appState.testConnection()
            }
        case .translation:
            pillButton(L10n.t(.settingsTestTranslation)) { appState.testLanguageModelConnection() }
        case .roles:
            EmptyView()
        case .shortcuts:
            pillButton(L10n.t(.settingsCheckPermissions)) { appState.requestPermissions() }
        default:
            EmptyView()
        }
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule(style: .continuous).fill(AppChrome.ink))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch pane {
        case .general:
            generalPane
        case .performance:
            performanceSection
        case .recognition:
            recognitionSection
        case .audio:
            audioSection
        case .translation:
            translationSection
        case .roles:
            RoleSettingsSection(settings: settings)
        case .prompt:
            promptSection
        case .shortcuts:
            shortcutsSection
        }
    }

    // MARK: - Sections (behavior preserved)

    @ViewBuilder
    private var performanceSection: some View {
        settingsStack {
            if let latest = appState.stageTiming.latestSession {
                settingsCard {
                    labeledRow(L10n.t(.latestTotal), "\(latest.formattedTotal) · \(latest.outcome.label)")
                    if !latest.stages.isEmpty {
                        ForEach(latest.stages.prefix(6)) { stage in
                            labeledRow(
                                stage.detail.map { "\(stage.stage.label) · \($0)" } ?? stage.stage.label,
                                StageTimingFormatter.formatMs(stage.durationMs)
                            )
                        }
                    }
                }
            } else {
                caption(L10n.t(.stageTimingEmptyCaption))
            }
        }
    }

    private var generalPane: some View {
        settingsCard {
            pickerRow(L10n.t(.uiLanguage)) {
                Picker("", selection: $settings.uiLanguageID) {
                    ForEach(AppUILanguage.allCases) { language in
                        Text(language.displayName).tag(language.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            caption(L10n.t(.uiLanguageCaption))
            AppUpdateControl()
            pickerRow(L10n.t(.mixedOutputStyle)) {
                Picker("", selection: Binding(
                    get: { settings.mixedOutputStyle },
                    set: { settings.mixedOutputStyle = $0 }
                )) {
                    Text(L10n.t(.mixedOutputDeveloper)).tag(MixedOutputStyle.developer)
                    Text(L10n.t(.mixedOutputSmartChinese)).tag(MixedOutputStyle.smartChinese)
                    Text(L10n.t(.mixedOutputOriginal)).tag(MixedOutputStyle.original)
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            caption(L10n.t(.mixedOutputStyleCaption))
            Toggle(L10n.t(.fuzzyPinyin), isOn: $settings.fuzzyPinyinEnabled)
                .toggleStyle(.switch)
            caption(L10n.t(.fuzzyPinyinCaption))
            Toggle(L10n.t(.personalLearning), isOn: $personalLearning)
                .toggleStyle(.switch)
                .onChange(of: personalLearning) { _, enabled in
                    PersonalVocabulary.shared.enabled = enabled
                }
            caption(L10n.t(.personalLearningCaption))
            Toggle(L10n.t(.bilingualIDEAssociations), isOn: $bilingualIDEAssociations)
                .toggleStyle(.switch)
                .onChange(of: bilingualIDEAssociations) { _, enabled in
                    AssociationPreferences.setBilingualIDEEnabled(enabled)
                }
            caption(L10n.t(.bilingualIDEAssociationsCaption))
            Toggle(L10n.t(.autoFocusAssociationBar), isOn: $autoFocusAssociationBar)
                .toggleStyle(.switch)
                .onChange(of: autoFocusAssociationBar) { _, enabled in
                    AssociationPreferences.setAutoFocusBarEnabled(enabled)
                }
            caption(L10n.t(.autoFocusAssociationBarCaption))
            Toggle(L10n.t(.spaceCommitAssociations), isOn: $spaceCommitAssociations)
                .toggleStyle(.switch)
                .onChange(of: spaceCommitAssociations) { _, enabled in
                    AssociationPreferences.setSpaceCommitEnabled(enabled)
                }
            caption(L10n.t(.spaceCommitAssociationsCaption))
            Toggle(L10n.t(.asyncSemanticAssociations), isOn: $asyncSemanticAssociations)
                .toggleStyle(.switch)
                .onChange(of: asyncSemanticAssociations) { _, enabled in
                    AssociationPreferences.setAsyncSemanticEnabled(enabled)
                }
            caption(L10n.t(.asyncSemanticAssociationsCaption))
            Button(L10n.t(.clearPersonal)) { confirmClear = true }
                .buttonStyle(.bordered)
                .alert(L10n.t(.clearPersonal), isPresented: $confirmClear) {
                    Button(L10n.t(.cancel), role: .cancel) {}
                    Button(L10n.t(.clearPersonal), role: .destructive) {
                        clearMessage = PersonalVocabulary.shared.clear()
                            ? L10n.t(.clearedPersonal) : L10n.t(.failed)
                    }
                }
            if let clearMessage { caption(clearMessage) }
            Button(L10n.t(.importProjectVocabulary)) {
                importProjectVocabulary()
            }
            .buttonStyle(.bordered)
            caption(L10n.t(.importProjectVocabularyCaption))
            caption(L10n.t(
                .sharedCorrectionLexiconStatus,
                "\(SharedCorrectionLexicon.shared.count)",
                SharedCorrectionLexicon.shared.storageURL.path
            ))
            if let message = projectVocabularyMessage {
                caption(message)
            }
        }
    }

    private func importProjectVocabulary() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Prefer the repository that contains this source tree when running from
        // a developer checkout; otherwise scan the process working directory.
        let candidates = [
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // UI
                .deletingLastPathComponent() // Voice
                .deletingLastPathComponent() // Sources
                .deletingLastPathComponent(), // repo root
            root,
        ]
        let repo = candidates.first { url in
            FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
        } ?? root
        let count = ProjectVocabularyImporter.importFromRepository(at: repo)
        SharedCorrectionLexicon.shared.reload()
        ExternalLexicon.shared.invalidate()
        ExternalLexicon.shared.ensureLoaded()
        projectVocabularyMessage = L10n.t(.importProjectVocabularyDone, "\(count)")
    }

    private var recognitionSection: some View {
        settingsStack {
            settingsCard {
                pickerRow(L10n.t(.settingsASRMode)) {
                    Picker("", selection: Binding(
                        get: { settings.asrBackend },
                        set: {
                            settings.asrBackend = $0
                            appState.handleASRConfigurationChanged()
                        }
                    )) {
                        ForEach(ASRBackend.allCases) { backend in
                            Text(backend.label).tag(backend)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                caption(settings.asrBackend.caption)
                Toggle(L10n.t(.voicePipeline), isOn: $settings.voicePipelineEnabled)
                    .toggleStyle(.switch)
                    .disabled(!settings.isVoicePipelineAvailable)
                    .onChange(of: settings.voicePipelineEnabled) { _, _ in
                        appState.handleVoicePipelineSettingChanged(enabled: settings.effectiveVoicePipelineEnabled)
                    }
                if settings.isVoicePipelineAvailable {
                    caption(L10n.t(.voicePipelineCaption))
                    if settings.voicePipelineEnabled && VADService.availableBackend() == .energy {
                        warningCaption(L10n.t(.vadEnergyFallbackDetail))
                    }
                } else {
                    caption(L10n.t(.voicePipelineUnavailable))
                }
                if settings.asrBackend == .integrated {
                    pickerRow(L10n.t(.settingsEngine)) {
                        Picker("", selection: Binding(
                            get: { settings.integratedASREngine },
                            set: {
                                settings.integratedASREngine = $0
                                appState.handleASRConfigurationChanged()
                            }
                        )) {
                            ForEach(IntegratedASREngine.allCases) { engine in
                                Text(engine.label).tag(engine)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    caption(settings.integratedASREngine.caption)
                    caption(DeviceModelAdvisor.current.hardwareSummaryLine)
                    switch settings.integratedASREngine {
                    case .senseVoiceOnnx:
                        caption(L10n.t(.senseVoiceDownloadCaption))
                        caption(L10n.t(.senseVoiceStorageCaption, SenseVoiceModelManifest.defaultModelDirectory().path))
                    case .qwen3MLX:
                        field(L10n.t(.settingsQwenRepo), text: $settings.qwenModelRepo)
                        caption(L10n.t(.qwenRepoCaption))
                        directoryField(L10n.t(.settingsModelPath), text: $settings.integratedASRModelPath)
                        caption(L10n.t(.currentModel, settings.qwenModelRepo))
                        caption(L10n.t(.modelFilesCaption))
                    case .whisperMLX:
                        let allowedPresets = DeviceModelAdvisor.current.allowedWhisperPresets
                        let currentWhisperModel = AppSettings.normalizeWhisperKitModel(settings.whisperKitModel)
                        let effectiveWhisperModel = currentWhisperModel.isEmpty
                            ? IntegratedASREngine.whisperMLX.defaultModel
                            : currentWhisperModel
                        pickerRow(L10n.t(.settingsWhisperKitModel)) {
                            Picker("", selection: Binding(
                                get: { effectiveWhisperModel },
                                set: {
                                    settings.whisperKitModel = $0
                                    appState.handleASRConfigurationChanged()
                                }
                            )) {
                                ForEach(allowedPresets) { preset in
                                    Text(preset.displayName).tag(preset.id)
                                }
                                if !allowedPresets.contains(where: { $0.id == effectiveWhisperModel }) {
                                    let est = DeviceModelAdvisor.estimatedWhisperModelMB(effectiveWhisperModel)
                                    Text("\(effectiveWhisperModel)（超出本机上限 · 约 \(DeviceModelAdvisor.formatSizeMB(est))）")
                                        .tag(effectiveWhisperModel)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        caption(L10n.t(.currentModel, "WhisperKit · \(effectiveWhisperModel)"))
                        caption(L10n.t(.modelFilesCaption))
                    }
                    if case let .exceedsCeiling(estimatedMB, ceilingMB, recommended) = settings.activeLocalModelAssessment {
                        warningCaption(
                            "当前模型约 \(DeviceModelAdvisor.formatSizeMB(estimatedMB))，已超过本机交互听写上限（\(DeviceModelAdvisor.formatSizeMB(ceilingMB))），可能导致响应缓慢或识别卡顿。"
                        )
                        if settings.integratedASREngine == .whisperMLX {
                            secondaryPill("切换到推荐模型（\(recommended)）") {
                                settings.whisperKitModel = recommended
                                appState.handleASRConfigurationChanged()
                                appState.prepareLocalASRModel()
                            }
                        }
                    }
                    field("HF \(L10n.t(.settingsEndpoint))", text: $settings.hfEndpoint)
                    caption(L10n.t(.hfEndpointCaption))
                    if settings.hfEndpointRejected {
                        warningCaption(L10n.t(.hfEndpointRejected))
                    }
                } else {
                    field(L10n.t(.settingsEndpoint), text: $settings.endpoint)
                    cleartextEndpointWarning(settings.endpoint)
                    secureField(L10n.t(.apiKeyOptional), text: $settings.apiKey)
                    field(L10n.t(.settingsModel), text: $settings.model)
                }
                field(L10n.t(.recognitionLanguage), text: $settings.language)
                caption(L10n.t(.recognitionLanguageCaption))
            }

            if settings.asrBackend == .api {
                caption(L10n.t(.modelNameMatchCaption))
                caption(L10n.t(.liveCaptionCaption))

                settingsCard {
                    pickerRow(L10n.t(.recognitionMode)) {
                        Picker("", selection: Binding(
                            get: { settings.streamingMode },
                            set: { settings.streamingMode = $0 }
                        )) {
                            ForEach(StreamingMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    caption(settings.streamingMode.caption)
                    if settings.streamingMode == .duplexStreaming {
                        field(L10n.t(.settingsDuplexWS), text: $settings.streamingWSURL)
                        caption(L10n.t(.streamingFallbackCaption))
                    }
                }
            } else {
                caption(L10n.t(.integratedNoStreamingCaption))
            }

            if settings.asrBackend == .integrated {
                settingsLocalServiceStatus
            }

            HStack(spacing: 10) {
                if settings.asrBackend == .integrated {
                    if appState.isPreparingLocalASRModel {
                        secondaryPill(L10n.t(.cancelDownload)) { appState.cancelLocalASRModelPreparation() }
                    } else {
                        secondaryPill(L10n.t(.settingsPrepareModel)) { appState.prepareLocalASRModel() }
                    }
                }
                secondaryPill(settings.asrBackend == .integrated ? L10n.t(.checkLocalASR) : L10n.t(.settingsTestASR)) {
                    appState.testConnection()
                }
                Spacer(minLength: 0)
            }

            if !appState.capabilityMessage.isEmpty {
                caption(appState.capabilityMessage)
            }
            if !appState.connectionMessage.isEmpty {
                Text(appState.connectionMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(connectionMessageColor)
            }
        }
    }

    @ViewBuilder
    private var settingsLocalServiceStatus: some View {
        switch appState.localServiceStatus {
        case .idle:
            EmptyView()
        case let .checking(message), let .downloading(message), let .installing(message):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AppChrome.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let progress = appState.localServiceProgress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }
            }
        case let .ready(modelName):
            Label(L10n.t(.serviceReadyBadge, modelName), systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.green)
        case let .failed(message):
            VStack(alignment: .leading, spacing: 4) {
                warningCaption(L10n.t(.serviceFailedBadge, message))
                if settings.integratedASREngine != .senseVoiceOnnx {
                    Button(L10n.t(.serviceSwitchToSenseVoice)) {
                        appState.switchToLightweightSenseVoice()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
            }
        }
    }

    @ViewBuilder
    private var audioSection: some View {
        settingsStack {
            settingsCard {
                pickerRow(L10n.t(.settingsTranscodeProfile)) {
                    Picker("", selection: Binding(
                        get: { settings.transcodeProfile },
                        set: { settings.transcodeProfile = $0 }
                    )) {
                        ForEach(TranscodeProfile.allCases) { profile in
                            Text(profile.label).tag(profile)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                caption(settings.transcodeProfile.caption)
                labeledRow(L10n.t(.sampleRate), "\(settings.transcodeProfile.sampleRate) Hz")
                labeledRow(L10n.t(.channels), "\(settings.transcodeProfile.channels)")
                labeledRow(
                    L10n.t(.codec),
                    "\(settings.transcodeProfile.container) / \(settings.transcodeProfile.codec) · \(settings.transcodeProfile.bitDepth)-bit"
                )
                Toggle(L10n.t(.settingsNormalize), isOn: $settings.transcodeNormalize)
                    .toggleStyle(.switch)
                HStack {
                    Text(L10n.t(.maxGain))
                        .foregroundStyle(AppChrome.ink)
                    Spacer()
                    Text("\(Int(settings.transcodeMaxGainDb)) dB")
                        .foregroundStyle(AppChrome.muted)
                        .monospacedDigit()
                }
                Slider(value: $settings.transcodeMaxGainDb, in: 0...24, step: 1)
            }
            caption(L10n.t(.localAudioSpecCaption))
        }
    }

    @ViewBuilder
    private var translationSection: some View {
        settingsStack {
            settingsCard {
                pickerRow(L10n.t(.settingsLLMBackend)) {
                    Picker("", selection: Binding(
                        get: { settings.llmBackend },
                        set: { settings.llmBackend = $0 }
                    )) {
                        ForEach(LanguageModelBackend.allCases) { backend in
                            Text(backend.label).tag(backend)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
                caption(settings.llmBackend.caption)
                field(L10n.t(.settingsLLMEndpoint), text: $settings.llmEndpoint)
                    .disabled(settings.llmBackend != .api)
                if settings.llmBackend == .api {
                    cleartextEndpointWarning(settings.llmEndpoint)
                }
                secureField(L10n.t(.apiKeyOptional), text: $settings.llmApiKey)
                    .disabled(settings.llmBackend != .api)
                field(L10n.t(.settingsLLMModel), text: $settings.translationModel)
                    .disabled(settings.llmBackend != .api)
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t(.customPrompt))
                        .font(.system(size: 12, weight: .medium))
                    TextEditor(text: $settings.llmSystemPrompt)
                        .font(.system(size: 13))
                        .frame(minHeight: 96)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(AppChrome.canvas, in: RoundedRectangle(cornerRadius: 8))
                }
                .disabled(settings.llmBackend != .api)
                caption(L10n.t(.customPromptCaption))

                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t(.outputLanguageCombination))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppChrome.ink)
                    caption(L10n.t(.outputLanguageCombinationCaption))
                    LazyVGrid(
                        columns: [GridItem(.flexible()), GridItem(.flexible())],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(TargetLanguage.translationOptions) { language in
                            targetLanguageToggle(language)
                        }
                    }
                    if settings.targetLanguages.contains(where: { $0.id == "ja" }) {
                        caption(L10n.t(.japaneseNaturalCaption))
                    }
                }
                .disabled(!settings.llmFeaturesAvailable)
            }

            if settings.llmBackend == .api {
                caption(L10n.t(.llmModelKeyCaption))
                caption(L10n.t(.providerProfileCaption))
                caption(L10n.t(.apiKeyStorageCaption))
                if KeychainStore.usesPlaintextFallback {
                    warningCaption(L10n.t(.credentialsPlaintextWarning))
                }
            } else {
                caption(L10n.t(.llmFeaturesOffCaption))
            }

            settingsCard {
                Toggle(L10n.t(.useStructuredOutput), isOn: $settings.structuredOutputEnabled)
                    .toggleStyle(.switch)
                    .disabled(!settings.llmFeaturesAvailable)
                if settings.structuredOutputEnabled {
                    Toggle(L10n.t(.useEmoji), isOn: $settings.structuredEmojiEnabled)
                        .toggleStyle(.switch)
                        .disabled(!settings.llmFeaturesAvailable)
                    pickerRow(L10n.t(.structureIntensity)) {
                        Picker("", selection: Binding(
                            get: { settings.structureIntensity },
                            set: { settings.structureIntensity = $0 }
                        )) {
                            ForEach(StructureIntensity.allCases) { intensity in
                                Text(intensity.label).tag(intensity)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    .disabled(!settings.llmFeaturesAvailable)
                    caption(settings.structureIntensity.caption)
                    caption(settings.structuredEmojiEnabled
                        ? L10n.t(.structuredEmojiCaptionOn)
                        : L10n.t(.structuredEmojiCaptionOff))
                }
                Toggle(L10n.t(.promptOptimize), isOn: $settings.promptOptimizeEnabled)
                    .toggleStyle(.switch)
                    .disabled(!settings.llmFeaturesAvailable)
                if settings.promptOptimizeEnabled {
                    pickerRow(L10n.t(.targetAgent)) {
                        Picker("", selection: $settings.promptTargetID) {
                            ForEach(PromptTargetKind.allCases) { target in
                                Text(target.label).tag(target.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    .disabled(!settings.llmFeaturesAvailable)
                    caption(settings.promptTarget.caption)
                }
            }
            caption(L10n.t(.llmOnlyWhenConfiguredCaption))
            if !appState.connectionMessage.isEmpty {
                Text(appState.connectionMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(connectionMessageColor)
            }
        }
    }

    @ViewBuilder
    private var promptSection: some View {
        settingsStack {
            settingsCard {
                TextEditor(text: $settings.prompt)
                    .font(.system(size: 14))
                    .frame(minHeight: 160)
                    .scrollContentBackground(.hidden)
            }
            caption(L10n.t(.promptHintWordsCaption))
        }
    }

    @ViewBuilder
    private var shortcutsSection: some View {
        settingsStack {
            if appState.pasteAccess.canInsert {
                caption(L10n.t(.accessibilityGranted))
            } else {
                warningCaption(L10n.t(.pastePermissionHelp))
                secondaryPill(L10n.t(.openAccessibilitySettings)) {
                    PasteService.openAccessibilitySettings()
                }
            }
            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    let unavailable = appState.unavailableShortcuts
                    ForEach(RecordingOutputMode.allCases) { mode in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(mode.chordLabel)  \(mode.label) — \(mode.caption)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(unavailable.contains(mode) ? AppChrome.muted : AppChrome.ink)
                            if unavailable.contains(mode) {
                                Text(L10n.t(.shortcutTaken))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
            caption(L10n.t(.shortcutsCaption))
            if !appState.unavailableShortcuts.isEmpty {
                warningCaption(L10n.t(.shortcutsUnavailableDetail))
            }

            settingsCard {
                HStack {
                    Toggle(L10n.t(.settingsLaunchAtLogin), isOn: Binding(
                        get: { appState.launchAtLoginEnabled },
                        set: { appState.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    Spacer()
                    Text(appState.launchAtLoginMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(AppChrome.muted)
                }

                pickerRow(L10n.t(.recordingInput)) {
                    Picker("", selection: $settings.inputDeviceUID) {
                        Text(defaultDeviceLabel).tag("")
                        ForEach(inputDevices) { device in
                            Text(device.name).tag(device.uid)
                        }
                        if !settings.inputDeviceUID.isEmpty,
                           !inputDevices.contains(where: { $0.uid == settings.inputDeviceUID }) {
                            let offlineName = settings.inputDeviceName.isEmpty ? settings.inputDeviceUID : settings.inputDeviceName
                            Text("\(offlineName)（未连接）").tag(settings.inputDeviceUID)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .onChange(of: settings.inputDeviceUID) { _, _ in
                        appState.handleInputDeviceChanged()
                    }
                }

                labeledRow(L10n.t(.currentPlaybackOutput), outputDeviceName)
            }

            caption(L10n.t(.bluetoothAudioCaption))

            HStack(spacing: 10) {
                secondaryPill(L10n.t(.bluetoothRefresh)) { refreshAudioDevices() }
                if !appState.connectionMessage.isEmpty {
                    Text(appState.connectionMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(connectionMessageColor)
                }
                Spacer(minLength: 0)
            }
        }
        .onAppear { appState.refreshPasteAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshPasteAccess()
        }
    }

    // MARK: - Shared chrome helpers

    private var connectionMessageColor: Color {
        AppChrome.connectionColor(for: appState.connectionMessage)
    }

    private func settingsStack(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsCard(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(AppChrome.panel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AppChrome.hairline, lineWidth: 1)
        )
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppChrome.muted)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AppChrome.canvas)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(AppChrome.hairline, lineWidth: 1)
                )
        }
    }

    private func directoryField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppChrome.muted)
            HStack(spacing: 8) {
                TextField("", text: text)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(AppChrome.canvas)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(AppChrome.hairline, lineWidth: 1)
                    )
                secondaryPill(L10n.t(.settingsEllipsis)) {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.prompt = L10n.t(.choose)
                    if panel.runModal() == .OK, let url = panel.url {
                        text.wrappedValue = url.path
                    }
                }
            }
        }
    }

    private func secureField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppChrome.muted)
            SecureField("", text: text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AppChrome.canvas)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(AppChrome.hairline, lineWidth: 1)
                )
        }
    }

    private func pickerRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AppChrome.ink)
            Spacer()
            content()
        }
    }

    private func targetLanguageToggle(_ language: TargetLanguage) -> some View {
        let selected = settings.isTargetLanguageSelected(language)
        return Toggle(isOn: Binding(
            get: { settings.isTargetLanguageSelected(language) },
            set: { settings.setTargetLanguageSelected(language, selected: $0) }
        )) {
            Text(language.label)
                .font(.system(size: 13))
                .foregroundStyle(AppChrome.ink)
        }
        .toggleStyle(.checkbox)
        .disabled(!selected && !settings.canSelectMoreTargetLanguages)
    }

    private func labeledRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AppChrome.ink)
            Spacer()
            Text(value)
                .font(.system(size: 13))
                .foregroundStyle(AppChrome.muted)
                .multilineTextAlignment(.trailing)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(AppChrome.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warningCaption(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Shown under an endpoint field when audio / transcripts would leave the machine unencrypted.
    @ViewBuilder
    private func cleartextEndpointWarning(_ endpoint: String) -> some View {
        if EndpointSecurity.isCleartextRemote(endpoint: endpoint) {
            warningCaption(L10n.t(.cleartextEndpointDetail))
        }
    }

    private func secondaryPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AppChrome.ink)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule(style: .continuous)
                        .fill(AppChrome.sidebarActiveFill)
                )
        }
        .buttonStyle(.plain)
    }

    private func refreshAudioDevices() {
        inputDevices = AudioInputDevices.all()
        outputDeviceName = AudioInputDevices.defaultOutputName()
    }

    private var defaultDeviceLabel: String {
        let name = AudioInputDevices.resolve(uid: "")?.name ?? "未找到输入设备"
        return "\(L10n.t(.settingsInputDevice))（\(name)）"
    }
}
