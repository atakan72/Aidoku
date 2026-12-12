//
//  PageTranslationCostView.swift
//  Aidoku
//
//  Created by atakan72 on 12/11/26.
//

import SwiftUI

/// What cloud page translations have cost so far, with a button to start counting again.
struct PageTranslationCostView: View {
    @AppStorage(AppSettings.reader.translationCost.key) private var cost: Double = 0
    @AppStorage(AppSettings.reader.translationCostPages.key) private var pages = 0
    @AppStorage(AppSettings.reader.translationMonthCost.key) private var monthCost: Double = 0
    @AppStorage(AppSettings.reader.translationCostMonth.key) private var month = ""

    var body: some View {
        let format = FloatingPointFormatStyle<Double>.Currency(code: "USD").precision(.fractionLength(2...4))
        VStack(alignment: .leading, spacing: 2) {
            Text(NSLocalizedString("TRANSLATION_COSTS"))
            if pages > 0 {
                Text(String(
                    format: NSLocalizedString("TRANSLATION_COSTS_VALUE"),
                    cost.formatted(format),
                    pages,
                    (cost / Double(pages)).formatted(format)
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Text(String(
                format: NSLocalizedString("TRANSLATION_COSTS_THIS_MONTH"),
                (month == PageTranslationCostView.currentMonth ? monthCost : 0).formatted(format)
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if pages > 0 {
            Button(NSLocalizedString("RESET_TRANSLATION_COSTS"), role: .destructive) {
                cost = 0
                pages = 0
            }
        }
    }

    /// The current month as stored with the monthly cost ("2026-12").
    static var currentMonth: String {
        let components = Calendar.current.dateComponents([.year, .month], from: Date())
        return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
    }
}
