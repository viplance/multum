import { existsSync } from 'node:fs';
import { app, root, run } from './common.mjs';

const binary = app + '/Contents/MacOS/MultumChat';
if (!existsSync(binary) || process.argv.includes('--build')) {
  await run('pnpm', ['run', 'build:app']);
}

await run('swift', [root + 'scripts/ui-test-macos.swift', binary]);
