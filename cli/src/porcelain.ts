import type { LinkChange } from "./crawl";
import type { SkippedMove } from "./links";
import type { RouteMove } from "./routes";

export const PORCELAIN_VERSION = "1";

/**
 * Escapes a field so it can never contain the record or field separator.
 *
 * Filenames may legally contain tabs and newlines, so a naive TSV would not
 * round-trip. The Lua side unescapes with the same four rules.
 */
export function escapeField(value: string): string {
  return value
    .replaceAll("\\", "\\\\")
    .replaceAll("\t", "\\t")
    .replaceAll("\n", "\\n")
    .replaceAll("\r", "\\r");
}

function record(kind: string, ...fields: readonly (string | number)[]): string {
  return [kind, ...fields.map((field) => escapeField(String(field)))].join("\t");
}

export function versionRecord(): string {
  return record("version", PORCELAIN_VERSION);
}

export function modeRecord(mode: "move" | "relink" | "referrers"): string {
  return record("mode", mode);
}

export function rootRecord(root: string): string {
  return record("root", root);
}

export function moveRecord(move: RouteMove): string {
  return record("move", move.oldRoute, move.newRoute, move.directory ? "dir" : "file");
}

export function skipRecord(skipped: SkippedMove): string {
  return record("skip", skipped.move.from, skipped.move.to, skipped.reason);
}

export function editRecord(change: LinkChange): string {
  return record("edit", change.file, change.line, change.column, change.url, change.value);
}

export function refRecord(change: LinkChange): string {
  return record("ref", change.file, change.line, change.column, change.url, change.value);
}

export function summaryRecord(
  filesScanned: number,
  filesUpdated: number,
  linksUpdated: number,
  dryRun: boolean,
): string {
  return record("summary", filesScanned, filesUpdated, linksUpdated, dryRun ? 1 : 0);
}

export function errorRecord(code: string, message: string): string {
  return record("error", code, message);
}
