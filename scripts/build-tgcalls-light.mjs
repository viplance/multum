#!/usr/bin/env node
/**
 * Downloads and unpacks prebuilt `ntgcalls` (`pytgcalls/ntgcalls`) shared library
 * for macOS arm64 into `Packages/MultumKit/Binaries/ntgcalls/`.
 */
import { spawnSync } from 'node:child_process';
import { mkdirSync, rmSync, existsSync } from 'node:fs';
import { join, resolve } from 'node:path';

const version = 'v3.0.7';
const archiveName = 'ntgcalls.macos-arm64-shared_libs.zip';
const downloadUrl = `https://github.com/pytgcalls/ntgcalls/releases/download/${version}/${archiveName}`;

const rootDir = resolve(import.meta.dirname, '..');
const outDir = join(rootDir, 'Packages', 'MultumKit', 'Binaries', 'ntgcalls');
const archivePath = join(rootDir, '.build', archiveName);

mkdirSync(join(rootDir, '.build'), { recursive: true });
rmSync(outDir, { recursive: true, force: true });
mkdirSync(outDir, { recursive: true });

console.log(`Downloading ${downloadUrl}...`);
const dl = spawnSync('curl', ['-fsSL', '-L', downloadUrl, '-o', archivePath], { stdio: 'inherit' });
if (dl.status !== 0) process.exit(dl.status ?? 1);

console.log(`Unpacking into ${outDir}...`);
const unzip = spawnSync('unzip', ['-o', '-q', archivePath, '-d', outDir], { stdio: 'inherit' });
if (unzip.status !== 0) process.exit(unzip.status ?? 1);

const dylibPath = join(outDir, 'lib', 'libntgcalls.dylib');
if (!existsSync(dylibPath)) {
  console.error(`Expected library not found at ${dylibPath}`);
  process.exit(1);
}

console.log(`Ready: ${dylibPath} (${version})`);
