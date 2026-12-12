import { root, identity, capture, run, ensureProjectGenerated } from './common.mjs';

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
