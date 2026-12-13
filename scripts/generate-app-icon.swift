#!/usr/bin/env swift
// POTags v2 原生苹果 App Icon 生成器（方案 3 · Grid-Tag Matrix / 网格标签阵）
// 遵循 Apple macOS HIG：1024x1024 画布内主体 Squircle 精确占 824x824（与系统第一方图标等大），
// Display P3 广色域 + Liquid Glass 液态玻璃微高光 + 暗色零外发光。
// 用法：swift code/scripts/generate-app-icon.swift <输出目录>

import AppKit
import CoreGraphics
import Foundation

func squirclePath(in rect: CGRect, n: CGFloat = 4.8) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX, cy = rect.midY
    let a = rect.width / 2.0, b = rect.height / 2.0
    let steps = 256
    for i in 0...steps {
        let t = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let x = cx + a * (cos(t) >= 0 ? 1 : -1) * pow(abs(cos(t)), 2.0 / n)
        let y = cy + b * (sin(t) >= 0 ? 1 : -1) * pow(abs(sin(t)), 2.0 / n)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func p3(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, components: [r, g, b, a])!
}

func linearGrad(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], _ s: CGPoint, _ e: CGPoint) {
    let cs = CGColorSpace(name: CGColorSpace.displayP3)!
    guard let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs) else { return }
    ctx.drawLinearGradient(g, start: s, end: e, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func radialGrad(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], _ c: CGPoint, _ r0: CGFloat, _ r1: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.displayP3)!
    guard let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs) else { return }
    ctx.drawRadialGradient(g, startCenter: c, startRadius: r0, endCenter: c, endRadius: r1, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func fillModernGlass(_ ctx: CGContext, path: CGPath, bounds: CGRect, top: CGColor, bot: CGColor, rimTop: CGColor, rimBot: CGColor, lineW: CGFloat) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    linearGrad(ctx, [top, bot], [0, 1], CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.minY))
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(lineW)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    linearGrad(ctx, [rimTop, rimBot], [0, 1], CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.minY))
    ctx.restoreGState()
}

func drawGridTagIcon(_ ctx: CGContext, canvasSize: CGFloat, dark: Bool) {
    // Apple HIG standard macOS icon grid: 824 / 1024 = 0.8046875 inset
    let iconSize = canvasSize * (824.0 / 1024.0)
    let origin = (canvasSize - iconSize) / 2.0
    let rect = CGRect(x: origin, y: origin, width: iconSize, height: iconSize)
    let sq = squirclePath(in: rect)

    // Subtle standard macOS icon contact drop shadow (strictly dark neutral, zero bright outer halo)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -canvasSize * 0.012),
                  blur: canvasSize * 0.026,
                  color: p3(0, 0, 0, dark ? 0.50 : 0.20))
    ctx.addPath(sq)
    ctx.setFillColor(dark ? p3(0.145, 0.15, 0.165, 1) : p3(1.0, 1.0, 1.0, 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Base Liquid Glass surface
    ctx.saveGState()
    ctx.addPath(sq)
    ctx.clip()

    if dark {
        linearGrad(ctx, [p3(0.145, 0.15, 0.165, 1), p3(0.062, 0.065, 0.075, 1)], [0, 1],
                   CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY))
        radialGrad(ctx, [p3(0.35, 0.60, 1.0, 0.10), p3(0, 0, 0, 0)], [0, 1],
                   CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.18), 0, rect.width * 0.78)
    } else {
        linearGrad(ctx, [p3(1.0, 1.0, 1.0, 1), p3(0.94, 0.946, 0.962, 1)], [0, 1],
                   CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY))
        radialGrad(ctx, [p3(0.35, 0.62, 1.0, 0.06), p3(0, 0, 0, 0)], [0, 1],
                   CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.18), 0, rect.width * 0.78)
    }

    // Hairline internal Liquid Glass rim
    ctx.saveGState()
    let inner = squirclePath(in: rect.insetBy(dx: rect.width * 0.006, dy: rect.height * 0.006))
    ctx.addPath(inner)
    ctx.setLineWidth(rect.width * 0.008)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if dark {
        linearGrad(ctx, [p3(1, 1, 1, 0.22), p3(1, 1, 1, 0.03), p3(0.8, 0.86, 1.0, 0.08)], [0, 0.5, 1],
                   CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY))
    } else {
        linearGrad(ctx, [p3(1, 1, 1, 0.92), p3(1, 1, 1, 0.18), p3(0.3, 0.35, 0.45, 0.10)], [0, 0.5, 1],
                   CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY))
    }
    ctx.restoreGState()

    // 2x2 Grid-Tag Matrix foreground
    let cx = rect.midX, cy = rect.midY, s = rect.width
    let cell = s * 0.255
    let gap = s * 0.052
    let cr = cell * 0.30

    let offsets: [(CGFloat, CGFloat, Bool)] = [
        (-cell - gap/2, gap/2, false),
        (-cell - gap/2, -cell - gap/2, false),
        (gap/2, -cell - gap/2, false),
        (gap/2, gap/2, true)
    ]

    for (idx, item) in offsets.enumerated() {
        let r = CGRect(x: cx + item.0, y: cy + item.1, width: cell, height: cell)
        if !item.2 {
            let p = CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
            let depthFactor: CGFloat = idx == 0 ? 1.0 : (idx == 1 ? 0.72 : 0.86)
            fillModernGlass(ctx, path: p, bounds: r,
                            top: dark ? p3(0.86, 0.89, 0.96, 0.26 * depthFactor) : p3(0.14, 0.15, 0.18, 0.86 * depthFactor),
                            bot: dark ? p3(0.50, 0.54, 0.64, 0.14 * depthFactor) : p3(0.08, 0.085, 0.10, 0.92 * depthFactor),
                            rimTop: p3(1, 1, 1, dark ? 0.40 : 0.28),
                            rimBot: p3(1, 1, 1, 0.06),
                            lineW: max(0.8, s * 0.007))
        } else {
            ctx.saveGState()
            ctx.translateBy(x: r.midX + s * 0.008, y: r.midY + s * 0.008)
            ctx.rotate(by: .pi / 4.0)
            let tw = cell * 1.06, th = cell * 0.82
            let tp = CGMutablePath()
            let tr = th * 0.28
            tp.move(to: CGPoint(x: -tw/2 + tr, y: th/2))
            tp.addArc(tangent1End: CGPoint(x: tw * 0.12, y: th/2), tangent2End: CGPoint(x: tw/2, y: 0), radius: tr * 0.85)
            tp.addArc(tangent1End: CGPoint(x: tw/2, y: 0), tangent2End: CGPoint(x: tw * 0.12, y: -th/2), radius: tr * 0.9)
            tp.addArc(tangent1End: CGPoint(x: tw * 0.12, y: -th/2), tangent2End: CGPoint(x: -tw/2, y: -th/2), radius: tr * 0.85)
            tp.addArc(tangent1End: CGPoint(x: -tw/2, y: -th/2), tangent2End: CGPoint(x: -tw/2, y: th/2), radius: tr)
            tp.addArc(tangent1End: CGPoint(x: -tw/2, y: th/2), tangent2End: CGPoint(x: tw * 0.12, y: th/2), radius: tr)
            tp.closeSubpath()

            let tb = CGRect(x: -tw/2, y: -th/2, width: tw, height: th)
            fillModernGlass(ctx, path: tp, bounds: tb,
                            top: dark ? p3(0.36, 0.68, 1.0, 0.90) : p3(0.14, 0.50, 0.98, 0.92),
                            bot: dark ? p3(0.22, 0.44, 0.92, 0.78) : p3(0.08, 0.36, 0.88, 0.95),
                            rimTop: p3(1, 1, 1, 0.78),
                            rimBot: p3(0.75, 0.88, 1.0, 0.25),
                            lineW: max(0.8, s * 0.008))

            let hr = cell * 0.115
            ctx.setFillColor(dark ? p3(0.08, 0.10, 0.15, 0.92) : p3(1, 1, 1, 0.95))
            ctx.fillEllipse(in: CGRect(x: tw * 0.16 - hr, y: -hr, width: hr * 2, height: hr * 2))
            ctx.restoreGState()
        }
    }

    ctx.restoreGState()
}

func renderPNG(size: Int, dark: Bool, to url: URL) throws {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    nsCtx.imageInterpolation = .high
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    drawGridTagIcon(ctx, canvasSize: CGFloat(size), dark: dark)
    NSGraphicsContext.restoreGraphicsState()

    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "POTagsIconGen", code: 1)
    }
    try data.write(to: url)
}

func buildIcns(outDir: URL, name: String, dark: Bool) throws {
    let fm = FileManager.default
    let iconsetURL = outDir.appendingPathComponent("\(name).iconset")
    try? fm.removeItem(at: iconsetURL)
    try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

    let specs: [(String, Int)] = [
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

    for (filename, px) in specs {
        try renderPNG(size: px, dark: dark, to: iconsetURL.appendingPathComponent(filename))
    }

    let icnsURL = outDir.appendingPathComponent("\(name).icns")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw NSError(domain: "POTagsIconGen", code: Int(proc.terminationStatus))
    }
    try? fm.removeItem(at: iconsetURL)
}

let outDirPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "\(FileManager.default.currentDirectoryPath)/apple-app/Resources"
let outDir = URL(fileURLWithPath: outDirPath)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

try renderPNG(size: 1024, dark: false, to: outDir.appendingPathComponent("AppIcon-Light.png"))
try renderPNG(size: 1024, dark: true, to: outDir.appendingPathComponent("AppIcon-Dark.png"))
try buildIcns(outDir: outDir, name: "AppIcon", dark: false)
try buildIcns(outDir: outDir, name: "AppIcon-Dark", dark: true)

print("[OK] Generated native macOS Grid-Tag icons in \(outDir.path):")
print("     - AppIcon.icns (Light universal bundle icon)")
print("     - AppIcon-Dark.icns (Dark appearance bundle icon)")
print("     - AppIcon-Light.png / AppIcon-Dark.png (1024px runtime Dock appearance assets)")
