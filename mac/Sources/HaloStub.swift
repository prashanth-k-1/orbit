import AppKit

/// Public build: the Halo app switcher isn't part of this repository. This empty stand-in keeps
/// the rest of Orbit building (the pill's eyes still show, clicking them does nothing).
final class Halo: NSObject {
    static let shared = Halo()
    func start() {}
    func showMenu(in view: NSView) {}
}
