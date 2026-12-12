//
//  ReaderSettings.swift
//  Aidoku
//
//  Created by skitty on 8/29/26.
//

struct ReaderSettings: Sendable {
    var keys: [any SettingsDefault] {
        [
            autoScrollPosition,
            upscaleQuality,
            translatePages,
            translationLanguage,
            translateChapterAhead,
            translateNextChapter,
            translateDownloads,
            translateAheadAsBatches,
            translateAheadOnlyOnWifi,
            translationEditing,
            translationApiToken,
            translationQuality,
            translationMonthlyLimit,
            translationCost,
            translationCostPages,
            translationMonthCost,
            translationCostMonth
        ]
    }

    // todo: move reader settings here

    let autoScrollPosition = SettingsKey<AutoScrollPosition>("Reader.autoScrollPosition", default: .right)
    let upscaleQuality = SettingsKey<UpscaleQuality>("Reader.upscaleQuality", default: .fast)
    let translatePages = SettingsKey<Bool>("Reader.translatePages", default: false, requires: {
        if #unavailable(iOS 18.0) {
            return false
        }
        return nil
    })
    // the language to translate pages into (empty: the app's language)
    let translationLanguage = SettingsKey<String>("Reader.translationLanguage", default: "")
    let translateChapterAhead = SettingsKey<Bool>("Reader.translateChapterAhead", default: false)
    // translates the next chapter with the cloud model while reading, without downloading it
    let translateNextChapter = SettingsKey<Bool>("Reader.translateNextChapter", default: false)
    // translates downloaded chapters with the cloud model
    let translateDownloads = SettingsKey<Bool>("Reader.translateDownloads", default: false)
    // the next chapter and downloads with the Claude Message Batches API, at half the price, instead of each page right away
    let translateAheadAsBatches = SettingsKey<Bool>("Reader.translateAheadAsBatches", default: true)
    let translateAheadOnlyOnWifi = SettingsKey<Bool>("Reader.translateAheadOnlyOnWifi", default: true)
    // re-translating and editing bubbles from the page's context menu
    let translationEditing = SettingsKey<Bool>("Reader.translationEditing", default: true)
    // an Anthropic or OpenRouter API key ("token" keeps it out of backups without sensitive settings)
    let translationApiToken = SettingsKey<String>("Reader.translationApiToken", default: "")
    let translationQuality = SettingsKey<TranslationQuality>("Reader.translationQuality", default: .fast)
    // USD per month after which cloud translation stops for the month (0: no limit)
    let translationMonthlyLimit = SettingsKey<Int>("Reader.translationMonthlyLimit", default: 0)
    // USD spent on cloud translations and the number of pages they were for
    let translationCost = SettingsKey<Double>("Reader.translationCost", default: 0)
    let translationCostPages = SettingsKey<Int>("Reader.translationCostPages", default: 0)
    // USD spent in the month translationCostMonth ("2026-12")
    let translationMonthCost = SettingsKey<Double>("Reader.translationMonthCost", default: 0)
    let translationCostMonth = SettingsKey<String>("Reader.translationCostMonth", default: "")
}
