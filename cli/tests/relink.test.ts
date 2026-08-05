import { afterEach, describe, expect, it } from "bun:test";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { moveAstroDocs, relinkAstroDocs } from "../src/links";

const roots: string[] = [];

async function fixture(files: Record<string, string>): Promise<string> {
  const root = await mkdtemp(path.join(tmpdir(), "astro-links-relink-"));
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

describe("relinkAstroDocs", () => {
  afterEach(async () => {
    await Promise.all(roots.splice(0).map((root) => rm(root, { recursive: true, force: true })));
  });

  it("rewrites links without renaming anything", async () => {
    // The move has already happened, the way Yazi leaves things.
    const root = await fixture({ "new.md": "# Old\n", "links.md": "[old](/old)\n" });

    await relinkAstroDocs({ root, moves: [{ from: "old.md", to: "new.md" }] });

    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[old](/new)\n");
    expect(existsSync(path.join(root, "new.md"))).toBe(true);
    expect(existsSync(path.join(root, "old.md"))).toBe(false);
  });

  it("flips both sides of a swap exactly once", async () => {
    // Both ends exist after a swap, so a source-must-be-missing guard would be wrong.
    const root = await fixture({
      "a.md": "# was b\n",
      "b.md": "# was a\n",
      "links.md": "[a](/a) [b](/b)\n",
    });

    await relinkAstroDocs({
      root,
      moves: [
        { from: "a.md", to: "b.md" },
        { from: "b.md", to: "a.md" },
      ],
    });

    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[a](/b) [b](/a)\n");
  });

  it("applies a chained batch differently from two sequential moves", async () => {
    const batched = await fixture({
      "a.md": "# a\n",
      "b.md": "# b\n",
      "c.md": "# c\n",
      "links.md": "[a](/a) [b](/b)\n",
    });
    await relinkAstroDocs({
      root: batched,
      moves: [
        { from: "a.md", to: "b.md" },
        { from: "b.md", to: "c.md" },
      ],
    });
    expect(await readFile(path.join(batched, "links.md"), "utf8")).toBe("[a](/b) [b](/c)\n");

    // Doing the same two moves one after another re-reads the file the first
    // pass wrote, so the link to /a travels two hops. That is the bug the
    // single-crawl batch exists to avoid.
    const sequential = await fixture({ "a.md": "# a\n", "links.md": "[a](/a) [b](/b)\n" });
    await moveAstroDocs({ root: sequential, from: "a.md", to: "b.md" });
    await moveAstroDocs({ root: sequential, from: "b.md", to: "c.md" });
    expect(await readFile(path.join(sequential, "links.md"), "utf8")).toBe("[a](/c) [b](/c)\n");
  });

  it("infers a directory move by stat-ing the destination", async () => {
    const root = await fixture({
      "new/nested/index.md": "[child](/old/child/)\n",
      "new/nested/child.md": "[home](/old/)\n",
      "other.md": "[old](/old) [child](/old/child#part) [similar](/older/)\n",
    });

    await relinkAstroDocs({ root, moves: [{ from: "old", to: "new/nested" }] });

    expect(await readFile(path.join(root, "other.md"), "utf8")).toBe(
      "[old](/new/nested) [child](/new/nested/child#part) [similar](/older/)\n",
    );
  });

  it("treats a missing destination with a document extension as a file", async () => {
    // The destination can be gone already, for instance when a later operation
    // moved it on again before the plugin caught up.
    const root = await fixture({ "links.md": "[old](/old)\n" });

    const result = await relinkAstroDocs({ root, moves: [{ from: "old.md", to: "new.md" }] });

    expect(result.skipped).toHaveLength(0);
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[old](/new)\n");
  });

  it("refuses an unresolvable destination but still applies the rest of the batch", async () => {
    const root = await fixture({ "b.md": "# b\n", "links.md": "[a](/a) [gone](/gone)\n" });

    const result = await relinkAstroDocs({
      root,
      moves: [
        { from: "gone", to: "vanished" },
        { from: "a.md", to: "b.md" },
      ],
    });

    expect(result.skipped).toEqual([
      { move: { from: "gone", to: "vanished" }, reason: "unresolvable" },
    ]);
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[a](/b) [gone](/gone)\n");
  });

  it("skips pairs outside the content root instead of throwing", async () => {
    const root = await fixture({ "b.md": "# b\n", "links.md": "[a](/a)\n" });

    const result = await relinkAstroDocs({
      root,
      moves: [
        { from: "../elsewhere.md", to: "../other.md" },
        { from: "a.md", to: "b.md" },
      ],
    });

    expect(result.skipped[0]?.reason).toBe("outside-root");
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[a](/b)\n");
  });

  it("skips non-document pairs", async () => {
    const root = await fixture({ "logo.png": "binary\n", "links.md": "[a](/a)\n" });

    const result = await relinkAstroDocs({ root, moves: [{ from: "icon.png", to: "logo.png" }] });

    expect(result.skipped[0]?.reason).toBe("not-a-document");
    expect(result.linksUpdated).toBe(0);
  });

  it("skips a move that does not change the route", async () => {
    const root = await fixture({ "a/index.md": "# a\n", "links.md": "[a](/a)\n" });

    const result = await relinkAstroDocs({ root, moves: [{ from: "a.md", to: "a/index.md" }] });

    expect(result.skipped[0]?.reason).toBe("identity");
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[a](/a)\n");
  });

  it("reports changes under dry run without writing", async () => {
    const root = await fixture({ "new.md": "# new\n", "links.md": "[old](/old)\n" });

    const result = await relinkAstroDocs({
      root,
      moves: [{ from: "old.md", to: "new.md" }],
      dryRun: true,
    });

    expect(result.linksUpdated).toBe(1);
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[old](/old)\n");
  });

  it("crawls the tree once for a multi-move batch", async () => {
    const root = await fixture({
      "b.md": "# b\n",
      "d.md": "# d\n",
      "f.md": "# f\n",
      "h.md": "# h\n",
      "links.md": "[a](/a) [c](/c) [e](/e) [g](/g)\n",
    });

    const result = await relinkAstroDocs({
      root,
      moves: [
        { from: "a.md", to: "b.md" },
        { from: "c.md", to: "d.md" },
        { from: "e.md", to: "f.md" },
        { from: "g.md", to: "h.md" },
      ],
    });

    // Five files exist; a per-move crawl would report twenty.
    expect(result.filesScanned).toBe(5);
    expect(result.linksUpdated).toBe(4);
  });

  it("agrees with and without the prefilter", async () => {
    const files = { "new.md": "# new\n", "links.md": "[old](/old) [enc](/old%20page)\n" };
    const withFilter = await fixture(files);
    const withoutFilter = await fixture(files);
    const moves = [{ from: "old.md", to: "new.md" }];

    await relinkAstroDocs({ root: withFilter, moves });
    await relinkAstroDocs({ root: withoutFilter, moves, prefilter: false });

    expect(await readFile(path.join(withFilter, "links.md"), "utf8")).toBe(
      await readFile(path.join(withoutFilter, "links.md"), "utf8"),
    );
  });

  it("handles a real on-disk directory rename", async () => {
    const root = await fixture({
      "old/index.md": "[child](/old/child/)\n",
      "old/child.md": "[home](/old/)\n",
      "other.md": "[old](/old)\n",
    });
    await rename(path.join(root, "old"), path.join(root, "new"));

    await relinkAstroDocs({ root, moves: [{ from: "old", to: "new" }] });

    expect(await readFile(path.join(root, "new/index.md"), "utf8")).toBe("[child](/new/child/)\n");
    expect(await readFile(path.join(root, "other.md"), "utf8")).toBe("[old](/new)\n");
  });
});
