import Foundation

/// Supported application UI languages for LumixFast.
///
/// Ships with 5 major global / iOS photography languages:
/// - Simplified Chinese (`zh-Hans`)
/// - English (`en`)
/// - Spanish (`es`)
/// - French (`fr`)
/// - Japanese (`ja`)
public enum AppLanguage: String, CaseIterable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"
    case es = "es"
    case fr = "fr"
    case ja = "ja"

    /// Concrete localization bundles shipped with the app (excluding `.system`).
    public static let supportedLanguages: [AppLanguage] = [.zhHans, .en, .es, .fr, .ja]

    /// Native display name shown in language pickers so users can always recognize their own language.
    public var nativeDisplayName: String {
        switch self {
        case .system:
            return L10n.tr("language.system")
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        case .es:
            return "Español"
        case .fr:
            return "Français"
        case .ja:
            return "日本語"
        }
    }

    /// Short display label used on compact Settings rows.
    public var shortDisplayName: String {
        switch self {
        case .system:
            return L10n.tr("language.system_short")
        default:
            return nativeDisplayName
        }
    }

    /// Concrete `.lproj` code to load for this option.
    public var resolvedCode: String {
        switch self {
        case .system:
            return L10n.resolveSystemLanguage().rawValue
        default:
            return rawValue
        }
    }
}

/// Thread-safe, Swift 6 concurrency-compliant localization engine supporting both automatic iOS
/// system language resolution and instant in-app language switching across XcodeGen and SwiftPM builds.
public enum L10n {
    public static let languageDidChangeNotification = Notification.Name("LumixFast.L10n.languageDidChange")
    private static let defaultsKey = "LumixFast.appLanguage"

    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var selectedLanguage: AppLanguage
        private var cachedBundleCode: String
        private var cachedBundle: Bundle

        init() {
            let savedRaw = UserDefaults.standard.string(forKey: L10n.defaultsKey)
            let initial = savedRaw.flatMap(AppLanguage.init(rawValue:)) ?? .system
            let code = initial.resolvedCode
            self.selectedLanguage = initial
            self.cachedBundleCode = code
            self.cachedBundle = L10n.loadBundle(for: code)
        }

        var currentLanguage: AppLanguage {
            lock.lock()
            defer { lock.unlock() }
            return selectedLanguage
        }

        var resolvedLanguage: AppLanguage {
            lock.lock()
            let lang = selectedLanguage
            lock.unlock()
            if lang == .system {
                return L10n.resolveSystemLanguage()
            }
            return lang
        }

        func activeBundle() -> Bundle {
            lock.lock()
            defer { lock.unlock() }
            let code = (selectedLanguage == .system) ? L10n.resolveSystemLanguage().rawValue : selectedLanguage.rawValue
            if code != cachedBundleCode {
                cachedBundleCode = code
                cachedBundle = L10n.loadBundle(for: code)
            }
            return cachedBundle
        }

        @discardableResult
        func setLanguage(_ language: AppLanguage) -> Bool {
            lock.lock()
            let changed = (selectedLanguage != language)
            selectedLanguage = language
            let code = (language == .system) ? L10n.resolveSystemLanguage().rawValue : language.rawValue
            cachedBundleCode = code
            cachedBundle = L10n.loadBundle(for: code)
            lock.unlock()

            UserDefaults.standard.set(language.rawValue, forKey: L10n.defaultsKey)
            return changed
        }
    }

    private static let state = StateBox()

    /// Currently selected language preference (`.system` by default).
    public static var currentLanguage: AppLanguage {
        state.currentLanguage
    }

    /// Concrete active language after resolving `.system` against `Locale.preferredLanguages`.
    public static var resolvedLanguage: AppLanguage {
        state.resolvedLanguage
    }

    /// Locale matching the active app language, for date and number formatting.
    public static var locale: Locale {
        Locale(identifier: resolvedLanguage.rawValue)
    }

    /// Updates the persisted language preference and notifies the UI layer to refresh live.
    public static func setLanguage(_ language: AppLanguage) {
        let changed = state.setLanguage(language)
        guard changed else { return }
        if Thread.isMainThread {
            NotificationCenter.default.post(name: languageDidChangeNotification, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: languageDidChangeNotification, object: nil)
            }
        }
    }

    /// Looks up a localized string for the given key in the active language bundle.
    public static func tr(_ key: String) -> String {
        let bundle = state.activeBundle()
        let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        if value != key {
            return value
        }
        // Fallback to English bundle if a key is missing from a non-English bundle.
        let fallback = loadBundle(for: AppLanguage.en.rawValue)
        return fallback.localizedString(forKey: key, value: key, table: "Localizable")
    }

    /// Looks up and formats a localized string using the active app locale.
    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: locale, arguments: args)
    }

    /// Resolves the best matching supported language from iOS preferred languages.
    public static func resolveSystemLanguage() -> AppLanguage {
        for preferred in Locale.preferredLanguages {
            let lower = preferred.lowercased()
            if lower.hasPrefix("zh") { return .zhHans }
            if lower.hasPrefix("en") { return .en }
            if lower.hasPrefix("es") { return .es }
            if lower.hasPrefix("fr") { return .fr }
            if lower.hasPrefix("ja") { return .ja }
        }
        return .en
    }

    private static var resourceBundle: Bundle {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }

    private static func loadBundle(for languageCode: String) -> Bundle {
        let base = resourceBundle
        if let path = base.path(forResource: languageCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        if let path = base.path(forResource: "en", ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return base
    }
}
