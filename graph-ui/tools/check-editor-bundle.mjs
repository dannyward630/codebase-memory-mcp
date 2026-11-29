import { readFileSync } from 'node:fs';

const root = new URL('../', import.meta.url);
const installed = new URL('node_modules/monaco-editor/', root);

try {
  const lock = JSON.parse(readFileSync(new URL('package-lock.json', root), 'utf8'));
  const monaco = lock.packages?.['node_modules/monaco-editor'];
  const expected = monaco?.dependencies?.dompurify;
  const exactVersion = /^[0-9]+\.[0-9]+\.[0-9]+$/;
  if (!exactVersion.test(monaco?.version) || !exactVersion.test(expected)) {
    throw new Error('The lockfile must specify exact Monaco and bundled DOMPurify versions.');
  }

  const metadata = JSON.parse(readFileSync(new URL('package.json', installed), 'utf8'));
  if (metadata.version !== monaco.version) {
    throw new Error(`Monaco ${metadata.version} is installed, but the lockfile specifies ${monaco.version}.`);
  }

  // This is Monaco's own copy. A separately installed DOMPurify is not used here.
  const source = readFileSync(new URL('esm/vs/base/browser/dompurify/dompurify.js', installed), 'utf8');
  const embedded = source.match(/@license\s+DOMPurify\s+([0-9]+\.[0-9]+\.[0-9]+)(?=\s|\*)/)?.[1];
  if (embedded !== expected) {
    throw new Error(`Monaco bundles DOMPurify ${embedded ?? 'with no recognizable version'}, but the lockfile specifies ${expected}.`);
  }

  console.log(`Verified Monaco ${monaco.version} and its bundled DOMPurify ${embedded}.`);
} catch (error) {
  console.error(`Cannot verify the editor bundle. ${error.message}`);
  process.exitCode = 1;
}
