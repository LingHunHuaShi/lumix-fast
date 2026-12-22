import Foundation

/// Persists imported photo fingerprints locally so Wi-Fi and USB share deduplication state
/// and power the "仅选未传" (Select Unimported) workflow.
public actor ImportHistoryStore {
    public static let shared = ImportHistoryStore()

    private let storageURL: URL
    private let assetIDsURL: URL
    private var importedKeys: Set<String> = []
    private var importedAssetIDs: [String] = []
    private var importedAssetIDSet: Set<String> = []
    private var isLoaded = false
    private var isAssetIDsLoaded = false

    public init(fileManager: FileManager = .default) {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = appSupport.appendingPathComponent("LumixFast", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("imported_history.json")
        self.assetIDsURL = dir.appendingPathComponent("imported_asset_ids.json")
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

    private func loadAssetIDsIfNeeded() {
        guard !isAssetIDsLoaded else { return }
        isAssetIDsLoaded = true
        guard let data = try? Data(contentsOf: assetIDsURL),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        importedAssetIDs = ids
        importedAssetIDSet = Set(ids)
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(Array(importedKeys))
            try data.write(to: storageURL, options: .atomic)
        } catch {
            DebugLogger.shared.warn("History", "保存导入记录失败: \(error.localizedDescription)")
        }
    }

    private func persistAssetIDs() {
        do {
            let data = try JSONEncoder().encode(importedAssetIDs)
            try data.write(to: assetIDsURL, options: .atomic)
        } catch {
            DebugLogger.shared.warn("History", "保存已导入相册索引失败: \(error.localizedDescription)")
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

    public func markImported(items: [CameraPhotoItem]) {
        guard !items.isEmpty else { return }
        markImported(keys: items.map(\.dedupKey))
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

    public func recordAssetIdentifier(_ localIdentifier: String) {
        guard !localIdentifier.isEmpty else { return }
        loadAssetIDsIfNeeded()
        if importedAssetIDSet.insert(localIdentifier).inserted {
            importedAssetIDs.append(localIdentifier)
            persistAssetIDs()
        }
    }

    public func recordAssetIdentifiers(_ localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        loadAssetIDsIfNeeded()
        var changed = false
        for id in localIdentifiers where !id.isEmpty && importedAssetIDSet.insert(id).inserted {
            importedAssetIDs.append(id)
            changed = true
        }
        if changed {
            persistAssetIDs()
        }
    }

    public func allAssetIdentifiers() -> [String] {
        loadAssetIDsIfNeeded()
        return importedAssetIDs
    }

    public func removeAssetIdentifiers(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        loadAssetIDsIfNeeded()
        let before = importedAssetIDs.count
        importedAssetIDs.removeAll { ids.contains($0) }
        importedAssetIDSet.subtract(ids)
        if importedAssetIDs.count != before {
            persistAssetIDs()
        }
    }

    public func clearAll() {
        isLoaded = true
        importedKeys.removeAll()
        persist()
    }
}
