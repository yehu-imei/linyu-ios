import SwiftUI

/// 账单页 —— 逐条对照 Android 的 `WalletScreen.kt`。
///
/// 自上而下：余额标题 → 余额卡 → 消费趋势 → 账单（**最近 20 次**）→ 账单详情弹窗。
struct WalletScreenView: View {
    @ObservedObject private var widgets = WidgetBridge.shared
    @EnvironmentObject private var session: Session
    @Environment(\.appColors) private var colors
    @Environment(\.openURL) private var openURL

    /// 账单/余额由容器层持有（对照 Android 的 MainViewModel），
    /// 页面切走再切回来不会重新请求
    @ObservedObject var store: AppDataStore
    @ObservedObject var flow: ShowerFlow
    /// 未支付账单 + 代扣（对照 Android 的 MainViewModel 同名部分）
    @ObservedObject var deduct: DeductService
    let trendPluginInstalled: Bool
    let onManualBalanceChanged: () -> Void

    @State private var detailBill: BillDTO?
    /// 待确认的代扣账单。这是动钱的操作，不弹确认框直接扣太莽了
    @State private var pendingDeduct: BillDTO?
    @State private var showEditDialog = false
    @State private var showRechargeDialog = false
    @State private var editValue = ""
    @State private var editAccount: ProjectAuthContext?
    @State private var trendEnabled = Prefs.trendEnabled
    /// 默认显示「这一侧确实有余额」的账户：没开一卡通时直接看趣智校园余额，
    /// 不用先看一个空的「一卡通余额」。用户手动切换过就以用户为准，
    /// 避免余额刷新时视图又跳回去。
    @State private var pickedWalletBalance = false
    @State private var walletBalancePicked = false
    private var showWalletBalance: Bool {
        walletBalancePicked ? pickedWalletBalance
            : (!BalanceEstimator.hasCampusBalance && BalanceEstimator.hasWalletBalance)
    }

    /// 列表只显示最近 20 次（对照 Android 的 `billList = all.take(20)`）
    private var recent: [BillDTO] { Array(store.bills.prefix(20)) }

    private var balanceTitle: String { showWalletBalance ? "趣智校园余额" : "一卡通余额" }
    private var selectedBalance: Double? { showWalletBalance ? BalanceEstimator.walletYuan : BalanceEstimator.campusYuan }
    private var canEstimate: Bool { !showWalletBalance && !BalanceEstimator.hasRealBalance }
    private var estimate: Double? {
        guard canEstimate, store.balanceBillsLoaded else { return nil }
        return BalanceEstimator.estimate(store.balanceBills)
    }
    private var displayBalance: Double? { selectedBalance ?? estimate }
    private var balanceSource: String {
        if estimate != nil { return "仅通过初始金额和账单进行估算，并非真实余额" }
        if showWalletBalance {
            return selectedBalance == nil ? "暂未获取到趣智校园余额" : "来自趣智校园账户的实时余额"
        }
        return selectedBalance == nil ? "暂未获取到一卡通余额" : "来自校园卡账户的实时余额"
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        pickedWalletBalance = !showWalletBalance
                        walletBalancePicked = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(balanceTitle)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(colors.textPrimary)
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 14))
                                .foregroundStyle(colors.textSecondary)
                                .accessibilityHidden(true)
                        }
                        .frame(height: PageLayout.titleHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InstantButtonStyle())
                    .accessibilityHint(showWalletBalance ? "查看一卡通余额" : "查看趣智校园余额")
                    .frame(height: PageLayout.headerHeight, alignment: .top)

                    balanceCard
                        .padding(.top, 16)

                    if trendPluginInstalled && trendEnabled {
                        SpendingTrendCard(bills: store.bills, loading: store.loading && !store.loaded)
                            .padding(.top, 24)
                    }

                    Text("账单")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(colors.textPrimary)
                        .padding(.top, 24)
                    Text("最近20次消费记录")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.textSecondary)
                        .padding(.top, 2)

                    if store.loading && !store.loaded {
                        HStack {
                            Spacer()
                            ProgressView().tint(colors.accent)
                            Spacer()
                        }
                        .padding(24)
                    } else if recent.isEmpty && store.billsError != nil {
                        Button("获取账单失败，请重试") { Task { await store.reload() } }
                            .foregroundStyle(colors.accent).padding(.top, 12)
                    } else if recent.isEmpty && store.loaded {
                        Text("暂无账单数据")
                            .font(.system(size: 14))
                            .foregroundStyle(colors.textSecondary)
                            .padding(.top, 12)
                    } else if !recent.isEmpty {
                        // ⚠️ 在循环外取一次：`unpaidConsumeDates` 是计算属性，
                        // 写进 ForEach 里的话每渲染一行就重建一次整个 Set
                        let unpaidDates = deduct.unpaidConsumeDates
                        VStack(spacing: 8) {
                            ForEach(recent) { bill in
                                billCard(
                                    bill,
                                    unpaid: store.isDefaultBill(bill) && (bill.consumeDate.map { unpaidDates.contains($0) } ?? false),
                                    deducting: store.isDefaultBill(bill) && deduct.deductingConsumeDate == bill.consumeDate,
                                    onDeduct: { pendingDeduct = bill }
                                )
                            }
                        }
                        .padding(.top, 12)
                    }

                    if !recent.isEmpty, let error = store.billsError {
                        Button(error) { Task { await store.reload() } }
                            .foregroundStyle(colors.accent).padding(.top, 12)
                    }

                    Color.clear.frame(height: 100)   // 给悬浮导航栏留位置
                }
                .padding(.horizontal, PageLayout.horizontalInset)
                .padding(.vertical, PageLayout.topInset)
            }
            .clipped()
            .refreshable {
                await store.reload()
                await deduct.load()
            }
        }
        .task { await load() }
        .task { await openWidgetBill() }
        .onChange(of: widgets.pendingBillID) { _ in Task { await openWidgetBill() } }
        .onAppear { trendEnabled = Prefs.trendEnabled }
        .overlay {
            if let b = detailBill {
                billDetailDialog(b)
            }
            if showEditDialog {
                manualBalanceDialog
            }
            if showRechargeDialog {
                rechargeDialog
            }
            if let bill = pendingDeduct {
                DeductConfirmDialogView(
                    amount: bill.yuan,
                    detail: String((bill.consumeDate ?? "").prefix(16)),
                    onConfirm: {
                        pendingDeduct = nil
                        Task { await requestDeduct(bill) }
                    },
                    onDismiss: { pendingDeduct = nil }
                )
            }
        }
    }

    // MARK: - 余额卡

    @MainActor private func openWidgetBill() async {
        guard let id = widgets.pendingBillID else { return }
        widgets.pendingBillID = nil
        guard !id.isEmpty else { return }
        func matchingBill() -> BillDTO? {
            if let exact = store.bills.first(where: { $0.id == id }) { return exact }
            let oldMatches = store.balanceBills.filter { $0.orderId == id }
            return oldMatches.count == 1 ? oldMatches[0] : nil
        }
        if let bill = matchingBill() { detailBill = bill; return }
        await store.reload()
        if let bill = matchingBill() { detailBill = bill }
        else { flow.toast = "未找到这笔账单，请刷新" }
    }

    private var balanceCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("账户余额 (元)")
                    .font(.system(size: 14))
                    .foregroundStyle(colors.textSecondary)
                Spacer()
                // 拿到真实余额后「手动填写」就藏起来：估算值会被真实值覆盖，
                // 摆在那儿只会让人以为填了能改数字
                if showWalletBalance {
                    rechargeButton
                } else if canEstimate {
                    Button {
                        guard let account = try? ProjectAuthRepository.defaultContext() else { return }
                        // 预填**当前显示的余额**，不是上次填的初始值
                        editValue = displayBalance.map { MoneyFormat.format($0) }
                            ?? Prefs.manualBalance.map { MoneyFormat.format($0.amount) } ?? "0"
                        editAccount = account
                        showEditDialog = true
                    } label: {
                        Text("手动填写")
                            .font(.system(size: 13))
                            .foregroundStyle(colors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(InstantButtonStyle())
                }
            }

            Text(displayBalance.map { "¥ \(MoneyFormat.format($0))" } ?? "¥ —")
                .font(.system(size: 36, weight: .bold))
                .foregroundStyle(colors.textPrimary)
                .padding(.top, 4)

            Text(balanceSource)
                .font(.system(size: 11))
                .foregroundStyle(colors.textSecondary)
                .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .linyuCard(colors)
    }

    private var rechargeButton: some View {
        Button {
            showRechargeDialog = true
        } label: {
            HStack(spacing: 3) {
                Text("充值").font(.system(size: 13, weight: .semibold))
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(colors.accent)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .background(colors.accent.opacity(0.10), in: Capsule())
        }
        .buttonStyle(InstantButtonStyle())
    }

    private func openRechargeMiniProgram(url: String, fallbackToast: String) {
        showRechargeDialog = false
        guard let target = URL(string: url) else { return }
        openURL(target) { accepted in
            guard !accepted else { return }
            flow.toast = fallbackToast
        }
    }

    // MARK: - 账单卡片

    private func billCard(
        _ bill: BillDTO,
        unpaid: Bool = false,
        deducting: Bool = false,
        onDeduct: @escaping () -> Void = {}
    ) -> some View {
        let typeColor: Color = bill.isDrinkingWaterBill
            ? Color(hex: 0x10B981)
            : (bill.deviceTypeLabel.contains("洗手台") ? Color(hex: 0xFF9800) : colors.accent)

        return Button {
            detailBill = bill
        } label: {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(bill.deviceEmoji) \(bill.displayNamePart)")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Text(bill.deviceTypeLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(typeColor)
                    Text(String((bill.consumeDate ?? "").prefix(16)))
                        .font(.system(size: 12))
                        .foregroundStyle(colors.textSecondary)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 6) {
                    Text("-¥ \(bill.yuan.map { MoneyFormat.format($0) } ?? "—")")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(colors.danger)

                    // 只有服务端说这条**没扣成功**时才出现按钮。判断依据是
                    // `/order/weixinScorePay/unPay/queryBill` 的返回，不去猜账单字段含义。
                    if unpaid {
                        Button(action: onDeduct) {
                            Text(deducting ? "扣款中…" : "请求代扣")
                                .font(.system(size: 12))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(deducting ? colors.textSecondary.opacity(0.4) : colors.warning)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(InstantButtonStyle())
                        .disabled(deducting)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .linyuCard(colors, radius: 14)
        }
        .buttonStyle(PressableCardStyle())
    }

    // MARK: - 弹窗

    private func billDetailDialog(_ dto: BillDTO) -> some View {
        DialogScrim(onTapOutside: { detailBill = nil }) {
            AlertCard(title: "账单详情", titleAlign: .leading) {
                VStack(spacing: 0) {
                    DetailRowView(label: "设备名", value: dto.displayNamePart)
                    DetailRowView(label: "设备类型", value: dto.deviceTypeLabel)
                    DetailRowView(label: "消费金额", value: "-¥ \(dto.yuan.map { MoneyFormat.format($0) } ?? "—")")
                    DetailRowView(label: "消费时间", value: String((dto.consumeDate ?? "").prefix(19)))
                    DetailRowView(label: "订单号", value: dto.orderId ?? "-")
                }
            } actions: {
                DialogFilledButton(title: "确定", color: colors.accent) { detailBill = nil }
            }
        }
    }

    private var rechargeDialog: some View {
        DialogScrim(onTapOutside: { showRechargeDialog = false }) {
            AlertCard(title: "选择充值方式", titleAlign: .leading) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("请选择充值渠道（跳转官方小程序）")
                        .font(.system(size: 13))
                        .foregroundStyle(colors.textSecondary)
                    rechargeOptionCard(
                        title: "微信小程序充值",
                        subtitle: "跳转「趣智校园」微信小程序首页"
                    ) {
                        openRechargeMiniProgram(
                            url: "weixin://dl/business/?appid=wx2ded7c2a06ef15ea&path=pages/index/index",
                            fallbackToast: "无法打开小程序，请在微信搜索「趣智校园」"
                        )
                    }
                    rechargeOptionCard(
                        title: "支付宝小程序充值",
                        subtitle: "跳转「趣智校园」支付宝小程序"
                    ) {
                        openRechargeMiniProgram(
                            url: "alipays://platformapi/startapp?appId=2018090661238647&page=pages%2Frecharge%2Frecharge",
                            fallbackToast: "无法打开小程序，请在支付宝搜索「趣智校园」"
                        )
                    }
                }
            } actions: {
                DialogTextButton(title: "取消", color: colors.accent) { showRechargeDialog = false }
            }
        }
    }

    private func rechargeOptionCard(title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(colors.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.surfaceVariant.opacity(0.7), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(colors.border, lineWidth: 0.8)
            )
        }
        .buttonStyle(InstantButtonStyle())
    }

    private var manualBalanceDialog: some View {
        DialogScrim(onTapOutside: { showEditDialog = false }) {
            AlertCard(title: "手动填写余额", titleAlign: .leading) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("请输入账户当前余额")
                        .font(.system(size: 14))
                        .foregroundStyle(colors.textSecondary)
                    Text("此操作仅用于本地估算，不会修改账户真实余额")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.textSecondary)
                    TextField("余额 (元)", text: $editValue)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .padding(.top, 8)
                }
            } actions: {
                DialogTextButton(title: "取消", color: colors.accent) { showEditDialog = false }
                DialogFilledButton(title: "保存", color: colors.accent) {
                    guard let editAccount, Prefs.saveManualBalance(editValue, account: editAccount) else {
                        flow.toast = "无法保存余额，请重新打开后重试"
                        showEditDialog = false
                        return
                    }
                    showEditDialog = false
                    onManualBalanceChanged()
                }
                .disabled(editValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false &&
                          Double(editValue.trimmingCharacters(in: .whitespacesAndNewlines))?.isFinite != true)
            }
        }
    }

    /// 单笔代扣 + 结果文案。
    ///
    /// ⚠️ 结果未知**不能说失败**：请求可能已经发出去了，
    /// 说失败就是在鼓励用户再点一次 → 扣两次。
    private func requestDeduct(_ bill: BillDTO) async {
        guard store.isDefaultBill(bill) else { return }
        guard let date = bill.consumeDate, !date.isEmpty else {
            flow.toast = "账单信息不完整，无法代扣"
            return
        }
        switch await deduct.requestDeduct(consumeDate: date) {
        case .ok:
            flow.toast = "代扣成功"
        case let .failed(_, reason):
            flow.toast = reason ?? "代扣失败"
        case .unknown:
            flow.toast = "结果未知，请下拉刷新确认后再操作"
        }
    }

    // MARK: - 加载

    private func load() async {
        await store.loadIfNeeded()
        // 进页面拉一次未支付列表 —— 残留账单是服务端状态，只有它说了算
        await deduct.load()
        trendEnabled = Prefs.trendEnabled
    }
}
