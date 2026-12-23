import Foundation
import AVFoundation
import UIKit

/// 原生系统相机拍照桥（UIImagePickerController）：
/// 由网页点「拍照」通过 AionCamera.takeSystemPhoto() 唤起，
/// 自带系统级对焦、变焦、闪光灯、HDR 与拍后预览/重拍确认。
@MainActor
final class AionSystemCameraPicker: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    static let shared = AionSystemCameraPicker()

    private var activeContinuation: CheckedContinuation<[String: Any], Never>?

    override private init() {
        super.init()
    }

    func takePhoto(facing: String) async -> [String: Any] {
        guard activeContinuation == nil else {
            return ["ok": false, "error": "busy"]
        }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            AionLogger.shared.log("system camera unavailable")
            return ["ok": false, "error": "camera_unavailable"]
        }

        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .denied || auth == .restricted {
            AionLogger.shared.log("system camera permission denied status=\(auth.rawValue)")
            return ["ok": false, "error": "permission_denied"]
        }
        if auth == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted {
                AionLogger.shared.log("system camera user denied prompt")
                return ["ok": false, "error": "permission_denied"]
            }
        }

        if AionCameraModule.shared.running {
            AionCameraModule.shared.stop()
        }

        guard let presenter = Self.topViewController() else {
            AionLogger.shared.log("system camera failed: no presenter")
            return ["ok": false, "error": "no_presenter"]
        }

        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image"]
        picker.allowsEditing = false
        picker.modalPresentationStyle = .fullScreen
        picker.delegate = self

        let targetDevice: UIImagePickerController.CameraDevice = (facing == "user") ? .front : .rear
        if UIImagePickerController.isCameraDeviceAvailable(targetDevice) {
            picker.cameraDevice = targetDevice
        }

        return await withCheckedContinuation { cont in
            self.activeContinuation = cont
            presenter.present(picker, animated: true)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
        AionLogger.shared.log("system camera cancelled")
        finish(with: ["ok": false, "cancelled": true])
    }

    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
        picker.dismiss(animated: true)
        guard let image else {
            AionLogger.shared.log("system camera failed: no_image")
            finish(with: ["ok": false, "error": "no_image"])
            return
        }

        Task.detached(priority: .userInitiated) {
            let encoded = Self.encodeNormalizedJPEG(image, maxEdge: 1600, quality: 0.85)
            await MainActor.run {
                guard let encoded else {
                    AionLogger.shared.log("system camera failed: encode_failed")
                    self.finish(with: ["ok": false, "error": "encode_failed"])
                    return
                }
                let b64 = encoded.data.base64EncodedString()
                let w = Int(encoded.size.width)
                let h = Int(encoded.size.height)
                AionLogger.shared.log("system camera ok bytes=\(encoded.data.count) \(w)x\(h)")
                self.finish(with: [
                    "ok": true,
                    "base64": b64,
                    "mime": "image/jpeg",
                ])
            }
        }
    }

    private func finish(with result: [String: Any]) {
        guard let cont = activeContinuation else { return }
        activeContinuation = nil
        cont.resume(returning: result)
    }

    private static func topViewController() -> UIViewController? {
        var vc = AionPhotoSaver.keyWindow()?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    /// 后台线程缩放到长边 <= maxEdge，并按 EXIF 朝向重绘转正为 .up JPEG
    nonisolated private static func encodeNormalizedJPEG(
        _ image: UIImage,
        maxEdge: CGFloat,
        quality: CGFloat
    ) -> (data: Data, size: CGSize)? {
        let origW = image.size.width
        let origH = image.size.height
        guard origW > 0, origH > 0 else { return nil }
        let scale = min(1.0, maxEdge / max(origW, origH))
        let targetSize = CGSize(
            width: max(1, (origW * scale).rounded()),
            height: max(1, (origH * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let data = rendered.jpegData(compressionQuality: quality) else { return nil }
        return (data, targetSize)
    }
}
