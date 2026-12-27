#!/usr/bin/env swift
//
// Draws MacMTPApp/Assets.xcassets/AppIcon.appiconset from the vector
// description below and writes every PNG size macOS asks for.
//
// The icon is source, not a binary drop. Committing only the PNGs would mean
// that nudging the screen inset two points, or trying a lighter blue, requires
// whoever comes next to own a design tool and to reverse-engineer the geometry
// out of a 1024px bitmap. This file is the geometry.
//
// The subject is a phone seen head-on, in the manner of the macOS utility
// icons that depict their object rather than a symbol for it. It is
// deliberately not an iPhone -- even bezels and a centred hole-punch camera,
// no notch -- because the app talks to Android devices, and equally not any
// one manufacturer's silhouette, because it talks to all of them.
//
// Every size is drawn natively rather than downsampled from 1024. A 16pt icon
// scaled down from the big one turns the body into a grey smear; drawn at 16
// its edges still land on whole pixels.
//
// Run after changing anything here:
//
//   swift Scripts/render-app-icon.swift
//
// It is not wired into the build. The icon changes about once a year, and a
// per-build render would cost every clean build a second for nothing.

import AppKit
import Foundation

// MARK: - Geometry
//
// Everything is drawn in a 1024x1024 design space. Numbers below are
// design-space, so they read the same whichever output size is rendered.
//
// The squircle fills the canvas rather than sitting inside the 824x824 box the
// macOS grid would put it in. That is a deliberate departure: the inset version
// was built and compared side by side, and this one was chosen. The cost is
// that the icon reads slightly larger than its neighbours in the Dock. Set
// squircleInset to 100 and restore the ground's drop shadow to go back.

let designSize: CGFloat = 1024
let squircleInset: CGFloat = 0            // 100 would give the 824 macOS grid
let squircleRadius: CGFloat = 229         // 0.2237 * 1024, Apple's corner ratio

// MARK: - Colour helpers

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(
        colorsSpace: space,
        colors: stops.map { $0.0 } as CFArray,
        locations: stops.map { $0.1 }
    )!
}

func fillLinear(_ ctx: CGContext, path: CGPath, from: CGPoint, to: CGPoint, _ stops: [(CGColor, CGFloat)]) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    // Both extension options matter. A gradient axis that is not exactly the
    // height of the shape it fills leaves everything past its end perpendicular
    // unpainted, which on the phone body showed up as a diagonal wedge of bare
    // background across one corner.
    ctx.drawLinearGradient(
        gradient(stops), start: from, end: to,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// MARK: - The drawing

/// Shared Android phone hardware rendering used by both the app icon (inside
/// its squircle) and the standalone Desktop volume icon (`.VolumeIcon.icns`).
func drawPhoneHardware(into ctx: CGContext, bodyRect: CGRect, bodyRadius: CGFloat) {
    let scale = bodyRect.width / 492.0

    // Side hardware buttons (power + volume rocker) on the right edge.
    let btnWidth = 12 * scale
    let btnOverlap = 4 * scale
    let btnRadius = 5 * scale
    let powerBtn = rounded(
        CGRect(
            x: bodyRect.maxX - btnOverlap,
            y: bodyRect.minY + 212 * scale,
            width: btnWidth,
            height: 74 * scale
        ),
        btnRadius
    )
    let volBtn = rounded(
        CGRect(
            x: bodyRect.maxX - btnOverlap,
            y: bodyRect.minY + 316 * scale,
            width: btnWidth,
            height: 138 * scale
        ),
        btnRadius
    )
    for btn in [powerBtn, volBtn] {
        fillLinear(
            ctx, path: btn,
            from: CGPoint(x: bodyRect.maxX, y: bodyRect.minY + 204 * scale),
            to: CGPoint(x: bodyRect.maxX, y: bodyRect.minY + 464 * scale),
            [(rgb(0x5E6774), 0), (rgb(0x3D444F), 0.5), (rgb(0x4E5764), 1)]
        )
        ctx.setStrokeColor(rgb(0x0E1218, 0.55))
        ctx.setLineWidth(max(1.5, 2 * scale))
        ctx.addPath(btn)
        ctx.strokePath()
    }

    // Outer metallic chassis (dark space-gray titanium — no bright silver halo
    // on dark Finder backgrounds, while still separating cleanly on light ones).
    let outerBody = rounded(bodyRect, bodyRadius)
    fillLinear(
        ctx, path: outerBody,
        from: CGPoint(x: bodyRect.minX, y: bodyRect.minY),
        to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY),
        [
            (rgb(0x636D7A), 0.0),
            (rgb(0x454D59), 0.35),
            (rgb(0x313741), 0.72),
            (rgb(0x4D5663), 1.0),
        ]
    )

    // Subtle outer keyline so the edge stays crisp on light wallpapers without
    // adding visual bulk.
    let keylineWidth = 1.5 * scale
    ctx.setStrokeColor(rgb(0x0D1117, 0.35))
    ctx.setLineWidth(keylineWidth)
    ctx.addPath(rounded(bodyRect.insetBy(dx: keylineWidth / 2, dy: keylineWidth / 2), bodyRadius - keylineWidth / 2))
    ctx.strokePath()

    // Whisper-soft inner bevel highlight.
    let rimInset = 2.5 * scale
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.14))
    ctx.setLineWidth(1.5 * scale)
    ctx.addPath(rounded(bodyRect.insetBy(dx: rimInset, dy: rimInset), bodyRadius - rimInset))
    ctx.strokePath()

    // Slim dark glass bezel inset inside the metallic rail (total border ~15pt
    // in 1024 space, matching a modern edge-to-edge phone).
    let bezelInset = 6 * scale
    let bezelRect = bodyRect.insetBy(dx: bezelInset, dy: bezelInset)
    let bezelRadius = max(4, bodyRadius - 5 * scale)
    let bezelPath = rounded(bezelRect, bezelRadius)
    fillLinear(
        ctx, path: bezelPath,
        from: CGPoint(x: bezelRect.minX, y: bezelRect.minY),
        to: CGPoint(x: bezelRect.maxX, y: bezelRect.maxY),
        [(rgb(0x1E242D), 0), (rgb(0x0E1218), 1)]
    )

    // Display surface with a quiet, low-saturation slate-blue wallpaper.
    let displayInset = 9 * scale
    let displayRect = bezelRect.insetBy(dx: displayInset, dy: displayInset)
    let displayRadius = max(2, bezelRadius - 8 * scale)
    let displayPath = rounded(displayRect, displayRadius)

    ctx.saveGState()
    ctx.addPath(displayPath)
    ctx.clip()

    ctx.drawLinearGradient(
        gradient([
            (rgb(0x1E2A3B), 0.0),
            (rgb(0x273A54), 0.45),
            (rgb(0x21354B), 0.78),
            (rgb(0x172231), 1.0),
        ]),
        start: CGPoint(x: displayRect.minX, y: displayRect.minY),
        end: CGPoint(x: displayRect.maxX, y: displayRect.maxY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Quiet upper-right mist-blue bloom.
    ctx.drawRadialGradient(
        gradient([(rgb(0x8BB2DB, 0.34), 0), (rgb(0x527BA6, 0.14), 0.55), (rgb(0x527BA6, 0), 1)]),
        startCenter: CGPoint(x: displayRect.maxX - 40 * scale, y: displayRect.minY + 210 * scale),
        startRadius: 0,
        endCenter: CGPoint(x: displayRect.maxX - 60 * scale, y: displayRect.minY + 240 * scale),
        endRadius: 340 * scale,
        options: []
    )

    // Subtle tonal waves (low-contrast slate blues for depth without shouting).
    let wave1 = CGMutablePath()
    wave1.move(to: CGPoint(x: displayRect.minX - 20 * scale, y: displayRect.minY + 470 * scale))
    wave1.addCurve(
        to: CGPoint(x: displayRect.maxX + 20 * scale, y: displayRect.minY + 340 * scale),
        control1: CGPoint(x: displayRect.minX + 140 * scale, y: displayRect.minY + 350 * scale),
        control2: CGPoint(x: displayRect.maxX - 130 * scale, y: displayRect.minY + 470 * scale)
    )
    wave1.addLine(to: CGPoint(x: displayRect.maxX + 20 * scale, y: displayRect.maxY + 20 * scale))
    wave1.addLine(to: CGPoint(x: displayRect.minX - 20 * scale, y: displayRect.maxY + 20 * scale))
    wave1.closeSubpath()
    fillLinear(
        ctx, path: wave1,
        from: CGPoint(x: displayRect.minX, y: displayRect.minY + 340 * scale),
        to: CGPoint(x: displayRect.maxX, y: displayRect.maxY),
        [(rgb(0x4A6D8C, 0.42), 0), (rgb(0x283E58, 0.58), 0.55), (rgb(0x182536, 0.78), 1)]
    )

    let wave2 = CGMutablePath()
    wave2.move(to: CGPoint(x: displayRect.minX - 20 * scale, y: displayRect.minY + 620 * scale))
    wave2.addCurve(
        to: CGPoint(x: displayRect.maxX + 20 * scale, y: displayRect.minY + 540 * scale),
        control1: CGPoint(x: displayRect.minX + 160 * scale, y: displayRect.minY + 510 * scale),
        control2: CGPoint(x: displayRect.maxX - 120 * scale, y: displayRect.minY + 670 * scale)
    )
    wave2.addLine(to: CGPoint(x: displayRect.maxX + 20 * scale, y: displayRect.maxY + 20 * scale))
    wave2.addLine(to: CGPoint(x: displayRect.minX - 20 * scale, y: displayRect.maxY + 20 * scale))
    wave2.closeSubpath()
    fillLinear(
        ctx, path: wave2,
        from: CGPoint(x: displayRect.minX, y: displayRect.minY + 530 * scale),
        to: CGPoint(x: displayRect.maxX, y: displayRect.maxY),
        [(rgb(0x7093B5, 0.32), 0), (rgb(0x365270, 0.44), 0.5), (rgb(0x1A293C, 0.72), 1)]
    )

    // Soft cool glow at bottom-left for subtle glass depth.
    ctx.drawRadialGradient(
        gradient([(rgb(0x8FB4D4, 0.24), 0), (rgb(0x527BA6, 0), 1)]),
        startCenter: CGPoint(x: displayRect.minX + 90 * scale, y: displayRect.maxY - 120 * scale),
        startRadius: 0,
        endCenter: CGPoint(x: displayRect.minX + 90 * scale, y: displayRect.maxY - 120 * scale),
        endRadius: 240 * scale,
        options: []
    )

    // Diagonal glass reflection sheen.
    let sheen = CGMutablePath()
    sheen.move(to: CGPoint(x: displayRect.minX, y: displayRect.minY))
    sheen.addLine(to: CGPoint(x: displayRect.maxX, y: displayRect.minY))
    sheen.addLine(to: CGPoint(x: displayRect.minX + displayRect.width * 0.42, y: displayRect.maxY))
    sheen.addLine(to: CGPoint(x: displayRect.minX, y: displayRect.maxY))
    sheen.closeSubpath()
    fillLinear(
        ctx, path: sheen,
        from: CGPoint(x: displayRect.minX, y: displayRect.minY),
        to: CGPoint(x: displayRect.maxX * 0.75, y: displayRect.maxY * 0.75),
        [(rgb(0xFFFFFF, 0.16), 0), (rgb(0xFFFFFF, 0.04), 0.55), (rgb(0xFFFFFF, 0), 1)]
    )

    ctx.restoreGState()

    // Crisp inner display rim.
    ctx.setStrokeColor(rgb(0x000000, 0.35))
    ctx.setLineWidth(2.5 * scale)
    ctx.addPath(displayPath)
    ctx.strokePath()

    // Centered punch-hole camera with subtle lens ring.
    let camCenter = CGPoint(x: displayRect.midX, y: displayRect.minY + 32 * scale)
    let camOuter = 14 * scale
    ctx.setFillColor(rgb(0x0D1117))
    ctx.fillEllipse(in: CGRect(
        x: camCenter.x - camOuter, y: camCenter.y - camOuter,
        width: camOuter * 2, height: camOuter * 2
    ))
    let lensR = 6.5 * scale
    ctx.setFillColor(rgb(0x28436B, 0.85))
    ctx.fillEllipse(in: CGRect(
        x: camCenter.x - lensR, y: camCenter.y - lensR,
        width: lensR * 2, height: lensR * 2
    ))
    ctx.setFillColor(rgb(0xA8D8FF, 0.75))
    ctx.fillEllipse(in: CGRect(
        x: camCenter.x - 3 * scale, y: camCenter.y - 4 * scale,
        width: 4 * scale, height: 4 * scale
    ))
}

func drawIcon(into ctx: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / designSize

    // Flip to y-down so the numbers above read like the drawing they came
    // from, then scale the design space into the requested pixel size.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    // Map the design space into the content box.
    let contentScale = (designSize - squircleInset * 2) / designSize
    ctx.translateBy(x: squircleInset, y: squircleInset)
    ctx.scaleBy(x: contentScale, y: contentScale)

    let ground = rounded(CGRect(x: 0, y: 0, width: designSize, height: designSize), squircleRadius)

    fillLinear(
        ctx, path: ground,
        from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: designSize),
        [(rgb(0xF6FAFF), 0), (rgb(0xC9E1FA), 1)]
    )

    // Soft contact shadow inside the app-icon squircle.
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 848)
    ctx.scaleBy(x: 1, y: 48.0 / 245.0)
    ctx.drawRadialGradient(
        gradient([(rgb(0x0A1A2E, 0.24), 0), (rgb(0x0A1A2E, 0), 1)]),
        startCenter: .zero, startRadius: 0,
        endCenter: .zero, endRadius: 245,
        options: []
    )
    ctx.restoreGState()

    let appPhone = CGRect(x: 342, y: 196, width: 340, height: 616)
    drawPhoneHardware(into: ctx, bodyRect: appPhone, bodyRadius: 60)
}

/// Standalone phone hardware icon for the mounted volume (`.VolumeIcon.icns`).
/// No app-icon squircle and no baked-in bottom shadow (Finder draws its own).
func drawVolumeIcon(into ctx: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / designSize
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    let bodyRect = CGRect(x: 266, y: 66, width: 492, height: 892)
    drawPhoneHardware(into: ctx, bodyRect: bodyRect, bodyRadius: 86)
}

// MARK: - Output

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func render(pixels: Int, to url: URL, draw: (CGContext, Int) -> Void = drawIcon) throws {
    guard let ctx = CGContext(
        data: nil,
        width: pixels, height: pixels,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw Failure("could not create a \(pixels)px context")
    }

    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    draw(ctx, pixels)

    guard let image = ctx.makeImage() else { throw Failure("could not snapshot \(pixels)px") }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: pixels, height: pixels)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw Failure("could not encode \(pixels)px as PNG")
    }
    try png.write(to: url)
}

// macOS wants five slots, each at 1x and 2x. 32, 256 and 512 are each shared
// by two slots, which is why seven files cover ten entries.
let slots: [(size: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1),
    (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let catalog = root.appendingPathComponent("MacMTPApp/Assets.xcassets")
let iconSet = catalog.appendingPathComponent("AppIcon.appiconset")

try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)

var images: [String] = []
var written: Set<Int> = []

for slot in slots {
    let pixels = slot.size * slot.scale
    let name = "icon_\(pixels).png"
    if written.insert(pixels).inserted {
        try render(pixels: pixels, to: iconSet.appendingPathComponent(name))
        print("wrote \(name)")
    }
    images.append("""
        {
          "filename" : "\(name)",
          "idiom" : "mac",
          "scale" : "\(slot.scale)x",
          "size" : "\(slot.size)x\(slot.size)"
        }
    """)
}

let contents = """
{
  "images" : [
\(images.joined(separator: ",\n"))
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}

"""
try contents.write(
    to: iconSet.appendingPathComponent("Contents.json"),
    atomically: true, encoding: .utf8
)

try """
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}

""".write(to: catalog.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

print("wrote Contents.json")

// Also render the standalone phone volume icon bundled in MacMTPFSKit.
let volumeIconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("MacMTPVolumeIcon-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: volumeIconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: volumeIconset) }

for slot in slots {
    let pixels = slot.size * slot.scale
    let suffix = slot.scale == 2 ? "@2x" : ""
    let filename = "icon_\(slot.size)x\(slot.size)\(suffix).png"
    try render(
        pixels: pixels,
        to: volumeIconset.appendingPathComponent(filename),
        draw: drawVolumeIcon
    )
}

let volumeICNS = root.appendingPathComponent("MacMTPFSKit/VolumeIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", volumeICNS.path, volumeIconset.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    throw Failure("iconutil failed with status \(iconutil.terminationStatus)")
}
print("wrote MacMTPFSKit/VolumeIcon.icns")
