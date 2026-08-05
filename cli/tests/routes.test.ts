import { describe, expect, it } from "bun:test";
import { orderRouteMoves, replaceRoutes, routeFor, type RouteMove } from "../src/routes";

function file(oldRoute: string, newRoute: string): RouteMove {
  return { oldRoute, newRoute, directory: false };
}

function dir(oldRoute: string, newRoute: string): RouteMove {
  return { oldRoute, newRoute, directory: true };
}

/** Rewrites through the ordering step, the way real callers do. */
function rewrite(url: string, moves: readonly RouteMove[]): string {
  return replaceRoutes(url, orderRouteMoves(moves)) ?? url;
}

describe("routeFor", () => {
  it("strips the extension, a trailing index, and duplicate slashes", () => {
    expect(routeFor("guides/old.mdx")).toBe("/guides/old");
    expect(routeFor("guides/index.md")).toBe("/guides");
    expect(routeFor("index.md")).toBe("/");
  });
});

describe("replaceRoutes batching", () => {
  it("applies a chain without letting a link travel two hops", () => {
    const moves = [file("/a", "/b"), file("/b", "/c")];

    expect(rewrite("/a", moves)).toBe("/b");
    expect(rewrite("/b", moves)).toBe("/c");
    expect(rewrite("/c", moves)).toBe("/c");
  });

  it("gives the same chain result whichever order the moves arrive in", () => {
    const forward = [file("/a", "/b"), file("/b", "/c")];
    const backward = [file("/b", "/c"), file("/a", "/b")];

    expect(rewrite("/a", forward)).toBe(rewrite("/a", backward));
    expect(rewrite("/b", forward)).toBe(rewrite("/b", backward));
  });

  it("swaps two routes instead of cancelling itself out", () => {
    const moves = [file("/a", "/b"), file("/b", "/a")];

    expect(rewrite("/a", moves)).toBe("/b");
    expect(rewrite("/b", moves)).toBe("/a");
  });

  it("rotates a three-cycle by exactly one step", () => {
    const moves = [file("/a", "/b"), file("/b", "/c"), file("/c", "/a")];

    expect(rewrite("/a", moves)).toBe("/b");
    expect(rewrite("/b", moves)).toBe("/c");
    expect(rewrite("/c", moves)).toBe("/a");
  });

  it("prefers the most specific directory move for a nested path", () => {
    const moves = [dir("/guides", "/x"), dir("/guides/deep", "/y")];

    expect(rewrite("/guides/deep/page", moves)).toBe("/y/page");
    expect(rewrite("/guides/other", moves)).toBe("/x/other");
  });

  it("prefers an exact file move over a directory prefix at the same route", () => {
    const moves = [dir("/guides/old", "/from-dir"), file("/guides/old", "/from-file")];

    expect(rewrite("/guides/old", moves)).toBe("/from-file");
    // A child can only have come from the directory.
    expect(rewrite("/guides/old/child", moves)).toBe("/from-dir/child");
  });

  it("drops an identity move without letting it shadow a real one", () => {
    const moves = [file("/a", "/a"), dir("/a", "/b")];

    expect(rewrite("/a", moves)).toBe("/b");
    expect(rewrite("/a/child", moves)).toBe("/b/child");
  });

  it("rejects two moves claiming the same source route", () => {
    expect(() => orderRouteMoves([file("/a", "/b"), file("/a", "/c")])).toThrow(
      "Conflicting moves",
    );
  });

  it("keeps the trailing slash and the query or hash suffix", () => {
    const moves = [file("/a", "/b")];

    expect(rewrite("/a/?x=1#f", moves)).toBe("/b/?x=1#f");
    expect(rewrite("/a#f", moves)).toBe("/b#f");
    expect(rewrite("/a/", moves)).toBe("/b/");
  });

  it("leaves relative, protocol-relative, and unrelated URLs alone", () => {
    const moves = [file("/a", "/b")];

    expect(replaceRoutes("a/b", orderRouteMoves(moves))).toBeUndefined();
    expect(replaceRoutes("//example.com/a", orderRouteMoves(moves))).toBeUndefined();
    expect(replaceRoutes("/ab", orderRouteMoves(moves))).toBeUndefined();
  });
});
