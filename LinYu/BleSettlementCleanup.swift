import Foundation

/// 记账与设备清理是两个结果；清理失败不能把已记账订单上报作废。
struct BleSettlementResult {
    let uploadAccepted: Bool
    let recordCleared: Bool
    let amount: Double?
    static let failed = BleSettlementResult(uploadAccepted: false, recordCleared: false, amount: nil)
}

enum BleSettlementCleanup {
    /// 硬件已处于 state=3/6（已停水待结算）时，判断本机活跃订单是否允许直接补结算：
    /// 蓝牙通道在部分项目不返回 orderNo，且云端 queryUsing 对蓝牙表恒返回空，
    /// 仅当服务端明确返回不同的非空订单号时才拦截。
    static func canSettlePendingOrder(localOrderNo: String, serverOrderNo: String) -> Bool {
        localOrderNo.isEmpty || serverOrderNo.isEmpty || localOrderNo == serverOrderNo
    }

    @MainActor
    static func confirm(isCurrent: () -> Bool, writeBack: () async -> Void,
                        readState: () async -> Int?) async -> Bool {
        guard isCurrent(), !Task.isCancelled else { return false }
        await writeBack()
        guard isCurrent(), !Task.isCancelled else { return false }
        let state = await readState()
        guard isCurrent(), !Task.isCancelled else { return false }
        // 0x86 的 ACK 不能代替状态回读；未知、仍有遗留记录均不算已清理。
        return state == 0
    }
}
