//
//  ReaderSourceVerificationView.swift
//  Aidoku
//
//  Created by atakan72 on 12/13/26.
//

import AidokuRunner
import SwiftUI

extension AidokuRunner.Source {
    /// The settings of the source that log in in a web view, e.g. to verify a captcha,
    /// which a chapter that didn't load may need.
    var webLoginSettings: [(setting: Setting, login: LoginSetting)] {
        func find(in settings: [Setting]) -> [(setting: Setting, login: LoginSetting)] {
            settings.flatMap { setting -> [(setting: Setting, login: LoginSetting)] in
                switch setting.value {
                    case .login(let login) where login.method == .web && login.url != nil:
                        [(setting, login)]
                    case .group(let group):
                        find(in: group.items)
                    case .page(let page):
                        find(in: page.items)
                    default:
                        []
                }
            }
        }
        return find(in: staticSettings)
    }
}

/// The web view of a source's web login setting, shown from the reader to verify a captcha or log in,
/// storing the cookies like the setting in the source's settings does.
struct ReaderSourceVerificationView: View {
    let source: AidokuRunner.Source
    let setting: Setting
    let login: LoginSetting
    let onDismiss: () -> Void

    @State private var cookies: [String: String] = [:]
    @State private var localStorage: [String: String] = [:]
    @State private var reload = false

    private var key: String {
        "\(source.id).\(setting.key)"
    }

    var body: some View {
        PlatformNavigationStack {
            Group {
                if let url = login.url.flatMap({ URL(string: $0) }) {
                    WebView(
                        url,
                        key: source.key,
                        localStorageKeys: login.localStorageKeys ?? [],
                        cookies: $cookies,
                        localStorage: $localStorage,
                        reloadToggle: $reload
                    )
                    .edgesIgnoringSafeArea(.bottom)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton {
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reload = true
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .navigationTitle(setting.title)
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: cookies) { newValue in
                let keys = Array(newValue.keys)
                SettingsStore.shared.set(key: key + SettingView.cookieKeysKeySuffix, value: keys)
                SettingsStore.shared.set(key: key + SettingView.cookieValuesKeySuffix, value: keys.map { newValue[$0]! })

                func commit() {
                    if newValue.isEmpty {
                        SettingsStore.shared.remove(key: key)
                    } else {
                        SettingsStore.shared.set(key: key, value: "logged_in") // set key to indicate logged in
                    }
                }

                if source.features.handlesWebLogin {
                    Task {
                        do {
                            // the source tells when it's done, e.g. once the captcha was solved
                            if try await source.handleWebLogin(key: setting.key, cookies: newValue) {
                                commit()
                                onDismiss()
                            }
                        } catch {
                            LogManager.logger.error("Error handling web login for \(source.key): \(error)")
                        }
                    }
                } else {
                    commit()
                }
            }
            .onChange(of: localStorage) { newValue in
                for (lsKey, lsValue) in newValue {
                    SettingsStore.shared.set(key: key + SettingView.localStoragePrefix + lsKey, value: lsValue)
                }
            }
        }
        .interactiveDismissDisabled()
    }
}
