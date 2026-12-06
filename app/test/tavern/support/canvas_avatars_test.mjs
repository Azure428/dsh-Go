import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const fixture = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const tag = '<script nonce="n0nce">';
const start = fixture.page.lastIndexOf(tag) + tag.length;
const end = fixture.page.lastIndexOf('</script></body>');
const context = {
  document: { getElementById: () => ({ addEventListener() {} }) },
  setTimeout,
  clearTimeout,
  customElements: { get: () => true },
  IntersectionObserver: class {},
};
context.window = context;
vm.createContext(context);
const run = code => vm.runInContext(code, context);
run(fixture.page.slice(start, end));
for (const command of fixture.current) run(command);
assert.equal(context.getPersonaAvatarPath('current'), 'green');
for (const command of fixture.previous) {
  run(command);
  assert.equal(context.getPersonaAvatarPath('current'), 'green');
}
run(fixture.clear);
assert.equal(context.getPersonaAvatarPath('current'), null);
