#!/usr/bin/env node
'use strict';

// The shared nano-preset / nano-backup format specification (format/FORMAT.md):
// the Electron edition's format/ folder is the source of truth; this repo keeps a
// verbatim copy in format/ and bundles the 3 runtime schema/table files in
// NanoCore/Sources/NanoCore/Resources/format/.
//
//   node scripts/sync-format.js                 copy from ../nano-cortex-editor/format -> format/ & Resources/format/
//   node scripts/sync-format.js <path>          copy from another checkout (its root or its format/ folder)
//   node scripts/sync-format.js --bundled-only  refresh NanoCore/Sources/NanoCore/Resources/format/ from format/
//   node scripts/sync-format.js --check         verify Resources/format/ matches format/ (standalone, CI-safe)
//   node scripts/sync-format.js --check <path>  also verify format/ matches <path> recursively

const fs = require('fs');
const path = require('path');

const BUNDLED_FILES = ['preset.schema.json', 'backup.schema.json', 'effects.json'];
const repo = path.resolve(__dirname, '..');
const formatDir = path.join(repo, 'format');
const bundledDir = path.join(repo, 'NanoCore', 'Sources', 'NanoCore', 'Resources', 'format');

const args = process.argv.slice(2);
const check = args.includes('--check');
const bundledOnly = args.includes('--bundled-only');
const given = args.find((a) => !a.startsWith('--'));

function listFilesRecursive(root, current = root) {
  if (!fs.existsSync(current)) return [];
  const entries = fs.readdirSync(current, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    if (entry.name === '.DS_Store') continue;
    const full = path.join(current, entry.name);
    if (entry.isDirectory()) {
      files.push(...listFilesRecursive(root, full));
    } else if (entry.isFile()) {
      files.push(path.relative(root, full).split(path.sep).join('/'));
    }
  }
  return files.sort();
}

function filesEqual(a, b) {
  if (!fs.existsSync(a) || !fs.existsSync(b)) return false;
  return fs.readFileSync(a).equals(fs.readFileSync(b));
}

function diffDirs(srcDir, dstDir) {
  const srcFiles = listFilesRecursive(srcDir);
  const dstFiles = listFilesRecursive(dstDir);
  const all = Array.from(new Set([...srcFiles, ...dstFiles])).sort();
  return all.filter((rel) => {
    const inSrc = srcFiles.includes(rel);
    const inDst = dstFiles.includes(rel);
    if (!inSrc || !inDst) return true;
    return !filesEqual(path.join(srcDir, rel), path.join(dstDir, rel));
  });
}

function diffBundled() {
  return BUNDLED_FILES.filter((f) => !filesEqual(path.join(formatDir, f), path.join(bundledDir, f)));
}

function resolveSource(rawPath) {
  let source = path.resolve(rawPath);
  if (fs.existsSync(path.join(source, 'format', 'preset.schema.json'))) {
    source = path.join(source, 'format');
  }
  if (!fs.existsSync(path.join(source, 'preset.schema.json'))) {
    return null;
  }
  return source;
}

if (check) {
  let failed = false;

  if (given) {
    const source = resolveSource(given);
    if (!source) {
      console.error(`sync-format: no preset.schema.json in ${path.resolve(given)} (pass the Electron checkout or its format/ folder)`);
      process.exit(2);
    }
    if (path.resolve(source) !== path.resolve(formatDir)) {
      const formatDiffs = diffDirs(source, formatDir);
      if (formatDiffs.length) {
        console.error(`sync-format: format/ differs from ${source}: ${formatDiffs.join(', ')}. Run node scripts/sync-format.js ${given}.`);
        failed = true;
      } else {
        console.log(`sync-format: format/ matches ${source} (${listFilesRecursive(formatDir).length} files)`);
      }
    }
  }

  const bundledDiffs = diffBundled();
  if (bundledDiffs.length) {
    console.error(`sync-format: Resources/format/ differs from format/: ${bundledDiffs.join(', ')}. Run node scripts/sync-format.js --bundled-only.`);
    failed = true;
  } else {
    console.log(`sync-format: Resources/format/ matches format/ (${BUNDLED_FILES.length} files)`);
  }

  process.exit(failed ? 1 : 0);
}

if (bundledOnly) {
  if (!fs.existsSync(path.join(formatDir, 'preset.schema.json'))) {
    console.error(`sync-format: no preset.schema.json in ${formatDir}`);
    process.exit(2);
  }
  const changed = diffBundled();
  fs.mkdirSync(bundledDir, { recursive: true });
  for (const f of BUNDLED_FILES) {
    fs.copyFileSync(path.join(formatDir, f), path.join(bundledDir, f));
  }
  console.log(
    changed.length
      ? `sync-format: updated Resources/format/ (${BUNDLED_FILES.length} files); changed: ${changed.join(', ')}`
      : `sync-format: Resources/format/ was already up to date with format/`
  );
  process.exit(0);
}

const source = resolveSource(given || path.join(repo, '..', 'nano-cortex-editor'));
if (!source) {
  console.error(
    `sync-format: no preset.schema.json in ${path.resolve(given || path.join(repo, '..', 'nano-cortex-editor'))} ` +
      `(pass the Electron checkout, its format/ folder, --bundled-only, or --check)`
  );
  process.exit(2);
}

let formatChanged = [];
if (path.resolve(source) !== path.resolve(formatDir)) {
  const srcFiles = listFilesRecursive(source);
  const dstFiles = listFilesRecursive(formatDir);
  formatChanged = diffDirs(source, formatDir);

  fs.mkdirSync(formatDir, { recursive: true });
  for (const rel of srcFiles) {
    const dst = path.join(formatDir, rel);
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    fs.copyFileSync(path.join(source, rel), dst);
  }
  for (const rel of dstFiles) {
    if (!srcFiles.includes(rel)) {
      fs.unlinkSync(path.join(formatDir, rel));
    }
  }
}

const bundledChanged = diffBundled();
fs.mkdirSync(bundledDir, { recursive: true });
for (const f of BUNDLED_FILES) {
  fs.copyFileSync(path.join(formatDir, f), path.join(bundledDir, f));
}

const parts = [];
if (formatChanged.length) parts.push(`format/ changed: ${formatChanged.join(', ')}`);
if (bundledChanged.length) parts.push(`Resources/format/ changed: ${bundledChanged.join(', ')}`);
console.log(parts.length ? `sync-format: synced from ${source}; ${parts.join('; ')}` : `sync-format: already up to date with ${source}`);
