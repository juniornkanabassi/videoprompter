#!/bin/zsh
set -euo pipefail
ROOT="${0:A:h}"
WORK=$(mktemp -d /private/tmp/vpmcp.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/cli" <<'JS'
#!/usr/bin/env node
if (process.argv[2] === 'mcp-manifest') {
 console.log(JSON.stringify({serverInfo:{name:'fake',version:'1.0.0'},tools:[{name:'status',description:'Status',command:['status'],inputSchema:{type:'object',properties:{path:{type:'string'},show:{type:'boolean'}}}},{name:'fail',description:'Fail',command:['fail'],inputSchema:{type:'object',properties:{}}},{name:'settings_set',description:'Settings',command:['settings','set'],inputSchema:{type:'object',properties:{speed:{type:'integer'},textSize:{type:'integer'}}}},{name:'record_start',description:'Record',command:['record','start'],inputSchema:{type:'object',properties:{yes:{type:'boolean'}},required:['yes']}}]}));
} else { if(process.env.VP_CALLS) require('fs').appendFileSync(process.env.VP_CALLS,'x\n'); console.log(JSON.stringify(process.argv.slice(2))); if(process.argv.includes('fail')) process.exitCode=1; }
JS
chmod +x "$WORK/cli"
cat > "$WORK/input" <<'JSON'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"status","arguments":{"path":"a b;$(touch unwanted)","show":true}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fail"}}
{"jsonrpc":"2.0","id":5,"method":"ping"}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"settings_set","arguments":{"speed":150,"textSize":60}}}
{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"record_start","arguments":{"yes":false}}}
{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"settings_set","arguments":{"colour":"#fff"}}}
{"jsonrpc":"2.0","id":{},"method":"ping"}
JSON
VIDEOPROMPTER_CLI="$WORK/cli" node "$ROOT/videoprompter-mcp.mjs" --data-directory /tmp/isolated < "$WORK/input" > "$WORK/output"
node --input-type=module - "$WORK/output" <<'JS'
import assert from 'node:assert/strict'; import fs from 'node:fs';
const r=fs.readFileSync(process.argv[2],'utf8').trim().split('\n').map(JSON.parse);
assert.deepEqual(r.map(x=>x.id),[1,2,3,4,5,6,7,8,null]);
assert.equal(r[0].result.protocolVersion,'2025-06-18');
assert.deepEqual(r[1].result.tools.map(t=>t.name),['status','fail','settings_set','record_start']);
assert.ok(r[1].result.tools.every(t=>!('command' in t)));
assert.deepEqual(JSON.parse(r[2].result.content[0].text),['--data-directory','/tmp/isolated','status','--path=a b;$(touch unwanted)','--show','--json']);
assert.equal(r[2].result.isError,false); assert.equal(r[3].result.isError,true); assert.deepEqual(r[4].result,{});
// Numbers pass as --name=value; a false boolean is left out, so the CLI itself refuses a missing --yes.
assert.deepEqual(JSON.parse(r[5].result.content[0].text),['--data-directory','/tmp/isolated','settings','set','--speed=150','--textSize=60','--json']);
assert.deepEqual(JSON.parse(r[6].result.content[0].text),['--data-directory','/tmp/isolated','record','start','--json']);
assert.equal(r[7].result.isError,true); assert.equal(r[7].result.content[0].text,'Invalid tool arguments');
assert.equal(r[8].error.code,-32600);
console.log('MCP check passed (initialize, list, argv, numbers, booleans, failures, ping, invalid id).');
JS
# MCP 2026-07-28 beside initialize. Every request below except the valid calls must leave the CLI unrun.
cat > "$WORK/modern" <<'JSON'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}
{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"status","arguments":{},"_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"status","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"status","arguments":null,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"status","arguments":[],"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"status","arguments":"x","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"nope","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"settings_set","arguments":{"speed":1.5},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"record_start","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":12,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"1900-01-01","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":13,"method":"server/discover"}
{"jsonrpc":"2.0","id":14,"method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"1.0","id":"old","method":"ping"}
{"jsonrpc":"2.0","id":20,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":21,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"status","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"fail","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
JSON
: > "$WORK/calls"
VIDEOPROMPTER_CLI="$WORK/cli" VP_CALLS="$WORK/calls" node "$ROOT/videoprompter-mcp.mjs" < "$WORK/modern" > "$WORK/modern-output"
node --input-type=module - "$WORK/modern-output" "$WORK/calls" <<'JS'
import assert from 'node:assert/strict'; import fs from 'node:fs';
const r=Object.fromEntries(fs.readFileSync(process.argv[2],'utf8').trim().split('\n').map(JSON.parse).map(x=>[x.id,x]));
assert.equal(r[1].result.protocolVersion,'2025-11-25'); assert.equal(r[2].result.protocolVersion,'2025-06-18');
// Either modern key makes a request modern, and then both are required: never legacy, never the CLI.
for (const id of [3,4,5,6,7,8,9]) assert.equal(r[id].error?.code,-32602,`request ${id}`);
assert.equal(r[10].result.isError,true); assert.equal(r[10].result.structuredContent.error.code,'invalid_params');
assert.match(r[10].result.content[0].text,/speed must be an integer/);
assert.match(r[11].result.structuredContent.error.message,/Missing required argument yes/);
assert.equal(r[12].error.code,-32022); assert.deepEqual(r[12].error.data,{supported:['2026-07-28'],requested:'1900-01-01'});
assert.equal(r[13].error.code,-32602); assert.equal(r[14].error.code,-32601);
// Legacy error replies stay byte-identical to 3.0.0: an invalid request is answered with id null.
assert.equal(r['null'].error.code,-32600); assert.equal(r.old,undefined);
assert.equal(fs.readFileSync(process.argv[3],'utf8'),'x\nx\n','only the two valid calls reached the CLI');
const info={'io.modelcontextprotocol/serverInfo':{name:'fake',version:'1.0.0'}};
assert.equal(r[20].result.resultType,'complete'); assert.deepEqual(r[20].result._meta,info);
assert.deepEqual(r[20].result.supportedVersions,['2026-07-28']); assert.equal(r[20].result.ttlMs,0); assert.equal(r[20].result.cacheScope,'private');
assert.deepEqual(r[21].result.tools.map(t=>t.name),['status','fail','settings_set','record_start']);
assert.ok(r[21].result.tools.every(t=>!('command' in t)&&t.outputSchema));
// An absent arguments key means {}; a CLI failure stays isError with an envelope.
assert.equal(r[22].result.isError,true); assert.equal(r[22].result.structuredContent.ok,false); assert.equal(r[22].result.structuredContent.error.code,'cli_failed');
assert.equal(r[23].result.isError,true);
for (const id of [22,23]) assert.equal(r[id].result.content[0].text,JSON.stringify(r[id].result.structuredContent));
console.log('Modern MCP check passed (both legacy eras, routing on either key, null/array/scalar arguments, schema errors, versions, discovery, legacy invalid-request reply).');
JS
