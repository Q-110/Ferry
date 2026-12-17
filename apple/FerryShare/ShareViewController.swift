import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    private var model: ShareViewModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = inputItems.flatMap { $0.attachments ?? [] }
        let fallbackTexts = inputItems.compactMap { item -> String? in
            guard (item.attachments ?? []).isEmpty else {
                return nil
            }
            return item.attributedContentText?.string
        }
        let model = ShareViewModel(
            providers: providers,
            fallbackTexts: fallbackTexts
        )
        self.model = model
        preferredContentSize = CGSize(width: 0, height: 360)

        let rootView = ShareRootView(
            model: model,
            onOpenApp: { [weak self] in
                self?.openHost()
            },
            onDone: { [weak self] in
                self?.extensionContext?.completeRequest(
                    returningItems: nil,
                    completionHandler: nil
                )
            }
        )
        let host = UIHostingController(rootView: rootView)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = .systemBackground
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    private func openHost() {
        guard let url = URL(string: "ferry://open") else {
            return
        }
        extensionContext?.open(url) { [weak self] _ in
            self?.extensionContext?.completeRequest(
                returningItems: nil,
                completionHandler: nil
            )
        }
    }
}
