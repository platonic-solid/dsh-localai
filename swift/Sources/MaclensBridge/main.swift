// MaclensBridge — a local Vision-framework bridge for dsh-maclens.
//
// A tiny Swift CLI that runs Apple's on-device Vision framework over one
// image and prints structured JSON to stdout. dsh-maclens (the DSH plugin)
// spawns this binary; nothing here talks to the network.
//
// Usage:
//   maclens ocr      --image <path> [--languages zh-Hans,en-US] [--max-lines N]
//   maclens classify --image <path> [--top 5]
//   maclens faces    --image <path>
//   maclens document --image <path> [--languages zh-Hans,en-US] [--max-lines N]
//   maclens describe --image <path> [--languages zh-Hans,en-US] [--top 5] [--max-lines N]
//   maclens ask      [--image <path>] [--instructions TEXT] [--stream] -- <prompt>
//
// Output: one JSON object on stdout, errors as {"error": "..."} with exit 1.
// With `ask --stream`: NDJSON lines on stdout, flushed as generation proceeds
//   {"event":"delta","text":"..."}
//   {"event":"done","task":"ask","text":"...","seconds":0.42}
// or {"error":"..."} and exit 1. `--stream` is only valid with the ask task.

import Foundation
import Vision
import ImageIO
import CoreImage

// MARK: - Argument parsing (no external deps)

struct Args {
    var task: String = ""
    var imagePath: String = ""
    var languages: [String] = ["zh-Hans", "en-US"]
    var top: Int = 5
    var maxLines: Int? = nil
    var slice: Bool = false
    var sliceHeight: Int = 4096
    var format: String = "floats"
    var instructions: String = ""
    var prompt: String = ""
    var stream: Bool = false
}

func parseArgs(_ argv: [String]) -> Args? {
    var args = Args()
    var i = 1
    var positional: [String] = []
    while i < argv.count {
        let token = argv[i]
        switch token {
        case "--image":
            i += 1
            guard i < argv.count else { return nil }
            args.imagePath = argv[i]
        case "--languages":
            i += 1
            guard i < argv.count else { return nil }
            args.languages = argv[i].split(separator: ",").map(String.init)
        case "--top":
            i += 1
            guard i < argv.count, let n = Int(argv[i]), n > 0 else { return nil }
            args.top = n
        case "--max-lines":
            i += 1
            guard i < argv.count, let n = Int(argv[i]), n > 0 else { return nil }
            args.maxLines = n
        case "--slice":
            args.slice = true
        case "--slice-height":
            i += 1
            guard i < argv.count, let n = Int(argv[i]), n > 0 else { return nil }
            args.sliceHeight = n
        case "--format":
            i += 1
            guard i < argv.count else { return nil }
            args.format = argv[i]
        case "--instructions":
            i += 1
            guard i < argv.count else { return nil }
            args.instructions = argv[i]
        case "--stream":
            args.stream = true
        case "--":
            // Everything after -- is positional (e.g. a prompt starting with "-").
            positional.append(contentsOf: argv[(i + 1)...])
            i = argv.count - 1
        default:
            if token.hasPrefix("-") { return nil }
            positional.append(token)
        }
        i += 1
    }
    guard positional.count >= 1 else { return nil }
    args.task = positional[0]
    if positional.count > 1 {
        args.prompt = positional.dropFirst().joined(separator: " ")
    }
    if args.task != "ask" && positional.count != 1 { return nil }
    return args
}

// MARK: - Image loading

/// Reads EXIF orientation and bakes it into the pixels. Vision request
/// handlers default to `.up` and ignore the metadata, so an un-rotated
/// CGImage from CGImageSource would be read sideways.
func loadCGImage(path: String) throws -> CGImage {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: path) else {
        throw NSError(domain: "maclens", code: 3, userInfo: [NSLocalizedDescriptionKey: "file does not exist: \(path)"])
    }
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        throw NSError(domain: "maclens", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open image: \(path)"])
    }
    guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw NSError(domain: "maclens", code: 2, userInfo: [NSLocalizedDescriptionKey: "cannot decode image: \(path)"])
    }
    var orientation = CGImagePropertyOrientation.up
    if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
       let number = props[kCGImagePropertyOrientation] as? NSNumber,
       let parsed = CGImagePropertyOrientation(rawValue: number.uint32Value) {
        orientation = parsed
    }
    guard orientation != .up else { return cg }
    let ci = CIImage(cgImage: cg).oriented(orientation)
    guard let baked = CIContext(options: nil).createCGImage(ci, from: ci.extent) else { return cg }
    return baked
}

// MARK: - JSON helpers

func jsonString(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
        return "{\"error\":\"json serialization failed\"}"
    }
    return String(data: data, encoding: .utf8) ?? "{}"
}

// MARK: - Tall-image slicing

/// Crop a horizontal strip of `height` pixels starting at `y` (top-left
/// origin, pixel units) from `image` and return it as a new CGImage.
func cropStrip(from image: CGImage, y: Int, height: Int) -> CGImage? {
    let w = image.width
    let h = image.height
    let safeH = max(0, min(height, h - y))
    guard safeH > 0 else { return nil }
    return image.cropping(to: CGRect(x: 0, y: y, width: w, height: safeH))
}

/// OCR a tall image by splitting it into overlapping horizontal strips.
/// Vision can miss or mis-order text on very tall screenshots (its internal
/// downscale loses small text), so we run each strip separately and stitch
/// the results back into image coordinates. Returns the same shape as
/// runOCR, plus a `sliced` flag.
func runOCRWithSlicing(image: CGImage, languages: [String], maxLines: Int?, sliceHeight: Int) throws -> [String: Any] {
    let h = image.height
    let w = image.width
    if h <= sliceHeight {
        var plain = try runOCR(image: image, languages: languages, maxLines: maxLines)
        plain["sliced"] = false
        return plain
    }

    // Overlap by 10% so a line that straddles a cut is seen whole in at
    // least one strip.
    let overlap = max(1, sliceHeight / 10)
    let step = max(1, sliceHeight - overlap)
    var strips: [(offsetY: Int, stripH: Int)] = []
    var y = 0
    while y < h {
        let stripH = min(sliceHeight, h - y)
        strips.append((y, stripH))
        if y + stripH >= h { break }
        y += step
    }

    var allLines: [[String: Any]] = []
    for strip in strips {
        guard let cropped = cropStrip(from: image, y: strip.offsetY, height: strip.stripH) else { continue }
        let partial = try runOCR(image: cropped, languages: languages, maxLines: nil)
        let lines = partial["lines"] as! [[String: Any]]
        // runOCR already converts Vision's bottom-left bbox to top-left.
        // Here we only map strip-local coordinates to whole-image ones.
        let stripH = Double(strip.stripH)
        let imgH = Double(h)
        for line in lines {
            var box = line["bbox"] as! [String: Any]
            let bx = box["x"] as! Double
            let by = box["y"] as! Double
            let bw = box["width"] as! Double
            let bh = box["height"] as! Double
            // strip-local top-left -> whole-image top-left
            let topInStrip = by
            let topInImage = (Double(strip.offsetY) + topInStrip * stripH) / imgH
            box["x"] = bx
            box["y"] = topInImage
            box["width"] = bw
            box["height"] = bh * (stripH / imgH)
            var newLine = line
            newLine["bbox"] = box
            newLine["slice"] = strip.offsetY
            allLines.append(newLine)
        }
    }

    // De-duplicate lines that appear in the overlap of two strips: same text
    // at nearly the same position is one physical line seen twice. The
    // tolerance is in the same (whole-image normalized) units as the boxes:
    // half the line height vertically, 5% of the width horizontally.
    var unique: [[String: Any]] = []
    let sortedLines = allLines.sorted { (a, b) in
        let aBox = a["bbox"] as! [String: Any]
        let bBox = b["bbox"] as! [String: Any]
        return (aBox["y"] as! Double) < (bBox["y"] as! Double)
    }
    for line in sortedLines {
        let text = line["text"] as? String ?? ""
        let box = line["bbox"] as! [String: Any]
        let y = box["y"] as! Double
        let x = box["x"] as! Double
        let h = box["height"] as! Double
        let duplicate = unique.contains { existing in
            guard (existing["text"] as? String) == text else { return false }
            let eBox = existing["bbox"] as! [String: Any]
            let ey = eBox["y"] as! Double
            let ex = eBox["x"] as! Double
            let eh = eBox["height"] as! Double
            return abs(ey - y) < max(h, eh) * 0.5 && abs(ex - x) < 0.05
        }
        if duplicate { continue }
        unique.append(line)
    }
    let wasTruncated = maxLines != nil && unique.count > (maxLines ?? 0)
    if let maxLines = maxLines, unique.count > maxLines {
        unique = Array(unique.prefix(maxLines))
    }
    let fullText = unique.compactMap { $0["text"] as? String }.joined(separator: "\n")

    return [
        "task": "ocr",
        "language": languages,
        "full_text": fullText,
        "lines": unique,
        "line_count": unique.count,
        "truncated": wasTruncated,
        "sliced": true,
        "slice_count": strips.count,
    ]
}

// MARK: - OCR

func runOCR(image: CGImage, languages: [String], maxLines: Int? = nil) throws -> [String: Any] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = languages

    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])

    var lines: [[String: Any]] = []
    for obs in request.results ?? [] {
        guard let candidate = obs.topCandidates(1).first else { continue }
        let box = obs.boundingBox // normalized, origin bottom-left (Vision)
        // Output convention (documented): normalized, origin top-left.
        let line: [String: Any] = [
            "text": candidate.string,
            "confidence": candidate.confidence,
            "bbox": [
                "x": Double(box.origin.x),
                "y": 1.0 - Double(box.origin.y) - Double(box.size.height),
                "width": Double(box.size.width),
                "height": Double(box.size.height),
            ],
        ]
        lines.append(line)
    }
    // Sort top-to-bottom, then left-to-right (bboxes are top-left now).
    // Bucket the row before comparing so the comparator is a strict weak order.
    lines.sort { a, b in
        let ay = (a["bbox"] as! [String: Any])["y"] as! Double
        let by = (b["bbox"] as! [String: Any])["y"] as! Double
        let aRow = Int((ay / 0.02).rounded(.down))
        let bRow = Int((by / 0.02).rounded(.down))
        if aRow != bRow { return aRow < bRow }
        let ax = (a["bbox"] as! [String: Any])["x"] as! Double
        let bx = (b["bbox"] as! [String: Any])["x"] as! Double
        return ax < bx
    }
    let wasTruncated = maxLines != nil && lines.count > (maxLines ?? 0)
    if let maxLines = maxLines, lines.count > maxLines {
        lines = Array(lines.prefix(maxLines))
    }
    let fullText = lines.compactMap { $0["text"] as? String }.joined(separator: "\n")
    return [
        "task": "ocr",
        "language": languages,
        "full_text": fullText,
        "lines": lines,
        "line_count": lines.count,
        "truncated": wasTruncated,
        "sliced": false,
    ]
}

// MARK: - Classification

func runClassify(image: CGImage, top: Int) throws -> [String: Any] {
    let request = VNClassifyImageRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])

    var observations: [[String: Any]] = []
    // Vision does not document an order for classification observations;
    // Apple's own sample sorts by confidence before taking the top N.
    let ranked = (request.results ?? []).sorted { $0.confidence > $1.confidence }
    for obs in ranked.prefix(top) {
        observations.append([
            "identifier": obs.identifier,
            "confidence": obs.confidence,
        ])
    }
    return [
        "task": "classify",
        "observations": observations,
    ]
}

// MARK: - Face detection

func runFaces(image: CGImage) throws -> [String: Any] {
    let request = VNDetectFaceRectanglesRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])

    var faces: [[String: Any]] = []
    for obs in request.results ?? [] {
        let box = obs.boundingBox
        faces.append([
            "bbox": [
                "x": Double(box.origin.x),
                "y": 1.0 - Double(box.origin.y) - Double(box.size.height),
                "width": Double(box.size.width),
                "height": Double(box.size.height),
            ],
            "confidence": obs.confidence,
        ])
    }
    return [
        "task": "faces",
        "faces": faces,
        "face_count": faces.count,
    ]
}

// MARK: - Document parsing (OCR + layout summary)

/// Build the simple left/right column layout summary from OCR lines.
func layoutFor(image: CGImage, lines: [[String: Any]]) -> [String: Any] {
    let width = Double(image.width)
    var leftCol: [String] = []
    var rightCol: [String] = []
    for line in lines {
        let box = line["bbox"] as! [String: Any]
        let x = box["x"] as! Double
        let w = box["width"] as! Double
        let mid = x + w / 2
        if mid < 0.5 { leftCol.append(line["text"] as! String) }
        else { rightCol.append(line["text"] as! String) }
    }
    return [
        "columns": [
            ["side": "left", "text": leftCol.joined(separator: " ")],
            ["side": "right", "text": rightCol.joined(separator: " ")],
        ].filter { !($0["text"] as! String).isEmpty },
        "image_dimensions": ["width": width, "height": Double(image.height)],
    ]
}

func runDocument(image: CGImage, languages: [String], maxLines: Int? = nil) throws -> [String: Any] {
    let ocr = try runOCR(image: image, languages: languages, maxLines: maxLines)
    var result = ocr
    result["task"] = "document"
    result["layout"] = layoutFor(image: image, lines: result["lines"] as! [[String: Any]])
    return result
}

// MARK: - Combined describe (OCR + classify + faces + layout)

func runDescribe(image: CGImage, languages: [String], top: Int, maxLines: Int?) throws -> [String: Any] {
    let ocr = try runOCR(image: image, languages: languages, maxLines: maxLines)
    let classify = try runClassify(image: image, top: top)
    let faces = try runFaces(image: image)
    // Reuse the OCR we already ran — do not OCR the image twice.
    let layout = layoutFor(image: image, lines: ocr["lines"] as? [[String: Any]] ?? [])
    return [
        "task": "describe",
        "image_dimensions": layout["image_dimensions"] ?? [:],
        "ocr": ocr,
        "classification": classify,
        "faces": faces,
        "layout": layout,
    ]
}

// MARK: - Feature-print embedding (similarity / clustering)

func runEmbed(image: CGImage, format: String) throws -> [String: Any] {
    let request = VNGenerateImageFeaturePrintRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    guard let fp = request.results?.first else {
        throw NSError(domain: "maclens", code: 4, userInfo: [NSLocalizedDescriptionKey: "no feature print produced"])
    }
    let data = fp.data
    let count = fp.elementCount
    let isFloat = fp.elementType == .float
    if format == "base64" {
        return [
            "task": "embed",
            "element_count": count,
            "encoding": "base64",
            "element_type": isFloat ? "float32" : "float64",
            "vector": data.base64EncodedString(),
        ]
    }
    let elementSize = isFloat ? MemoryLayout<Float>.size : MemoryLayout<Double>.size
    guard data.count >= count * elementSize else {
        throw NSError(domain: "maclens", code: 4, userInfo: [NSLocalizedDescriptionKey: "feature print data is truncated"])
    }
    let values: [Double] = data.withUnsafeBytes { raw -> [Double] in
        var out: [Double] = []
        out.reserveCapacity(count)
        if isFloat {
            for i in 0..<count {
                out.append(Double(raw.loadUnaligned(fromByteOffset: i * elementSize, as: Float.self)))
            }
        } else {
            for i in 0..<count {
                out.append(raw.loadUnaligned(fromByteOffset: i * elementSize, as: Double.self))
            }
        }
        return out
    }
    return [
        "task": "embed",
        "element_count": count,
        "encoding": "floats",
        "element_type": isFloat ? "float32" : "float64",
        "vector": values,
    ]
}

// MARK: - Barcode / QR detection

func runBarcodes(image: CGImage) throws -> [String: Any] {
    let request = VNDetectBarcodesRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    var items: [[String: Any]] = []
    for obs in request.results ?? [] {
        let box = obs.boundingBox
        items.append([
            "payload": obs.payloadStringValue ?? "",
            "symbology": obs.symbology.rawValue,
            "confidence": obs.confidence,
            "bbox": [
                "x": Double(box.origin.x),
                "y": 1.0 - Double(box.origin.y) - Double(box.size.height),
                "width": Double(box.size.width),
                "height": Double(box.size.height),
            ],
        ])
    }
    return [
        "task": "barcodes",
        "barcodes": items,
        "count": items.count,
    ]
}

// MARK: - Animal recognition

func runAnimals(image: CGImage) throws -> [String: Any] {
    let request = VNRecognizeAnimalsRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    var animals: [[String: Any]] = []
    for obs in request.results ?? [] {
        let box = obs.boundingBox
        var labels: [[String: Any]] = []
        for label in obs.labels {
            labels.append(["identifier": label.identifier, "confidence": label.confidence])
        }
        animals.append([
            "labels": labels,
            "confidence": obs.confidence,
            "bbox": [
                "x": Double(box.origin.x),
                "y": 1.0 - Double(box.origin.y) - Double(box.size.height),
                "width": Double(box.size.width),
                "height": Double(box.size.height),
            ],
        ])
    }
    return [
        "task": "animals",
        "animals": animals,
        "count": animals.count,
    ]
}

// MARK: - Human body pose

func runPose(image: CGImage) throws -> [String: Any] {
    let request = VNDetectHumanBodyPoseRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    var people: [[String: Any]] = []
    for obs in request.results ?? [] {
        var joints: [[String: Any]] = []
        let points = try obs.recognizedPoints(.all)
        for (name, point) in points {
            joints.append([
                "joint": name.rawValue,
                "x": Double(point.location.x),
                "y": 1.0 - Double(point.location.y),
                "confidence": point.confidence,
            ])
        }
        people.append(["joints": joints, "joint_count": joints.count])
    }
    return [
        "task": "pose",
        "people": people,
        "person_count": people.count,
    ]
}

// MARK: - Aesthetics / utility scoring

func runAesthetics(image: CGImage) throws -> [String: Any] {
    if #available(macOS 15.0, *) {
        let request = VNCalculateImageAestheticsScoresRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        guard let obs = request.results?.first else {
            throw NSError(domain: "maclens", code: 5, userInfo: [NSLocalizedDescriptionKey: "no aesthetics observation produced"])
        }
        return [
            "task": "aesthetics",
            "overall_score": Double(obs.overallScore),
            "is_utility": obs.isUtility,
        ]
    }
    throw NSError(domain: "maclens", code: 5, userInfo: [NSLocalizedDescriptionKey: "aesthetics requires macOS 15 or newer"])
}

// MARK: - Saliency regions

func runSaliency(image: CGImage) throws -> [String: Any] {
    let request = VNGenerateAttentionBasedSaliencyImageRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    guard let obs = request.results?.first else {
        throw NSError(domain: "maclens", code: 6, userInfo: [NSLocalizedDescriptionKey: "no saliency observation produced"])
    }
    var regions: [[String: Any]] = []
    for box in obs.salientObjects ?? [] {
        regions.append([
            "bbox": [
                "x": Double(box.boundingBox.origin.x),
                "y": 1.0 - Double(box.boundingBox.origin.y) - Double(box.boundingBox.size.height),
                "width": Double(box.boundingBox.size.width),
                "height": Double(box.boundingBox.size.height),
            ],
            "confidence": box.confidence,
        ])
    }
    return [
        "task": "saliency",
        "regions": regions,
        "region_count": regions.count,
    ]
}

// MARK: - Main

func main() async -> Int32 {
    let argv = CommandLine.arguments
    guard let args = parseArgs(argv) else {
        print(jsonString(["error": "usage: maclens <ocr|classify|faces|document|describe|embed|barcodes|animals|pose|aesthetics|saliency|ask> --image <path> [--languages a,b] [--top N] [--max-lines N] [--slice] [--slice-height N] [--format floats|base64] [--instructions TEXT] [--stream (ask only)]"]))
        return 2
    }
    let validTasks = ["ocr", "classify", "faces", "document", "describe", "embed", "barcodes", "animals", "pose", "aesthetics", "saliency", "ask"]
    guard validTasks.contains(args.task) else {
        print(jsonString(["error": "unknown task: \(args.task)"]))
        return 2
    }
    if args.stream && args.task != "ask" {
        print(jsonString(["error": "--stream is only supported with the ask task"]))
        return 2
    }
    do {
        if args.task == "ask" {
            guard #available(macOS 27.0, *) else {
                print(jsonString(["error": "ask requires macOS 27 or newer"]))
                return 1
            }
            if args.stream {
                try await runAskStream(prompt: args.prompt, instructions: args.instructions, imagePath: args.imagePath)
                return 0
            }
            let result = try await runAsk(prompt: args.prompt, instructions: args.instructions, imagePath: args.imagePath)
            print(jsonString(result))
            return 0
        }
        let image = try loadCGImage(path: args.imagePath)
        let result: [String: Any]
        switch args.task {
        case "ocr":
            if args.slice {
                result = try runOCRWithSlicing(image: image, languages: args.languages, maxLines: args.maxLines, sliceHeight: args.sliceHeight)
            } else {
                result = try runOCR(image: image, languages: args.languages, maxLines: args.maxLines)
            }
        case "classify":
            result = try runClassify(image: image, top: args.top)
        case "faces":
            result = try runFaces(image: image)
        case "document":
            if args.slice {
                let sliced = try runOCRWithSlicing(image: image, languages: args.languages, maxLines: args.maxLines, sliceHeight: args.sliceHeight)
                var doc = sliced
                doc["task"] = "document"
                doc["layout"] = try layoutFor(image: image, lines: sliced["lines"] as! [[String: Any]])
                result = doc
            } else {
                result = try runDocument(image: image, languages: args.languages, maxLines: args.maxLines)
            }
        case "describe":
            if args.slice {
                let sliced = try runOCRWithSlicing(image: image, languages: args.languages, maxLines: args.maxLines, sliceHeight: args.sliceHeight)
                let classify = try runClassify(image: image, top: args.top)
                let faces = try runFaces(image: image)
                let layout = try layoutFor(image: image, lines: sliced["lines"] as! [[String: Any]])
                result = [
                    "task": "describe",
                    "image_dimensions": ["width": Double(image.width), "height": Double(image.height)],
                    "ocr": sliced,
                    "classification": classify,
                    "faces": faces,
                    "layout": layout,
                ]
            } else {
                result = try runDescribe(image: image, languages: args.languages, top: args.top, maxLines: args.maxLines)
            }
        case "embed":
            result = try runEmbed(image: image, format: args.format)
        case "barcodes":
            result = try runBarcodes(image: image)
        case "animals":
            result = try runAnimals(image: image)
        case "pose":
            result = try runPose(image: image)
        case "aesthetics":
            result = try runAesthetics(image: image)
        case "saliency":
            result = try runSaliency(image: image)
        default:
            print(jsonString(["error": "unknown task: \(args.task)"]))
            return 2
        }
        print(jsonString(result))
        return 0
    } catch {
        if args.stream {
            emitStreamLine(["error": error.localizedDescription])
        } else {
            print(jsonString(["error": error.localizedDescription]))
        }
        return 1
    }
}

exit(await main())
