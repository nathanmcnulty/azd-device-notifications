import type { HttpRequest, HttpResponseInit } from "@azure/functions";

// Keep this in sync with FUNCTIONS_REQUEST_BODY_SIZE_LIMIT in resources.bicep.
export const MAX_HTTP_BODY_BYTES = 256 * 1024;

type JsonObjectResult = { body: Record<string, unknown>; response?: never }
  | { body?: never; response: HttpResponseInit };

// JSON.parse validates syntax but keeps only the last value for a repeated
// name. Walk the original, validated text without recursing. Only a member
// name can be a string followed by a colon, even inside arrays of objects.
function hasDuplicateMembers(json: string): boolean {
  const objects: Set<string>[] = [];
  for (let i = 0; i < json.length; i++) {
    if (json[i] === "{") objects.push(new Set());
    else if (json[i] === "}") objects.pop();
    else if (json[i] === '"') {
      const start = i;
      while (++i < json.length && json[i] !== '"') {
        if (json[i] === "\\") i++; // Skip the escaped character, including quotes.
      }
      let next = i + 1;
      while (next < json.length && /\s/.test(json[next])) next++;
      if (json[next] !== ":") continue;

      // Decode escapes exactly as the object parser does.
      const name: string = JSON.parse(json.slice(start, i + 1));
      const names = objects[objects.length - 1];
      if (names.has(name)) return true;
      names.add(name);
    }
  }
  return false;
}

export async function readBoundedJsonObject(
  request: Pick<HttpRequest, "headers" | "body">,
  options: { rejectDuplicateMembers?: boolean } = {}
): Promise<JsonObjectResult> {
  const invalid = (): JsonObjectResult => ({ response: { status: 400, jsonBody: { success: false, status: "invalid", message: "Request body must be a valid JSON object." } } });
  const oversized = (): JsonObjectResult => ({ response: { status: 413, jsonBody: { success: false, status: "invalid", message: "Request body exceeds 256 KiB." } } });
  const length = request.headers.get("content-length");
  if (length !== null && (!/^\d+$/.test(length) || !Number.isSafeInteger(Number(length)))) return invalid();
  if (length !== null && Number(length) > MAX_HTTP_BODY_BYTES) {
    // Cancellation is initiated without waiting for an untrusted producer's cleanup.
    void request.body?.cancel().catch(() => {});
    return oversized();
  }
  if (!request.body) return invalid();

  const reader = request.body.getReader();
  const chunks: Buffer[] = [];
  let bytes = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!(value instanceof Uint8Array)) return invalid();
      bytes += value.byteLength;
      if (bytes > MAX_HTTP_BODY_BYTES) {
        void reader.cancel().catch(() => {});
        return oversized();
      }
      chunks.push(Buffer.from(value));
    }
    const text = new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks, bytes));
    const parsed: unknown = JSON.parse(text);
    if (options.rejectDuplicateMembers && hasDuplicateMembers(text)) return invalid();
    if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) return invalid();
    return { body: parsed as Record<string, unknown> };
  } catch {
    return invalid();
  } finally {
    reader.releaseLock();
  }
}
