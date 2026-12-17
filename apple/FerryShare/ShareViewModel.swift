import Combine
import Foundation

@MainActor
final class ShareViewModel: ObservableObject {
    enum Phase: Equatable {
        case preparing
        case staged
        case failed(String)
    }

    @Published private(set) var phase: Phase = .preparing
    private let providers: [NSItemProvider]
    private let fallbackTexts: [String]
    private var started = false

    init(providers: [NSItemProvider], fallbackTexts: [String]) {
        self.providers = providers
        self.fallbackTexts = fallbackTexts
    }

    func stageIfNeeded() async {
        guard !started else {
            return
        }
        started = true
        do {
            _ = try await ShareStager.stage(
                providers: providers,
                fallbackTexts: fallbackTexts
            )
            phase = .staged
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}
