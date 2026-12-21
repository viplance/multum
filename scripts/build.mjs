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
  '-allowProvisioningUpdates',
  'build',
  'SYMROOT=' + root + 'build',
  ...(signing === '-'
    ? ['CODE_SIGN_STYLE=Manual', 'CODE_SIGN_IDENTITY=-', 'CODE_SIGNING_REQUIRED=YES']
    : ['CODE_SIGN_STYLE=Automatic'])
]);

const ntgDylibSrc = join(root, 'Packages', 'MultumKit', 'Binaries', 'ntgcalls', 'lib', 'libntgcalls.dylib');
if (existsSync(ntgDylibSrc)) {
  const frameworksDir = join(app, 'Contents', 'Frameworks');
  const ntgDylibDest = join(frameworksDir, 'libntgcalls.dylib');
  mkdirSync(frameworksDir, { recursive: true });
  copyFileSync(ntgDylibSrc, ntgDylibDest);

  // Re-sign using the exact identity xcodebuild signed the app with so we don't
  // break an Automatic provisioning profile signature with a different cert.
  let activeSigning = signing;
  if (signing !== '-') {
    try {
      const info = capture('codesign', ['-dvv', app]);
      const match = info.match(/^Authority=(.+)$/m);
      if (match && match[1]) activeSigning = match[1].trim();
    } catch {
      // fall back to configured identity
    }
  }

  const dylibSignArgs = ['--force', '--sign', activeSigning];
  if (activeSigning !== '-') {
    dylibSignArgs.push('--options', 'runtime');
    if (!activeSigning.startsWith('Apple Development')) dylibSignArgs.push('--timestamp');
  }
  dylibSignArgs.push(ntgDylibDest);
  await run('codesign', dylibSignArgs);

  const appSignArgs = ['--force', '--preserve-metadata=entitlements,flags', '--generate-entitlement-der', '--sign', activeSigning];
  if (activeSigning !== '-' && !activeSigning.startsWith('Apple Development')) {
    appSignArgs.push('--timestamp');
  }
  appSignArgs.push(app);
  await run('codesign', appSignArgs);
  console.log(`Embedded and signed libntgcalls.dylib in ${frameworksDir}`);
}
