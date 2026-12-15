#!/usr/bin/env node
// Validate CloudEvents against the vendored ai-team JSON Schemas (2020-12) with
// ajv + ajv-formats, pinned by scripts/mn56-event-schema/package-lock.json.
// "format" is an assertion, as in the ai-team contract checks. Strict mode stays on
// (unknown keywords fail) except strictTypes and strictRequired, schema-style lints
// the contracts do not follow (allOf with sibling properties, if/then "required").
//
//   node scripts/mn56-event-schema.mjs NODE_MODULES SCHEMA_DIR validate < events.ndjson
//     Each line is one event. Its schema is the one whose $id equals the
//     event's dataschema, and that $id must end with ":event:" + type.
//     Prints one SCHEMA FAIL line per failing event (ajv instancePath and
//     keyword of each error) and exits 1 if any event fails.
//   node scripts/mn56-event-schema.mjs NODE_MODULES SCHEMA_DIR examples EXAMPLE_DIR
//     EXAMPLE_DIR/<type>/valid-*.json must pass, invalid-*.json must fail.
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const [modules, schemaDir, mode, examplesDir] = process.argv.slice(2);
if (!modules || !schemaDir || !['validate', 'examples'].includes(mode) || (mode === 'examples' && !examplesDir)) {
  console.error('usage: mn56-event-schema.mjs NODE_MODULES SCHEMA_DIR validate|examples [EXAMPLE_DIR]');
  process.exit(2);
}
const require = createRequire(path.join(path.resolve(modules), 'noop.js'));
const Ajv2020 = require('ajv/dist/2020').default;
const addFormats = require('ajv-formats').default;
const ajv = new Ajv2020({ strict: true, strictTypes: false, strictRequired: false, allErrors: true });
addFormats(ajv);
for (const file of fs.readdirSync(schemaDir).filter((f) => f.endsWith('.schema.json')).sort()) {
  const schema = JSON.parse(fs.readFileSync(path.join(schemaDir, file), 'utf8'));
  // ai-team metadata keywords (x-topic, x-producer, ...) are annotations.
  for (const key of Object.keys(schema)) if (key.startsWith('x-') && !ajv.RULES.keywords[key]) ajv.addKeyword(key);
  ajv.addSchema(schema);
}

const failures = [];
const check = (event, label) => {
  const id = event?.dataschema;
  const validate = typeof id === 'string' && id.endsWith(`:event:${event.type}`) ? ajv.getSchema(id) : undefined;
  if (!validate) return `${label}: no schema for type ${JSON.stringify(event?.type)} / dataschema ${JSON.stringify(id)}`;
  if (validate(event)) return null;
  // One "instancePath=<path> keyword=<keyword> <message>" per ajv error, so a
  // negative check can name the exact rejection it expects.
  const errors = validate.errors.map((e) => `instancePath=${e.instancePath || '/'} keyword=${e.keyword} ${e.message}`);
  return `${label} (${event.type}): ${errors.join('; ')}`;
};

if (mode === 'validate') {
  const lines = fs.readFileSync(0, 'utf8').split('\n').filter((line) => line.trim());
  if (lines.length === 0) failures.push('no events to validate');
  lines.forEach((line, i) => {
    let event;
    try { event = JSON.parse(line); } catch { failures.push(`event ${i + 1}: not JSON`); return; }
    const error = check(event, `event ${event?.id ?? i + 1}`);
    if (error) failures.push(error);
  });
} else {
  let seen = 0;
  for (const type of fs.readdirSync(examplesDir).sort()) {
    for (const file of fs.readdirSync(path.join(examplesDir, type)).sort()) {
      const event = JSON.parse(fs.readFileSync(path.join(examplesDir, type, file), 'utf8'));
      const error = check(event, `${type}/${file}`);
      seen++;
      if (file.startsWith('valid-') && error) failures.push(error);
      if (file.startsWith('invalid-') && !error) failures.push(`${type}/${file}: accepted, expected a schema failure`);
    }
  }
  if (seen === 0) failures.push('no examples found');
  else console.log(`${seen} examples checked`);
}
for (const failure of failures) console.log(`SCHEMA FAIL ${failure}`);
process.exit(failures.length ? 1 : 0);
