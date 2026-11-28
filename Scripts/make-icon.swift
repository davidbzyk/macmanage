#!/usr/bin/env swift
// Draws the app icon: a sunburst (the app's radial visualization) on the macOS icon template.
// Its hues are a fixed copy of ColorPalette.default's categories as of the icon's design; the
// icon is artwork and deliberately doesn't change when the in-app palette does.
//
//   swift Scripts/make-icon.swift <out.png> [dark|light|burst]
//
// Writes one 1024x1024 PNG. Scripts/make-iconset.sh turns it into App/Assets.xcassets.
import AppKit

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: make-icon.swift <out.png> [dark|light|burst]\n".data(using: .utf8)!)
    exit(2)
}
let outPath = args[1]
let style = args.count >= 3 ? args[2] : "dark"
guard ["dark", "light", "burst"].contains(style) else {
    FileHandle.standardError.write("unknown style: \(style) (use dark, light or burst)\n".data(using: .utf8)!)
    exit(2)
}

let size: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Apple's macOS template: an 824 pt body centred in the 1024 canvas, corner radius ~185.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

func hsb(_ h: CGFloat, _ s: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    NSColor(calibratedHue: h, saturation: s, brightness: b, alpha: a).cgColor
}

let light = style == "light"

// Body with the template's soft drop shadow.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
ctx.addPath(bodyPath)
ctx.setFillColor(light ? hsb(0.60, 0.04, 0.98) : hsb(0.62, 0.45, 0.16))
ctx.fillPath()
ctx.restoreGState()

// A top-to-bottom gradient inside the body.
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
let top = light ? hsb(0.60, 0.02, 1.0) : hsb(0.62, 0.40, 0.26)
let bottom = light ? hsb(0.60, 0.08, 0.90) : hsb(0.64, 0.55, 0.10)
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [top, bottom] as CFArray,
                          locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.restoreGState()

// The sunburst: a hub, then two rings of wedges, as the app draws a folder and its children.
let centre = CGPoint(x: 512, y: 512)
let hues: [CGFloat] = [0.62, 0.78, 0.35, 0.50, 0.08, 0.97]   // documents, movies, music, images, apps, code
let gap: CGFloat = 0.022                                         // radians between wedges

func wedge(from a0: CGFloat, to a1: CGFloat, inner: CGFloat, outer: CGFloat, offset: CGFloat = 0) -> CGPath {
    let mid = (a0 + a1) / 2
    let c = CGPoint(x: centre.x + cos(mid) * offset, y: centre.y + sin(mid) * offset)
    let p = CGMutablePath()
    p.addArc(center: c, radius: outer, startAngle: a0 + gap, endAngle: a1 - gap, clockwise: false)
    p.addArc(center: c, radius: inner, startAngle: a1 - gap * outer / inner, endAngle: a0 + gap * outer / inner,
             clockwise: true)
    p.closeSubpath()
    return p
}

func fill(_ path: CGPath, _ color: CGColor) {
    ctx.addPath(path)
    ctx.setFillColor(color)
    ctx.fillPath()
}

// Inner ring: six folders sized like a real disk (shares sum to 1).
let shares: [CGFloat] = [0.30, 0.22, 0.16, 0.13, 0.11, 0.08]
var angle: CGFloat = .pi / 2
var spans: [(CGFloat, CGFloat)] = []
for share in shares {
    let next = angle - share * 2 * .pi
    spans.append((next, angle))
    angle = next
}

let saturation: CGFloat = light ? 0.70 : 0.65
for (i, span) in spans.enumerated() {
    let pop: CGFloat = (style == "burst" && i == 0) ? 26 : 0
    fill(wedge(from: span.0, to: span.1, inner: 120, outer: 238, offset: pop), hsb(hues[i], saturation, 0.92))
}

// Outer ring: each folder's children, a little lighter, covering part of the parent's arc.
let children: [[CGFloat]] = [[0.45, 0.30, 0.15], [0.55, 0.35], [0.6, 0.25], [0.7], [0.5, 0.3], [0.65]]
for (i, span) in spans.enumerated() {
    let pop: CGFloat = (style == "burst" && i == 0) ? 26 : 0
    var a = span.1
    let width = span.1 - span.0
    for (j, part) in children[i].enumerated() {
        let next = a - part * width
        let outer: CGFloat = 330 - CGFloat(j) * 22
        fill(wedge(from: next, to: a, inner: 248, outer: outer, offset: pop),
             hsb(hues[i], saturation * 0.75, 0.98))
        a = next
    }
}

// Hub: the folder being looked at.
ctx.addEllipse(in: CGRect(x: centre.x - 108, y: centre.y - 108, width: 216, height: 216))
ctx.setFillColor(light ? hsb(0.62, 0.10, 0.80) : hsb(0.62, 0.25, 0.40))
ctx.fillPath()
ctx.addEllipse(in: CGRect(x: centre.x - 56, y: centre.y - 56, width: 112, height: 112))
ctx.setFillColor(light ? hsb(0.60, 0.04, 0.98) : hsb(0.62, 0.45, 0.18))
ctx.fillPath()

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath) (\(style))")
