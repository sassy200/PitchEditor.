import AudioToolbox
import CoreAudioKit
import SwiftUI
import UIKit

public final class AudioUnitViewController: AUViewController, AUAudioUnitFactory {

    private let lock = NSLock()
    private var audioUnit: PitchEditorAudioUnit?
    private var model: PitchEditorModel?
    private var host: UIHostingController<PitchEditorView<EmptyView>>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.075, green: 0.078, blue: 0.09, alpha: 1)
        preferredContentSize = CGSize(width: 860, height: 500)
        connectIfReady()
    }

    /// The host may call this on any queue, so the UI is attached on the main queue afterwards.
    public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        let unit = try PitchEditorAudioUnit(componentDescription: componentDescription, options: [])
        lock.lock()
        audioUnit = unit
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.connectIfReady() }
        return unit
    }

    private func connectIfReady() {
        guard isViewLoaded, host == nil else { return }
        lock.lock()
        let unit = audioUnit
        lock.unlock()
        guard let unit else { return }

        let model = PitchEditorModel(bridge: unit.bridge)
        let controller = UIHostingController(rootView: PitchEditorView(model: model))
        controller.view.backgroundColor = .clear
        controller.view.translatesAutoresizingMaskIntoConstraints = false

        addChild(controller)
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        controller.didMove(toParent: self)

        self.model = model
        self.host = controller
    }
}
