import { existsSync, mkdirSync, copyFileSync } from 'node:fs';
import { join } from 'node:path';
import { root, app, identity, capture, run, ensureProjectGenerated } from './common.mjs';

await ensureProjectGenerated();

let identities = '';
try {
  identities = capture('security', ['find-identity', '-v', '-p', 'codesigning']);
} catch {
  identities = '';
}

const signing = identities.includes(identity) ? identity : '-';
if (signing === '-' && process.env.MULTUM_ALLOW_ADHOC !== '1') {
  throw new Error(
    'Developer ID is unavailable. Build with access to the signing keychain to preserve macOS camera/mic permissions, or set MULTUM_ALLOW_ADHOC=1 for an ad-hoc development build.'
  );
}

console.log(
  signing === '-'
    ? 'Explicit ad-hoc development build: macOS privacy permissions may reset after rebuilding.'
    : `Signing: ${signing}`
);

await run('xcodebuild', [
  '-project', 'MultumChat.xcodeproj',
  '-scheme', 'MultumChat-macOS',
  '-configuration', 'Release',
  '-derivedDataPath', root + 'build/DerivedData',
  'build',
  'SYMROOT=' + root + 'build',
  'CODE_SIGN_STYLE=Manual',
  'CODE_SIGN_IDENTITY=' + signing,
  'CODE_SIGNING_REQUIRED=YES'
]);

const ntgDylibSrc = join(root, 'Packages', 'MultumKit', 'Binaries', 'ntgcalls', 'lib', 'libntgcalls.dylib');
if (existsSync(ntgDylibSrc)) {
  const frameworksDir = join(app, 'Contents', 'Frameworks');
  const ntgDylibDest = join(frameworksDir, 'libntgcalls.dylib');
  mkdirSync(frameworksDir, { recursive: true });
  copyFileSync(ntgDylibSrc, ntgDylibDest);

  const dylibSignArgs = ['--force', '--sign', signing];
  if (signing !== '-') {
    dylibSignArgs.push('--options', 'runtime', '--timestamp');
  }
  dylibSignArgs.push(ntgDylibDest);
  await run('codesign', dylibSignArgs);

  const appSignArgs = ['--force', '--preserve-metadata=entitlements,flags', '--sign', signing];
  if (signing !== '-') {
    appSignArgs.push('--timestamp');
  }
  appSignArgs.push(app);
  await run('codesign', appSignArgs);
  console.log(`Embedded and signed libntgcalls.dylib in ${frameworksDir}`);
}
