//
//  IDARKGlass.swift
//  IDARK —— 液态玻璃工具层（UIKit 侧）
//
//  设计取舍：
//   · iOS 26/27 的 SwiftUI `.glassEffect` 需要 Xcode 26 SDK；本工程用 Xcode 16.4，
//     因此统一用 UIVisualEffectView(UIBlurEffect) + 1px 高光描边来还原液态玻璃观感，
//     部署目标仍是 iOS 15，真机（iOS 27）上会自动吃系统更新的材质渲染。
//   · 只提供"铺底 / 卡片 / 工具栏透明"三件套，不接管任何业务逻辑。
//

import UIKit

extension Notification.Name {
    /// 「我的 → 工具」行请求 Shell 打开二级页；userInfo["tool"] = apps / location / renew
    static let idarkOpenTool = Notification.Name("IDARKOpenToolNotification")
}

enum IDARKGlass {

    // MARK: - 基础

    /// 背景层材质：比 systemMaterial 更薄，才能透出壁纸的流动感。
    static var backgroundStyle: UIBlurEffect.Style { .systemUltraThinMaterial }

    /// 卡片材质：略厚一档，保证文字可读。
    static var cardStyle: UIBlurEffect.Style { .systemThinMaterial }

    static func blur(_ style: UIBlurEffect.Style) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        return view
    }

    // MARK: - 铺底

    /// 把一个模糊层铺到 view 的最底层并约束到四边（可重复调用，先移除旧的）。
    @discardableResult
    static func installBackground(in view: UIView, style: UIBlurEffect.Style = IDARKGlass.backgroundStyle) -> UIVisualEffectView {
        view.subviews
            .filter { $0.tag == 970_001 }
            .forEach { $0.removeFromSuperview() }

        let effectView = blur(style)
        effectView.tag = 970_001
        effectView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(effectView, at: 0)
        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: view.topAnchor),
            effectView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        return effectView
    }

    // MARK: - 卡片

    /// 生成一块玻璃卡片（模糊底 + 圆角 + 高光描边）。
    /// - Parameter tint: 叠加在模糊层上的颜色，nil 表示纯材质。
    static func card(cornerRadius: CGFloat = 22, tint: UIColor? = nil, borderAlpha: CGFloat = 0.08) -> UIVisualEffectView {
        let effectView = blur(cardStyle)
        let radius = cornerRadius
        effectView.layer.cornerRadius = radius
        effectView.layer.cornerCurve = .continuous
        effectView.layer.masksToBounds = true
        effectView.layer.borderWidth = 1
        effectView.layer.borderColor = UIColor.label.withAlphaComponent(borderAlpha).cgColor

        if let tint = tint {
            let overlay = UIView()
            overlay.backgroundColor = tint
            overlay.isUserInteractionEnabled = false
            overlay.translatesAutoresizingMaskIntoConstraints = false
            effectView.contentView.addSubview(overlay)
            NSLayoutConstraint.activate([
                overlay.topAnchor.constraint(equalTo: effectView.contentView.topAnchor),
                overlay.leadingAnchor.constraint(equalTo: effectView.contentView.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: effectView.contentView.trailingAnchor),
                overlay.bottomAnchor.constraint(equalTo: effectView.contentView.bottomAnchor),
            ])
        }
        return effectView
    }

    // MARK: - 工具栏

    /// 透明导航栏 + 玻璃背景（让内容从状态栏下方透上来，而不是一刀切的实心底色）。
    static func applyTranslucentAppearance(to navigationBar: UINavigationBar) {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.backgroundEffect = UIBlurEffect(style: backgroundStyle)
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [
            .foregroundColor: ShellTheme.primaryText,
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
        ]
        navigationBar.standardAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.isTranslucent = true
    }

    /// 玻璃 Tab Bar：去掉实心底色，保留模糊 + 顶部细线。
    static func applyTranslucentAppearance(to tabBar: UITabBar) {
        let appearance = UITabBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.backgroundEffect = UIBlurEffect(style: backgroundStyle)
        appearance.shadowColor = ShellTheme.separator

        let itemAppearance = UITabBarItemAppearance()
        itemAppearance.normal.iconColor = ShellTheme.secondaryText
        itemAppearance.normal.titleTextAttributes = [
            .foregroundColor: ShellTheme.secondaryText,
            .font: UIFont.systemFont(ofSize: 11, weight: .medium),
        ]
        itemAppearance.selected.iconColor = ShellTheme.primaryText
        itemAppearance.selected.titleTextAttributes = [
            .foregroundColor: ShellTheme.primaryText,
            .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
        ]
        appearance.stackedLayoutAppearance = itemAppearance
        appearance.inlineLayoutAppearance = itemAppearance
        appearance.compactInlineLayoutAppearance = itemAppearance

        tabBar.standardAppearance = appearance
        tabBar.scrollEdgeAppearance = appearance
        tabBar.isTranslucent = true
    }

    // MARK: - 图标

    /// 从 IDARK 图标集（Assets.xcassets 里的 SVG 矢量）取模板图标。
    /// 取不到时返回 nil，调用方自行回退，绝不 crash。
    static func icon(named name: String) -> UIImage? {
        UIImage(named: name)?.withRenderingMode(.alwaysTemplate)
    }
}
