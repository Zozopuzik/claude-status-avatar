// Reading shell command lines well enough to classify them (never to run
// them). Agents write ordinary shell: chains, pipes, subshells, `bash -c`,
// heredocs, wrappers like `nice` or `npx`. Each simple command is handed to a
// visitor with its words, its output redirections and the folder it would run
// in (a `cd` earlier in the line moves it).

import { homedir } from 'node:os';
import { basename, isAbsolute, join, normalize, resolve } from 'node:path';

/** An absolute, normalised path for a word that names a file. */
export function resolvePath(p, cwd) {
  let s = String(p ?? '');
  const home = homedir();
  if (s === '~') s = home;
  else if (s.startsWith('~/')) s = join(home, s.slice(2));
  s = s.replace(/^\$HOME(?=\/|$)/, home).replace(/^\$\{HOME\}(?=\/|$)/, home);
  return normalize(isAbsolute(s) ? s : resolve(cwd || '/', s));
}

const KEYWORDS = new Set(['if', 'then', 'elif', 'else', 'fi', 'while', 'until', 'do', 'done', '!', '{', '}', 'time', 'case', 'esac', 'select', 'function']);

/**
 * Splits a command line into simple commands: at ; & && || | newlines and
 * parentheses, outside quotes. Heredoc bodies are data, not commands, and are
 * skipped. Commands inside $(...), `...`, <(...) and >(...) are returned too
 * (but not from inside single quotes, where they are plain text).
 */
export function splitCommands(line) {
  const s = String(line ?? '');
  const out = [];
  let cur = '';
  let q = null;
  const heredocs = [];
  const push = () => {
    const t = cur.trim();
    if (t) out.push(t);
    cur = '';
  };
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q === "'") {
      if (c === "'") q = null;
      cur += c;
      continue;
    }
    if (c === '\\' && i + 1 < s.length) { cur += c + s[++i]; continue; }
    if (q === '"' && c === '"') { q = null; cur += c; continue; }
    // Command substitution, in double quotes too.
    if ((c === '$' && s[i + 1] === '(' && s[i + 2] !== '(') || ((c === '<' || c === '>') && s[i + 1] === '(' && !q)) {
      const start = i + 2;
      let depth = 1;
      let j = start;
      let iq = null;
      for (; j < s.length && depth > 0; j++) {
        const d = s[j];
        if (iq) { if (d === iq) iq = null; continue; }
        if (d === "'" || d === '"') iq = d;
        else if (d === '(') depth++;
        else if (d === ')') depth--;
      }
      out.push(...splitCommands(s.slice(start, j - 1)));
      cur += ' __SUB__ ';
      i = j - 1;
      continue;
    }
    if (c === '`') {
      const j = s.indexOf('`', i + 1);
      const end = j < 0 ? s.length : j;
      out.push(...splitCommands(s.slice(i + 1, end)));
      cur += ' __SUB__ ';
      i = end;
      continue;
    }
    if (q === '"') { cur += c; continue; }
    if (c === '"' || c === "'") { q = c; cur += c; continue; }
    if (c === '<' && s[i + 1] === '<' && s[i + 2] !== '<') {
      // <<EOF, <<-EOF, <<'EOF', <<"EOF": remember the end marker.
      const m = /^<<(-?)\s*(['"]?)([A-Za-z0-9_.-]+)\2/.exec(s.slice(i));
      if (m) {
        heredocs.push({ word: m[3], strip: m[1] === '-' });
        cur += ' ';
        i += m[0].length - 1;
        continue;
      }
    }
    if (c === '\n') {
      push();
      // Skip the bodies of heredocs that started on this line.
      while (heredocs.length) {
        const h = heredocs.shift();
        let j = i + 1;
        for (;;) {
          const e = s.indexOf('\n', j);
          const ln = s.slice(j, e < 0 ? s.length : e);
          const done = (h.strip ? ln.replace(/^\t+/, '') : ln).trim() === h.word;
          j = e < 0 ? s.length : e + 1;
          if (done || e < 0) break;
        }
        i = j - 1;
      }
      continue;
    }
    if (c === '|' && s[i - 1] === '>') { cur += c; continue; } // >| is a redirection, not a pipe
    if (c === ';' || c === '|' || c === '(' || c === ')') { push(); continue; }
    if (c === '&') {
      if (s[i + 1] === '>' || s[i - 1] === '>' || s[i - 1] === '<') { cur += c; continue; } // &> and >&2
      push();
      continue;
    }
    cur += c;
  }
  push();
  return out.map(stripKeywords).filter(Boolean);
}

function stripKeywords(cmd) {
  let t = cmd.trim();
  for (;;) {
    const m = /^(\S+)\s*/.exec(t);
    if (!m || !KEYWORDS.has(m[1])) break;
    t = t.slice(m[0].length);
  }
  return t;
}

/** Output redirections of one simple command: [{fd, target}] (dups like 2>&1 excluded). */
export function redirects(cmd) {
  const out = [];
  let q = null;
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if (q) { if (c === q) q = null; else if (c === '\\' && q === '"') i++; continue; }
    if (c === '"' || c === "'") { q = c; continue; }
    if (c === '\\') { i++; continue; }
    if (c !== '>') continue;
    if (cmd[i - 1] === '-' || cmd[i - 1] === '=') continue; // -> and => in text
    let fd = '';
    for (let k = i - 1; k >= 0 && /[0-9&]/.test(cmd[k]); k--) fd = cmd[k] + fd;
    let j = i + 1;
    if (cmd[j] === '>' || cmd[j] === '|') j++;
    while (cmd[j] === ' ' || cmd[j] === '\t') j++;
    if (cmd[j] === '&') { i = j; continue; } // >&2, >&-
    let target = '';
    let tq = null;
    for (; j < cmd.length; j++) {
      const d = cmd[j];
      if (tq) { if (d === tq) { tq = null; continue; } target += d; continue; }
      if (d === '"' || d === "'") { tq = d; continue; }
      if (/[\s;|&<>()]/.test(d)) break;
      target += d;
    }
    if (target) out.push({ fd: fd || '1', target });
    i = j - 1;
  }
  return out;
}

/** Words of one simple command, quotes removed, redirections taken out. */
export function words(cmd) {
  const w = [];
  let cur = '';
  let q = null;
  let has = false;
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if (q) {
      if (c === q) { q = null; continue; }
      if (c === '\\' && q === '"' && i + 1 < cmd.length) { cur += cmd[++i]; continue; }
      cur += c;
      continue;
    }
    if (c === '"' || c === "'") { q = c; has = true; continue; }
    if (c === '\\' && i + 1 < cmd.length) { cur += cmd[++i]; has = true; continue; }
    if (/\s/.test(c)) { if (has || cur) w.push(cur); cur = ''; has = false; continue; }
    cur += c;
    has = true;
  }
  if (has || cur) w.push(cur);
  // Redirections are not arguments: "> file", "2>&1", ">file", "&>file".
  const out = [];
  for (let i = 0; i < w.length; i++) {
    const t = w[i];
    if (/^[0-9&]*>>?\|?$/.test(t) || /^[0-9]*<$/.test(t)) { i++; continue; }
    if (/^[0-9&]*>>?\|?./.test(t) || /^[0-9]*<[^<(]/.test(t) || /^[0-9]*>&/.test(t)) continue;
    out.push(t);
  }
  return out;
}

const prog = (w) => basename(w[0] ?? '');
const ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*=/;

/** Option letters of wrappers that take a value. */
const VALUE_OPTS = {
  sudo: /^-[ughpCDrtU]$/, doas: /^-[uC]$/, nice: /^-n$/, ionice: /^-[cnp]$/, timeout: /^-[sk]$/,
  gtimeout: /^-[sk]$/, xcrun: /^(-sdk|--sdk|--toolchain|-toolchain)$/, stdbuf: /^-[ioe]$/, env: /^-[uSC]$/,
  xargs: /^-[IJLnPsEd]$/, npx: /^(-p|--package)$/, bunx: /^(-p|--package)$/, arch: /^$/,
};

/**
 * Peels wrappers off a command: env assignments, sudo, nice, timeout, xargs,
 * xcrun, npx and friends. Returns {words, sudo}: the command that really
 * runs, and whether sudo was on the way.
 */
export function unwrap(input) {
  let w = [...input];
  let sudo = false;
  for (let guard = 0; guard < 10; guard++) {
    while (w.length && ASSIGN.test(w[0])) w.shift();
    const p = prog(w);
    if (['sudo', 'doas', 'command', 'exec', 'nohup', 'time', 'nice', 'ionice', 'caffeinate', 'env', 'xargs', 'timeout',
      'gtimeout', 'stdbuf', 'unbuffer', 'chronic', 'builtin', 'xcrun', 'arch', 'npx', 'bunx', 'pnpx'].includes(p) && w.length > 1) {
      if (p === 'sudo' || p === 'doas') sudo = true;
      if (p === 'xcrun' && /^(--find|-f|--show-sdk-path|--show-sdk-version|-show-sdk-path)$/.test(w[1])) break;
      w.shift();
      while (w.length > 1 && w[0].startsWith('-')) {
        const opt = w.shift();
        if (VALUE_OPTS[p]?.test(opt) && w.length > 1) w.shift();
        if (opt === '--') break;
      }
      while (w.length && ASSIGN.test(w[0])) w.shift();
      if ((p === 'timeout' || p === 'gtimeout') && /^\d+(\.\d+)?[smhd]?$/.test(w[0] ?? '') && w.length > 1) w.shift();
      continue;
    }
    if ((p === 'pnpm' || p === 'yarn' || p === 'bun') && (w[1] === 'dlx' || (p === 'bun' && w[1] === 'x')) && w.length > 2) {
      w = w.slice(2);
      while (w.length > 1 && w[0].startsWith('-')) w.shift();
      continue;
    }
    if (p === 'npm' && w[1] === 'exec' && w.length > 2) {
      w = w.slice(2);
      while (w.length > 1 && w[0].startsWith('-')) { if (w.shift() === '--') break; }
      continue;
    }
    break;
  }
  return { words: w, sudo };
}

const SHELLS = new Set(['sh', 'bash', 'zsh', 'dash', 'ksh', 'fish', 'csh', 'tcsh']);

/** The script a `bash -c '...'` or `eval ...` runs, or null. */
function innerScript(w) {
  const p = prog(w);
  if (p === 'eval') return w.slice(1).join(' ');
  if (SHELLS.has(p)) {
    const i = w.findIndex((x, k) => k > 0 && /^-[a-zA-Z]*c[a-zA-Z]*$/.test(x));
    if (i > 0 && w[i + 1] != null) return w[i + 1];
  }
  return null;
}

/**
 * Calls `visit({words, raw, cwd, root, sudo, redirects})` for every simple
 * command in `line`, scripts inside `bash -c` and `eval` included, following
 * `cd` (`cwd` moves, `root`, the agent's folder, stays).
 * Stops at the first visit that returns something and returns that.
 */
export function visitCommands(line, cwd, visit, depth = 0, root = cwd) {
  let dir = cwd;
  for (const raw of splitCommands(line)) {
    const { words: w, sudo } = unwrap(words(raw));
    if (!w.length) continue;
    const p = prog(w);
    if ((p === 'cd' || p === 'pushd') && w.length <= 2) {
      const target = w[1] && w[1] !== '-' ? w[1] : '~';
      if (!/[$`*?]/.test(target)) dir = resolvePath(target, dir);
      continue;
    }
    const inner = depth < 4 ? innerScript(w) : null;
    if (inner != null) {
      const hit = visitCommands(inner, dir, visit, depth + 1, root);
      if (hit) return hit;
      continue;
    }
    const hit = visit({ words: w, raw, cwd: dir, root, sudo, redirects: redirects(raw) });
    if (hit) return hit;
  }
  return null;
}

/**
 * git's subcommand and its arguments, past the global options
 * (-C <path>, -c <k=v>, --git-dir=…, --no-pager, -P …).
 */
export function gitCommand(args) {
  let i = 0;
  while (i < args.length) {
    const a = args[i];
    if (a === '-C' || a === '-c' || a === '--git-dir' || a === '--work-tree' || a === '--namespace' || a === '--exec-path') { i += 2; continue; }
    if (a.startsWith('-')) { i++; continue; }
    return { sub: a, rest: args.slice(i + 1) };
  }
  return { sub: null, rest: [] };
}
