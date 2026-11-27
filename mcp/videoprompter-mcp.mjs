#!/usr/bin/env node
// This built-ins-only shim is copied into each app on purpose.
import { createInterface } from 'node:readline';
import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const bundled = resolve(dirname(fileURLToPath(import.meta.url)), '../../Helpers/videoprompter');
const cli = process.env.VIDEOPROMPTER_CLI || (existsSync(bundled) ? bundled : 'videoprompter');
const options = process.argv.slice(2);
// Matches ControlProtocol.maxResponseBytes, including JSON escape expansion.
const run = args => new Promise(resolve => {
  const child = execFile(cli, args, { timeout: 45000, maxBuffer: 128 * 1024 * 1024 }, (error, stdout, stderr) => resolve({ error, stdout, stderr }));
  child.stdin.end();
});
const start = await run(['mcp-manifest']);
let manifest;
try {
  if (start.error) throw start.error;
  manifest = JSON.parse(start.stdout);
  if (!Array.isArray(manifest.tools)) throw new Error('Manifest lacks tools');
} catch (error) { console.error(`Cannot read CLI manifest: ${error.message}`); process.exit(1); }
const send = value => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...value }) + '\n');
const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);
const argvFor = (tool, args) => {
  const argv = [...options, ...tool.command];
  for (const [key, value] of Object.entries(args)) {
    if (typeof value === 'boolean') { if (value) argv.push(`--${key}`); }
    else argv.push(`--${key}=${String(value)}`);
  }
  return [...argv, '--json'];
};

// MCP 2026-07-28 beside initialize: a request is modern when it is server/discover or its _meta names either
// key below; it is then answered statelessly and needs both keys. The legacy path is unchanged.
const MODERN = '2026-07-28', VERSION_KEY = 'io.modelcontextprotocol/protocolVersion', CAPS_KEY = 'io.modelcontextprotocol/clientCapabilities';
const INSTRUCTIONS = 'Video Prompter is a Mac teleprompter. These tools drive the running app through its videoprompter CLI; results show in the app at once and never take focus unless show is true. Start with status; script_list gives script ids. When several agents share the app, pass a script id to present rather than relying on the selection. Pass requestId to create, import, duplicate, folder_create, preset_save, passage steps and record_start so a retry returns the first result instead of acting again. script_delete needs yes:true and moves the script to Recently Deleted, where script_restore brings it back. Results are {ok, result} or {ok:false, error:{code, message}}: agent_not_running or connection means the app is not answering; presenter_editing, script_presented and recording_active mean the action was refused to protect work.';
const OUTPUT = { type: 'object', properties: { ok: { type: 'boolean' }, result: { type: 'object' }, error: { type: 'object', properties: { code: { type: 'string' }, message: { type: 'string' } }, required: ['code', 'message'] } }, required: ['ok'] };
const modernTools = manifest.tools.map(({ command, ...tool }) => ({ ...tool, ...manifest.about?.[tool.name], outputSchema: OUTPUT }));
const serverInfo = { 'io.modelcontextprotocol/serverInfo': manifest.serverInfo };
const complete = value => ({ resultType: 'complete', ...value, _meta: serverInfo });
const uncached = { ttlMs: 0, cacheScope: 'private' };
/** The first argument the tool's schema rejects, as a sentence, or undefined. */
function invalidArgument(tool, args) {
  const { properties, required = [] } = tool.inputSchema;
  for (const key of required) if (!Object.hasOwn(args, key)) return `Missing required argument ${key}.`;
  for (const [key, value] of Object.entries(args)) {
    const p = properties[key];
    if (!p) return `Unknown argument ${key}.`;
    const type = p.type === 'integer' ? 'number' : p.type;
    if (typeof value !== type || (p.type === 'integer' && !Number.isSafeInteger(value)) || (type === 'number' && !Number.isFinite(value))) return `Argument ${key} must be ${p.type === 'integer' ? 'an integer' : `a ${p.type}`}.`;
    if (p.enum && !p.enum.includes(value)) return `Argument ${key} must be one of ${p.enum.join(', ')}.`;
    if ((p.minimum !== undefined && value < p.minimum) || (p.maximum !== undefined && value > p.maximum)) return `Argument ${key} must be from ${p.minimum} to ${p.maximum}.`;
  }
}
async function modern(id, method, params) {
  const fail = (code, message, data) => send({ id, error: { code, message, ...(data && { data }) } });
  const meta = isObject(params?._meta) ? params._meta : {};
  if (typeof meta[VERSION_KEY] !== 'string') return fail(-32602, `Missing _meta ${VERSION_KEY}`);
  if (meta[VERSION_KEY] !== MODERN) return fail(-32022, 'Unsupported protocol version', { supported: [MODERN], requested: meta[VERSION_KEY] });
  if (!isObject(meta[CAPS_KEY])) return fail(-32602, `Missing _meta ${CAPS_KEY}`);
  const result = value => send({ id, result: complete(value) });
  if (method === 'server/discover') return result({ ...uncached, supportedVersions: [MODERN], capabilities: { tools: {} }, instructions: INSTRUCTIONS });
  if (method === 'tools/list') return result({ ...uncached, tools: modernTools });
  if (method !== 'tools/call') return fail(-32601, 'Method not found');
  const tool = manifest.tools.find(tool => tool.name === params.name);
  // Only an absent arguments key means {}; null, arrays and scalars are refused before the CLI runs.
  const args = Object.hasOwn(params, 'arguments') ? params.arguments : {};
  if (!tool || !isObject(args)) return fail(-32602, tool ? 'Tool arguments must be an object' : `Unknown tool ${params.name}; tools/list names them`);
  const problem = invalidArgument(tool, args);
  if (problem) {
    const error = { ok: false, error: { code: 'invalid_params', message: `${problem} See the ${tool.name} inputSchema in tools/list, then call again.` } };
    return result({ content: [{ type: 'text', text: JSON.stringify(error) }], structuredContent: error, isError: true });
  }
  const reply = await run(argvFor(tool, args));
  let value;
  try { value = JSON.parse(reply.stdout); } catch {}
  if (!isObject(value) || typeof value.ok !== 'boolean') value = { ok: false, error: { code: 'cli_failed', message: (reply.stderr.trim() || reply.error?.message || 'The videoprompter CLI gave no JSON reply.').slice(0, 2000) } };
  result({ content: [{ type: 'text', text: JSON.stringify(value) }], structuredContent: value, isError: Boolean(reply.error) || value.ok !== true });
}
async function handle(line) {
  let request;
  try { request = JSON.parse(line); } catch { send({ id: null, error: { code: -32700, message: 'Parse error' } }); return; }
  if (!request || request.jsonrpc !== '2.0' || typeof request.method !== 'string' || (Object.hasOwn(request, 'id') && !['string', 'number'].includes(typeof request.id))) { send({ id: ['string', 'number'].includes(typeof request?.id) ? request.id : null, error: { code: -32600, message: 'Invalid request' } }); return; }
  if (!Object.hasOwn(request, 'id')) return;
  const id = request.id;
  const meta = isObject(request.params) && isObject(request.params._meta) ? request.params._meta : null;
  if (request.method === 'server/discover' || (meta && (Object.hasOwn(meta, VERSION_KEY) || Object.hasOwn(meta, CAPS_KEY)))) { await modern(id, request.method, isObject(request.params) ? request.params : {}); return; }
  const result = value => send({ id, result: value });
  switch (request.method) {
    case 'initialize': result({ protocolVersion: request.params?.protocolVersion === '2025-11-25' ? '2025-11-25' : '2025-06-18', capabilities: { tools: { listChanged: false } }, serverInfo: manifest.serverInfo }); break;
    case 'ping': result({}); break;
    case 'tools/list': result({ tools: manifest.tools.map(({ command, ...tool }) => tool) }); break;
    case 'tools/call': {
      const tool = manifest.tools.find(tool => tool.name === request.params?.name);
      if (!tool) { result({ content: [{ type: 'text', text: 'Unknown tool' }], isError: true }); break; }
      const args = request.params?.arguments ?? {};
      if (typeof args !== 'object' || args === null || Array.isArray(args) || Object.entries(args).some(([key, value]) => !Object.hasOwn(tool.inputSchema.properties, key) || !['string', 'number', 'boolean'].includes(typeof value))) {
        result({ content: [{ type: 'text', text: 'Invalid tool arguments' }], isError: true }); break;
      }
      const reply = await run(argvFor(tool, args));
      result({ content: [{ type: 'text', text: reply.stdout.trim() || reply.stderr.trim() || reply.error?.message || '' }], isError: Boolean(reply.error) });
      break;
    }
    default: send({ id, error: { code: -32601, message: 'Method not found' } });
  }
}
// Keep creation requests in arrival order; app requestId handles deliberate retries.
const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const line of input) { try { await handle(line); } catch (error) { console.error(error.message); send({ id: null, error: { code: -32603, message: 'Internal error' } }); } }
