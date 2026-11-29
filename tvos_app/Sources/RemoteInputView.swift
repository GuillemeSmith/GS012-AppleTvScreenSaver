import QuartzCore
import SwiftUI
import UIKit

final class RemoteFocusableView: UIView {
    override var canBecomeFocused: Bool { true }
}

final class RemoteInputViewController: UIViewController {
    var onOpenSettings: () -> Void = {}
    var onTogglePause: () -> Void = {}
    var onStep: (Int) -> Void = { _ in }

    private var lastDirectionalTrigger: CFTimeInterval = 0

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        [view]
    }

    override func loadView() {
        let focusView = RemoteFocusableView()
        focusView.backgroundColor = .clear
        view = focusView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installGestureRecognizers()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func installGestureRecognizers() {
        addPressTap(.select, action: #selector(handleSelect))
        addPressTap(.playPause, action: #selector(handlePlayPause))
        addPressTap(.leftArrow, action: #selector(handleLeft))
        addPressTap(.rightArrow, action: #selector(handleRight))
        addPressTap(.upArrow, action: #selector(handleUpDown))
        addPressTap(.downArrow, action: #selector(handleUpDown))

        addSwipe(.left, action: #selector(handleSwipeLeft))
        addSwipe(.right, action: #selector(handleSwipeRight))
        addSwipe(.up, action: #selector(handleSwipeUpDown))
        addSwipe(.down, action: #selector(handleSwipeUpDown))
    }

    private func addPressTap(_ pressType: UIPress.PressType, action: Selector) {
        let tap = UITapGestureRecognizer(target: self, action: action)
        tap.allowedPressTypes = [NSNumber(value: pressType.rawValue)]
        view.addGestureRecognizer(tap)
    }

    private func addSwipe(_ direction: UISwipeGestureRecognizer.Direction, action: Selector) {
        let swipe = UISwipeGestureRecognizer(target: self, action: action)
        swipe.direction = direction
        view.addGestureRecognizer(swipe)
    }

    private func allowDirectionalTrigger() -> Bool {
        let now = CACurrentMediaTime()
        guard now - lastDirectionalTrigger >= 0.2 else { return false }
        lastDirectionalTrigger = now
        return true
    }

    @objc private func handleSelect(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized else { return }
        onOpenSettings()
    }

    @objc private func handlePlayPause(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized else { return }
        onTogglePause()
    }

    @objc private func handleLeft(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onStep(-1)
    }

    @objc private func handleRight(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onStep(1)
    }

    @objc private func handleUpDown(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onOpenSettings()
    }

    @objc private func handleSwipeLeft(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onStep(-1)
    }

    @objc private func handleSwipeRight(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onStep(1)
    }

    @objc private func handleSwipeUpDown(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .recognized, allowDirectionalTrigger() else { return }
        onOpenSettings()
    }
}

struct RemoteInputCatcher: UIViewControllerRepresentable {
    let onOpenSettings: () -> Void
    let onTogglePause: () -> Void
    let onStep: (Int) -> Void

    func makeUIViewController(context: Context) -> RemoteInputViewController {
        let vc = RemoteInputViewController()
        vc.onOpenSettings = onOpenSettings
        vc.onTogglePause = onTogglePause
        vc.onStep = onStep
        return vc
    }

    func updateUIViewController(_ uiViewController: RemoteInputViewController, context: Context) {
        uiViewController.onOpenSettings = onOpenSettings
        uiViewController.onTogglePause = onTogglePause
        uiViewController.onStep = onStep
        uiViewController.setNeedsFocusUpdate()
        uiViewController.updateFocusIfNeeded()
    }
}
