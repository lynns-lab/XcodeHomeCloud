#if arch(arm64)
import CoreGraphics
import Foundation
import Vision
import XcodeRunnerHostProtocol

/// Vision uses bottom-left coordinates. The console reports pixels from the top left.
struct VMSetupScreen {
    typealias Label = (text: String, bounds: CGRect)
    let image: CGImage
    let labels: [Label]

    static func recognize(_ image: CGImage) throws -> Self {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.006
        try VNImageRequestHandler(cgImage: image).perform([request])
        let labels: [Label] = (request.results ?? []).compactMap { result in
            guard let label = result.topCandidates(1).first else { return nil }
            var bounds = VNImageRectForNormalizedRect(result.boundingBox, image.width, image.height)
            bounds.origin.y = CGFloat(image.height) - bounds.maxY
            let text = label.string.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‑", with: "-")
            return (text, bounds)
        }
        return Self(image: image, labels: labels)
    }

    private func bounds(of text: String, in region: CGRect?, exact: Bool) -> CGRect? {
        labels.first { item in
            if let region, !region.contains(CGPoint(x: item.bounds.midX, y: item.bounds.midY)) { return false }
            return exact ? item.text.caseInsensitiveCompare(text) == .orderedSame : item.text.localizedCaseInsensitiveContains(text)
        }?.bounds
    }

    func contains(_ fragment: String, in region: CGRect? = nil) -> Bool {
        bounds(of: fragment, in: region, exact: false) != nil
    }

    func has(_ text: String, in region: CGRect? = nil) -> Bool {
        bounds(of: text, in: region, exact: true) != nil
    }

    func require(_ text: String, in region: CGRect? = nil, exact: Bool = true) throws -> CGRect {
        guard let bounds = bounds(of: text, in: region, exact: exact) else {
            throw HostSettingsError("Cannot find “\(text)” in the macOS setup console.")
        }
        return bounds
    }

    // The confirmation sheet and the underlying pane can both show an Agree button.
    static let sheet = CGRect(x: 665, y: 370, width: 310, height: 335)
    static let menu = CGRect(x: 0, y: 0, width: 370, height: 36)

    var confirmsMacOSLicense: Bool {
        has("macOS Software License") && contains("I have read and agree") && has("Agree", in: Self.sheet)
    }

    var hasTerminalPrompt: Bool {
        contains("Terminal", in: Self.menu) && (contains("builder@") || (contains("Last login:") && contains("zsh")))
    }

    // The RFB framebuffer is BGRX. Vision can include the checkbox in the label's bounding box.
    func checked(_ text: String) throws -> Bool {
        let bounds = try require(text, exact: false)
        guard let pixels = image.dataProvider?.data as Data? else {
            throw HostSettingsError("Cannot read the macOS setup checkbox.")
        }
        let left = Int(bounds.minX)
        let y = Int(bounds.midY)
        var blue = 0
        for row in max(0, y - 10)..<min(image.height, y + 10) {
            for column in max(0, left - 30)..<min(image.width, left + 18) {
                let offset = row * image.bytesPerRow + column * 4
                if Int(pixels[offset]) - Int(pixels[offset + 2]) > 70 { blue += 1 }
            }
        }
        return blue > 30
    }
}
#endif
