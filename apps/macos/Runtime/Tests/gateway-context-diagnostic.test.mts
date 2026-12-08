import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeFailureDiagnostic, NATIVE_FAILURE_MESSAGES } from "../diagnostics";

const guard = "Context length exceeded: the context guard cannot safely fit ";
const prefixes = ["", "litellm.BadRequestError: ", "litellm.ContextWindowExceededError: ",
  "litellm.ContextWindowExceededError: litellm.BadRequestError: "];
const response = (statusCode: number, message: unknown, overrides: Record<string, unknown> = {}) => ({
  statusCode,
  data: { error: { type: "invalid_request_error", param: "messages",
    code: String(statusCode), message, ...overrides } },
});

test("serializer-derived numeric HTTP code and exact context guard prefix classify without exposing text", () => {
  for (const statusCode of [400, 422]) {
    for (const prefix of prefixes) {
      const error = response(statusCode, `${prefix}${guard}synthetic private token count`);
      const diagnostic = nativeFailureDiagnostic(error);
      assert.deepEqual(diagnostic, { code: "provider-context-exceeded",
        message: NATIVE_FAILURE_MESSAGES["provider-context-exceeded"],
        provider: { httpStatus: statusCode, providerCode: String(statusCode) } });
      assert(!JSON.stringify(diagnostic).includes("synthetic private"));
      assert.equal(nativeFailureDiagnostic({ cause: error }).code, "provider-context-exceeded");
    }
  }
});

test("numeric-code fallback requires same-node own fields and exact bounded message", () => {
  const good = `${guard}synthetic private token count`;
  const cases: unknown[] = [
    response(400, good, { code: 400 }),
    response(400, good, { code: "422" }),
    response(400, good, { code: undefined }),
    response(400, good, { type: "BadRequestError" }),
    response(400, good, { type: undefined }),
    response(400, good, { param: "prompt" }),
    response(400, good, { param: undefined }),
    response(400, `${"x".repeat(2050)}${good}`),
    response(400, `quoted ${good}`),
    response(400, ` ${good}`),
    response(400, `context length exceeded: the context guard cannot safely fit x`),
    response(400, `litellm.BadRequestError: litellm.BadRequestError: ${good}`),
    response(400, `litellm.BadRequestError: litellm.ContextWindowExceededError: ${good}`),
    response(400, 123),
    { statusCode: 400, message: good, data: { error: { type: "invalid_request_error", param: "messages", code: "400" } } },
    { statusCode: 400, error: { type: "invalid_request_error", param: "messages", code: "400", message: good } },
    { statusCode: 400, cause: { data: { error: { type: "invalid_request_error", param: "messages", code: "400", message: good } } } },
    { data: { error: { type: "invalid_request_error", param: "messages", code: "400", message: good } } },
  ];
  for (const value of cases) assert.notEqual(nativeFailureDiagnostic(value).code, "provider-context-exceeded");
  for (const statusCode of [401, 403, 404, 429, 500, 503]) {
    assert.notEqual(nativeFailureDiagnostic(response(statusCode, good)).code, "provider-context-exceeded");
  }
  let accessed = false;
  const hostile = response(400, good);
  Object.defineProperty(hostile.data.error, "message", { get() { accessed = true; return good; } });
  assert.notEqual(nativeFailureDiagnostic(hostile).code, "provider-context-exceeded");
  const inherited = Object.create({ data: response(400, good).data }); inherited.statusCode = 400;
  assert.notEqual(nativeFailureDiagnostic(inherited).code, "provider-context-exceeded");
  const cycle: { cause?: unknown; statusCode: number } = { statusCode: 400 }; cycle.cause = cycle;
  assert.notEqual(nativeFailureDiagnostic(cycle).code, "provider-context-exceeded");
  let deep: unknown = response(400, good);
  for (let index = 0; index < 6; index++) deep = { cause: deep };
  assert.notEqual(nativeFailureDiagnostic(deep).code, "provider-context-exceeded");
  assert.equal(accessed, false);
});
