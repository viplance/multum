import { mkdirSync } from 'node:fs';
import { app, root, run } from './common.mjs';

mkdirSync('/tmp/multum-tmp', { recursive: true });
mkdirSync('/tmp/multum-cache', { recursive: true });

await run(
  'swift',
  [
    'test',
    '--disable-sandbox',
    '--package-path', root + 'Packages/MultumKit',
    '--scratch-path', '/tmp/multum-build'
  ],
  {
    TMPDIR: '/tmp/multum-tmp',
    CLANG_MODULE_CACHE_PATH: '/tmp/multum-cache',
    SWIFTPM_MODULECACHE_OVERRIDE: '/tmp/multum-cache'
  }
);

await run('pnpm', ['run', 'build:app']);
await run(app + '/Contents/MacOS/MultumChat', ['--self-test']);
