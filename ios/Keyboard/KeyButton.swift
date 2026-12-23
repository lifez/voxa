import UIKit

/// The touch area fills the whole cell, so taps between the drawn keys still land.
final class KeyButton: UIControl {
    static let light = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.42, alpha: 1) : .white }
    static let pressed = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.3, alpha: 1) : UIColor(white: 0.77, alpha: 1) }

    private let face = UIView()

    init(title: String? = nil, symbol: String? = nil, label: String, fontSize: CGFloat = 22) {
        super.init(frame: .zero)
        face.backgroundColor = Self.light
        face.layer.cornerRadius = 8
        face.isUserInteractionEnabled = false
        let content: UIView
        if let symbol {
            let image = UIImageView(image: UIImage(systemName: symbol))
            image.tintColor = .label
            content = image
        } else {
            let text = UILabel()
            text.text = title
            text.font = .systemFont(ofSize: fontSize)
            content = text
        }
        for view in [face, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            face.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            face.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            face.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            face.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isAccessibilityElement = true
        accessibilityLabel = label
        accessibilityTraits = .keyboardKey
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { face.backgroundColor = isHighlighted ? Self.pressed : Self.light }
    }
}
