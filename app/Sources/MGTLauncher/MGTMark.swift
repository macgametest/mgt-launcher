import SwiftUI

/// The "MGT" mark before the version in the library's status bar: the app icon's
/// controller stands for the M, in the theme's accent, with its d-pad and buttons cut out; "GT" follows the appearance.
struct MGTMark: View {
    var size: CGFloat = 12

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: size * 0.08) {
            ControllerShape()
                .fill(Theme.ember)
                .frame(width: size * 0.72 * ControllerShape.aspect, height: size * 0.72)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            Text("GT")
                .font(.system(size: size, weight: .heavy))
                .foregroundStyle(Theme.text)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("MGT")
    }
}

/// `AppIconArt.controllerCutout` fitted to the frame (the icon draws y up; SwiftUI draws y down).
struct ControllerShape: Shape {
    private static let bounds = AppIconArt.controllerCutout.boundingBoxOfPath
    static var aspect: CGFloat { bounds.width / bounds.height }

    func path(in rect: CGRect) -> Path {
        let b = Self.bounds
        let scale = min(rect.width / b.width, rect.height / b.height)
        var t = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: -scale)
            .translatedBy(x: -b.midX, y: -b.midY)
        guard let fitted = AppIconArt.controllerCutout.copy(using: &t) else { return Path() }
        return Path(fitted)
    }
}
