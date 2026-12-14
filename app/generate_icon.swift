#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generates a 1024x1024 macOS Liquid Glass AppIcon for Gemini Helper
// and outputs all required iconset sizes + AppIcon.icns.

func makeSquirclePath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
    // Apple macOS continuous rounded-square (squircle) profile
    let path = CGMutablePath()
    let x = rect.minX
    let y = rect.minY
    let w = rect.width
    let h = rect.height
    let r = min(cornerRadius, min(w, h) / 2.0)
    let c = r * 1.12
    let k = r * 0.36

    path.move(to: CGPoint(x: x + c, y: y))
    path.addLine(to: CGPoint(x: x + w - c, y: y))
    path.addCurve(
        to: CGPoint(x: x + w, y: y + c),
        control1: CGPoint(x: x + w - k, y: y),
        control2: CGPoint(x: x + w, y: y + k)
    )
    path.addLine(to: CGPoint(x: x + w, y: y + h - c))
    path.addCurve(
        to: CGPoint(x: x + w - c, y: y + h),
        control1: CGPoint(x: x + w, y: y + h - k),
        control2: CGPoint(x: x + w - k, y: y + h)
    )
    path.addLine(to: CGPoint(x: x + c, y: y + h))
    path.addCurve(
        to: CGPoint(x: x, y: y + h - c),
        control1: CGPoint(x: x + k, y: y + h),
        control2: CGPoint(x: x, y: y + h - k)
    )
    path.addLine(to: CGPoint(x: x, y: y + c))
    path.addCurve(
        to: CGPoint(x: x + c, y: y),
        control1: CGPoint(x: x, y: y + k),
        control2: CGPoint(x: x + k, y: y)
    )
    path.closeSubpath()
    return path
}

func makeSparklePath(center: CGPoint, outer: CGFloat, inner: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let top = CGPoint(x: center.x, y: center.y + outer)
    let right = CGPoint(x: center.x + outer, y: center.y)
    let bottom = CGPoint(x: center.x, y: center.y - outer)
    let left = CGPoint(x: center.x - outer, y: center.y)

    path.move(to: top)
    path.addCurve(
        to: right,
        control1: CGPoint(x: center.x + inner * 0.36, y: center.y + inner * 1.18),
        control2: CGPoint(x: center.x + inner * 1.18, y: center.y + inner * 0.36)
    )
    path.addCurve(
        to: bottom,
        control1: CGPoint(x: center.x + inner * 1.18, y: center.y - inner * 0.36),
        control2: CGPoint(x: center.x + inner * 0.36, y: center.y - inner * 1.18)
    )
    path.addCurve(
        to: left,
        control1: CGPoint(x: center.x - inner * 0.36, y: center.y - inner * 1.18),
        control2: CGPoint(x: center.x - inner * 1.18, y: center.y - inner * 0.36)
    )
    path.addCurve(
        to: top,
        control1: CGPoint(x: center.x - inner * 1.18, y: center.y + inner * 0.36),
        control2: CGPoint(x: center.x - inner * 0.36, y: center.y + inner * 1.18)
    )
    path.closeSubpath()
    return path
}

func renderIcon(pixelSize: Int) -> CGImage {
    let s = CGFloat(pixelSize)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Apple HIG macOS icon grid: 824/1024 squircle centered
    let margin = s * (100.0 / 1024.0)
    let box = CGRect(x: margin, y: margin, width: s - margin * 2.0, height: s - margin * 2.0)
    let cornerRadius = box.width * 0.225
    let squircle = makeSquirclePath(in: box, cornerRadius: cornerRadius)

    // 1. Soft ambient drop shadow beneath the glass squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.032,
        color: CGColor(srgbRed: 0.12, green: 0.18, blue: 0.28, alpha: 0.25)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.89, green: 0.92, blue: 0.96, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Main Liquid Glass body (bright airy silver-white to cool sky-mist)
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let bodyGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.97, green: 0.985, blue: 0.998, alpha: 1.0),
            CGColor(srgbRed: 0.90, green: 0.932, blue: 0.965, alpha: 1.0),
            CGColor(srgbRed: 0.805, green: 0.855, blue: 0.912, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 0.54, 1.0]
    )!
    ctx.drawLinearGradient(
        bodyGrad,
        start: CGPoint(x: box.minX + box.width * 0.14, y: box.maxY),
        end: CGPoint(x: box.maxX - box.width * 0.10, y: box.minY),
        options: []
    )

    // Subtle cool sky-blue radial bloom in upper-right behind the crystal star
    let starCenter = CGPoint(x: box.minX + box.width * 0.70, y: box.minY + box.height * 0.69)
    let starAmbient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.48, green: 0.66, blue: 1.0, alpha: 0.30),
            CGColor(srgbRed: 0.60, green: 0.72, blue: 0.98, alpha: 0.09),
            CGColor(srgbRed: 0.60, green: 0.72, blue: 0.98, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawRadialGradient(
        starAmbient,
        startCenter: starCenter,
        startRadius: 0,
        endCenter: starCenter,
        endRadius: box.width * 0.35,
        options: []
    )

    // Top specular glass highlight dome
    ctx.saveGState()
    let domeRect = CGRect(
        x: box.minX - box.width * 0.12,
        y: box.minY + box.height * 0.56,
        width: box.width * 1.24,
        height: box.height * 0.56
    )
    ctx.addEllipse(in: domeRect)
    ctx.clip()
    let domeGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.68),
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14),
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        domeGrad,
        start: CGPoint(x: box.midX, y: box.maxY),
        end: CGPoint(x: box.midX, y: box.minY + box.height * 0.56),
        options: []
    )
    ctx.restoreGState()

    // Inner thick glass edge refraction (luminous white bevel)
    ctx.saveGState()
    let innerBox = box.insetBy(dx: box.width * 0.018, dy: box.width * 0.018)
    let innerSquircle = makeSquirclePath(in: innerBox, cornerRadius: cornerRadius * 0.94)
    ctx.addPath(innerSquircle)
    ctx.setLineWidth(box.width * 0.022)
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.58))
    ctx.strokePath()
    ctx.restoreGState()

    // Subtle pearlescent iridescent sheen along rim
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setLineWidth(box.width * 0.028)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let iridGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 1.0, green: 0.94, blue: 0.88, alpha: 0.58),
            CGColor(srgbRed: 0.76, green: 0.90, blue: 1.0, alpha: 0.54),
            CGColor(srgbRed: 0.70, green: 0.80, blue: 0.95, alpha: 0.48),
            CGColor(srgbRed: 0.92, green: 0.82, blue: 0.98, alpha: 0.56),
        ] as CFArray,
        locations: [0.0, 0.35, 0.70, 1.0]
    )!
    ctx.drawLinearGradient(
        iridGrad,
        start: CGPoint(x: box.minX, y: box.maxY),
        end: CGPoint(x: box.maxX, y: box.minY),
        options: []
    )
    ctx.restoreGState()

    // 3. Lower-left recessed frosted cool-slate terminal tile
    let tileW = box.width * 0.445
    let tileH = box.height * 0.375
    let tileRect = CGRect(
        x: box.minX + box.width * 0.125,
        y: box.minY + box.height * 0.125,
        width: tileW,
        height: tileH
    )
    let tileRadius = tileH * 0.24
    let tilePath = makeSquirclePath(in: tileRect, cornerRadius: tileRadius)

    // Tile soft drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -box.width * 0.012),
        blur: box.width * 0.024,
        color: CGColor(srgbRed: 0.15, green: 0.22, blue: 0.32, alpha: 0.24)
    )
    ctx.addPath(tilePath)
    ctx.setFillColor(CGColor(srgbRed: 0.44, green: 0.51, blue: 0.59, alpha: 0.92))
    ctx.fillPath()
    ctx.restoreGState()

    // Tile frosted cool-slate gradient fill
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let tileGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.56, green: 0.625, blue: 0.70, alpha: 0.96),
            CGColor(srgbRed: 0.43, green: 0.50, blue: 0.585, alpha: 0.97),
            CGColor(srgbRed: 0.36, green: 0.43, blue: 0.52, alpha: 0.98),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        tileGrad,
        start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX, y: tileRect.minY),
        options: []
    )
    let tileSpec = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.26),
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        tileSpec,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: tileRect.midY),
        options: []
    )
    ctx.restoreGState()

    // Tile crisp glass rim
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.setLineWidth(max(1.0, box.width * 0.008))
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.56))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp luminous white `>_` prompt inside terminal tile
    let promptPath = CGMutablePath()
    let chevronLeft = tileRect.minX + tileW * 0.225
    let chevronTipX = tileRect.minX + tileW * 0.415
    let chevronMidY = tileRect.midY + tileH * 0.015
    let chevronHalfH = tileH * 0.215

    promptPath.move(to: CGPoint(x: chevronLeft, y: chevronMidY + chevronHalfH))
    promptPath.addLine(to: CGPoint(x: chevronTipX, y: chevronMidY))
    promptPath.addLine(to: CGPoint(x: chevronLeft, y: chevronMidY - chevronHalfH))

    let underY = tileRect.minY + tileH * 0.275
    promptPath.move(to: CGPoint(x: tileRect.minX + tileW * 0.52, y: underY))
    promptPath.addLine(to: CGPoint(x: tileRect.minX + tileW * 0.775, y: underY))

    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: box.width * 0.018,
        color: CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.55)
    )
    ctx.addPath(promptPath)
    ctx.setLineWidth(max(1.4, tileH * 0.095))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(srgbRed: 0.99, green: 0.995, blue: 1.0, alpha: 1.0))
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Upper-right crystalline sapphire-to-violet 4-point Gemini star
    let starOuter = box.width * 0.195
    let starInner = starOuter * 0.265
    let starPath = makeSparklePath(center: starCenter, outer: starOuter, inner: starInner)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -box.width * 0.010),
        blur: box.width * 0.028,
        color: CGColor(srgbRed: 0.30, green: 0.45, blue: 0.96, alpha: 0.44)
    )
    ctx.addPath(starPath)
    ctx.setFillColor(CGColor(srgbRed: 0.36, green: 0.56, blue: 0.98, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(starPath)
    ctx.clip()

    let starBaseGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.54, green: 0.80, blue: 1.0, alpha: 1.0),
            CGColor(srgbRed: 0.32, green: 0.56, blue: 0.98, alpha: 1.0),
            CGColor(srgbRed: 0.48, green: 0.38, blue: 0.92, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        starBaseGrad,
        start: CGPoint(x: starCenter.x - starOuter, y: starCenter.y + starOuter),
        end: CGPoint(x: starCenter.x + starOuter, y: starCenter.y - starOuter),
        options: []
    )

    let diag = starOuter * 0.62
    let pts: [CGPoint] = [
        CGPoint(x: starCenter.x, y: starCenter.y + starOuter),
        CGPoint(x: starCenter.x + diag, y: starCenter.y + diag),
        CGPoint(x: starCenter.x + starOuter, y: starCenter.y),
        CGPoint(x: starCenter.x + diag, y: starCenter.y - diag),
        CGPoint(x: starCenter.x, y: starCenter.y - starOuter),
        CGPoint(x: starCenter.x - diag, y: starCenter.y - diag),
        CGPoint(x: starCenter.x - starOuter, y: starCenter.y),
        CGPoint(x: starCenter.x - diag, y: starCenter.y + diag),
    ]
    let facetColors: [CGColor] = [
        CGColor(srgbRed: 0.78, green: 0.92, blue: 1.0, alpha: 0.72),
        CGColor(srgbRed: 0.44, green: 0.36, blue: 0.90, alpha: 0.62),
        CGColor(srgbRed: 0.28, green: 0.44, blue: 0.92, alpha: 0.58),
        CGColor(srgbRed: 0.64, green: 0.84, blue: 1.0, alpha: 0.55),
        CGColor(srgbRed: 0.24, green: 0.46, blue: 0.92, alpha: 0.62),
        CGColor(srgbRed: 0.68, green: 0.88, blue: 1.0, alpha: 0.68),
        CGColor(srgbRed: 0.34, green: 0.58, blue: 0.98, alpha: 0.55),
        CGColor(srgbRed: 0.86, green: 0.96, blue: 1.0, alpha: 0.82),
    ]
    for i in 0..<8 {
        let tri = CGMutablePath()
        tri.move(to: starCenter)
        tri.addLine(to: pts[i])
        tri.addLine(to: pts[(i + 1) % 8])
        tri.closeSubpath()
        ctx.addPath(tri)
        ctx.setFillColor(facetColors[i])
        ctx.fillPath()
    }

    let coreGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95),
            CGColor(srgbRed: 0.78, green: 0.93, blue: 1.0, alpha: 0.45),
            CGColor(srgbRed: 0.78, green: 0.93, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 0.38, 1.0]
    )!
    ctx.drawRadialGradient(
        coreGrad,
        startCenter: starCenter,
        startRadius: 0,
        endCenter: starCenter,
        endRadius: starOuter * 0.48,
        options: []
    )

    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.72))
    ctx.setLineWidth(max(0.8, box.width * 0.0045))
    ctx.move(to: CGPoint(x: starCenter.x, y: starCenter.y - starOuter))
    ctx.addLine(to: CGPoint(x: starCenter.x, y: starCenter.y + starOuter))
    ctx.move(to: CGPoint(x: starCenter.x - starOuter, y: starCenter.y))
    ctx.addLine(to: CGPoint(x: starCenter.x + starOuter, y: starCenter.y))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(starPath)
    ctx.setLineWidth(max(0.8, box.width * 0.0045))
    ctx.setStrokeColor(CGColor(srgbRed: 0.25, green: 0.36, blue: 0.85, alpha: 0.55))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()

    // 5. Outer subtle crisp glass border
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setLineWidth(max(1.0, box.width * 0.006))
    ctx.setStrokeColor(CGColor(srgbRed: 0.54, green: 0.62, blue: 0.73, alpha: 0.48))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func encodePNG(_ image: CGImage, dpi: Int) throws -> Data {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
    return data as Data
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}

let args = CommandLine.arguments
let scriptDir = URL(fileURLWithPath: args[0]).deletingLastPathComponent()
let resourcesDir = args.count > 1
    ? URL(fileURLWithPath: args[1], isDirectory: true)
    : scriptDir.appendingPathComponent("Resources", isDirectory: true)

let fm = FileManager.default
try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

// Standard Apple ICNS PNG chunks (16..1024 @1x and @2x)
let chunks: [(String, Int, Int)] = [
    ("icp4", 16, 72),
    ("ic11", 32, 144),
    ("icp5", 32, 72),
    ("ic12", 64, 144),
    ("ic07", 128, 72),
    ("ic13", 256, 144),
    ("ic08", 256, 72),
    ("ic14", 512, 144),
    ("ic09", 512, 72),
    ("ic10", 1024, 144),
]

var body = Data()
var cachedPNG: [String: Data] = [:]

for (osType, px, dpi) in chunks {
    let key = "\(px)-\(dpi)"
    let pngData: Data
    if let existing = cachedPNG[key] {
        pngData = existing
    } else {
        let img = renderIcon(pixelSize: px)
        pngData = try encodePNG(img, dpi: dpi)
        cachedPNG[key] = pngData
        if px == 1024 {
            try pngData.write(to: resourcesDir.appendingPathComponent("AppIcon.png"))
        }
    }
    body.append(osType.data(using: .ascii)!)
    appendUInt32BE(UInt32(8 + pngData.count), to: &body)
    body.append(pngData)
}

var icns = Data()
icns.append("icns".data(using: .ascii)!)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
try icns.write(to: icnsURL)
print("Generated: \(icnsURL.path) (\(icns.count) bytes)")
