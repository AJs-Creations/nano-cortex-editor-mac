#!/usr/bin/env node
'use strict';

// The shared MCP contract (AI assistants, DECISIONS #44): the Electron edition's mcp/ folder is the source of truth;
// this repo keeps a verbatim recursive copy of it in mcp/.
// Change it there first, then copy it here, then implement the change in both editors (mcp/PROTOCOL.md).
//   node scripts/sync-mcp.js                 copy from ../nano-cortex-editor/mcp
//   node scripts/sync-mcp.js <path>          copy from another checkout (its root or its mcp/ folder)
//   node scripts/sync-mcp.js --check [path]  exit 1 (and list differences) when mcp/ differs from the source

const fs = require('fs');
const path = require('path');

const repo = path.resolve(__dirname, '..');
const target = path.join(repo, 'mcp');

const args = process.argv.slice(2);
let check = false;
const positional = [];
for (const arg of args) {
  if (arg === '--check') {
    check = true;
  } else if (arg.startsWith('--')) {
    console.error(`sync-mcp: unknown flag "${arg}" (expected --check [path])`);
    process.exit(2);
  } else {
    positional.push(arg);
  }
}
if (positional.length > 1) {
  console.error(`sync-mcp: unexpected extra arguments: ${positional.slice(1).join(' ')} (expected at most one path)`);
  process.exit(2);
}
const given = positional[0];

function lstatOrNull(p) {
  try {
    return fs.lstatSync(p);
  } catch (err) {
    if (err && err.code === 'ENOENT') return null;
    throw err;
  }
}

function assertRealDirectory(dir, label, { allowMissing = false } = {}) {
  const st = lstatOrNull(dir);
  if (!st) {
    if (allowMissing) return false;
    console.error(`sync-mcp: ${label} does not exist: ${dir}`);
    process.exit(2);
  }
  if (st.isSymbolicLink()) {
    console.error(`sync-mcp: refusing symlink for ${label}: ${dir}`);
    process.exit(2);
  }
  if (!st.isDirectory()) {
    console.error(`sync-mcp: refusing non-directory for ${label}: ${dir}`);
    process.exit(2);
  }
  return true;
}

function listFilesRecursive(root, label, current = root) {
  if (!assertRealDirectory(current, label, { allowMissing: current === root })) return [];
  const entries = fs.readdirSync(current, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    const full = path.join(current, entry.name);
    const rel = path.relative(root, full).split(path.sep).join('/');
    const st = fs.lstatSync(full);
    if (st.isSymbolicLink()) {
      console.error(`sync-mcp: refusing symlink in ${label}: ${rel}`);
      process.exit(2);
    }
    if (entry.name === '.DS_Store' && st.isFile()) continue;
    if (st.isDirectory()) {
      files.push(...listFilesRecursive(root, label, full));
    } else if (st.isFile()) {
      files.push(rel);
    } else {
      console.error(`sync-mcp: refusing non-regular file in ${label}: ${rel}`);
      process.exit(2);
    }
  }
  return files.sort();
}

function filesEqual(a, b) {
  const stA = lstatOrNull(a);
  const stB = lstatOrNull(b);
  if (!stA || !stB || !stA.isFile() || !stB.isFile()) return false;
  return fs.readFileSync(a).equals(fs.readFileSync(b));
}

function diffDirs(srcDir, dstDir) {
  const srcFiles = listFilesRecursive(srcDir, `source (${srcDir})`);
  const dstFiles = listFilesRecursive(dstDir, `target (${dstDir})`);
  const srcSet = new Set(srcFiles);
  const dstSet = new Set(dstFiles);
  const missing = srcFiles.filter((rel) => !dstSet.has(rel));
  const extra = dstFiles.filter((rel) => !srcSet.has(rel));
  const modified = srcFiles.filter((rel) => dstSet.has(rel) && !filesEqual(path.join(srcDir, rel), path.join(dstDir, rel)));
  const all = Array.from(new Set([...missing, ...extra, ...modified])).sort();
  return { srcFiles, dstFiles, missing, extra, modified, all };
}

function pruneEmptyDirs(root, current = root) {
  const st = lstatOrNull(current);
  if (!st || st.isSymbolicLink() || !st.isDirectory()) return;
  for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
    const full = path.join(current, entry.name);
    const child = lstatOrNull(full);
    if (!child || child.isSymbolicLink() || !child.isDirectory()) continue;
    pruneEmptyDirs(root, full);
    if (fs.readdirSync(full).length === 0) fs.rmdirSync(full);
  }
}

function formatDiffSummary(diff) {
  const parts = [];
  if (diff.missing.length) parts.push(`missing: ${diff.missing.join(', ')}`);
  if (diff.extra.length) parts.push(`extra: ${diff.extra.join(', ')}`);
  if (diff.modified.length) parts.push(`modified: ${diff.modified.join(', ')}`);
  return parts.join('; ');
}

function resolveSource(rawPath) {
  let source = path.resolve(rawPath);
  const nestedMcp = path.join(source, 'mcp');
  const nestedSt = lstatOrNull(nestedMcp);
  if (nestedSt && nestedSt.isSymbolicLink()) {
    console.error(`sync-mcp: refusing symlink for source mcp/: ${nestedMcp}`);
    process.exit(2);
  }
  if (nestedSt && nestedSt.isDirectory()) {
    const nestedTools = lstatOrNull(path.join(nestedMcp, 'tools.json'));
    if (nestedTools && nestedTools.isSymbolicLink()) {
      console.error(`sync-mcp: refusing symlink in source: tools.json`);
      process.exit(2);
    }
    if (nestedTools && nestedTools.isFile()) {
      source = nestedMcp;
    }
  }
  assertRealDirectory(source, `source (${source})`);
  const toolsSt = lstatOrNull(path.join(source, 'tools.json'));
  if (toolsSt && toolsSt.isSymbolicLink()) {
    console.error(`sync-mcp: refusing symlink in source (${source}): tools.json`);
    process.exit(2);
  }
  if (!toolsSt || !toolsSt.isFile()) {
    return null;
  }
  return source;
}

const rawSource = given || path.join(repo, '..', 'nano-cortex-editor');
const source = resolveSource(rawSource);
if (!source) {
  console.error(
    `sync-mcp: no tools.json in ${path.resolve(rawSource)} ` +
      `(pass the Electron checkout or its mcp/ folder)`
  );
  process.exit(2);
}

// Verify target mcp/ itself is not a symlink (even if broken) before diffing or modifying.
assertRealDirectory(target, `target (${target})`, { allowMissing: true });

const diff = diffDirs(source, target);

if (check) {
  if (diff.all.length) {
    console.error(
      `sync-mcp: mcp/ differs from ${source} (${formatDiffSummary(diff)}). ` +
        `Run node scripts/sync-mcp.js${given ? ' ' + given : ''}.`
    );
    process.exit(1);
  }
  console.log(`sync-mcp: mcp/ matches ${source} (${diff.srcFiles.length} files)`);
  process.exit(0);
}

const targetExists = lstatOrNull(target) !== null;
const sameDir = targetExists && fs.realpathSync(source) === fs.realpathSync(target);
if (!sameDir) {
  assertRealDirectory(target, `target (${target})`, { allowMissing: true });
  const srcSet = new Set(diff.srcFiles);
  fs.mkdirSync(target, { recursive: true });
  assertRealDirectory(target, `target (${target})`);
  for (const rel of diff.srcFiles) {
    const dst = path.join(target, rel);
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    const existingDst = lstatOrNull(dst);
    if (existingDst && (existingDst.isSymbolicLink() || !existingDst.isFile())) {
      console.error(`sync-mcp: refusing to overwrite non-regular file in target: ${rel}`);
      process.exit(2);
    }
    fs.copyFileSync(path.join(source, rel), dst);
  }
  for (const rel of diff.dstFiles) {
    if (!srcSet.has(rel)) {
      const dst = path.join(target, rel);
      const existingDst = lstatOrNull(dst);
      if (existingDst && existingDst.isSymbolicLink()) {
        console.error(`sync-mcp: refusing to delete symlink in target: ${rel}`);
        process.exit(2);
      }
      if (existingDst && existingDst.isFile()) {
        fs.unlinkSync(dst);
      }
    }
  }
  pruneEmptyDirs(target);
}

console.log(
  diff.all.length
    ? `sync-mcp: synced ${diff.srcFiles.length} files from ${source} (${formatDiffSummary(diff)})`
    : `sync-mcp: mcp/ was already up to date with ${source} (${diff.srcFiles.length} files)`
);
