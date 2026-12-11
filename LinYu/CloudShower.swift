import Foundation

/// 云端（4G）通道 —— 对照 Android 的 `data/ShowerController.kt`。
///
/// ## 两条通道的差别
///
/// | | 云端 `tcpDevice/*` | 蓝牙 `bluetooth/*` |
/// |---|---|---|
/// | 谁下发指令 | 服务端推给设备（要求设备自带 4G） | **手机当网关**，阀由本机写进设备 |
/// | 关阀 | 受理后复核订单已结束 | 必须 0x22 设备确认 |
/// | 结算 | 服务端自己算，App 只是查询 | App 采集 + 上传 |
///
/// 对蓝牙表调 `tcpDevice` 必然回 `306 设备不在线` —— 这是分流的意义。
enum CloudShower {

    // MARK: - 开阀

    enum OpenOutcome {
        /// 已成功开阀
        case opened(orderNo: String, consumeDate: String, autoDisCon: Int, preDeduct: Double?)
        /// 设备上本来就有订单（自己的），恢复它
        case resumed(orderNo: String, preDeduct: Double?)
        /// 别人正在用
        case inUseByOthers
        /// 服务端说设备不在线（306）→ 上层问用户要不要改用蓝牙
        case deviceOffline
        /// 服务端**明确拒绝**（success=false 且不是 306）。
        /// 只有这一类才可能和「欠费」有关，上层据此决定弹窗里要不要给「立即补扣」。
        case rejected(String)
        /// 本地/网络层面的失败（参数不全、请求发不出去、确认超时……）
        case failed(String)
    }

    /// 开阀。`budgetMs` 是轮询确认的总预算（Android 也是 6 秒）。
    static func open(snCode: String, budgetMs: Int = 6_000, allowNewOrder: Bool = true,
                     expectedOrderNo: String? = nil, project: ProjectAuthContext? = nil) async -> OpenOutcome {
        let generation = SessionWork.generation ?? Session.shared.requestGeneration
        guard SessionWork.isCurrent(generation) else { return .failed("登录状态已变化") }
        guard !snCode.isEmpty else { return .failed("设备信息不完整") }
        let deadline = Date().addingTimeInterval(Double(budgetMs) / 1000.0)

        // ① 设备上已有订单 → 直接恢复，不再下发
        do {
            let using = try await queryUsing(snCode: snCode, project: project)
            guard SessionWork.isCurrent(generation) else { return .failed("登录状态已变化") }
            if using.deviceInUse == true {
                guard let orderNo = using.ownedOrderNo(snCode: snCode) else {
                    if !allowNewOrder { ActiveOrderStore.remove(snCode) }
                    return .inUseByOthers
                }
                guard !ActiveOrderStore.wasFinished(snCode: snCode, orderNo: orderNo) else {
                    if !allowNewOrder { ActiveOrderStore.remove(snCode) }
                    return .failed("设备已关闭，请稍后重试")
                }
                if let expectedOrderNo, !expectedOrderNo.isEmpty, expectedOrderNo != orderNo {
                    if !allowNewOrder { ActiveOrderStore.remove(snCode) }
                    return .failed("原订单已变化，请核对设备")
                }
                let pre = using.data?.preDeductMoney?.value
                AppLog.shared.i("设备 \(snCode) 已有进行中订单 \(orderNo)，恢复")
                return .resumed(orderNo: orderNo, preDeduct: pre)
            }
            guard using.deviceInUse == false else {
                return .failed(using.displayMessage ?? "查询设备状态失败，请重试")
            }
            ActiveOrderStore.confirmIdle(snCode)
        } catch {
            return .failed(LoginFeedback.message(error, fallback: "查询设备状态失败，请重试"))
        }

        // 恢复/通知不是开新阀的授权：确认设备已空闲时清掉本地残留记录，防止死锁。
        guard SessionWork.isCurrent(generation) else { return .failed("登录状态已变化") }
        guard allowNewOrder else {
            ActiveOrderStore.remove(snCode)
            return .failed("原订单已结束，请重新开启")
        }

        // ② 下发开阀
        let rateResp: APIResponse<DownRateData>
        do {
            let data = try await ApiClient.post(
                "/order/tcpDevice/downRate/rateOrder",
                form: ["xfModel": "0", "snCode": snCode],
                project: project,
                tag: "downRate"
            )
            // ⚠️ 必须 decodeShell：业务失败（尤其是 306「设备不在线」）要能看得到 errorCode，
            // 而 `decode` 会把它变成异常，下面的 306 分支就永远走不到——
            // 结果就是「蓝牙表只能蓝牙开」这件事在 iOS 上无从触发。
            rateResp = try ApiClient.decodeShell(DownRateData.self, from: data, path: "downRate")
        } catch {
            return .failed("开阀请求失败：\(LoginFeedback.message(error))")
        }

        guard rateResp.success else {
            // ⚠️ errorCode 必须往上传：上层要靠它判断「是不是 306，该不该问用户改用蓝牙」
            if rateResp.errorCode == 306 {
                return .deviceOffline
            }
            return .rejected(rateResp.displayMessage ?? "开始失败")
        }

        // ③ 轮询确认（9 次 × 700ms）
        var opened = false
        var autoDisCon = rateResp.data?.autoDisConTime ?? 0
        var confirmedOrderNo = rateResp.data?.orderNo ?? ""
        let consumeDate = rateResp.data?.consumeDate ?? ""

        for i in 0 ..< 9 {
            if i > 0 && Date() >= deadline {
                // 超时未确认：设备可能已经开了（只是还没回执）
                AppLog.shared.w("开阀确认超时（预算 \(budgetMs)ms 用完）")
                break
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard SessionWork.isCurrent(generation) else { return .failed("登录状态已变化") }

            guard let r = try? await downRateResult(snCode: snCode, project: project) else { continue }
            guard SessionWork.isCurrent(generation) else { return .failed("登录状态已变化") }
            if r.success, let d = r.data, d.looksOpened,
               d.snCode?.isEmpty != false || d.snCode?.caseInsensitiveCompare(snCode) == .orderedSame {
                opened = true
                if let no = d.orderNo, !no.isEmpty { confirmedOrderNo = no }
                if let t = d.autoDisConTime, t > 0 { autoDisCon = t }
                break
            }
        }

        guard opened else {
            return .failed("开启结果未确认，请检查是否出水，勿重复开启")
        }

        AppLog.shared.i("云端开阀成功 orderNo=\(confirmedOrderNo) autoDisCon=\(autoDisCon)s")
        return .opened(
            orderNo: confirmedOrderNo,
            consumeDate: consumeDate,
            autoDisCon: autoDisCon,
            preDeduct: rateResp.data?.preDeductYuan
        )
    }

    // MARK: - 关阀

    enum CloseOutcome: Sendable {
        case closed
        case replaced(ownedByCurrentAccount: Bool)
        case failed(String)
        /// 请求有没有发出去都不确定 —— 不能当成功，也不能当失败
        case unconfirmed(String)

        var replacingOrderOwner: Bool? {
            if case let .replaced(owner) = self { return owner }
            return nil
        }
    }

    enum OrderPresence: Sendable {
        case original(String)
        case idle
        case differentOrder(ownedByCurrentAccount: Bool)
        case unknown

        var ended: CloseOutcome? {
            switch self {
            case .idle: return .closed
            case .differentOrder(let owner): return .replaced(ownedByCurrentAccount: owner)
            case .original, .unknown: return nil
            }
        }
    }

    static func close(snCode: String, orderNo: String, project: ProjectAuthContext? = nil,
                      confirmationPause: @escaping @Sendable () async throws -> Void = {
                          try await Task.sleep(nanoseconds: 1_000_000_000)
                      }) async -> CloseOutcome {
        let generation = SessionWork.generation ?? Session.shared.requestGeneration
        guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
        guard !snCode.isEmpty else { return .failed("设备信息不完整") }

        // 只对同一设备当前仍归本账户的原订单发送关阀。已有本地号也不能跳过核对。
        let initial = await orderPresence(snCode: snCode, orderNo: orderNo, project: project)
        guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
        if let ended = initial.ended { return ended }
        guard case let .original(no) = initial else { return .unconfirmed("当前订单未确认，请稍后重试") }
        if orderNo.isEmpty { ActiveOrderStore.updateOrderNo(snCode: snCode, orderNo: no) }

        let resp: APIResponse<EmptyData>
        guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
        do {
            let data = try await ApiClient.post(
                "/order/tcpDevice/closeOrder",
                form: ["snCode": snCode, "orderNo": no],
                project: project,
                tag: "closeOrder"
            )
            resp = try ApiClient.decodeShell(EmptyData.self, from: data, path: "closeOrder")
        } catch {
            // 请求本身失败 → 没有任何证据。再问一次服务端还开着没有
            guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
            let status = await orderPresence(snCode: snCode, orderNo: no, project: project)
            guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
            if let ended = status.ended { return ended }
            return .unconfirmed("关闭结果未确认，设备可能仍在出水")
        }

        if !resp.success, resp.errorCode != 307, resp.displayMessage?.contains("已在") != true {
            return .failed(resp.displayMessage ?? "关闭失败，请重试")
        }

        // 关阀受理后只复核原订单。设备已被别的订单使用时无需等它也空闲。
        let confirmed = await withTaskGroup(of: CloseOutcome?.self) { group in
            group.addTask {
                for attempt in 0...8 {
                    if attempt > 0 {
                        do { try await confirmationPause() } catch { return nil }
                    }
                    guard SessionWork.isCurrent(generation) else { return nil }
                    let status = await orderPresence(snCode: snCode, orderNo: no, project: project)
                    guard SessionWork.isCurrent(generation) else { return nil }
                    if let ended = status.ended { return ended }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
        guard SessionWork.isCurrent(generation) else { return .unconfirmed("登录状态已变化") }
        if let confirmed { return confirmed }
        return .unconfirmed("关闭结果未确认，设备可能仍在出水")
    }

    // MARK: - 结算

    // 结算逻辑已抽到 `SettlementEngine`（对照 Android 的 `data/SettlementEngine.kt`）：
    // 三态探询 + 零确认 + 账单列表回退 + 待对账登记全在那里。
    // 这里不再重复实现一份，否则两边判据一改就会不一致。

    // MARK: - 单接口封装

    static func queryUsing(snCode: String, project: ProjectAuthContext? = nil) async throws -> APIResponse<UsingOrderData> {
        let data = try await ApiClient.post(
            "/order/tcpDevice/query/rateOrder/using",
            form: ["xfModel": "0", "snCode": snCode],
            project: project,
            tag: "queryUsing"
        )
        // ⚠️ decodeShell：307（已有订单）是**正常语义**，走 decode 就被吞成 nil，
        // 于是「恢复已有订单」永远不生效，只能重复下发开阀。
        return try ApiClient.decodeShell(UsingOrderData.self, from: data, path: "queryUsing")
    }

    static func downRateResult(snCode: String, project: ProjectAuthContext? = nil) async throws -> APIResponse<DownRateResultData> {
        let data = try await ApiClient.post(
            "/order/tcpDevice/query/downRateResult",
            form: ["snCode": snCode],
            project: project,
            tag: "downRateResult"
        )
        return try ApiClient.decodeShell(DownRateResultData.self, from: data, path: "downRateResult")
    }

    /// 拿这次用水**真正的** orderNo：本地存了就用本地的，没存就问服务端并回填。
    ///
    /// ⚠️ **必须在关阀之前调**：关阀成功后订单就没了，`queryUsing` 再也问不出来。
    /// 所有需要 orderNo 的接口（结算、关阀）都靠它，拿不到就只能退化成按时间窗猜账单。
    static func resolveOrderNo(snCode: String, project: ProjectAuthContext? = nil) async -> String {
        let cached = ActiveOrderStore.find(snCode)?.orderNo ?? ""
        if !cached.isEmpty { return cached }
        let fresh = await queryOrderNo(snCode: snCode, project: project)
        if !fresh.isEmpty {
            ActiveOrderStore.updateOrderNo(snCode: snCode, orderNo: fresh)
            AppLog.shared.i("orderNo 本地缺失，已从服务端回填：\(fresh)")
        }
        return fresh
    }

    /// 查询设备上进行中订单的订单号，没有则返回空串
    static func queryOrderNo(snCode: String, project: ProjectAuthContext? = nil) async -> String {
        let response = try? await queryUsing(snCode: snCode, project: project)
        return response?.ownedOrderNo(snCode: snCode) ?? ""
    }

    static func orderPresence(snCode: String, orderNo: String, project: ProjectAuthContext? = nil) async -> OrderPresence {
        guard let response = try? await queryUsing(snCode: snCode, project: project),
              let occupied = response.deviceInUse else { return .unknown }
        if let responseSN = response.data?.snCode, !responseSN.isEmpty,
           responseSN.caseInsensitiveCompare(snCode) != .orderedSame { return .unknown }
        if !occupied { return .idle }
        if response.data?.isOwner == false { return .differentOrder(ownedByCurrentAccount: false) }
        guard let active = response.ownedOrderNo(snCode: snCode) else { return .unknown }
        if !orderNo.isEmpty && active != orderNo { return .differentOrder(ownedByCurrentAccount: true) }
        return .original(active)
    }
}

/// 一些接口只关心 `success`，`data` 是 null
struct EmptyData: Decodable {}
