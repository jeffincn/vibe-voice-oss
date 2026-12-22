import Foundation
import Testing
@testable import VibeVoicePinyin

struct PersonalVocabularyTests {
    private func withStores(_ run: (PersonalVocabulary, PersonalVocabulary) -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "linghan.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let keyboard = PersonalVocabulary(directory: directory, defaults: defaults)
        let voice = PersonalVocabulary(directory: directory, defaults: defaults)
        defer {
            keyboard.flush()
            voice.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        run(keyboard, voice)
    }

    @Test func spokenWordsInsideLongUtterancesReachShortAndMistypedPinyin() throws {
        try withStores { keyboard, voice in
            let page = [RimeCandidate(text: "信号", engineIndex: 7)]
            #expect(keyboard.suggest(page, raw: "xh", context: "") == page)
            let sample = "我们讨论星河引擎和云帆计划。"
            voice.hear(sample, delivered: sample)
            voice.flush()
            for code in ["xh", "xingh", "xighe", "xignhe", "xingheq", "xingje"] {
                let rows = keyboard.suggest(page, raw: code, context: "")
                #expect(rows.first == page.first)
                #expect(rows.contains { $0.text == "星河" && $0.engineIndex == -1 })
            }
            #expect(keyboard.suggest(page, raw: "x", context: "") == page)
            #expect(keyboard.suggest(page, raw: "xingheqita", context: "") == page)
            #expect(keyboard.suggest(page, raw: "y", context: "我们讨论星河").contains { $0.text == "引擎" })
            #expect(voice.recognitionHints().isEmpty)
        }
    }

    @Test func partialChoicesAndVoiceShareFeedbackInBothDirections() throws {
        try withStores { keyboard, voice in
            keyboard.accept("灵", code: "l")
            keyboard.accept("翰", code: "h", previous: "灵")
            keyboard.flush()
            #expect(voice.suggest([], raw: "lh", context: "").first?.text == "灵翰")
            voice.hear("灵翰输入法", delivered: "灵翰输入法")
            voice.flush()
            #expect(voice.recognitionHints().contains("灵翰"))
            let original = [RimeCandidate(text: "领汉"), RimeCandidate(text: "灵翰", engineIndex: 8)]
            let ranked = keyboard.suggest(original, raw: "linghan", context: "")
            #expect(ranked.first == original[1])
            #expect(ranked.filter { $0.text == "灵翰" }.count == 1)
            keyboard.reject("翰", previous: "灵")
            keyboard.flush()
            #expect(!voice.recognitionHints().contains("灵翰"))
        }
    }

    @Test func wrongSpellingIsReinforcedOnlyAfterConfirmationAndCanBeForgotten() throws {
        try withStores { keyboard, voice in
            let original = [RimeCandidate(text: "心和")]
            keyboard.accept("星河", code: "xignhe")
            keyboard.accept("星河", code: "xignhe")
            keyboard.flush()
            #expect(voice.recognitionHints() == ["星河"])
            #expect(keyboard.suggest(original, raw: "xignhe", context: "").first?.text == "星河")
            voice.enabled = false
            #expect(keyboard.suggest(original, raw: "xignhe", context: "") == original)
            keyboard.accept("云帆", code: "yunfan")
            keyboard.flush()
            voice.enabled = true
            #expect(voice.suggest([], raw: "yunfan", context: "").isEmpty)
            #expect(voice.clear())
            #expect(keyboard.suggest(original, raw: "xignhe", context: "") == original)
        }
    }

    @Test func generatedTextAndReplacedASRTermsDoNotBecomeVocabulary() throws {
        try withStores { keyboard, voice in
            voice.hear("星河引擎", delivered: "云帆计划")
            voice.hear("1234 user@example.com", delivered: "1234 user@example.com")
            voice.flush()
            for code in ["xh", "yf", "user"] {
                #expect(keyboard.suggest([], raw: code, context: "").isEmpty)
            }
        }
    }
}
