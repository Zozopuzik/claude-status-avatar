// What an overlay agent may do on its own, and what needs a person.
//
// Agents run in Claude Code's `auto` permission mode: ordinary work (reading,
// editing the project, running tests and builds) goes ahead without asking.
// A short list of actions is critical and always comes to the overlay as an
// "Разрешить / Отклонить" card (see CRITICAL below and the README). Roles add
// their own limits on top (the reviewer and QA do not edit code, the
// researcher only reads); those are hard denials, not questions.
//
// Shell commands are read with shell.mjs: chains, pipes, subshells, `bash -c`,
// `eval`, heredocs, `cd`, wrappers (sudo, nice, timeout, npx, …). Every rule
// is unit-tested (test/policy.test.mjs).

import { existsSync, realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, join, normalize } from 'node:path';
import { gitCommand, redirects, resolvePath, splitCommands, unwrap, visitCommands, words } from './shell.mjs';

export { resolvePath, splitCommands, words };

/** The categories of critical actions, in the words the card shows. */
export const CRITICAL = {
  push: 'git push и force push',
  commit: 'коммиты и другие записи в историю git',
  'send-out': 'отправка данных наружу',
  'rm-rf': 'rm -rf',
  'delete-outside': 'удаление файлов и папок вне рабочей папки',
  deploy: 'деплой и релизы',
  secrets: 'секреты и .env',
  payments: 'платежи',
  messages: 'сообщения людям',
  'global-settings': 'изменение глобальных настроек',
};

const FILE_TOOLS = new Set(['Read', 'Write', 'Edit', 'MultiEdit', 'NotebookEdit']);
const WRITE_TOOLS = new Set(['Write', 'Edit', 'MultiEdit', 'NotebookEdit']);
const prog = (w) => basename(w[0] ?? '');

function inside(path, dir) {
  const d = normalize(dir).replace(/\/+$/, '');
  return path === d || path.startsWith(d + '/');
}

/** Temp folders an agent may clean up without asking. */
export function tempDirs() {
  const t = normalize(tmpdir()).replace(/\/+$/, '');
  return [...new Set([t, '/tmp', '/private/tmp', '/var/folders', '/private/var/folders'])];
}

/**
 * Where rm -rf goes without asking: /tmp and $TMPDIR (with their /private
 * twins), not the whole of /var/folders.
 */
export function scratchDirs() {
  const t = normalize(tmpdir()).replace(/\/+$/, '');
  const dirs = ['/tmp', '/private/tmp', t];
  if (t.startsWith('/var/')) dirs.push('/private' + t);
  if (t.startsWith('/private/var/')) dirs.push(t.slice('/private'.length));
  return [...new Set(dirs)];
}

/**
 * rm -rf that only clears scratch: every target is a named thing strictly
 * inside /tmp or $TMPDIR (not the temp folder itself, not a glob over it),
 * through symlinks too, and outside the agent's own folder, so a project that
 * lives in /tmp still asks. A variable other than $TMPDIR, a substitution or
 * targets fed by xargs are unknown, and unknown asks.
 */
function scratchOnly(targets, cwd, root, raw) {
  if (!targets.length || /\bxargs\b/.test(raw)) return false;
  const roots = scratchDirs();
  const under = (p) => roots.some((d) => {
    if (!p.startsWith(d + '/')) return false;
    const first = p.slice(d.length + 1).split('/')[0];
    return first !== '' && first !== '.' && first !== '..' && !/[*?[\]]/.test(first);
  });
  const realRoot = root ? realish(root) : null;
  return targets.every((t) => {
    const s = String(t).replace(/^\$TMPDIR(?=\/|$)/, tmpdir()).replace(/^\$\{TMPDIR\}(?=\/|$)/, tmpdir());
    if (!s || /[$`{}]/.test(s)) return false;
    const path = resolvePath(s, cwd);
    const real = realish(path);
    if (root && (inside(path, root) || inside(real, realRoot))) return false;
    return under(path) && under(real);
  });
}

/** The real path, symlinks resolved through the deepest part that exists. */
function realish(path) {
  let p = path;
  const tail = [];
  while (p !== '/' && !existsSync(p)) {
    tail.unshift(basename(p));
    p = dirname(p);
  }
  try {
    return join(realpathSync(p), ...tail);
  } catch {
    return path;
  }
}

/** Short option clusters: does `-sSLo` contain `o`? */
const hasShort = (args, letters) => args.some((a) => /^-[a-zA-Z]+$/.test(a) && [...a.slice(1)].some((c) => letters.includes(c)));
const hasLong = (args, re) => args.some((a) => re.test(a));

// ---------------------------------------------------------------------------
// Secrets and global files.

const SECRET_NAME = /^(\.env(\..+)?|\.envrc|.*\.pem|.*\.p12|.*\.pfx|.*\.key|id_rsa.*|id_ed25519.*|id_ecdsa.*|id_dsa.*|\.netrc|\.npmrc|\.pypirc|\.pgpass|\.my\.cnf|\.git-credentials|.*\.keystore|.*\.jks|.*\.mobileprovision|service[-_]?account.*\.json)$/i;
const SECRET_DATA_NAME = /^(credentials?|secrets?)([._-][^/]*)?$/i;
const CODE_EXT = /\.(ts|tsx|js|jsx|mjs|cjs|swift|m|mm|h|c|cc|cpp|hpp|py|rb|go|rs|java|kt|kts|cs|php|scala|dart|ex|exs|vue|svelte|sql|graphql|md|mdx|test\.[a-z]+|spec\.[a-z]+)$/i;
const SECRET_OK = /^\.env\.(example|sample|template|dist|defaults|test|ci)(\..+)?$|\.example$|\.sample$|\.template$|\.pub$/i;
/** Files under home that hold credentials of tools. */
const SECRET_HOME = ['.config/gh/hosts.yml', '.docker/config.json', '.aws/credentials', '.aws/config', '.kube/config',
  '.git-credentials', '.netrc', '.npmrc', '.pypirc', '.pgpass', '.config/hub', '.vault-token', '.config/op'];

/** A file whose content is a secret (.env, keys, credentials). */
export function isSecretPath(p, cwd) {
  const raw = String(p ?? '');
  const name = basename(raw);
  if (!name || SECRET_OK.test(name)) return false;
  if (SECRET_NAME.test(name)) return true;
  if (SECRET_DATA_NAME.test(name) && !CODE_EXT.test(name)) return true;
  if (cwd !== undefined || raw.startsWith('~') || raw.startsWith('/')) {
    const abs = resolvePath(raw, cwd ?? '/');
    if (SECRET_HOME.some((f) => inside(abs, join(homedir(), f)))) return true;
  }
  return false;
}

/** Files and folders outside the project whose change changes the machine or the account. */
export function isGlobalSettingsPath(p, cwd, root = cwd) {
  const path = resolvePath(p, cwd);
  if (root && inside(path, resolvePath(root, '/'))) return false;
  const home = homedir();
  const dotfiles = ['.zshrc', '.zprofile', '.zshenv', '.zlogin', '.bashrc', '.bash_profile', '.profile', '.gitconfig',
    '.gitignore_global', '.npmrc', '.yarnrc', '.netrc', '.vimrc', '.tmux.conf', '.claude.json', '.mcp.json', '.ssh'];
  if (dotfiles.some((f) => path === join(home, f))) return true;
  const dirs = ['.claude', '.ssh', '.gnupg', '.aws', '.kube', '.docker', '.config', 'Library/Preferences',
    'Library/LaunchAgents', 'Library/Application Support/ClaudeStatusAvatar'];
  if (dirs.some((d) => inside(path, join(home, d)))) return true;
  return ['/etc', '/private/etc', '/Library', '/System', '/usr', '/opt/homebrew/etc'].some((d) => inside(path, d));
}

/** File arguments of a command that reads or sends file contents (not patterns, not messages). */
function fileArgs(w) {
  const p = prog(w);
  const args = w.slice(1);
  const plain = args.filter((a) => !a.startsWith('-'));
  const at = args.flatMap((a) => (/(^|=)@/.test(a) ? [a.replace(/^.*?@/, '')] : [])); // curl -d @.env, -F f=@.env
  if (/^(grep|egrep|fgrep|rg|ag|ack)$/.test(p)) return plain.slice(1).concat(at);
  if (p === 'git' && /^(show|cat-file)$/.test(gitCommand(args).sub ?? '')) return plain.map((a) => a.split(':').pop());
  if (/^(cat|less|more|head|tail|bat|source|\.|cp|mv|scp|rsync|base64|xxd|od|strings|nl|sed|awk|cut|sort|uniq|open|code|vim|vi|nano|emacs|tee|diff|cmp|jq|yq|dotenv|zip|tar|gpg|openssl|pbcopy|wc|tr|column|readlink|stat|file)$/.test(p)) {
    return plain.concat(at);
  }
  if (/^(curl|wget|http|https|xh|scp|sftp)$/.test(p)) return at;
  return [];
}

// ---------------------------------------------------------------------------
// Critical actions in the shell.

/** Hosts on this Mac: sending to them is testing, not sending out. */
const LOCAL_HOST = /^(localhost|127\.\d+\.\d+\.\d+|0\.0\.0\.0|\[?::1\]?|[\w.-]+\.localhost|[\w-]+\.local)$/i;

/** The hosts of the URLs among the arguments ("https://api.x.io/y" -> "api.x.io"). */
function urlHosts(args) {
  return args.flatMap((a) => {
    const m = /^(?:[a-z][a-z0-9+.-]*:\/\/)(?:[^@/?#]*@)?(\[[^\]]*\]|[^:/?#]+)/i.exec(a);
    if (m) return [m[1]];
    if (/^:\d+(\/|$)/.test(a)) return ['localhost']; // httpie's :3000/path
    if (/^(localhost|127\.0\.0\.1)(:\d+)?(\/|$)/i.test(a)) return [a.split(/[:/]/)[0]];
    return [];
  });
}

/** Every URL goes to this Mac. No URL at all: unknown, so not local. */
const allLocal = (hosts) => hosts.length > 0 && hosts.every((h) => LOCAL_HOST.test(h));

/** A request that carries data or changes something on the server. */
function sendsData(p, args) {
  if (/^(curl)$/.test(p)) {
    const method = args.find((a, i) => /^(-X|--request)$/.test(args[i - 1] ?? '') && !/^(GET|HEAD|OPTIONS)$/i.test(a)) ||
      args.find((a) => /^(-X|--request=)(?!GET$|HEAD$|OPTIONS$)[A-Z]+$/i.test(a));
    return Boolean(method) || hasShort(args, 'dFT') || args.some((a) => /^-[dFT].+/.test(a)) ||
      hasLong(args, /^--(data|data-raw|data-binary|data-urlencode|data-ascii|json|form|form-string|upload-file)(=|$)/);
  }
  if (p === 'wget') {
    return hasLong(args, /^--(post-data|post-file|body-data|body-file)(=|$)/) ||
      args.some((a, i) => (/^--method=/i.test(a) && !/=(GET|HEAD|OPTIONS)$/i.test(a)) ||
        (a === '--method' && !/^(GET|HEAD|OPTIONS)$/i.test(args[i + 1] ?? '')));
  }
  // httpie / xh: a method word, or request items (name=value, name:=json, field@file).
  const plain = args.filter((a) => !a.startsWith('-'));
  return /^(POST|PUT|PATCH|DELETE)$/i.test(plain[0] ?? '') || plain.slice(1).some((a) => /^[^:=@/]+(=|:=|@)/.test(a)) ||
    hasLong(args, /^--(form|multipart|raw)(=|$)/) || hasShort(args, 'f');
}

const PAY_HOSTS = /api\.stripe\.com|api\.paypal\.com|api-m\.(sandbox\.)?paypal\.com|api\.braintreegateway|checkout\.adyen|connect\.squareup|api\.lemonsqueezy|api\.paddle\.com|api\.revenuecat/i;
const MSG_HOSTS = /hooks\.slack\.com|slack\.com\/api\/chat|api\.telegram\.org|discord(app)?\.com\/api\/webhooks|api\.twilio\.com|graph\.microsoft\.com\/.*\/(sendMail|messages)|api\.sendgrid\.com|api\.mailgun\.net|api\.postmarkapp\.com|api\.resend\.com|gmail\.googleapis\.com\/.*\/send/i;

function npmScript(w) {
  const p = prog(w);
  if (!/^(npm|pnpm|yarn|bun)$/.test(p)) return null;
  const a = w.slice(1);
  if (a[0] === 'run' || a[0] === 'run-script') return a[1] ?? null;
  if (p !== 'npm' && a[0] && !a[0].startsWith('-') && !/^(install|i|add|remove|test|build|exec|dlx|x|ci|why|list|ls|init|create|outdated|audit|info|view|link|unlink|publish|pack|version|config|cache|store)$/.test(a[0])) return a[0];
  return null;
}

/** Script names that ship: deploy, release, publish, ship (first part: build:release does not). */
const SHIPS = (name) => /^(deploy|release|publish|ship|promote)([:._-]|$)/.test(name ?? '');

const DEPLOY = [
  [/^(vercel|netlify)$/, (w) => w.length === 1 || /^(deploy|promote|alias|rollback)$/.test(w[1] ?? '') || w.includes('--prod') || w.includes('-p')],
  [/^(fly|flyctl)$/, (w) => /^(deploy|releases|scale|secrets)$/.test(w[1] ?? '')],
  [/^firebase$/, (w) => w.includes('deploy') || w.some((x) => /^hosting:channel:deploy|^appdistribution/.test(x))],
  [/^wrangler$/, (w) => /^(deploy|publish|rollback|secret)$/.test(w[1] ?? '') || (w[1] === 'pages' && w.includes('deploy'))],
  [/^eas$/, (w) => /^(submit|update)$/.test(w[1] ?? '') || w.includes('--auto-submit')],
  [/^fastlane$/, (w) => w.slice(1).some((x) => /release|beta|deploy|submit|upload|production|appstore|app_store|testflight|play_store|playstore|supply|deliver|pilot/i.test(x))],
  [/^(npm|pnpm|yarn|bun)$/, (w) => w[1] === 'publish' || SHIPS(npmScript(w))],
  [/^(cargo|gem|twine|poetry|flit|hatch)$/, (w) => w.includes('publish') || (w[0] === 'twine' && w[1] === 'upload') || (w[0] === 'gem' && w[1] === 'push')],
  [/^pod$/, (w) => w[1] === 'trunk' && w[2] === 'push'],
  [/^(terraform|tofu|pulumi)$/, (w) => /^(apply|destroy|up|import)$/.test(w[1] ?? '')],
  [/^kubectl$/, (w) => /^(apply|delete|rollout|scale|set|patch|replace|edit|create|drain|cordon)$/.test(w[1] ?? '')],
  [/^helm$/, (w) => /^(install|upgrade|uninstall|rollback|delete)$/.test(w[1] ?? '')],
  [/^docker$/, (w) => w[1] === 'push' || (w[1] === 'buildx' && w.includes('--push')) || (w[1] === 'image' && w[2] === 'push')],
  [/^(heroku|serverless|sls|sst|cdk|amplify|railway|render|doctl|gcloud|az)$/, (w) => w.some((x) => /^(deploy|release|publish|promote)$/.test(x))],
  [/^aws$/, (w) => w.some((x) => /^(deploy|update-function-code|update-service|create-deployment|put-secret-value|create-invalidation)$/.test(x)) ||
    (w[1] === 's3' && /^(sync|cp|mv)$/.test(w[2] ?? '') && /^s3:\/\//.test(w.filter((x) => !x.startsWith('-')).pop() ?? '')) ||
    (w[1] === 's3' && /^(rm|rb)$/.test(w[2] ?? ''))],
  [/^gh$/, (w) => (w[1] === 'release' && /^(create|upload|edit|delete)$/.test(w[2] ?? '')) || (w[1] === 'workflow' && w[2] === 'run')],
  [/^make$/, (w) => w.slice(1).some((x) => /^(deploy|publish|ship|promote)/.test(x))],
  [/^(\.\/)?(deploy|release|publish)[\w.-]*$/, () => true],
];

function bashCritical({ words: w, raw, cwd, root: agentRoot, sudo, redirects: outs }) {
  const p = prog(w);
  const args = w.slice(1);
  if (sudo) return { category: 'global-settings', reason: `sudo ${w.slice(0, 3).join(' ')}` };

  if (p === 'git') {
    const { sub, rest } = gitCommand(args);
    const stopping = rest.some((a) => /^--(abort|quit|skip|show-current-patch)$/.test(a));
    if (/^(commit|merge|rebase|cherry-pick|revert|am|commit-tree)$/.test(sub ?? '') && !stopping &&
        !(sub === 'commit' && rest.includes('--dry-run'))) {
      return { category: 'commit', reason: `git ${sub}` };
    }
    if (sub === 'push') {
      const force = rest.some((a) => /^(-f|--force|--force-with-lease.*|--force-if-includes|--mirror|--delete|-d)$/.test(a) || /^\+/.test(a)) || hasShort(rest, 'f');
      return { category: 'push', reason: force ? 'git push --force' : 'git push' };
    }
    if (sub === 'clean' && (hasShort(rest, 'f') || rest.includes('--force'))) {
      return { category: 'rm-rf', reason: 'git clean -f удаляет неотслеживаемые файлы, в том числе .env' };
    }
    if (sub === 'config' && args.some((a) => a === '--global' || a === '--system')) {
      const writes = rest.some((a) => /^--(unset|unset-all|add|replace-all|edit|rename-section|remove-section)$|^-e$/.test(a)) ||
        rest.filter((a) => !a.startsWith('-')).length >= 2;
      if (writes) return { category: 'global-settings', reason: 'git config --global' };
    }
  }
  if (p === 'gh') {
    if (args[0] === 'pr' && args[1] === 'merge') return { category: 'push', reason: 'gh pr merge' };
    if (args[0] === 'repo' && /^(delete|archive|rename|edit)$/.test(args[1] ?? '')) return { category: 'delete-outside', reason: `gh repo ${args[1]}` };
    if (args[0] === 'repo' && args[1] === 'create') return { category: 'push', reason: 'gh repo create' };
    if ((args[0] === 'pr' || args[0] === 'issue') && /^(create|comment|review|close|reopen|edit|lock)$/.test(args[1] ?? '')) {
      return { category: 'messages', reason: `gh ${args[0]} ${args[1]}: видно людям` };
    }
    if (args[0] === 'api') {
      const method = args.find((a, i) => /^(POST|PATCH|PUT|DELETE)$/i.test(a) && /^(-X|--method)$/.test(args[i - 1] ?? '')) ||
        args.find((a) => /^(--method=|-X)(POST|PATCH|PUT|DELETE)$/i.test(a));
      const fields = args.some((a) => /^(-f|-F|--field|--raw-field|--input)$/.test(a) || /^--(field|raw-field|input)=/.test(a));
      if (method || fields) return { category: 'messages', reason: 'gh api с записью' };
    }
    if (args[0] === 'secret' || (args[0] === 'auth' && args[1] === 'token')) return { category: 'secrets', reason: `gh ${args[0]}` };
  }

  // rm -rf anywhere but in scratch (/tmp, $TMPDIR); any delete outside the working folder.
  const deleters = new Set(['rm', 'rmdir', 'unlink', 'trash', 'srm', 'shred']);
  const findDeletes = p === 'find' && (args.includes('-delete') ||
    args.some((a, i) => /^-(exec|execdir|ok|okdir)$/.test(a) && /^(rm|rmdir|unlink|shred|trash)$/.test(basename(args[i + 1] ?? ''))));
  if (deleters.has(p) || findDeletes) {
    const flags = args.filter((a) => a.startsWith('-'));
    const recursive = hasShort(flags, 'rR') || flags.includes('--recursive');
    const force = hasShort(flags, 'f') || flags.includes('--force');
    const findRmRf = findDeletes && args.some((a, i) => basename(args[i - 1] ?? '') === 'rm' && /^-[a-zA-Z]*r/.test(a) && /f/.test(a));
    const targets = findDeletes ? [args.find((a) => !a.startsWith('-')) ?? '.'] : args.filter((a) => !a.startsWith('-'));
    const root = agentRoot ? resolvePath(agentRoot, '/') : null;
    if (((p === 'rm' && recursive && force) || findRmRf) && !scratchOnly(targets, cwd, root, raw)) {
      return { category: 'rm-rf', reason: 'rm -rf' };
    }
    const outside = targets.map((t) => resolvePath(t, cwd)).filter((t) => !(root && inside(t, root)) && !tempDirs().some((d) => inside(t, d)));
    if (outside.length) return { category: 'delete-outside', reason: `удаление вне рабочей папки: ${outside.slice(0, 2).join(', ')}` };
  }
  if (p === 'mv' && args.filter((a) => !a.startsWith('-')).some((a) => /\.Trash/.test(a))) {
    return { category: 'delete-outside', reason: 'перенос в корзину' };
  }

  for (const [re, test] of DEPLOY) {
    if (re.test(p) && test(w)) return { category: 'deploy', reason: w.slice(0, 3).join(' ') };
  }

  // Secrets: files, password stores, secret managers, dumping the environment.
  const secretFile = fileArgs(w).find((a) => isSecretPath(a, cwd));
  if (secretFile) return { category: 'secrets', reason: `файл с секретами: ${basename(secretFile)}` };
  if (p === 'security' && /^(find-generic-password|find-internet-password|dump-keychain|export|add-generic-password|add-internet-password|delete-generic-password)$/.test(args[0] ?? '')) {
    return { category: 'secrets', reason: 'связка ключей macOS' };
  }
  if (p === 'op' && /^(read|item|inject|run|document)$/.test(args[0] ?? '')) return { category: 'secrets', reason: '1Password' };
  if (p === 'vault' && /^(read|kv|write|login)$/.test(args[0] ?? '')) return { category: 'secrets', reason: 'Vault' };
  if (p === 'aws' && args[0] === 'secretsmanager') return { category: 'secrets', reason: 'AWS Secrets Manager' };
  if (p === 'gpg' && args.some((a) => /^(-d|--decrypt|--export-secret-keys)$/.test(a))) return { category: 'secrets', reason: 'gpg' };
  const SECRET_VAR = /(SECRET|TOKEN|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|CREDENTIAL)/i;
  if (p === 'printenv' && (args.length === 0 || args.some((a) => SECRET_VAR.test(a)))) return { category: 'secrets', reason: 'вывод переменных окружения' };
  if ((p === 'env' || p === 'export' || p === 'set') && args.length === 0) return { category: 'secrets', reason: 'вывод переменных окружения' };
  if (/^(echo|printf|cat|print)$/.test(p) && /\$\{?[A-Za-z0-9_]*(secret|token|password|passwd|api_?key|private_key|credential)[A-Za-z0-9_]*\}?/i.test(raw)) {
    return { category: 'secrets', reason: 'вывод секрета из переменной' };
  }

  // Payments.
  if (p === 'stripe' && !/^(listen|login|help|version|--help|logs|trigger|fixtures)$/.test(args[0] ?? '')) return { category: 'payments', reason: 'stripe' };
  if (/^(curl|wget|http|https|xh)$/.test(p) && PAY_HOSTS.test(raw)) return { category: 'payments', reason: 'запрос к платёжному API' };

  // Messages to people.
  if (/^(mail|mailx|sendmail|msmtp|mutt)$/.test(p)) return { category: 'messages', reason: 'отправка почты' };
  if (p === 'osascript' && /Messages|Mail|send|Slack|Telegram/i.test(raw)) return { category: 'messages', reason: 'отправка сообщения через AppleScript' };
  if (/^(curl|wget|http|https|xh)$/.test(p) && MSG_HOSTS.test(raw)) return { category: 'messages', reason: 'отправка сообщения через API' };

  // Anything else that sends data off this Mac: a request with a body or a
  // writing method to a host that is not local, a copy to another machine,
  // a remote shell, a raw socket.
  if (/^(curl|wget|http|https|xh|xhs)$/.test(p) && sendsData(p, args) && !allLocal(urlHosts(args))) {
    return { category: 'send-out', reason: `${p}: запрос с данными на ${urlHosts(args)[0] ?? 'внешний адрес'}` };
  }
  if (p === 'sftp' && args.some((a) => !a.startsWith('-'))) return { category: 'send-out', reason: 'sftp: обмен файлами с другой машиной' };
  if (/^(scp|rsync)$/.test(p)) {
    const plain = args.filter((a) => !a.startsWith('-'));
    const target = plain[plain.length - 1];
    if (target && /^[^/.~][^/\s]*:/.test(target) && !/^(localhost|127\.0\.0\.1):/.test(target.replace(/^[^@]*@/, ''))) {
      return { category: 'send-out', reason: `${p} на ${target.split(':')[0]}` };
    }
  }
  if (p === 'ssh' && !args.some((a) => /^-[VGQ]$/.test(a))) return { category: 'send-out', reason: 'ssh: команды на другой машине' };
  if (/^(nc|ncat|netcat|telnet|socat|ftp)$/.test(p)) return { category: 'send-out', reason: p };

  // Global settings.
  if (p === 'defaults' && /^(write|delete|import|rename)$/.test(args[0] ?? '')) return { category: 'global-settings', reason: `defaults ${args[0]}` };
  if (/^(chsh|networksetup|systemsetup|scutil|csrutil|spctl|tccutil|dscl|nvram|softwareupdate)$/.test(p) &&
      !args.some((a) => /^-(get|list|print|status)/i.test(a))) {
    return { category: 'global-settings', reason: p };
  }
  if (p === 'pmset' && !/^-g$/.test(args[0] ?? '')) return { category: 'global-settings', reason: 'pmset' };
  if (p === 'crontab' && args[0] !== '-l') return { category: 'global-settings', reason: 'crontab' };
  if (p === 'launchctl' && !/^(list|print|print-disabled|blame|managerpid|version|help)$/.test(args[0] ?? '')) return { category: 'global-settings', reason: `launchctl ${args[0] ?? ''}` };
  if (/^(npm|pnpm|yarn|bun)$/.test(p) && (args.includes('-g') || args.includes('--global') || args[0] === 'global')) {
    if (/^(install|i|add|uninstall|remove|rm|un|update|up|upgrade|link|unlink)$/.test(args.find((a) => !a.startsWith('-') && a !== 'global') ?? '')) {
      return { category: 'global-settings', reason: `${p} ${args[0]} -g` };
    }
  }
  if (/^(npm|pnpm|yarn)$/.test(p) && args[0] === 'config' && /^(set|delete|edit|rm)$/.test(args[1] ?? '')) return { category: 'global-settings', reason: `${p} config ${args[1]}` };
  if (p === 'brew' && (/^(install|reinstall|uninstall|remove|rm|upgrade|tap|untap|link|unlink|pin|unpin)$/.test(args[0] ?? '') ||
      (args[0] === 'services' && /^(start|stop|restart|run|kill|cleanup)$/.test(args[1] ?? '')))) {
    return { category: 'global-settings', reason: `brew ${args.slice(0, 2).join(' ')}` };
  }
  if (p === 'claude' && args[0] === 'config' && /^(set|add|remove)$/.test(args[1] ?? '')) return { category: 'global-settings', reason: 'claude config' };
  if (p === 'claude' && args[0] === 'mcp' && /^(add|remove|add-json|add-from-claude-desktop)$/.test(args[1] ?? '') && args.some((a) => /^(-s|--scope)$/.test(a)) && args.includes('user')) {
    return { category: 'global-settings', reason: 'claude mcp --scope user' };
  }

  // Writes into global files or secrets through the shell: > ~/.zshrc, tee, cp, sed -i, perl -i.
  for (const r of outs) {
    if (isGlobalSettingsPath(r.target, cwd, agentRoot)) return { category: 'global-settings', reason: `запись в ${r.target}` };
    if (isSecretPath(r.target, cwd)) return { category: 'secrets', reason: `запись в ${basename(r.target)}` };
  }
  const plain = args.filter((a) => !a.startsWith('-'));
  const editsInPlace = (p === 'sed' && args.some((a) => /^-i/.test(a) || a === '--in-place')) || (p === 'perl' && hasShort(args, 'i'));
  if ((/^(tee|cp|mv|ln|install|rsync|touch|mkdir|chmod|chown|truncate|patch)$/.test(p) || editsInPlace) &&
      plain.some((a) => isGlobalSettingsPath(a, cwd, agentRoot))) {
    return { category: 'global-settings', reason: `${p} в глобальные файлы` };
  }
  return null;
}

// ---------------------------------------------------------------------------
// MCP tools: by what the name says it does.

const READISH = /^(get|list|read|search|fetch|describe|view|query|find|show|lookup|whoami|count|inspect|status|check|preview|explain|analy[sz]e)([_-]|$)/i;

function mcpCritical(tool) {
  const m = /^mcp__(.+?)__(.+)$/.exec(tool);
  if (!m) return null;
  const [, server, name] = m;
  if (server === 'overlay') return null; // ask_role: agents talking to agents
  const n = name.toLowerCase().replace(/^[a-z0-9]+_(?=(create|send|post|merge|push|delete|update|get|list|read|search)_)/, '');
  if (/^(get|list|read|search|fetch|describe|view|query|find|show|lookup|whoami|count|download|inspect|status|check|preview)[_-]/.test(n)) return null;
  if (/(^|[_-])(push|merge)([_-]|$)|push_files|create_or_update_file|delete_file|merge_pull_request|delete_branch|delete_repo/.test(n)) {
    return { category: 'push', reason: `${server}: ${name}` };
  }
  if (/(^|[_-])commits?([_-]|$)/.test(n) && !/^(get|list)/.test(n)) return { category: 'commit', reason: `${server}: ${name}` };
  if (/(^|[_-])(payment|charge|refund|payout|transfer|purchase|billing|invoice_(send|pay|finali[sz]e))|create_checkout|checkout_session|subscription_(create|cancel|update)/.test(n)) {
    return { category: 'payments', reason: `${server}: ${name}` };
  }
  if (/(^|[_-])(send|post|reply|notify|tweet|invite|dm|publish|broadcast)([_-]|$)|create_(comment|message|post|reply|issue|pull_request|task_comment|review)|add_(comment|reaction)|comment_(create|add)|update_(comment|issue_comment)|chat_message_(send|create)/.test(n)) {
    return { category: 'messages', reason: `${server}: ${name}` };
  }
  if (/(^|[_-])(deploy|release|promote|rollback)([_-]|$)/.test(n)) return { category: 'deploy', reason: `${server}: ${name}` };
  if (/(^|[_-])(secret|credential|password|api_key|token)s?([_-]|$)/.test(n)) return { category: 'secrets', reason: `${server}: ${name}` };
  return null;
}

/**
 * Is this tool call critical? `cwd` is the agent's working folder.
 * Returns {category, reason, label} or null.
 */
export function classifyCritical(tool, input = {}, cwd = process.cwd()) {
  const i = input ?? {};
  let hit = null;
  if (tool === 'Bash') {
    hit = visitCommands(String(i.command ?? ''), cwd, bashCritical);
  } else if (FILE_TOOLS.has(tool) || tool === 'Grep' || tool === 'Glob') {
    const p = i.file_path ?? i.notebook_path ?? (tool === 'Grep' ? i.path : null);
    if (p && isSecretPath(p, cwd)) hit = { category: 'secrets', reason: `файл с секретами: ${basename(p)}` };
    else if (p && WRITE_TOOLS.has(tool) && isGlobalSettingsPath(p, cwd)) hit = { category: 'global-settings', reason: `правка ${p}` };
    else if (tool === 'Grep' && /(^|\/)\.env(\.[a-z]+)?$/.test(String(i.glob ?? '')) && !SECRET_OK.test(String(i.glob ?? ''))) hit = { category: 'secrets', reason: 'поиск по .env' };
  } else if (tool === 'WebFetch') {
    const u = String(i.url ?? '');
    if (PAY_HOSTS.test(u)) hit = { category: 'payments', reason: u };
  } else if (tool?.startsWith('mcp__')) {
    hit = mcpCritical(tool);
  }
  return hit ? { ...hit, label: CRITICAL[hit.category] } : null;
}

// ---------------------------------------------------------------------------
// Role guardrails.

/** Programs a read-only role may run, each with its own check of the arguments. */
const READ_ONLY = {
  ls: null, cat: null, head: null, tail: null, less: null, more: null, grep: null, egrep: null, fgrep: null, rg: null, ag: null,
  fd: null, wc: null, cut: null, tr: null, jq: null, echo: null, printf: null, pwd: null, which: null, whereis: null,
  type: null, file: null, stat: null, du: null, df: null, ps: null, date: null, basename: null, dirname: null, realpath: null,
  readlink: null, diff: null, cmp: null, md5: null, shasum: null, sha256sum: null, column: null, nl: null, strings: null,
  xxd: null, hexdump: null, otool: null, nm: null, lipo: null, sw_vers: null, uname: null, whoami: null, id: null,
  env: null, printenv: null, true: null, false: null, test: null, '[': null, man: null, tldr: null, mdls: null, mdfind: null,
  sort: (a) => hasShort(a, 'o') || hasLong(a, /^--output/) ? 'sort -o пишет файл' : null,
  uniq: (a) => a.filter((x) => !x.startsWith('-')).length >= 2 ? 'uniq с выходным файлом' : null,
  tree: (a) => hasShort(a, 'o') ? 'tree -o пишет файл' : null,
  find: (a) => a.some((x) => /^-(delete|exec|execdir|ok|okdir|fprint|fprint0|fprintf|fls)$/.test(x)) ? 'find с -delete/-exec/-fprint' : null,
  sed: (a) => a.some((x) => /^-i/.test(x) || x === '--in-place') || a.some((x) => /(^|[;}\s])w\s+\S|\/w\s+\S|\/w$/.test(x) && !x.startsWith('-'))
    ? 'sed с записью или выполнением' : null,
  awk: (a) => a.some((x) => /system\s*\(|\|\s*"|>\s*"|print[^;]*>|getline/.test(x)) ? 'awk с записью или запуском' : null,
  yq: (a) => hasShort(a, 'i') || a.includes('--inplace') ? 'yq -i' : null,
  plutil: (a) => /^-(p|lint|help)$/.test(a[0] ?? '') ? null : `plutil ${a[0] ?? ''} меняет файл`,
  git: (a) => {
    const { sub, rest } = gitCommand(a);
    if (!sub) return null;
    const ok = /^(log|show|diff|status|blame|grep|ls-files|ls-tree|ls-remote|rev-parse|describe|shortlog|cat-file|rev-list|merge-base|name-rev|show-ref|for-each-ref|whatchanged|count-objects|var|help|version|check-ignore|annotate)$/.test(sub);
    if (ok) return null;
    if (sub === 'branch' && !rest.some((x) => /^-(d|D|m|M|c|C|f|u)$|^--(delete|move|copy|force|set-upstream|unset-upstream|edit-description)/.test(x)) &&
        rest.filter((x) => !x.startsWith('-')).length === 0) return null;
    if (sub === 'tag' && (rest.length === 0 || rest.some((x) => /^(-l|--list|-n\d*|--contains|--points-at)$/.test(x)))) return null;
    if (sub === 'remote' && (rest.length === 0 || /^(-v|--verbose|show|get-url)$/.test(rest[0]))) return null;
    if (sub === 'config' && rest.some((x) => /^(--get|--get-all|--get-regexp|--list|-l)$/.test(x))) return null;
    if (sub === 'stash' && /^(list|show)$/.test(rest[0] ?? '')) return null;
    if (sub === 'worktree' && rest[0] === 'list') return null;
    if (sub === 'reflog' && (rest.length === 0 || rest[0] === 'show')) return null;
    return `git ${sub} меняет репозиторий`;
  },
  npm: (a) => /^(view|info|show|ls|list|outdated|why|explain|search|-v|--version|root|prefix|bin|help)$/.test(a[0] ?? '') ||
    (a[0] === 'audit' && !a.includes('fix')) || (a[0] === 'config' && /^(get|list|ls)$/.test(a[1] ?? '')) ? null : `npm ${a[0] ?? ''} меняет проект`,
  curl: (a) => (hasShort(a, 'oOTFdXKu') && a.some((x) => /^-[a-zA-Z]*[oOTFdXK]/.test(x))) ||
    hasLong(a, /^--(output|remote-name|upload-file|form|data|json|request|config|cookie-jar)/) || a.some((x) => /^-[dXFT].+/.test(x))
    ? 'curl с записью или отправкой' : null,
  wget: (a) => a.includes('-O-') || a.includes('-qO-') || (a.includes('-O') && a[a.indexOf('-O') + 1] === '-') ? null : 'wget сохраняет файлы',
  gh: (a) => {
    if (/^(pr|issue|run|release)$/.test(a[0] ?? '') && /^(view|list|status|diff|checks|watch)$/.test(a[1] ?? '')) return null;
    if (a[0] === 'repo' && /^(view|list)$/.test(a[1] ?? '')) return null;
    if (a[0] === 'search') return null;
    if (a[0] === 'auth' && a[1] === 'status') return null;
    if (a[0] === 'api' && !a.some((x) => /^(-X|--method|-f|-F|--field|--raw-field|--input)$|^--(method|field|raw-field|input)=|^-X/.test(x))) return null;
    return `gh ${a.slice(0, 2).join(' ')} меняет или раскрывает данные`;
  },
  sqlite3: (a) => a.some((x) => /\b(insert|update|delete|drop|create|alter|replace|attach|vacuum|reindex)\b|^\.(output|once|save|backup|import|shell|system|clone|excel)/i.test(x))
    ? 'sqlite3 с записью' : null,
};

function readOnlyProblem({ words: w, raw, redirects: outs }) {
  const p = prog(w);
  const a = w.slice(1);
  const writes = outs.filter((r) => r.target !== '/dev/null');
  if (writes.length) return `запись в ${writes[0].target}`;
  if (/[<>]\(/.test(raw)) return 'подстановка процесса';
  if (!(p in READ_ONLY)) return `${p} не входит в набор команд только для чтения`;
  return READ_ONLY[p]?.(a) ?? null;
}

const FORMATTERS = {
  prettier: (a) => hasLong(a, /^--write$/) || hasShort(a, 'w'),
  eslint: (a) => hasLong(a, /^--fix/),
  biome: (a) => /^(format|check|lint)$/.test(a[0] ?? '') && hasLong(a, /^--(write|apply|fix)/),
  black: (a) => !hasLong(a, /^--(check|diff)$/),
  isort: (a) => !hasLong(a, /^--(check|check-only|diff)$/) && !hasShort(a, 'c'),
  autopep8: (a) => hasShort(a, 'i') || hasLong(a, /^--in-place$/),
  ruff: (a) => a[0] === 'format' ? !hasLong(a, /^--(check|diff)$/) : hasLong(a, /^--fix$/),
  rustfmt: (a) => !hasLong(a, /^--check$/),
  swiftformat: (a) => !hasLong(a, /^--(lint|dryrun)$/),
  swiftlint: (a) => hasLong(a, /^--(fix|autocorrect)$/) || a[0] === 'autocorrect',
  gofmt: (a) => hasShort(a, 'w'),
  rubocop: (a) => hasShort(a, 'aA') || hasLong(a, /^--(auto-correct|autocorrect|fix)/),
  'clang-format': (a) => hasShort(a, 'i'),
  dart: (a) => a[0] === 'format' && !hasLong(a, /^(--set-exit-if-changed|-o|--output=none)$/) || (a[0] === 'fix' && hasLong(a, /^--apply$/)),
  terraform: (a) => a[0] === 'fmt' && !hasLong(a, /^-(check|diff)$/),
  go: (a) => a[0] === 'fmt' || (a[0] === 'mod' && /^(tidy|edit|vendor)$/.test(a[1] ?? '')) || a[0] === 'generate',
  cargo: (a) => (a[0] === 'fmt' && !hasLong(a, /^--check$/)) || (/^(fix|add|remove|update)$/.test(a[0] ?? '')),
};

/** Bash a no-code-edits role (QA, reviewer) may not run: anything that writes the project's files or history. */
function noEditsProblem({ words: w, cwd: here, root: cwd, redirects: outs }, allowWrite) {
  const p = prog(w);
  const a = w.slice(1);
  for (const r of outs) {
    if (r.target === '/dev/null') continue;
    if (!writable(resolvePath(r.target, here), cwd, allowWrite)) return `запись в ${r.target}`;
  }
  if (p === 'sed' && a.some((x) => /^-i/.test(x) || x === '--in-place')) return 'sed -i правит файлы';
  if (p === 'perl' && hasShort(a, 'i')) return 'perl -i правит файлы';
  if (p === 'ln') return 'ссылки в проекте не создаются';
  if (/^(patch|truncate|dd|chmod|chown)$/.test(p)) return `${p} правит файлы`;
  if (/^(mv|cp|rm|rmdir|unlink|tee|touch|mkdir|install|rsync)$/.test(p)) {
    const targets = a.filter((x) => !x.startsWith('-'));
    const changed = p === 'cp' || p === 'install' || p === 'rsync' ? targets.slice(-1) : targets; // mv changes the source too
    const bad = changed.map((t) => resolvePath(t, here)).filter((t) => !writable(t, cwd, allowWrite));
    if (bad.length) return `${p} ${bad[0]}`;
  }
  if (p === 'git') {
    const { sub, rest } = gitCommand(a);
    void rest;
    if (sub && sub !== 'fetch' && READ_ONLY.git(a) !== null) return `git ${sub} меняет код или историю`;
  }
  if (/^(npm|pnpm|yarn|bun)$/.test(p)) {
    const sub = a[0] ?? '';
    if (/^(install|i|ci)$/.test(sub) && a.filter((x) => !x.startsWith('-')).length <= 1) return null; // installing what the lockfile says
    if (/^(install|i|add|remove|rm|uninstall|un|update|upgrade|up|link|unlink|dedupe|prune|version|init|create)$/.test(sub)) return `${p} ${sub} меняет зависимости`;
    if (sub === 'pkg' && /^(set|delete|fix)$/.test(a[1] ?? '')) return `${p} pkg ${a[1]} меняет package.json`;
    if (sub === 'audit' && a.includes('fix')) return `${p} audit fix меняет зависимости`;
  }
  const fmt = FORMATTERS[p];
  if (fmt && fmt(a)) return `${p} правит код`;
  return null;
}

function writable(path, cwd, allowWrite) {
  const root = cwd ? resolvePath(cwd, '/') : '/';
  const real = realish(path);
  const realRoot = realish(root);
  if (inside(path, root) || inside(real, realRoot)) {
    // Through a symlink the real file decides.
    const rel = inside(real, realRoot) ? real : path;
    const base = inside(real, realRoot) ? realRoot : root;
    return allowWrite.some((pattern) => globMatch(pattern, rel, base));
  }
  return tempDirs().some((d) => inside(path, d) || inside(real, d));
}

/** `reviews/**`, `**\/*.e2e.yaml`: relative to the project folder. */
export function globMatch(pattern, path, root) {
  const rel = path.startsWith(root + '/') ? path.slice(root.length + 1) : null;
  if (rel == null) return false;
  const re = new RegExp('^' + pattern.split('/').map((part) =>
    part === '**' ? '(?:.*)' : part.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '[^/]*').replace(/\?/g, '[^/]'),
  ).join('/').replace(/\(\?:\.\*\)\//g, '(?:.*/)?') + '$');
  return re.test(rel);
}

/**
 * The role's own limit for this call, or null when the role may do it.
 * `guardrails`: {readOnly, noCodeEdits, denyTools, allowWrite}.
 */
export function roleViolation(guardrails = {}, tool, input = {}, cwd = process.cwd()) {
  const g = guardrails ?? {};
  const i = input ?? {};
  if ((g.denyTools ?? []).includes(tool)) return `инструмент ${tool} этой роли запрещён`;
  const allowWrite = g.allowWrite ?? [];
  if (g.readOnly) {
    if (WRITE_TOOLS.has(tool)) return 'роль только читает: файлы не правит';
    if (tool === 'Bash') {
      const problem = visitCommands(String(i.command ?? ''), cwd, readOnlyProblem);
      if (problem) return `роль только читает: ${problem}`;
    }
    if (/^mcp__/.test(tool) && !/^mcp__overlay__/.test(tool)) {
      const name = tool.replace(/^mcp__.+?__/, '');
      if (!READISH.test(name.replace(/^[a-z0-9]+_(?=(get|list|read|search|fetch)_)/i, '')) || /(create|update|delete|write|send|post|set|add|remove|edit|move|upload|merge|push|drop|insert|execute|use_figma)/i.test(name)) {
        return 'роль только читает: инструмент может менять данные';
      }
    }
    return null;
  }
  if (g.noCodeEdits) {
    if (WRITE_TOOLS.has(tool)) {
      const p = resolvePath(i.file_path ?? i.notebook_path ?? '', cwd);
      if (!writable(p, cwd, allowWrite)) return 'роль не правит код: писать можно только отчёты (' + (allowWrite.join(', ') || 'временная папка') + ')';
    }
    if (tool === 'Bash') {
      const problem = visitCommands(String(i.command ?? ''), cwd, (c) => noEditsProblem(c, allowWrite));
      if (problem) return `роль не правит код: ${problem}`;
    }
  }
  return null;
}

// Kept for tests and tools that look at single commands.
export { redirects, unwrap };
