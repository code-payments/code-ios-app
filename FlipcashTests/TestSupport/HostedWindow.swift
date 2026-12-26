//
//  HostedWindow.swift
//  FlipcashTests
//

import SwiftUI
import UIKit
@testable import Flipcash

/// A view in an iPhone-sized window (or a shorter one, to draw less per frame), read through its accessibility elements and its drawn frames.
@MainActor
final class HostedWindow {

    let window: UIWindow

    init(_ view: some View, height: CGFloat = 874) {
        UIAccessibility.enableForHostedTests()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 402, height: height)
        window.rootViewController = UIHostingController(
            // A bare hosting controller reads `.background`, unlike the app's own scene.
            rootView: view.environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
    }

    /// Every accessibility element in the window, each listed once.
    var elements: [NSObject] {
        func walk(_ object: NSObject, depth: Int) -> [NSObject] {
            guard depth < 40 else { return [] }
            if let view = object as? UIView, view.isHidden || view.alpha <= 0.01 { return [] }
            var found = object.isAccessibilityElement ? [object] : []
            for case let element as NSObject in object.accessibilityElements ?? [] {
                found += walk(element, depth: depth + 1)
            }
            if let view = object as? UIView {
                for subview in view.subviews { found += walk(subview, depth: depth + 1) }
            }
            return found
        }
        var seen: Set<ObjectIdentifier> = []
        return walk(window, depth: 0).filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// The first element labelled `label`.
    func element(_ label: String) -> NSObject? {
        elements.first { $0.accessibilityLabel == label }
    }

    /// The gray levels drawn in `rect` right now, mid-animation included.
    func pixels(in rect: CGRect) -> [Double] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: rect, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        guard let source = image.cgImage else { return [] }
        var bytes = [UInt8](repeating: 0, count: source.width * source.height)
        let context = CGContext(
            data: &bytes,
            width: source.width,
            height: source.height,
            bitsPerComponent: 8,
            bytesPerRow: source.width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
        context?.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return bytes.map(Double.init)
    }
}
