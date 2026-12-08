'use strict';

/* eslint-disable @typescript-eslint/no-require-imports -- This pinned test entry point runs directly as CommonJS. */

const { createHash } = require('node:crypto');
const { readSync, writeSync } = require('node:fs');
const { buildMemoryGalaxy } = require('../../../../src/lib/memory-galaxy.ts');

function readExact(length) {
  const bytes = Buffer.allocUnsafe(length);
  for (let offset = 0; offset < length;) {
    const count = readSync(0, bytes, offset, length - offset, null);
    if (count === 0) throw new Error('truncated frame');
    offset += count;
  }
  return bytes;
}

function readFrame(maximum) {
  const length = readExact(4).readUInt32BE(0);
  if (length < 1 || length > maximum) throw new Error('invalid frame length');
  return readExact(length);
}

function writeFrame(value) {
  const payload = Buffer.from(JSON.stringify(value));
  const frame = Buffer.allocUnsafe(payload.length + 4);
  frame.writeUInt32BE(payload.length, 0);
  payload.copy(frame, 4);
  for (let offset = 0; offset < frame.length;) offset += writeSync(1, frame, offset, frame.length - offset);
}

try {
  const header = JSON.parse(readFrame(4096));
  if (header.v !== 1 || !Number.isSafeInteger(header.bytes) || header.bytes < 1 || header.bytes > 134_217_728
    || header.chunks !== Math.ceil(header.bytes / 32_768) || header.chunks > 4096
    || typeof header.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(header.sha256)) throw new Error('invalid header');
  writeFrame({ ack: 0 });
  const chunks = [];
  for (let index = 0; index < header.chunks; index++) {
    const size = Math.min(32_768, header.bytes - index * 32_768);
    const chunk = readFrame(32_768);
    if (chunk.length !== size) throw new Error('invalid chunk');
    chunks.push(chunk);
    writeFrame({ ack: index + 1 });
  }
  const bytes = Buffer.concat(chunks, header.bytes);
  if (createHash('sha256').update(bytes).digest('hex') !== header.sha256) throw new Error('invalid hash');
  const snapshot = JSON.parse(bytes);
  if (snapshot.version !== 2 || snapshot.layout !== 'markdown'
    || !Array.isArray(snapshot.inventory) || !Array.isArray(snapshot.directories)
    || !Array.isArray(snapshot.documents) || snapshot.inventory.length > 10_000
    || snapshot.documents.length > 10_000) throw new Error('invalid snapshot');
  const reasons = { missing: 0, ambiguous: 0, unsafe: 0 };
  const graph = buildMemoryGalaxy({ inventory: snapshot.inventory, directories: snapshot.directories,
    documents: snapshot.documents, workspaces: [], nativeMarkdown: true, omitExcerpts: true,
    unresolvedReference: reason => { reasons[reason]++; } });
  writeFrame({ version: 1, notes: snapshot.inventory.length, parsed: snapshot.documents.length,
    references: graph.edges.filter(edge => edge.kind === 'reference').length,
    unresolvedLinks: reasons.missing + reasons.ambiguous + reasons.unsafe, reasons });
} catch {
  process.stderr.write('Galaxy cause fixture rejected its input.\n');
  process.exitCode = 1;
}
