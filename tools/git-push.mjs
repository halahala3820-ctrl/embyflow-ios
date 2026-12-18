#!/usr/bin/env node
/**
 * EmbyFlow Windows 安全提交推送脚本（通过 WSL2 git + gh 临时令牌）
 * 默认强制先通过 tools/check-all.mjs 门禁，全部通过才允许提交并推送！
 *
 * 用法：node tools/git-push.mjs "feat: your commit message"
 */

import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const message = process.argv[2] || 'chore: update EmbyFlow';
const remoteURL = 'https://github.com/halahala3820-ctrl/embyflow-ios.git';

// 1. Always enforce local quality gate before any push
const gate = spawnSync(process.execPath, [path.join(__dirname, 'check-all.mjs')], {
  cwd: root,
  stdio: 'inherit',
});
if (gate.status !== 0) {
  console.error('\n本地质量门禁未通过，已阻止推送！');
  process.exit(gate.status || 1);
}

function wslGit(args, { allowFail = false } = {}) {
  const r = spawnSync('wsl', ['-d', 'Ubuntu', '-u', 'root', '--', 'git', '-c', 'safe.directory=*', ...args], {
    cwd: root,
    encoding: 'utf8',
    stdio: 'pipe',
  });
  if (r.status !== 0 && !allowFail) {
    console.error(`git ${args[0]} 失败:\n${r.stderr || r.stdout}`);
    process.exit(r.status || 1);
  }
  return r;
}

const tok = execFileSync('gh', ['auth', 'token'], { encoding: 'utf8' }).trim();
if (!tok) {
  console.error('未获取到 gh 登录令牌，请先运行 gh auth login');
  process.exit(1);
}
const basic = Buffer.from(`x-access-token:${tok}`).toString('base64');

wslGit(['init', '-b', 'main']);
wslGit(['config', 'user.name', 'halahala3820-ctrl']);
wslGit(['config', 'user.email', 'halahala3820-ctrl@users.noreply.github.com']);
wslGit(['add', '-A']);

const status = wslGit(['status', '--porcelain']).stdout.trim();
if (status) {
  const c = wslGit(['commit', '-m', message]);
  console.log(c.stdout.trim());
} else {
  console.log('工作区无新变更，直接同步远端。');
}

wslGit(['remote', 'remove', 'origin'], { allowFail: true });
wslGit(['remote', 'add', 'origin', remoteURL]);
const pushed = wslGit(['-c', `http.extraheader=AUTHORIZATION: basic ${basic}`, 'push', '-u', 'origin', 'main']);
console.log((pushed.stdout + '\n' + pushed.stderr).trim());
console.log('\n推送完成 ✓');
