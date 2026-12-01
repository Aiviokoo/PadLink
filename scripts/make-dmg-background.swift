#!/usr/bin/env swift
// 2026-12-01: 在固定的 DMG 背景底图上叠加当前版本徽章。
// 底图里的 1.8.46 已抹掉，版本号只在这里按 kAppVersion 生成，避免下一版背景写死旧版本。
//
// 用法：swift scripts/make-dmg-background.swift <底图.png> <版本号> <输出.png>

import AppKit
import Foundation

guard CommandLine.arguments.count == 4 else {
    fputs("用法：make-dmg-background.swift <底图.png> <版本号> <输出.png>\n", stderr)
    exit(2)
}

let basePath = CommandLine.arguments[1]
let version = CommandLine.arguments[2]
let outPath = CommandLine.arguments[3]

guard let image = NSImage(contentsOfFile: basePath) else {
    fputs("读不到底图：\(basePath)\n", stderr)
    exit(1)
}

let width = Int(image.size.width)
let height = Int(image.size.height)
guard width > 0, height > 0,
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      )
else {
    fputs("无法创建输出画布\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
    fputs("无法创建绘图上下文\n", stderr)
    exit(1)
}
NSGraphicsContext.current = ctx
ctx.imageInterpolation = .high
image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

// 徽章位置与 660×420 底图对齐：x 560..628，顶部 y=28..52。
let badgeRect = NSRect(x: 560, y: CGFloat(height - 52), width: 68, height: 24)
let pill = NSBezierPath(roundedRect: badgeRect, xRadius: 12, yRadius: 12)
NSColor(calibratedRed: 0.910, green: 0.910, blue: 0.929, alpha: 1).setFill()
pill.fill()

let font = NSFont(name: "Helvetica", size: 11) ?? NSFont.systemFont(ofSize: 11)
let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: NSColor(calibratedRed: 0.373, green: 0.373, blue: 0.392, alpha: 1)
]
let text = NSAttributedString(string: version, attributes: attrs)
let textSize = text.size()
let textOrigin = NSPoint(
    x: badgeRect.midX - textSize.width / 2,
    y: badgeRect.midY - textSize.height / 2
)
text.draw(at: textOrigin)

NSGraphicsContext.restoreGraphicsState()

guard let data = rep.representation(using: .png, properties: [:]) else {
    fputs("无法编码 PNG\n", stderr)
    exit(1)
}
do {
    try data.write(to: URL(fileURLWithPath: outPath))
} catch {
    fputs("写不出 \(outPath)：\(error)\n", stderr)
    exit(1)
}
