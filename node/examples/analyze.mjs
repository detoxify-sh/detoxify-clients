// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run `npm run build` first.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.
import { Detoxify, DetoxifyError } from "../dist/esm/index.js";

const detoxify = new Detoxify({ baseUrl: process.env.DETOXIFY_BASE_URL || undefined });
const text = process.env.DETOXIFY_TEXT ?? "hello";
const environment = process.env.DETOXIFY_EXAMPLE_ENVIRONMENT;

try {
  if (environment) {
    const { id } = await detoxify.submit(text, { environment });
    const result = await detoxify.waitForResult(id);

    console.log(
      JSON.stringify(
        result.status === "completed"
          ? { ok: true, id, model: result.result.model, scores: result.result.scores }
          : { ok: false, id, class: "DetoxifyError", code: result.error.code, status: null },
      ),
    );
  } else {
    const { model, scores } = await detoxify.analyze(text);

    console.log(JSON.stringify({ ok: true, model, scores }));
  }
} catch (error) {
  if (!(error instanceof DetoxifyError)) throw error;
  console.log(
    JSON.stringify({ ok: false, class: error.name, code: error.code, status: error.status }),
  );
}
