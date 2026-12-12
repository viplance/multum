import { app, capture, run } from './common.mjs';

try {
  capture('pkill', ['-x', 'MultumChat']);
} catch (error) {
  if (error.status !== 1) throw error;
}

for (let i = 0; i < 30; i++) {
  let running = false;
  try {
    running = Boolean(capture('pgrep', ['-x', 'MultumChat']));
  } catch (error) {
    if (error.status !== 1) throw error;
  }
  if (!running) break;
  if (i === 29) throw new Error('Previous MultumChat instance did not terminate.');
  await new Promise(resolve => setTimeout(resolve, 100));
}

const isDemo = process.argv.includes('--demo');

await run('pnpm', ['run', 'build:app']);
await run('open', isDemo ? [app, '--args', '--demo'] : [app]);
await new Promise(resolve => setTimeout(resolve, 1500));

const pids = capture('pgrep', ['-x', 'MultumChat']).split('\n').filter(Boolean);
if (pids.length !== 1) throw new Error(`Expected one MultumChat process, got ${pids.length}`);
console.log(`MultumChat (${isDemo ? 'demo' : 'personal'} profile) running, PID ${pids[0]}`);
