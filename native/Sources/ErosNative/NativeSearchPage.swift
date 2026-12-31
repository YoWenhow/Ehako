import Observation
import SwiftUI
import UIKit

/// Configure placement and finish an in-flight native transition before a new push.
/// SwiftUI remains the owner of search presentation and the navigation path.
struct NativeSearchPage: UIViewRepresentable {
    let navigation: Navigation

    func makeUIView(context: Context) -> Marker { Marker(navigation: navigation) }
    func updateUIView(_ view: Marker, context: Context) { view.resolve() }
    static func dismantleUIView(_ view: Marker, coordinator: ()) { view.navigation.cancel() }

    @MainActor @Observable final class Navigation {
        var searchPresented = false
        @ObservationIgnored private weak var owner: UIViewController?
        @ObservationIgnored private weak var controller: UINavigationController?
        @ObservationIgnored private weak var attachedSearch: UISearchController?
        @ObservationIgnored private var requestID: UUID?

        fileprivate func attach(_ page: (navigation: UINavigationController, owner: UIViewController)) {
            if owner !== page.owner { attachedSearch = nil }
            owner = page.owner
            controller = page.navigation
            if let search = page.owner.navigationItem.searchController { attachedSearch = search }
        }
        func cancel() { requestID = nil }

        /// Fallback for system-driven teardown without a native return observation.
        func finishDeparture(removed: Bool = false) {
            guard let owner, let controller else {
                if removed { searchPresented = false }
                return
            }
            let search = owner.navigationItem.searchController ?? attachedSearch
            if let transition = controller.transitionCoordinator,
               transition.viewController(forKey: .from) === owner,
               transition.animate(alongsideTransition: nil, completion: { [self] context in
                   guard !context.isCancelled, !controller.viewControllers.contains(where: { $0 === owner }) else { return }
                   retireSearchPresentation(on: owner, original:search)
               }) { return }
            if removed || !controller.viewControllers.contains(where: { $0 === owner }) {
                retireSearchPresentation(on:owner,original:search)
            }
        }

        /// UIKit and the SwiftUI binding both belong to the departing page.
        func retireSearchPresentation(on owner: UIViewController, original: UISearchController? = nil) {
            let search = original ?? owner.navigationItem.searchController ?? attachedSearch
            searchPresented = false
            #if DEBUG
            NativeUITrace.shared.event("search.cleanup.before", [
                "owner": String(describing: ObjectIdentifier(owner)),
                "active": search?.isActive ?? false,
                "focused": search?.searchBar.searchTextField.isFirstResponder ?? false])
            #endif
            UIView.performWithoutAnimation {
                owner.viewIfLoaded?.endEditing(true)
                search?.searchBar.searchTextField.resignFirstResponder()
                search?.searchBar.endEditing(true)
                search?.viewIfLoaded?.endEditing(true)
                if let search {
                    search.isActive = false
                    if search.presentingViewController?.presentedViewController === search {
                        search.dismiss(animated: false)
                    }
                    if owner.navigationItem.searchController === search {
                        owner.navigationItem.searchController = nil
                    }
                }
            }
            #if DEBUG
            NativeUITrace.shared.event("search.cleanup.after", [
                "active": search?.isActive ?? false,
                "focused": search?.searchBar.searchTextField.isFirstResponder ?? false,
                "presenting": search?.presentingViewController != nil])
            #endif
        }

        func perform(_ action: @escaping @MainActor () -> Void) {
            let request = UUID()
            requestID = request
            guard let owner, let controller, let transition = controller.transitionCoordinator else {
                requestID = nil
                action()
                return
            }
            #if DEBUG
            NativeUITrace.shared.event("search.navigation.deferred", [:])
            #endif
            let accepted = transition.animate(alongsideTransition: nil) { [weak self, weak owner, weak controller] _ in
                // Unwind UIKit's completion callback before mutating the SwiftUI path.
                Task { @MainActor in
                    guard let self, self.requestID == request,
                          let owner, let controller, controller.topViewController === owner,
                          owner.viewIfLoaded?.window != nil else { return }
                    self.requestID = nil
                    action()
                }
            }
            if !accepted {
                requestID = nil
                action()
            }
        }
    }

    @MainActor final class Marker: UIView {
        let navigation: Navigation
        init(navigation: Navigation) {
            self.navigation = navigation
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func didMoveToWindow() { super.didMoveToWindow(); resolve() }
        override func layoutSubviews() { super.layoutSubviews(); resolve() }
        func resolve() {
            guard window != nil, let page = nativeNavigationPage(containing: self) else { return }
            navigation.attach(page)
            // The requested navigation drawer must not become a bottom toolbar search.
            if page.owner.navigationItem.searchBarPlacementAllowsToolbarIntegration {
                page.owner.navigationItem.searchBarPlacementAllowsToolbarIntegration = false
            }
        }
    }
}
