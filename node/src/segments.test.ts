import { describe, expect, it } from "vitest";

import { Detoxify, MAX_TEXT_LENGTH } from "./index.js";
import { segmentsOf } from "./segments.js";

describe("segmentsOf", () => {
  it("leaves a text that fits alone, whatever is in it", () => {
    for (const text of ["", "hi", "   ", "a".repeat(MAX_TEXT_LENGTH)]) {
      expect(segmentsOf(text)).toEqual([text]);
    }
  });

  it("cuts after the last sentence that fits, then after the last word, then at the limit", () => {
    expect(segmentsOf("One two. Three four! Five six? Seven", 12)).toEqual([
      "One two.",
      " Three four!",
      " Five six?",
      " Seven",
    ]);
    expect(segmentsOf("alpha beta gamma delta", 12)).toEqual(["alpha beta ", "gamma delta"]);
    expect(segmentsOf("abcdefghij", 4)).toEqual(["abcd", "efgh", "ij"]);
  });

  it("does not take a full stop inside a word or number for a sentence's end", () => {
    expect(segmentsOf("v1.2.3 costs 4.50 today ok", 16)).toEqual([
      "v1.2.3 costs ",
      "4.50 today ok",
    ]);
  });

  it("never parts the two halves of one character", () => {
    const segments = segmentsOf(`a${"😀".repeat(5)}`, 4);

    expect(segments).toEqual(["a😀", "😀😀", "😀😀"]);
    expect(segmentsOf("😀😀", 1)).toEqual(["😀", "😀"]);
  });

  it("leaves out segments that are only whitespace, and sends an all-blank text whole", () => {
    expect(segmentsOf(`word ${" ".repeat(10)}`, 5)).toEqual(["word "]);
    expect(segmentsOf(" \n\t ".repeat(4), 5)).toEqual([" \n\t ".repeat(4)]);
  });

  it("loses nothing but blank segments", () => {
    const text = "The quick brown fox. Jumps over! The lazy dog? ".repeat(2_000);

    expect(segmentsOf(text).join("")).toBe(text);
    expect(segmentsOf(text).every((segment) => segment.length <= MAX_TEXT_LENGTH)).toBe(true);
  });
});

describe("a long text", () => {
  const scores = (toxicity: number, insult: number) => ({
    toxicity,
    severe_toxicity: 0.1,
    obscene: 0.1,
    threat: 0.1,
    insult,
    identity_attack: 0.1,
  });
  const long = `${"First part. ".repeat(1_500)}${"Second part. ".repeat(1_000)}`;

  function clientWith(answers: ReturnType<typeof scores>[], options = {}) {
    const sent: string[] = [];
    const fetch = async (_: unknown, init?: RequestInit) => {
      sent.push((JSON.parse(init!.body as string) as { text: string }).text);

      return new Response(
        JSON.stringify({ model: "original", scores: answers[sent.length - 1] ?? answers.at(-1) }),
        { status: 200 },
      );
    };

    return { client: new Detoxify({ fetch, apiKey: null, ...options }), sent };
  }

  it("is sent in segments, and analyze returns each score's highest", async () => {
    const { client, sent } = clientWith([scores(0.9, 0.2), scores(0.3, 0.7)]);
    const result = await client.analyze(long);

    expect(sent).toHaveLength(2);
    expect(sent.join("")).toBe(long);
    expect(result).toEqual({ model: "original", scores: scores(0.9, 0.7) });
  });

  it("gives analyzeSegments one result per segment, and a list of one for a short text", async () => {
    const { client } = clientWith([scores(0.9, 0.2), scores(0.3, 0.7)]);

    expect(await client.analyzeSegments(long)).toEqual([
      { model: "original", scores: scores(0.9, 0.2) },
      { model: "original", scores: scores(0.3, 0.7) },
    ]);
    expect(await client.analyzeSegments("short")).toHaveLength(1);
  });

  it("caches each segment, so a repeat sends nothing and the cache keeps its own copies", async () => {
    const { client, sent } = clientWith([scores(0.9, 0.2), scores(0.3, 0.7)]);
    const first = await client.analyze(long);

    first.scores.toxicity = 0;
    expect((await client.analyze(long)).scores).toEqual(scores(0.9, 0.7));
    expect((await client.analyzeSegments(long))[0]!.scores).toEqual(scores(0.9, 0.2));
    expect(sent).toHaveLength(2);
  });

  it("is sent whole with splitLongTexts off", async () => {
    const { client, sent } = clientWith([scores(0.1, 0.1)], { splitLongTexts: false });

    expect(await client.analyzeSegments(long)).toHaveLength(1);
    expect(sent).toEqual([long]);
  });
});
