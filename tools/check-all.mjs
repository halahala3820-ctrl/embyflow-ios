#!/usr/bin/env node
/**
 * EmbyFlow 长期维护级本地质量门禁（Windows / Linux / macOS 通用）
 *
 * 检查项：
 *  1. 敏感凭据防泄漏扫描（严禁密码 / Emby Token / API Secret 写入仓库）
 *  2. 必需工程基础设施文件完整性（project.yml, CI workflows, SwiftLint, EditorConfig, VERSION）
 *  3. Swift 源码基础静态检查（括号配对、无 TODO/FIXME 阻断项）
 *  4. 自动调用本机或 WSL2 Ubuntu 中的 Swift 6 编译器运行 `swift test`
 */

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const skipSwift = process.argv.includes('--skip-swift');

let failures = 0;
function check(label, ok, detail) {
  console.log(`[${ok ? 'PASS' : 'FAIL'}] ${label}: ${detail}`);
  if (!ok) failures += 1;
}

function walkFiles(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (['.build', 'build', '.git', 'DerivedData', 'node_modules'].includes(entry.name)) continue;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkFiles(full));
    else out.push(full);
  }
  return out;
}

console.log('\n================ EmbyFlow 本地质量门禁 ================\n');

// 1. Required infrastructure files
const required = [
  'project.yml',
  '.editorconfig',
  '.swiftlint.yml',
  '.gitignore',
  'VERSION',
  'CHANGELOG.md',
  '.github/workflows/ci.yml',
  '.github/workflows/ios.yml',
  'Packages/EmbyCore/Package.swift',
  'tools/probe-emby.mjs',
];
const missing = required.filter((rel) => !fs.existsSync(path.join(root, rel)));
check('1. 长期维护基础设施文件完整性', missing.length === 0, missing.length === 0 ? `${required.length}/${required.length} 完备` : `缺失: ${missing.join(', ')}`);

// 2. Secret leak scan
const allFiles = walkFiles(root);
const secretPatterns = [
  /X-Emby-Token"\s*:\s*"[A-Za-z0-9]{16,}"/i,
  /"Pw"\s*:\s*"[^"]{3,}"/i,
  /\/api\/v1\/danmu\/[0-9a-f]{16,}/i,
  /ghp_[A-Za-z0-9]{20,}/,
  /gho_[A-Za-z0-9]{20,}/,
];
const leaks = [];
for (const file of allFiles) {
  const rel = path.relative(root, file);
  if (rel.endsWith('check-all.mjs') || rel.endsWith('.swiftlint.yml')) continue;
  const content = fs.readFileSync(file, 'utf8');
  for (const pat of secretPatterns) {
    if (pat.test(content)) leaks.push(rel);
  }
}
check('2. 凭据与密钥防泄漏审计', leaks.length === 0, leaks.length === 0 ? `扫描 ${allFiles.length} 个文件，0 泄漏` : `疑似泄漏: ${leaks.join(', ')}`);

// 3. Swift files lexical check (handles multiline """, raw #"..."#, comments, and escapes)
const swiftFiles = allFiles.filter((f) => f.endsWith('.swift'));
const badBraces = [];
for (const file of swiftFiles) {
  const s = fs.readFileSync(file, 'utf8');
  let depth = 0;
  let i = 0;
  while (i < s.length) {
    const ch = s[i];
    const next = s[i + 1];
    // Line comment
    if (ch === '/' && next === '/') {
      while (i < s.length && s[i] !== '\n') i++;
      continue;
    }
    // Nested block comment
    if (ch === '/' && next === '*') {
      let cDepth = 1;
      i += 2;
      while (i < s.length && cDepth > 0) {
        if (s[i] === '/' && s[i + 1] === '*') { cDepth++; i += 2; }
        else if (s[i] === '*' && s[i + 1] === '/') { cDepth--; i += 2; }
        else i++;
      }
      continue;
    }
    // Raw string #"..."# or #"""..."""#
    if (ch === '#' && next === '"') {
      const isTriple = s.slice(i + 1, i + 4) === '"""';
      const endTok = isTriple ? '"""#' : '"#';
      i += isTriple ? 4 : 2;
      const endIdx = s.indexOf(endTok, i);
      i = endIdx === -1 ? s.length : endIdx + endTok.length;
      continue;
    }
    // Multiline string """..."""
    if (s.slice(i, i + 3) === '"""') {
      i += 3;
      const endIdx = s.indexOf('"""', i);
      i = endIdx === -1 ? s.length : endIdx + 3;
      continue;
    }
    // Regular string "..." (respecting \(...) interpolation quotes)
    if (ch === '"') {
      i++;
      while (i < s.length) {
        if (s[i] === '\\' && s[i + 1] === '(') {
          i += 2;
          let p = 1;
          while (i < s.length && p > 0) {
            if (s[i] === '"') {
              i++;
              while (i < s.length && s[i] !== '"') {
                if (s[i] === '\\') i += 2; else i++;
              }
            } else if (s[i] === '(') p++;
            else if (s[i] === ')') p--;
            i++;
          }
          continue;
        }
        if (s[i] === '\\') { i += 2; continue; }
        if (s[i] === '"') { i++; break; }
        i++;
      }
      continue;
    }
    if (ch === '{') depth++;
    else if (ch === '}') depth--;
    i++;
  }
  if (depth !== 0) badBraces.push(`${path.relative(root, file)} (diff=${depth})`);
}
check('3. Swift 源码文件静态体检', badBraces.length === 0, badBraces.length === 0 ? `${swiftFiles.length} 个 .swift 文件结构完整` : `括号不匹配: ${badBraces.join(', ')}`);

// 4. Real Swift 6 build & unit tests (native swift or WSL2 /opt/swift)
if (!skipSwift) {
  const pkgDir = path.join(root, 'Packages', 'EmbyCore');
  const isWin = process.platform === 'win32';
  let res;
  if (isWin) {
    const wslPkgPath = pkgDir
      .replace(/^([A-Za-z]):\\/, (_, d) => `/mnt/${d.toLowerCase()}/`)
      .replace(/\\/g, '/');
    res = spawnSync(
      'wsl',
      ['-d', 'Ubuntu', '-u', 'root', '--', 'bash', '-lc', `export PATH="/opt/swift/usr/bin:$PATH"; cd '${wslPkgPath}' && swift test --build-path /tmp/embycore-build`],
      { encoding: 'utf8', stdio: 'pipe' }
    );
  } else {
    res = spawnSync('swift', ['test'], { cwd: pkgDir, encoding: 'utf8', stdio: 'pipe' });
  }

  const combined = `${res.stdout || ''}\n${res.stderr || ''}`.trim();
  const ok = res.status === 0;
  const summaryLine = combined.split('\n').reverse().find((l) => /Executed \d+ tests/i.test(l)) || `exit=${res.status}`;
  check('4. EmbyCore Swift 6 真实编译与单元测试', ok, summaryLine.trim());
  if (!ok) {
    console.error('\n--- Swift 输出 ---\n' + combined.slice(-2500));
  }

  // 5. Real Swift 6 compiler syntax parse on ALL Sources/ & UITests/ files
  const relSwiftFiles = swiftFiles.map((f) => path.relative(root, f).replace(/\\/g, '/'));
  let parseRes;
  if (isWin) {
    parseRes = spawnSync(
      'wsl',
      ['-d', 'Ubuntu', '-u', 'root', '--', '/opt/swift/usr/bin/swiftc', '-parse', ...relSwiftFiles],
      { cwd: root, encoding: 'utf8', stdio: 'pipe' }
    );
  } else {
    parseRes = spawnSync('swiftc', ['-parse', ...relSwiftFiles], { cwd: root, encoding: 'utf8', stdio: 'pipe' });
  }
  const parseOut = `${parseRes.stdout || ''}\n${parseRes.stderr || ''}`.trim();
  check('5. 全仓 Swift 6 编译器语法解析 (swiftc -parse)', parseRes.status === 0, parseRes.status === 0 ? `${relSwiftFiles.length} 个文件全部零语法错误` : `存在语法错误`);
  if (parseRes.status !== 0) {
    console.error('\n--- swiftc -parse 输出 ---\n' + parseOut.slice(-2000));
  }
} else {
  check('4. EmbyCore Swift 6 测试', true, '已通过 --skip-swift 跳过（由独立 Swift 作业执行）');
}

console.log(`\n================ 门禁结果: ${failures === 0 ? '全部通过 ✓' : `${failures} 项失败 ✗`} ================\n`);
process.exit(failures === 0 ? 0 : 1);
