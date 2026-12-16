// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import SessionUIKit
import SessionMessagingKit
import SessionUtilitiesKit

/// A group's member count (including any selected contacts) against its member limit, shown under a screen's title
struct GroupCapacityInfo: Equatable {
    let total: Int
    let limit: Int
    
    var capacity: LibSession.GroupMemberLimit.Capacity {
        LibSession.GroupMemberLimit.capacity(total: total, limit: limit)
    }
}

final class SessionTableViewTitleView: UIView {
    private static let maxWidth: CGFloat = UIScreen.main.bounds.width - 44 * 2 - 16 * 2
    private var oldSize: CGSize = .zero
    
    override var intrinsicContentSize: CGSize {
        return CGSize(
            width: UIView.noIntrinsicMetric,
            height: contentHeight(width: Self.maxWidth)
        )
    }

    // MARK: - UI Components
    
    private lazy var titleLabel: UILabel = {
        let result: UILabel = UILabel()
        result.setContentCompressionResistancePriority(.required, for: .vertical)
        result.font = .boldSystemFont(ofSize: Values.mediumFontSize)
        result.themeTextColor = .textPrimary
        result.lineBreakMode = .byTruncatingTail
        
        return result
    }()

    private lazy var subtitleLabel: UILabel = {
        let result: UILabel = UILabel()
        result.font = .systemFont(ofSize: Values.miniFontSize)
        result.themeTextColor = .textPrimary
        result.lineBreakMode = .byWordWrapping
        result.numberOfLines = 0
        result.textAlignment = .center
        result.set(.width, lessThanOrEqualTo: Self.maxWidth)
        
        return result
    }()
    
    private lazy var capacityView: GroupCapacityView = GroupCapacityView()
    
    private lazy var stackView: UIStackView = {
        let result = UIStackView(arrangedSubviews: [ titleLabel, subtitleLabel, capacityView ])
        result.axis = .vertical
        result.alignment = .center
        result.spacing = 2
        
        return result
    }()
    
    // MARK: - Initialization
    
    init() {
        super.init(frame: .zero)
        
        clipsToBounds = false
        addSubview(stackView)
        
        stackView.pin(.top, to: .top, of: self)
        stackView.pin(.leading, to: .leading, of: self)
        stackView.pin(.trailing, to: .trailing, of: self)
        stackView.pin(.bottom, to: .bottom, of: self)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    required init?(coder: NSCoder) {
        preconditionFailure("Use init() instead.")
    }

    // MARK: - Content
    
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        return CGSize(width: size.width, height: contentHeight(width: min(size.width, Self.maxWidth)))
    }
    
    private func contentHeight(width: CGFloat) -> CGFloat {
        let constrainedSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        let visibleRowHeights: [CGFloat] = [
            titleLabel.sizeThatFits(constrainedSize).height,
            (subtitleLabel.isHidden ? nil : subtitleLabel.sizeThatFits(constrainedSize).height),
            (capacityView.isHidden ? nil : capacityView.systemLayoutSizeFitting(constrainedSize).height)
        ].compactMap { $0 }
        
        return (
            visibleRowHeights.reduce(0, +) +
            (CGFloat(visibleRowHeights.count - 1) * stackView.spacing)
        )
    }
    
    public func update(title: String, subtitle: String?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.update(title: title, subtitle: subtitle)
            }
            return
        }
        
        self.titleLabel.text = title
        self.subtitleLabel.text = (subtitle ?? "")
        self.subtitleLabel.isHidden = (self.subtitleLabel.text?.isEmpty != false)
        updateTitleFont()
        
        invalidateIntrinsicContentSize()
    }
    
    /// The title is made smaller whenever there is a line below it, so both fit in the navigation bar
    private func updateTitleFont() {
        self.titleLabel.font = .boldSystemFont(
            ofSize: (!subtitleLabel.isHidden || !capacityView.isHidden ?
                Values.largeFontSize :
                Values.veryLargeFontSize
            )
        )
    }
    
    /// Shows the group's member count against its limit with a progress bar, or hides them if `capacity` is `nil`
    @MainActor public func update(capacity: GroupCapacityInfo?) {
        capacityView.update(capacity: capacity)
        
        updateTitleFont()
        invalidateIntrinsicContentSize()
    }
}

// MARK: - GroupCapacityView

/// A group's member count against its limit followed by a progress bar, coloured by how much room is left
final class GroupCapacityView: UIView {
    private static let barWidth: CGFloat = 80
    
    private lazy var label: UILabel = {
        let result: UILabel = UILabel()
        result.font = .systemFont(ofSize: Values.miniFontSize)
        result.themeTextColor = .textSecondary
        result.accessibilityIdentifier = "group-member-count"
        
        return result
    }()
    
    private lazy var bar: UIProgressView = {
        let result: UIProgressView = UIProgressView(progressViewStyle: .bar)
        result.themeTrackTintColor = .borderSeparator
        result.layer.cornerRadius = 2
        result.clipsToBounds = true
        result.set(.width, to: GroupCapacityView.barWidth)
        result.set(.height, to: 4)
        result.accessibilityIdentifier = "group-member-count-bar"
        
        return result
    }()
    
    init() {
        super.init(frame: .zero)
        
        isHidden = true
        
        let stackView: UIStackView = UIStackView(arrangedSubviews: [ label, bar ])
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = Values.smallSpacing
        addSubview(stackView)
        stackView.pin(to: self)
    }
    
    required init?(coder: NSCoder) {
        preconditionFailure("Use init() instead.")
    }
    
    /// Hides the view if `capacity` is `nil`
    @MainActor func update(capacity: GroupCapacityInfo?) {
        isHidden = (capacity == nil)
        
        guard let capacity: GroupCapacityInfo = capacity else { return }
        
        /// The count turns red as well once the group is full, so the state never relies on the bar's colour alone
        label.text = "\(capacity.total.formatted())/\(capacity.limit.formatted())" // stringlint:ignore
        label.themeTextColor = (capacity.capacity == .full ? .danger : .textSecondary)
        bar.progress = (capacity.limit > 0 ?
            Float(min(capacity.total, capacity.limit)) / Float(capacity.limit) :
            1
        )
        bar.themeProgressTintColor = {
            switch capacity.capacity {
                case .normal: return .primary
                case .nearlyFull: return .warning
                case .full: return .danger
            }
        }()
        
        /// UI tests read the bar's state from this rather than its colour, so it isn't localised
        bar.accessibilityValue = {
            switch capacity.capacity {
                case .normal: return "normal"           // stringlint:ignore
                case .nearlyFull: return "near-limit"   // stringlint:ignore
                case .full: return "at-limit"           // stringlint:ignore
            }
        }()
    }
}
