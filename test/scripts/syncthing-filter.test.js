// Unit test of the workflow's "Syncthing: notes after idle" code node: which synced
// notes become triage jobs. Runs the node's own code from the built workflow
// with n8n's helpers stubbed. Node only (test/run-n8n.sh runs it in the pinned
// n8n image).
//
//   node test/scripts/syncthing-filter.test.js n8n/workflows/vault-loop.json
const fs = require('fs');
const wf = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const node = wf.nodes.find((n) => n.name === 'Syncthing: notes after idle');
let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('PASS  ' + name); } else { fail++; console.log('FAIL  ' + name); } };
if (!node) { console.log('FAIL  node "Syncthing: notes after idle" not found'); process.exit(1); }

function run(items) {
  const statics = {};
  const events = items.map((item, i) => ({ id: i + 1, type: 'ItemFinished', data: { folder: 'vault', item, type: 'file', action: 'update' } }));
  events.push({ id: 99, type: 'FolderSummary', data: { folder: 'vault', summary: { state: 'idle', needTotalItems: 0 } } });
  const fn = new Function('$getWorkflowStaticData', '$', '$input', node.parameters.jsCode);
  const out = fn(() => statics, () => ({ first: () => ({ json: { folder: 'vault' } }) }), { all: () => events.map((json) => ({ json })) });
  return out.map((o) => o.json.ref).sort();
}

const refs = run([
  'Improvements/Improvements.md', 'Errors/errors.md', 'Wishlist/Wishlist.md', 'Housekeeping/Housekeeping.md',
  'Improvements/Faster scan.md', 'Errors/Login 500.md', 'Wishlist/News/News.md', 'Wishlist/News/Plan.md',
  'Discussions/Discussions.md', 'Discussions/Talk.md',
]);
check('the four folder index notes (any case) queue nothing',
  !refs.some((r) => /^(Improvements\/Improvements|Errors\/errors|Wishlist\/Wishlist|Housekeeping\/Housekeeping)\.md$/.test(r)));
check('ticket notes still queue triage, also one named after its subfolder',
  ['Errors/Login 500.md', 'Improvements/Faster scan.md', 'Wishlist/News/News.md', 'Wishlist/News/Plan.md'].every((r) => refs.includes(r)));
check('notes outside the ticket folders queue nothing', !refs.some((r) => r.startsWith('Discussions/')));
check('exactly the four ticket notes', refs.length === 4);

console.log(`syncthing filter: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
