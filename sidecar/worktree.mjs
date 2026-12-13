// A git worktree per parallel agent: two developers in one repository each
// get their own checkout and branch, so their edits never collide.

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, realpathSync } from 'node:fs';
import { basename, join } from 'node:path';
import { supportDir } from './roles.mjs';

function git(cwd, args) {
  return execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
}

/** The top of the repository `cwd` is in, or null. */
export function gitRoot(cwd) {
  try {
    return git(cwd, ['rev-parse', '--show-toplevel']);
  } catch {
    return null;
  }
}

/** The folder for worktrees, as git reports paths: real, symlinks resolved. */
export function worktreesBase(env = process.env) {
  const base = env.CSA_WORKTREES_DIR || join(supportDir(env), 'worktrees');
  mkdirSync(base, { recursive: true });
  return realpathSync(base);
}

/** Where agent `name` of the repository at `root` works. */
export function worktreePath(root, name, env = process.env) {
  const tag = createHash('sha1').update(root).digest('hex').slice(0, 6);
  return join(worktreesBase(env), `${basename(root)}-${tag}`, name);
}

/**
 * Makes (or reuses) the worktree `name` for the repository at `root`, on
 * branch `overlay/<name>` started from the current HEAD. Returns {path, branch, created}.
 */
export function ensureWorktree(root, name, env = process.env) {
  const path = worktreePath(root, name, env);
  const dirty = changes(root);
  const blocks = git(root, ['worktree', 'list', '--porcelain']).split('\n\n').map((b) => ({
    path: /^worktree (.+)$/m.exec(b)?.[1], branch: /^branch refs\/heads\/(.+)$/m.exec(b)?.[1],
  }));
  if (blocks.some((b) => b.path === path) && existsSync(path)) {
    return { path, branch: currentBranch(path) ?? `overlay/${name}`, created: false, dirty };
  }
  if (existsSync(path) || blocks.some((b) => b.path === path)) git(root, ['worktree', 'prune']);
  mkdirSync(join(path, '..'), { recursive: true });
  // overlay/<name>, or overlay/<name>-2… when that branch is checked out elsewhere.
  let branch = `overlay/${name}`;
  for (let n = 2; blocks.some((b) => b.branch === branch); n++) branch = `overlay/${name}-${n}`;
  let exists = true;
  try {
    git(root, ['rev-parse', '--verify', '--quiet', `refs/heads/${branch}`]);
  } catch {
    exists = false;
  }
  if (exists) git(root, ['worktree', 'add', path, branch]);
  else git(root, ['worktree', 'add', '-b', branch, path, 'HEAD']);
  return { path, branch, created: true, dirty };
}

/** How many uncommitted changes the main checkout has (they do not travel to a worktree). */
function changes(root) {
  try {
    return git(root, ['status', '--porcelain']).split('\n').filter(Boolean).length;
  } catch {
    return 0;
  }
}

function currentBranch(path) {
  try {
    return git(path, ['rev-parse', '--abbrev-ref', 'HEAD']);
  } catch {
    return null;
  }
}
