import Foundation

enum BleSettlementRegression {
    @MainActor
    static func run(check: (Bool, String) -> Void) async {
        // 使用独立 AES 实现生成的多块合成向量，防止 iOS 回退到默认 CBC。
        let encryptedFixture = "NlCkd/6YufeKIj3Oc++mjk1L5C+Ll64iaN1VgUKUfsDZNj7pe9t6rUxmHF0CZS5s"
        check(KlcxkjCrypto.decryptByAes(encryptedFixture) == "fixture-00112233445566778899AABBCCDDEEFF",
              "多块结算写回数据按 ECB 解密并移除填充")
        for state: Int? in [1, 3, 6, nil] {
            let cleared = await BleSettlementCleanup.confirm(isCurrent: { true }, writeBack: {}, readState: { state })
            check(!cleared, "写回 ACK 不代替空闲确认：\(String(describing: state))")
        }
        var calls: [String] = []
        let cleared = await BleSettlementCleanup.confirm(isCurrent: { true },
            writeBack: { calls.append("write") }, readState: { calls.append("query"); return 0 })
        check(cleared && calls == ["write", "query"], "写回后再查询，空闲才确认清理")
        let lostAck = await BleSettlementCleanup.confirm(isCurrent: { true }, writeBack: {}, readState: { 0 })
        check(lostAck, "ACK 丢失或无清理包时仍可凭空闲状态确认")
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
