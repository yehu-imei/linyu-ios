import Foundation

@main
struct PluginRegression {
    private static let manifest = PluginManifest(
        id: "room-binding", name: "绑定寝室", author: "yehu-imei", version: "1.1.0",
        description: "为首页和桌面小组件筛选寝室设备"
    )
    private static let checksum = "f663866035bfd5c23fb6e30c91fd7ea2f68685f15f86f8065ebab7ff96f074fc"

    // The first fixture is the published Gitee package. The second has the same manifest stored without compression.
    private static let deflatedZIP = Data(base64Encoded:
        "UEsDBBQAAAAIAAAAIQAzqdlOvQAAAOYAAAANAAAAbWFuaWZlc3QuanNvbqvmUlBQykxRslJQKsrPz9VNysxLycxLV9IBiecl5qaCZJ7vnvh03ayn6+c+XbcEIpNYWpKRXwSSq0zNKNXNzE3NhEiUpRYVZ+bngWQM9Qz1DCCiKanFyUWZBSVQmSc7dr1cNu3lwq1PJ/U8W9jzcu6ipxv6n+9uebJ72/O1s182dEKserFu39Ml7RAT0vKLchNLwuCmG4JFkxMLEpMyczJLMlOLgYLRQIvKMpNT9cBeScvMKUktUorlquUCAFBLAQIUABQAAAAIAAAAIQAzqdlOvQAAAOYAAAANAAAAAAAAAAAAAACAAQAAAABtYW5pZmVzdC5qc29uUEsFBgAAAAABAAEAOwAAAOgAAAAAAA=="
    )!
    private static let storedZIP = Data(base64Encoded:
        "UEsDBBQAAAAAAAAAIQAzqdlO5gAAAOYAAAANAAAAbWFuaWZlc3QuanNvbnsKICAiaWQiOiAicm9vbS1iaW5kaW5nIiwKICAibmFtZSI6ICLnu5Hlrprlr53lrqQiLAogICJhdXRob3IiOiAieWVodS1pbWVpIiwKICAidmVyc2lvbiI6ICIxLjEuMCIsCiAgImRlc2NyaXB0aW9uIjogIuS4uummlumhteWSjOahjOmdouWwj+e7hOS7tuetm+mAieWvneWupOiuvuWkhyIsCiAgImZvcm1hdFZlcnNpb24iOiAxLAogICJjYXBhYmlsaXRpZXMiOiBbImRldmljZS5yb29tLWZpbHRlciJdCn0KUEsBAhQAFAAAAAAAAAAhADOp2U7mAAAA5gAAAA0AAAAAAAAAAAAAAIABAAAAAG1hbmlmZXN0Lmpzb25QSwUGAAAAAAEAAQA7AAAAEQEAAAAA"
    )!

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw PluginError("FAIL: \(description)") }
        print("PASS \(description)")
    }

    private static func rejects(_ description: String, _ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch is PluginError {
            print("PASS \(description)")
            return
        }
        throw PluginError("FAIL: \(description)")
    }

    static func main() async throws {
        let listing = PluginListing(manifest: manifest, path: "packages/room-binding-1.1.0.zip", sha256: checksum)
        let manifestData = try PluginRepository.parsePackage(deflatedZIP)
        try check(manifestData == manifest, "opens the published deflated plugin")
        try check(try PluginRepository.parsePackage(storedZIP) == manifest, "opens a stored ZIP")
        try check(try PluginRepository.verifyDownload(listing, data: deflatedZIP) == manifest,
                  "published plugin SHA-256 and metadata match Android")

        var broken = storedZIP
        broken[50] ^= 1
        try rejects("rejects damaged ZIP data") { _ = try PluginRepository.parsePackage(broken) }
        var nested = storedZIP
        nested[30] = 0x2f
        try rejects("rejects a manifest outside the ZIP root") { _ = try PluginRepository.parsePackage(nested) }
        var duplicate = storedZIP
        duplicate[duplicate.count - 12] = 2
        try rejects("rejects multi-entry packages") { _ = try PluginRepository.parsePackage(duplicate) }
        try rejects("rejects oversized package data") {
            _ = try PluginRepository.parsePackage(Data(repeating: 0, count: PluginRepository.contentLimit + 1))
        }
        try rejects("rejects mismatched download checksum") {
            _ = try PluginRepository.verifyDownload(listing, data: storedZIP)
        }
        let altered = PluginManifest(id: manifest.id, name: "不同名称", author: manifest.author,
                                     version: manifest.version, description: manifest.description)
        try rejects("rejects mismatched catalog name even with a valid checksum") {
            let wrongListing = PluginListing(manifest: altered, path: listing.path, sha256: listing.sha256)
            _ = try PluginRepository.verifyDownload(wrongListing, data: deflatedZIP)
        }

        let plain = PluginRepository.manifestData(manifest)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("linyu-plugin-\(UUID()).json")
        try plain.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let imported = try await PluginRepository.readFile(url)
        try check(imported == manifest, "imports a plain local JSON manifest")

        var entry = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
        entry["path"] = listing.path
        entry["sha256"] = checksum
        func catalog(_ items: [[String: Any]], version: Any = 1) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["formatVersion": version, "plugins": items])
        }
        try check(try PluginRepository.parseCatalog(catalog([entry, ["id": "future-plugin"]])) == [listing],
                  "recognizes current Android catalog and skips unsupported plugins")
        try rejects("rejects a catalog path outside the supported package directory") {
            var invalid = entry
            invalid["path"] = "../room-binding-1.1.0.zip"
            _ = try PluginRepository.parseCatalog(catalog([invalid]))
        }
        try rejects("rejects boolean instead of catalog format version") {
            _ = try PluginRepository.parseCatalog(catalog([entry], version: true))
        }
        try rejects("rejects duplicate catalog IDs") {
            _ = try PluginRepository.parseCatalog(catalog([entry, entry]))
        }
        let numeric = PluginManifest(id: manifest.id, name: manifest.name, author: manifest.author,
                                     version: "1.10.0", description: manifest.description)
        try check(PluginRepository.isUpdate(manifest, numeric) && !PluginRepository.isUpdate(numeric, manifest),
                  "compares semantic plugin versions")

        let bundledFile = URL(fileURLWithPath: "LinYu/linyu_bundled_plugins.json")
        let bundled = try PluginRepository.parseCatalog(Data(contentsOf: bundledFile))
        try check(Set(bundled.map(\.id)) == Set([
            InstalledPlugins.roomBindingID, InstalledPlugins.nearbyID, InstalledPlugins.consumptionTrendID,
            InstalledPlugins.keepScreenOnID, InstalledPlugins.backgroundID, InstalledPlugins.runtimeLogID,
            InstalledPlugins.autoDeductID, InstalledPlugins.bleIgnoreOccupiedID
        ]), "ships default and optional plugin entries")
        let firstRoom = bundled.first { $0.id == InstalledPlugins.roomBindingID }!.manifest
        let suite = "linyu-plugin-regression-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let autoDeduct = bundled.first { $0.id == InstalledPlugins.autoDeductID }!.manifest
        let ownerA = "userA:project:account"
        let ownerB = "userB:project:account"
        try check(!InstalledPlugins.installedList(defaults: defaults, bundled: bundled).contains(autoDeduct) &&
                  InstalledPlugins.install(autoDeduct, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.isAutoDeductEnabled(owner: ownerA, defaults: defaults),
                  "auto deduct is optional and installing does not grant consent")
        defaults.set(ownerA, forKey: InstalledPlugins.autoDeductOwnerKey)
        try check(InstalledPlugins.isAutoDeductEnabled(owner: ownerA, defaults: defaults) &&
                  !InstalledPlugins.isAutoDeductEnabled(owner: ownerB, defaults: defaults),
                  "migrates legacy auto deduct owner without granting other accounts")
        InstalledPlugins.setAutoDeductEnabled(owner: ownerB, enabled: true, defaults: defaults)
        try check(InstalledPlugins.isAutoDeductEnabled(owner: ownerA, defaults: defaults) &&
                  InstalledPlugins.isAutoDeductEnabled(owner: ownerB, defaults: defaults) &&
                  defaults.string(forKey: InstalledPlugins.autoDeductOwnerKey) == nil,
                  "stores multi-account auto deduct consent independently")
        try check(InstalledPlugins.uninstall(autoDeduct.id, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.isAutoDeductEnabled(owner: ownerA, defaults: defaults) &&
                  !InstalledPlugins.isAutoDeductEnabled(owner: ownerB, defaults: defaults),
                  "uninstalling auto deduct clears all consent")
        let bleOverride = bundled.first { $0.id == InstalledPlugins.bleIgnoreOccupiedID }!.manifest
        try check(!InstalledPlugins.installedList(defaults: defaults, bundled: bundled).contains(bleOverride) &&
                  InstalledPlugins.install(bleOverride, defaults: defaults, bundled: bundled) &&
                  InstalledPlugins.installedList(defaults: defaults, bundled: bundled).contains(bleOverride) &&
                  InstalledPlugins.uninstall(bleOverride.id, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.installedList(defaults: defaults, bundled: bundled).contains(bleOverride),
                  "BLE occupied override is optional and follows install state")
        try check(RoomBindingPlugin.installed(in: defaults, bundled: bundled) == firstRoom &&
                  RoomBindingPlugin.effectiveRoom(in: defaults, bundled: bundled).isEmpty &&
                  InstalledPlugins.installedList(defaults: defaults, bundled: bundled).filter { $0.id == firstRoom.id } == [firstRoom],
                  "fresh installs have room binding once with no selected room")
        RoomBindingPlugin.setRoom(" 已有寝室 ", defaults: defaults, bundled: bundled)
        defaults.set("之前使用过的设备", forKey: "lastDeviceName")
        try check(RoomBindingPlugin.effectiveRoom(in: defaults, bundled: bundled) == "已有寝室" &&
                  defaults.object(forKey: "roomBindingManifest") == nil,
                  "the default plugin retains a saved room without writing a manifest")
        try check(RoomBindingPlugin.installed(in: defaults, bundled: [])?.versionEpoch == 0 &&
                  RoomBindingPlugin.effectiveRoom(in: defaults, bundled: []) == "已有寝室",
                  "a saved room can still migrate if bundled metadata is missing")
        try check(RoomBindingPlugin.install(manifest, defaults: defaults, bundled: bundled) &&
                  !RoomBindingPlugin.install(manifest, defaults: defaults, bundled: bundled) &&
                  RoomBindingPlugin.effectiveRoom(in: defaults, bundled: bundled) == "已有寝室",
                  "updating keeps the binding and rejects same-version replacement")
        try check(RoomBindingPlugin.installed(in: defaults, bundled: bundled) == manifest,
                  "the bundled default preserves a previously installed plugin")
        try check(PluginRepository.isUpdate(manifest, firstRoom) && !PluginRepository.isUpdate(firstRoom, manifest) &&
                  InstalledPlugins.install(firstRoom, defaults: defaults, bundled: bundled) &&
                  RoomBindingPlugin.installed(in: defaults, bundled: bundled) == firstRoom &&
                  RoomBindingPlugin.effectiveRoom(in: defaults, bundled: bundled) == "已有寝室",
                  "updates room binding preview to v1.0.0 and keeps its room")
        try check(InstalledPlugins.uninstall(firstRoom.id, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.uninstall(firstRoom.id, defaults: defaults, bundled: bundled) &&
                  RoomBindingPlugin.installed(in: defaults, bundled: bundled) == nil &&
                  defaults.data(forKey: "roomBindingManifest")?.isEmpty == true &&
                  defaults.string(forKey: "boundRoom") == nil &&
                  defaults.string(forKey: "lastDeviceName") == "之前使用过的设备",
                  "uninstall suppresses the default and clears room settings while preserving device history")
        try check(InstalledPlugins.install(firstRoom, defaults: defaults, bundled: bundled) &&
                  RoomBindingPlugin.installed(in: defaults, bundled: bundled) == firstRoom &&
                  RoomBindingPlugin.effectiveRoom(in: defaults, bundled: bundled).isEmpty,
                  "the canonical room plugin can be reinstalled without restoring the previous room")
        defaults.set(Data("invalid".utf8), forKey: "roomBindingManifest")
        try check(RoomBindingPlugin.installed(in: defaults, bundled: bundled) == nil &&
                  InstalledPlugins.installedList(defaults: defaults, bundled: bundled).allSatisfy { $0.id != firstRoom.id },
                  "invalid explicit room plugin data is not replaced by the default")

        let trend = bundled.first { $0.id == InstalledPlugins.consumptionTrendID }!.manifest
        try check(trend.author == "XiaoLoad" && trend.authorGithubID == 63766325,
                  "ships the author and stable GitHub account ID")
        try check(bundled.allSatisfy {
            $0.manifest.version == "1.0.0" && $0.manifest.versionEpoch == 1
                && ($0.manifest.details?.count ?? 0) > $0.manifest.description.count
        }, "ships v1.0.0 with separate brief and detailed descriptions")
        let legacyTrend = Data("""
            {"id":"consumption-trend","name":"消费趋势","author":"LinYu","version":"1.0.0",
             "description":"查看趋势","formatVersion":1,"capabilities":["bill.consumption-trend"],
             "credit":"XiaoLoad","creditGithubId":63766325}
            """.utf8)
        let preview = try PluginRepository.parsePackage(legacyTrend)
        try check(preview.author == trend.author && preview.authorGithubID == trend.authorGithubID &&
                  preview.versionEpoch == 0 && PluginRepository.isUpdate(preview, trend),
                  "migrates stored author metadata and updates the preview to the first release")
        try check(!InstalledPlugins.install(trend, defaults: defaults, bundled: bundled),
                  "the bundled plugin is already installed")
        try check(InstalledPlugins.uninstall(trend.id, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.uninstall(trend.id, defaults: defaults, bundled: bundled),
                  "uninstall remains disabled despite the bundled catalog")
        try check(InstalledPlugins.install(trend, defaults: defaults, bundled: bundled) &&
                  !InstalledPlugins.install(trend, defaults: defaults, bundled: bundled),
                   "the installed default can be restored by importing a supported manifest")

        // ── 清单 v2：版本门控 + 权限声明 + 双源（与 Android 端对齐）──
        let pinnedVersion = PluginRepository.appVersionOverride
        PluginRepository.appVersionOverride = "3.1.2"
        defer { PluginRepository.appVersionOverride = pinnedVersion }

        try check(manifest.apiVersion == 1 && manifest.permissions.isEmpty && manifest.minAppVersion == nil,
                  "v1 manifest keeps working with defaults")

        func catalogEntry(_ extra: [String: Any]) throws -> [String: Any] {
            var base = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
            base["path"] = listing.path
            base["sha256"] = checksum
            for (key, value) in extra { base[key] = value }
            return base
        }
        let plainEntry = try catalogEntry([:])
        func count(_ extra: [String: Any]) throws -> Int {
            try PluginRepository.parseCatalog(catalog([try catalogEntry(extra)])).count
        }

        try check(try count(["apiVersion": 2]) == 1, "apiVersion 2 is accepted")
        try check(try count(["apiVersion": 3]) == 0, "apiVersion above client support is skipped")
        try check(try count(["minAppVersion": "1.0.0"]) == 1, "minAppVersion below current app is accepted")
        try check(try count(["minAppVersion": "99.0.0"]) == 0, "minAppVersion above current app is skipped")
        try check(try PluginRepository.parseCatalog(
                      catalog([try catalogEntry(["permissions": ["wallet.balance.read", "bill.list.read"]])]))
                      .first?.manifest.permissions == ["wallet.balance.read", "bill.list.read"],
                  "known permissions are parsed and exposed to the UI")
        try check(try count(["permissions": ["filesystem.write"]]) == 0,
                  "unknown permission is rejected (fail closed)")
        try check(try PluginRepository.parseCatalog(
                      catalog([try catalogEntry(["apiVersion": 3]), plainEntry])).count == 1,
                  "one unsupported plugin does not break the rest of the catalog")
        let invalidFields: [[String: Any]] = [
            ["apiVersion": "2"], ["apiVersion": true], ["apiVersion": 0],
            ["minAppVersion": 1], ["minAppVersion": " "], ["permissions": "device.room-filter"]
        ]
        for fields in invalidFields {
            try check(try count(fields) == 0, "rejects a malformed declared field: \(fields.keys.first!)")
        }
        let deduplicated = try catalogEntry([
            "formatVersion": 2, "permissions": ["device.room-filter", "device.room-filter"]
        ])
        let deduplicatedListing = try PluginRepository.parseCatalog(catalog([deduplicated])).first
        try check(deduplicatedListing?.manifest.formatVersion == 2 &&
                  deduplicatedListing?.manifest.permissions == ["device.room-filter"],
                  "accepts opt-in v2 entries and deduplicates permissions")

        let v2 = PluginManifest(id: "room-binding", name: manifest.name, author: manifest.author,
                                version: manifest.version, description: manifest.description,
                                apiVersion: 2, minAppVersion: "3.1.2", permissions: ["device.room-filter"],
                                formatVersion: 2)
        let v2Data = PluginRepository.manifestData(v2)
        try check(v2Data != nil && (try PluginRepository.parsePackage(v2Data!)) == v2,
                  "v2 fields survive serialization round trip")
        try check(PluginRepository.compareVersions([3, 1, 2], [3, 1, 3]) < 0 &&
                  PluginRepository.compareVersions([3, 2, 0], [3, 1, 9]) > 0 &&
                  PluginRepository.compareVersions([3, 1, 2], [3, 1, 2]) == 0,
                  "version comparison is segment wise")
        try check(PluginRepository.repositorySources.count == 2 &&
                  PluginRepository.repositorySources[0].hasPrefix("https://raw.giteeusercontent.com/") &&
                  PluginRepository.repositorySources[1].hasPrefix("https://raw.githubusercontent.com/"),
                  "plugin sources are Gitee first and GitHub as fallback")

        let validCatalog = try catalog([plainEntry])
        let primary = PluginRepository.repositorySources[0]
        let backup = PluginRepository.repositorySources[1]
        var requests: [String] = []
        let remote = try await PluginRepository.fetchCatalog { source, _ in
            requests.append(source)
            return source == primary ? Data() : validCatalog
        }
        try check(requests == [primary, backup] && remote.count == 1 && remote[0].source == backup,
                  "invalid primary directory falls back and keeps its mirror origin")
        requests.removeAll()
        let downloaded = try await PluginRepository.download(remote[0]) { source, _ in
            requests.append(source)
            return source == backup ? storedZIP : deflatedZIP
        }
        try check(requests == [backup, primary] && downloaded == manifest,
                  "prefers catalog origin and retries another mirror when the checksum does not match")
        let emptyCatalog = try catalog([])
        let emptyRemote = try await PluginRepository.fetchCatalog { _, _ in emptyCatalog }
        try check(emptyRemote.isEmpty, "online catalog leaves an empty server list empty")

        let sortedListings = PluginRepository.sortCatalogUninstalledFirst([
            PluginListing(manifest: PluginManifest(id: "a", name: "A", author: "LinYu", version: "1.0.0", description: "d"), path: "packages/a-1.0.0.zip", sha256: String(repeating: "0", count: 64)),
            PluginListing(manifest: PluginManifest(id: "b", name: "B", author: "LinYu", version: "1.0.0", description: "d"), path: "packages/b-1.0.0.zip", sha256: String(repeating: "0", count: 64)),
            PluginListing(manifest: PluginManifest(id: "c", name: "C", author: "LinYu", version: "1.0.0", description: "d"), path: "packages/c-1.0.0.zip", sha256: String(repeating: "0", count: 64)),
        ], installedIDs: ["a", "c"])
        try check(sortedListings.map(\.id) == ["b", "a", "c"], "repository sorts uninstalled plugins before installed stably")

        let renamedBle = PluginManifest(id: InstalledPlugins.bleIgnoreOccupiedID, name: "抢占开阀（开发中）", author: "yehu-imei",
                                        version: "1.0.0", description: "新说明", details: "新详情", versionEpoch: 1,
                                        apiVersion: 2, permissions: ["device.ble-ignore-occupied"], formatVersion: 2)
        let oldBle = PluginManifest(id: InstalledPlugins.bleIgnoreOccupiedID, name: "忽略蓝牙占用", author: "yehu-imei",
                                    version: "1.0.0", description: "旧说明", details: "旧详情", versionEpoch: 1,
                                    apiVersion: 2, permissions: ["device.ble-ignore-occupied"], formatVersion: 2)
        try check(PluginRepository.canSyncMetadata(oldBle, renamedBle) &&
                  !PluginRepository.canSyncMetadata(oldBle, oldBle) &&
                  PluginRepository.mergeMetadata(oldBle, renamedBle).name == "抢占开阀（开发中）",
                  "metadata sync refreshes renamed plugin title and description at same version")
    }
}
