// Structural checks only. This does not render or execute the exported application.
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');
const read = name => fs.readFileSync(path.join(__dirname, name), 'utf8');
const island = (html, type) => JSON.parse(html.match(new RegExp('<script type="__bundler/' + type + '">([\\s\\S]*?)</script>'))[1]);
const original = read('01-original.html'), revised = read('02-revised.html');
const before = island(original, 'template'), after = island(revised, 'template');
assert.equal(after, read('02-revised.source.html'));
assert.deepEqual(island(original, 'manifest'), island(revised, 'manifest'));
for (const id of ['1a', '1b', '1c', '1d', '1e', '1f']) assert(after.includes('id="' + id + '"'));
assert.equal((after.match(/class="work-rail"/g) || []).length, 2);
assert.equal((after.match(/<details\b/g) || []).length, 4);
for (const removed of ['0 network calls', '0 B sent', 'Confidence 0.61', '>0.70<', 'Ask this transcript', 'Local · ANE', '>Summarize</button>', 'FileVault encrypted']) assert(!after.includes(removed), removed);
// Explicitly nested structural elements: compare any inherited anomalies rather than
// claiming the source exporter itself emitted standards-conforming HTML.
function structure(text) {
  text = text.replace(/<(script|style)\b[^>]*>[\s\S]*?<\/\1>/gi, '');
  const stack = [], anomalies = [];
  for (const match of text.matchAll(/<(\/?)(div|aside|section|details)\b[^>]*>/g)) {
    if (!match[1]) stack.push(match[2]);
    else {
      const expected = stack.pop();
      if (expected !== match[2]) anomalies.push([expected, match[2]]);
    }
  }
  return { stack, anomalies };
}
assert.deepEqual(structure(after), structure(before), 'New structural imbalance');
for (const html of [original, revised, read('index.html')]) {
  for (const script of html.matchAll(/<script>([\s\S]*?)<\/script>/g)) new vm.Script(script[1]);
}
new vm.Script(after.match(/<script type="text\/x-dc"[^>]*>([\s\S]*?)<\/script>/)[1]);
console.log('PASS: bundle round-trip, unchanged embedded assets, six screens, two revised rails, four disclosures, removed claims, structural balance and script syntax. Browser rendering remains unverified.');
