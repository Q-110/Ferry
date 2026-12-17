import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PasteControlView: UIViewRepresentable {
    let isEnabled: Bool
    let onPaste: ([NSItemProvider]) -> Void

    func makeUIView(context: Context) -> PasteReceiverView {
        PasteReceiverView(isEnabled: isEnabled, onPaste: onPaste)
    }

    func updateUIView(_ uiView: PasteReceiverView, context: Context) {
        uiView.isEnabled = isEnabled
        uiView.onPaste = onPaste
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: PasteReceiverView,
        context: Context
    ) -> CGSize? {
        uiView.pasteControl.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    }
}

final class PasteReceiverView: UIView, UIPasteConfigurationSupporting {
    var onPaste: ([NSItemProvider]) -> Void
    var isEnabled: Bool {
        didSet {
            pasteControl.isEnabled = isEnabled
            isUserInteractionEnabled = isEnabled
        }
    }
    var pasteConfiguration: UIPasteConfiguration?
    let pasteControl: UIPasteControl

    init(
        isEnabled: Bool,
        onPaste: @escaping ([NSItemProvider]) -> Void
    ) {
        self.isEnabled = isEnabled
        self.onPaste = onPaste
        let configuration = UIPasteControl.Configuration()
        configuration.baseBackgroundColor = .secondarySystemFill
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        configuration.displayMode = .iconAndLabel
        self.pasteControl = UIPasteControl(configuration: configuration)
        super.init(frame: .zero)

        pasteControl.isEnabled = isEnabled
        isUserInteractionEnabled = isEnabled
        pasteConfiguration = UIPasteConfiguration(
            acceptableTypeIdentifiers: [UTType.item.identifier]
        )
        pasteControl.translatesAutoresizingMaskIntoConstraints = false
        pasteControl.target = self
        addSubview(pasteControl)
        NSLayoutConstraint.activate([
            pasteControl.leadingAnchor.constraint(equalTo: leadingAnchor),
            pasteControl.trailingAnchor.constraint(equalTo: trailingAnchor),
            pasteControl.topAnchor.constraint(equalTo: topAnchor),
            pasteControl.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        isEnabled && !itemProviders.isEmpty
    }

    func paste(itemProviders: [NSItemProvider]) {
        guard isEnabled else {
            return
        }
        onPaste(itemProviders)
    }
}
