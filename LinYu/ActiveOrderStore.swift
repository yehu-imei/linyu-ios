import Foundation

/// 活跃订单的**持久化**记录 —— 对照 Android 的 `model/ActiveOrder.kt`。
///
/// ## 字段为什么只有这几个
///
/// 保存设备、订单、预扣、控制通道和对应的项目账户。旧记录按设备台账重新校验。
/// `protocolType` / `randomNumber` / `consumeDate` 那些**蓝牙会话参数故意不放这里**，
/// 而是另存 `Prefs.bleSessionJson`（Android 也是这么分的）。
/// 两端的数据摆放位置保持一致，排查问题时才不会各说各话。
struct ActiveOrderRecord: Codable, Equatable {
    var snCode: String
    var orderNo: String
    var deviceName: String
    var deviceMac: String
    var deviceEmoji: String
    var preDeduct: Double
    /// 新记录显式保存控制通道；旧记录缺字段时保持未知，由设备台账确认。
    var isBluetooth: Bool? = nil
    var projectId: String? = nil
    var projectAccountId: String? = nil
    var authOwner: String? = nil
}

struct AutoDeductOrder: Codable, Equatable {
    let owner: String
    let orderNo: String
    var attempted = false

    func matchingConsumeDate(in bills: [UnpaidBill]) -> String? {
        guard !orderNo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let matches = bills.filter { $0.orderNo == orderNo }
        guard matches.count == 1, let bill = matches.first,
              let amount = bill.yuan, amount.isFinite, amount > 0,
              let date = bill.consumeDate, !date.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              bills.filter({ $0.consumeDate == date }).count == 1 else { return nil }
        return date
    }
}

enum AutoDeductOrderStore {
    private static let storageURL = try? FileManager.default
        .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("last-auto-deduct-order.json")
    private static let lock = NSLock()

    private static func readMap(_ url: URL) -> [String: AutoDeductOrder] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        if let list = try? JSONDecoder().decode([AutoDeductOrder].self, from: data) {
            return Dictionary(uniqueKeysWithValues: list.filter { !$0.owner.isEmpty }.map { ($0.owner, $0) })
        }
        if let legacy = try? JSONDecoder().decode(AutoDeductOrder.self, from: data), !legacy.owner.isEmpty {
            return [legacy.owner: legacy]
        }
        return [:]
    }

    private static func writeMap(_ map: [String: AutoDeductOrder], to url: URL) throws {
        if map.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let sorted = map.values.sorted { $0.owner < $1.owner }
        try JSONEncoder().encode(sorted).write(to: url, options: .atomic)
    }

    static func latest(for owner: String? = nil, at file: URL? = nil) -> AutoDeductOrder? {
        lock.lock()
        defer { lock.unlock() }
        guard let url = file ?? storageURL else { return nil }
        let map = readMap(url)
        if let owner, !owner.isEmpty { return map[owner] }
        return map.count == 1 ? map.values.first : nil
    }

    static func remember(owner: String, orderNo: String, at file: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !owner.isEmpty, let url = file ?? storageURL else { return }
        var map = readMap(url)
        if let previous = map[owner], previous.orderNo == orderNo { return }
        map[owner] = AutoDeductOrder(owner: owner, orderNo: orderNo)
        try? writeMap(map, to: url)
    }

    static func claim(_ order: AutoDeductOrder, at file: URL? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !order.owner.isEmpty, let url = file ?? storageURL, !order.attempted else { return false }
        var map = readMap(url)
        guard map[order.owner] == order else { return false }
        var attempted = order
        attempted.attempted = true
        map[order.owner] = attempted
        do {
            try writeMap(map, to: url)
            return true
        } catch {
            return false
        }
    }

    static func clear(owner: String, orderNo: String, at file: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !owner.isEmpty, let url = file ?? storageURL else { return }
        var map = readMap(url)
        guard map[owner]?.orderNo == orderNo else { return }
        map.removeValue(forKey: owner)
        try? writeMap(map, to: url)
    }

    static func clearAll(owner: String, at file: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !owner.isEmpty, let url = file ?? storageURL else { return }
        var map = readMap(url)
        guard map.removeValue(forKey: owner) != nil else { return }
        try? writeMap(map, to: url)
    }
}

enum AutoDeductBillPolicy {
    enum Plan: Equatable {
        case nothingToDeduct
        case ready([String])
        case blocked(String)
    }

    static func plan(bills: [UnpaidBill], attemptedDates: Set<String>) -> Plan {
        guard !bills.isEmpty else { return .nothingToDeduct }
        var normalizedDates: [String] = []
        normalizedDates.reserveCapacity(bills.count)
        for bill in bills {
            let date = (bill.consumeDate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !date.isEmpty else {
                return .blocked("存在缺少消费时间的未结清账单，请到账单页处理")
            }
            guard let amount = bill.yuan, amount.isFinite, amount > 0 else {
                return .blocked("存在金额待确认的未结清账单，请到账单页核对")
            }
            normalizedDates.append(date)
        }
        guard Set(normalizedDates).count == normalizedDates.count else {
            return .blocked("存在相同消费时间的未结清账单，请到账单页处理")
        }
        if normalizedDates.contains(where: { attemptedDates.contains($0) }) {
            return .blocked("上一笔自动代扣结果尚未确认，请到账单页核对处理")
        }
        return .ready(normalizedDates.sorted())
    }
}

enum AutoDeductAttemptStore {
    private struct Entry: Codable {
        let owner: String
        let dates: [String]
    }

    private static let storageURL = try? FileManager.default
        .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("auto-deduct-attempted-dates.json")
    private static let lock = NSLock()

    private static func readMap(_ url: URL) -> [String: Set<String>] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [:] }
        var result: [String: Set<String>] = [:]
        for item in list where !item.owner.isEmpty {
            let cleaned = Set(item.dates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            if !cleaned.isEmpty { result[item.owner] = cleaned }
        }
        return result
    }

    private static func writeMap(_ map: [String: Set<String>], to url: URL) throws {
        let nonEmpty = map.filter { !$0.key.isEmpty && !$0.value.isEmpty }
        if nonEmpty.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let list = nonEmpty.keys.sorted().map { Entry(owner: $0, dates: nonEmpty[$0]!.sorted()) }
        try JSONEncoder().encode(list).write(to: url, options: .atomic)
    }

    static func dates(for owner: String, at file: URL? = nil) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard !owner.isEmpty, let url = file ?? storageURL else { return [] }
        return readMap(url)[owner] ?? []
    }

    static func claim(owner: String, consumeDate: String, at file: URL? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let normalized = consumeDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !normalized.isEmpty, let url = file ?? storageURL else { return false }
        var map = readMap(url)
        var current = map[owner] ?? []
        guard !current.contains(normalized) else { return false }
        current.insert(normalized)
        map[owner] = current
        do {
            try writeMap(map, to: url)
            return true
        } catch {
            return false
        }
    }

    static func unclaim(owner: String, consumeDate: String, at file: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let normalized = consumeDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !normalized.isEmpty, let url = file ?? storageURL else { return }
        var map = readMap(url)
        guard var current = map[owner], current.remove(normalized) != nil else { return }
        if current.isEmpty { map.removeValue(forKey: owner) } else { map[owner] = current }
        try? writeMap(map, to: url)
    }

    static func retain(owner: String, stillUnpaidDates: Set<String>, at file: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !owner.isEmpty, let url = file ?? storageURL else { return }
        var map = readMap(url)
        guard let current = map[owner] else { return }
        let normalized = Set(stillUnpaidDates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let retained = current.intersection(normalized)
        guard retained != current else { return }
        if retained.isEmpty { map.removeValue(forKey: owner) } else { map[owner] = retained }
        try? writeMap(map, to: url)
    }
}

/// 活跃订单仓库 —— 逐条对照 Android 的 `data/ActiveOrderRepository.kt`。
///
/// ## 它解决什么问题
///
/// 「读出整份列表 → 改 → 写回去」这三步不是原子的。界面、结算任务、启动恢复
/// 三条路径并发跑时，后写的会整份覆盖先写的 —— 表现就是**订单凭空消失或复活**。
///
/// 这里用一把锁把整段串行化，并且只暴露语义化操作（`upsert` / `replace` /
/// `remove`），让调用方**没有机会**再写出裸的三步。
///
/// ⚠️ 这份数据是「有没有正在用水」的唯一事实来源：
/// - 首页「使用中的设备」卡片
/// - 启动时的订单恢复
/// - 退出登录的守卫
///
/// 三处都读它，所以只能有一个写入入口。
enum ActiveOrderStore {

    private static let key = "activeOrders"
    private static let finishedKey = "finishedOrderIdentities"
    private struct FinishedOrder: Codable {
        let snCode: String
        let orderNo: String
    }
    /// 递归锁：`record` 之类的方法内部会再调 `all()` / `save()`，普通锁会自锁死
    private static let lock = NSRecursiveLock()

    static func all() -> [ActiveOrderRecord] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    static func find(_ snCode: String) -> ActiveOrderRecord? {
        guard !snCode.isEmpty else { return nil }
        return all().first { $0.snCode == snCode }
    }

    static func isRunning(_ snCode: String) -> Bool {
        guard !snCode.isEmpty else { return false }
        return all().contains { $0.snCode == snCode }
    }

    /// 原子地修改整份列表
    static func update(_ block: (inout [ActiveOrderRecord]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var list = load()
        block(&list)
        save(list)
    }

    /// 加入；已存在同 snCode 的直接替换，不产生重复
    static func upsert(_ order: ActiveOrderRecord) {
        update { list in
            if let i = list.firstIndex(where: { $0.snCode == order.snCode }) {
                list[i] = order
            } else {
                list.append(order)
            }
        }
    }

    /// 就地替换同 snCode 的那条（不存在则忽略 —— 不要凭空创建）
    static func replace(_ order: ActiveOrderRecord) {
        update { list in
            if let i = list.firstIndex(where: { $0.snCode == order.snCode }) {
                list[i] = order
            }
        }
    }

    /// 只补 orderNo。
    ///
    /// ⚠️ 单独一个方法而不是「读出来改再 upsert」：`upsert` 会整条覆盖，
    /// 并发时可能把别的路径刚写进去的字段冲掉。
    static func updateOrderNo(snCode: String, orderNo: String) {
        guard !snCode.isEmpty, !orderNo.isEmpty else { return }
        update { list in
            if let i = list.firstIndex(where: { $0.snCode == snCode }) {
                list[i].orderNo = orderNo
            }
        }
    }

    static func remove(_ snCode: String) {
        guard !snCode.isEmpty else { return }
        update { $0.removeAll { $0.snCode == snCode } }
    }

    /// 已确认关闭与普通删除不同：保留结束身份，拒绝服务端短暂返回的旧订单。
    /// 与活跃记录用同一把锁，避免「刚移除又被查询加回」；退出账号时一起清理。
    static func finish(_ snCode: String) {
        lock.lock(); defer { lock.unlock() }
        if let record = find(snCode) {
            var finished = loadFinished()
            finished.removeAll { $0.snCode == snCode && $0.orderNo == record.orderNo }
            finished.append(FinishedOrder(snCode: snCode, orderNo: record.orderNo))
            if let data = try? JSONEncoder().encode(Array(finished.suffix(128))) {
                UserDefaults.standard.set(data, forKey: finishedKey)
            }
        }
        remove(snCode)
    }

    static func wasFinished(snCode: String, orderNo: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return loadFinished().contains {
            $0.snCode == snCode && ($0.orderNo == orderNo || $0.orderNo.isEmpty || orderNo.isEmpty)
        }
    }

    /// 确认空闲后，未知订单号的临时拦截可以解除；已知订单号继续去重。
    static func confirmIdle(_ snCode: String) {
        lock.lock(); defer { lock.unlock() }
        let finished = loadFinished().filter { $0.snCode != snCode || !$0.orderNo.isEmpty }
        if let data = try? JSONEncoder().encode(finished) {
            UserDefaults.standard.set(data, forKey: finishedKey)
        }
    }

    private static func loadFinished() -> [FinishedOrder] {
        guard let data = UserDefaults.standard.data(forKey: finishedKey) else { return [] }
        return (try? JSONDecoder().decode([FinishedOrder].self, from: data)) ?? []
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: finishedKey)
    }

    // MARK: - 内部

    private static func load() -> [ActiveOrderRecord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([ActiveOrderRecord].self, from: data)) ?? []
    }

    private static func save(_ list: [ActiveOrderRecord]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
