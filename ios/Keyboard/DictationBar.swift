import UIKit

final class DictationBar: UIView {
    enum State: Equatable {
        case idle(message: String?)
        case recording
        case transcribing
    }

    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?
    var onFinish: (() -> Void)?

    private let start = DictationBar.button("mic.fill", label: "พูด", filled: true)
    private let cancel = DictationBar.button("xmark", label: "ยกเลิก", filled: false)
    private let finish = DictationBar.button("checkmark", label: "เสร็จ", filled: true)
    private let message = UILabel()
    private let waveform = WaveformView()

    var state = State.idle(message: nil) {
        didSet { render() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        message.font = .systemFont(ofSize: 15)
        message.textColor = .label
        message.numberOfLines = 2
        message.accessibilityIdentifier = "message"
        for view in [message, waveform, start, cancel, finish] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            cancel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            start.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            finish.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            message.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            message.trailingAnchor.constraint(equalTo: start.leadingAnchor, constant: -12),
            waveform.leadingAnchor.constraint(equalTo: cancel.trailingAnchor, constant: 16),
            waveform.trailingAnchor.constraint(equalTo: finish.leadingAnchor, constant: -16),
            waveform.heightAnchor.constraint(equalToConstant: 36),
        ])
        start.addAction(UIAction { [weak self] _ in self?.onStart?() }, for: .touchUpInside)
        cancel.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        finish.addAction(UIAction { [weak self] _ in self?.onFinish?() }, for: .touchUpInside)
        render()
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(level: Float) { waveform.add(level) }

    private func render() {
        switch state {
        case .idle(let text):
            message.text = text
            waveform.reset()
        case .recording, .transcribing:
            message.text = nil
        }
        let idle = if case .idle = state { true } else { false }
        start.isHidden = !idle
        cancel.isHidden = idle
        waveform.isHidden = idle
        finish.isHidden = state != .recording
        waveform.alpha = state == .transcribing ? 0.35 : 1
    }

    private static func button(_ symbol: String, label: String, filled: Bool) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.image = UIImage(systemName: symbol)
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = filled ? .label : KeyButton.light
        configuration.baseForegroundColor = filled ? .systemBackground : .label
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = label
        button.widthAnchor.constraint(equalToConstant: 46).isActive = true
        button.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return button
    }
}

/// Microphone level over time, newest on the right.
final class WaveformView: UIView {
    private static let count = 24
    private var levels = [Float](repeating: 0, count: count)
    private var peak: Float = 0
    private var pending = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ level: Float) {
        peak = max(peak, level)
        pending += 1
        guard pending == 3 else { return } // about 60 ms of audio per bar
        levels.removeFirst()
        levels.append(peak)
        peak = 0
        pending = 0
        setNeedsDisplay()
    }

    func reset() {
        levels = [Float](repeating: 0, count: Self.count)
        peak = 0
        pending = 0
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        UIColor.label.setFill()
        let step = bounds.width / CGFloat(Self.count)
        for (index, level) in levels.enumerated() {
            let height = max(4, min(1, CGFloat(level.squareRoot()) * 2) * bounds.height)
            let bar = CGRect(x: CGFloat(index) * step + (step - 4) / 2, y: (bounds.height - height) / 2, width: 4, height: height)
            UIBezierPath(roundedRect: bar, cornerRadius: 2).fill()
        }
    }
}
