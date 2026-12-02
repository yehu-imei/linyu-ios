import Foundation

enum SessionIsolationRegression {
    @MainActor static func run(check: (Bool, String) -> Void) async {
        let suite = "linyu.session-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("A-order", forKey: "activeOrders")
        defaults.set(1234, forKey: "startedAt_device")
        defaults.set("ble-state", forKey: "bleSessionJson")
        RecoveryArchive.bindExisting(owner: "school:A", defaults: defaults)
        RecoveryArchive.suspend(owner: "school:A", preserve: true, defaults: defaults)
        check(defaults.object(forKey: "activeOrders") == nil, "挤号后当前可见区不残留订单")
        RecoveryArchive.activate(owner: "school:B", defaults: defaults)
        check(defaults.object(forKey: "activeOrders") == nil && defaults.object(forKey: "bleSessionJson") == nil, "B登录不能认领A的订单和蓝牙恢复态")
        RecoveryArchive.suspend(owner: "school:B", preserve: false, defaults: defaults)
        RecoveryArchive.activate(owner: "school:A", defaults: defaults)
        check(defaults.string(forKey: "activeOrders") == "A-order" && defaults.integer(forKey: "startedAt_device") == 1234, "A重登保留订单及计时")
        check(defaults.string(forKey: "bleSessionJson") == "ble-state", "A重登恢复蓝牙会话记录")
        RecoveryArchive.suspend(owner: "school:A", preserve: false, defaults: defaults)
        RecoveryArchive.activate(owner: "school:A", defaults: defaults)
        check(defaults.object(forKey: "activeOrders") == nil, "主动退出不会复活旧归档")
        defaults.removePersistentDomain(forName: suite)
        defaults.set("unknown-order", forKey: "activeOrders")
        RecoveryArchive.activate(owner: "school:B", defaults: defaults)
        check(defaults.object(forKey: "activeOrders") == nil && defaults.dictionary(forKey: "linyu.unassignedRecovery")?["activeOrders"] as? String == "unknown-order", "无归属旧数据隔离保存，不自动交给新账号")

        defaults.removePersistentDomain(forName: suite)
        let ownerA = "user-A:school:account"
        let ownerB = "user-B:school:account"
        RecoveryArchive.activate(owner: "school:account", authOwner: ownerA, defaults: defaults)
        let candidate = BleRecoveryRecord(owner: "school:account", snCode: "A", orderNo: "pending-A",
            startedAt: 100, protocolType: "1", randomNumber: "test-only", consumeDate: "date",
            awaitingOpenConfirmation: true, projectId: "device-school", accountId: "device-account", authOwner: ownerA)
        BleRecoveryStore.save(candidate, defaults: defaults)
        BleRecoveryStore.save(BleRecoveryRecord(owner: "school:account", snCode: "B", orderNo: "known-A",
            startedAt: 100, protocolType: "1", randomNumber: "", consumeDate: "date"), defaults: defaults)
        RecoveryArchive.suspend(owner: "school:account", preserve: false, authOwner: ownerA, defaults: defaults)
        check(defaults.object(forKey: BleRecoveryStore.key) == nil, "普通退出不在当前账号区保留蓝牙待确认候选")
        RecoveryArchive.activate(owner: "school:account", authOwner: ownerB, defaults: defaults)
        check(defaults.object(forKey: BleRecoveryStore.key) == nil, "相同项目账户编号的不同所有者也不能读取归档候选")
        RecoveryArchive.suspend(owner: "school:account", preserve: false, authOwner: ownerB, defaults: defaults)
        RecoveryArchive.activate(owner: "school:account", authOwner: ownerA, defaults: defaults)
        check(BleRecoveryStore.candidate(owner: "school:account", authOwner: ownerA, snCode: "A", defaults: defaults)?.orderNo == "pending-A" &&
              BleRecoveryStore.read(owner: "school:account", snCode: "B", orderNo: "known-A", startedAt: 100, defaults: defaults) == nil,
              "原所有者普通重登只恢复未确认候选")
        BleRecoveryStore.remove(snCode: "A", defaults: defaults)
        RecoveryArchive.suspend(owner: "school:account", preserve: false, authOwner: ownerA, defaults: defaults)
        RecoveryArchive.activate(owner: "school:account", authOwner: ownerA, defaults: defaults)
        check(BleRecoveryStore.candidate(owner: "school:account", authOwner: ownerA, snCode: "A", defaults: defaults) == nil,
              "已处理的候选不会从归档重新出现")

        let scope = SessionWorkScope()
        var started = false
        let task = Task {
            await scope.run(fallback: false) {
                started = true
                do { try await Task.sleep(nanoseconds: 10_000_000_000) }
                catch { return Task.isCancelled }
                return false
            }
        }
        while !started { await Task.yield() }
        scope.cancel()
        let cancelled = await task.value
        check(cancelled, "取消会话作用域会唤醒并取消子任务")
        let rejected = await scope.run(fallback: true) { false }
        check(rejected, "结束后的作用域不再接纳任务")
        let previous = Session.shared.requestGeneration
        Session.shared.requestGeneration = UUID()
        check(!SessionWork.isCurrent(previous), "同账号重新登录旧代次仍然失效")

        PendingSettlementStore.clearAll()
        ApiClient.postPaths = []
        ApiClient.postResponse = #"{"success":true,"data":{"consumeMoney":5000}}"#
        ApiClient.onPost = { Session.shared.requestGeneration = UUID() }
        Prefs.recordedConsume.removeValue(forKey: "stale-device")
        let project = try! ProjectAuthRepository.defaultContext()
        let closed = PendingSettlement(snCode: "stale-device", orderNo: "old", startedAt: 1,
            deviceName: "热水器", createdAt: 2, projectId: project.projectId,
            accountId: project.accountId, authOwner: project.owner)
        PendingSettlementStore.record(closed)
        let result = await SettlementEngine.settleAmount(closed, project: project)
        check(result == nil && Prefs.recordedConsume["stale-device"] == nil, "结算响应期间换号不记金额")
        check(ApiClient.postPaths.count == 1 && PendingSettlementStore.all() == [closed], "失效结算不再重试，保留已登记的关阀恢复")
        PendingSettlementStore.clearAll()
        ApiClient.onPost = nil
        ApiClient.postPaths = []
        ApiClient.onPost = { Session.shared.requestGeneration = UUID() }
        ApiClient.postResponse = #"{"success":true,"data":null}"#
        _ = await CloudShower.open(snCode: "old-device")
        check(!ApiClient.postPaths.contains("/order/tcpDevice/downRate/rateOrder"), "查询期间换号不能继续申请新费率")
        ApiClient.onPost = nil
        ApiClient.postResponse = #"{"success":true,"data":null}"#
        ApiClient.getResponses["/order/query/account/unpaid/list"] = #"{"success":true,"data":[]}"#
        let deduct = DeductService()
        Session.shared.requestGeneration = UUID()
        ApiClient.postPaths = []
        _ = await deduct.requestDeduct(consumeDate: "old-date")
        check(ApiClient.postPaths.isEmpty, "旧账号代扣服务不能使用新凭据发起扣款")
        ApiClient.getResponses = [:]

        let autoDeductOrder = AutoDeductOrder(owner: ownerA, orderNo: "previous")
        let bill = UnpaidBill(orderId: nil, orderNo: "previous", consumeDate: "2026-11-28 23:50:00",
                              consumeMoney: "1.90", description: nil)
        let older = UnpaidBill(orderId: nil, orderNo: "older", consumeDate: "2026-11-27 23:50:00",
                               consumeMoney: "0.90", description: nil)
        let sameDate = UnpaidBill(orderId: nil, orderNo: "another", consumeDate: bill.consumeDate,
                                  consumeMoney: "0.90", description: nil)
        let invalid = UnpaidBill(orderId: nil, orderNo: "previous", consumeDate: bill.consumeDate,
                                 consumeMoney: "NaN", description: nil)
        check(autoDeductOrder.matchingConsumeDate(in: [older, bill]) == bill.consumeDate &&
              autoDeductOrder.matchingConsumeDate(in: [older]) == nil, "自动代扣只匹配上一笔可验证订单")
        check(autoDeductOrder.matchingConsumeDate(in: [bill, sameDate]) == nil &&
              autoDeductOrder.matchingConsumeDate(in: [invalid]) == nil, "金额或账单定位不确定时不自动扣款")

        let reservationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LinYu.AutoDeduct.\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: reservationURL) }
        AutoDeductOrderStore.remember(owner: ownerA, orderNo: "previous", at: reservationURL)
        AutoDeductOrderStore.remember(owner: ownerB, orderNo: "other-order", at: reservationURL)
        check(AutoDeductOrderStore.latest(for: ownerA, at: reservationURL)?.orderNo == "previous" &&
              AutoDeductOrderStore.latest(for: ownerB, at: reservationURL)?.orderNo == "other-order",
              "多账号自动代扣线索按 owner 隔离，互不覆盖")
        check(AutoDeductOrderStore.claim(autoDeductOrder, at: reservationURL), "发出代扣前落盘本次尝试")
        AutoDeductOrderStore.remember(owner: ownerA, orderNo: "previous", at: reservationURL)
        check(!AutoDeductOrderStore.claim(autoDeductOrder, at: reservationURL) &&
              AutoDeductOrderStore.latest(for: ownerA, at: reservationURL)?.attempted == true &&
              AutoDeductOrderStore.latest(for: ownerB, at: reservationURL)?.attempted == false,
              "回执未知或记录重复时不重复自动扣款且不影响其他账号")
        AutoDeductOrderStore.clear(owner: ownerA, orderNo: "previous", at: reservationURL)
        check(AutoDeductOrderStore.latest(for: ownerA, at: reservationURL) == nil &&
              AutoDeductOrderStore.latest(for: ownerB, at: reservationURL)?.orderNo == "other-order",
              "结清清理只移除对应账号匹配的订单线索")

        let liquidFallbackJSON = Data(#"{"downData":"AA","consumeDate":"20261130120000","orderNo":null,"liquidOrderNo":"LIQ-001"}"#.utf8)
        let decodedRate = try? JSONDecoder().decode(BluetoothRateOrderData.self, from: liquidFallbackJSON)
        check(decodedRate?.resolvedOrderNo == "LIQ-001", "蓝牙费率响应 orderNo 为空时回退 liquidOrderNo")

        let yesterdayBle = UnpaidBill(orderId: "9001", orderNo: nil, consumeDate: "2026-11-30 22:15:08",
                                      consumeMoney: "1.36", description: nil)
        check(AutoDeductBillPolicy.plan(bills: [yesterdayBle, older], attemptedDates: []) ==
              .ready(["2026-11-27 23:50:00", "2026-11-30 22:15:08"]),
              "开水前自动代扣支持既有未支付账单与无订单号账单并按时间升序结清")
        if case .blocked = AutoDeductBillPolicy.plan(bills: [yesterdayBle], attemptedDates: ["2026-11-30 22:15:08"]) {
        } else {
            check(false, "结果未知的已尝试消费时间不重复自动代扣")
        }
    }
}
