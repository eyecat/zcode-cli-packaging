import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { stripVTControlCharacters } from 'node:util';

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
if (win) {
  // ConPTY can close its output pipe before node-pty receives the process exit code.
  writeFileSync('zcode-smoke-terminal.cmd', [
    '@echo off',
    'call zcode.cmd %*',
    'set "zcode_status=%ERRORLEVEL%"',
    '> "%ZCODE_SMOKE_EXIT_STATUS%" echo %zcode_status%',
    'exit /b %zcode_status%',
    '',
  ].join('\r\n'), { flag: 'wx' });
}

async function capture(file, argv) {
  const child = spawn(file, argv, { stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', data => { stdout += data; });
  child.stderr.on('data', data => { stderr += data; });
  const code = await new Promise((done, reject) => {
    child.on('error', reject);
    child.on('close', done);
  });
  assert.equal(code, 0, stderr);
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

async function terminalCheck(file, argv, interact) {
  const statusFile = win ? resolve(`.zcode-exit-${randomBytes(8).toString('hex')}`) : undefined;
  const env = win ? { ...process.env, ZCODE_SMOKE_EXIT_STATUS: statusFile } : process.env;
  const terminal = pty.spawn(file, argv, { cols: 110, rows: 32, cwd: process.cwd(), env });
  let screen = '';
  let exit;
  terminal.onData(chunk => { screen += chunk; });
  terminal.onExit(event => { exit = event; });
  const visible = () => stripVTControlCharacters(screen);
  try {
    await interact({ terminal, visible, exited: () => exit || (win && existsSync(statusFile)) });
    const stopped = await until(() => exit, 'Terminal shutdown', visible);
    if (win) {
      assert.ok(existsSync(statusFile), `Launcher exit status missing\n${visible()}`);
      assert.equal(readFileSync(statusFile, 'utf8').trim(), '0', visible());
    } else {
      assert.equal(stopped.exitCode, 0, visible());
    }
  } finally {
    if (!exit) terminal.kill();
  }
}

assert.equal((await capture(executable, args('--version'))).trim(), version);
assert.match(await capture(executable, args('--help')), /Web mode: zcode --web/);
if (process.platform === 'linux') {
  await terminalCheck('/bin/sh', ['-c', 'stty -echo; echo PTY_READY; read line; stty size'], async ({ terminal, visible, exited }) => {
    await until(() => visible().includes('PTY_READY'), 'PTY initialization', visible);
    terminal.resize(101, 37);
    terminal.write('\n');
    await until(() => visible().includes('37 101') || exited(), 'PTY size response', visible);
    assert.match(visible(), /37 101/, 'PTY resize must reach the child process');
  });
  console.log('Linux terminal resize passed');
}
const terminalArgs = (...cli) => win ? ['/d', '/c', 'zcode-smoke-terminal.cmd', ...cli] : cli;
await terminalCheck(executable, terminalArgs(), async ({ terminal, visible, exited }) => {
  await until(() => /ZCode/.test(visible()) && /(?:登录|\/login|输入提示词|Type a prompt)/i.test(visible()), 'TUI first render', visible);
  terminal.write('\x03');
  await delay(200);
  if (!exited()) terminal.write('\x03');
});
await terminalCheck(executable, terminalArgs('--web', '--no-open'), async ({ terminal, visible }) => {
  const base = await until(() => visible().match(/Local:\s+(http:\/\/127\.0\.0\.1:\d+\/)/)?.[1], 'Web URL', visible);
  const get = (path) => fetch(new URL(path, base), { signal: AbortSignal.timeout(1200) });
  const info = await until(async () => {
    try { const response = await get('api/server-info'); if (response.ok) return await response.json(); } catch {}
  }, 'Web readiness', visible);
  assert.equal(resolve(info.workspaces[0].path), resolve(process.cwd()));
  const html = await get('');
  assert.equal(html.status, 200);
  assert.match(await html.text(), /<html/i);
  const socket = new (server('ws'))(new URL('ws', base.replace('http:', 'ws:')));
  socket.on('error', () => {});
  try {
    await until(() => socket.readyState === socket.OPEN, 'WebSocket readiness');
  } finally {
    socket.terminate();
  }
  terminal.write('\x03');
});
console.log(`Installed ZCode ${version} passed help, native imports, TUI, Web HTTP/WebSocket and shutdown on ${process.platform}/${arch}`);
