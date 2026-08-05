import { afterEach, describe, expect, it } from "bun:test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { escapeField, summaryRecord, versionRecord } from "../src/porcelain";

const CLI = path.join(import.meta.dir, "..", "src", "cli.ts");
const roots: string[] = [];

async function fixture(files: Record<string, string>): Promise<string> {
  const root = await mkdtemp(path.join(tmpdir(), "astro-links-porcelain-"));
  roots.push(root);
  await Promise.all(
    Object.entries(files).map(async ([name, contents]) => {
      const filePath = path.join(root, name);
      await mkdir(path.dirname(filePath), { recursive: true });
      await writeFile(filePath, contents);
    }),
  );
  return root;
}

/** The same unescaping the Lua plugin performs, kept in sync by these tests. */
function unescapeField(value: string): string {
  return value.replaceAll(/\\(.)/gu, (_match, char: string) => {
    if (char === "n") return "\n";
    if (char === "t") return "\t";
    if (char === "r") return "\r";
    return char;
  });
}

function parseRecords(stdout: string): { kind: string; fields: string[] }[] {
  return stdout
    .split("\n")
    .filter((line) => line !== "")
    .map((line) => {
      const [kind, ...fields] = line.split("\t");
      return { kind: kind ?? "", fields: fields.map(unescapeField) };
    });
}

async function runCli(args: readonly string[]): Promise<{ stdout: string; code: number }> {
  const proc = Bun.spawn(["bun", CLI, ...args], { stdout: "pipe", stderr: "pipe" });
  const stdout = await new Response(proc.stdout).text();
  const code = await proc.exited;
  return { stdout, code };
}

describe("porcelain", () => {
  afterEach(async () => {
    await Promise.all(roots.splice(0).map((root) => rm(root, { recursive: true, force: true })));
  });

  it("round-trips a field containing a tab, newline, and backslash", () => {
    const nasty = "weird\tname\nwith\\slash\r";

    expect(escapeField(nasty)).not.toContain("\t");
    expect(escapeField(nasty)).not.toContain("\n");
    expect(unescapeField(escapeField(nasty))).toBe(nasty);
  });

  it("emits version first and summary last, with counts matching the edit records", async () => {
    const root = await fixture({
      "new.md": "# new\n",
      "links.md": "[old](/old)\n[again](/old/)\n",
    });

    const { stdout, code } = await runCli([
      "relink",
      "old.md",
      "new.md",
      "--root",
      root,
      "--porcelain",
    ]);
    const records = parseRecords(stdout);

    expect(code).toBe(0);
    expect(records[0]?.kind).toBe("version");
    expect(records.at(-1)?.kind).toBe("summary");

    const edits = records.filter((record) => record.kind === "edit");
    const summary = records.at(-1);
    expect(edits).toHaveLength(2);
    // summary is filesScanned, filesUpdated, linksUpdated, dryRun.
    expect(summary?.fields[2]).toBe(String(edits.length));
    expect(summary?.fields[3]).toBe("0");
  });

  it("reports a filename containing a tab without breaking the record grid", async () => {
    const root = await fixture({ "new.md": "# new\n" });
    await writeFile(path.join(root, "we\tird.md"), "[old](/old)\n");

    const { stdout } = await runCli(["relink", "old.md", "new.md", "--root", root, "--porcelain"]);
    const records = parseRecords(stdout);
    const edit = records.find((record) => record.kind === "edit");

    // Five fields exactly: file, line, column, oldUrl, newUrl.
    expect(edit?.fields).toHaveLength(5);
    expect(edit?.fields[0]).toContain("we\tird.md");
    expect(edit?.fields[3]).toBe("/old");
    expect(edit?.fields[4]).toBe("/new");
  });

  it("emits an error record and a non-zero exit when the command fails", async () => {
    const root = await fixture({ "taken.md": "# taken\n", "old.md": "# old\n" });

    const { stdout, code } = await runCli([
      "move",
      "old.md",
      "taken.md",
      "--root",
      root,
      "--porcelain",
    ]);
    const records = parseRecords(stdout);

    expect(code).toBe(1);
    expect(records.at(-1)?.kind).toBe("error");
    expect(records.at(-1)?.fields[1]).toContain("Destination already exists");
  });

  it("marks a dry run in the summary", async () => {
    const root = await fixture({ "new.md": "# new\n", "links.md": "[old](/old)\n" });

    const { stdout } = await runCli([
      "relink",
      "old.md",
      "new.md",
      "--root",
      root,
      "--porcelain",
      "--dry-run",
    ]);
    const summary = parseRecords(stdout).at(-1);

    expect(summary?.fields[3]).toBe("1");
  });

  it("reads NUL-separated pairs from stdin", async () => {
    const root = await fixture({ "new.md": "# new\n", "links.md": "[old](/old)\n" });

    const proc = Bun.spawn(["bun", CLI, "relink", "--pairs0", "--root", root, "--porcelain"], {
      stdin: new TextEncoder().encode("old.md\0new.md\0"),
      stdout: "pipe",
      stderr: "pipe",
    });
    const stdout = await new Response(proc.stdout).text();
    await proc.exited;

    const edits = parseRecords(stdout).filter((record) => record.kind === "edit");
    expect(edits).toHaveLength(1);
    expect(edits[0]?.fields[4]).toBe("/new");
  });

  it("keeps a stable record shape", () => {
    expect(versionRecord()).toBe("version\t1");
    expect(summaryRecord(4, 1, 2, false)).toBe("summary\t4\t1\t2\t0");
  });
});
