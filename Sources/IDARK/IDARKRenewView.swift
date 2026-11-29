//
//  IDARKRenewView.swift
//  IDARK —— 续签中心（二级页）+ 到期小标
//
//  数据全部取自真实来源，界面里不放任何"看着能点、其实没实现"的控件：
//   · 到期时间 / 剩余天数：InstalledApp 里 isActive 应用的最早 expirationDate
//   · 本机端点：ConnectionConfig.shared 的模式与可达性
//   · 免 Wi-Fi 续签：CellularRefreshManager.shared（真开关，写 UserDefaults，后台续签直接读）
//

import UIKit
import SwiftUI

// MARK: - 到期数据

enum IDARKExpiry {

    struct Snapshot {
        var expiryDate: Date?
        var daysLeft: Int?
        var appCount: Int
    }

    /// 最早到期的那个应用的到期时间。
    static func snapshot(now: Date = Date()) -> Snapshot {
        let context = DatabaseManager.shared.viewContext
        let request = InstalledApp.fetchRequest()
        request.predicate = NSPredicate(format: "%K == YES", #keyPath(InstalledApp.isActive))
        let apps = (try? context.fetch(request)) ?? []

        let expiry = apps.map(\.expirationDate).min()
        let days: Int?
        if let expiry = expiry {
            days = Calendar.current.dateComponents([.day], from: now, to: expiry).day
        } else {
            days = nil
        }
        return Snapshot(expiryDate: expiry, daysLeft: days, appCount: apps.count)
    }
}

// MARK: - 颜色

enum IDARKPalette {

    /// 警示色：浅色赭红 / 深色暖橙，和原型里的两态一致。
    static var warn: Color {
        Color(UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0.88, green: 0.51, blue: 0.42, alpha: 1)
                : UIColor(red: 0.66, green: 0.27, blue: 0.18, alpha: 1)
        })
    }

    static var ink: Color { Color(uiColor: ShellTheme.primaryText) }
    static var ink2: Color { Color(uiColor: ShellTheme.secondaryText) }
    static var hairline: Color { Color.primary.opacity(0.08) }
}

// MARK: - 倒计时小标

struct IDARKCountdownBadge: View {

    /// 剩余天数；nil 表示没有可续签的应用。
    var days: Int?
    /// 总周期（默认 7 天），用于圆环进度。
    var cycle: Int = 7

    private var progress: CGFloat {
        guard let days = days, cycle > 0 else { return 0 }
        return CGFloat(max(0, min(days, cycle))) / CGFloat(cycle)
    }

    private var isWarning: Bool {
        guard let days = days else { return false }
        return days <= 3
    }

    private var tint: Color { isWarning ? IDARKPalette.warn : IDARKPalette.ink }

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .stroke(IDARKPalette.ink.opacity(0.18), lineWidth: 1.6)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(tint, lineWidth: 1.6)
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 12, height: 12)

            if let days = days {
                Text("\(days)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(tint)
                Text("天")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(tint.opacity(0.9))
            } else {
                Text("未装")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(IDARKPalette.ink2)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
    }
}

// MARK: - 玻璃卡片

struct IDARKGlassCardModifier: ViewModifier {

    var cornerRadius: CGFloat = 26

    func body(content: Content) -> some View {
        content
            .background(
                .ultraThinMaterial,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

extension View {
    func idarkGlassCard(cornerRadius: CGFloat = 26) -> some View {
        modifier(IDARKGlassCardModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - 小标数据

/// 容器页标题旁的小标用它取"还剩几天"。
/// 只在页面出现时读一次 CoreData，不订阅变更，避免容器页被频繁重算。
final class IDARKCountdownStore: ObservableObject {

    static let shared = IDARKCountdownStore()

    @Published var days: Int?

    private init() {}

    func reload() {
        days = IDARKExpiry.snapshot().daysLeft
    }
}

// MARK: - 续签页

final class IDARKRenewModel: ObservableObject {

    @Published var daysLeft: Int?
    @Published var expiryText: String = "—"
    @Published var appCount: Int = 0
    @Published var endpointText: String = "—"
    @Published var shortcutText: String = "—"
    @Published var cellularEnabled: Bool = false
    @Published var cellularSupported: Bool = true

    func reload() {
        let snapshot = IDARKExpiry.snapshot()
        daysLeft = snapshot.daysLeft
        appCount = snapshot.appCount

        if let date = snapshot.expiryDate {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            expiryText = formatter.string(from: date)
        } else {
            expiryText = "暂无在续签的应用"
        }

        let config = ConnectionConfig.shared
        let mode = config.useLocalVPN ? "本地 VPN" : "远程直连"
        if let reachable = config.effectiveEndpointReachable {
            endpointText = mode + (reachable ? " · 可达" : " · 不可达")
        } else {
            endpointText = mode
        }

        let cellular = CellularRefreshManager.shared
        cellularSupported = cellular.isSupported
        cellularEnabled = cellular.isEnabled
        if cellular.isSupported, cellular.isEnabled {
            shortcutText = cellular.turnOffDataShortcutName
        } else {
            shortcutText = "未启用"
        }
    }

    func setCellularEnabled(_ isOn: Bool) {
        CellularRefreshManager.shared.setEnabled(isOn)
        cellularEnabled = isOn
        reload()
    }
}

struct IDARKRenewView: View {

    @StateObject private var model = IDARKRenewModel()

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ringCard
                statusCard
                cellularCard
                footnote
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(backgroundLayer)
        .navigationTitle("续签")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reload() }
    }

    // 背景：浅灰/近黑 + 两团极淡的冷色光晕，让上面的玻璃卡真的"透"出东西来
    private var backgroundLayer: some View {
        ZStack {
            Color(uiColor: ShellTheme.background)
            RadialGradient(
                colors: [Color(red: 0.42, green: 0.47, blue: 0.56).opacity(0.22), .clear],
                center: .topTrailing,
                startRadius: 4,
                endRadius: 420
            )
            RadialGradient(
                colors: [Color(red: 0.55, green: 0.57, blue: 0.60).opacity(0.16), .clear],
                center: .bottomLeading,
                startRadius: 4,
                endRadius: 460
            )
        }
        .ignoresSafeArea()
    }

    // MARK: 圆环

    private var ringCard: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(IDARKPalette.ink.opacity(0.14), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: ringProgress)
                    .stroke(ringTint, lineWidth: 3)
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text(model.daysLeft.map { "\($0)" } ?? "—")
                        .font(.system(size: 34, weight: .semibold).monospacedDigit())
                        .foregroundColor(ringTint)
                    Text("天")
                        .font(.system(size: 12))
                        .foregroundColor(IDARKPalette.ink2)
                }
            }
            .frame(width: 132, height: 132)
            .padding(.top, 8)

            Text(model.expiryText)
                .font(.system(size: 13))
                .foregroundColor(IDARKPalette.ink2)

            Text(model.appCount > 0 ? "在续签 \(model.appCount) 个应用" : "没有需要续签的应用")
                .font(.system(size: 12))
                .foregroundColor(IDARKPalette.ink2.opacity(0.85))
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .idarkGlassCard()
    }

    private var ringProgress: CGFloat {
        guard let days = model.daysLeft else { return 0 }
        return CGFloat(max(0, min(days, 7))) / 7
    }

    private var ringTint: Color {
        guard let days = model.daysLeft else { return IDARKPalette.ink2 }
        return days <= 3 ? IDARKPalette.warn : IDARKPalette.ink
    }

    // MARK: 状态

    private var statusCard: some View {
        VStack(spacing: 0) {
            statusRow(title: "本机端点", value: model.endpointText)
            divider
            statusRow(title: "到期时间", value: model.expiryText)
            divider
            statusRow(title: "蜂窝快捷指令", value: model.shortcutText)
        }
        .idarkGlassCard()
    }

    private var cellularCard: some View {
        VStack(spacing: 0) {
            if model.cellularSupported {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("免 Wi-Fi 续签")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(IDARKPalette.ink)
                        Text("关掉 Wi-Fi，用蜂窝数据重建本机端点再续签")
                            .font(.system(size: 12))
                            .foregroundColor(IDARKPalette.ink2)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { model.cellularEnabled },
                        set: { model.setCellularEnabled($0) }
                    ))
                    .labelsHidden()
                    .tint(IDARKPalette.ink)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            } else {
                statusRow(title: "免 Wi-Fi 续签", value: "此设备不支持")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
            }
        }
        .idarkGlassCard()
    }

    private var footnote: some View {
        Text("这个开关写入的是后台续签真实读取的配置；开关打开后，无线局域网不可用时续签会先切到蜂窝数据重建端点，再连回电脑端配对。")
            .font(.system(size: 12))
            .foregroundColor(IDARKPalette.ink2)
            .padding(.horizontal, 6)
            .padding(.top, 2)
    }

    // MARK: 小件

    private func statusRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(IDARKPalette.ink)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13))
                .foregroundColor(IDARKPalette.ink2)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var divider: some View {
        Rectangle()
            .fill(IDARKPalette.hairline)
            .frame(height: 1)
            .padding(.leading, 16)
    }
}
