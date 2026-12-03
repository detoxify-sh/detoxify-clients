// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run `npm run build` first.
import { Detoxify, DetoxifyError } from "../dist/esm/index.js";

const detoxify = new Detoxify({ baseUrl: process.env.DETOXIFY_BASE_URL || undefined });

try {
  const { model, scores } = await detoxify.analyze(process.env.DETOXIFY_TEXT ?? "hello");

  console.log(JSON.stringify({ ok: true, model, scores }));
} catch (error) {
  if (!(error instanceof DetoxifyError)) throw error;
  console.log(
    JSON.stringify({ ok: false, class: error.name, code: error.code, status: error.status }),
  );
}
