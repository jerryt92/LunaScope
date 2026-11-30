import SwiftUI
import UIKit

/// 单张媒体的下载进度环。缩略图铺满格子并压暗，预览只画在画面中央。
final class CameraAlbumTransferRing: UIView {
    enum Style { case thumbnail, preview }

    private let style: Style
    private let dim = UIView()
    private let disc = CAShapeLayer()
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let percent = UILabel()

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isHidden = true
        isAccessibilityElement = false
        dim.backgroundColor = UIColor.black.withAlphaComponent(style == .thumbnail ? 0.42 : 0)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(dim)

        disc.fillColor = UIColor.black.withAlphaComponent(0.55).cgColor
        track.fillColor = UIColor.clear.cgColor
        track.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        track.lineWidth = style == .thumbnail ? 2.5 : 3.5
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = UIColor.white.cgColor
        ring.lineWidth = track.lineWidth
        ring.lineCap = .round
        ring.strokeEnd = 0
        ring.actions = ["strokeEnd": NSNull()]
        layer.addSublayer(disc)
        layer.addSublayer(track)
        layer.addSublayer(ring)

        percent.textColor = .white
        percent.textAlignment = .center
        percent.font = .monospacedDigitSystemFont(ofSize: style == .thumbnail ? 11 : 15, weight: .semibold)
        percent.layer.shadowColor = UIColor.black.cgColor
        percent.layer.shadowOpacity = 0.6
        percent.layer.shadowRadius = 2
        percent.layer.shadowOffset = .zero
        addSubview(percent)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// fraction 为空时收起进度环。
    func setFraction(_ fraction: Double?) {
        guard let fraction else {
            isHidden = true
            ring.strokeEnd = 0
            percent.text = nil
            return
        }
        isHidden = false
        let clamped = min(max(fraction, 0), 1)
        ring.strokeEnd = CGFloat(clamped)
        percent.text = "\(Int((clamped * 100).rounded()))%"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        dim.frame = bounds
        disc.frame = bounds
        track.frame = bounds
        ring.frame = bounds
        let diameter: CGFloat = switch style {
        case .thumbnail: min(max(min(bounds.width, bounds.height) * 0.46, 22), 44)
        case .preview: 72
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        disc.path = UIBezierPath(arcCenter: center, radius: diameter / 2, startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
        // 从正上方开始画，进度才是顺时针增长。
        let circle = UIBezierPath(
            arcCenter: center, radius: diameter / 2 - 2,
            startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true)
        track.path = circle.cgPath
        ring.path = circle.cgPath
        percent.isHidden = diameter < 32
        percent.frame = CGRect(x: center.x - diameter / 2, y: center.y - 9, width: diameter, height: 18)
    }
}

/// 预览页中央的下载进度。回调直接改这一层，不重绘整页。
struct CameraAlbumPreviewProgress: UIViewRepresentable {
    let itemID: String
    let register: (@MainActor (@escaping @MainActor (String, Double?) -> Void) -> Void)

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CameraAlbumTransferRing {
        CameraAlbumTransferRing(style: .preview)
    }

    func updateUIView(_ view: CameraAlbumTransferRing, context: Context) {
        context.coordinator.itemID = itemID
        let coordinator = context.coordinator
        register { [weak view, weak coordinator] id, fraction in
            guard let view, let coordinator else { return }
            view.setFraction(id == coordinator.itemID ? fraction : nil)
        }
    }

    final class Coordinator {
        var itemID = ""
    }
}
