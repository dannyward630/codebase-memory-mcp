import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';

const script = new URL('../../tools/check-editor-bundle.mjs', import.meta.url);
const lockfile = new URL('../../package-lock.json', import.meta.url);
const packageFile = new URL('../../package.json', import.meta.url);

function fixture(t, { installed, bundled }) {
  const root = mkdtempSync(join(tmpdir(), 'cbm-editor-bundle-'));
  t.after(() => rmSync(root, { recursive: true }));
  const tools = join(root, 'tools');
  const editor = join(root, 'node_modules', 'monaco-editor');
  const module = join(editor, 'esm', 'vs', 'base', 'browser', 'dompurify', 'dompurify.js');
  mkdirSync(tools);
  mkdirSync(dirname(module), { recursive: true });
  const runner = join(tools, 'check-editor-bundle.mjs');
  copyFileSync(script, runner);

  const lock = JSON.parse(readFileSync(lockfile, 'utf8'));
  const monaco = lock.packages['node_modules/monaco-editor'];
  assert.ok(monaco.dependencies.dompurify);
  lock.packages['node_modules/dompurify'] = { version: '0.0.0' };
  writeFileSync(join(root, 'package-lock.json'), JSON.stringify(lock));
  writeFileSync(join(editor, 'package.json'), JSON.stringify({ version: installed ?? monaco.version }));
  const text = bundled === null ? '/* Sanitizer module */' :
    `/*! @license DOMPurify ${bundled ?? monaco.dependencies.dompurify} */`;
  writeFileSync(module, text);

  const result = spawnSync(process.execPath, [runner], { encoding: 'utf8', cwd: tmpdir() });
  assert.ifError(result.error);
  return result;
}

test('the production frontend build runs the embedded editor check first', () => {
  const manifest = JSON.parse(readFileSync(packageFile, 'utf8'));
  assert.match(manifest.scripts.build, /^node tools\/check-editor-bundle\.mjs\s*&&\s*/);
});

test('the guard accepts the locked embedded version even if the hoisted version differs', (t) => {
  const result = fixture(t, {});
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /Verified Monaco .* and its bundled DOMPurify/);
});

test('the guard rejects a bundled version that differs from the lock', (t) => {
  const result = fixture(t, { bundled: '0.0.0' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Monaco bundles DOMPurify 0\.0\.0, but the lockfile specifies/);
});

test('the guard rejects an unrecognizable version marker', (t) => {
  const result = fixture(t, { bundled: null });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /no recognizable version/);
});

test('the guard rejects a stale installed editor even if its embedded version matches', (t) => {
  const result = fixture(t, { installed: '0.0.0' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Monaco 0\.0\.0 is installed, but the lockfile specifies/);
});
