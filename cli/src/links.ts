import { existsSync } from "node:fs";
import { mkdir, rename, stat } from "node:fs/promises";
import path from "node:path";
import { crawlDocs, type LinkChange } from "./crawl";
import type { UrlRewriter } from "./edits";
import {
  DOCUMENT_EXTENSION,
  type DocMove,
  matchesRoute,
  orderRouteMoves,
  replaceRoutes,
  routeFor,
  type RouteMove,
  splitUrl,
} from "./routes";

export type SkipReason = "outside-root" | "not-a-document" | "identity" | "unresolvable";

export interface SkippedMove {
  readonly move: DocMove;
  readonly reason: SkipReason;
}

export interface MoveAstroDocsOptions {
  readonly root: string;
  readonly from: string;
  readonly to: string;
  readonly dryRun?: boolean;
}

export interface MoveAstroDocsResult {
  readonly from: string;
  readonly to: string;
  readonly filesScanned: number;
  readonly filesUpdated: number;
  readonly linksUpdated: number;
  readonly dryRun: boolean;
  readonly changes: readonly LinkChange[];
}

export interface RelinkAstroDocsOptions {
  readonly root: string;
  readonly moves: readonly DocMove[];
  readonly dryRun?: boolean;
  readonly prefilter?: boolean;
  readonly concurrency?: number;
}

export interface RelinkResult {
  readonly moves: readonly RouteMove[];
  readonly skipped: readonly SkippedMove[];
  readonly filesScanned: number;
  readonly filesUpdated: number;
  readonly linksUpdated: number;
  readonly changes: readonly LinkChange[];
  readonly dryRun: boolean;
}

export interface ReferrerResult {
  readonly routes: readonly string[];
  readonly filesScanned: number;
  readonly referrers: readonly LinkChange[];
}

/** Resolves `input` under `root`, refusing anything that escapes it. */
function resolveWithin(root: string, input: string): string {
  const resolved = path.resolve(root, input);
  const relative = path.relative(root, resolved);
  if (relative.startsWith("..") || path.isAbsolute(relative)) {
    throw new Error(`Path must be inside the content root: ${input}`);
  }
  return resolved;
}

/** True when `candidate` is `root` itself or lies under it. */
function isWithin(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative));
}

/**
 * Decides whether a path names a directory.
 *
 * Returns undefined when it cannot be established. Guessing wrong on a
 * directory would rewrite every descendant link, so callers that would mutate
 * files must refuse rather than assume.
 */
async function inferDirectory(target: string): Promise<boolean | undefined> {
  try {
    return (await stat(target)).isDirectory();
  } catch {
    // Falls through: the path is gone, which is normal for a source that has
    // already been moved away, or for a destination on another filesystem.
  }
  if (DOCUMENT_EXTENSION.test(target)) {
    return false;
  }
  return undefined;
}

function moveRewriter(moves: readonly RouteMove[]): UrlRewriter {
  return (url) => replaceRoutes(url, moves);
}

function referrerRewriter(probes: readonly RouteMove[]): UrlRewriter {
  return (url) => {
    const parts = splitUrl(url);
    if (parts === undefined) {
      return undefined;
    }
    // Report the URL unchanged, so the traversal records a hit without editing.
    return probes.some((probe) => matchesRoute(parts.comparable, probe)) ? url : undefined;
  };
}

/** Literal needles that any rewritable URL for these moves must contain. */
function prefilterFor(moves: readonly RouteMove[]): readonly string[] | undefined {
  // A move at the site root matches everything, so the filter would be useless.
  if (moves.some((move) => move.oldRoute === "/")) {
    return undefined;
  }
  return moves.map((move) => move.oldRoute);
}

/**
 * Moves a document or directory and rewrites the links pointing at it.
 *
 * This is the interactive path: it validates strictly and throws, because the
 * user named exactly one source and destination.
 */
export async function moveAstroDocs(options: MoveAstroDocsOptions): Promise<MoveAstroDocsResult> {
  const root = path.resolve(options.root);
  const from = resolveWithin(root, options.from);
  const to = resolveWithin(root, options.to);
  if (!existsSync(from)) {
    throw new Error(`Source does not exist: ${from}`);
  }
  if (existsSync(to)) {
    throw new Error(`Destination already exists: ${to}`);
  }

  const sourceStats = await stat(from);
  const directory = sourceStats.isDirectory();
  if (!directory && !DOCUMENT_EXTENSION.test(from)) {
    throw new Error("Source must be a Markdown/MDX file or a directory");
  }

  const move: RouteMove = {
    oldRoute: routeFor(path.relative(root, from)),
    newRoute: routeFor(path.relative(root, to)),
    directory,
  };
  const moves = orderRouteMoves([move]);

  const result = await crawlDocs({
    root,
    rewrite: moveRewriter(moves),
    write: options.dryRun !== true,
    prefilter: prefilterFor(moves),
  });

  if (options.dryRun !== true) {
    await mkdir(path.dirname(to), { recursive: true });
    await rename(from, to);
  }

  return {
    from,
    to,
    filesScanned: result.filesScanned,
    filesUpdated: result.filesUpdated,
    linksUpdated: result.linksUpdated,
    dryRun: options.dryRun ?? false,
    changes: result.changes,
  };
}

/**
 * Rewrites links for moves that have already happened on disk.
 *
 * Unlike `moveAstroDocs` this never renames anything and never throws on a bad
 * pair. Yazi reports every move it performs, so the batch is full of paths that
 * have nothing to do with the docs; unusable pairs are classified and skipped so
 * the usable ones still apply.
 *
 * Note that `from` may still exist: a swap or a bulk rename can leave both ends
 * occupied. It is only ever read as a string.
 */
export async function relinkAstroDocs(options: RelinkAstroDocsOptions): Promise<RelinkResult> {
  const root = path.resolve(options.root);
  const routeMoves: RouteMove[] = [];
  const skipped: SkippedMove[] = [];

  for (const move of options.moves) {
    const from = path.resolve(root, move.from);
    const to = path.resolve(root, move.to);

    if (!isWithin(root, from) || !isWithin(root, to)) {
      // A destination outside the root is a removal in disguise: the route is
      // gone and there is nothing correct to point the links at.
      skipped.push({ move, reason: "outside-root" });
      continue;
    }

    const directory = await inferDirectory(to);
    if (directory === undefined) {
      skipped.push({ move, reason: "unresolvable" });
      continue;
    }
    if (!directory && !DOCUMENT_EXTENSION.test(to)) {
      skipped.push({ move, reason: "not-a-document" });
      continue;
    }

    const oldRoute = routeFor(path.relative(root, from));
    const newRoute = routeFor(path.relative(root, to));
    if (oldRoute === newRoute) {
      skipped.push({ move, reason: "identity" });
      continue;
    }

    routeMoves.push({ oldRoute, newRoute, directory });
  }

  const moves = orderRouteMoves(routeMoves);
  if (moves.length === 0) {
    return {
      moves,
      skipped,
      filesScanned: 0,
      filesUpdated: 0,
      linksUpdated: 0,
      changes: [],
      dryRun: options.dryRun ?? false,
    };
  }

  const result = await crawlDocs({
    root,
    rewrite: moveRewriter(moves),
    write: options.dryRun !== true,
    prefilter: options.prefilter === false ? undefined : prefilterFor(moves),
    ...(options.concurrency === undefined ? {} : { concurrency: options.concurrency }),
  });

  return {
    moves,
    skipped,
    filesScanned: result.filesScanned,
    filesUpdated: result.filesUpdated,
    linksUpdated: result.linksUpdated,
    changes: result.changes,
    dryRun: options.dryRun ?? false,
  };
}

/**
 * Reports which files link to the given routes, without changing anything.
 *
 * Targets may be routes (`/guides/old`) or paths relative to the content root
 * (`guides/old.mdx`). Because this only reports, an unresolvable target probes
 * as both an exact route and a directory prefix rather than being skipped.
 */
export async function findAstroDocReferrers(options: {
  readonly root: string;
  readonly targets: readonly string[];
  readonly concurrency?: number;
}): Promise<ReferrerResult> {
  const root = path.resolve(options.root);
  const probes: RouteMove[] = [];
  const routes: string[] = [];

  for (const target of options.targets) {
    let route: string;
    let directory: boolean | undefined;

    // Distinguish a filesystem path from a route by where it lands. An absolute
    // path under the content root resolves to itself and stays inside; a route
    // such as `/guides/old` resolves outside it. The plugin always passes
    // absolute paths, so getting this wrong would find nothing.
    const resolved = path.resolve(root, target);
    if (isWithin(root, resolved) && resolved !== root) {
      route = routeFor(path.relative(root, resolved));
      directory = await inferDirectory(resolved);
    } else if (target.startsWith("/")) {
      route = target.replace(/\/$/u, "") || "/";
      directory = undefined;
    } else {
      continue;
    }

    routes.push(route);
    if (directory === true || directory === undefined) {
      probes.push({ oldRoute: route, newRoute: route, directory: true });
    }
    if (directory === false || directory === undefined) {
      probes.push({ oldRoute: route, newRoute: route, directory: false });
    }
  }

  if (probes.length === 0) {
    return { routes, filesScanned: 0, referrers: [] };
  }

  const result = await crawlDocs({
    root,
    rewrite: referrerRewriter(probes),
    write: false,
    prefilter: routes.includes("/") ? undefined : routes,
    ...(options.concurrency === undefined ? {} : { concurrency: options.concurrency }),
  });

  return { routes, filesScanned: result.filesScanned, referrers: result.changes };
}
