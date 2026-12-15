//
//  TranslationQuality.swift
//  Aidoku
//
//  Created by atakan72 on 12/11/26.
//

extension ReaderSettings {
    enum TranslationQuality: String, SettingsValue, CaseIterable {
        case fast
        case best

        var title: String {
            switch self {
                case .fast: NSLocalizedString("TRANSLATION_QUALITY_FAST")
                case .best: NSLocalizedString("TRANSLATION_QUALITY_BEST")
            }
        }
    }
}
