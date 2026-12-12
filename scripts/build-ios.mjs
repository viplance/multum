import { root, run, ensureProjectGenerated } from './common.mjs';

await ensureProjectGenerated();

const forDevice = process.argv.includes('--device');
const destination = forDevice ? 'generic/platform=iOS' : 'generic/platform=iOS Simulator';

const extraFlags = forDevice
  ? []
  : ['CODE_SIGN_IDENTITY=-', 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGNING_ALLOWED=NO'];

await run('xcodebuild', [
  '-project', 'MultumChat.xcodeproj',
  '-scheme', 'MultumChat-iOS',
  '-configuration', 'Release',
  '-destination', destination,
  '-derivedDataPath', root + 'build/DerivedData-iOS',
  'build',
  'SYMROOT=' + root + 'build/iOS',
  ...extraFlags
]);
