// Which skills reach the overlay's agents. No model call: it starts the agent
// the way the sidecar does (same options), asks Claude Code what it loaded,
// and compares that with what is installed.
//   node scripts/skills-check.mjs [folder ...]   (default: the overlay's profiles)
import { query } from '@anthropic-ai/claude-agent-sdk';
import { readdirSync, readFileSync, existsSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { AsyncQueue, OVERLAY_PLUGIN, agentOptions } from '../lib.mjs';

const home = homedir();
const broken = [];
const isDir = (p) => {
  try {
    return statSync(p).isDirectory();
  } catch {
    broken.push(p); // a symlink to a folder that is gone
    return false;
  }
};
const dirs = (p) => (existsSync(p) ? readdirSync(p).filter((n) => !n.startsWith('.') && isDir(join(p, n))) : []);

// --- installed --------------------------------------------------------------
const installed = new Map(); // skill -> where it comes from
for (const s of dirs(join(home, '.claude/skills'))) if (s !== 'synced') installed.set(s, '~/.claude/skills');
for (const acct of dirs(join(home, '.claude/skills/synced'))) {
  for (const s of dirs(join(home, '.claude/skills/synced', acct))) installed.set(s, 'claude.ai (синхронизированный скилл)');
}
const settings = JSON.parse(readFileSync(join(home, '.claude/settings.json'), 'utf8'));
const pluginsFile = join(home, '.claude/plugins/installed_plugins.json');
const plugins = existsSync(pluginsFile) ? JSON.parse(readFileSync(pluginsFile, 'utf8')).plugins ?? {} : {};
for (const [id, list] of Object.entries(plugins)) {
  const enabled = settings.enabledPlugins?.[id] === true;
  for (const inst of [].concat(list)) {
    for (const s of dirs(join(inst.installPath, 'skills'))) installed.set(`${id.split('@')[0]}:${s}`, `плагин ${id}${enabled ? '' : ' (выключен)'}`);
  }
}
for (const acct of dirs(join(home, '.claude/plugins/synced'))) {
  for (const p of dirs(join(home, '.claude/plugins/synced', acct))) {
    // The folder may be an id; the plugin's own name is in its manifest.
    let name = p.replace(/~g\d+$/, '');
    try {
      name = JSON.parse(readFileSync(join(home, '.claude/plugins/synced', acct, p, '.claude-plugin/plugin.json'), 'utf8')).name || name;
    } catch {
      /* no manifest: keep the folder name */
    }
    for (const s of dirs(join(home, '.claude/plugins/synced', acct, p, 'skills'))) installed.set(`${name}:${s}`, 'claude.ai (синхронизированный плагин)');
  }
}

for (const s of dirs(join(OVERLAY_PLUGIN, 'skills'))) installed.set(`overlay:${s}`, 'плагин оверлея (sidecar/overlay-plugin)');

// --- what the overlay's agent gets --------------------------------------------
async function loaded(cwd) {
  const inbox = new AsyncQueue();
  const q = query({
    prompt: inbox,
    options: agentOptions(cwd, { canUseTool: async () => ({ behavior: 'deny', message: 'check only' }) }),
  });
  try {
    const init = await q.initializationResult();
    return init.commands.map((c) => c.name);
  } finally {
    inbox.close();
    q.close();
  }
}

if (broken.length) console.log('Битые ссылки (скилла там нет): ' + broken.map((p) => p.replace(home, '~')).join(', '));

let folders = process.argv.slice(2);
if (!folders.length) {
  const cfgFile = join(home, 'Library/Application Support/ClaudeStatusAvatar/config.json');
  const cfg = JSON.parse(readFileSync(cfgFile, 'utf8'));
  folders = cfg.projects.map((p) => (p.launchPath || p.paths[0]).replace(/^~(?=\/|$)/, home));
}

for (const cwd of folders) {
  const names = new Set(await loaded(cwd));
  console.log(`\nПрофиль ${cwd}: Claude Code загрузил ${names.size} команд и скиллов`);
  const missing = [];
  for (const [skill, from] of [...installed].sort()) {
    const ok = names.has(skill) || [...names].some((n) => n.endsWith(':' + skill) || n === skill.split(':').pop());
    console.log(`  ${ok ? 'да ' : 'НЕТ'}  ${skill}  (${from})`);
    if (!ok) missing.push(skill);
  }
  console.log(missing.length ? `  не доходят: ${missing.join(', ')}` : '  все установленные скиллы доходят');
}
