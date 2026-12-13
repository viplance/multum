import { existsSync, mkdirSync, rmSync, readdirSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { join } from 'node:path';
import { capture, root } from './common.mjs';

const gopath = capture('go', ['env', 'GOPATH']);
const goBin = join(gopath, 'bin');
const extraPath = `${goBin}:${process.env.PATH || ''}`;

const bridgeDir = join(root, 'NativeBridges/MultumProtocols');
const outDir = join(root, 'Packages/MultumKit/Binaries');
mkdirSync(outDir, { recursive: true });

const xcframeworkPath = join(outDir, 'MultumProtocols.xcframework');
if (existsSync(xcframeworkPath)) {
  rmSync(xcframeworkPath, { recursive: true, force: true });
}

console.log('Building MultumProtocols.xcframework (WhatsApp + Telegram) via gomobile...');
await new Promise((resolve, reject) => {
  const child = spawn(
    'gomobile',
    [
      'bind',
      '-target=ios,iossimulator,macos',
      '-o', xcframeworkPath,
      './whatsmeowbridge',
      './telegrambridge'
    ],
    {
      cwd: bridgeDir,
      stdio: 'inherit',
      env: {
        ...process.env,
        PATH: extraPath,
        CGO_ENABLED: '1'
      }
    }
  );
  child.on('error', reject);
  child.on('exit', code => (code === 0 ? resolve() : reject(new Error(`gomobile exited with ${code}`))));
});

const slices = readdirSync(xcframeworkPath);
console.log('MultumProtocols.xcframework slices:', slices.join(', '));
