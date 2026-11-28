//
//  PreviewViewController.swift
//  StepPreview
//
//  Created by John Boiles on 7/14/25.
//

import Cocoa
import Quartz
import SceneKit

class PreviewViewController: NSViewController, QLPreviewingController {

    @IBOutlet var scnView: SCNView!

    /// The file's views; more than one for a multi-plate 3MF project.
    private var pages: [SceneBuilder.Page] = []
    /// Tabs along the bottom edge for switching pages, when there are several.
    private var pageTabs: NSSegmentedControl?
    
    override var nibName: NSNib.Name? {
        return NSNib.Name("PreviewViewController")
    }

    override func loadView() {
        super.loadView()
        scnView.allowsCameraControl = true
        scnView.backgroundColor = .clear
        scnView.autoenablesDefaultLighting = true

        addVersionWatermark()
    }

    /*
    func preparePreviewOfSearchableItem(identifier: String, queryString: String?) async throws {
        // Implement this method and set QLSupportsSearchableItems to YES in the Info.plist of the extension if you support CoreSpotlight.

        // Perform any setup necessary in order to prepare the view.
        // Quick Look will display a loading spinner until this returns.
    }
    */

    func preparePreviewOfFile(at url: URL) async throws {
        // Build the scene using our shared helper so that the preview and
        // thumbnail use identical geometry, camera, and lighting.
        pages = try SceneBuilder.pages(for: url)
        showPage(0)
        rebuildPageTabs()
    }

    private func showPage(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        let scene = pages[index].scene
        scnView.scene = scene
        // Each page has its own camera; drop any orbit left over from the last one.
        scnView.pointOfView = scene.rootNode.childNode(withName: "camera", recursively: true)
    }

    private func rebuildPageTabs() {
        pageTabs?.removeFromSuperview()
        pageTabs = nil
        guard pages.count > 1 else { return }

        let tabs = NSSegmentedControl(
            labels: pages.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(pageTabClicked(_:))
        )
        tabs.selectedSegment = 0
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            tabs.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -22),
            tabs.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
        ])
        pageTabs = tabs
    }

    @objc private func pageTabClicked(_ sender: NSSegmentedControl) {
        showPage(sender.selectedSegment)
    }

    private func addVersionWatermark() {
        let label = NSTextField(labelWithString: versionString())
        label.font = NSFont.systemFont(ofSize: 10)
        label.textColor = NSColor.labelColor.withAlphaComponent(0.2)
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4)
        ])
    }

    private func versionString() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "QuickLookStep.app v\(version) (\(build))"
    }

}
