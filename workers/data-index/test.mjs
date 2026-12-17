// Testes da página-índice sem rede: node workers/data-index/test.mjs
import assert from "node:assert/strict";
import worker from "./src/index.js";

const cubes = { years: { 1992: { files: {} }, 2031: { files: {} } } };
const bucket = {
  list: async ({ prefix }) => ({ delimitedPrefixes: [1994, 1995, 2030].map((y) => `${prefix}${y}/`) }),
  get: async () => ({ json: async () => cubes }),
};
const render = async (BUCKET) =>
  (await worker.fetch(new Request("https://data.sidneybissoli.com/"), { BUCKET })).text();

const html = await render(bucket);
assert.match(html, /<code>sinasc\/<\/code><\/td><td>1994–2030</);
assert.match(html, /<code>sih\/cubos\/<\/code><\/td><td>1992–2031</);
assert.match(html, /internações \(1992–2031\)\."/);

// Bucket fora do ar: a página sai, sem inventar ano final.
const falha = async () => {
  throw new Error("fora do ar");
};
const semBucket = await render({ list: falha, get: falha });
assert.match(semBucket, /<code>sinasc\/<\/code><\/td><td>1994–presente</);
assert.match(semBucket, /<code>sih\/cubos\/<\/code><\/td><td>1992–presente</);
assert.match(semBucket, /não pôde ser lido \(fora do ar\)/);
console.log("data-index: ok");
