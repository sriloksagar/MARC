#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics

let rootDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assetsDir = rootDir.appendingPathComponent("Resources/IconAssets")
try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

// MARK: - Concentric Geometry (1024x1024 canvas)
// Equal radial steps: R1 = 92, R2 = 182, R3 = 272 (step = 90 px)
// Left semi-circle & dots centered at (cxLeft, cy)
// Right concentric wave arcs centered at (cxRight, cy) from -90° to +90°
// -> Wave tips align vertically at x = cxRight
// -> Outermost wave (R3) aligns horizontally with top/bottom dots (90°, 270°)
// -> Middle wave (R2) aligns horizontally with left semi-circle top/bottom edges
// -> Innermost wave (R1) aligns horizontally with top/bottom edges of inner speaker
let cy: CGFloat = 512.0
let cxLeft: CGFloat = 480.0
let cxRight: CGFloat = 550.0

let r1: CGFloat = 92.0
let r2: CGFloat = 182.0
let r3: CGFloat = 272.0

let strokeW: CGFloat = 30.0
let dotRadius: CGFloat = 21.0
let dotCount = 6
let dotStartDeg: CGFloat = 90.0
let dotEndDeg: CGFloat = 270.0

// Inner speaker positioned at visual centroid of D-shape, top/bottom edges aligned with R1
let spkLeft: CGFloat = 352.0
let spkMid: CGFloat = 388.0
let spkRight: CGFloat = 434.0
let spkHalfNeck: CGFloat = 32.0
let spkHalfCone: CGFloat = 86.0 // + 6px half stroke = 92 (matches r1)
let spkStroke: CGFloat = 12.0

func deg2rad(_ d: CGFloat) -> CGFloat { d * .pi / 180.0 }

// MARK: - 1. Generate SVG Assets (for Apple Icon Composer)

func svgHeader(_ title: String) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
      <title>\(title)</title>

    """
}

func dialAndSpeakerSVGContent() -> String {
    let topY = cy - r2
    let botY = cy + r2
    let dialPath = String(
        format: "M %.2f %.2f L %.2f %.2f A %.2f %.2f 0 0 1 %.2f %.2f Z",
        cxLeft, topY,
        cxLeft, botY,
        r2, r2, cxLeft, topY
    )
    let speakerPath = String(
        format: "M %.2f %.2f L %.2f %.2f L %.2f %.2f L %.2f %.2f L %.2f %.2f L %.2f %.2f Z",
        spkLeft, cy - spkHalfNeck,
        spkMid, cy - spkHalfNeck,
        spkRight, cy - spkHalfCone,
        spkRight, cy + spkHalfCone,
        spkMid, cy + spkHalfNeck,
        spkLeft, cy + spkHalfNeck
    )
    return """
      <g fill="none" stroke="#FFFFFF" stroke-width="\(Int(strokeW))" stroke-linecap="round" stroke-linejoin="round">
        <path d="\(dialPath)"/>
      </g>
      <path d="\(speakerPath)" fill="#FFFFFF" stroke="#FFFFFF" stroke-width="\(Int(spkStroke))" stroke-linejoin="round"/>

    """
}

func dotsSVGContent() -> String {
    var out = "  <g fill=\"#FFFFFF\">\n"
    for i in 0..<dotCount {
        let t = CGFloat(i) / CGFloat(dotCount - 1)
        let deg = dotStartDeg + t * (dotEndDeg - dotStartDeg)
        let rad = deg2rad(deg)
        let x = cxLeft + r3 * cos(rad)
        let y = cy - r3 * sin(rad)
        out += String(format: "    <circle cx=\"%.2f\" cy=\"%.2f\" r=\"%.2f\"/>\n", x, y, dotRadius)
    }
    out += "  </g>\n"
    return out
}

func wavesSVGContent() -> String {
    var out = "  <g fill=\"none\" stroke=\"#FFFFFF\" stroke-width=\"\(Int(strokeW))\" stroke-linecap=\"round\">\n"
    for r in [r1, r2, r3] {
        let d = String(
            format: "M %.2f %.2f A %.2f %.2f 0 0 1 %.2f %.2f",
            cxRight, cy - r, r, r, cxRight, cy + r
        )
        out += "    <path d=\"\(d)\"/>\n"
    }
    out += "  </g>\n"
    return out
}

func writeSVG(_ name: String, title: String, body: String) throws {
    let full = svgHeader(title) + body + "</svg>\n"
    try full.write(to: assetsDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
}

try writeSVG("01-SpeakerDial.svg", title: "MARC Dial & Speaker", body: dialAndSpeakerSVGContent())
try writeSVG("02-ChannelDots.svg", title: "MARC Channel Dots", body: dotsSVGContent())
try writeSVG("03-SoundWaves.svg", title: "MARC Sound Waves", body: wavesSVGContent())
try writeSVG(
    "MARC-Foreground.svg",
    title: "MARC Foreground Logo",
    body: dialAndSpeakerSVGContent() + dotsSVGContent() + wavesSVGContent()
)

// MARK: - 2. CoreGraphics Drawing Helpers (CG uses bottom-left origin)

func drawDialAndSpeaker(in ctx: CGContext, color: CGColor, shadow: Bool = false) {
    ctx.saveGState()
    if shadow {
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(gray: 0, alpha: 0.25))
    }
    let path = CGMutablePath()
    path.move(to: CGPoint(x: cxLeft, y: cy + r2))
    path.addArc(center: CGPoint(x: cxLeft, y: cy), radius: r2, startAngle: .pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
    path.closeSubpath()

    ctx.setStrokeColor(color)
    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(path)
    ctx.strokePath()

    let spk = CGMutablePath()
    spk.move(to: CGPoint(x: spkLeft, y: cy - spkHalfNeck))
    spk.addLine(to: CGPoint(x: spkMid, y: cy - spkHalfNeck))
    spk.addLine(to: CGPoint(x: spkRight, y: cy - spkHalfCone))
    spk.addLine(to: CGPoint(x: spkRight, y: cy + spkHalfCone))
    spk.addLine(to: CGPoint(x: spkMid, y: cy + spkHalfNeck))
    spk.addLine(to: CGPoint(x: spkLeft, y: cy + spkHalfNeck))
    spk.closeSubpath()

    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(color)
    ctx.setStrokeColor(color)
    ctx.setLineWidth(spkStroke)
    ctx.setLineJoin(.round)
    ctx.addPath(spk)
    ctx.drawPath(using: .fillStroke)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func drawDots(in ctx: CGContext, color: CGColor, shadow: Bool = false) {
    ctx.saveGState()
    if shadow {
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(gray: 0, alpha: 0.25))
    }
    ctx.setFillColor(color)
    for i in 0..<dotCount {
        let t = CGFloat(i) / CGFloat(dotCount - 1)
        let deg = dotStartDeg + t * (dotEndDeg - dotStartDeg)
        let rad = deg2rad(deg)
        let x = cxLeft + r3 * cos(rad)
        let y = cy + r3 * sin(rad)
        ctx.fillEllipse(in: CGRect(x: x - dotRadius, y: y - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
    }
    ctx.restoreGState()
}

func drawWaves(in ctx: CGContext, color: CGColor, shadow: Bool = false) {
    ctx.saveGState()
    if shadow {
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(gray: 0, alpha: 0.25))
    }
    ctx.setStrokeColor(color)
    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    for r in [r1, r2, r3] {
        ctx.addArc(center: CGPoint(x: cxRight, y: cy), radius: r, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
        ctx.strokePath()
    }
    ctx.restoreGState()
}

func renderPNG(width: Int, height: Int, to url: URL, draw: (CGContext) -> Void) throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext")
    }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    let scaleX = CGFloat(width) / 1024.0
    let scaleY = CGFloat(height) / 1024.0
    ctx.scaleBy(x: scaleX, y: scaleY)
    draw(ctx)
    guard let cgImg = ctx.makeImage() else { fatalError("makeImage failed") }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    guard let data = rep.representation(using: .png, properties: [:]) else { fatalError("PNG failed") }
    try data.write(to: url)
}

let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

try renderPNG(width: 1024, height: 1024, to: assetsDir.appendingPathComponent("01-SpeakerDial.png")) { ctx in
    drawDialAndSpeaker(in: ctx, color: white)
}
try renderPNG(width: 1024, height: 1024, to: assetsDir.appendingPathComponent("02-ChannelDots.png")) { ctx in
    drawDots(in: ctx, color: white)
}
try renderPNG(width: 1024, height: 1024, to: assetsDir.appendingPathComponent("03-SoundWaves.png")) { ctx in
    drawWaves(in: ctx, color: white)
}
try renderPNG(width: 1024, height: 1024, to: assetsDir.appendingPathComponent("MARC-Foreground.png")) { ctx in
    drawDialAndSpeaker(in: ctx, color: white)
    drawDots(in: ctx, color: white)
    drawWaves(in: ctx, color: white)
}

let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
func drawMenuBarMark(in ctx: CGContext, muted: Bool) {
    ctx.translateBy(x: 512, y: 512)
    ctx.scaleBy(x: 1.56, y: 1.56)
    ctx.translateBy(x: -512, y: -512)
    if muted {
        ctx.setAlpha(0.45)
    }
    drawDialAndSpeaker(in: ctx, color: black)
    drawDots(in: ctx, color: black)
    if !muted {
        drawWaves(in: ctx, color: black)
    } else {
        ctx.setAlpha(1.0)
        ctx.setStrokeColor(black)
        ctx.setLineWidth(44)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 240, y: 240))
        ctx.addLine(to: CGPoint(x: 784, y: 784))
        ctx.strokePath()
    }
}

try renderPNG(width: 18, height: 18, to: assetsDir.appendingPathComponent("MARC-MenuBar.png")) { ctx in
    drawMenuBarMark(in: ctx, muted: false)
}
try renderPNG(width: 36, height: 36, to: assetsDir.appendingPathComponent("MARC-MenuBar@2x.png")) { ctx in
    drawMenuBarMark(in: ctx, muted: false)
}
try renderPNG(width: 18, height: 18, to: assetsDir.appendingPathComponent("MARC-MenuBar-Muted.png")) { ctx in
    drawMenuBarMark(in: ctx, muted: true)
}
try renderPNG(width: 36, height: 36, to: assetsDir.appendingPathComponent("MARC-MenuBar-Muted@2x.png")) { ctx in
    drawMenuBarMark(in: ctx, muted: true)
}

// MARK: - 3. Render Complete macOS Squircle AppIcon (Apple Style)
func drawFullMacIcon(in ctx: CGContext) {
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 185.0
    let squircle = CGPath(roundedRect: tileRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 32, color: CGColor(gray: 0, alpha: 0.34))
    ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.25, blue: 0.65, alpha: 1))
    ctx.addPath(squircle)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let colors = [
        CGColor(srgbRed: 0.11, green: 0.60, blue: 0.98, alpha: 1.0),
        CGColor(srgbRed: 0.08, green: 0.36, blue: 0.88, alpha: 1.0),
        CGColor(srgbRed: 0.14, green: 0.18, blue: 0.62, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    }

    let glowColors = [
        CGColor(srgbRed: 0.55, green: 0.86, blue: 1.0, alpha: 0.26),
        CGColor(srgbRed: 0.10, green: 0.40, blue: 0.95, alpha: 0.0)
    ] as CFArray
    if let radGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            radGrad,
            startCenter: CGPoint(x: 512, y: 550),
            startRadius: 0,
            endCenter: CGPoint(x: 512, y: 512),
            endRadius: 430,
            options: [.drawsBeforeStartLocation]
        )
    }

    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28))
    ctx.setLineWidth(6)
    ctx.addPath(squircle)
    ctx.strokePath()

    let waveTint = CGColor(srgbRed: 0.90, green: 0.97, blue: 1.0, alpha: 0.96)
    drawDialAndSpeaker(in: ctx, color: white, shadow: true)
    drawDots(in: ctx, color: white, shadow: true)
    drawWaves(in: ctx, color: waveTint, shadow: true)

    ctx.restoreGState()
}

try renderPNG(width: 1024, height: 1024, to: rootDir.appendingPathComponent("Resources/AppIcon.png")) { ctx in
    drawFullMacIcon(in: ctx)
}

// MARK: - 4. Create AppIcon.iconset
let iconsetDir = rootDir.appendingPathComponent("Resources/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetDir)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let iconSizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (fname, px) in iconSizes {
    try renderPNG(width: px, height: px, to: iconsetDir.appendingPathComponent(fname)) { ctx in
        drawFullMacIcon(in: ctx)
    }
}

// MARK: - 5. Write AppIcon.icns directly from PNG chunks (macOS PNG-based icns)
let icnsEntries: [(String, String)] = [
    ("icp4", "icon_16x16.png"),
    ("ic11", "icon_16x16@2x.png"),
    ("icp5", "icon_32x32.png"),
    ("ic12", "icon_32x32@2x.png"),
    ("ic07", "icon_128x128.png"),
    ("ic13", "icon_128x128@2x.png"),
    ("ic08", "icon_256x256.png"),
    ("ic14", "icon_256x256@2x.png"),
    ("ic09", "icon_512x512.png"),
    ("ic10", "icon_512x512@2x.png")
]

var bodyData = Data()
for (ostype, fname) in icnsEntries {
    let pngData = try Data(contentsOf: iconsetDir.appendingPathComponent(fname))
    bodyData.append(contentsOf: ostype.utf8.prefix(4))
    var chunkLen = UInt32(8 + pngData.count).bigEndian
    bodyData.append(Data(bytes: &chunkLen, count: 4))
    bodyData.append(pngData)
}

var icnsData = Data("icns".utf8)
var totalLen = UInt32(8 + bodyData.count).bigEndian
icnsData.append(Data(bytes: &totalLen, count: 4))
icnsData.append(bodyData)
try icnsData.write(to: rootDir.appendingPathComponent("Resources/AppIcon.icns"))

print("Generated concentric SVG/PNG assets, AppIcon.iconset, and AppIcon.icns")
