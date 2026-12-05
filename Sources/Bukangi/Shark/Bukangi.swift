import AppKit
import Metal

/// One shark: her behaviour, her 3D rig, her renderer and one render layer per display.
final class Bukangi {
    let rig = SharkRig()
    let brain = SharkBrain()
    let renderer: SharkRenderer
    var slots: [Overlay.Slot] = []
    var shadowAmount = 0.0
    var regionSide: CGFloat = 0
    var hiddenUnderWindow = false

    init(device: MTLDevice, queue: MTLCommandQueue) {
        renderer = SharkRenderer(scene: rig.scene, device: device, queue: queue)
    }
}
