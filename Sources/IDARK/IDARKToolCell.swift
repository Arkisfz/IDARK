//
//  IDARKToolCell.swift
//  IDARK —— 「我的 → 工具」组的行
//
//  为什么不复用上游 SettingRowCell：上游只接受 SF Symbol 名字，而 IDARK 的图标
//  要求是统一 24×24、1.75px 描边的 SVG 细线集（存在 Assets.xcassets 里）。
//  这里自带一个轻量 cell，只做图标 + 标题 + 右侧细箭头，圆角与分组卡片一致。
//

import UIKit

final class IDARKToolCell: UITableViewCell {

    static let reuseIdentifier = "IDARKToolCell"

    enum CardPosition {
        case single, top, middle, bottom
    }

    private let cardView = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let chevronView = UIImageView()

    private var showsSeparator = true
    private let separatorLine = UIView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .default

        cardView.backgroundColor = ShellTheme.card
        cardView.clipsToBounds = true
        contentView.addSubview(cardView)

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = ShellTheme.accentColor
        cardView.addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = ShellTheme.primaryText
        cardView.addSubview(titleLabel)

        chevronView.image = IDARKGlass.icon(named: "icon-chevron")
        chevronView.contentMode = .scaleAspectFit
        chevronView.tintColor = ShellTheme.secondaryText.withAlphaComponent(0.55)
        cardView.addSubview(chevronView)

        separatorLine.backgroundColor = ShellTheme.separator
        cardView.addSubview(separatorLine)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(iconName: String, title: String, position: CardPosition) {
        iconView.image = IDARKGlass.icon(named: iconName)
        titleLabel.text = title
        showsSeparator = (position == .top || position == .middle)

        let radius = ShellTheme.cardCornerRadius
        cardView.layer.cornerRadius = radius
        cardView.layer.cornerCurve = .continuous
        switch position {
        case .single, .top, .middle:
            cardView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                            .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            if position == .top {
                cardView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            } else if position == .middle {
                cardView.layer.maskedCorners = []
            }
        case .bottom:
            cardView.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        }
        separatorLine.isHidden = !showsSeparator
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        cardView.frame = contentView.bounds

        let iconSide: CGFloat = 20
        iconView.frame = CGRect(
            x: 16,
            y: (contentView.bounds.height - iconSide) / 2,
            width: iconSide,
            height: iconSide)

        let chevronWidth: CGFloat = 8
        chevronView.frame = CGRect(
            x: contentView.bounds.width - 16 - chevronWidth,
            y: (contentView.bounds.height - 12) / 2,
            width: chevronWidth,
            height: 12)

        titleLabel.frame = CGRect(
            x: iconView.frame.maxX + 12,
            y: 0,
            width: chevronView.frame.minX - (iconView.frame.maxX + 12) - 8,
            height: contentView.bounds.height)

        separatorLine.frame = CGRect(
            x: 16,
            y: contentView.bounds.height - 1 / UIScreen.main.scale,
            width: contentView.bounds.width - 16,
            height: 1 / UIScreen.main.scale)
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        cardView.backgroundColor = highlighted ? ShellTheme.cardHighlighted : ShellTheme.card
    }
}
