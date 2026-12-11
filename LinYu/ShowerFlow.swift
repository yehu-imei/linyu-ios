import Combine
import CoreBluetooth
import Foundation
import UIKit

/// 一次用水的本地记录
struct ActiveOrder {
    let device: DeviceInfo
    let snCode: String
    var orderNo: String
    var consumeDate: String
    let protocolType: String
    let randomNumber: String
    let startedAt: Date
    let preDeductMoney: Double?
    /// 走的是哪条通道。关阀、结算的语义完全不同，必须记住
    let channel: ShowerChannel
    let project: ProjectAuthContext?
    /// 云端表才有：闲置多久自动关（秒）。0 = 服务端没给
    let autoDisConSec: Int

    var elapsedSeconds: Int {
        // ⚠️ 走**持久化**的开阀时间戳：App 被杀/切后台被回收后重新打开，
        // 计时必须接着走，不能从 0 重来（否则用户以为刚开的阀）。
        // 对照 Android `ShowerController.elapsedSeconds`，那边也是纯读 Prefs。
        let ms = Prefs.startedAt(snCode)
        if ms > 0 {
            return max(0, Int((Int64(Date().timeIntervalSince1970 * 1000) - ms) / 1000))
        }
        return max(0, Int(Date().timeIntervalSince(startedAt)))
    }

    /// 自动关停倒计时（秒）。没有这个配置时是 0，界面不显示那一行。
    ///
    /// ⚠️ 读的是持久化的**截止时间戳**，不是「每秒减一」的本地计数 ——
    /// 后者会因为计时器被系统挂起而越走越偏，切后台再回来就对不上了。
    var autoDisConRemain: Int { channel.usesAppAutoClose ? Prefs.autoDisconRemain(snCode) : 0 }
}

/// 开阀失败的类型 —— 对照 Android 的 `ShowerErrorKind`。
///
/// 只有 `.serverRejected` 才可能和「欠费」有关，才该引导用户去补扣。
enum ShowerErrorKind {
    case serverRejected
    case other
}

/// 自动关停提示（对照 Android 的 `showAutoCloseDialog`）
struct AutoCloseNotice {
    let deviceName: String
    let elapsedSeconds: Int
    var consumed: Double?
    var loading: Bool
}

/// 开阀 / 关阀 / 结算的**业务编排**。
///
/// ## 两条通道是独立的路
///
/// - `tcpDevice/*`：云端把指令推给设备，要求设备自带 4G
/// - `bluetooth/*`：**手机当网关**，服务端只下发费率包，阀由手机写进设备
///
/// 对蓝牙表调 `tcpDevice` 必然回 `306 设备不在线`。所以入口先按
/// `device.needsBluetoothControl || Prefs.isBleDevice(sn)` 分流，
/// 剩下的按普通表试云端；万一回 306 再**问用户**要不要改用蓝牙
/// （服务端不提供可靠的区分字段，只有站在设备旁的人知道答案）。
@MainActor
final class ShowerFlow: ObservableObject {

    // MARK: - 对外状态

    @Published private(set) var activeOrder: ActiveOrder? {
        didSet {
            guard workScope.isCurrent else { return }
            AppLog.shared.i("当前订单写入：\(activeOrder?.snCode ?? "无")，订单=\(activeOrder?.orderNo ?? "无")")
            if oldValue?.orderNo != activeOrder?.orderNo || oldValue?.snCode != activeOrder?.snCode {
                setUsePageVisible(activeOrder != nil, reason: "订单切换")
            }
            if oldValue?.snCode != activeOrder?.snCode {
                liveConsumed = nil
                didFireAutoClose = false
                pendingAutoClose = false
            }
            if let order = activeOrder {
                persist(order)
            } else if let old = oldValue {
                clearDeviceState(old.snCode)
            }
        }
    }
    @Published private(set) var usePageVisible = false
    func setUsePageVisible(_ visible: Bool, reason: String) {
        let target = visible && activeOrder != nil
        guard usePageVisible != target else { return }
        usePageVisible = target
        AppLog.shared.i("使用页显示=\(target)，原因=\(reason)，设备=\(activeOrder?.snCode ?? "无")")
    }
    /// 已落盘、但当前**没进入使用页**的订单（App 重启 / 在别处开的阀）。
    ///
    /// 首页那张「使用中的设备」卡片读它 —— 对照 Android：
    /// `activeOrders` 列表才是「有没有在用水」的事实来源，
    /// 内存里的 `isShowering` 只表示「界面是不是停在使用页」。
    @Published private(set) var restoredOrders: [ActiveOrderRecord] = []
    /// 「正在开启」弹窗是否显示
    @Published private(set) var isStarting = false
    private var openingOccupied = false
    /// 开启进度文案（蓝牙表要好几步，不给进度用户会以为卡死）
    @Published private(set) var openingText = ""
    /// 开阀失败文案（非 nil 就弹窗）
    @Published var errorMessage: String? {
        didSet { if errorMessage == nil { errorKind = .other } }
    }
    /// 失败原因分类：服务端明确拒绝 vs 其它（网络/本地校验/结果未知）
    @Published private(set) var errorKind: ShowerErrorKind = .other
    /// 306 之后要问用户「要不要改用蓝牙」
    @Published var bleConfirmDevice: DeviceInfo?
    /// 蓝牙实测处于占用态且已装「忽略蓝牙占用」插件时，直接弹出二次确认框
    @Published var forceReplaceConfirmDevice: DeviceInfo?
    private var bleOccupiedSn: Set<String> = []
    /// 轻提示
    @Published var toast: String? {
        didSet { toastRevision = UUID() }
    }
    @Published private(set) var toastRevision = UUID()
    @Published private(set) var isStopping = false
    @Published private(set) var lastConsumeYuan: Double?
    @Published private(set) var settlementRevision = 0
    @Published private(set) var billSourceRevision = 0
    // WidgetKit ticks from the persisted start date. Ignore the in-app timer's display updates.
    private(set) lazy var widgetUpdates: AnyPublisher<Void, Never> = Publishers.MergeMany([
        $activeOrder.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        $restoredOrders.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        $deviceOwner.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        $isStarting.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        $isStopping.dropFirst().map { _ in () }.eraseToAnyPublisher()
    ])
    .throttle(for: .milliseconds(300), scheduler: RunLoop.main, latest: true)
    .receive(on: RunLoop.main)
    .eraseToAnyPublisher()
    /// 自动关停弹窗
    @Published var autoClose: AutoCloseNotice?
    /// MQTT 推来的消费金额（元）。nil = 还没收到；使用中没有实时扣费推送。
    ///
    /// 对照 Android `handleMqttMessage` 保留展示更新，**不参与结算**。
    /// 服务端仅在订单结束时推送消费数据，不能据此承诺使用中实时金额。
    @Published private(set) var liveConsumed: Double?

    let ble = BleSession()
    /// MQTT 只是加速器：连不上就安静降级，绝不阻断开阀（Android 同）
    private let mqtt = MqttClient()

    // MARK: - 内部

    private var timer: Timer?
    private let workScope = SessionWorkScope()
    weak var deductService: DeductService?
    /// 关阀后要断开重连做结算，必须记住当时的 peripheral / central
    private var currentPeripheral: CBPeripheral?
    private var currentCentral: CBCentralManager?
    private var didFireAutoClose = false
    private var pendingAutoClose = false
    private var controlGate = DeviceControlGate()
    private var connectedBleSn: String?
    private var confirmedBleStart: Int64?
    private var latestClosedOrders: [String: PendingSettlement] = [:]
    /// 设备本地状态变化后，之前发出的占用查询不再有写回资格。
    private var deviceRevisions: [String: UInt64] = [:]
    var controlBusy: Bool { controlGate.isBusy }

    private func beginControl() -> UUID? {
        guard workScope.isCurrent else { return nil }
        guard let token = controlGate.begin() else {
            toast = "正在操作，请稍候"
            return nil
        }
        return token
    }

    init() {
        ble.operationAllowed = { [weak self] in self?.workScope.isCurrent == true }
        restoredOrders = ActiveOrderStore.all()
        if !restoredOrders.isEmpty {
            AppLog.shared.i("启动时发现 \(restoredOrders.count) 条活跃订单：\(restoredOrders.map(\.snCode).joined(separator: ","))")
        }
    }

    // MARK: - 持久化

    /// 落盘当前订单 —— 对照 Android `ShowerController.ensureActiveOrder` 下的那一套。
    ///
    /// ⚠️ 顺序有讲究：**先把计时写进去，再写订单**。反过来的话会出现
    /// 「订单在、计时为 0」的中间态，卡片会显示 00:00 并从零开始走秒。
    private func persist(_ order: ActiveOrder) {
        guard workScope.isCurrent else { return }
        deviceRevisions[order.snCode, default: 0] &+= 1
        if Prefs.startedAt(order.snCode) <= 0 {
            Prefs.setStartedAt(order.snCode, Int64(Date().timeIntervalSince1970 * 1000))
        }
        if !order.channel.usesAppAutoClose {
            Prefs.clearAutoDiscon(order.snCode)
        } else if order.autoDisConSec > 0, Prefs.autoDisconRemain(order.snCode) <= 0 {
            Prefs.setAutoDisconRemain(order.snCode, seconds: order.autoDisConSec)
        }
        if ActiveOrderStore.find(order.snCode) != nil {
            // ⚠️ 已有记录时**不能整条覆盖**：`orderNo` 是轮询/恢复才补上的，
            // 覆盖成空串之后关阀、结算全都问不出这一单。
            // （对照 Android `ensureActiveOrder`：「有则不动，无则加入」）
            if !order.orderNo.isEmpty {
                ActiveOrderStore.updateOrderNo(snCode: order.snCode, orderNo: order.orderNo)
            }
        } else {
            ActiveOrderStore.upsert(ActiveOrderRecord(
                snCode: order.snCode,
                orderNo: order.orderNo,
                deviceName: order.device.displayName,
                deviceMac: order.device.macAddress ?? order.snCode,
                deviceEmoji: order.device.typeEmoji,
                preDeduct: order.preDeductMoney ?? 0,
                isBluetooth: order.channel == .ble,
                projectId: order.project?.projectId,
                projectAccountId: order.project?.accountId,
                authOwner: order.project?.owner
            ))
        }
        ActiveOrderStore.update { records in
            if let index = records.firstIndex(where: { $0.snCode == order.snCode }) {
                records[index].isBluetooth = order.channel == .ble
                if let project = order.project {
                    records[index].projectId = project.projectId
                    records[index].projectAccountId = project.accountId
                    records[index].authOwner = project.owner
                }
                // 同时修正旧版本保存的 0，避免使用页已正确而小组件仍显示 0.00。
                records[index].preDeduct = order.preDeductMoney ?? 0
            }
        }
        if order.channel == .ble {
            Prefs.markBleDevice(order.snCode)
            BleRecoveryStore.save(BleRecoveryRecord(owner: AppNotifications.accountKey,
                snCode: order.snCode, orderNo: order.orderNo, startedAt: Prefs.startedAt(order.snCode),
                protocolType: order.protocolType, randomNumber: order.randomNumber, consumeDate: order.consumeDate))
        }
        restoredOrders = ActiveOrderStore.all()
        // 使用中通知：同一 identifier 重复 add 只会替换，不会刷屏
        AppNotifications.shared.inUse(device: order.device.displayName, snCode: order.snCode,
                                      orderNo: order.orderNo, startedAt: Prefs.startedAt(order.snCode))
        // 立刻给这一单起监控（Android 在 enterShowerState 里启动 ShowerWatchService）
        startOrderWatch()
    }

    /// 清掉这台设备的本地使用状态
    private var completedNotificationTargets: [DeviceNotificationTarget] = []
    private func clearDeviceState(_ snCode: String) {
        guard workScope.isCurrent else { return }
        if let record = ActiveOrderStore.find(snCode), Prefs.startedAt(snCode) > 0 {
            if let account = try? ProjectAuthRepository.defaultContext(),
               record.authOwner == account.owner, record.projectId == account.projectId,
               record.projectAccountId == account.accountId {
                AutoDeductOrderStore.remember(owner: account.owner, orderNo: record.orderNo)
            }
            completedNotificationTargets.append(DeviceNotificationTarget(accountKey: AppNotifications.accountKey,
                snCode: snCode, orderNo: record.orderNo, startedAt: Prefs.startedAt(snCode)))
            completedNotificationTargets = Array(completedNotificationTargets.suffix(32))
        }
        deviceRevisions[snCode, default: 0] &+= 1
        // 不 cancel：此处也可能由监控任务自身调用，它后面仍须完成结算。
        // 先撤销身份，旧任务返回时不能再次处理或移除新的监控任务。
        watchTokens[snCode] = nil
        watchTasks[snCode] = nil
        deviceOwner[snCode] = true
        AppNotifications.shared.clearInUse(snCode: snCode)
        ActiveOrderStore.finish(snCode)
        BleRecoveryStore.remove(snCode: snCode)
        Prefs.setStartedAt(snCode, 0)
        Prefs.clearAutoDiscon(snCode)
        restoredOrders = ActiveOrderStore.all()
    }

    /// 服务端/设备确认这台**已经结束**，而本地还留着记录（自动关停、被外部关掉）。
    ///
    /// 专供「没走 `close()` 的结束路径」使用 —— Android 那边的 `markFinished`。
    /// 不调它的话卡片会一直卡在「使用中」。
    func markFinished(_ snCode: String) {
        guard !snCode.isEmpty else { return }
        clearDeviceState(snCode)
    }

    /// 关阀**没成功**时把刚清掉的本地状态放回去（对照 Android `restoreActiveOrder`）
    func restoreActiveOrder(snCode: String, orderNo: String, startedAtMs: Int64) {
        guard workScope.isCurrent else { return }
        guard !snCode.isEmpty else { return }
        if startedAtMs > 0 { Prefs.setStartedAt(snCode, startedAtMs) }
        if ActiveOrderStore.find(snCode) == nil {
            ActiveOrderStore.upsert(ActiveOrderRecord(
                snCode: snCode,
                orderNo: orderNo,
                deviceName: Prefs.lastDeviceName,
                deviceMac: Prefs.lastDeviceMac,
                deviceEmoji: Prefs.lastDeviceEmoji,
                preDeduct: Prefs.lastDeviceWithholdMoney
            ))
        }
        restoredOrders = ActiveOrderStore.all()
    }

    // MARK: - 开阀

    /// 统一入口：自动决定走云端还是蓝牙。
    ///
    /// ## 允许多单同时存在
    ///
    /// 对照 Android：活跃订单是**列表**，一个账号可以同时开着两台设备
    /// （比如边洗衣服边接水）。`activeOrder` 只表示「使用页当前显示哪一单」，
    /// 其它单继续留在 `ActiveOrderStore` 里，首页照样能看到、能恢复。
    func open(device: DeviceInfo, peripheral: CBPeripheral?, central: CBCentralManager?,
              allowAutoDeduct: Bool = false, forceReplace: Bool = false) async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) {
                await self.open(device: device, peripheral: peripheral, central: central,
                                allowAutoDeduct: allowAutoDeduct, forceReplace: forceReplace)
            }
            return
        }
        guard let token = beginControl() else { return }
        isStarting = true
        errorMessage = nil
        openingOccupied = false
        defer { isStarting = false; openingText = ""; controlGate.finish(token) }
        await performOpen(device: device, peripheral: peripheral, central: central,
                          allowNewOrder: true, allowAutoDeduct: allowAutoDeduct, forceReplace: forceReplace)
        if workScope.isCurrent, let message = errorMessage {
            AppNotifications.shared.openProblem(device: device.displayName, snCode: device.snCode ?? "",
                                                reason: message, occupied: openingOccupied)
        }
    }

    private func performOpen(device: DeviceInfo, peripheral: CBPeripheral?, central: CBCentralManager?,
                             allowNewOrder: Bool, allowAutoDeduct: Bool = false, forceReplace: Bool = false) async {
        guard workScope.isCurrent else { return }

        let sn = device.snCode ?? ""
        // 同一台设备不重复开：已经在用就直接回使用页
        if let current = activeOrder, current.snCode == sn {
            return
        }
        guard !sn.isEmpty else {
            errorMessage = "设备信息不完整，请刷新"
            return
        }

        if allowNewOrder, allowAutoDeduct {
            guard await autoDeductBeforeOpening(device, snCode: sn), workScope.isCurrent else { return }
        }

        // ① 服务端标记 ② 用户上次确认过这台要蓝牙 ③ 待确认蓝牙会话；绝不把 4G 云端表导向蓝牙强制关阀
        let authOwner = ProjectAuthContext.owner(userId: Session.shared.userId, projectId: Session.shared.projectId,
                                                  accountId: Session.shared.accountId)
        let awaitingConfirmation = BleRecoveryStore.candidate(owner: AppNotifications.accountKey, authOwner: authOwner,
                                                               snCode: sn) != nil
        if device.needsBluetoothControl || Prefs.isBleDevice(sn) || awaitingConfirmation {
            await openBle(device, peripheral: peripheral, central: central,
                          allowNewOrder: allowNewOrder, forceReplace: forceReplace)
        } else if forceReplace {
            errorMessage = "仅蓝牙水表支持强制结束当前用水"
        } else {
            await openCloud(device, allowNewOrder: allowNewOrder)
        }
    }

    private func autoDeductBeforeOpening(_ device: DeviceInfo, snCode: String) async -> Bool {
        guard let deductService, let account = try? ProjectAuthRepository.defaultContext(),
              InstalledPlugins.isInstalled(InstalledPlugins.autoDeductID),
              ActiveOrderStore.all().isEmpty else { return true }
        InstalledPlugins.ensureInstalledAutoDeductInitialized(owner: account.owner)
        guard InstalledPlugins.isAutoDeductEnabled(owner: account.owner) else { return true }
        // 代扣接口按登录默认项目工作。
        guard (try? await ProjectAuthRepository.context(snCode: snCode, device: device)) == account,
              workScope.isCurrent else { return true }

        openingText = "正在核对未支付账单…"
        let result = await deductService.autoDeductUnpaid(owner: account.owner) {
            self.workScope.isCurrent && InstalledPlugins.isInstalled(InstalledPlugins.autoDeductID) &&
                InstalledPlugins.isAutoDeductEnabled(owner: account.owner)
        }
        guard workScope.isCurrent else { return false }
        if let message = result.message { toast = message }
        return result.canOpen
    }

    /// 用户在「尝试蓝牙开启？」里点了确认
    func confirmBleOpen() async {
        guard workScope.isCurrent else { return }
        guard let device = bleConfirmDevice else { return }
        bleConfirmDevice = nil
        Prefs.markBleDevice(device.snCode ?? "")
        await open(device: device, peripheral: cachedPeripheral(device.snCode ?? ""), central: cachedCentral())
    }

    func dismissBleConfirm() {
        bleConfirmDevice = nil
    }

    func confirmForceReplace() async {
        guard workScope.isCurrent else { return }
        guard let device = forceReplaceConfirmDevice else { return }
        forceReplaceConfirmDevice = nil
        let sn = device.snCode ?? ""
        await open(device: device, peripheral: cachedPeripheral(sn), central: cachedCentral(),
                   allowAutoDeduct: true, forceReplace: true)
    }

    func dismissForceReplace() {
        forceReplaceConfirmDevice = nil
    }

    func clearError() {
        errorMessage = nil
        errorKind = .other
    }

    // MARK: 云端通道

    private func openCloud(_ device: DeviceInfo, allowNewOrder: Bool) async {
        let sn = device.snCode ?? ""
        openingText = "正在确认设备是否开启，请稍候"
        let project: ProjectAuthContext
        do {
            project = try await ProjectAuthRepository.context(snCode: sn, device: device)
        } catch {
            guard workScope.isCurrent else { return }
            errorMessage = LoginFeedback.message(error, fallback: "设备账户不可用")
            return
        }

        AppLog.shared.i("=== 云端开阀 \(device.displayName)（sn=\(sn)）===")

        // 旧版 MQTT 推送没有可核对的项目字段。其他项目的订单和金额以请求结果为准。
        liveConsumed = nil
        if project.projectId == Session.shared.projectId {
            await mqtt.connect(phone: Session.shared.telephone) { [weak self] payload in
                self?.handleMqtt(payload)
            }
        } else {
            mqtt.disconnect()
        }

        guard workScope.isCurrent else { return }
        let outcome = await CloudShower.open(snCode: sn, allowNewOrder: allowNewOrder,
                                     expectedOrderNo: allowNewOrder ? nil : ActiveOrderStore.find(sn)?.orderNo,
                                     project: project)
        guard workScope.isCurrent else { return }
        switch outcome {
        case let .opened(orderNo, consumeDate, autoDisCon, pre):
            rememberDevice(device, project: project)
            activeOrder = ActiveOrder(
                device: device,
                snCode: sn,
                orderNo: orderNo,
                consumeDate: consumeDate,
                protocolType: "",
                randomNumber: "",
                startedAt: startDate(sn),
                preDeductMoney: displayPreDeduct(device, response: pre),
                channel: .cloud,
                project: project,
                autoDisConSec: autoDisCon
            )
            startTimer()
            AppLog.shared.i("✅ 云端开阀成功 orderNo=\(orderNo) autoDisCon=\(autoDisCon)s")

        case let .resumed(orderNo, pre):
            rememberDevice(device, project: project)
            activeOrder = ActiveOrder(
                device: device,
                snCode: sn,
                orderNo: orderNo,
                consumeDate: "",
                protocolType: "",
                randomNumber: "",
                startedAt: startDate(sn),
                preDeductMoney: displayPreDeduct(device, response: pre),
                channel: .cloud,
                project: project,
                autoDisConSec: 0
            )
            startTimer()

        case .inUseByOthers:
            mqtt.disconnect()
            if !allowNewOrder && ActiveOrderStore.find(sn) == nil {
                restoredOrders = ActiveOrderStore.all()
                deviceOwner[sn] = false
                settlementRevision += 1
                toast = "原订单已结束，设备当前被他人使用"
            } else {
                openingOccupied = true
                errorMessage = "该设备正在被他人使用"
            }

        case .deviceOffline:
            // 只有站在设备旁的人知道这台是不是蓝牙表 —— 必须问
            // （这次的 MQTT 用不上了，改蓝牙后是设备直连）
            mqtt.disconnect()
            bleConfirmDevice = device

        case let .rejected(msg):
            // 服务端明确拒绝：可能是欠费，弹窗里给「立即补扣」入口
            mqtt.disconnect()
            errorKind = project.projectId == Session.shared.projectId ? .serverRejected : .other
            errorMessage = msg

        case let .failed(msg):
            mqtt.disconnect()
            if !allowNewOrder && ActiveOrderStore.find(sn) == nil {
                restoredOrders = ActiveOrderStore.all()
                deviceOwner.removeValue(forKey: sn)
                settlementRevision += 1
                toast = msg
            } else {
                errorKind = .other
                errorMessage = msg
            }
        }
    }

    // MARK: 蓝牙通道

    private func openBle(_ device: DeviceInfo, peripheral: CBPeripheral?, central: CBCentralManager?,
                         allowNewOrder: Bool, forceReplace: Bool = false) async {
        guard let peripheral, let central else {
            errorMessage = "未找到设备，请重新扫描"
            return
        }
        let sn = device.snCode ?? ""
        let project: ProjectAuthContext
        do {
            project = try await ProjectAuthRepository.context(snCode: sn, device: device)
        } catch {
            guard workScope.isCurrent else { return }
            errorMessage = LoginFeedback.message(error, fallback: "设备账户不可用")
            return
        }
        guard workScope.isCurrent else { return }
        currentPeripheral = peripheral
        currentCentral = central
        AppLog.shared.i("=== 蓝牙开阀 \(device.displayName)（sn=\(sn)）===")

        // 1. 连接
        openingText = "正在连接设备…"
        confirmedBleStart = nil
        guard await ble.connect(peripheral: peripheral, using: central) else {
            connectedBleSn = nil
            errorMessage = ble.statusText
            return
        }
        connectedBleSn = sn
        guard workScope.isCurrent else { return }

        // 2. 读状态
        openingText = "正在读取设备状态…"
        guard var st = await ble.query() else {
            ble.disconnect()
            errorMessage = "设备无响应（状态帧读取失败），请靠近设备后重试"
            return
        }

        // 身份核对：状态帧自报的 MAC 必须和要开的那台一致
        guard workScope.isCurrent else { return }
        let expectMac = device.connectMac
        guard !st.mac.isEmpty, !expectMac.isEmpty,
              st.mac.caseInsensitiveCompare(expectMac) == .orderedSame else {
            ble.disconnect()
            errorMessage = "设备不匹配，请重新扫描"
            AppLog.shared.e("设备身份不匹配：期望 \(expectMac)，实际 \(st.mac)")
            return
        }

        let candidate = BleRecoveryStore.candidate(owner: AppNotifications.accountKey, authOwner: project.owner, snCode: sn)
        if st.isIdle, let candidate {
            if !candidate.consumeDate.isEmpty {
                AppLog.shared.i("蓝牙待确认订单回空闲，补报失败释放预扣：sn=\(sn)")
                await reportFailConsumeDate(candidate.consumeDate, project: project)
            }
            BleRecoveryStore.remove(snCode: sn)
        }
        if st.hasPendingSettle, candidate != nil, !forceReplace {
            ble.disconnect()
            if InstalledPlugins.isInstalled(InstalledPlugins.bleIgnoreOccupiedID) {
                Prefs.markBleDevice(sn)
                bleOccupiedSn.insert(sn)
                deviceOwner[sn] = false
                forceReplaceConfirmDevice = device
            } else {
                errorMessage = "开启状态未确认，请在官方 App 核对原订单"
            }
            return
        }

        func queryWithRetry() async -> DeviceState? {
            for qAttempt in 1...3 {
                guard workScope.isCurrent else { return nil }
                if let q = await ble.query(timeout: 4),
                   !q.mac.isEmpty,
                   q.mac.caseInsensitiveCompare(expectMac) == .orderedSame {
                    return q
                }
                if qAttempt < 3 { try? await Task.sleep(nanoseconds: 600_000_000) }
            }
            return nil
        }

        func reconnectAndQuery(waitForValveClose: Bool) async -> DeviceState? {
            ble.disconnect()
            try? await Task.sleep(nanoseconds: 600_000_000)
            var latest: DeviceState?
            for _ in 1...3 {
                guard workScope.isCurrent else { return nil }
                if await ble.connect(peripheral: peripheral, using: central) {
                    connectedBleSn = sn
                    if let next = await queryWithRetry() {
                        latest = next
                        if waitForValveClose, next.state == 1 {
                            for _ in 1...4 {
                                try? await Task.sleep(nanoseconds: 600_000_000)
                                guard workScope.isCurrent else { return nil }
                                guard let again = await ble.query(timeout: 4),
                                      again.mac.caseInsensitiveCompare(expectMac) == .orderedSame else { continue }
                                latest = again
                                if again.state != 1 { return again }
                            }
                        }
                        return latest
                    }
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            return latest
        }

        if st.hasPendingSettle, !forceReplace {
            let record = ActiveOrderStore.find(sn)
            if let record, !record.orderNo.isEmpty {
                let observed = await CloudShower.queryOrderNo(snCode: sn, project: project)
                guard workScope.isCurrent else { return }
                guard BleSettlementCleanup.canSettlePendingOrder(localOrderNo: record.orderNo, serverOrderNo: observed) else {
                    ble.disconnect()
                    errorMessage = "无法确认设备上的原账单，请在官方 App 核对"
                    return
                }
            }
            openingText = "正在结清上一笔遗留账单…"
            AppLog.shared.i("蓝牙设备有遗留未结算数据（state=\(st.state)），先补结算")
            let settled = await settlePendingRecords(
                expectedMac: st.mac,
                protocolType: st.protocolType,
                randomNumber: st.randomNumber,
                deviceName: device.displayName,
                orderNo: record?.orderNo ?? "",
                consumeDate: "",
                project: project
            )
            ble.disconnect()
            guard workScope.isCurrent else { return }
            guard settled.uploadAccepted else {
                errorMessage = "设备有未结算记录，自动补结算失败，请稍后重试"
                return
            }
            guard settled.recordCleared else {
                errorMessage = "账单已结清，设备清理未确认，请靠近后重试"
                return
            }
            bleOccupiedSn.remove(sn)
            if let record {
                let startedAt = Prefs.startedAt(sn)
                let elapsed = startedAt > 0 ? Int((Int64(Date().timeIntervalSince1970 * 1000) - startedAt) / 1000) : 0
                let pending = recordClosedOrder(snCode: sn, orderNo: record.orderNo, startedAt: startedAt,
                    deviceName: record.deviceName, elapsed: elapsed, project: project)
                if let amount = settled.amount, amount.isFinite, amount > 0 {
                    Prefs.recordConsume(sn, amount: amount, atMs: pending.consumptionTime)
                    PendingSettlementStore.clear(pending)
                }
                markFinished(sn)
                settlementRevision += 1
                billSourceRevision += 1
            }
            if !allowNewOrder {
                if let amount = settled.amount, amount.isFinite, amount > 0 {
                    toast = "设备已关闭，本次消费 \(MoneyFormat.withSymbol(amount))"
                } else {
                    toast = "设备已关闭，遗留账单已结清"
                }
                return
            }
            openingText = ""
            toast = "上笔账单已结清，请重新开启"
            return
        }
        if !st.isIdle {
            let rec = ActiveOrderStore.find(sn)
            let expected = candidate?.orderNo ?? rec?.orderNo ?? ""
            let localOwnedRecord = rec != nil && (rec?.authOwner == nil || rec?.authOwner == project.owner) && Prefs.startedAt(sn) > 0
            if !forceReplace, !st.hasPendingSettle, (!expected.isEmpty || localOwnedRecord) {
                if !expected.isEmpty {
                    let ownedOrderNo = await CloudShower.queryOrderNo(snCode: sn, project: project)
                    guard workScope.isCurrent else { return }
                    if !ownedOrderNo.isEmpty {
                        let confirmed = candidate.map { $0.canConfirmOpen(project: project, serverOrderNo: ownedOrderNo) }
                            ?? (ownedOrderNo == expected)
                        guard confirmed else {
                            ble.disconnect()
                            if !allowNewOrder {
                                markFinished(sn)
                                toast = "原订单已被替换，请核对设备"
                            } else {
                                errorMessage = "无法确认设备仍是原订单，请在官方 App 核对"
                            }
                            return
                        }
                    } else if candidate != nil {
                        ble.disconnect()
                        if InstalledPlugins.isInstalled(InstalledPlugins.bleIgnoreOccupiedID) {
                            Prefs.markBleDevice(sn)
                            bleOccupiedSn.insert(sn)
                            deviceOwner[sn] = false
                            forceReplaceConfirmDevice = device
                        } else {
                            errorMessage = "无法确认设备仍是原订单，请在官方 App 核对"
                        }
                        return
                    }
                }
                AppLog.shared.i("蓝牙设备已在用水（state=\(st.state)），判定为恢复，直接进入使用页")
                bleOccupiedSn.remove(sn)
                deviceOwner[sn] = true
                let recovery = candidate ?? BleRecoveryStore.read(owner: AppNotifications.accountKey, snCode: sn,
                    orderNo: rec?.orderNo ?? "", startedAt: Prefs.startedAt(sn))
                if let candidate {
                    Prefs.setStartedAt(sn, candidate.startedAt)
                } else if Prefs.startedAt(sn) <= 0 {
                    Prefs.setStartedAt(sn, Int64(Date().timeIntervalSince1970 * 1000))
                }
                confirmedBleStart = Prefs.startedAt(sn)
                rememberDevice(device, project: project)
                activeOrder = ActiveOrder(
                    device: device,
                    snCode: sn,
                    orderNo: expected,
                    consumeDate: recovery?.consumeDate ?? "",
                    protocolType: st.protocolType,
                    randomNumber: st.randomNumber,
                    startedAt: startDate(sn),
                    preDeductMoney: displayPreDeduct(device),
                    channel: .ble,
                    project: project,
                    autoDisConSec: 0
                )
                startTimer()
                return
            }
            if allowNewOrder, forceReplace {
                guard InstalledPlugins.isInstalled(InstalledPlugins.bleIgnoreOccupiedID) else {
                    ble.disconnect()
                    errorMessage = "请先在插件管理里安装「抢占开阀（开发中）」，再结束当前用水"
                    return
                }
                if !st.hasPendingSettle {
                    openingText = "正在关闭当前用水阀门…"
                    AppLog.shared.w("蓝牙强制换单：设备 state=\(st.state)，先发 0x22 结束当前用水")
                    let closed = await ble.closeValve()
                    guard workScope.isCurrent else { return }
                    guard closed.waterStopped else {
                        ble.disconnect()
                        errorMessage = "未能结束当前用水，请靠近设备重试"
                        return
                    }
                    openingText = "正在确认设备关阀状态…"
                    guard let afterClose = await reconnectAndQuery(waitForValveClose: true) else {
                        ble.disconnect()
                        errorMessage = "已结束当前用水，但重连设备无响应，请稍后重试"
                        return
                    }
                    st = afterClose
                    AppLog.shared.i("蓝牙强制换单：关阀重连后设备 state=\(st.state)")
                }
                var uploadedPendingRecord = false
                if st.hasPendingSettle {
                    openingText = "正在清理设备上一笔记录…"
                    AppLog.shared.i("蓝牙强制换单：关阀后设备处于待结算态（state=\(st.state)），执行采集清理")
                    let settled = await settlePendingRecords(
                        expectedMac: st.mac,
                        protocolType: st.protocolType,
                        randomNumber: st.randomNumber,
                        deviceName: device.displayName,
                        orderNo: "",
                        consumeDate: "",
                        project: project
                    )
                    guard workScope.isCurrent else { return }
                    guard settled.uploadAccepted else {
                        ble.disconnect()
                        errorMessage = "已关闭阀门，但清理设备上一笔记录失败，请稍后重试"
                        return
                    }
                    uploadedPendingRecord = true
                    guard settled.recordCleared else {
                        ble.disconnect()
                        errorMessage = "已关闭阀门并上传记录，但设备清理未确认，请靠近后重试"
                        return
                    }
                    openingText = "正在重新连接设备…"
                    guard let afterSettle = await reconnectAndQuery(waitForValveClose: false) else {
                        ble.disconnect()
                        errorMessage = "已结束当前用水并结清记录，但重新连接失败，请再次点击开始"
                        return
                    }
                    st = afterSettle
                    AppLog.shared.i("蓝牙强制换单：清理记录重连后设备 state=\(st.state)")
                }
                guard st.isIdle else {
                    ble.disconnect()
                    errorMessage = st.state == 1
                        ? "已发送关阀指令，但阀门仍在开启状态（可能处于设备保护期），请稍后重试"
                        : "已发送关阀指令，但设备尚未回到空闲（状态码 \(st.state)），请稍后重试"
                    return
                }
                if let candidate {
                    if !uploadedPendingRecord, !candidate.consumeDate.isEmpty {
                        await reportFailConsumeDate(candidate.consumeDate, project: project)
                    }
                    BleRecoveryStore.remove(snCode: sn)
                }
                bleOccupiedSn.remove(sn)
                deviceOwner[sn] = true
                AppLog.shared.w("蓝牙强制换单：设备已确认空闲（state=0），开始正常开阀")
            } else {
                ble.disconnect()
                Prefs.markBleDevice(sn)
                bleOccupiedSn.insert(sn)
                deviceOwner[sn] = false
                if InstalledPlugins.isInstalled(InstalledPlugins.bleIgnoreOccupiedID) {
                    forceReplaceConfirmDevice = device
                } else {
                    openingOccupied = true
                    errorMessage = "设备当前不可用，请稍后重试"
                }
                return
            }
        }
        bleOccupiedSn.remove(sn)

        if let record = ActiveOrderStore.find(sn) {
            let startedAt = Prefs.startedAt(sn)
            let elapsed = startedAt > 0 ? Int((Int64(Date().timeIntervalSince1970 * 1000) - startedAt) / 1000) : 0
            _ = recordClosedOrder(snCode: sn, orderNo: record.orderNo, startedAt: startedAt,
                deviceName: record.deviceName, elapsed: elapsed, project: project)
            markFinished(sn)
        }
        guard allowNewOrder else {
            ble.disconnect()
            toast = "设备已关闭"
            return
        }

        func failMsg(_ reason: String) -> String {
            forceReplace ? "已结束当前用水，但本次开启失败：\(reason)" : reason
        }

        // 3. 向云端申请费率包
        openingText = "正在向云端申请费率…"
        guard let deviceId = device.deviceId.map(String.init) else {
            ble.disconnect()
            errorMessage = failMsg("设备信息不完整，请刷新")
            return
        }
        let xfModel = "0"
        let macType = BleSign.macType(type: st.devType, a1: st.a1)

        guard let signature = BleSign.signRateOrder(
            loginCode: Session.shared.loginCode,
            telephone: Session.shared.telephone,
            deviceId: deviceId,
            xfModel: xfModel,
            randomNumber: st.randomNumber
        ) else {
            ble.disconnect()
            errorMessage = failMsg("设备验证失败，请重新登录")
            return
        }

        let rateData: Data
        do {
            rateData = try await ApiClient.post("/order/downRate/bluetooth/rateOrder", form:
                BleRequestFields.rate(device: device, deviceId: deviceId, mac: expectMac,
                                      macType: macType, state: st, xfModel: xfModel, signature: signature),
                project: project, tag: "rateOrder")
        } catch {
            ble.disconnect()
            errorMessage = failMsg("申请费率失败：\(LoginFeedback.message(error))")
            return
        }

        let rateResp: APIResponse<BluetoothRateOrderData>
        guard workScope.isCurrent else { return }
        do {
            rateResp = try ApiClient.decode(BluetoothRateOrderData.self, from: rateData, path: "bluetoothRateOrder")
        } catch {
            ble.disconnect()
            errorMessage = failMsg("获取计费信息失败，请重试")
            return
        }

        guard let downHex = rateResp.data?.downData,
              let downBytes = BleFrame.fromHex(downHex),
              !downBytes.isEmpty
        else {
            ble.disconnect()
            errorMessage = failMsg(rateResp.displayMessage ?? "获取计费信息失败，请重试")
            return
        }
        AppLog.shared.i("云端下发费率包 \(downBytes.count)B")

        let resolvedOrderNo = rateResp.data?.resolvedOrderNo ?? ""
        // 先保留开阀候选。回执丢失时保留线索，仍不将设备标记为正在使用。
        let pendingStart = Int64(Date().timeIntervalSince1970 * 1000)
        BleRecoveryStore.save(BleRecoveryRecord(owner: AppNotifications.accountKey, snCode: sn,
            orderNo: resolvedOrderNo, startedAt: pendingStart,
            protocolType: st.protocolType, randomNumber: st.randomNumber, consumeDate: rateResp.data?.consumeDate ?? "",
            awaitingOpenConfirmation: true, projectId: project.projectId, accountId: project.accountId,
            authOwner: project.owner))
        // 4. 写入设备（真正开阀）
        openingText = "正在写入费率并开阀…"
        guard await ble.writeRate(downBytes) else {
            ble.disconnect()
            errorMessage = "开启结果未确认，请检查是否出水，勿重复开启"
            return
        }

        // 5. 记账
        guard workScope.isCurrent else { return }
        Prefs.setStartedAt(sn, pendingStart)
        confirmedBleStart = pendingStart
        rememberDevice(device, project: project)
        activeOrder = ActiveOrder(
            device: device,
            snCode: sn,
            orderNo: resolvedOrderNo,
            consumeDate: rateResp.data?.consumeDate ?? "",
            protocolType: st.protocolType,
            randomNumber: st.randomNumber,
            startedAt: startDate(sn),
            preDeductMoney: displayPreDeduct(device, response: rateResp.data?.preDeductYuan),
            channel: .ble,
            project: project,
            autoDisConSec: 0
        )
        startTimer()
        AppLog.shared.i("✅ 蓝牙开阀成功 orderNo=\(resolvedOrderNo)")
    }

    // MARK: - 关阀

    /// 关阀。
    ///
    /// ## 核心语义（对照 Android 的 `stopBleShower` / `stopShower`）
    ///
    /// **水确认关掉就立刻退出使用页**，结算在后台异步做，结果用 toast 告诉用户。
    ///
    /// 以前的实现把「关阀 + 重连 + 采集 + 上传」串成一整条 await 链，
    /// 任何一步失败或卡住，界面就停在「正在关闭…」——而用户看到的阀门其实早就关了。
    /// 这是真机上「一直卡住正在关闭」的直接原因，必须这样拆开。
    ///
    /// 只有**水可能还在流**时才留在页面（让用户能重试）。
    func close() async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) { await self.close() }
            return
        }
        guard let order = activeOrder, let token = beginControl() else { return }
        defer { controlGate.finish(token) }
        await performClose(order)
    }

    private func performClose(_ order: ActiveOrder) async {
        guard workScope.isCurrent else { return }
        isStopping = true
        defer { isStopping = false }
        let elapsed = order.elapsedSeconds
        let automatic = pendingAutoClose
        pendingAutoClose = false
        stopTimer()

        AppLog.shared.i("=== 开始关阀 \(order.snCode)，已用 \(order.elapsedSeconds)s，通道=\(order.channel) ===")

        switch order.channel {
        case .cloud:
            await closeCloud(order, elapsed: elapsed, automatic: automatic)
        case .ble:
            await closeBle(order, elapsed: elapsed, automatic: automatic)
        }

    }

    private func closeCloud(_ order: ActiveOrder, elapsed: Int, automatic: Bool) async {
        // 对照 Android 停止流程断开 MQTT；最终金额以结算查询为准。
        defer { mqtt.disconnect() }
        guard let project = order.project, ProjectAuthRepository.isCurrent(project) else {
            toast = "设备账户不可用，请刷新"
            startTimer()
            return
        }
        // ⚠️ orderNo 必须在关阀**之前**敲定：关阀成功后订单就没了，
        // `queryUsing` 再也问不出来，后面的结算只能退化成按时间窗猜账单。
        let resolved = await CloudShower.resolveOrderNo(snCode: order.snCode, project: project)
        guard workScope.isCurrent else { return }
        guard order.orderNo.isEmpty || resolved.isEmpty || resolved == order.orderNo else {
            toast = "订单状态已变化，请刷新"
            startTimer()
            return
        }
        let orderNo = resolved.isEmpty ? order.orderNo : resolved
        var settledOrder = order
        settledOrder.orderNo = orderNo
        let r = await CloudShower.close(snCode: order.snCode, orderNo: orderNo, project: project)
        guard workScope.isCurrent else { return }
        switch r {
        case .closed, .replaced:
            if settledOrder.orderNo.isEmpty {
                settledOrder.orderNo = ActiveOrderStore.find(order.snCode)?.orderNo ?? ""
            }
            let pending = recordClosedOrder(settledOrder, elapsed: elapsed)
            // 已留恢复记录，退出使用页后可继续异步结算。
            activeOrder = nil
            let replacementOwner = r.replacingOrderOwner
            if let replacementOwner { deviceOwner[order.snCode] = replacementOwner }
            toast = replacementOwner == nil ? "热水器已关闭" : "本次用水已结束"
            Task { await workScope.run(fallback: ()) {
                await self.settleCloud(pending, project: project, automatic: automatic && replacementOwner == nil,
                                       deviceStillOccupied: replacementOwner != nil)
            } }
        case .unconfirmed:
            // 没有证据 = 水可能还在流。留在页面让用户重试
            AppNotifications.shared.closeProblem(device: order.device.displayName, snCode: order.snCode)
            toast = "关闭结果未确认，设备可能仍在出水"
            startTimer()
        case let .failed(msg):
            AppNotifications.shared.closeProblem(device: order.device.displayName, snCode: order.snCode, reason: msg)
            toast = msg
            startTimer()
        }
    }

    /// 首页详情弹窗直接结束蓝牙用水（对照 Android `MainViewModel.stopDeviceFromHome`）
    func stopBleFromHome(device: DeviceInfo, peripheral: CBPeripheral?, central: CBCentralManager?) async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) {
                await self.stopBleFromHome(device: device, peripheral: peripheral, central: central)
            }
            return
        }
        let sn = device.snCode ?? ""
        guard !sn.isEmpty else { return }
        if activeOrder?.snCode == sn {
            await close()
            return
        }
        guard let record = ActiveOrderStore.find(sn) else {
            toast = "原订单已结束"
            return
        }
        guard let token = beginControl() else { return }
        defer { controlGate.finish(token) }
        guard let project = try? await ProjectAuthRepository.context(snCode: sn, device: device),
              workScope.isCurrent,
              record.authOwner == nil || record.authOwner == project.owner else {
            toast = "订单状态已变化，请刷新"
            return
        }
        let startedAt = Prefs.startedAt(sn)
        let recovery = BleRecoveryStore.read(owner: AppNotifications.accountKey, snCode: sn,
                                             orderNo: record.orderNo, startedAt: startedAt)
        if let peripheral { currentPeripheral = peripheral }
        if let central { currentCentral = central }
        let tempOrder = ActiveOrder(
            device: device,
            snCode: sn,
            orderNo: record.orderNo,
            consumeDate: recovery?.consumeDate ?? "",
            protocolType: recovery?.protocolType ?? "",
            randomNumber: recovery?.randomNumber ?? "",
            startedAt: startDate(sn),
            preDeductMoney: record.preDeduct,
            channel: .ble,
            project: project,
            autoDisConSec: 0
        )
        await performClose(tempOrder)
    }

    private func closeBle(_ order: ActiveOrder, elapsed: Int, automatic: Bool) async {
        // 当前使用页可能是 A，但最近一次连接尝试指向 B。写关阀前必须核对目标。
        let needsReconnect = connectedBleSn != order.snCode || ble.phase != .ready
        if needsReconnect {
            confirmedBleStart = nil
            let targetPeripheral = (connectedBleSn == order.snCode ? currentPeripheral : nil) ?? cachedPeripheral(order.snCode)
            let targetCentral = currentCentral ?? cachedCentral()
            guard let peripheral = targetPeripheral, let central = targetCentral,
                  await ble.connect(peripheral: peripheral, using: central) else {
                toast = "请靠近目标设备，扫描后重试关闭"
                if activeOrder?.snCode == order.snCode { startTimer() }
                return
            }
            currentPeripheral = peripheral
            currentCentral = central
            connectedBleSn = order.snCode
        }
        guard workScope.isCurrent else { return }
        guard let state = await ble.query(),
              !state.mac.isEmpty,
              state.mac.uppercased() == order.device.connectMac.uppercased() else {
            toast = "无法确认目标设备，请重新扫描后重试"
            if activeOrder?.snCode == order.snCode { startTimer() }
            return
        }
        guard workScope.isCurrent else { return }
        let confirmedConnection = confirmedBleStart == Prefs.startedAt(order.snCode) && Prefs.startedAt(order.snCode) > 0
        if !state.isIdle, !state.hasPendingSettle {
            if !confirmedConnection {
                if !order.orderNo.isEmpty {
                    let serverOrderNo = order.project != nil
                        ? await CloudShower.queryOrderNo(snCode: order.snCode, project: order.project)
                        : ""
                    guard workScope.isCurrent else { return }
                    if !serverOrderNo.isEmpty && serverOrderNo != order.orderNo {
                        ble.disconnect()
                        toast = "无法确认设备仍是原订单，请在官方 App 核对"
                        if activeOrder?.snCode == order.snCode { startTimer() }
                        return
                    }
                }
                let localRecord = ActiveOrderStore.find(order.snCode)
                guard localRecord != nil,
                      localRecord?.authOwner == nil || localRecord?.authOwner == order.project?.owner,
                      Prefs.startedAt(order.snCode) > 0 else {
                    ble.disconnect()
                    toast = "无法确认设备仍是原订单，请在官方 App 核对"
                    if activeOrder?.snCode == order.snCode { startTimer() }
                    return
                }
            }
            let result = await ble.closeValve()
            guard workScope.isCurrent else { return }
            guard result.waterStopped else {
                AppNotifications.shared.closeProblem(device: order.device.displayName, snCode: order.snCode,
                    reason: "关闭未确认，请靠近设备重试")
                toast = "关闭未确认，请靠近设备重试"
                AppLog.shared.w("蓝牙关阀未确认，保留使用页以便重试")
                if activeOrder?.snCode == order.snCode { startTimer() }
                return
            }
        }

        // 水已关：立刻退出使用页，剩下的结算在后台做
        let pending = recordClosedOrder(order, elapsed: elapsed)
        if activeOrder?.snCode == order.snCode { activeOrder = nil }
        else { markFinished(order.snCode) }
        didFireAutoClose = false
        toast = state.isIdle ? "热水器已关闭" : "阀门已关闭，正在结清设备记录…"
        // 界面已退出使用页，但控制锁继续覆盖重连、采集、上传、写回。
        // 新设备不能在这段时间复用同一个 BleSession。
        // 设备若已处于 state=3/6（超时自停留有待结算记录），也必须走 settleBle 采集上传并 0x86 释放设备，
        // 避免留下 state=3 阻塞后续使用。
        if state.isIdle {
            ble.disconnect()
            connectedBleSn = nil
            confirmedBleStart = nil
            currentPeripheral = nil
            currentCentral = nil
            finishWithAmount(nil, order: pending, automatic: automatic)
        } else {
            await settleBle(order, pending: pending, autoClosed: automatic)
        }
    }

    // MARK: - 结算

    /// 蓝牙结算（关阀之后调用，此时**已经不在使用页**）
    ///
    /// 六步里第 ② 步「断开重连」是关键：Android 端 2026-09-30 用同一笔订单实测对比过，
    /// 同一连接里「关阀后立刻采集」会被服务端判 226「加密校验失败」、账单停在 0.0；
    /// 断开重连后再采集才被接受。原因是重连后设备才给出新的 `randomNumber`，
    /// 而上传签名用的正是它。
    private func settleBle(_ order: ActiveOrder, pending: PendingSettlement, autoClosed: Bool = false) async {
        guard workScope.isCurrent else { return }

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "LinYuBleSettle") {
            let expired = bgTask
            bgTask = .invalid
            if expired != .invalid {
                UIApplication.shared.endBackgroundTask(expired)
            }
        }

        defer {
            ble.disconnect()
            connectedBleSn = nil
            confirmedBleStart = nil
            currentPeripheral = nil
            currentCentral = nil
            if bgTask != .invalid {
                let ended = bgTask
                bgTask = .invalid
                UIApplication.shared.endBackgroundTask(ended)
            }
        }

        guard let p = currentPeripheral, let central = currentCentral else {
            finishWithAmount(nil, order: pending, automatic: autoClosed)
            return
        }

        // ② 断开 → 冷却 → 重连（给设备从关阀落稳到待结算态留出窗口）
        ble.disconnect()
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard workScope.isCurrent else { return }

        var reconnected = await ble.connect(peripheral: p, using: central)
        if !reconnected {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard workScope.isCurrent else { return }
            reconnected = await ble.connect(peripheral: p, using: central)
        }
        guard reconnected else {
            AppLog.shared.w("结算重连失败")
            finishWithAmount(nil, order: pending, automatic: autoClosed)
            return
        }

        // ③ 重新读状态 —— 等设备从 state=1 落稳到待结算态并拿新 randomNumber / protocolType
        let st = await BleSettlementCleanup.waitForSettleState(
            isCurrent: { self.workScope.isCurrent },
            query: { await self.ble.query(timeout: 4) }
        )

        guard workScope.isCurrent else { return }
        guard let state = st, !state.mac.isEmpty,
              state.mac.caseInsensitiveCompare(order.device.connectMac) == .orderedSame else {
            AppLog.shared.w("结算重连后未确认目标设备状态，保留待对账")
            finishWithAmount(nil, order: pending, automatic: autoClosed)
            return
        }
        if state.isIdle {
            AppLog.shared.i("结算重连后设备已空闲，无需采集写回")
            finishWithAmount(nil, order: pending, automatic: autoClosed)
            return
        }
        guard state.hasPendingSettle else {
            AppLog.shared.w("结算重连后设备状态未进入待结算（state=\(state.state)），保留待对账")
            finishWithAmount(nil, order: pending, automatic: autoClosed)
            toast = "阀门已关闭，但设备记录未结清，请靠近后重试"
            return
        }

        // ④~⑥ 采集 → 上传 → 写回（与「补结算」同一条路，见 settlePendingRecords）
        let result = await settlePendingRecords(
            expectedMac: order.device.connectMac,
            protocolType: state.protocolType,
            randomNumber: state.randomNumber,
            deviceName: order.device.displayName,
            orderNo: order.orderNo,
            consumeDate: order.consumeDate,
            project: order.project
        )
        guard workScope.isCurrent else { return }
        if let amount = result.amount, amount.isFinite, amount > 0 {
            Prefs.recordConsume(order.snCode, amount: amount, atMs: pending.consumptionTime)
            PendingSettlementStore.clear(pending)
        }
        finishWithAmount(result.amount, order: pending, automatic: autoClosed)
        if result.uploadAccepted && !result.recordCleared {
            toast = "账单已结清，但设备清理未确认，请靠近设备再点一次"
        } else if !result.uploadAccepted {
            // ⚠️ 蓝牙通道没有服务端兜底：不上报的话这一单会一直挂在预扣状态
            await reportFail(order)
            toast = "阀门已关闭，但设备记录未结清，请靠近后重试"
        }
    }

    /// 蓝牙「采集 → 上传 → 写回」——逐条对照 Android 的
    /// `BleShowerController.settlePending`。
    ///
    /// 两个调用点共用：
    /// 1. 关阀后的结算
    /// 2. 开阀前发现设备 `state=3/6`（有遗留未结算记录）的**补结算**
    ///
    /// 上传被接受和设备记录已清除分别返回，保留已记账金额（元）。
    @discardableResult
    private func settlePendingRecords(
        expectedMac: String,
        protocolType: String,
        randomNumber: String,
        deviceName: String,
        orderNo: String,
        consumeDate: String,
        project: ProjectAuthContext?
    ) async -> BleSettlementResult {
        guard workScope.isCurrent, let project, ProjectAuthRepository.isCurrent(project) else { return .failed }
        // ① 采集
        guard let payload = await ble.collect() else {
            AppLog.shared.w("结算：0x85 采集失败")
            return .failed
        }
        // ⚠️ 设备回的不是账单就不能上传。官方 SDK 的消费体是 42 字节起步，
        // 首字节 0x80 是成功标记。拿到错误应答或半截载荷还硬上传的话，
        // 服务端会把它当一条消费记录处理——轻则报错，重则**记错账**。
        guard payload.count >= 42, payload.first == 0x80 else {
            let firstHex = payload.first.map { String(format: "0x%02X", $0) } ?? "空"
            AppLog.shared.w("结算：消费数据无效（\(payload.count)B，首字节 \(firstHex)），放弃上传")
            return .failed
        }

        // ② 上传（xfData 必须**小写**：服务端对大小写敏感，签名用小写、上传字段也得小写）
        guard workScope.isCurrent else { return .failed }
        let xfData = BleFrame.toHex(payload).lowercased()
        guard let sig = BleSign.signUpload(
            loginCode: Session.shared.loginCode,
            telephone: Session.shared.telephone,
            xfData: xfData
        ) else {
            AppLog.shared.w("结算：签名失败")
            return .failed
        }

        do {
            let data = try await ApiClient.post("/order/upload/bluetooth/data", form:
                BleRequestFields.upload(protocolType: protocolType, randomNumber: randomNumber,
                                        xfData: xfData, signature: sig), project: project, tag: "upload")
            // ⚠️ 必须用 decodeShell：206/209 是「已受理」的**成功码**，
            // 走 decode 会被当成异常，结算被误判失败、订单被上报作废。
            let resp = try ApiClient.decodeShell(BluetoothUploadData.self, from: data, path: "bluetoothUpload")
            let code = resp.errorCode ?? -1
            let accepted = resp.success || code == 206 || code == 209
            guard accepted, let body = resp.data else {
                if code == 170 {
                    AppLog.shared.e("结算上传被拒（170）：签名与上传字段不一致，请带日志反馈")
                }
                AppLog.shared.w("结算上传失败（errorCode=\(code)）：\(resp.displayMessage ?? "")")
                return .failed
            }

            let yuan = body.upMoneyYuan
            guard workScope.isCurrent else { return .failed }

            // ③ 写回后只读确认，不重新上传；失败不抹掉已经确认的记账金额。
            let recordCleared = await BleSettlementCleanup.confirm(
                isCurrent: { self.workScope.isCurrent },
                writeBack: {
                    guard let clData = body.clData, !clData.isEmpty,
                          let plain = KlcxkjCrypto.decryptByAes(clData) else {
                        AppLog.shared.w("结算写回数据无效（服务端已记账）")
                        return
                    }
                    let hexPart = plain.contains("-")
                        ? String(plain.split(separator: "-", maxSplits: 1).last ?? "") : plain
                    guard let bytes = BleFrame.fromHex(hexPart), !bytes.isEmpty else {
                        AppLog.shared.w("结算写回数据格式无效（服务端已记账）")
                        return
                    }
                    if !(await self.ble.writeBack(bytes)) {
                        AppLog.shared.w("结算写回应答未确认（服务端已记账）")
                    }
                },
                readState: {
                    guard let state = await self.ble.query(timeout: 4), !expectedMac.isEmpty,
                          state.mac.uppercased() == expectedMac.uppercased() else { return nil }
                    return state.state
                }
            )
            AppLog.shared.i(recordCleared ? "结算后设备已空闲，记录已清" : "账单已结清，设备清理未确认")
            AppLog.shared.i("结算上传成功：设备=\(deviceName) orderNo=\(orderNo) upMoney=\(body.upMoney?.value ?? body.consumeMoney?.value ?? -1)")
            _ = consumeDate
            return BleSettlementResult(uploadAccepted: true, recordCleared: recordCleared, amount: yuan)
        } catch {
            AppLog.shared.w("上传结算失败：\(error.localizedDescription)")
            return .failed
        }
    }

    private func recordClosedOrder(_ order: ActiveOrder, elapsed: Int) -> PendingSettlement {
        recordClosedOrder(snCode: order.snCode, orderNo: order.orderNo,
            startedAt: Int64((order.startedAt.timeIntervalSince1970 * 1000).rounded()),
            deviceName: order.device.displayName, elapsed: elapsed, project: order.project)
    }

    private func recordClosedOrder(snCode: String, orderNo: String, startedAt: Int64,
                                   deviceName: String, elapsed: Int, project: ProjectAuthContext?) -> PendingSettlement {
        let order = PendingSettlement(snCode: snCode, orderNo: orderNo, startedAt: startedAt,
            deviceName: deviceName, createdAt: Int64(Date().timeIntervalSince1970 * 1000),
            elapsedSec: max(0, elapsed), projectId: project?.projectId,
            accountId: project?.accountId, authOwner: project?.owner)
        PendingSettlementStore.record(order)
        latestClosedOrders[snCode] = order
        return order
    }

    private func settleCloud(_ order: PendingSettlement, project: ProjectAuthContext,
                             automatic: Bool, showAutoClose: Bool = true, deviceStillOccupied: Bool = false) async {
        guard workScope.isCurrent else { return }
        let yuan = await SettlementEngine.settleAmount(order, project: project)
        guard workScope.isCurrent else { return }
        finishWithAmount(yuan, order: order, automatic: automatic, showAutoClose: showAutoClose,
                         deviceStillOccupied: deviceStillOccupied)
    }

    /// 处理 MQTT 推送 —— 逐条对照 Android `handleMqttMessage`。
    ///
    /// 两个用途：
    /// 1. **补 orderNo**：开阀时服务端可能还没生成，推送里带的就是真的那一单
    /// 2. 消费金额到达时更新展示；按 Android 文档，订单结束前没有中间扣费推送。
    ///
    /// ⚠️ 只补「还没有 orderNo」的情况：已有值就信任已有值，
    /// 否则同一单可能被反复改写（Android 那里也踩过 orderNo 被写成 snCode 的坑）。
    private func handleMqtt(_ payload: String) {
        guard workScope.isCurrent, let order = activeOrder,
              order.project?.projectId == Session.shared.projectId else { return }
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if let orderNo = obj["orderNo"] as? String, !orderNo.isEmpty,
           order.orderNo.isEmpty,
           let snCode = obj["snCode"] as? String,
           snCode.caseInsensitiveCompare(order.snCode) == .orderedSame {
            activeOrder?.orderNo = orderNo
            ActiveOrderStore.updateOrderNo(snCode: order.snCode, orderNo: orderNo)
            AppLog.shared.i("MQTT 补到 orderNo=\(orderNo)")
        }

        // ⚠️ 金额字段有三套写法（数字/字符串都出现过），统一走 AnyNumber 那套宽松解析
        if let number = obj["orderNo"] as? String, activeOrder?.orderNo == number,
           let raw = obj["consumeMoney"], let money = Self.anyNumber(raw) {
            liveConsumed = money
            AppLog.shared.i("MQTT 消费金额推送：¥\(MoneyFormat.format(money))")
        }
    }

    private static func anyNumber(_ raw: Any) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }

    /// 保留 Android 的「预扣 − 已收到消费金额」展示公式；不代表有使用中推送。
    func remainingText(_ order: ActiveOrder) -> String {
        let pre = order.preDeductMoney ?? 0
        if let consumed = liveConsumed {
            return MoneyFormat.format(max(0, pre - consumed))
        }
        return MoneyFormat.format(max(0, pre))
    }

    /// 结算完成：记金额、弹提示（或自动关停弹窗）
    private func finishWithAmount(_ amount: Double?, order: PendingSettlement,
                                  automatic: Bool, showAutoClose: Bool = true, deviceStillOccupied: Bool = false) {
        guard workScope.isCurrent else { return }
        settlementRevision += 1
        billSourceRevision += 1
        guard latestClosedOrders[order.snCode]?.isSameOrder(as: order) == true,
              !ActiveOrderStore.isRunning(order.snCode) else { return }
        let yuan = amount.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        AppNotifications.shared.finished(order: order, amount: yuan, automatic: automatic)
        lastConsumeYuan = yuan
        if let yuan, yuan > 0 { Prefs.lastConsumeYuan = yuan }

        if automatic && showAutoClose {
            // 自动关停：弹窗说清楚「为什么关了 + 花了多少」
            autoClose = AutoCloseNotice(
                deviceName: order.deviceName,
                elapsedSeconds: order.elapsedSec,
                consumed: yuan,
                loading: false
            )
            return
        }

        if let yuan {
            toast = yuan > 0
                ? "已停止，本次消费 \(MoneyFormat.withSymbol(yuan))"
                : "\(deviceStillOccupied ? "本次用水已结束" : "热水器已关闭")，本次无消费"
        } else {
            // nil = 还不知道，不是没花钱
            toast = "\(deviceStillOccupied ? "本次用水已结束" : "已关闭")，金额请稍后查看账单"
        }
    }

    /// 结算失败或待确认费率未写入硬件时向服务端上报作废（蓝牙通道必须做：没有服务端兜底）
    private func reportFail(_ order: ActiveOrder) async {
        guard let project = order.project else { return }
        await reportFailConsumeDate(order.consumeDate, project: project)
    }

    private func reportFailConsumeDate(_ consumeDate: String, project: ProjectAuthContext) async {
        guard workScope.isCurrent, ProjectAuthRepository.isCurrent(project) else { return }
        guard !consumeDate.isEmpty else { return }
        guard let sig = BleSign.signFail(
            loginCode: Session.shared.loginCode,
            telephone: Session.shared.telephone,
            consumeDate: consumeDate
        ) else { return }
        do {
            _ = try await ApiClient.post("/order/upload/bluetooth/fail", form: [
                "consumeDate": consumeDate,
                "signature": sig,
            ], project: project, tag: "fail")
            AppLog.shared.i("已上报失败订单（作废）")
        } catch {
            AppLog.shared.w("上报失败订单也失败了：\(error.localizedDescription)")
        }
    }

    // MARK: - 计时 / 自动关停

    private func startTimer() {
        guard workScope.isCurrent else { return }
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tick() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard workScope.isCurrent else { reset(); return }
        refreshInUseNotifications()
        guard let order = activeOrder else { return }
        objectWillChange.send()

        // 自动关停：对照 Android，**倒计时是持久化的截止时间戳**，
        // 所以切后台、锁屏都不会把它推迟。
        //
        // ⚠️ Android 由前台服务 `ShowerWatchService` 执行关阀，iOS 没那种常驻能力，
        // 只能在前台（或回到前台那一刻）发现到点并主动关阀——这是系统限制，
        // 不是实现偷懒。回到前台的对齐见 `reconcileOnResume()`。
        guard order.channel.usesAppAutoClose, order.autoDisConSec > 0,
              !didFireAutoClose, !controlGate.isBusy, Prefs.isAutoDisconDue(order.snCode) else { return }
        Task {
            await workScope.run(fallback: ()) {
                guard let current = self.activeOrder, current.channel.usesAppAutoClose,
                      current.snCode == order.snCode, current.startedAt == order.startedAt,
                      !self.didFireAutoClose, !self.controlGate.isBusy,
                      Prefs.isAutoDisconDue(current.snCode) else { return }
                self.didFireAutoClose = true
                self.pendingAutoClose = true
                AppLog.shared.i("到达自动关停时间（\(current.autoDisConSec)s），主动关阀")
                await self.close()
            }
        }
    }

    /// 普通通知仅提示已确认的使用状态，不显示计时或提供关阀按钮。
    func refreshInUseNotifications() {
        guard workScope.isCurrent else { return }
        for record in ActiveOrderStore.all() {
            let start = Prefs.startedAt(record.snCode)
            guard start > 0 else { continue }
            AppNotifications.shared.inUse(device: record.deviceName, snCode: record.snCode,
                orderNo: record.orderNo, startedAt: start)
        }
    }

    /// 回到前台时对齐一次用水状态 —— 对照 Android `MainViewModel.reconcileShowerOnResume`。
    ///
    /// 一个进程内的计时器靠不住：系统会把 App 挂起，`Timer` 不走，
    /// 而**服务端/设备那边时间是照走的**。回到前台必须重新对一次：
    ///
    /// - 订单还在 → 把界面的秒数和倒计时拉正
    /// - 订单没了（在别处被关）→ 收尾退出使用页
    func reconcileOnResume() async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) { await self.reconcileOnResume() }
            return
        }
        guard workScope.isCurrent else { return }
        guard !controlGate.isBusy else { return }
        guard let order = activeOrder else {
            restoredOrders = ActiveOrderStore.all()
            return
        }
        objectWillChange.send()
        if !ActiveOrderStore.isRunning(order.snCode) {
            // 本地记录也没了（被其它路径清过）——直接收尾，不要挂着空柱
            AppLog.shared.i("回前台对齐：\(order.snCode) 本地已无活跃订单，退出使用页")
            activeOrder = nil
            stopTimer()
            return
        }
        // 云端表：问一次服务端还在不在用水（蓝牙表不能这么问，得连着）
        if order.channel == .cloud, let project = order.project {
            let revision = deviceRevisions[order.snCode, default: 0]
            let expected = order.orderNo.isEmpty ? ActiveOrderStore.find(order.snCode)?.orderNo ?? "" : order.orderNo
            let status = await CloudShower.orderPresence(snCode: order.snCode, orderNo: expected, project: project)
            guard workScope.isCurrent else { return }
            guard !controlGate.isBusy, activeOrder?.snCode == order.snCode,
                  deviceRevisions[order.snCode, default: 0] == revision else { return }
            if let ended = status.ended {
                AppLog.shared.i("回前台对齐：原订单已结束，退出使用页")
                let elapsed = order.elapsedSeconds
                var endedOrder = order
                endedOrder.orderNo = expected
                let pending = recordClosedOrder(endedOrder, elapsed: elapsed)
                activeOrder = nil
                stopTimer()
                let replacementOwner = ended.replacingOrderOwner
                if let replacementOwner { deviceOwner[order.snCode] = replacementOwner }
                toast = replacementOwner == nil ? "设备已关闭" : "本次用水已结束"
                Task { await workScope.run(fallback: ()) {
                    await self.settleCloud(pending, project: project, automatic: replacementOwner == nil,
                                           deviceStillOccupied: replacementOwner != nil)
                } }
            }
        }
    }

    /// 复核待对账记录 —— 对照 Android `SettlementReconciler` 的周期对账。
    ///
    /// 拉一次账单列表，能匹配上的就把金额补上并弹提示，匹配不上的继续留着。
    @discardableResult
    func reconcileSettlements() async -> [SettlementUpdate] {
        if SessionWork.generation == nil {
            return await workScope.run(fallback: []) { await self.reconcileSettlements() }
        }
        guard workScope.isCurrent else { return [] }
        let pending = PendingSettlementStore.all()
        guard !pending.isEmpty else { return [] }

        let bills = await BillService.loadPendingHistory(pending)
        guard !bills.isEmpty else { return [] }
        guard workScope.isCurrent else { return [] }
        return reconcileLoadedBills(bills)
    }

    /// 账单刷新成功后复用结果，不为补通知重复请求三个月账单。
    @discardableResult
    func reconcileLoadedBills(_ bills: [BillDTO], pending: [PendingSettlement]? = nil) -> [SettlementUpdate] {
        guard workScope.isCurrent else { return [] }
        let pending = pending ?? PendingSettlementStore.all()
        let result = SettlementReconciler.reconcile(pending: pending, bills: bills,
            defaultProject: try? ProjectAuthRepository.defaultContext())
        PendingSettlementStore.save(result.remaining)

        for update in result.updates {
            AppNotifications.shared.correctSettlement(update.order, amount: update.amount)
            Prefs.recordConsume(update.snCode, amount: update.amount, atMs: update.order.consumptionTime)
            AppLog.shared.i("待对账补齐：\(update.snCode) ¥\(MoneyFormat.format(update.amount))")
        }
        if !result.updates.isEmpty {
            // 对账修正缓存和通知，不打断当前操作弹出历史订单提示。
            settlementRevision += 1
        }
        // 从该设备的消费记录取最近一笔。仅有设备名时还需核对来源项目账户。
        let sn = Prefs.lastDeviceSnCode
        let lastProjectId = Prefs.lastDeviceProjectId
        let lastAccountId = Prefs.lastDeviceProjectAccountId
        let knownScope = !lastProjectId.isEmpty && !lastAccountId.isEmpty
        let aliases = [sn, Prefs.lastDeviceMac].filter { !$0.isEmpty }
        if !sn.isEmpty, let newest = bills.first(where: { bill in
            guard (bill.yuan ?? 0) > 0 else { return false }
            if knownScope, bill.sourceProjectId != lastProjectId || bill.sourceAccountId != lastAccountId {
                return false
            }
            if let billSN = bill.deviceSnCode, !billSN.isEmpty {
                return aliases.contains { $0.caseInsensitiveCompare(billSN) == .orderedSame }
            }
            let typeMatches = bill.isDrinkingWaterBill
                ? Prefs.lastDeviceTypeName.hasPrefix("直饮水机")
                : bill.deviceTypeLabel == Prefs.lastDeviceTypeName
            return knownScope && bill.displayNamePart == Prefs.lastDeviceName && typeMatches
        }), let amount = newest.yuan {
            let time = BalanceEstimator.billTimeMs(newest.consumeDate ?? "")
            if ConsumptionCachePolicy.shouldUpdate(sameDevice: true, amount: amount,
                billTime: time, cachedTime: Prefs.consumeRecordedAt(sn)) {
                Prefs.recordConsume(sn, amount: amount, atMs: time)
            }
        }
        return result.updates
    }

    /// 关掉自动关停弹窗
    func dismissAutoClose() {
        autoClose = nil
    }

    // MARK: - 其它

    private func displayPreDeduct(_ device: DeviceInfo, response: Double? = nil) -> Double {
        let sn = device.snCode ?? ""
        return PreDeductPolicy.resolve(device: device.withholdYuan,
            savedOrder: ActiveOrderStore.find(sn)?.preDeduct,
            lastDevice: !sn.isEmpty && sn == Prefs.lastDeviceSnCode ? Prefs.lastDeviceWithholdMoney : nil,
            response: response)
    }

    private func rememberDevice(_ device: DeviceInfo, project: ProjectAuthContext) {
        guard workScope.isCurrent else { return }
        let preDeduct = displayPreDeduct(device)
        Prefs.lastDeviceName = device.displayName
        Prefs.lastDeviceMac = device.macAddress ?? device.snCode ?? ""
        Prefs.lastDeviceSnCode = device.snCode ?? ""
        Prefs.lastDeviceEmoji = device.typeEmoji
        // 下面三个是「恢复订单 / 卡片副标题 / 预扣金额」用的，
        // 少了它们，App 重启后恢复出来的卡片会显示空白名和 ¥0.00
        Prefs.lastDeviceRawName = device.deviceName ?? ""
        Prefs.lastDeviceTypeName = device.typeLabel
        Prefs.lastDeviceProjectId = project.projectId
        Prefs.lastDeviceProjectAccountId = project.accountId
        Prefs.lastDeviceWithholdMoney = preDeduct
    }

    /// 从首页「使用中的设备」卡片恢复订单 —— 对照 Android `restoreShowerScreen`。
    ///
    /// ## 为什么恢复时仍要查询设备
    ///
    /// 恢复**不是**纯本地操作：内存里的连接对象早就没了，必须先拿到设备台账，
    /// 再让通道自己确认（云端查 `queryUsing`、蓝牙读状态帧）。
    /// 两边都会回「已有订单、是你的」→ 直接沿用，**不会重新开阀、不会重复扣预扣**。
    func resume(record: ActiveOrderRecord) async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) { await self.resume(record: record) }
            return
        }
        guard let token = beginControl() else { return }
        defer { controlGate.finish(token) }
        await restoreExisting(record: record)
    }

    private func restoreExisting(record: ActiveOrderRecord) async {
        guard workScope.isCurrent else { return }
        // 已经在显示这一单 → 什么都不用做
        if activeOrder?.snCode == record.snCode { return }
        let sn = record.snCode
        guard !sn.isEmpty, ActiveOrderStore.find(sn) == record else { return }
        isStarting = true
        defer { isStarting = false; openingText = "" }

        // 台账：优先内存缓存，其次服务端
        let info: DeviceInfo
        if let cached = cachedDevice(sn) {
            info = cached
        } else {
            do {
                guard let d = try await DeviceLookup.load(record.deviceMac.isEmpty ? sn : record.deviceMac),
                      d.snCode == sn else {
                    flowToast("获取设备信息失败，稍后重试")
                    return
                }
                info = d
            } catch {
                flowToast("获取设备信息失败：\(LoginFeedback.message(error))")
                return
            }
        }

        // ⚠️ 必须真的扫到这台设备才能走蓝牙：CoreBluetooth 只认 `CBPeripheral`，
        // 没扫到就无法连接。这里不清掉记录，只提示去附近设备里选。
        guard workScope.isCurrent, ActiveOrderStore.find(sn) == record, info.snCode == sn else { return }
        if record.isBluetooth == true { Prefs.markBleDevice(sn) }
        if info.needsBluetoothControl || Prefs.isBleDevice(sn) {
            if let p = cachedPeripheral(sn), let central = cachedCentral() {
                await performOpen(device: info, peripheral: p, central: central, allowNewOrder: false)
            } else {
                flowToast("这台是蓝牙表，请从「附近设备」里选它（需要先扫描到）")
            }
            return
        }
        await performOpen(device: info, peripheral: nil, central: nil, allowNewOrder: false)
    }

    /// 通知与 Android 的 doFinish(snCode) 一样，操作目标不依赖当前显示的使用页。
    /// 返回 false 只表示控制链忙，调用方保留动作，空闲后再处理。
    func handleNotification(_ action: DeviceNotificationAction) async -> Bool {
        if SessionWork.generation == nil {
            return await workScope.run(fallback: true) { await self.handleNotification(action) }
        }
        guard workScope.isCurrent else { return true }
        guard !controlGate.isBusy else { return false }
        let target = action.target
        // 完成关阀后晚到的同笔点击是重复投递，不是新错误；绝不据此关闭新订单。
        if target.accountKey == AppNotifications.accountKey,
           completedNotificationTargets.contains(where: { $0.isSameSession(as: target) }) { return true }
        guard workScope.isCurrent,
              target.matches(accountKey: AppNotifications.accountKey,
                             record: ActiveOrderStore.find(target.snCode),
                             startedAt: Prefs.startedAt(target.snCode)),
              let record = ActiveOrderStore.find(target.snCode) else {
            toast = "订单已变化，请确认设备状态"
            return true
        }
        guard let token = controlGate.begin() else { return false }
        defer { controlGate.finish(token) }

        if !action.stop {
            await restoreExisting(record: record)
            return true
        }
        // 旧记录通道未知时先查台账/恢复，不能把“没有蓝牙标记”当成已知云端表。
        if activeOrder?.snCode == target.snCode || record.isBluetooth != false || Prefs.isBleDevice(target.snCode) {
            await restoreExisting(record: record)
            // 可能未扫描到或设备已空闲，绝不能回退到关闭当前显示的其它设备。
            if let order = activeOrder, order.snCode == target.snCode,
               target.matches(accountKey: AppNotifications.accountKey,
                              record: ActiveOrderStore.find(target.snCode),
                              startedAt: Prefs.startedAt(target.snCode)) {
                if order.channel == .cloud {
                    guard let project = order.project,
                          await cloudNotificationStillMatches(target, project: project) else { return true }
                }
                await performClose(order)
            }
            return true
        }

        // 非当前的云端订单无需切换使用页，也不经过申请费率/开阀路径。
        isStopping = true
        defer { isStopping = false }
        guard let project = try? await ProjectAuthRepository.context(snCode: target.snCode,
                                                                     device: cachedDevice(target.snCode)),
              await cloudNotificationStillMatches(target, project: project) else { return true }
        let elapsed = max(0, Int((Int64(Date().timeIntervalSince1970 * 1000) - target.startedAt) / 1000))
        let orderNo = target.orderNo.isEmpty ? record.orderNo : target.orderNo
        guard target.matches(accountKey: AppNotifications.accountKey,
                             record: ActiveOrderStore.find(target.snCode),
                             startedAt: Prefs.startedAt(target.snCode)) else { return true }
        let outcome = await CloudShower.close(snCode: target.snCode, orderNo: orderNo, project: project)
        guard workScope.isCurrent else { return true }
        switch outcome {
        case .closed, .replaced:
            let resolved = orderNo.isEmpty ? ActiveOrderStore.find(target.snCode)?.orderNo ?? "" : orderNo
            let pending = recordClosedOrder(snCode: target.snCode, orderNo: resolved, startedAt: target.startedAt,
                deviceName: record.deviceName, elapsed: elapsed, project: project)
            markFinished(target.snCode)
            let replacementOwner = outcome.replacingOrderOwner
            if let replacementOwner { deviceOwner[target.snCode] = replacementOwner }
            toast = replacementOwner == nil ? "热水器已关闭" : "本次用水已结束"
            Task {
                await workScope.run(fallback: ()) { [self] in
                    await settleCloud(pending, project: project, automatic: false,
                                      deviceStillOccupied: replacementOwner != nil)
                }
            }
        case let .failed(message):
            toast = message
            AppNotifications.shared.closeProblem(device: record.deviceName, snCode: target.snCode, reason: message)
        case .unconfirmed:
            toast = "关闭结果未确认，设备可能仍在出水"
            AppNotifications.shared.closeProblem(device: record.deviceName, snCode: target.snCode)
        }
        return true
    }

    private func cloudNotificationStillMatches(_ target: DeviceNotificationTarget,
                                               project: ProjectAuthContext) async -> Bool {
        guard let response = try? await CloudShower.queryUsing(snCode: target.snCode, project: project),
              workScope.isCurrent,
              let record = ActiveOrderStore.find(target.snCode),
              target.matches(accountKey: AppNotifications.accountKey, record: record,
                             startedAt: Prefs.startedAt(target.snCode)),
              target.matchesServerOrder(record: record, orderNo: response.ownedOrderNo(snCode: target.snCode),
                                        isOwner: response.data?.isOwner) else {
            toast = "无法确认原订单，请在首页检查"
            return false
        }
        return true
    }

    // MARK: - 订单监控（对照 Android ShowerWatchService.watch）

    private var watchTasks: [String: Task<Void, Never>] = [:]
    private var watchTokens: [String: UUID] = [:]

    /// 给每条活跃订单起一个监控任务。
    ///
    /// ## 它解决什么问题
    ///
    /// 订单可能**不是在这个 App 里结束**的：设备到点自己关了、服务端超时关了、
    /// 用户在通知栏点了结束、甚至在官方 App 里停了。Android 靠前台服务每 15 秒查一次，
    /// 查到就收尾并发通知。iOS 没有前台服务，就用前台任务做同一件事 ——
    /// 少了它，首页那张「使用中的设备」会一直挂着（真机反馈过）。
    ///
    /// ⚠️ 只在前台有效：App 被挂起后任务会被系统冻结。这是系统能力边界，
    /// 回到前台时由 `reconcileOnResume` 补一次。
    func startOrderWatch() {
        guard workScope.isCurrent else { return }
        for record in ActiveOrderStore.all() where watchTasks[record.snCode] == nil {
            let sn = record.snCode
            let token = UUID()
            watchTokens[sn] = token
            AppLog.shared.i("订单监控开始：\(sn)")
            watchTasks[sn] = Task { [weak self] in
                await self?.watch(sn, token: token)
            }
        }
        // 订单已经结束的，任务自己会退出，这里顺手回收
        for (sn, task) in watchTasks where !ActiveOrderStore.isRunning(sn) {
            task.cancel()
            watchTasks[sn] = nil
            watchTokens[sn] = nil
        }
    }

    func stopOrderWatch() {
        for (_, task) in watchTasks { task.cancel() }
        watchTasks.removeAll()
        watchTokens.removeAll()
    }

    /// 单台设备的监控循环 —— 逐条对照 `ShowerWatchService.watch`
    private func watch(_ snCode: String, token: UUID) async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) { await self.watch(snCode, token: token) }
            return
        }
        // 无论从哪条路退出，都要把登记表里的自己摘掉 ——
        // 否则同一台设备下次开阀时会被「已经有任务」挡住，再也不会被监控
        defer {
            if watchTokens[snCode] == token {
                watchTasks[snCode] = nil
                watchTokens[snCode] = nil
            }
        }
        while !Task.isCancelled {
            // 快关停了就精确等到那一刻，否则 15 秒一轮（Android 同）
            let remain = Prefs.autoDisconRemain(snCode)
            let seconds: UInt64 = (remain >= 1 && remain <= 14) ? UInt64(remain) : 15
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            if Task.isCancelled { return }
            guard workScope.isCurrent else { return }
            // 别处已经清掉了（用户主动关阀）→ 监控结束
            guard watchTokens[snCode] == token,
                  let watched = ActiveOrderStore.find(snCode) else { return }
            let watchedStart = Prefs.startedAt(snCode)
            // 控制链在等待网络/蓝牙时不能让轮询并行清理同一笔订单。
            if controlGate.isBusy { continue }
            // 蓝牙表**不能**用云端订单判断：它没有 4G，server 的 tcpDevice 通道里
            // 根本没有它的订单，queryUsing 永远 data=null → 会被误判成「订单没了」
            // 而触发自动结算（水其实还在流）。它的结束只来自用户主动停止。
            guard !Prefs.isBleDevice(snCode), watched.isBluetooth == false,
                  let project = try? await ProjectAuthRepository.context(snCode: snCode,
                                                                        device: cachedDevice(snCode)),
                  workScope.isCurrent else { continue }

            let status = await CloudShower.orderPresence(snCode: snCode, orderNo: watched.orderNo, project: project)
            guard let ended = status.ended, !controlGate.isBusy, workScope.isCurrent,
                  watchTokens[snCode] == token, ActiveOrderStore.find(snCode) == watched,
                  Prefs.startedAt(snCode) == watchedStart else { continue }
            await finishExternally(snCode, project: project, replacingOrderOwner: ended.replacingOrderOwner)
            return
        }
    }

    /// 检测到用水在别处结束：清本地状态 → 通知 → 补结算
    private func finishExternally(_ snCode: String, project: ProjectAuthContext, replacingOrderOwner: Bool?) async {
        guard workScope.isCurrent else { return }
        guard let record = ActiveOrderStore.find(snCode) else { return }
        let startedAt = Prefs.startedAt(snCode)
        let elapsed = startedAt > 0
            ? Int((Int64(Date().timeIntervalSince1970 * 1000) - startedAt) / 1000)
            : 0
        let deviceName = record.deviceName.isEmpty ? "热水器" : record.deviceName
        AppLog.shared.i("订单监控：\(snCode) 在别处结束（用时 \(elapsed)s）")

        let wasDisplayed = activeOrder?.snCode == snCode
        let pending = recordClosedOrder(snCode: snCode, orderNo: record.orderNo, startedAt: startedAt,
            deviceName: deviceName, elapsed: elapsed, project: project)

        // ⚠️ 先清本地状态：首页「使用中的设备」要立刻消失，
        //    金额晚一点到没关系（Android 也是这个顺序，注释里专门写过）
        markFinished(snCode)
        // ⚠️ 不能 cancel 自己：这个函数就跑在监控任务里，
        // 取消会连带把后面的结算请求一起掐掉
        watchTasks[snCode] = nil

        if wasDisplayed {
            activeOrder = nil
            stopTimer()
            if replacingOrderOwner != nil { toast = "本次用水已结束" }
        }
        if let replacingOrderOwner { deviceOwner[snCode] = replacingOrderOwner }

        // 「结算中」先挂上，拿到金额后原地更新（对照 Notifier.showSettling → 更新）
        AppNotifications.shared.finished(order: pending, amount: nil, automatic: replacingOrderOwner == nil)
        await settleCloud(pending, project: project, automatic: replacingOrderOwner == nil, showAutoClose: wasDisplayed,
                          deviceStillOccupied: replacingOrderOwner != nil)
    }

    // MARK: - 设备占用状态

    /// 每台设备的「订单是不是自己的」。`false` = 他人使用中。
    ///
    /// ⚠️ 必须**按 snCode 记**，不能用全局布尔：查询是异步的，
    /// 全局变量会被后一台设备的响应覆盖（Android v3.0.x 修过这个 bug）。
    @Published private(set) var deviceOwner: [String: Bool] = [:]

    func isOwnerFor(_ snCode: String) -> Bool {
        guard !snCode.isEmpty else { return true }
        return deviceOwner[snCode] ?? true
    }

    /// 查这台设备当前有没有订单、是不是自己的 —— 对照 Android `refreshDeviceStatus`。
    ///
    /// 两个作用，缺一不可：
    /// 1. **他人使用中**：设备详情弹窗据此把按钮置灰（不能拿别人的订单去开阀）
    /// 2. **使用码启动检测**：用物理键盘使用码开机后，扫描到时这里会发现「已经有订单」，
    ///    于是把它记进活跃订单 —— 首页立刻出现「使用中的设备」，用户能直接去关阀
    func refreshDeviceStatus(_ snCode: String) async {
        if SessionWork.generation == nil {
            await workScope.run(fallback: ()) { await self.refreshDeviceStatus(snCode) }
            return
        }
        guard workScope.isCurrent else { return }
        guard !snCode.isEmpty, !controlGate.isBusy else { return }
        let revision = deviceRevisions[snCode, default: 0]
        let accountKey = AppNotifications.accountKey
        guard let project = try? await ProjectAuthRepository.context(snCode: snCode, device: cachedDevice(snCode)),
              let q = try? await CloudShower.queryUsing(snCode: snCode, project: project) else { return }
        guard !controlGate.isBusy, deviceRevisions[snCode, default: 0] == revision,
              workScope.isCurrent, AppNotifications.accountKey == accountKey else { return }

        guard let hasOrder = q.deviceInUse else { return }
        guard hasOrder else {
            ActiveOrderStore.confirmIdle(snCode)
            if !bleOccupiedSn.contains(snCode) {
                deviceOwner[snCode] = true
            }
            return
        }

        guard let ownedNo = q.ownedOrderNo(snCode: snCode) else {
            deviceOwner[snCode] = false
            return
        }
        guard !ActiveOrderStore.wasFinished(snCode: snCode, orderNo: ownedNo) else {
            AppLog.shared.i("忽略已结束订单的延迟状态：\(snCode)")
            return
        }

        bleOccupiedSn.remove(snCode)
        deviceOwner[snCode] = true

        // 只有自己的订单才记进活跃订单；别人的记进去会导致
        // 卡片显示「使用中」、点停止时拿别人的 orderNo 去关阀
        if let existing = ActiveOrderStore.find(snCode) {
            if existing.orderNo.isEmpty {
                ActiveOrderStore.update { records in
                    guard let index = records.firstIndex(where: { $0 == existing }) else { return }
                    records[index].orderNo = ownedNo
                    records[index].projectId = project.projectId
                    records[index].projectAccountId = project.accountId
                    records[index].authOwner = project.owner
                }
            }
            return
        }
        guard let info = cachedDevice(snCode) else { return }
        ActiveOrderStore.upsert(ActiveOrderRecord(
            snCode: snCode,
            orderNo: ownedNo,
            deviceName: info.displayName,
            deviceMac: info.macAddress ?? snCode,
            deviceEmoji: info.typeEmoji,
            preDeduct: displayPreDeduct(info, response: q.data?.preDeductMoney?.value),
            // 此入口已查到云端订单；仍尊重已知蓝牙标记，避免误用云端轮询。
            isBluetooth: info.needsBluetoothControl || Prefs.isBleDevice(snCode),
            projectId: project.projectId,
            projectAccountId: project.accountId,
            authOwner: project.owner
        ))
        if Prefs.startedAt(snCode) <= 0 {
            Prefs.setStartedAt(snCode, Int64(Date().timeIntervalSince1970 * 1000))
        }
        restoredOrders = ActiveOrderStore.all()
    }

    /// 由外部（`MainTabView`）注入，避免这一层依赖扫描器/数据容器。
    /// 返回该 snCode 已扫到的 peripheral（没有则 nil）
    var peripheralProvider: ((String) -> CBPeripheral?)?
    var centralProvider: (() -> CBCentralManager?)?
    var deviceInfoProvider: ((String) -> DeviceInfo?)?

    private func cachedPeripheral(_ sn: String) -> CBPeripheral? { peripheralProvider?(sn) }
    private func cachedCentral() -> CBCentralManager? { centralProvider?() }
    private func cachedDevice(_ sn: String) -> DeviceInfo? { deviceInfoProvider?(sn) }

    private func flowToast(_ text: String) { toast = text }

    /// 开阀时间：**已有持久化值就用它**，没有才记现在。
    ///
    /// ⚠️ 恢复订单时这一点很关键：`startedAt` 如果给成 `Date()`，
    /// 后来拿它做账单时间窗兜底时，窗口就落在「刚点击恢复的那一刻」，
    /// 真正的消费账单在窗口之外——结算永远查不到金额。
    private func startDate(_ sn: String) -> Date {
        guard workScope.isCurrent else { return Date() }
        let ms = Prefs.startedAt(sn)
        if ms > 0 { return Date(timeIntervalSince1970: Double(ms) / 1000) }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        Prefs.setStartedAt(sn, now)
        return Date(timeIntervalSince1970: Double(now) / 1000)
    }

    /// 退出登录 / 会话失效时清干净
    func reset() {
        workScope.cancel()
        completedNotificationTargets.removeAll()
        latestClosedOrders.removeAll()
        ble.disconnect()
        mqtt.disconnect()
        liveConsumed = nil
        activeOrder = nil
        stopTimer()
        lastConsumeYuan = nil
        errorMessage = nil
        bleConfirmDevice = nil
        forceReplaceConfirmDevice = nil
        bleOccupiedSn.removeAll()
        autoClose = nil
        isStarting = false
        isStopping = false
        openingText = ""
        currentPeripheral = nil
        currentCentral = nil
        confirmedBleStart = nil
        deviceRevisions.removeAll()
        stopOrderWatch()
        restoredOrders = ActiveOrderStore.all()
    }
}
