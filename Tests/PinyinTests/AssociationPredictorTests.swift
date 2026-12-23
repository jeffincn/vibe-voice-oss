import Foundation
import Testing
@testable import VibeVoicePinyin

struct AssociationPredictorTests {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func makeIsolatedVocabulary() throws -> (PersonalVocabulary, () -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "linghan.assoc.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let vocab = PersonalVocabulary(directory: directory, defaults: defaults)
        return (vocab, {
            vocab.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        })
    }

    private func loadBundledPredictor() -> AssociationPredictor {
        let url = Self.repoRoot().appendingPathComponent("Resources/InputMethod/Lexicon/associations.tsv")
        let predictor = AssociationPredictor()
        predictor.loadSynchronously(from: url)
        return predictor
    }

    private func loadBundledLexicon() -> PinyinLexicon {
        let dictURL = Self.repoRoot().appendingPathComponent("Resources/InputMethod/RimeData/pinyin_simp.dict.yaml")
        let lexicon = PinyinLexicon()
        lexicon.loadSynchronously(from: dictURL, includeSharedCorrections: false)
        return lexicon
    }

    @Test func curatedAssociationsMatchCommonTriggers() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        let panDeng = predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(panDeng.first?.text == "高峰")
        #expect(panDeng.contains { $0.text == "山峰" })
        #expect(panDeng.contains { $0.text == "者" })
        #expect(panDeng.contains { $0.text == "珠峰" })
        #expect(panDeng.allSatisfy { $0.source == AssociationPredictor.candidateSource })
        #expect(panDeng.allSatisfy { $0.engineIndex == -1 })

        let mingTian = predictor.predict(after: "明天", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(mingTian.contains { $0.text == "见" })
        #expect(mingTian.contains { $0.text == "上午" })
    }

    @Test func singleAccidentalSequenceDoesNotHijackTopSpot() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let lexicon = loadBundledLexicon()

        // One accidental commit after 攀登 must NOT emit 选择 as a top association.
        vocab.accept("选择", code: "xuanze", previous: "攀登")
        vocab.flush()

        let panDeng = predictor.predict(after: "攀登", lexicon: lexicon, vocabulary: vocab)
        #expect(panDeng.first?.text == "高峰")
        #expect(!panDeng.contains { $0.text == "选择" })
    }

    @Test func repeatedHabitExplicitPickAndDictationPromoteAndClear() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        // Two typed repeats confirm the habit.
        vocab.accept("雪山", code: "xueshan", previous: "攀登")
        vocab.accept("雪山", code: "xueshan", previous: "攀登")
        vocab.flush()
        #expect(predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab).first?.text == "雪山")

        // Rejecting twice undoes it.
        vocab.reject("雪山", previous: "攀登")
        vocab.reject("雪山", previous: "攀登")
        vocab.flush()
        #expect(predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab).first?.text == "高峰")

        // Explicitly picking an association confirms immediately with 1 pick.
        vocab.acceptAssociation("梅里", after: "攀登")
        vocab.flush()
        #expect(predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab).first?.text == "梅里")

        // clear() wipes transitions as well as terms.
        #expect(vocab.clear())
        #expect(predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab).first?.text == "高峰")

        // Dictation repeated within a single clause builds a confirmed transition.
        vocab.hear("我们一起攀登雪山", delivered: "我们一起攀登雪山")
        vocab.hear("我们一起攀登雪山", delivered: "我们一起攀登雪山")
        vocab.flush()
        #expect(predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab).first?.text == "雪山")
    }

    @Test func dictationClauseBoundariesDoNotCreateBogusTransitions() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        for _ in 0..<3 {
            vocab.hear("先去攀登。选择很多", delivered: "先去攀登。选择很多")
        }
        vocab.flush()

        let panDeng = predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(panDeng.first?.text == "高峰")
        #expect(!panDeng.contains { $0.text == "选择" })
    }

    @Test func userUnigramHabitBoostsMatchingAssociation() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        let baseline = predictor.predict(after: "优化", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(baseline.first?.text == "方案")

        for _ in 0..<6 {
            vocab.accept("体验", code: "tiyan")
        }
        vocab.flush()

        let boosted = predictor.predict(after: "优化", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(boosted.first?.text == "体验")
    }

    @Test func lexiconContinuationIndexFiltersBoilerplateScraps() throws {
        let lexicon = loadBundledLexicon()
        #expect(lexicon.isReady)

        let predictor = AssociationPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }

        let pan = Set(predictor.predict(after: "攀", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(pan.contains("升"))
        #expect(pan.contains("登"))
        #expect(pan.contains("比"))
        #expect(pan.contains("岩"))
        #expect(pan.contains("爬"))

        let shuRu = Set(predictor.predict(after: "输入", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(shuRu.contains("法"))
        #expect(shuRu.contains("框"))
        #expect(!shuRu.contains("您"))

        let neiRong = Set(predictor.predict(after: "内容", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(!neiRong.contains("均"))

        let fangMian = Set(predictor.predict(after: "方面", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(!fangMian.contains("军"))

        let le = Set(predictor.predict(after: "了", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(!le.contains("如指掌"))
        #expect(!le.contains("解自己"))

        // 攀登 must NOT leak 登's continuations (录, 记, 陆) from the bare 1-char tail.
        let panDeng = Set(predictor.predict(after: "攀登", lexicon: lexicon, vocabulary: vocab).map(\.text))
        #expect(!panDeng.contains("录"))
        #expect(!panDeng.contains("记"))
        #expect(!panDeng.contains("陆"))
    }

    @Test func personalVocabularyPromotesLearnedContinuationsAndGuardsOverlap() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        // Confirm 攀登雪山 with 2 observations to satisfy anti-noise threshold.
        vocab.accept("雪山", code: "", previous: "攀登")
        vocab.accept("雪山", code: "", previous: "攀登")
        vocab.accept("登录账号", code: "dengluzhanghao")
        vocab.accept("登录账号", code: "dengluzhanghao")
        vocab.accept("灵", code: "l")
        vocab.accept("翰", code: "h", previous: "灵")
        vocab.accept("翰", code: "h", previous: "灵")
        vocab.flush()

        let panDeng = predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(panDeng.first?.text == "雪山")
        // Multi-char commit must not match a 1-char overlap personal term.
        #expect(!panDeng.contains { $0.text == "录账号" })

        // Single-char commit DOES match a personal term starting with that char.
        let ling = predictor.predict(after: "灵", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(ling.first?.text == "翰")

        vocab.reject("雪山", previous: "攀登")
        vocab.reject("雪山", previous: "攀登")
        vocab.flush()
        let afterReject = predictor.predict(after: "攀登", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(afterReject.first?.text != "雪山")
    }

    @Test func documentCoOccurrenceSurfacesPrecedingFollowUp() throws {
        let predictor = AssociationPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        let context = "我们计划攀登梅里雪山，今年再去攀登"
        let suggestions = predictor.predict(
            after: "攀登",
            context: context,
            lexicon: emptyLexicon,
            vocabulary: vocab
        )
        #expect(suggestions.contains { $0.text == "梅里雪山" || $0.text == "梅里" })
        #expect(!suggestions.contains { $0.text == "攀登" })
    }

    @Test func nonHanInputsReturnEmpty() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        for text in ["hello", "，", "123", "", "攀登!", "攀登 "] {
            #expect(predictor.predict(after: text, lexicon: emptyLexicon, vocabulary: vocab).isEmpty)
        }
    }

    @Test func mixedAndLongerCommitsUseTrailingHanSuffix() throws {
        let predictor = loadBundledPredictor()
        let (vocab, cleanup) = try makeIsolatedVocabulary()
        defer { cleanup() }
        let emptyLexicon = PinyinLexicon()

        let mixed = predictor.predict(after: "Swift开发", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(mixed.contains { $0.text == "者" || $0.text == "工具" || $0.text == "环境" })

        let longer = predictor.predict(after: "继续攀登", lexicon: emptyLexicon, vocabulary: vocab)
        #expect(longer.contains { $0.text == "高峰" })
    }
}
