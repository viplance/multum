import { mkdir, rm, cp, symlink } from 'node:fs/promises';
import { root, app, identity, capture, run } from './common.mjs';

if (!capture('security', ['find-identity', '-v', '-p', 'codesigning']).includes(identity)) {
  throw new Error('Developer ID signing certificate is required for release.');
}

await run('pnpm', ['run', 'build:app']);
const localOnly = process.argv.includes('--skip-notarize');

if (!localOnly) {
  await run('codesign', [
    '--force', '--sign', identity, '--options', 'runtime', '--timestamp',
    '--entitlements', root + 'MultumChat/MultumChat.entitlements',
    app
  ]);
}

await run('codesign', ['--verify', '--deep', '--strict', app]);

const staging = root + 'build/dmg';
const dmg = root + 'build/MultumChat.dmg';
await rm(staging, { recursive: true, force: true });
await mkdir(staging, { recursive: true });
await cp(app, staging + '/MultumChat.app', { recursive: true });
await symlink('/Applications', staging + '/Applications');

await run('hdiutil', ['create', '-volname', 'Multum Chat', '-srcfolder', staging, '-ov', '-format', 'UDZO', dmg]);
await run('codesign', ['--force', '--sign', identity, localOnly ? '--timestamp=none' : '--timestamp', dmg]);

if (!localOnly) {
  await run('xcrun', [
    'notarytool', 'submit', dmg,
    '--keychain-profile', process.env.NOTARY_PROFILE || 'falcon-notary',
    '--wait'
  ]);
  await run('xcrun', ['stapler', 'staple', dmg]);
}

console.log(dmg);
