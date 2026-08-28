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

let phone = CGRect(x: 362, y: 222, width: 300, height: 580)
let phoneRadius: CGFloat = 54

let screen = CGRect(x: 382, y: 242, width: 260, height: 540)
let screenRadius: CGFloat = 38

let cameraCentre = CGPoint(x: 512, y: 284)
let cameraRadius: CGFloat = 14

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

func drawIcon(into ctx: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / designSize

    // Flip to y-down so the numbers above read like the drawing they came
    // from, then scale the design space into the requested pixel size.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    // Map the design space into the 824 content box.
    let contentScale = (designSize - squircleInset * 2) / designSize
    ctx.translateBy(x: squircleInset, y: squircleInset)
    ctx.scaleBy(x: contentScale, y: contentScale)

    let ground = rounded(CGRect(x: 0, y: 0, width: designSize, height: designSize), squircleRadius)

    // No drop shadow under the ground. It belongs with the inset grid above --
    // a shadow on a full-bleed squircle has no margin to fall into and only
    // darkens the icon's own corners.
    fillLinear(
        ctx, path: ground,
        from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: designSize),
        [(rgb(0xF6FAFF), 0), (rgb(0xC9E1FA), 1)]
    )

    // Contact shadow: a radial gradient squashed into an ellipse. Cheaper and
    // steadier at 16px than a real blur. Wide and soft on purpose -- a tighter
    // one was tried and reads as a hard smudge rather than a cast shadow.
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 836)
    ctx.scaleBy(x: 1, y: 52.0 / 235.0)
    ctx.drawRadialGradient(
        gradient([(rgb(0x0A1A2E, 0.30), 0), (rgb(0x0A1A2E, 0), 1)]),
        startCenter: .zero, startRadius: 0,
        endCenter: .zero, endRadius: 235,
        options: []
    )
    ctx.restoreGState()

    // Phone body.
    let body = rounded(phone, phoneRadius)
    fillLinear(
        ctx, path: body,
        from: CGPoint(x: phone.minX, y: phone.minY),
        to: CGPoint(x: phone.minX + 90, y: phone.maxY),
        [(rgb(0x525963), 0), (rgb(0x282C33), 1)]
    )

    // Screen, dark and empty. A grid of thumbnails was tried here and lost:
    // it read as content at 128 and as a mid-blue wash at 16, which cost the
    // dark slab silhouette that makes the icon legible in the Finder sidebar.
    let glass = rounded(screen, screenRadius)
    fillLinear(
        ctx, path: glass,
        from: CGPoint(x: 0, y: screen.minY), to: CGPoint(x: 0, y: screen.maxY),
        [(rgb(0x1C222B), 0), (rgb(0x0B0E13), 1)]
    )

    ctx.setFillColor(rgb(0x2E343D))
    ctx.fillEllipse(in: CGRect(
        x: cameraCentre.x - cameraRadius, y: cameraCentre.y - cameraRadius,
        width: cameraRadius * 2, height: cameraRadius * 2
    ))

    // Sheen across the glass.
    fillLinear(
        ctx, path: glass,
        from: CGPoint(x: screen.minX, y: screen.minY),
        to: CGPoint(x: screen.minX + screen.width * 0.7, y: screen.maxY),
        [(rgb(0xFFFFFF, 0.20), 0), (rgb(0xFFFFFF, 0.03), 0.5), (rgb(0xFFFFFF, 0), 1)]
    )

    // Rim light along the edge of the body.
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.22))
    ctx.setLineWidth(3)
    ctx.addPath(rounded(phone.insetBy(dx: 1.5, dy: 1.5), phoneRadius - 1.5))
    ctx.strokePath()
}

// MARK: - Output

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func render(pixels: Int, to url: URL) throws {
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
    drawIcon(into: ctx, pixels: pixels)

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
