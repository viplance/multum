import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { root } from './common.mjs';

const catalog = root + 'MultumChat/Resources/Assets.xcassets/';
const output = catalog + 'AppIcon.appiconset/';
const master = root + 'Design/AppIcon/MultumChat-master.png';

mkdirSync(output, { recursive: true });
mkdirSync(root + 'Design/AppIcon', { recursive: true });

if (!existsSync(master)) {
  // Fallback vector renderer for a tripled multicolored M icon if master PNG is missing.
  const swiftCode = `
import AppKit
let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let rect = NSRect(x: 0, y: 0, width: size, height: size)
let bg = NSGradient(colors: [
    NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.14, alpha: 1.0),
    NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.24, alpha: 1.0)
])!
bg.draw(in: rect, angle: -45)

func drawM(offsetX: CGFloat, offsetY: CGFloat, color: NSColor) {
    let path = NSBezierPath()
    let x0: CGFloat = 240 + offsetX
    let y0: CGFloat = 250 + offsetY
    let w: CGFloat = 460
    let h: CGFloat = 460
    path.move(to: NSPoint(x: x0, y: y0))
    path.line(to: NSPoint(x: x0, y: y0 + h))
    path.line(to: NSPoint(x: x0 + w * 0.5, y: y0 + h * 0.42))
    path.line(to: NSPoint(x: x0 + w, y: y0 + h))
    path.line(to: NSPoint(x: x0 + w, y: y0))
    path.lineWidth = 68
    path.lineJoinStyle = .round
    path.lineCapStyle = .round
    color.setStroke()
    path.stroke()
}

drawM(offsetX: -36, offsetY: 36, color: NSColor(calibratedRed: 0.0, green: 0.9, blue: 1.0, alpha: 0.88))
drawM(offsetX: 0, offsetY: 0, color: NSColor(calibratedRed: 1.0, green: 0.18, blue: 0.58, alpha: 0.88))
drawM(offsetX: 36, offsetY: -36, color: NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.0, alpha: 0.90))

NSGraphicsContext.restoreGraphicsState()
let data = rep.representation(using: .png, properties: [:])!
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
`;
  execFileSync('swift', ['-module-cache-path', '/tmp/multum-icon-cache', '-e', swiftCode, master], { stdio: 'inherit' });
}

const info = { author: 'xcode', version: 1 };
const images = [];

// macOS slots (16..512 @1x and @2x)
for (const size of [16, 32, 128, 256, 512]) {
  for (const scale of [1, 2]) {
    const pixels = size * scale;
    const filename = `icon_${size}x${size}${scale === 2 ? '@2x' : ''}.png`;
    execFileSync('sips', ['-z', String(pixels), String(pixels), master, '--out', output + filename], { stdio: 'ignore' });
    images.push({ idiom: 'mac', size: `${size}x${size}`, scale: `${scale}x`, filename });
  }
}

// iOS / iPadOS universal 1024x1024 slot (Xcode 14+ single-size iOS AppIcon)
const iosFilename = 'icon_ios_1024x1024.png';
execFileSync('sips', ['-z', '1024', '1024', master, '--out', output + iosFilename], { stdio: 'ignore' });
images.push({ idiom: 'universal', platform: 'ios', size: '1024x1024', filename: iosFilename });

writeFileSync(catalog + 'Contents.json', JSON.stringify({ info }, null, 2) + '\n');
writeFileSync(output + 'Contents.json', JSON.stringify({ images, info }, null, 2) + '\n');
console.log('Generated macOS (10 slots) + iOS (1024x1024) AppIcon assets for Multum Chat.');
