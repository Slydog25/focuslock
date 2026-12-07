#!/usr/bin/env swift
// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

// Usage: swift tools/make_icon.swift OUT_DIR
// Renders the FocusLock app icon at 1024x1024 and writes OUT_DIR/icon_1024.png

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: swift tools/make_icon.swift OUT_DIR\n".data(using: .utf8)!)
    exit(1)
}
let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let size = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    FileHandle.standardError.write("failed to create bitmap rep\n".data(using: .utf8)!)
    exit(1)
}

guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
    FileHandle.standardError.write("failed to create graphics context\n".data(using: .utf8)!)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx

// AppKit coordinates: origin bottom-left, y up (symbols draw upright).
let cg = ctx.cgContext

// Clear to transparent.
cg.clear(CGRect(x: 0, y: 0, width: size, height: size))

// MARK: - Icon body geometry

let inset: CGFloat = 100
let bodyRect = NSRect(x: inset, y: inset, width: CGFloat(size) - inset * 2, height: CGFloat(size) - inset * 2)
let cornerRadius: CGFloat = 185
let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: cornerRadius, yRadius: cornerRadius)

// MARK: - Drop shadow

NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.set()

// Fill body with a placeholder so the shadow is cast from the body shape.
NSColor.black.setFill()
bodyPath.fill()
NSGraphicsContext.restoreGraphicsState()

// MARK: - Body gradient

NSGraphicsContext.saveGraphicsState()
bodyPath.addClip()

let topLeft = NSColor(srgbRed: 0x3B/255.0, green: 0x2A/255.0, blue: 0x8C/255.0, alpha: 1.0)
let bottomRight = NSColor(srgbRed: 0x0B/255.0, green: 0x0B/255.0, blue: 0x1A/255.0, alpha: 1.0)
let gradient = NSGradient(starting: topLeft, ending: bottomRight)
gradient?.draw(in: bodyPath, angle: -45)

// Radial glow centered slightly above the middle.
let glowCenter = NSPoint(x: bodyRect.midX, y: bodyRect.midY + 40)
let glowRadius: CGFloat = 420
let glowColor = NSColor(srgbRed: 0x6E/255.0, green: 0x56/255.0, blue: 0xF8/255.0, alpha: 0.35)
let clearColor = glowColor.withAlphaComponent(0.0)
if let radial = NSGradient(colorsAndLocations: (glowColor, 0.0), (clearColor, 1.0)) {
    radial.draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: glowRadius, options: [])
}

NSGraphicsContext.restoreGraphicsState()

// MARK: - Inner highlight stroke

NSGraphicsContext.saveGraphicsState()
let highlight = NSBezierPath(roundedRect: bodyRect.insetBy(dx: 0.75, dy: 0.75),
                             xRadius: cornerRadius - 0.75,
                             yRadius: cornerRadius - 0.75)
highlight.lineWidth = 1.5
NSColor.white.withAlphaComponent(0.12).setStroke()
highlight.stroke()
NSGraphicsContext.restoreGraphicsState()

// MARK: - Padlock with a music note (drawn by hand: SF Symbols may not be used in app icons)

let cx = bodyRect.midX
let white = NSColor.white

// Draw the glyph at 86% around the icon centre
NSGraphicsContext.saveGraphicsState()
let glyphScale = NSAffineTransform()
glyphScale.translateX(by: cx, yBy: bodyRect.midY)
glyphScale.scale(by: 0.86)
glyphScale.translateX(by: -cx, yBy: -bodyRect.midY)
glyphScale.concat()

// Shackle: a thick arch whose legs disappear into the lock body
let shackleHalf: CGFloat = 118      // centre of the stroke, from the middle
let shackleBase: CGFloat = 470      // where the legs enter the body
let shackleTop: CGFloat = 640       // where the legs turn into the arc
let shackle = NSBezierPath()
shackle.move(to: NSPoint(x: cx - shackleHalf, y: shackleBase))
shackle.line(to: NSPoint(x: cx - shackleHalf, y: shackleTop))
shackle.appendArc(withCenter: NSPoint(x: cx, y: shackleTop), radius: shackleHalf,
                  startAngle: 180, endAngle: 0, clockwise: true)
shackle.line(to: NSPoint(x: cx + shackleHalf, y: shackleBase))
shackle.lineWidth = 66
shackle.lineCapStyle = .butt
white.setStroke()
shackle.stroke()

// Body
let lockBody = NSRect(x: cx - 190, y: 215, width: 380, height: 300)
let lockBodyPath = NSBezierPath(roundedRect: lockBody, xRadius: 58, yRadius: 58)
white.setFill()
lockBodyPath.fill()

// Eighth note knocked out of the body in the background colour
let noteColor = NSColor(srgbRed: 0x1B/255.0, green: 0x14/255.0, blue: 0x40/255.0, alpha: 1.0)
noteColor.setFill()
let headCenter = NSPoint(x: cx - 22, y: lockBody.minY + 88)
NSGraphicsContext.saveGraphicsState()
let rot = NSAffineTransform()
rot.translateX(by: headCenter.x, yBy: headCenter.y)
rot.rotate(byDegrees: 22)
rot.concat()
NSBezierPath(ovalIn: NSRect(x: -40, y: -29, width: 80, height: 58)).fill()
NSGraphicsContext.restoreGraphicsState()
let stemX = headCenter.x + 23
let stemTop = lockBody.minY + 240
NSBezierPath(rect: NSRect(x: stemX, y: headCenter.y + 6, width: 17, height: stemTop - headCenter.y - 6)).fill()
let flag = NSBezierPath()
flag.move(to: NSPoint(x: stemX + 17, y: stemTop))
flag.curve(to: NSPoint(x: stemX + 74, y: stemTop - 98),
           controlPoint1: NSPoint(x: stemX + 30, y: stemTop - 40),
           controlPoint2: NSPoint(x: stemX + 86, y: stemTop - 48))
flag.curve(to: NSPoint(x: stemX + 17, y: stemTop - 56),
           controlPoint1: NSPoint(x: stemX + 62, y: stemTop - 70),
           controlPoint2: NSPoint(x: stemX + 40, y: stemTop - 58))
flag.close()
flag.fill()
NSGraphicsContext.restoreGraphicsState()

// MARK: - Save

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write("failed to encode PNG\n".data(using: .utf8)!)
    exit(1)
}

let outURL = outDir.appendingPathComponent("icon_1024.png")
do {
    try png.write(to: outURL)
    print("wrote \(outURL.path)")
} catch {
    FileHandle.standardError.write("failed to write \(outURL.path): \(error)\n".data(using: .utf8)!)
    exit(1)
}
