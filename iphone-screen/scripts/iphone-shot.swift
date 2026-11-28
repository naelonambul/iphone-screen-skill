import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation
import Vision

struct TextItem: Encodable {
    let text: String
    let confidence: Double
    let x: Int
    let y: Int
    let w: Int
    let h: Int
    let cx: Int
    let cy: Int
}

struct CaptureResult: Encodable {
    let path: String
    let width: Int
    let height: Int
    let texts: [TextItem]
}

func clamp(_ value: Int, min lower: Int, max upper: Int) -> Int {
    Swift.max(lower, Swift.min(upper, value))
}

func normalizeLanguage(_ raw: String) -> String {
    switch raw.lowercased() {
    case "ko": return "ko-KR"
    case "en": return "en-US"
    case "ja": return "ja-JP"
    case "zh", "zh-hans": return "zh-Hans"
    case "zh-hant": return "zh-Hant"
    default: return raw
    }
}

func recognizeText(in image: CIImage, width: Int, height: Int, languages: [String]?) throws -> [TextItem] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    if let languages {
        request.recognitionLanguages = languages
        if #available(macOS 13.0, *) {
            request.automaticallyDetectsLanguage = false
        }
    } else if #available(macOS 13.0, *) {
        request.automaticallyDetectsLanguage = true
    } else {
        request.recognitionLanguages = ["ko-KR", "en-US", "ja-JP", "zh-Hans", "zh-Hant"]
    }

    let handler = VNImageRequestHandler(ciImage: image, options: [:])
    try handler.perform([request])

    let observations = request.results ?? []
    let wDouble = Double(width)
    let hDouble = Double(height)

    return observations.compactMap { obs in
        guard let candidate = obs.topCandidates(1).first else { return nil }
        let box = obs.boundingBox
        let x = clamp(Int((box.origin.x * wDouble).rounded()), min: 0, max: width)
        let y = clamp(Int(((1.0 - box.origin.y - box.size.height) * hDouble).rounded()), min: 0, max: height)
        let w = clamp(Int((box.size.width * wDouble).rounded()), min: 0, max: width - x)
        let h = clamp(Int((box.size.height * hDouble).rounded()), min: 0, max: height - y)
        let cx = clamp(Int((box.midX * wDouble).rounded()), min: 0, max: width)
        let cy = clamp(Int(((1.0 - box.midY) * hDouble).rounded()), min: 0, max: height)
        let conf = (Double(candidate.confidence) * 1000.0).rounded() / 1000.0
        return TextItem(
            text: candidate.string, confidence: conf,
            x: x, y: y, w: w, h: h, cx: cx, cy: cy)
    }
}

func fail(_ code: Int32, _ reason: String) -> Never {
    FileHandle.standardError.write(Data("iphone-shot: \(reason)\n".utf8))
    exit(code)
}

let usageMessage = "usage: iphone-shot [--lang <auto|ko-KR,en-US,...>] <output.png>"
var outputPath: String?
var langArg: String?
var args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    let arg = args[i]
    if arg == "--lang" {
        guard i + 1 < args.count, !args[i + 1].isEmpty else { fail(64, usageMessage) }
        langArg = args[i + 1]
        i += 2
    } else if arg.hasPrefix("--lang=") {
        let value = String(arg.dropFirst("--lang=".count))
        guard !value.isEmpty else { fail(64, usageMessage) }
        langArg = value
        i += 1
    } else if arg.hasPrefix("-") {
        fail(64, usageMessage)
    } else if outputPath == nil {
        outputPath = arg
        i += 1
    } else {
        fail(64, usageMessage)
    }
}
guard let path = outputPath else {
    fail(64, usageMessage)
}

let ocrLanguages: [String]?
if let langArg, langArg.lowercased() != "auto" {
    let parsed = langArg
        .split(separator: ",")
        .map { normalizeLanguage($0.trimmingCharacters(in: .whitespaces)) }
        .filter { !$0.isEmpty }
    guard !parsed.isEmpty else { fail(64, usageMessage) }
    ocrLanguages = parsed
} else {
    ocrLanguages = nil
}

guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
    fail(3, "not authorized: this terminal has no Camera permission")
}

var prop = CMIOObjectPropertyAddress(
    mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
    mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
    mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
var allow: UInt32 = 1
CMIOObjectSetPropertyData(
    CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)

func phone() -> AVCaptureDevice? {
    AVCaptureDevice.DiscoverySession(
        deviceTypes: [.external], mediaType: .muxed, position: .unspecified
    ).devices.first
}

var found = phone()
for _ in 0..<20 where found == nil {
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    found = phone()
}
guard let device = found, let input = try? AVCaptureDeviceInput(device: device) else {
    fail(2, "no device: no iPhone screen found (unlocked, trusted, on USB?)")
}

final class Grab: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let path: String
    let languages: [String]?
    var frames = 0

    init(path: String, languages: [String]?) {
        self.path = path
        self.languages = languages
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        frames += 1
        guard frames == 10, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        let width = Int(image.extent.width)
        let height = Int(image.extent.height)
        do {
            try CIContext().writePNGRepresentation(
                of: image, to: URL(fileURLWithPath: path), format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB())
        } catch {
            fail(5, "cannot write \(path): \(error.localizedDescription)")
        }

        let texts: [TextItem]
        do {
            texts = try recognizeText(in: image, width: width, height: height, languages: languages)
        } catch {
            fail(6, "ocr failed: \(error.localizedDescription)")
        }

        let result = CaptureResult(path: path, width: width, height: height, texts: texts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(result)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            fail(6, "ocr encode failed: \(error.localizedDescription)")
        }
        exit(0)
    }
}

let session = AVCaptureSession()
let output = AVCaptureVideoDataOutput()
let grab = Grab(path: path, languages: ocrLanguages)
output.setSampleBufferDelegate(grab, queue: DispatchQueue(label: "iphone-shot"))
session.addInput(input)
session.addOutput(output)
session.startRunning()
RunLoop.current.run(until: Date().addingTimeInterval(15))
fail(4, "no frame: \(device.localizedName) sent no video in 15 s")
