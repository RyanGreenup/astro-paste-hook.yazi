import path from "node:path";
import { flagBool, flagString, type ParsedArgs, parseArgs } from "./args";
import {
  findAstroDocReferrers,
  moveAstroDocs,
  relinkAstroDocs,
  type RelinkResult,
} from "./links";
import {
  editRecord,
  errorRecord,
  modeRecord,
  moveRecord,
  refRecord,
  rootRecord,
  skipRecord,
  summaryRecord,
  versionRecord,
} from "./porcelain";
import type { DocMove } from "./routes";

const DEFAULT_CONTENT = "src/content/docs";

const USAGE = `astro-links - move Astro Starlight docs and keep links to them correct

Usage:
  astro-links move <from> <to>        [options]
  astro-links relink [FROM TO]...     [options] [--pairs0]
  astro-links referrers [TARGET]...   [options] [--paths0]

Commands:
  move       Rename on disk and rewrite links to the moved route.
  relink     The rename already happened; rewrite links only. Pairs are given as
             an even-length list of alternating from/to paths.
  referrers  Report which files link to the given routes. Never writes.

Options:
  --root <dir>      Starlight content collection root (default ${DEFAULT_CONTENT})
  --project <dir>   Project root; appends ${DEFAULT_CONTENT} for you
  --dry-run         Report changes without writing or moving anything
  --porcelain       Machine-readable tab-separated records on stdout
  --pairs0          Read NUL-separated from/to tokens from stdin (relink)
  --paths0          Read NUL-separated targets from stdin (referrers)
  --no-prefilter    Parse every document, even ones not mentioning a moved route
  --concurrency N   Maximum files open at once (default 16)
  -h, --help        Show this help
`;

function resolveRoot(args: ParsedArgs): string {
  const project = flagString(args, "project");
  if (project !== undefined) {
    return path.resolve(project, DEFAULT_CONTENT);
  }
  return path.resolve(flagString(args, "root") ?? DEFAULT_CONTENT);
}

async function readStdinTokens(): Promise<string[]> {
  const chunks: Uint8Array[] = [];
  for await (const chunk of Bun.stdin.stream()) {
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString("utf8");
  return text.split("\0").filter((token) => token !== "");
}

function pairsFrom(tokens: readonly string[]): DocMove[] {
  if (tokens.length % 2 !== 0) {
    throw new Error("relink needs an even number of paths: FROM TO [FROM TO]...");
  }
  const moves: DocMove[] = [];
  for (let i = 0; i < tokens.length; i += 2) {
    moves.push({ from: tokens[i] as string, to: tokens[i + 1] as string });
  }
  return moves;
}

function concurrencyOf(args: ParsedArgs): number | undefined {
  const raw = flagString(args, "concurrency");
  if (raw === undefined) {
    return undefined;
  }
  const value = Number.parseInt(raw, 10);
  if (!Number.isFinite(value) || value < 1) {
    throw new Error(`Invalid --concurrency: ${raw}`);
  }
  return value;
}

function printRelink(result: RelinkResult, root: string, porcelain: boolean): void {
  if (porcelain) {
    const lines = [versionRecord(), modeRecord("relink"), rootRecord(root)];
    for (const move of result.moves) {
      lines.push(moveRecord(move));
    }
    for (const skipped of result.skipped) {
      lines.push(skipRecord(skipped));
    }
    for (const change of result.changes) {
      lines.push(editRecord(change));
    }
    lines.push(
      summaryRecord(result.filesScanned, result.filesUpdated, result.linksUpdated, result.dryRun),
    );
    process.stdout.write(`${lines.join("\n")}\n`);
    return;
  }

  const action = result.dryRun ? "Would update" : "Updated";
  for (const move of result.moves) {
    console.log(`${move.oldRoute} -> ${move.newRoute}`);
  }
  for (const skipped of result.skipped) {
    console.log(`skipped ${skipped.move.from} (${skipped.reason})`);
  }
  console.log(
    `${action} ${String(result.linksUpdated)} links in ${String(result.filesUpdated)} of ${String(result.filesScanned)} files`,
  );
}

async function run(argv: readonly string[]): Promise<number> {
  const args = parseArgs(argv);
  const porcelain = flagBool(args, "porcelain");

  if (args.command === undefined || flagBool(args, "help") || flagBool(args, "h")) {
    process.stdout.write(USAGE);
    return 0;
  }

  const root = resolveRoot(args);
  const dryRun = flagBool(args, "dry-run") || flagBool(args, "dryRun");

  if (args.command === "move") {
    const [from, to] = args.positionals;
    if (from === undefined || to === undefined) {
      throw new Error("move needs a source and a destination");
    }
    const result = await moveAstroDocs({ root, from, to, dryRun });
    if (porcelain) {
      const lines = [versionRecord(), modeRecord("move"), rootRecord(root)];
      for (const change of result.changes) {
        lines.push(editRecord(change));
      }
      lines.push(
        summaryRecord(result.filesScanned, result.filesUpdated, result.linksUpdated, result.dryRun),
      );
      process.stdout.write(`${lines.join("\n")}\n`);
    } else {
      console.log(`${result.dryRun ? "Would move" : "Moved"} ${result.from} -> ${result.to}`);
      console.log(
        `${String(result.linksUpdated)} links updated in ${String(result.filesUpdated)} of ${String(result.filesScanned)} files`,
      );
    }
    return 0;
  }

  if (args.command === "relink") {
    const tokens = flagBool(args, "pairs0") ? await readStdinTokens() : args.positionals;
    const concurrency = concurrencyOf(args);
    const result = await relinkAstroDocs({
      root,
      moves: pairsFrom(tokens),
      dryRun,
      prefilter: !flagBool(args, "no-prefilter"),
      ...(concurrency === undefined ? {} : { concurrency }),
    });
    printRelink(result, root, porcelain);
    return 0;
  }

  if (args.command === "referrers") {
    const targets = flagBool(args, "paths0") ? await readStdinTokens() : args.positionals;
    const concurrency = concurrencyOf(args);
    const result = await findAstroDocReferrers({
      root,
      targets,
      ...(concurrency === undefined ? {} : { concurrency }),
    });
    if (porcelain) {
      const lines = [versionRecord(), modeRecord("referrers"), rootRecord(root)];
      for (const change of result.referrers) {
        lines.push(refRecord(change));
      }
      lines.push(summaryRecord(result.filesScanned, 0, result.referrers.length, false));
      process.stdout.write(`${lines.join("\n")}\n`);
    } else {
      for (const change of result.referrers) {
        console.log(`${change.file}:${String(change.line)}: ${change.url}`);
      }
      console.log(
        `${String(result.referrers.length)} links to the removed routes in ${String(result.filesScanned)} files`,
      );
    }
    return 0;
  }

  throw new Error(`Unknown command: ${args.command}`);
}

// Wrapped rather than using top-level await so the bundle can be compiled to
// bytecode, which needs a CommonJS output.
async function main(): Promise<void> {
  const argv = process.argv.slice(2);
  try {
    process.exitCode = await run(argv);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (argv.includes("--porcelain")) {
      process.stdout.write(`${errorRecord("failed", message)}\n`);
    }
    process.stderr.write(`astro-links: ${message}\n`);
    process.exitCode = 1;
  }
}

void main();
