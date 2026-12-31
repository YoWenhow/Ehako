import SwiftUI
import UIKit

/// Toolbar cancellation discards one step. Pulling down the sheet discards the entire draft.
@MainActor @Observable final class EditDismissal {
    var pending: (() -> Void)?
    func request(ifChanged changed: Bool, _ leave: @escaping () -> Void) {
        if changed { pending = leave } else { leave() }
    }
}

extension View {
    func confirmEdits(_ exit: EditDismissal, changed: Bool, busy: Bool = false,
                      active: Bool = true, leave: @escaping () -> Void) -> some View {
        background {
            if active && changed && !busy {
                DismissAttempt { exit.request(ifChanged:true, leave) }.frame(width:0,height:0)
            }
        }
        .interactiveDismissDisabled(active && (busy || changed))
        .alert("放弃未保存的更改？", isPresented: Binding(
            get: { exit.pending != nil }, set: { if !$0 { exit.pending = nil } }
        ), presenting: exit.pending) { action in
            Button("继续编辑", role:.cancel) {}
            Button("放弃更改", role:.destructive) { action() }
        }
    }
}

private struct DismissAttempt: UIViewControllerRepresentable {
    let attempted: () -> Void
    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {
        controller.attempted = attempted
        controller.install()
    }
    static func dismantleUIViewController(_ controller: Observer, coordinator: ()) { controller.restore() }

    final class Observer: UIViewController, UIAdaptivePresentationControllerDelegate {
        var attempted: (() -> Void)?
        weak var host: UIPresentationController?
        weak var previous: UIAdaptivePresentationControllerDelegate?
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); install() }
        override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); restore() }
        func install() {
            guard viewIfLoaded?.window != nil else { return }
            var cursor = parent
            while let current = cursor, current.presentingViewController == nil || current.parent != nil { cursor = current.parent }
            guard let presentation = cursor?.presentationController, presentation.delegate !== self else { return }
            restore()
            host = presentation
            previous = presentation.delegate
            presentation.delegate = self
        }
        func restore() {
            if let host, host.delegate === self { host.delegate = previous }
            host = nil
            previous = nil
        }
        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { false }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) { attempted?() }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            previous?.presentationControllerDidDismiss?(presentationController)
        }
        func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
            previous?.presentationControllerWillDismiss?(presentationController)
        }
    }
}
