import { existsSync, mkdirSync, copyFileSync } from 'node:fs';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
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
    // codesign writes inspection output to stderr, not stdout.
    const inspection = spawnSync('codesign', ['-dvv', app], { encoding: 'utf8' });
    const match = inspection.stderr?.match(/^Authority=(.+)$/m);
    if (inspection.status !== 0 || !match?.[1]) {
      throw new Error('Cannot determine the certificate Xcode used to sign the app.');
    }
    activeSigning = match[1].trim();
  }
  console.log(`Embedded library and app signing identity: ${activeSigning}`);

  const dylibSignArgs = ['--force', '--sign', activeSigning];
  if (activeSigning !== '-') {
    dylibSignArgs.push('--options', 'runtime');
    if (!activeSigning.startsWith('Apple Development')) dylibSignArgs.push('--timestamp');
  }
  dylibSignArgs.push(ntgDylibDest);
  await run('codesign', dylibSignArgs);

  // Reuse Xcode's resolved entitlement input. Reconstructing entitlements from
  // an existing signature can produce DER data rejected by the provisioning
  // profile even when codesign --verify reports a valid signature on disk.
  const entitlementsPath = join(root, 'build', 'DerivedData', 'Build', 'Intermediates.noindex',
    'MultumChat.build', 'Release', 'MultumChat-macOS.build', 'MultumChat.app.xcent');
  if (!existsSync(entitlementsPath)) {
    throw new Error('Xcode signing entitlements are missing: ' + entitlementsPath);
  }
  const appSignArgs = ['--force', '--options', 'runtime', '--entitlements', entitlementsPath,
    '--generate-entitlement-der', '--sign', activeSigning];
  appSignArgs.push(activeSigning !== '-' && !activeSigning.startsWith('Apple Development')
    ? '--timestamp' : '--timestamp=none');
  appSignArgs.push(app);
  await run('codesign', appSignArgs);
  console.log(`Embedded and signed libntgcalls.dylib in ${frameworksDir}`);
}
