import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, realpathSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';

const [runtime, version, arch, nodeVersion, command] = process.argv.slice(2);
assert.equal(process.versions.node, nodeVersion);
assert.equal(process.arch, arch);
assert.equal(realpathSync(process.execPath), realpathSync(resolve(runtime, 'runtime', process.platform === 'win32' ? 'node.exe' : 'node')));
assert.ok(!existsSync(resolve(runtime, 'node_modules/ssh2/test')), 'Archive contains ssh2 test fixtures');
// Keep the installed command away from the real OS credential store on every runner.
process.env.ZCODE_CREDENTIAL_SECRET_FILE = resolve(process.env.ZCODE_DATA_BASE_DIR, 'credential-secret');
writeFileSync(process.env.ZCODE_CREDENTIAL_SECRET_FILE, randomBytes(32).toString('hex'), { mode: 0o600, flag: 'wx' });
const server = createRequire(resolve(runtime, 'server/entry-http.js'));
const agent = createRequire(resolve(runtime, 'agent/zcode.cjs'));
assert.equal(typeof server('@napi-rs/keyring').AsyncEntry, 'function');
assert.equal(typeof agent('@napi-rs/keyring').AsyncEntry, 'function');
assert.equal(typeof server('ssh2').Client, 'function');
const pty = server('node-pty');
const win = process.platform === 'win32';
const executable = win ? resolve(process.env.SystemRoot, 'System32/cmd.exe') : command;
const args = (...cli) => win ? ['/d', '/c', 'zcode.cmd', ...cli] : cli;
const exec = promisify(execFile);

async function capture(...cli) {
  const { stdout } = await exec(executable, args(...cli), { timeout: 30_000 });
  return stdout;
}

async function until(check, description, diagnostic = () => '') {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    const result = await check();
    if (result) return result;
    await delay(100);
  }
  assert.fail(`${description} timed out\n${diagnostic()}`);
}

assert.equal((await capture('--version')).trim(), version);
const help = await capture('--help');
assert.match(help, /Web mode: zcode --web/);
assert.match(help, /Usage:\s+zcode \[command\] \[options\]/);
assert.match(help, /^Commands:\s*$/m);
assert.match(await capture('--web', '--help'), /Usage:\s+zcode --web \[--host <host>\]/);
console.log(`Installed ZCode ${version} passed version, CLI/Web help, and native imports on ${process.platform}/${arch}`);

if (process.platform === 'linux') {
  const terminal = pty.spawn('/bin/sh', ['-c', 'stty -echo; echo PTY_READY; read line; stty size'], {
    cols: 110, rows: 32, cwd: process.cwd(), env: process.env,
  });
  let output = '';
  let exit;
  terminal.onData(chunk => { output += chunk; });
  terminal.onExit(event => { exit = event; });
  try {
    await until(() => output.includes('PTY_READY'), 'PTY initialization', () => output);
    terminal.resize(101, 37);
    terminal.write('\n');
    await until(() => exit, 'PTY resize command exit', () => output);
    assert.equal(exit.exitCode, 0, output);
    assert.match(output, /37 101/, 'PTY resize must reach the child process');
  } finally {
    if (!exit) terminal.kill();
  }
  console.log('Linux terminal resize passed');
}

const web = spawn(executable, args('--web', '--no-open'), { stdio: ['ignore', 'pipe', 'pipe'] });
let webOutput = '';
let spawnError;
let webClosed = false;
web.stdout.on('data', chunk => { webOutput += chunk; });
web.stderr.on('data', chunk => { webOutput += chunk; });
web.on('error', error => { spawnError = error; });
web.on('close', () => { webClosed = true; });
const webExited = () => web.exitCode !== null || web.signalCode !== null;
const assertWebRunning = () => {
  if (spawnError) throw spawnError;
  assert.ok(!webExited(), `Web launcher exited before the probe finished\n${webOutput}`);
};
try {
  const base = await until(() => {
    assertWebRunning();
    return webOutput.match(/Local:\s+(http:\/\/127\.0\.0\.1:\d+\/)/)?.[1];
  }, 'Web URL', () => webOutput);
  const get = path => fetch(new URL(path, base), { signal: AbortSignal.timeout(1200) });
  const info = await until(async () => {
    assertWebRunning();
    try { const response = await get('api/server-info'); if (response.ok) return await response.json(); } catch {}
  }, 'Web readiness', () => webOutput);
  assert.equal(resolve(info.workspaces[0].path), resolve(process.cwd()));
  const html = await get('');
  assert.equal(html.status, 200);
  assert.match(await html.text(), /<html/i);
  const socket = new (server('ws'))(new URL('ws', base.replace('http:', 'ws:')));
  socket.on('error', () => {});
  try {
    await until(() => {
      assertWebRunning();
      return socket.readyState === socket.OPEN;
    }, 'WebSocket readiness');
  } finally {
    socket.terminate();
  }
} finally {
  if (web.pid && !webExited()) {
    if (win) {
      // cmd.exe wraps the launcher and Web server. Stop the whole process tree.
      await exec(resolve(process.env.SystemRoot, 'System32/taskkill.exe'), ['/pid', String(web.pid), '/t', '/f'], { timeout: 30_000 });
    } else {
      web.kill('SIGTERM');
    }
    await until(() => webClosed, 'Web process cleanup', () => webOutput);
    if (!win) assert.equal(web.exitCode, 0, webOutput);
  }
}
console.log('Installed Web HTTP and WebSocket checks passed');
