import SwiftUI
import UniformTypeIdentifiers
import UIKit

// v3.03: external-folder picking via SwiftUI .fileImporter
// (allowedContentTypes: [.folder]) instead of the UIKit
// UIDocumentPickerViewController. Device evidence across
// v2.95-v3.02: the UIKit picker shows the blue Open button,
// but tapping it bounces / spins and the system routes to
// documentPickerWasCancelled -- didPick never fires -- while
// the benchmark app (SwiftUI) picks the same folder fine.
// fileImporter is the remaining untested presentation route.
// The completion block receives the picked folder URLs, or
// nil when the user cancels / the import fails.
private struct LAFolderPickerView: View {
    let completion: ([URL]?) -> Void
    @State private var presented = false
    @State private var finished = false

    var body: some View {
        Color(.systemBackground)
            .ignoresSafeArea()
            .onAppear {
                if !presented { presented = true }
            }
            .fileImporter(
                isPresented: $presented,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                guard !finished else { return }
                finished = true
                let urls: [URL]?
                switch result {
                case .success(let picked):
                    urls = picked
                case .failure:
                    urls = nil
                }
                // Let the importer sheet finish dismissing
                // before the ObjC side tears the window down.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    completion(urls)
                }
            }
    }
}

@objc(LAFolderPickerFactory)
public final class LAFolderPickerFactory: NSObject {
    @objc public static func makeViewController(
        completion: @escaping ([URL]?) -> Void
    ) -> UIViewController {
        UIHostingController(
            rootView: LAFolderPickerView(completion: completion))
    }
}
