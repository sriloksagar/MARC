#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics
import CoreText

let rootDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assetsDir = rootDir.appendingPathComponent("assets/Resources/IconAssets")
try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

// Remove old speaker-dial layers so IconAssets reflects pure MARC typography everywhere
for stale in [
    "01-SpeakerDial.png", "01-SpeakerDial.svg",
    "02-ChannelDots.png", "02-ChannelDots.svg",
    "03-SoundWaves.png", "03-SoundWaves.svg"
] {
    try? FileManager.default.removeItem(at: assetsDir.appendingPathComponent(stale))
}

let fontURL = rootDir.appendingPathComponent("assets/Resources/Fonts/Montserrat-BoldItalic.ttf")
guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(fontURL as CFURL) as? [CTFontDescriptor],
      let firstDescriptor = descriptors.first else {
    fatalError("Failed to load Montserrat-BoldItalic.ttf at \(fontURL.path)")
}
let baseFont = CTFontCreateWithFontDescriptor(firstDescriptor, 240.0, nil)

/// Extracts exact vector outline CGPath for "MARC" from Montserrat-BoldItalic.ttf,
/// normalized and visually centered inside a target box.
func makeMARCTypographyPath(in targetRect: CGRect) -> CGPath {
    let attrString = NSAttributedString(
        string: "MARC",
        attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): baseFont
        ]
    )
    let line = CTLineCreateWithAttributedString(attrString)
    let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []

    let rawPath = CGMutablePath()
    for run in runs {
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        let glyphCount = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
        var positions = [CGPoint](repeating: .zero, count: glyphCount)
        CTRunGetGlyphs(run, CFRangeMake(0, glyphCount), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, glyphCount), &positions)

        for i in 0..<glyphCount {
            if let glyphPath = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                let translation = CGAffineTransform(translationX: positions[i].x, y: positions[i].y)
                rawPath.addPath(glyphPath, transform: translation)
            }
        }
    }

    let bbox = rawPath.boundingBoxOfPath
    let scale = min(targetRect.width / max(bbox.width, 1), targetRect.height / max(bbox.height, 1))
    let scaledW = bbox.width * scale
    let scaledH = bbox.height * scale
    let tx = targetRect.midX - scaledW / 2.0 - bbox.minX * scale
    let ty = targetRect.midY - scaledH / 2.0 - bbox.minY * scale

    var transform = CGAffineTransform(translationX: tx, y: ty).scaledBy(x: scale, y: scale)
    return rawPath.copy(using: &transform) ?? rawPath
}

/// Converts a CGPath (CoreGraphics bottom-left origin) into an SVG path string (top-left origin).
func svgPathData(from cgPath: CGPath, canvasHeight: CGFloat) -> String {
    var d = ""
    cgPath.applyWithBlock { elemPtr in
        let elem = elemPtr.pointee
        let pts = elem.points
        func y(_ val: CGFloat) -> CGFloat { canvasHeight - val }

        switch elem.type {
        case .moveToPoint:
            d += String(format: "M %.2f %.2f ", pts[0].x, y(pts[0].y))
        case .addLineToPoint:
            d += String(format: "L %.2f %.2f ", pts[0].x, y(pts[0].y))
        case .addQuadCurveToPoint:
            d += String(format: "Q %.2f %.2f %.2f %.2f ", pts[0].x, y(pts[0].y), pts[1].x, y(pts[1].y))
        case .addCurveToPoint:
            d += String(
                format: "C %.2f %.2f %.2f %.2f %.2f %.2f ",
                pts[0].x, y(pts[0].y), pts[1].x, y(pts[1].y), pts[2].x, y(pts[2].y)
            )
        case .closeSubpath:
            d += "Z "
        @unknown default:
            break
        }
    }
    return d.trimmingCharacters(in: .whitespaces)
}

func renderPNG(
    width: Int,
    height: Int,
    logicalWidth: CGFloat = 1024.0,
    logicalHeight: CGFloat = 1024.0,
    to url: URL,
    draw: (CGContext) -> Void
) throws {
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
    ctx.scaleBy(x: CGFloat(width) / logicalWidth, y: CGFloat(height) / logicalHeight)
    draw(ctx)
    guard let cgImg = ctx.makeImage() else { fatalError("makeImage failed") }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    guard let data = rep.representation(using: .png, properties: [:]) else { fatalError("PNG failed") }
    try data.write(to: url)
}

let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

// MARK: - 1. Foreground Typography Layer (SVG + PNG for Apple Icon Composer)

let iconWordmarkPath = makeMARCTypographyPath(in: CGRect(x: 186, y: 200, width: 652, height: 624))
let svgD = svgPathData(from: iconWordmarkPath, canvasHeight: 1024.0)
let foregroundSVG = """
<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <title>MARC Typography Logo (Montserrat Bold Italic)</title>
  <path d="\(svgD)" fill="#FFFFFF"/>
</svg>
"""
try foregroundSVG.write(to: assetsDir.appendingPathComponent("MARC-Foreground.svg"), atomically: true, encoding: .utf8)

try renderPNG(width: 1024, height: 1024, to: assetsDir.appendingPathComponent("MARC-Foreground.png")) { ctx in
    ctx.setFillColor(white)
    ctx.addPath(iconWordmarkPath)
    ctx.fillPath()
}

// MARK: - 2. Menu Bar Template Wordmarks (Montserrat Bold Italic)

let menuLogicalW: CGFloat = 46.0
let menuLogicalH: CGFloat = 18.0
let menuBarPath = makeMARCTypographyPath(in: CGRect(x: 2.0, y: 3.0, width: 42.0, height: 12.0))

func drawMenuBarTypography(in ctx: CGContext, muted: Bool) {
    if muted {
        ctx.setAlpha(0.42)
    }
    ctx.setFillColor(black)
    ctx.addPath(menuBarPath)
    ctx.fillPath()
}

try renderPNG(width: 46, height: 18, logicalWidth: menuLogicalW, logicalHeight: menuLogicalH, to: assetsDir.appendingPathComponent("MARC-MenuBar.png")) { ctx in
    drawMenuBarTypography(in: ctx, muted: false)
}
try renderPNG(width: 92, height: 36, logicalWidth: menuLogicalW, logicalHeight: menuLogicalH, to: assetsDir.appendingPathComponent("MARC-MenuBar@2x.png")) { ctx in
    drawMenuBarTypography(in: ctx, muted: false)
}
try renderPNG(width: 46, height: 18, logicalWidth: menuLogicalW, logicalHeight: menuLogicalH, to: assetsDir.appendingPathComponent("MARC-MenuBar-Muted.png")) { ctx in
    drawMenuBarTypography(in: ctx, muted: true)
}
try renderPNG(width: 92, height: 36, logicalWidth: menuLogicalW, logicalHeight: menuLogicalH, to: assetsDir.appendingPathComponent("MARC-MenuBar-Muted@2x.png")) { ctx in
    drawMenuBarTypography(in: ctx, muted: true)
}

// MARK: - 3. Render Complete macOS Squircle AppIcon (Montserrat Bold Italic Typography)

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

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: CGColor(gray: 0, alpha: 0.28))
    ctx.setFillColor(white)
    ctx.addPath(iconWordmarkPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.restoreGState()
}

try renderPNG(width: 1024, height: 1024, to: rootDir.appendingPathComponent("assets/Resources/AppIcon.png")) { ctx in
    drawFullMacIcon(in: ctx)
}

// MARK: - 4. Create AppIcon.iconset

let iconsetDir = rootDir.appendingPathComponent("assets/Resources/AppIcon.iconset")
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

// MARK: - 5. Write AppIcon.icns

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
try icnsData.write(to: rootDir.appendingPathComponent("assets/Resources/AppIcon.icns"))

print("Generated Montserrat-BoldItalic MARC typography assets, AppIcon.iconset, and AppIcon.icns")
