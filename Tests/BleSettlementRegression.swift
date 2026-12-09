import Foundation

enum BleSettlementRegression {
    @MainActor
    static func run(check: (Bool, String) -> Void) async {
        // 使用独立 AES 实现生成的多块合成向量，防止 iOS 回退到默认 CBC。
        let encryptedFixture = "NlCkd/6YufeKIj3Oc++mjk1L5C+Ll64iaN1VgUKUfsDZNj7pe9t6rUxmHF0CZS5s"
        check(KlcxkjCrypto.decryptByAes(encryptedFixture) == "fixture-00112233445566778899AABBCCDDEEFF",
              "多块结算写回数据按 ECB 解密并移除填充")
        for state: Int? in [1, 3, 6, nil] {
            let cleared = await BleSettlementCleanup.confirm(isCurrent: { true }, retryDelay: {}, writeBack: {}, readState: { state })
            check(!cleared, "写回 ACK 不代替空闲确认：\(String(describing: state))")
        }
        var calls: [String] = []
        let cleared = await BleSettlementCleanup.confirm(isCurrent: { true }, retryDelay: {},
            writeBack: { calls.append("write") }, readState: { calls.append("query"); return 0 })
        check(cleared && calls == ["write", "query"], "写回后再查询，空闲才确认清理")
        let lostAck = await BleSettlementCleanup.confirm(isCurrent: { true }, retryDelay: {}, writeBack: {}, readState: { 0 })
        check(lostAck, "ACK 丢失或无清理包时仍可凭空闲状态确认")
        var retryStates = [3, 0]
        var retryWrites = 0
        let retriedClean = await BleSettlementCleanup.confirm(
            isCurrent: { true },
            maxAttempts: 2,
            retryDelay: {},
            writeBack: { retryWrites += 1 },
            readState: { retryStates.isEmpty ? nil : retryStates.removeFirst() }
        )
        check(retriedClean && retryWrites == 2, "0x86 初次写回仍停在待结算态时可重试清理成功")
        var stuckWrites = 0
        let stillStuck = await BleSettlementCleanup.confirm(
            isCurrent: { true },
            maxAttempts: 2,
            retryDelay: {},
            writeBack: { stuckWrites += 1 },
            readState: { 3 }
        )
        check(!stillStuck && stuckWrites == 2, "重试后仍未回到空闲时不假报已清理")
        func deviceState(_ code: Int) -> DeviceState {
            DeviceState(protocolType: "20", randomNumber: "01000000", state: code, devType: 0, a1: 1, mac: "C47F0EDC7CFE", payloadLength: 49)
        }
        var transitionReplies: [DeviceState?] = [nil, deviceState(1), deviceState(1), deviceState(3)]
        let settledState = await BleSettlementCleanup.waitForSettleState(
            isCurrent: { true },
            maxNullAttempts: 3,
            maxValveClosePolls: 4,
            delay: {},
            query: { transitionReplies.isEmpty ? nil : transitionReplies.removeFirst() }
        )
        check(settledState?.state == 3 && transitionReplies.isEmpty, "关阀重连查到 state=1 过渡态时继续轮询直到落稳到 state=3")
        let idleWait = await BleSettlementCleanup.waitForSettleState(
            isCurrent: { true },
            delay: {},
            query: { deviceState(0) }
        )
        check(idleWait?.state == 0, "重连即空闲时直接返回 state=0")
        let expiredWait = await BleSettlementCleanup.waitForSettleState(
            isCurrent: { false },
            delay: {},
            query: { deviceState(3) }
        )
        check(expiredWait == nil, "会话失效时停止轮询关阀状态")
        var current = true
        var queried = false
        let switched = await BleSettlementCleanup.confirm(isCurrent: { current },
            writeBack: { current = false }, readState: { queried = true; return 0 })
        check(!switched && !queried, "会话切换后不查询另一账户设备")
        current = true
        let late = await BleSettlementCleanup.confirm(isCurrent: { current },
            writeBack: {}, readState: { current = false; return 0 })
        check(!late, "会话过期后的旧查询不能确认清理")
        var written = false
        let invalid = await BleSettlementCleanup.confirm(isCurrent: { false },
            writeBack: { written = true }, readState: { 0 })
        check(!invalid && !written, "失效会话不写设备")
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await BleSettlementCleanup.confirm(isCurrent: { true },
                writeBack: { written = true }, readState: { 0 })
        }
        let cancelled = await task.value
        check(!cancelled && !written, "取消任务不继续设备写回")
        let accepted = BleSettlementResult(uploadAccepted: true, recordCleared: false, amount: 1.84)
        check(accepted.uploadAccepted && !accepted.recordCleared && accepted.amount == 1.84,
              "清理未确认保留记账与金额，不进入失败上报")
        check(!BleSettlementResult.failed.uploadAccepted && BleSettlementResult.failed.amount == nil,
              "未上传成功不冒充已记账")
        check(BleSettlementCleanup.canSettlePendingOrder(localOrderNo: "", serverOrderNo: ""),
              "蓝牙无订单号且云端无订单时允许对 state=3/6 补结算")
        check(BleSettlementCleanup.canSettlePendingOrder(localOrderNo: "", serverOrderNo: "ORD-1"),
              "本地无订单号时允许对已停水设备补结算")
        check(BleSettlementCleanup.canSettlePendingOrder(localOrderNo: "ORD-1", serverOrderNo: ""),
              "云端查询为空（蓝牙表常态）时允许对本地订单补结算")
        check(BleSettlementCleanup.canSettlePendingOrder(localOrderNo: "ORD-1", serverOrderNo: "ORD-1"),
              "云端与本地订单号一致时允许补结算")
        check(!BleSettlementCleanup.canSettlePendingOrder(localOrderNo: "ORD-1", serverOrderNo: "ORD-2"),
              "云端明确返回不同订单号时拒绝误清")
    }
}
