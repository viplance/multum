import { existsSync, mkdirSync, rmSync, readdirSync, renameSync } from 'node:fs';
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
const stagingPath = join(outDir, ".staging", "MultumProtocols.xcframework");
mkdirSync(join(outDir, ".staging"), { recursive: true });
rmSync(stagingPath, { recursive: true, force: true });

console.log('Building MultumProtocols.xcframework (WhatsApp + Telegram + Messenger + LinkedIn) via gomobile...');
await new Promise((resolve, reject) => {
  const child = spawn(
    'gomobile',
    [
      'bind',
      '-target=ios,iossimulator,macos',
      '-o', stagingPath,
      './whatsmeowbridge',
      './telegrambridge',
      './messengerbridge',
      './linkedinbridge'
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

if (existsSync(xcframeworkPath)) rmSync(xcframeworkPath, { recursive: true, force: true });
renameSync(stagingPath, xcframeworkPath);
const slices = readdirSync(xcframeworkPath);
console.log('MultumProtocols.xcframework slices:', slices.join(', '));
