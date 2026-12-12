import { spawn, execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export const root = fileURLToPath(new URL('../', import.meta.url));
export const app = root + 'build/Release/MultumChat.app';
export const team = 'W37L5728Y6';
export const bundle = 'enotix.MultumChat';
export const identity = `Developer ID Application: Dzmitry Sharko (${team})`;

export function capture(command, args, extraEnv = {}) {
  return execFileSync(command, args, {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, ...extraEnv }
  }).trim();
}

export function run(command, args, extraEnv = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      cwd: root,
      stdio: 'inherit',
      env: { ...process.env, ...extraEnv }
    });
    child.on('error', reject);
    child.on('exit', code => (code === 0 ? resolve() : reject(new Error(`${command} exited with ${code}`))));
  });
}

export async function ensureProjectGenerated() {
  if (!existsSync(root + 'MultumChat.xcodeproj')) {
    await run('xcodegen', ['generate']);
  }
}
