//
//  TrayFadeRemovalTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
@testable import FlipcashUI

@MainActor
@Suite("Tray fade removal", .serialized)
struct TrayFadeRemovalTests {

    @Test("A page leaves on its removal animation, whether or not it collapses out of the layout", arguments: [false, true])
    func removalFades(collapses: Bool) async throws {
        let host = TrayFadeHost(collapses: collapses)
        try await host.settle()
        let shown = host.redAtProbe()
        #expect(shown > 0.5)

        host.state.isShown = false
        try await Task.sleep(for: .milliseconds(150))

        // 150 ms into a 2 s fade the page is still drawn; the layer's model opacity can't show more.
        #expect(host.redAtProbe() > shown * 0.8)
    }
}

@MainActor @Observable
private final class TrayFadeState {
    var isShown = true
}

@MainActor
private final class TrayFadeHost {

    static let size = CGSize(width: 200, height: 400)

    let state = TrayFadeState()
    private let window: UIWindow

    init(collapses: Bool) {
        let root = TrayFadeRoot(state: state, collapses: collapses)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: Self.size)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        }
        let controller = UIHostingController(rootView: root)
        controller.view.backgroundColor = .white
        window.rootViewController = controller
        window.makeKeyAndVisible()
    }

    deinit { MainActor.assumeIsolated { window.isHidden = true } }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()
    }

    /// How red the window is at the middle of the page's square, from 0 (white) to 1 (red).
    func redAtProbe() -> CGFloat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: Self.size, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
        guard let cgImage = image.cgImage,
              let data = cgImage.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return 0 }
        let x = 100, y = 100
        let offset = y * cgImage.bytesPerRow + x * (cgImage.bitsPerPixel / 8)
        // Red stays at 255 over white; green falls from 255 to 0 as the square becomes opaque.
        let green = CGFloat(bytes[offset + 1]) / 255
        return 1 - green
    }
}

private struct TrayFadeRoot: View {
    let state: TrayFadeState
    let collapses: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                if state.isShown {
                    Color.red
                        .frame(width: 200, height: 200)
                        .transition(.trayFade(
                            insertion: TrayFade(opacity: 0, blur: 0, scale: 1),
                            insertionAnimation: .linear(duration: 2),
                            removal: TrayFade(opacity: 0, blur: 0, scale: 1, collapses: collapses),
                            removalAnimation: .linear(duration: 2)
                        ))
                }
            }
            Spacer(minLength: 0)
        }
        .animation(.linear(duration: 2), value: state.isShown)
    }
}
