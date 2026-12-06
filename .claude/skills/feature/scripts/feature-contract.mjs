#!/usr/bin/env node
// feature-contract.mjs — 피처 계약 정본의 유일한 결정론적 구현(모델 호출 0회).
// 사용: node feature-contract.mjs <command> [options] [paths]
// 종료 코드: 0 성공 / 2 입력 거부(stdout 에 진단 JSON lines {rule, pointer, id?, message}) / 1 내부·환경 오류(stderr)
import fs from 'fs';
import path from 'path';
import crypto from 'crypto';
import { execFileSync } from 'child_process';
import { decode as toonDecode, encode as toonEncode } from './vendor/toon/toon.mjs';

const SCHEMA_VERSION = 1;
const CANON_VERSION = 1;
const CHECKER_VERSION = 1;
const TOON_VERSION = '4.4.0';
const SCHEMA_URL = new URL('../schemas/feature-contract.schema.json', import.meta.url);
const DECODE_OPTS = { strict: true, indentSize: 2 };
const ENCODE_OPTS = { indentSize: 2, delimiter: ',' };
const TIMEOUT_MAX_SEC = 86400;
const REQUIRED_CATEGORIES = new Set(['EXTERNAL_BEHAVIOR', 'API_CONTRACT', 'PERSISTENCE', 'RESPONSIBILITY_PLACEMENT', 'REUSE', 'SECURITY',
  'CONCURRENCY', 'TRANSACTION_LOCK', 'EXECUTION_MODEL', 'ERROR_SEMANTICS', 'IO_COST', 'ABSTRACTION', 'CONTROL_FLOW', 'USER_OR_CONVENTION']);
const PLACEHOLDER = /^(?:TODO|TBD|TBA|FIXME|N\/A|\.{3,}|…|<[^<>]*>)$/i;
const SCHEMA_KEYWORDS = new Set(['type', 'properties', 'required', 'additionalProperties', 'enum', 'const', 'pattern', 'items', 'minItems',
  '$ref', '$defs', 'if', 'then', 'allOf', '$schema', 'title', 'description']);
const SCHEMA_TYPES = new Set(['object', 'array', 'string', 'integer', 'number', 'boolean', 'null']);
const ANSWER_PLACEHOLDER = /^<[^<>]*>$/;
const GAP_KEY = /^([0-9]{2,}-[a-z0-9]+(-[a-z0-9]+)*|review-gap)#[0-9]+(@[0-9]+)?$/;
const ISSUE_KEY = /^[^@\s]+(@[0-9]+)?$/;
const ESCALATION_KEY = /^\S+$/;

class Rejected extends Error {
  constructor(diags) { super('rejected'); this.diags = diags; }
}
class EnvError extends Error {}

const diag = (rule, pointer, message, id) => (id === undefined ? { rule, pointer, message } : { rule, pointer, id, message });
const esc = (k) => String(k).replace(/~/g, '~0').replace(/\//g, '~1');
const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const has = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
const sha256 = (s) => crypto.createHash('sha256').update(s).digest('hex');

function utf8(buf) {
  return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(buf);
}

function readBytes(file) {
  try { return fs.readFileSync(file); } catch (e) { throw new EnvError(`cannot read ${file}: ${e.message}`); }
}

// --- strict JSON: 중복 key·뒤따르는 데이터·둘 이상의 값·±(2^53-1) 밖 정수를 거부한다(JSON.parse 는 중복 key 를 조용히 덮는다) ---
function parseJson(text) {
  let i = 0;
  const fail = (kind, message, pointer = '') => { const e = new Error(message); e.kind = kind; e.pointer = pointer; throw e; };
  const ws = () => { while (i < text.length && ' \t\n\r'.includes(text[i])) i++; };
  const unexpected = () => fail('syntax', i < text.length ? `unexpected ${JSON.stringify(text[i])} at offset ${i}` : 'unexpected end of input');
  function string() {
    let out = '';
    i++;
    for (;;) {
      const c = text[i];
      if (c === undefined) fail('syntax', 'unterminated string');
      if (c === '"') { i++; return out; }
      if (c < ' ') fail('syntax', `unescaped control character at offset ${i}`);
      if (c !== '\\') { out += c; i++; continue; }
      const e = text[i + 1];
      const simple = { '"': '"', '\\': '\\', '/': '/', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' };
      if (has(simple, e)) { out += simple[e]; i += 2; continue; }
      if (e === 'u' && /^[0-9a-fA-F]{4}$/.test(text.slice(i + 2, i + 6))) { out += String.fromCharCode(parseInt(text.slice(i + 2, i + 6), 16)); i += 6; continue; }
      fail('syntax', `invalid escape at offset ${i}`);
    }
  }
  function number(ptr) {
    const re = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;
    re.lastIndex = i;
    const m = re.exec(text);
    if (!m) unexpected();
    i += m[0].length;
    const v = Number(m[0]);
    if (!Number.isFinite(v) || (Number.isInteger(v) && !Number.isSafeInteger(v))) fail('range', `number ${m[0]} is outside ±(2^53-1)`, ptr);
    return v;
  }
  function value(ptr) {
    ws();
    const c = text[i];
    if (c === '{') {
      const out = {};
      i++; ws();
      if (text[i] === '}') { i++; return out; }
      for (;;) {
        ws();
        if (text[i] !== '"') unexpected();
        const key = string();
        if (has(out, key)) fail('duplicate', `duplicate key ${JSON.stringify(key)}`, ptr);
        ws();
        if (text[i] !== ':') unexpected();
        i++;
        Object.defineProperty(out, key, { value: value(`${ptr}/${esc(key)}`), enumerable: true, writable: true, configurable: true });
        ws();
        if (text[i] === ',') { i++; continue; }
        if (text[i] === '}') { i++; return out; }
        unexpected();
      }
    }
    if (c === '[') {
      const out = [];
      i++; ws();
      if (text[i] === ']') { i++; return out; }
      for (;;) {
        out.push(value(`${ptr}/${out.length}`));
        ws();
        if (text[i] === ',') { i++; continue; }
        if (text[i] === ']') { i++; return out; }
        unexpected();
      }
    }
    if (c === '"') return string();
    if (c === '-' || (c >= '0' && c <= '9')) return number(ptr);
    for (const [lit, v] of [['true', true], ['false', false], ['null', null]]) {
      if (text.startsWith(lit, i)) { i += lit.length; return v; }
    }
    return unexpected();
  }
  const v = value('');
  ws();
  if (i < text.length) fail('syntax', `trailing data at offset ${i}`);
  return v;
}

// rules = {syntax, duplicate, range} 진단 코드
function parseJsonBytes(buf, rules, pointerPrefix = '') {
  let text;
  try { text = utf8(buf); } catch { throw new Rejected([diag(rules.syntax, pointerPrefix, 'input is not valid UTF-8')]); }
  try { return parseJson(text); } catch (e) {
    if (!e.kind) throw e;
    throw new Rejected([diag(rules[e.kind], `${pointerPrefix}${e.pointer}`, e.message)]);
  }
}

const CONTRACT_JSON_RULES = { syntax: 'SHAPE_JSON_SYNTAX', duplicate: 'SHAPE_DUPLICATE_KEY', range: 'SHAPE_NUMBER_RANGE' };
const readContractJson = (file) => parseJsonBytes(readBytes(file), CONTRACT_JSON_RULES);

// --- canonical v1: key 를 UTF-16 code unit 순으로 재귀 정렬, 공백 없음 ---
function canon(v) {
  if (Array.isArray(v)) return `[${v.map(canon).join(',')}]`;
  if (isObject(v)) return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`;
  return JSON.stringify(v);
}

function rangeDiags(v, ptr = '', out = []) {
  if (typeof v === 'number') {
    if (!Number.isFinite(v) || (Number.isInteger(v) && !Number.isSafeInteger(v))) out.push(diag('SHAPE_NUMBER_RANGE', ptr, `number ${v} is outside ±(2^53-1)`));
  } else if (Array.isArray(v)) {
    v.forEach((x, i) => rangeDiags(x, `${ptr}/${i}`, out));
  } else if (isObject(v)) {
    for (const k of Object.keys(v)) rangeDiags(v[k], `${ptr}/${esc(k)}`, out);
  }
  return out;
}

// --- TOON codec(vendored 공식 구현) + 공식 구현이 통과시키는 입력의 사전·사후 검사 ---
function assertRoundTrip(value) {
  let again;
  try { again = toonDecode(toonEncode(value, ENCODE_OPTS), DECODE_OPTS); } catch (e) { throw new Rejected([diag('TOON_ENCODE', '', e.message)]); }
  if (canon(again) !== canon(value)) throw new Rejected([diag('TOON_ROUNDTRIP_MISMATCH', '', 'decode(encode(value)) differs from the decoded value')]);
}

function decodeToon(buf) {
  const reject = (rule, message) => { throw new Rejected([diag(rule, '', message)]); };
  if (buf.length >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) reject('TOON_BOM', 'byte order mark is not allowed');
  if (buf.includes(0x00)) reject('TOON_NUL', 'NUL byte is not allowed');
  if (buf.includes(0x0d)) reject('TOON_CR', 'carriage return is not allowed');
  let text;
  try { text = utf8(buf); } catch { reject('TOON_ENCODING', 'input is not valid UTF-8'); }
  if (text.trim() === '') reject('TOON_EMPTY', 'document is empty');
  let value;
  try { value = toonDecode(text, DECODE_OPTS); } catch (e) { reject('TOON_DECODE', e.message); }
  if (!isObject(value)) reject('TOON_ROOT_NOT_OBJECT', `root must be an object, got ${Array.isArray(value) ? 'array' : typeof value}`);
  const range = rangeDiags(value);
  if (range.length) throw new Rejected(range);
  assertRoundTrip(value);
  return value;
}

function encodeJson(value) {
  if (!isObject(value)) throw new Rejected([diag('TOON_ROOT_NOT_OBJECT', '', 'root must be an object')]);
  assertRoundTrip(value);
  try { return toonEncode(value, ENCODE_OPTS); } catch (e) { throw new Rejected([diag('TOON_ENCODE', '', e.message)]); }
}

// --- JSON Schema 부분집합 검증기(사용자 결정의 키워드만, 그 밖의 키워드는 로드 실패) ---
function loadSchema() {
  let root;
  try { root = parseJson(utf8(readBytes(SCHEMA_URL))); } catch (e) { throw new EnvError(`schema ${SCHEMA_URL.pathname}: ${e.message}`); }
  const regex = new Map();
  const bad = (ptr, message) => { throw new EnvError(`schema ${SCHEMA_URL.pathname} ${ptr || '/'}: ${message}`); };
  const walk = (s, ptr) => {
    if (!isObject(s)) bad(ptr, 'a schema must be an object');
    for (const k of Object.keys(s)) {
      const v = s[k];
      const p = `${ptr}/${esc(k)}`;
      if (!SCHEMA_KEYWORDS.has(k)) bad(p, `unsupported keyword ${JSON.stringify(k)}`);
      if (k === 'type' && !((typeof v === 'string' && SCHEMA_TYPES.has(v)) || (Array.isArray(v) && v.length && v.every((t) => SCHEMA_TYPES.has(t))))) bad(p, 'invalid type');
      if (k === 'properties' || k === '$defs') {
        if (!isObject(v)) bad(p, `${k} must be an object`);
        for (const n of Object.keys(v)) walk(v[n], `${p}/${esc(n)}`);
      }
      if (k === 'additionalProperties' && v !== false) walk(v, p);
      if (k === 'items' || k === 'if' || k === 'then') walk(v, p);
      if (k === 'allOf') {
        if (!Array.isArray(v) || !v.length) bad(p, 'allOf must be a non-empty array');
        v.forEach((x, i) => walk(x, `${p}/${i}`));
      }
      if (k === 'required' && !(Array.isArray(v) && v.every((x) => typeof x === 'string'))) bad(p, 'required must be an array of strings');
      if (k === 'enum' && !(Array.isArray(v) && v.length)) bad(p, 'enum must be a non-empty array');
      if (k === 'minItems' && !(Number.isInteger(v) && v >= 0)) bad(p, 'minItems must be a non-negative integer');
      if (k === 'pattern') {
        if (typeof v !== 'string') bad(p, 'pattern must be a string');
        try { regex.set(v, new RegExp(v, 'u')); } catch (e) { bad(p, e.message); }
      }
      if (k === '$ref' && !(typeof v === 'string' && v.startsWith('#/$defs/') && isObject(root.$defs) && has(root.$defs, v.slice(8)))) bad(p, `unresolvable $ref ${JSON.stringify(v)}`);
    }
  };
  walk(root, '');
  return { root, regex };
}

function typeOk(v, t) {
  if (t === 'object') return isObject(v);
  if (t === 'array') return Array.isArray(v);
  if (t === 'integer') return Number.isInteger(v);
  if (t === 'null') return v === null;
  return typeof v === t;
}

function shortValue(v) {
  const s = canon(v);
  return s.length > 60 ? `${s.slice(0, 57)}...` : s;
}

function validate(S, v, s, ptr, out, rule) {
  if (has(s, '$ref')) validate(S, v, S.root.$defs[s.$ref.slice(8)], ptr, out, rule);
  if (has(s, 'type')) {
    const types = [].concat(s.type);
    if (!types.some((t) => typeOk(v, t))) {
      out.push(diag(rule, ptr, `expected type ${types.join('|')}, got ${v === null ? 'null' : Array.isArray(v) ? 'array' : typeof v}`));
      return out;
    }
  }
  if (has(s, 'enum') && !s.enum.some((e) => canon(e) === canon(v))) out.push(diag(rule, ptr, `${shortValue(v)} is not one of ${canon(s.enum)}`));
  if (has(s, 'const') && canon(s.const) !== canon(v)) out.push(diag(rule, ptr, `expected ${canon(s.const)}, got ${shortValue(v)}`));
  if (has(s, 'pattern') && typeof v === 'string' && !S.regex.get(s.pattern).test(v)) out.push(diag(rule, ptr, `${shortValue(v)} does not match ${s.pattern}`));
  if (Array.isArray(v)) {
    if (has(s, 'minItems') && v.length < s.minItems) out.push(diag(rule, ptr, `expected at least ${s.minItems} items, got ${v.length}`));
    if (has(s, 'items')) v.forEach((x, i) => validate(S, x, s.items, `${ptr}/${i}`, out, rule));
  }
  if (isObject(v)) {
    for (const k of s.required || []) if (!has(v, k)) out.push(diag(rule, `${ptr}/${esc(k)}`, 'missing required field'));
    const props = s.properties || {};
    for (const k of Object.keys(v)) {
      if (has(props, k)) validate(S, v[k], props[k], `${ptr}/${esc(k)}`, out, rule);
      else if (s.additionalProperties === false) out.push(diag(rule, `${ptr}/${esc(k)}`, 'unexpected field'));
      else if (isObject(s.additionalProperties)) validate(S, v[k], s.additionalProperties, `${ptr}/${esc(k)}`, out, rule);
    }
  }
  if (has(s, 'if') && has(s, 'then') && validate(S, v, s.if, ptr, [], rule).length === 0) validate(S, v, s.then, ptr, out, rule);
  for (const sub of s.allOf || []) validate(S, v, sub, ptr, out, rule);
  return out;
}

// --- decisions.jsonl ---
function journalLinkOk(link) {
  if (link.kind === 'WORKER_GAP') return GAP_KEY.test(link.key);
  if (link.kind === 'REVIEW_ISSUE') return ISSUE_KEY.test(link.key);
  return ESCALATION_KEY.test(link.key);
}

// ledger = {lines, sha} 이면 prefix 일치와 새 줄(USER_DECISION 만)을 본다. prefix sha = 앞 lines 줄(각 줄 끝 \n 포함) 바이트의 sha256 hex
function readJournal(buf, S, ledger) {
  const diags = [];
  const records = [];
  if (ledger) {
    let end = 0;
    for (let n = 0; n < ledger.lines; n++) {
      const nl = buf.indexOf(0x0a, end);
      if (nl < 0) { end = -1; break; }
      end = nl + 1;
    }
    if (end < 0 || sha256(buf.subarray(0, end)) !== ledger.sha) {
      return { records, diags: [diag('JOURNAL_PREFIX_CHANGED', '', `the first ${ledger.lines} lines no longer match the recorded ledger`)] };
    }
  }
  let text;
  try { text = utf8(buf); } catch { return { records, diags: [diag('JOURNAL_PARSE', '', 'journal is not valid UTF-8')] }; }
  if (text === '') return { records, diags };
  const lines = text.split('\n');
  if (lines[lines.length - 1] !== '') diags.push(diag('JOURNAL_PARSE', `/${lines.length - 1}`, 'last line has no trailing newline'));
  lines.pop();
  const ids = new Map();
  lines.forEach((line, i) => {
    const ptr = `/${i}`;
    let rec;
    try {
      rec = parseJsonBytes(Buffer.from(line, 'utf8'), { syntax: 'JOURNAL_PARSE', duplicate: 'JOURNAL_PARSE', range: 'JOURNAL_PARSE' }, ptr);
    } catch (e) {
      if (!(e instanceof Rejected)) throw e;
      diags.push(...(line === '' ? [diag('JOURNAL_PARSE', ptr, 'empty line')] : e.diags));
      return;
    }
    const def = isObject(rec) && rec.type === 'USER_DECISION' ? 'user_decision' : isObject(rec) && rec.type === 'DISPOSITION' ? 'disposition' : null;
    if (def === null) { diags.push(diag('JOURNAL_SCHEMA', `${ptr}/type`, 'type must be USER_DECISION or DISPOSITION')); return; }
    if (ledger && i >= ledger.lines && def === 'disposition') {
      diags.push(diag('JOURNAL_FOREIGN_DISPOSITION', ptr, 'only the runner appends DISPOSITION records'));
      return;
    }
    const bad = validate(S, rec, S.root.$defs[def], ptr, [], 'JOURNAL_SCHEMA');
    if (bad.length) { diags.push(...bad); return; }
    if (def === 'user_decision') {
      if (ids.has(rec.id)) { diags.push(diag('JOURNAL_DUPLICATE_ID', `${ptr}/id`, `duplicate id ${rec.id} (first at /${ids.get(rec.id)})`, rec.id)); return; }
      ids.set(rec.id, i);
      if (rec.link && !journalLinkOk(rec.link)) { diags.push(diag('JOURNAL_LINK', `${ptr}/link/key`, `malformed ${rec.link.kind} key ${JSON.stringify(rec.link.key)}`, rec.id)); return; }
      if (['WORKER_GAP', 'REVIEW_ISSUE'].includes(rec.link?.kind) && rec.scope !== 'impl') {
        diags.push(diag('JOURNAL_LINK_SCOPE', `${ptr}/scope`, `an answer linked to ${rec.link.kind} must be scope=impl`, rec.id));
        return;
      }
      const texts = [['question', rec.question], ['answer', rec.answer], ...(rec.options || []).map((v, j) => [`options/${j}`, v])];
      const placeholders = texts.filter(([, v]) => ANSWER_PLACEHOLDER.test(v.trim()));
      if (placeholders.length) {
        placeholders.forEach(([f, v]) => diags.push(diag('JOURNAL_PLACEHOLDER', `${ptr}/${f}`, `placeholder value ${JSON.stringify(v)}`, rec.id)));
        return;
      }
    }
    records.push(rec);
  });
  return { records, diags };
}

// --- 계약 검사(check) ---
function canonicalPath(p, allowTrailingSlash = false) {
  const q = allowTrailingSlash ? p.replace(/\/$/, '') : p;
  return q !== '' && q.split('/').every((seg) => seg !== '' && seg !== '.' && seg !== '..');
}

function makeFiles(worktree, baseline) {
  let root;
  try { root = fs.realpathSync(worktree); } catch (e) { throw new EnvError(`worktree ${worktree}: ${e.message}`); }
  const cache = new Map();
  const inside = (p) => p === root || p.startsWith(root + path.sep);
  const lexists = (p) => { try { fs.lstatSync(p); return true; } catch { return false; } };
  const git = (args) => {
    try { return execFileSync('git', ['-C', root, ...args], { stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 1 << 30 }); } catch (e) {
      throw new EnvError(`git ${args.join(' ')}: ${String(e.stderr || e.message).trim()}`);
    }
  };
  // rel(canonical) → {state: ok|missing|outside, bytes?}
  return (rel) => {
    if (cache.has(rel)) return cache.get(rel);
    const abs = path.join(root, rel);
    let probe = abs;
    while (probe !== root && !lexists(probe)) probe = path.dirname(probe);
    let real = null;
    try { real = fs.realpathSync(probe); } catch { real = null; }
    let result;
    if (real !== null && !inside(real)) result = { state: 'outside' };
    else if (baseline) {
      const m = /^([0-9]+) [a-z]+ [0-9a-f]+\t/.exec(git(['ls-tree', '-z', baseline, '--', rel]).toString('utf8'));
      result = m && (m[1] === '100644' || m[1] === '100755') ? { state: 'ok', bytes: git(['cat-file', '-p', `${baseline}:${rel}`]) } : { state: 'missing' };
    } else if (real === null || probe !== abs || !fs.statSync(real).isFile()) result = { state: 'missing' };
    else result = { state: 'ok', bytes: fs.readFileSync(real) };
    cache.set(rel, result);
    return result;
  };
}

function lineCount(bytes) {
  let n = 0;
  for (const b of bytes) if (b === 0x0a) n++;
  return bytes.length && bytes[bytes.length - 1] !== 0x0a ? n + 1 : n;
}

function recordIdAt(c, ptr) {
  const parts = ptr.split('/');
  const rec = parts[1] === 'units' ? c?.units?.[parts[2]] : c?.[parts[1]]?.[parts[2]]?.[parts[3]];
  return isObject(rec) && typeof rec.id === 'string' ? rec.id : undefined;
}

function placeholderDiags(v, ptr, out) {
  if (typeof v === 'string' && PLACEHOLDER.test(v.trim())) out.push(diag('SHAPE_PLACEHOLDER', ptr, `placeholder value ${JSON.stringify(v)}`));
  else if (Array.isArray(v)) v.forEach((x, i) => placeholderDiags(x, `${ptr}/${i}`, out));
  else if (isObject(v)) for (const k of Object.keys(v)) placeholderDiags(v[k], `${ptr}/${esc(k)}`, out);
  return out;
}

const DOWNSTREAM_KEYS = ['implementation', 'approach', 'units'];

function shapeDiags(c, o, S) {
  const content = validate(S, c, S.root, '', [], 'SHAPE_SCHEMA');
  placeholderDiags(c, '', content);
  const isDownstream = (d) => DOWNSTREAM_KEYS.some((k) => d.pointer === `/${k}` || d.pointer.startsWith(`/${k}/`));
  const out = o.stage === 'DESIGN' ? content.filter((d) => !isDownstream(d)) : content;
  if (isObject(c)) {
    for (const k of DOWNSTREAM_KEYS) {
      if (c.stage === 'DESIGN' && has(c, k)) out.push(diag('SHAPE_STAGE_KEYS', `/${k}`, `stage DESIGN must not have ${k}`));
      if (c.stage === 'IMPL' && o.stage === 'IMPL' && !has(c, k)) out.push(diag('SHAPE_STAGE_KEYS', `/${k}`, `stage IMPL requires ${k}`));
    }
    if (o.stage === 'IMPL' && c.stage !== 'IMPL') out.push(diag('SHAPE_STAGE_KEYS', '/stage', 'IMPL check requires stage IMPL'));
    const sources = isObject(c.request) && Array.isArray(c.request.sources) ? c.request.sources : [];
    sources.forEach((s, i) => {
      if (isObject(s) && has(s, 'path') === has(s, 'verbatim')) out.push(diag('SHAPE_SOURCE_LOCATOR', `/request/sources/${i}`, 'exactly one of path or verbatim is required'));
    });
  }
  return out.map((d) => {
    const id = recordIdAt(c, d.pointer);
    return id === undefined ? d : diag(d.rule, d.pointer, d.message, id);
  });
}

function refsOf(rec) {
  const list = [];
  const fields = ['source_refs', 'user_decision_refs', 'user_decision_ref', 'supersedes', 'adds', 'requirement_refs', 'basis_refs', 'design_refs',
    'acceptance_refs', 'implementation_refs', 'test_refs', 'dependency_refs'];
  for (const f of fields) {
    if (Array.isArray(rec[f])) rec[f].forEach((v, i) => list.push({ sub: `/${f}/${i}`, ref: v }));
    else if (typeof rec[f] === 'string') list.push({ sub: `/${f}`, ref: rec[f] });
  }
  (rec.control_flow?.branches || []).forEach((b, bi) => b.design_refs.forEach((v, i) => list.push({ sub: `/control_flow/branches/${bi}/design_refs/${i}`, ref: v })));
  return list;
}

function relationDiags(c, o, journal, files, inputFiles) {
  const out = [];
  const impl = o.stage === 'IMPL';
  const groups = [
    ['SRC', '/request/sources', c.request.sources], ['REQ', '/request/requirements', c.request.requirements], ['AMD', '/request/amendments', c.request.amendments],
    ['DES', '/design/contracts', c.design.contracts], ['AC', '/design/acceptance', c.design.acceptance],
  ];
  if (impl) {
    groups.push(['IMP', '/implementation/points', c.implementation.points], ['TST', '/implementation/tests', c.implementation.tests],
      ['DEC', '/approach/decisions', c.approach.decisions], ['UNIT', '/units', c.units]);
  }
  const recs = groups.flatMap(([kind, base, arr]) => arr.map((rec, i) => ({ kind, rec, ptr: `${base}/${i}`, id: rec.id })));
  const byId = new Map();
  for (const r of recs) {
    if (byId.has(r.id)) out.push(diag('ID_DUPLICATE', `${r.ptr}/id`, `duplicate id ${r.id} (first at ${byId.get(r.id).ptr})`, r.id));
    else byId.set(r.id, r);
  }
  const uds = new Map(journal.filter((j) => j.type === 'USER_DECISION').map((j) => [j.id, j]));
  const upstream = new Set(['SRC', 'REQ', 'AMD', 'DES', 'AC']);
  for (const r of recs) {
    for (const { sub, ref } of refsOf(r.rec)) {
      const isUd = ref.startsWith('UD-');
      if (!(isUd ? uds.has(ref) : byId.has(ref))) { out.push(diag('ID_DANGLING_REF', `${r.ptr}${sub}`, `${ref} does not exist`, r.id)); continue; }
      if (!isUd || uds.get(ref).scope === 'design') continue;
      if (r.kind === 'AMD') out.push(diag('DECISION_AMENDMENT_SCOPE', `${r.ptr}${sub}`, `amendment must be backed by a scope=design decision, ${ref} is scope=impl`, r.id));
      else if (upstream.has(r.kind)) out.push(diag('DECISION_UD_SCOPE', `${r.ptr}${sub}`, `${r.kind} record cannot reference scope=impl decision ${ref}`, r.id));
    }
  }

  // TRACE — request·design
  const superseded = new Set(c.request.amendments.flatMap((a) => a.supersedes));
  const added = new Set(c.request.amendments.flatMap((a) => a.adds));
  const realized = new Set(c.design.contracts.flatMap((d) => d.requirement_refs));
  if (!c.request.requirements.some((q) => q.kind !== 'NON_GOAL' && !superseded.has(q.id))) {
    out.push(diag('TRACE_REQ_NONE_ACTIVE', '/request/requirements', 'at least one BEHAVIOR or CONSTRAINT requirement must remain unsuperseded'));
  }
  c.request.requirements.forEach((q, i) => {
    if (q.kind !== 'NON_GOAL' && !superseded.has(q.id) && !realized.has(q.id)) {
      out.push(diag('TRACE_REQ_UNREALIZED', `/request/requirements/${i}`, `${q.kind} requirement is not realized by any design contract`, q.id));
    }
    if (!added.has(q.id) && q.source_refs.length === 0) out.push(diag('TRACE_REQ_NO_SOURCE', `/request/requirements/${i}/source_refs`, 'requirement needs a source unless an amendment adds it', q.id));
  });

  const planned = new Set();
  const roots = [];
  if (impl) {
    const { points, tests } = c.implementation;
    const decisions = c.approach.decisions;
    const units = c.units;
    const reached = new Set([...points.flatMap((p) => p.design_refs), ...units.flatMap((u) => u.dependency_refs || [])]);
    c.design.contracts.forEach((d, i) => {
      if (!reached.has(d.id)) out.push(diag('TRACE_DES_UNREACHED', `/design/contracts/${i}`, 'design contract is not reached by an implementation point or unit dependency', d.id));
    });
    const tested = new Set(tests.flatMap((t) => t.acceptance_refs));
    c.design.acceptance.forEach((a, i) => {
      if (a.mode === 'AUTOMATED' && !tested.has(a.id)) out.push(diag('TRACE_AC_UNTESTED', `/design/acceptance/${i}`, 'AUTOMATED acceptance has no test', a.id));
    });
    const accepted = new Set(c.design.acceptance.flatMap((a) => a.design_refs));
    const testedImps = new Set(tests.flatMap((t) => t.implementation_refs));
    const testedDes = new Set(points.filter((p) => testedImps.has(p.id)).flatMap((p) => p.design_refs));
    c.design.contracts.forEach((d, i) => {
      if (d.kind !== 'INVARIANT' && !accepted.has(d.id) && !testedDes.has(d.id)) {
        out.push(diag('TRACE_DES_UNVERIFIED', `/design/contracts/${i}`, 'design contract has no acceptance criterion and no test of an implementation point that realizes it', d.id));
      }
    });
    const decided = new Set(decisions.flatMap((d) => d.implementation_refs));
    points.forEach((p, i) => {
      if (!decided.has(p.id)) out.push(diag('TRACE_IMP_NO_DECISION', `/implementation/points/${i}`, 'implementation point is not covered by a decision', p.id));
    });
    const owners = (field) => {
      const m = new Map();
      units.forEach((u, ui) => u[field].forEach((id) => m.set(id, [...(m.get(id) || []), ui])));
      return m;
    };
    const impOwners = owners('implementation_refs');
    const tstOwners = owners('test_refs');
    for (const [kind, base, arr, own] of [['IMP', '/implementation/points', points, impOwners], ['TST', '/implementation/tests', tests, tstOwners]]) {
      arr.forEach((r, i) => {
        const n = (own.get(r.id) || []).length;
        if (n === 0) out.push(diag(`TRACE_${kind}_UNOWNED`, `${base}/${i}`, 'not owned by any unit', r.id));
        if (n > 1) out.push(diag(`TRACE_${kind}_MULTI_OWNED`, `${base}/${i}`, `owned by ${n} units`, r.id));
      });
    }
    tests.forEach((t, i) => {
      const mine = tstOwners.get(t.id) || [];
      if (mine.length !== 1) return;
      t.implementation_refs.forEach((ref, j) => {
        const theirs = impOwners.get(ref) || [];
        if (theirs.length === 1 && theirs[0] > mine[0]) {
          out.push(diag('TRACE_TST_FORWARD_REF', `/implementation/tests/${i}/implementation_refs/${j}`, `${ref} is owned by a later unit`, t.id));
        }
      });
    });
    let prev = -1;
    units.forEach((u, i) => {
      const n = Number(u.id.split('-')[0]);
      if (n <= prev) out.push(diag('ID_UNIT_ORDER', `/units/${i}/id`, 'unit number must increase in array order', u.id));
      prev = n;
    });

    // SCOPE
    points.forEach((p, i) => p.changes.forEach((ch, j) => {
      const ptr = `/implementation/points/${i}/changes/${j}/path`;
      const isRoot = ch.kind === 'NEW_FILE_ROOT';
      if (!canonicalPath(ch.path, isRoot)) { out.push(diag('SCOPE_PATH_NONCANONICAL', ptr, `${ch.path} is not a canonical worktree-relative path`, p.id)); return; }
      const rel = isRoot ? ch.path.replace(/\/$/, '') : ch.path;
      if (rel === '.agent-work' || rel.startsWith('.agent-work/')) { out.push(diag('SCOPE_AGENT_WORK', ptr, '.agent-work cannot be in scope', p.id)); return; }
      if (files(rel).state === 'outside') { out.push(diag('SCOPE_OUTSIDE_WORKTREE', ptr, `${ch.path} resolves outside the worktree`, p.id)); return; }
      if (isRoot) roots.push(rel);
      else planned.add(rel);
    }));
  }

  // EVIDENCE
  const isPlanned = (rel) => planned.has(rel) || roots.some((r) => rel.startsWith(`${r}/`));
  const fileDiag = (rel, ptr, id, resolve = files) => {
    if (!canonicalPath(rel)) return diag('EVIDENCE_PATH_NONCANONICAL', ptr, `${rel} is not a canonical worktree-relative path`, id);
    const f = resolve(rel);
    if (f.state === 'outside') return diag('EVIDENCE_OUTSIDE_WORKTREE', ptr, `${rel} resolves outside the worktree`, id);
    if (f.state === 'missing') {
      return isPlanned(rel) ? diag('EVIDENCE_PLANNED_FILE', ptr, `${rel} is created by this feature and cannot be evidence`, id)
        : diag('EVIDENCE_MISSING_FILE', ptr, `${rel} is not an existing regular file`, id);
    }
    return f;
  };
  c.request.sources.forEach((s, i) => {
    if (has(s, 'verbatim')) {
      if (!o.requestText.includes(s.verbatim)) out.push(diag('EVIDENCE_VERBATIM_MISMATCH', `/request/sources/${i}/verbatim`, 'verbatim is not an exact substring of request.txt', s.id));
      return;
    }
    const f = fileDiag(s.path, `/request/sources/${i}/path`, s.id, inputFiles);
    if (f.rule) out.push(f);
  });
  const evidenceOwners = [['/design/contracts', c.design.contracts]];
  if (impl) evidenceOwners.push(['/implementation/points', c.implementation.points], ['/approach/decisions', c.approach.decisions]);
  for (const [base, arr] of evidenceOwners) {
    arr.forEach((r, i) => r.evidence.forEach((e, j) => {
      const ptr = `${base}/${i}/evidence/${j}`;
      const f = fileDiag(e.path, `${ptr}/path`, r.id);
      if (f.rule) { out.push(f); return; }
      const lines = lineCount(f.bytes);
      if (!(e.start_line >= 1 && e.start_line <= e.end_line && e.end_line <= lines)) {
        out.push(diag('EVIDENCE_LINE_RANGE', ptr, `lines ${e.start_line}-${e.end_line} are outside 1-${lines} of ${e.path}`, r.id));
      }
    }));
  }

  if (!impl) return out;

  // DECISION
  const gapKeys = new Set(journal.filter((j) => j.type === 'USER_DECISION' && ['WORKER_GAP', 'REVIEW_ISSUE'].includes(j.link?.kind)).map((j) => j.link.key));
  c.approach.decisions.forEach((d, i) => {
    const ptr = `/approach/decisions/${i}`;
    if ((d.mode === 'REQUIRED') !== REQUIRED_CATEGORIES.has(d.category)) {
      out.push(diag('DECISION_CATEGORY_MODE', `${ptr}/category`, `${d.mode} decision cannot use category ${d.category}`, d.id));
    }
    (d.resolved_gap_refs || []).forEach((k, j) => {
      if (!gapKeys.has(k)) out.push(diag('DECISION_GAP_REF', `${ptr}/resolved_gap_refs/${j}`, `${k} is not a WORKER_GAP or REVIEW_ISSUE link key of a user decision`, d.id));
    });
    (d.control_flow?.forbidden || []).forEach((f, j) => {
      if (!has(f, 'invariant') && !has(f, 'allowed_alternative')) {
        out.push(diag('DECISION_FORBIDDEN_UNGUARDED', `${ptr}/control_flow/forbidden/${j}`, 'forbidden alternative needs invariant or allowed_alternative', d.id));
      }
    });
  });

  // TEST
  const impUnit = new Map();
  c.units.forEach((u, ui) => u.implementation_refs.forEach((id) => impUnit.set(id, ui)));
  c.units.forEach((u, ui) => {
    const ptr = `/units/${ui}/targeted_test`;
    const t = u.targeted_test;
    t.argv.forEach((a, j) => {
      if (a === '') out.push(diag('TEST_ARGV_EMPTY', `${ptr}/argv/${j}`, 'argv element is empty', u.id));
      if (a.includes('\0')) out.push(diag('TEST_ARGV_NUL', `${ptr}/argv/${j}`, 'argv element contains NUL', u.id));
    });
    const cmd = t.argv[0];
    if (cmd.startsWith('/')) out.push(diag('TEST_ARGV_ABSOLUTE', `${ptr}/argv/0`, 'argv[0] must not be an absolute path', u.id));
    else if (cmd.includes('/')) {
      if (!canonicalPath(cmd)) out.push(diag('TEST_ARGV_NONCANONICAL', `${ptr}/argv/0`, `${cmd} is not a canonical worktree-relative path`, u.id));
      else {
        const earlier = c.implementation.points.filter((p) => (impUnit.get(p.id) ?? Infinity) < ui).flatMap((p) => p.changes)
          .some((ch) => (ch.kind === 'EXACT_FILE' ? ch.path === cmd : cmd.startsWith(`${ch.path.replace(/\/$/, '')}/`)));
        if (!earlier && files(cmd).state !== 'ok') {
          out.push(diag('TEST_ARGV_PATH', `${ptr}/argv/0`, `${cmd} neither exists nor is created by an earlier unit`, u.id));
        }
      }
    }
    if (has(t, 'timeout_sec') && !(t.timeout_sec >= 1 && t.timeout_sec <= TIMEOUT_MAX_SEC)) {
      out.push(diag('TEST_TIMEOUT_RANGE', `${ptr}/timeout_sec`, `timeout_sec must be 1-${TIMEOUT_MAX_SEC}`, u.id));
    }
  });
  return out;
}

function checkContract(c, o) {
  const S = loadSchema();
  const journal = o.journal ? readJournal(readBytes(o.journal), S, null) : { records: [], diags: [] };
  const out = [...journal.diags];
  if (isObject(c) && typeof c.feature_id === 'string' && c.feature_id !== o.featureId) {
    out.push(diag('ID_FEATURE_MISMATCH', '/feature_id', `feature_id ${JSON.stringify(c.feature_id)} differs from ${JSON.stringify(o.featureId)}`));
  }
  const shape = shapeDiags(c, o, S);
  if (shape.length) return [...out, ...shape];
  const files = makeFiles(o.worktree, o.baselineTree);
  const inputFiles = o.baselineTree ? makeFiles(o.worktree, null) : files;
  return [...out, ...relationDiags(c, o, journal.records, files, inputFiles)];
}

// --- diff ---
const DIFF_SECTIONS = [['request', ['sources', 'requirements', 'amendments']], ['design', ['contracts', 'acceptance']],
  ['implementation', ['points', 'tests']], ['approach', ['decisions']], ['units', null]];

function diffContracts(a, b) {
  const out = [];
  for (const k of ['schema_version', 'feature_id', 'stage']) {
    if (has(a, k) !== has(b, k)) out.push({ path: `/${k}`, op: has(a, k) ? 'REMOVE' : 'ADD' });
    else if (has(a, k) && canon(a[k]) !== canon(b[k])) out.push({ path: `/${k}`, op: 'MODIFY' });
  }
  const records = (x, sec, arr) => {
    const v = arr === null ? x[sec] : x[sec]?.[arr];
    return Array.isArray(v) ? v : [];
  };
  for (const [sec, arrays] of DIFF_SECTIONS) {
    if (has(a, sec) !== has(b, sec)) out.push({ path: `/${sec}`, op: has(a, sec) ? 'REMOVE' : 'ADD' });
    for (const arr of arrays || [null]) diffRecordArrays(records(a, sec, arr), records(b, sec, arr), out);
  }
  return out;
}

// 같은 ID 레코드 배열 두 개의 diff — REMOVE/MODIFY 는 before 순서, ADD 는 after 순서(out 에 덧붙인다)
function diffRecordArrays(before, after, out) {
  const afterById = new Map(after.map((r) => [r.id, r]));
  const beforeIds = new Set(before.map((r) => r.id));
  for (const r of before) {
    const other = afterById.get(r.id);
    if (other === undefined) { out.push({ id: r.id, path: '', op: 'REMOVE' }); continue; }
    const fields = [...new Set([...Object.keys(r), ...Object.keys(other)])].sort();
    for (const f of fields) {
      if (has(r, f) !== has(other, f) || (has(r, f) && canon(r[f]) !== canon(other[f]))) out.push({ id: r.id, path: `/${esc(f)}`, op: 'MODIFY' });
    }
  }
  for (const r of after) if (!beforeIds.has(r.id)) out.push({ id: r.id, path: '', op: 'ADD' });
  return out;
}

// --- 소유권(역할·단계별 허용 diff) ---
const DOWNSTREAM = ['implementation', 'approach', 'units'];

function recordLocations(c) {
  const m = new Map();
  for (const [sec, arrays] of DIFF_SECTIONS) {
    for (const arr of arrays || [null]) {
      const v = arr === null ? c?.[sec] : c?.[sec]?.[arr];
      if (Array.isArray(v)) v.forEach((r, i) => m.set(r.id, { sec, ptr: arr === null ? `/${sec}/${i}` : `/${sec}/${arr}/${i}` }));
    }
  }
  return m;
}

function diffItems(before, after) {
  const locBefore = recordLocations(before);
  const locAfter = recordLocations(after);
  return diffContracts(before, after).map((d) => {
    if (d.id === undefined) return { ...d, sec: d.path.split('/')[1], pointer: d.path };
    const loc = locAfter.get(d.id) || locBefore.get(d.id);
    return { ...d, sec: loc.sec, pointer: `${loc.ptr}${d.path}` };
  });
}

function derivedScope(c) {
  const points = Array.isArray(c?.implementation?.points) ? c.implementation.points : [];
  const set = new Set(points.flatMap((p) => p.changes.map((ch) => `${ch.kind}:${ch.kind === 'NEW_FILE_ROOT' ? ch.path.replace(/\/$/, '') : ch.path}`)));
  return [...set].sort();
}

function requestFrozenDiags(frozen, request, out) {
  for (const arr of ['sources', 'requirements', 'amendments']) {
    const now = new Map((request[arr] || []).map((r, i) => [r.id, { r, i }]));
    (frozen[arr] || []).forEach((r) => {
      const cur = now.get(r.id);
      if (!cur || canon(cur.r) !== canon(r)) {
        out.push(diag('OWNERSHIP_REQUEST_FROZEN', cur ? `/request/${arr}/${cur.i}` : `/request/${arr}`, `frozen ${r.id} must stay byte-identical`, r.id));
      }
    });
  }
  const frozenIds = new Set(['requirements', 'amendments'].flatMap((arr) => (frozen[arr] || []).map((r) => r.id)));
  const addedByNewAmendments = new Set((request.amendments || []).filter((a) => !frozenIds.has(a.id)).flatMap((a) => a.adds));
  (request.requirements || []).forEach((q, i) => {
    if (!frozenIds.has(q.id) && !addedByNewAmendments.has(q.id)) {
      out.push(diag('OWNERSHIP_REQUEST_FROZEN', `/request/requirements/${i}`, 'a new requirement after the request freeze must be added by a new amendment', q.id));
    }
  });
}

function ownershipDiags(before, after, o) {
  const out = [];
  if (o.role === 'DESIGNER') {
    const allowed = o.target === 'design' ? ['design'] : DOWNSTREAM;
    for (const d of diffItems(before, after)) {
      if (!allowed.includes(d.sec)) out.push(diag('OWNERSHIP_ROLE', d.pointer, `the ${o.target} designer cannot change /${d.sec}`, d.id));
    }
    if (o.target === 'impl' && canon(derivedScope(before)) !== canon(derivedScope(after))) {
      out.push(diag('OWNERSHIP_SCOPE_CHANGED', '/implementation/points', 'the impl designer cannot change the derived feature scope (files and new_file_roots)'));
    }
    return out;
  }
  if (before?.stage === 'IMPL' && after.stage !== 'IMPL') out.push(diag('OWNERSHIP_STAGE', '/stage', 'stage cannot go back from IMPL to DESIGN'));
  if (after.stage === 'IMPL' && before?.stage !== 'IMPL' && !o.designAccepted) out.push(diag('OWNERSHIP_STAGE', '/stage', 'stage IMPL needs an accepted design'));
  if (o.requestFrozen !== null) requestFrozenDiags(o.requestFrozen, after.request || {}, out);
  if (o.docGapBase !== null) {
    const locAfter = recordLocations(after);
    for (const d of diffItems(o.docGapBase, after)) {
      const refs = d.op === 'REMOVE' || d.sec !== 'approach' ? [] : after.approach.decisions[Number(locAfter.get(d.id).ptr.split('/')[3])].resolved_gap_refs || [];
      if (!refs.some((k) => o.gapKeys.includes(k))) {
        out.push(diag('OWNERSHIP_DOC_GAP', d.pointer, 'while a DOC_GAP is open only decisions carrying a current gap key in resolved_gap_refs may be added or changed', d.id));
      }
    }
  }
  return out;
}

// --stale-base: 후보의 implementation·approach·units 가 현재 정본과 canonical 로 같으면 그 세 절에 위치한 진단은 수용을 막지 않는다
function markStale(diags, c, base) {
  if (!DOWNSTREAM.every((k) => canon(c?.[k] ?? null) === canon(base?.[k] ?? null))) return diags;
  return diags.map((d) => (DOWNSTREAM.some((k) => d.pointer === `/${k}` || d.pointer.startsWith(`/${k}/`)) ? { ...d, stale: true } : d));
}

// --- 합의 입력: 지문 입력·검증자 payload·검증자 ref 검사 ---
const SCOPES = { design: ['design'], impl: ['design', 'impl'] };
const FINGERPRINT_PARTS = {
  'design-upstream': ['request', 'request_txt', 'sources', 'decisions:design'],
  'design-editable': ['design', 'journal'],
  'design-pass': ['request', 'design', 'sources', 'decisions:design'],
  'impl-upstream': ['request', 'design', 'sources', 'decisions:impl'],
  'impl-editable': ['implementation', 'approach', 'units', 'journal'],
  'impl-pass': ['request', 'design', 'implementation', 'approach', 'units', 'sources', 'decisions:impl'],
  'escalation-frozen-design': ['request', 'sources'],
  'escalation-frozen-impl': ['request', 'design', 'units', 'scope', 'decisions:design'],
  'stage-docs-design': ['design'],
  'stage-docs-impl': ['implementation', 'approach'],
};

function readJournalFile(file, S) {
  if (!file || !fs.existsSync(file)) return [];
  const { records, diags } = readJournal(readBytes(file), S, null);
  if (diags.length) throw new Rejected(diags);
  return records;
}

const scopedDecisions = (records, target) => records.filter((r) => r.type === 'USER_DECISION' && SCOPES[target].includes(r.scope));

function sourceShas(c, worktree) {
  const root = fs.realpathSync(worktree);
  const out = {};
  for (const s of c.request?.sources || []) {
    if (!has(s, 'path')) continue;
    let sha = null;
    try {
      const real = fs.realpathSync(path.join(root, s.path));
      if (fs.statSync(real).isFile()) sha = sha256(fs.readFileSync(real));
    } catch { sha = null; }
    out[s.id] = sha;
  }
  return out;
}

function fingerprintInput(kind, c, o) {
  const records = readJournalFile(o.journal, loadSchema());
  const value = (part) => {
    if (part === 'request_txt') return o.requestTxt && fs.existsSync(o.requestTxt) ? sha256(readBytes(o.requestTxt)) : null;
    if (part === 'sources') return sourceShas(c, o.worktree);
    if (part === 'journal') return records;
    if (part === 'scope') return derivedScope(c);
    if (part.startsWith('decisions:')) return scopedDecisions(records, part.slice(10));
    return c[part] ?? null;
  };
  return FINGERPRINT_PARTS[kind].map((part) => `feature-contract-v1:${part}\0${canon(value(part))}\0`).join('');
}

const PAYLOAD_MARKERS = { contract: '<<<FEATURE_CONTRACT>>>', sources: '<<<REQUEST_SOURCES>>>', decisions: '<<<USER_DECISIONS>>>' };

function validatorPayload(target, c, o) {
  const shown = target === 'design'
    ? Object.fromEntries(['schema_version', 'feature_id', 'stage', 'request', 'design'].filter((k) => has(c, k)).map((k) => [k, c[k]]))
    : c;
  const requestText = o.requestTxt && fs.existsSync(o.requestTxt) ? utf8(readBytes(o.requestTxt)) : '';
  const paths = (c.request?.sources || []).filter((s) => has(s, 'path')).map((s) => `- ${s.id}: ${s.path}`);
  const decisions = scopedDecisions(readJournalFile(o.journal, loadSchema()), target).map(canon);
  return [
    PAYLOAD_MARKERS.contract, encodeJson(shown),
    PAYLOAD_MARKERS.sources, `request.txt (verbatim):\n${requestText.replace(/\n$/, '')}`,
    paths.length ? `Path sources (open them directly):\n${paths.join('\n')}` : 'Path sources: none',
    PAYLOAD_MARKERS.decisions, decisions.length ? decisions.join('\n') : 'none',
  ].join('\n') + '\n';
}

function resolveFieldPath(rec, fieldPath) {
  let cur = rec;
  for (const seg of fieldPath.split('/').slice(1).map((x) => x.replace(/~1/g, '/').replace(/~0/g, '~'))) {
    if (Array.isArray(cur) && /^(0|[1-9][0-9]*)$/.test(seg) && Number(seg) < cur.length) cur = cur[Number(seg)];
    else if (isObject(cur) && has(cur, seg)) cur = cur[seg];
    else return false;
  }
  return true;
}

function refsDiags(target, c, review, o) {
  const out = [];
  const locations = recordLocations(c);
  const allowed = target === 'design' ? ['request', 'design'] : ['request', 'design', ...DOWNSTREAM];
  // review = 구현 리뷰어 출력(issues[].basis_refs 만 — code_refs·fix_ref 는 리뷰 루프가 git tree 로 본다). 계약·결정 범위는 impl 과 같다
  const reviewer = target === 'review';
  const decisions = new Set(scopedDecisions(readJournalFile(o.journal, loadSchema()), reviewer ? 'impl' : target).map((r) => r.id));
  const files = makeFiles(o.worktree, null);
  const sourceOk = (p, a, b) => {
    if (!canonicalPath(p)) return false;
    const f = files(p);
    return f.state === 'ok' && a >= 1 && a <= b && b <= lineCount(f.bytes);
  };
  const contractOk = (ref) => {
    const m = /^contract:([^/]+)(\/.*)?$/.exec(ref);
    if (!m || !locations.has(m[1]) || !allowed.includes(locations.get(m[1]).sec)) return false;
    const loc = locations.get(m[1]);
    const parts = loc.ptr.split('/');
    const rec = parts[1] === 'units' ? c.units[Number(parts[2])] : c[parts[1]][parts[2]][Number(parts[3])];
    return m[2] === undefined || resolveFieldPath(rec, m[2]);
  };
  const lineRef = (ref) => /^(.+):L([1-9][0-9]*)-L([1-9][0-9]*)$/.exec(ref);
  const list = reviewer ? 'issues' : 'blocking_issues';
  (review[list] || []).forEach((issue, i) => {
    const check = (field, ref, j) => {
      const ptr = `/${list}/${i}/${field}/${j}`;
      let ok;
      if (field === 'code_refs') { const m = lineRef(ref); ok = !!m && sourceOk(m[1], Number(m[2]), Number(m[3])); }
      else if (ref.startsWith('contract:')) ok = contractOk(ref);
      else if (ref.startsWith('source:')) { const m = lineRef(ref.slice(7)); ok = !!m && sourceOk(m[1], Number(m[2]), Number(m[3])); }
      else if (ref.startsWith('decision:')) ok = decisions.has(ref.slice(9));
      else ok = false;
      if (!ok) out.push(diag('REFS_UNRESOLVED', ptr, `${ref} does not resolve in the reviewed revision`, issue.id));
    };
    for (const field of reviewer ? ['basis_refs'] : ['basis_refs', 'conflict_refs', 'code_refs']) (issue[field] || []).forEach((ref, j) => check(field, ref, j));
    if (reviewer || o.diff === null || issue.revision_ref === '' || !['REVISION_REGRESSION', 'NEWLY_EXPOSED_BY_REVISION'].includes(issue.origin)) return;
    const m = /^contract:([^/]+)(\/.*)?$/.exec(issue.revision_ref);
    const field = m?.[2] ?? '';
    const hit = m && o.diff.some((d) => d.id === m[1]
      && (d.path === '' || field === '' || field === d.path || field.startsWith(`${d.path}/`) || d.path.startsWith(`${field}/`)));
    if (!hit) out.push(diag('REFS_REVISION_NOT_IN_DIFF', `/blocking_issues/${i}/revision_ref`, `${issue.revision_ref} is not a record or field changed in the round diff`, issue.id));
  });
  return out;
}

// --- unit 실행 입력: projection·closure·worker payload·evidence ---
const VERSIONS = { schema_version: SCHEMA_VERSION, canon_version: CANON_VERSION, checker_version: CHECKER_VERSION };
const sortedUnique = (list) => [...new Set(list)].sort();

function requireImpl(c) {
  const diags = shapeDiags(c, { stage: 'IMPL' }, loadSchema());
  if (diags.length) throw new Rejected(diags);
}

function unitOf(c, id) {
  const u = c.units.find((x) => x.id === id);
  if (!u) throw new Rejected([diag('ID_DANGLING_REF', '/units', `unit ${id} does not exist`)]);
  return u;
}

function projectContract(c, extensions) {
  const pointById = new Map(c.implementation.points.map((p) => [p.id, p]));
  const desById = new Map(c.design.contracts.map((d) => [d.id, d]));
  const extFor = (unitId) => extensions.filter((e) => unitId === null || e.unit === unitId).flatMap((e) => e.paths);
  const changesOf = (points, kind) => points.flatMap((p) => p.changes.filter((ch) => ch.kind === kind).map((ch) => ch.path));
  const all = c.implementation.points;
  const scope = { version: 1, files: sortedUnique([...changesOf(all, 'EXACT_FILE'), ...extFor(null)]), new_file_roots: sortedUnique(changesOf(all, 'NEW_FILE_ROOT')) };
  const units = c.units.map((u) => {
    const points = u.implementation_refs.map((id) => pointById.get(id));
    const desIds = [...points.flatMap((p) => p.design_refs), ...(u.dependency_refs || []).filter((id) => desById.has(id))];
    const out = { id: u.id, title: u.title, goal: u.goal, implementation_refs: u.implementation_refs, test_refs: u.test_refs };
    if (has(u, 'dependency_refs')) out.dependency_refs = u.dependency_refs;
    out.requirements = sortedUnique(desIds.flatMap((id) => desById.get(id).requirement_refs));
    out.scope = { files: sortedUnique([...changesOf(points, 'EXACT_FILE'), ...extFor(u.id)]), new_file_roots: sortedUnique(changesOf(points, 'NEW_FILE_ROOT')) };
    out.targeted_test = u.targeted_test;
    return out;
  });
  return { scope, units: { version: 2, units } };
}

function contractRecordsById(c) {
  const byId = new Map();
  for (const [sec, arrays] of DIFF_SECTIONS) {
    if (sec === 'units') continue;
    for (const arr of arrays) for (const r of c[sec][arr]) byId.set(r.id, r);
  }
  return byId;
}

// unit U 의 closure ID 집합: U 의 IMP·TST·dependency_refs 와 U 의 IMP 를 다루는 DEC 에서 출발해 레코드의 모든 참조(refsOf)를 끝까지 따라가고,
// closure 의 REQ 를 대체·추가하는 AMD 와 그 참조를 더한다. 다른 unit 이 소유한 IMP·DEC 도 의존으로 들어온다(쓰기 범위는 projection 이 U 의 IMP 로만 정한다)
function closureIds(c, u, byId = contractRecordsById(c)) {
  const own = new Set(u.implementation_refs);
  const ids = new Set();
  const queue = [...u.implementation_refs, ...u.test_refs, ...(u.dependency_refs || []),
    ...c.approach.decisions.filter((d) => d.implementation_refs.some((id) => own.has(id))).map((d) => d.id)];
  while (queue.length) {
    const id = queue.pop();
    if (!ids.has(id) && byId.has(id)) {
      ids.add(id);
      queue.push(...refsOf(byId.get(id)).map((x) => x.ref));
    }
    if (queue.length === 0) {
      queue.push(...c.request.amendments.filter((a) => !ids.has(a.id) && [...a.supersedes, ...a.adds].some((r) => ids.has(r))).map((a) => a.id));
    }
  }
  return ids;
}

function closureRecords(c, ids) {
  const out = [];
  for (const [sec, arrays] of DIFF_SECTIONS) {
    if (sec === 'units') continue;
    for (const arr of arrays) for (const r of c[sec][arr]) if (ids.has(r.id)) out.push(r);
  }
  return out;
}

// unit 에 결속된 결정: closure 레코드가 참조하는 UD(user_decision_refs·user_decision_ref·basis_refs), <U>#… WORKER_GAP 링크, closure DEC 의 resolved_gap_refs 가 가리키는 gap 결정(WORKER_GAP·REVIEW_ISSUE)
function boundDecisionIds(u, records, journal) {
  const refs = new Set(records.flatMap((r) => refsOf(r).map((x) => x.ref)).filter((ref) => ref.startsWith('UD-')));
  const gapKeys = new Set(records.flatMap((r) => r.resolved_gap_refs || []));
  return new Set(journal.filter((j) => j.type === 'USER_DECISION'
    && (refs.has(j.id) || (j.link?.kind === 'WORKER_GAP' && j.link.key.startsWith(`${u.id}#`))
      || (['WORKER_GAP', 'REVIEW_ISSUE'].includes(j.link?.kind) && gapKeys.has(j.link.key)))).map((j) => j.id));
}

function unitClosure(c, unitId, journal, conventions) {
  const u = unitOf(c, unitId);
  const byId = contractRecordsById(c);
  const boundByUnit = new Map(c.units.map((x) => {
    const records = closureRecords(c, closureIds(c, x, byId));
    return [x, { records, bound: boundDecisionIds(x, records, journal) }];
  }));
  const { records, bound } = boundByUnit.get(u);
  const boundAnywhere = new Set([...boundByUnit.values()].flatMap((x) => [...x.bound]));
  const userDecisions = journal.filter((j) => j.type === 'USER_DECISION');
  return {
    local: { unit: u, records, decisions: userDecisions.filter((j) => bound.has(j.id)) },
    global: {
      conventions,
      unbound_decisions: userDecisions.filter((j) => !boundAnywhere.has(j.id) && !['WORKER_GAP', 'REVIEW_ISSUE'].includes(j.link?.kind)),
      versions: VERSIONS,
    },
  };
}

// closure diff: local 은 unit 필드·레코드·결정을 ID/필드 단위로, global 은 바뀐 키 이름
function diffClosures(a, b) {
  const local = diffRecordArrays([a.local.unit], [b.local.unit], []);
  diffRecordArrays(a.local.records, b.local.records, local);
  diffRecordArrays(a.local.decisions, b.local.decisions, local);
  const global = [...new Set([...Object.keys(a.global), ...Object.keys(b.global)])].sort()
    .filter((k) => canon(a.global[k] ?? null) !== canon(b.global[k] ?? null));
  return { local, global };
}

function workerUnitPayload(c, unitId, journal) {
  const { local, global } = unitClosure(c, unitId, journal, null);
  const shownDecisions = new Set([...local.decisions, ...global.unbound_decisions]);
  const ownImps = new Set(local.unit.implementation_refs);
  const ownDec = (d) => d.implementation_refs.some((id) => ownImps.has(id));
  const pick = (sec, arr, keep = () => true) => local.records.filter((r) => c[sec][arr].includes(r) && keep(r));
  return `${encodeJson({
    unit: local.unit,
    request: { sources: pick('request', 'sources'), requirements: pick('request', 'requirements'), amendments: pick('request', 'amendments') },
    design: { contracts: pick('design', 'contracts'), acceptance: pick('design', 'acceptance') },
    implementation: { points: pick('implementation', 'points', (p) => ownImps.has(p.id)), tests: pick('implementation', 'tests') },
    approach: { decisions: pick('approach', 'decisions', ownDec) },
    dependencies: { points: pick('implementation', 'points', (p) => !ownImps.has(p.id)), decisions: pick('approach', 'decisions', (d) => !ownDec(d)) },
    user_decisions: journal.filter((j) => shownDecisions.has(j)),
  })}\n`;
}

function evidenceCandidates(c, unitId) {
  const decs = unitId === null ? c.approach.decisions : closureRecords(c, closureIds(c, unitOf(c, unitId))).filter((r) => r.id.startsWith('DEC-'));
  return decs.flatMap((d) => d.evidence.map((e) => ({ path: e.path, start_line: e.start_line, end_line: e.end_line, label: `${d.id} ${e.kind}` })));
}

// --- 리뷰어·수정자·unit 없는 워커 턴 입력과 DOC_GAP 동기화 ---
function featurePayload(c, journal) {
  const shown = Object.fromEntries(['schema_version', 'feature_id', 'stage', 'request', 'design', ...DOWNSTREAM].map((k) => [k, c[k]]));
  return `${encodeJson({ ...shown, user_decisions: scopedDecisions(journal, 'impl') })}\n`;
}

function gapKeysTaken(c, journal) {
  const linked = journal.filter((j) => j.type === 'USER_DECISION' && ['WORKER_GAP', 'REVIEW_ISSUE'].includes(j.link?.kind)).map((j) => j.link.key);
  return sortedUnique([...linked, ...(c.approach?.decisions || []).flatMap((d) => d.resolved_gap_refs || [])]);
}

// design 4.11: base → 현재 정본의 diff 가 전부 /approach/decisions 의 추가·수정이고, 바뀐 DEC 마다 현재 gap key 가 있고, 모든 gap key 가 바뀐 DEC 에 덮인다
function gapSync(base, c, gapKeys) {
  const violations = [];
  const covered = new Set();
  const locAfter = recordLocations(c);
  for (const d of diffItems(base, c)) {
    if (d.sec !== 'approach' || d.id === undefined || d.op === 'REMOVE') {
      violations.push(diag('DOC_GAP_SCOPE_EXCEEDED', d.pointer, `only decisions may be added or changed while resolving a gap (${d.op} ${d.pointer}${d.id === undefined ? '' : ` — ${d.id}`})`, d.id));
      continue;
    }
    const dec = c.approach.decisions[Number(locAfter.get(d.id).ptr.split('/')[3])];
    const keys = (dec.resolved_gap_refs || []).filter((k) => gapKeys.includes(k));
    if (keys.length === 0) violations.push(diag('DOC_GAP_SCOPE_EXCEEDED', d.pointer, `${d.id} changed without a current gap key in resolved_gap_refs`, d.id));
    keys.forEach((k) => covered.add(k));
  }
  for (const k of gapKeys) {
    if (!covered.has(k)) violations.push(diag('DOC_GAP_UNSYNCED', '/approach/decisions', `no added or changed decision carries gap key ${k} in resolved_gap_refs`));
  }
  return { synced: violations.length === 0, violations };
}

function readClosureDir(dir) {
  return { local: readContractJson(path.join(dir, 'local.json')), global: readContractJson(path.join(dir, 'global.json')) };
}

// --- CLI ---
function parseArgs(argv, spec) {
  const opts = {};
  const rest = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith('--')) { rest.push(a); continue; }
    const name = a.slice(2);
    if (!has(spec, name)) throw new EnvError(`unknown option ${a}`);
    if (spec[name] === 'flag') { opts[name] = true; continue; }
    if (i + 1 >= argv.length) throw new EnvError(`option ${a} needs a value`);
    opts[name] = argv[++i];
  }
  return { opts, rest };
}

function onePath(rest, usage) {
  if (rest.length !== 1) throw new EnvError(`usage: ${usage}`);
  return rest[0];
}

function main(argv) {
  const major = Number(process.versions.node.split('.')[0]);
  if (major < 18) throw new EnvError(`Node.js 18+ is required, found ${process.versions.node}`);
  const [command, ...args] = argv;
  if (command === 'version') {
    return `${JSON.stringify({ schema_version: SCHEMA_VERSION, canon_version: CANON_VERSION, checker_version: CHECKER_VERSION, toon: TOON_VERSION })}\n`;
  }
  if (command === 'decode') {
    const file = onePath(parseArgs(args, {}).rest, 'decode <file.toon>');
    return canon(decodeToon(readBytes(file)));
  }
  if (command === 'encode') {
    const file = onePath(parseArgs(args, {}).rest, 'encode <file.json>');
    return `${encodeJson(readContractJson(file))}\n`;
  }
  if (command === 'canon') {
    const { opts, rest } = parseArgs(args, { sha: 'flag' });
    const bytes = canon(readContractJson(onePath(rest, 'canon [--sha] <file.json>')));
    return opts.sha ? `${sha256(bytes)}\n` : bytes;
  }
  if (command === 'check') {
    const usage = 'check --stage DESIGN|IMPL --feature-id <id> --worktree <dir> [--baseline-tree <sha>] [--journal <file>] [--request-txt <file>] [--stale-base <current.json>] <contract.json>';
    const { opts, rest } = parseArgs(args, { stage: 'value', 'feature-id': 'value', worktree: 'value', 'baseline-tree': 'value', journal: 'value', 'request-txt': 'value', 'stale-base': 'value' });
    const file = onePath(rest, usage);
    if (!['DESIGN', 'IMPL'].includes(opts.stage) || !opts['feature-id'] || !opts.worktree) throw new EnvError(`usage: ${usage}`);
    let requestText = '';
    if (opts['request-txt']) {
      try { requestText = utf8(readBytes(opts['request-txt'])); } catch (e) { if (e instanceof EnvError) throw e; throw new Rejected([diag('EVIDENCE_REQUEST_TXT', '', 'request.txt is not valid UTF-8')]); }
    }
    const c = readContractJson(file);
    const found = checkContract(c, {
      stage: opts.stage, featureId: opts['feature-id'], worktree: opts.worktree, baselineTree: opts['baseline-tree'], journal: opts.journal, requestText,
    });
    const diags = opts['stale-base'] ? markStale(found, c, readContractJson(opts['stale-base'])) : found;
    if (diags.some((d) => !d.stale)) throw new Rejected(diags);
    return diags.map((d) => `${JSON.stringify(d)}\n`).join('');
  }
  if (command === 'ownership') {
    const usage = 'ownership --role ORCHESTRATOR|DESIGNER --target design|impl [--request-frozen <file>] [--design-accepted 0|1] [--doc-gap-base <file> --gap-keys <k,...>] <before.json|-> <after.json>';
    const { opts, rest } = parseArgs(args, { role: 'value', target: 'value', 'request-frozen': 'value', 'design-accepted': 'value', 'doc-gap-base': 'value', 'gap-keys': 'value' });
    if (rest.length !== 2 || !['ORCHESTRATOR', 'DESIGNER'].includes(opts.role) || !['design', 'impl'].includes(opts.target)
      || !['0', '1', undefined].includes(opts['design-accepted']) || (opts['doc-gap-base'] === undefined) !== (opts['gap-keys'] === undefined)
      || (opts.role === 'DESIGNER' && rest[0] === '-')) {
      throw new EnvError(`usage: ${usage}`);
    }
    const before = rest[0] === '-' ? null : readContractJson(rest[0]);
    const diags = ownershipDiags(before, readContractJson(rest[1]), {
      role: opts.role,
      target: opts.target,
      designAccepted: opts['design-accepted'] === '1',
      requestFrozen: opts['request-frozen'] ? readContractJson(opts['request-frozen']) : null,
      docGapBase: opts['doc-gap-base'] ? readContractJson(opts['doc-gap-base']) : null,
      gapKeys: (opts['gap-keys'] || '').split(',').filter((k) => k !== ''),
    });
    if (diags.length) throw new Rejected(diags);
    return '';
  }
  if (command === 'diff') {
    const { opts, rest } = parseArgs(args, { closure: 'flag' });
    if (rest.length !== 2) throw new EnvError('usage: diff <a.json> <b.json> | diff --closure <a-dir> <b-dir>');
    if (opts.closure) return `${canon(diffClosures(readClosureDir(rest[0]), readClosureDir(rest[1])))}\n`;
    return `${canon(diffContracts(readContractJson(rest[0]), readContractJson(rest[1])))}\n`;
  }
  if (command === 'project') {
    const usage = 'project --out <dir> [--scope-extensions <applied.json>] <contract.json>';
    const { opts, rest } = parseArgs(args, { out: 'value', 'scope-extensions': 'value' });
    const file = onePath(rest, usage);
    if (!opts.out) throw new EnvError(`usage: ${usage}`);
    const c = readContractJson(file);
    requireImpl(c);
    const ext = opts['scope-extensions'] ? readContractJson(opts['scope-extensions']) : [];
    if (!Array.isArray(ext) || !ext.every((e) => isObject(e) && typeof e.unit === 'string' && Array.isArray(e.paths) && e.paths.every((p) => typeof p === 'string' && canonicalPath(p)))) {
      throw new Rejected([diag('SCOPE_EXTENSION_SHAPE', '', 'scope extensions must be [{unit, paths[]}] with canonical paths')]);
    }
    const { scope, units } = projectContract(c, ext);
    fs.mkdirSync(opts.out, { recursive: true });
    fs.writeFileSync(path.join(opts.out, 'feature-scope.json'), `${JSON.stringify(scope, null, 2)}\n`);
    fs.writeFileSync(path.join(opts.out, 'implementation-units.json'), `${JSON.stringify(units, null, 2)}\n`);
    return '';
  }
  if (command === 'closure') {
    const usage = 'closure --unit <id> --conventions <file|-> [--journal <f>] [--out <dir>] <contract.json>';
    const { opts, rest } = parseArgs(args, { unit: 'value', journal: 'value', conventions: 'value', out: 'value' });
    const file = onePath(rest, usage);
    if (!opts.unit || opts.conventions === undefined) throw new EnvError(`usage: ${usage}`);
    const c = readContractJson(file);
    requireImpl(c);
    const conventions = utf8(opts.conventions === '-' ? fs.readFileSync(0) : readBytes(opts.conventions));
    const closure = unitClosure(c, opts.unit, readJournalFile(opts.journal, loadSchema()), conventions);
    if (!opts.out) return `${canon(closure)}\n`;
    fs.mkdirSync(opts.out, { recursive: true });
    fs.writeFileSync(path.join(opts.out, 'local.json'), canon(closure.local));
    fs.writeFileSync(path.join(opts.out, 'global.json'), canon(closure.global));
    return '';
  }
  if (command === 'evidence') {
    const usage = 'evidence --unit <id>|--all <contract.json>';
    const { opts, rest } = parseArgs(args, { unit: 'value', all: 'flag' });
    const file = onePath(rest, usage);
    if ((opts.unit === undefined) === (opts.all === undefined)) throw new EnvError(`usage: ${usage}`);
    const c = readContractJson(file);
    requireImpl(c);
    return `${JSON.stringify(evidenceCandidates(c, opts.all ? null : opts.unit))}\n`;
  }
  if (command === 'payload' && args[args.indexOf('--role') + 1] === 'worker-unit') {
    const usage = 'payload --role worker-unit --unit <id> [--journal <f>] <contract.json>';
    const { opts, rest } = parseArgs(args, { role: 'value', unit: 'value', journal: 'value' });
    const file = onePath(rest, usage);
    if (opts.role !== 'worker-unit' || !opts.unit) throw new EnvError(`usage: ${usage}`);
    const c = readContractJson(file);
    requireImpl(c);
    return workerUnitPayload(c, opts.unit, readJournalFile(opts.journal, loadSchema()));
  }
  if (command === 'payload' && ['reviewer', 'fixer', 'worker-feature'].includes(args[args.indexOf('--role') + 1])) {
    const usage = 'payload --role reviewer|fixer|worker-feature [--journal <f>] <contract.json>';
    const { opts, rest } = parseArgs(args, { role: 'value', journal: 'value' });
    const c = readContractJson(onePath(rest, usage));
    requireImpl(c);
    return featurePayload(c, readJournalFile(opts.journal, loadSchema()));
  }
  if (command === 'gap-sync') {
    const usage = 'gap-sync --base <doc-gap-contract-base.json> --gap-keys <k,...> [--journal <f>] <contract.json>';
    const { opts, rest } = parseArgs(args, { base: 'value', 'gap-keys': 'value', journal: 'value' });
    const file = onePath(rest, usage);
    if (!opts.base || !opts['gap-keys']) throw new EnvError(`usage: ${usage}`);
    return `${canon(gapSync(readContractJson(opts.base), readContractJson(file), opts['gap-keys'].split(',').filter((k) => k !== '')))}\n`;
  }
  if (command === 'gap-keys-taken') {
    const usage = 'gap-keys-taken [--journal <f>] <contract.json>';
    const { opts, rest } = parseArgs(args, { journal: 'value' });
    return `${canon(gapKeysTaken(readContractJson(onePath(rest, usage)), readJournalFile(opts.journal, loadSchema())))}\n`;
  }
  if (command === 'fingerprint-input' || command === 'payload') {
    const isFp = command === 'fingerprint-input';
    const usage = isFp
      ? `fingerprint-input --kind ${Object.keys(FINGERPRINT_PARTS).join('|')} [--with-versions] --worktree <dir> [--journal <f>] [--request-txt <f>] <contract.json>`
      : 'payload --role validator-design|validator-impl --worktree <dir> [--journal <f>] [--request-txt <f>] <contract.json>';
    const { opts, rest } = parseArgs(args, { kind: 'value', role: 'value', worktree: 'value', journal: 'value', 'request-txt': 'value', 'with-versions': 'flag' });
    const file = onePath(rest, usage);
    const valid = isFp ? has(FINGERPRINT_PARTS, opts.kind || '') : ['validator-design', 'validator-impl'].includes(opts.role) && !opts['with-versions'];
    if (!valid || !opts.worktree) throw new EnvError(`usage: ${usage}`);
    const o = { worktree: opts.worktree, journal: opts.journal, requestTxt: opts['request-txt'] };
    const c = readContractJson(file);
    if (!isFp) return validatorPayload(opts.role.slice(10), c, o);
    const versions = opts['with-versions'] ? `feature-contract-v1:versions\0${JSON.stringify(VERSIONS)}\0` : '';
    return fingerprintInput(opts.kind, c, o) + versions;
  }
  if (command === 'refs') {
    const usage = 'refs --stage design|impl|review --worktree <dir> [--journal <f>] [--request-txt <f>] [--diff <diff.json>] <contract.json> <spec-review.json|impl-review.json>';
    const { opts, rest } = parseArgs(args, { stage: 'value', worktree: 'value', journal: 'value', 'request-txt': 'value', diff: 'value' });
    if (rest.length !== 2 || !['design', 'impl', 'review'].includes(opts.stage) || !opts.worktree) throw new EnvError(`usage: ${usage}`);
    const diags = refsDiags(opts.stage, readContractJson(rest[0]), readContractJson(rest[1]), {
      worktree: opts.worktree, journal: opts.journal, diff: opts.diff ? readContractJson(opts.diff) : null,
    });
    if (diags.length) throw new Rejected(diags);
    return '';
  }
  if (command === 'journal') {
    const usage = 'journal --view all|design|impl [--ledger-lines N --ledger-sha S] <decisions.jsonl>';
    const { opts, rest } = parseArgs(args, { view: 'value', 'ledger-lines': 'value', 'ledger-sha': 'value' });
    const file = onePath(rest, usage);
    if (!['all', 'design', 'impl'].includes(opts.view)) throw new EnvError(`usage: ${usage}`);
    if ((opts['ledger-lines'] === undefined) !== (opts['ledger-sha'] === undefined) || (opts['ledger-lines'] !== undefined && !/^[0-9]+$/.test(opts['ledger-lines']))) {
      throw new EnvError(`usage: ${usage}`);
    }
    const ledger = opts['ledger-lines'] === undefined ? null : { lines: Number(opts['ledger-lines']), sha: opts['ledger-sha'] };
    const { records, diags } = readJournal(readBytes(file), loadSchema(), ledger);
    if (diags.length) throw new Rejected(diags);
    const scopes = { design: ['design'], impl: ['design', 'impl'] }[opts.view];
    const view = scopes ? records.filter((r) => r.type === 'USER_DECISION' && scopes.includes(r.scope)) : records;
    return `${canon(view)}\n`;
  }
  throw new EnvError(`unknown command ${JSON.stringify(command ?? '')} (version|decode|encode|canon|check|diff|ownership|fingerprint-input|payload|refs|journal|project|closure|evidence|gap-sync|gap-keys-taken)`);
}

try {
  process.stdout.write(main(process.argv.slice(2)));
} catch (e) {
  if (e instanceof Rejected) {
    process.stdout.write(e.diags.map((d) => `${JSON.stringify(d)}\n`).join(''));
    process.exitCode = 2;
  } else {
    process.stderr.write(`[feature-contract] ${e instanceof EnvError ? e.message : e.stack || e}\n`);
    process.exitCode = 1;
  }
}
