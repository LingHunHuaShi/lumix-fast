import Foundation

/// Persists imported photo fingerprints locally so Wi-Fi and USB share deduplication state
/// and power the "仅选未传" (Select Unimported) workflow.
public actor ImportHistoryStore {
    public static let shared = ImportHistoryStore()

    private let storageURL: URL
    private var importedKeys: Set<String> = []
    private var isLoaded = false

    public init(fileManager: FileManager = .default) {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = appSupport.appendingPathComponent("LumixFast", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("imported_history.json")
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: storageURL),
              let keys = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        importedKeys = Set(keys)
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(Array(importedKeys))
            try data.write(to: storageURL, options: .atomic)
        } catch {
            DebugLogger.shared.warn("History", "保存导入记录失败: \(error.localizedDescription)")
        }
    }

    public func isImported(_ item: CameraPhotoItem) -> Bool {
        loadIfNeeded()
        return importedKeys.contains(item.dedupKey)
    }

    public func allImportedKeys() -> Set<String> {
        loadIfNeeded()
        return importedKeys
    }

    public func markImported(_ item: CameraPhotoItem) {
        loadIfNeeded()
        if importedKeys.insert(item.dedupKey).inserted {
            persist()
        }
    }

    public func markImported(keys: [String]) {
        loadIfNeeded()
        var changed = false
        for key in keys where importedKeys.insert(key).inserted {
            changed = true
        }
        if changed {
            persist()
        }
    }

    public func clearAll() {
        isLoaded = true
        importedKeys.removeAll()
        persist()
    }
}
