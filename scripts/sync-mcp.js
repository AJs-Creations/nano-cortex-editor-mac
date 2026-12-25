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
const check = args.includes('--check');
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
  const srcSet = new Set(srcFiles);
  const dstSet = new Set(dstFiles);
  const missing = srcFiles.filter((rel) => !dstSet.has(rel));
  const extra = dstFiles.filter((rel) => !srcSet.has(rel));
  const modified = srcFiles.filter((rel) => dstSet.has(rel) && !filesEqual(path.join(srcDir, rel), path.join(dstDir, rel)));
  const all = Array.from(new Set([...missing, ...extra, ...modified])).sort();
  return { srcFiles, dstFiles, missing, extra, modified, all };
}

function pruneEmptyDirs(root, current = root) {
  if (!fs.existsSync(current)) return;
  for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const full = path.join(current, entry.name);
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
  if (fs.existsSync(path.join(source, 'mcp', 'tools.json'))) {
    source = path.join(source, 'mcp');
  }
  if (!fs.existsSync(path.join(source, 'tools.json'))) {
    return null;
  }
  return source;
}

const source = resolveSource(given || path.join(repo, '..', 'nano-cortex-editor'));
if (!source) {
  console.error(
    `sync-mcp: no tools.json in ${path.resolve(given || path.join(repo, '..', 'nano-cortex-editor'))} ` +
      `(pass the Electron checkout or its mcp/ folder)`
  );
  process.exit(2);
}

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

if (path.resolve(source) !== path.resolve(target)) {
  const srcSet = new Set(diff.srcFiles);
  fs.mkdirSync(target, { recursive: true });
  for (const rel of diff.srcFiles) {
    const dst = path.join(target, rel);
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    fs.copyFileSync(path.join(source, rel), dst);
  }
  for (const rel of diff.dstFiles) {
    if (!srcSet.has(rel)) {
      fs.unlinkSync(path.join(target, rel));
    }
  }
  pruneEmptyDirs(target);
}

console.log(
  diff.all.length
    ? `sync-mcp: synced ${diff.srcFiles.length} files from ${source} (${formatDiffSummary(diff)})`
    : `sync-mcp: mcp/ was already up to date with ${source} (${diff.srcFiles.length} files)`
);
