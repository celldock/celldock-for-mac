import SwiftUI
import UniformTypeIdentifiers

/// Accumulated traffic of one SIM in one module, with its billing cycle.
struct TrafficUsageCard: View {
    @ObservedObject var store: TrafficUsageStore
    let line: TrafficUsageLine?
    @State private var window = TrafficUsageWindow.billingCycle
    @State private var isEditingPlan = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.tr("流量统计"))
                    .font(.appBodyStrong)
                Spacer()
                Picker(L10n.tr("时间范围"), selection: $window) {
                    ForEach(TrafficUsageWindow.allCases) { window in
                        Text(verbatim: window.localizedTitle).tag(window)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("TrafficUsageWindow")
            }
            if let line {
                content(for: line)
            } else {
                Text(L10n.tr("读取到模组和 SIM 卡后开始统计。"))
                    .font(.appCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .adaptiveGlassCard()
        .alert(L10n.tr("无法导出流量记录"), isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button(L10n.tr("好"), role: .cancel) {}
        } message: {
            Text(verbatim: exportError ?? "")
        }
    }

    @ViewBuilder
    private func content(for line: TrafficUsageLine) -> some View {
        let amount = store.amount(for: line, window: window)
        HStack(alignment: .firstTextBaseline, spacing: 24) {
            metric(L10n.tr("合计"), amount.total)
            metric(L10n.tr("下载"), amount.received)
            metric(L10n.tr("上传"), amount.sent)
            metric(L10n.tr("本次运行"), store.sessionAmounts[line]?.total ?? 0)
        }
        let plan = store.plan(for: line)
        let cycle = store.amount(for: line, window: .billingCycle)
        if let fraction = plan.usedFraction(cycle) {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: min(fraction, 1))
                    .tint(fraction >= 1 ? .red : (fraction >= 0.8 ? .orange : .accentColor))
                Text(L10n.tr(
                    "本账期已用 %@，占套餐 %@ 的 %lld%%",
                    NetworkSpeedFormatter.byteCount(cycle.total),
                    NetworkSpeedFormatter.byteCount(UInt64(plan.allowanceBytes)),
                    Int64((min(fraction, 99) * 100).rounded())
                ))
                .font(.appCaption)
                .foregroundStyle(.secondary)
            }
        }
        HStack(alignment: .top) {
            Text(L10n.tr("只统计 CellDock 运行期间经过此模组的流量，可能与运营商账单不同。"))
                .font(.appCaption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button(L10n.tr("套餐设置…")) { isEditingPlan = true }
                .controlSize(.small)
                .accessibilityIdentifier("TrafficUsagePlan")
                .popover(isPresented: $isEditingPlan) {
                    TrafficPlanEditor(plan: plan) { store.setPlan($0, for: line) }
                }
            Button(L10n.tr("导出 CSV…")) { export(line) }
                .controlSize(.small)
                .accessibilityIdentifier("TrafficUsageExport")
        }
    }

    private func metric(_ title: String, _ bytes: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.appCaption)
                .foregroundStyle(.secondary)
            Text(verbatim: NetworkSpeedFormatter.byteCount(bytes))
                .font(.appBodyStrong.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }

    private func export(_ line: TrafficUsageLine) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "CellDock-traffic-\(line.iccid.suffix(4))-\(window.rawValue).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(store.csv(for: line, window: window).utf8).write(to: url, options: .atomic)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

private struct TrafficPlanEditor: View {
    @State var plan: TrafficPlan
    let onChange: (TrafficPlan) -> Void

    var body: some View {
        Form {
            Picker(L10n.tr("每月账单日"), selection: $plan.billingDay) {
                ForEach(1 ... 31, id: \.self) { Text(verbatim: String($0)).tag($0) }
            }
            TextField(
                L10n.tr("套餐流量（GB，0 表示不设置）"),
                value: $plan.allowanceGB,
                format: .number
            )
        }
        .padding(16)
        .frame(width: 320)
        .onChange(of: plan) { _, value in
            var valid = value
            valid.allowanceGB = value.allowanceGB.isFinite ? min(max(value.allowanceGB, 0), 1_000_000) : 0
            onChange(valid)
        }
    }
}

private extension TrafficUsageWindow {
    var localizedTitle: String {
        switch self {
        case .today: return L10n.tr("今天")
        case .last24Hours: return L10n.tr("最近 24 小时")
        case .last7Days: return L10n.tr("最近 7 天")
        case .last30Days: return L10n.tr("最近 30 天")
        case .billingCycle: return L10n.tr("本账期")
        case .all: return L10n.tr("全部")
        }
    }
}
