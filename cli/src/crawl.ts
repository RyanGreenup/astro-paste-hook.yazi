import { readFile, writeFile } from "node:fs/promises";
import { fdir } from "fdir";
import { applyEdits, collectEdits, lineColumnAt, type UrlRewriter } from "./edits";
import { DOCUMENT_EXTENSION } from "./routes";

/** One link the crawl matched, located in the file it was found in. */
export interface LinkChange {
  readonly file: string;
  readonly line: number;
  readonly column: number;
  readonly url: string;
  readonly value: string;
}

export interface CrawlOptions {
  readonly root: string;
  readonly rewrite: UrlRewriter;
  /** When false the crawl reports matches without touching any file. */
  readonly write: boolean;
  /**
   * Literal strings that must appear in a file for it to be worth parsing.
   * Undefined disables the optimisation.
   */
  readonly prefilter?: readonly string[] | undefined;
  readonly concurrency?: number;
}

export interface CrawlResult {
  readonly filesScanned: number;
  readonly filesUpdated: number;
  readonly linksUpdated: number;
  readonly changes: readonly LinkChange[];
}

const DEFAULT_CONCURRENCY = 16;

/** Runs `worker` over `items`, keeping at most `limit` in flight. */
async function mapLimit<T>(
  items: readonly T[],
  limit: number,
  worker: (item: T) => Promise<void>,
): Promise<void> {
  let next = 0;
  const runners = Array.from({ length: Math.min(limit, items.length) }, async () => {
    for (;;) {
      const index = next;
      next += 1;
      const item = items[index];
      if (item === undefined) {
        return;
      }
      await worker(item);
    }
  });
  await Promise.all(runners);
}

/**
 * Crawls every Markdown/MDX file under the content root once, applying the
 * rewriter to each link it finds.
 *
 * A single crawl per batch is a correctness requirement, not just a speed one:
 * running the rewriter twice over the same tree would re-read files that the
 * first pass already wrote, so a chained move would be applied twice.
 */
export async function crawlDocs(options: CrawlOptions): Promise<CrawlResult> {
  const files = await new fdir()
    .withBasePath()
    .filter((filePath) => DOCUMENT_EXTENSION.test(filePath))
    .crawl(options.root)
    .withPromise();

  const prefilter = options.prefilter;
  const changes: LinkChange[] = [];
  let filesUpdated = 0;

  await mapLimit(files, options.concurrency ?? DEFAULT_CONCURRENCY, async (filePath) => {
    const source = await readFile(filePath, "utf8");

    // Parsing dominates the runtime and most files mention none of the moved
    // routes, so skip them without building a syntax tree.
    if (prefilter !== undefined && !prefilter.some((needle) => source.includes(needle))) {
      return;
    }

    const edits = collectEdits(source, options.rewrite);
    if (edits.length === 0) {
      return;
    }

    filesUpdated += 1;
    for (const edit of edits) {
      const { line, column } = lineColumnAt(source, edit.start);
      changes.push({ file: filePath, line, column, url: edit.url, value: edit.value });
    }

    if (options.write) {
      await writeFile(filePath, applyEdits(source, edits));
    }
  });

  changes.sort((left, right) => left.file.localeCompare(right.file) || left.line - right.line);

  return {
    filesScanned: files.length,
    filesUpdated,
    linksUpdated: changes.length,
    changes,
  };
}
