import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeFailureDiagnostic, NativeDiagnosticError, NATIVE_FAILURE_MESSAGES, type NativeFailureCode } from "../diagnostics";

test("only an observed length limit uses the output-incomplete diagnostic", () => {
  const expected = "The reply hit the length limit. Any answer received so far is kept.";
  const limited = nativeFailureDiagnostic(new NativeDiagnosticError("provider-output-incomplete"));
  assert.equal(limited.code, "provider-output-incomplete");
  assert.equal(limited.message, expected);
  const failures = [
    ...["AI_NoOutputGeneratedError", "AI_NoContentGeneratedError", "AI_EmptyResponseBodyError"].map(name => ({
      name, message: "synthetic-private-provider-detail output_limit=9999",
    })),
  ];
  for (const failure of failures) {
    const diagnostic = nativeFailureDiagnostic(failure);
    assert.equal(diagnostic.code, "provider-response-invalid");
    assert.equal(diagnostic.message, NATIVE_FAILURE_MESSAGES["provider-response-invalid"]);
    assert.equal(JSON.stringify(diagnostic).includes("synthetic-private-provider-detail"), false);
    assert.equal(JSON.stringify(diagnostic).includes("9999"), false);
  }
});

test("Mastra's typed empty and length stream errors retain distinct safe diagnostics", () => {
  const base = { id: "AGENT_STREAM_ERROR", domain: "AGENT", message: "synthetic-private-provider-detail" };
  for (const [category, details, expected] of [
    ["SYSTEM", { runId: "fixture" }, "provider-response-invalid"],
    ["USER", { runId: "fixture", finishReason: "length" }, "provider-output-incomplete"],
  ] as const) {
    const diagnostic = nativeFailureDiagnostic({ ...base, category, details });
    assert.equal(diagnostic.code, expected);
    assert.equal(JSON.stringify(diagnostic).includes("synthetic-private-provider-detail"), false);
  }
  for (const error of [
    { ...base, category: "SYSTEM", details: { runId: "fixture", finishReason: "length" } },
    { ...base, category: "USER", details: { runId: "fixture" } },
    { ...base, category: "USER", details: { runId: "fixture", finishReason: "other" } },
    { ...base, category: "USER", details: { runId: "fixture", finishReason: "length" }, id: "OTHER" },
  ]) assert.equal(nativeFailureDiagnostic(error).code, "provider-failure");
});

test("diagnostics classify only fixed HTTP and transport fields without exposing provider data", () => {
  for (const [statusCode, expected] of [[401, "provider-authentication"], [403, "provider-authentication"], [400, "provider-request-rejected"], [422, "provider-request-rejected"], [404, "provider-model-unavailable"], [429, "provider-rate-limited"], [503, "provider-unavailable"]] as const) {
    const error = Object.assign(new Error("secret request body"), { statusCode, url: "https://secret-host", responseBody: "secret response", requestBodyValues: { apiKey: "secret-key" } });
    const diagnostic = nativeFailureDiagnostic(error);
    assert.equal(diagnostic.code, expected);
    assert.equal(diagnostic.message, NATIVE_FAILURE_MESSAGES[expected]);
    assert(!JSON.stringify(diagnostic).includes("secret"));
  }
  assert.equal(nativeFailureDiagnostic(new TypeError("fetch failed", { cause: Object.assign(new Error("secret address"), { code: "EHOSTUNREACH" }) })).code, "provider-unreachable");
  assert.equal(nativeFailureDiagnostic({ cause: { code: "CERT_HAS_EXPIRED" } }).code, "provider-secure-connection");
  assert.equal(nativeFailureDiagnostic({ name: "AI_TypeValidationError", message: "secret payload" }).code, "provider-response-invalid");
  for (const name of ["AI_NoOutputGeneratedError", "AI_EmptyResponseBodyError"]) {
    const diagnostic = nativeFailureDiagnostic({ name, message: "secret provider stream or request text" });
    assert.equal(diagnostic.code, "provider-response-invalid");
    assert.equal(diagnostic.message, NATIVE_FAILURE_MESSAGES["provider-response-invalid"]);
    assert.equal(JSON.stringify(diagnostic).includes("secret"), false);
  }
  assert.equal(nativeFailureDiagnostic(new NativeDiagnosticError("tool-call-invalid")).code, "tool-call-invalid");
  const budget = nativeFailureDiagnostic(new NativeDiagnosticError("workspace-call-budget-exhausted"));
  assert.equal(budget.code, "workspace-call-budget-exhausted");
  assert.equal(budget.message, NATIVE_FAILURE_MESSAGES["workspace-call-budget-exhausted"]);
});

test("diagnostics ignore messages, malicious accessors, inherited fields and cyclic causes", () => {
  let touched = false;
  const getter = Object.defineProperty({}, "statusCode", { get() { touched = true; throw new Error("secret"); } });
  for (const error of [new Error("401 secret invalid tool"), { statusCode: "401" }, Object.create({ statusCode: 401 }), getter, { name: { toString() { touched = true; return "AI_TypeValidationError"; } } }]) {
    assert.equal(nativeFailureDiagnostic(error).code, "provider-failure");
  }
  const cyclic: { cause?: unknown } = {}; cyclic.cause = cyclic;
  assert.equal(nativeFailureDiagnostic(cyclic).code, "provider-failure");
  assert.equal(touched, false);
});

test("streamed provider errors map only allowlisted structural codes without exposing messages", () => {
  const cases = [
    ["context_length_exceeded", "provider-context-exceeded"],
    ["context_window_exceeded", "provider-context-exceeded"],
    ["max_context_length_exceeded", "provider-context-exceeded"],
    ["prompt_too_long", "provider-context-exceeded"],
    ["input_too_long", "provider-context-exceeded"],
    ["authentication_error", "provider-authentication"],
    ["invalid_request_error", "provider-request-rejected"],
    ["rate_limit_exceeded", "provider-rate-limited"],
    ["model_not_found", "provider-model-unavailable"],
    ["internal_server_error", "provider-unavailable"],
    ["server_error", "provider-unavailable"],
  ] as const;
  for (const [value, expected] of cases) {
    for (const error of [{ code: value, message: "secret provider detail" },
      { type: value, message: "secret provider detail" }]) {
      const diagnostic = nativeFailureDiagnostic(error);
      assert.equal(diagnostic.code, expected);
      assert.equal(diagnostic.message, NATIVE_FAILURE_MESSAGES[expected]);
      assert.deepEqual(diagnostic.provider, { providerCode: value });
      assert.equal(JSON.stringify(diagnostic).includes("secret"), false);
    }
  }
  assert.equal(nativeFailureDiagnostic({ type: "invalid_request_error",
    code: "context_length_exceeded" }).code, "provider-context-exceeded");

  let touched = false;
  for (const error of [
    { code: "server_error_suffix", message: "secret" },
    { type: "SERVER_ERROR", message: "secret" },
    { error: { code: "unknown_error", message: "secret" } },
    { error: { code: "server_error", message: "secret" } },
    { code: 500, message: "secret" },
    { type: "authentication_error", code: "server_error", message: "secret" },
    { type: "authentication_error", code: "context_length_exceeded", message: "secret" },
    Object.create({ code: "server_error" }),
    Object.defineProperty({}, "type", { get() { touched = true; return "server_error"; } }),
  ]) {
    assert.equal(nativeFailureDiagnostic(error).code, "provider-failure");
  }
  assert.equal(touched, false);
});

test("context-window rejection recognizes 413 and allowlisted structural codes under 400/422", () => {
  const allowlistedCodes = [
    "context_length_exceeded",
    "context_window_exceeded",
    "max_context_length_exceeded",
    "prompt_too_long",
    "input_too_long",
  ] as const;

  // 1. HTTP 413 unconditionally maps to provider-context-exceeded
  const error413 = Object.assign(new Error("secret payload too large"), {
    statusCode: 413,
    secretDetail: "secret token count 9999",
  });
  const diag413 = nativeFailureDiagnostic(error413);
  assert.equal(diag413.code, "provider-context-exceeded");
  assert.equal(diag413.message, NATIVE_FAILURE_MESSAGES["provider-context-exceeded"]);
  assert(!JSON.stringify(diag413).includes("secret"));

  // 2. HTTP 400 and 422 with allowlisted own 'code' or 'type'
  for (const statusCode of [400, 422] as const) {
    for (const codeValue of allowlistedCodes) {
      // Direct own 'code'
      const errWithCode = Object.assign(new Error("secret model rejected"), {
        statusCode,
        code: codeValue,
        secretPrompt: "secret prompt text",
      });
      const diagWithCode = nativeFailureDiagnostic(errWithCode);
      assert.equal(diagWithCode.code, "provider-context-exceeded", `statusCode ${statusCode} with code ${codeValue}`);
      assert.equal(diagWithCode.message, NATIVE_FAILURE_MESSAGES["provider-context-exceeded"]);
      assert(!JSON.stringify(diagWithCode).includes("secret"));

      // Direct own 'type'
      const errWithType = Object.assign(new Error("secret model rejected"), {
        statusCode,
        type: codeValue,
        secretPrompt: "secret prompt text",
      });
      const diagWithType = nativeFailureDiagnostic(errWithType);
      assert.equal(diagWithType.code, "provider-context-exceeded", `statusCode ${statusCode} with type ${codeValue}`);
      assert.equal(diagWithType.message, NATIVE_FAILURE_MESSAGES["provider-context-exceeded"]);
      assert(!JSON.stringify(diagWithType).includes("secret"));
    }
  }

  // 3. Structural code inside cause chain
  const causeChainError = new Error("Provider request failed", {
    cause: Object.assign(new Error("secret inner cause"), {
      statusCode: 400,
      cause: { code: "context_length_exceeded" },
    }),
  });
  assert.equal(nativeFailureDiagnostic(causeChainError).code, "provider-context-exceeded");

  // 4. Generic 400 and 422 without allowlisted code remains provider-request-rejected
  assert.equal(nativeFailureDiagnostic({ statusCode: 400 }).code, "provider-request-rejected");
  assert.equal(nativeFailureDiagnostic({ statusCode: 422 }).code, "provider-request-rejected");
  assert.equal(nativeFailureDiagnostic({ statusCode: 400, code: "invalid_request_error" }).code, "provider-request-rejected");
  assert.equal(nativeFailureDiagnostic({ statusCode: 422, type: "unprocessable_entity" }).code, "provider-request-rejected");
});

test("context-window rejection ignores messages, accessors, inherited fields, overlong strings and preserves precedence", () => {
  let touchedAccessor = false;
  const getterCode = Object.defineProperty({ statusCode: 400 }, "code", {
    get() { touchedAccessor = true; return "context_length_exceeded"; },
  });
  const getterType = Object.defineProperty({ statusCode: 400 }, "type", {
    get() { touchedAccessor = true; return "context_length_exceeded"; },
  });

  // Message containing text "context length exceeded" without structural code must NOT trigger
  assert.equal(
    nativeFailureDiagnostic(Object.assign(new Error("context length exceeded secret prompt"), { statusCode: 400 })).code,
    "provider-request-rejected",
  );
  assert.equal(
    nativeFailureDiagnostic(new Error("context_length_exceeded secret")).code,
    "provider-failure",
  );

  // Inherited code and type are ignored
  const inheritedCode = Object.create({ code: "context_length_exceeded" });
  inheritedCode.statusCode = 400;
  assert.equal(nativeFailureDiagnostic(inheritedCode).code, "provider-request-rejected");

  const inheritedType = Object.create({ type: "context_length_exceeded" });
  inheritedType.statusCode = 400;
  assert.equal(nativeFailureDiagnostic(inheritedType).code, "provider-request-rejected");

  // Accessors are not executed
  assert.equal(nativeFailureDiagnostic(getterCode).code, "provider-request-rejected");
  assert.equal(nativeFailureDiagnostic(getterType).code, "provider-request-rejected");
  assert.equal(touchedAccessor, false, "accessors must never be invoked");

  // Overlong strings are ignored (> 64 chars)
  const overlong = "context_length_exceeded_" + "a".repeat(100);
  assert.equal(nativeFailureDiagnostic({ statusCode: 400, code: overlong }).code, "provider-request-rejected");

  // Case-sensitive exact match: uppercase or substring ignored
  assert.equal(nativeFailureDiagnostic({ statusCode: 400, code: "CONTEXT_LENGTH_EXCEEDED" }).code, "provider-request-rejected");
  assert.equal(nativeFailureDiagnostic({ statusCode: 400, code: "prefix_context_length_exceeded" }).code, "provider-request-rejected");

  // Higher-priority status codes maintain precedence even if context_length_exceeded is present
  assert.equal(nativeFailureDiagnostic({ statusCode: 401, code: "context_length_exceeded" }).code, "provider-authentication");
  assert.equal(nativeFailureDiagnostic({ statusCode: 403, code: "context_length_exceeded" }).code, "provider-authentication");
  assert.equal(nativeFailureDiagnostic({ statusCode: 404, code: "context_length_exceeded" }).code, "provider-model-unavailable");
  assert.equal(nativeFailureDiagnostic({ statusCode: 429, code: "context_length_exceeded" }).code, "provider-rate-limited");
  assert.equal(nativeFailureDiagnostic({ statusCode: 500, code: "context_length_exceeded" }).code, "provider-unavailable");
  assert.equal(nativeFailureDiagnostic({ statusCode: 503, code: "context_length_exceeded" }).code, "provider-unavailable");

  // NativeDiagnosticError retains strict precedence
  assert.equal(
    nativeFailureDiagnostic(new NativeDiagnosticError("provider-authentication")).code,
    "provider-authentication",
  );
});

test("structural rejection classifies tool schema, choice, and prompt under 400/422 without exposing secret data", () => {
  const cases: Array<{
    target: { statusCode: number; data?: { error?: { param?: string; code?: string; message?: string } }; code?: string; type?: string; message?: string };
    expected: NativeFailureCode;
  }> = [
    // tool schema via param
    { target: { statusCode: 400, data: { error: { param: "tools", message: "secret provider tool error" } } }, expected: "provider-tool-schema-rejected" },
    { target: { statusCode: 422, data: { error: { param: "tools[0].function", message: "secret schema detail" } } }, expected: "provider-tool-schema-rejected" },
    { target: { statusCode: 400, data: { error: { param: "functions[0].args", message: "secret func detail" } } }, expected: "provider-tool-schema-rejected" },
    // tool schema via code
    { target: { statusCode: 400, code: "invalid_tool_schema", message: "secret code detail" }, expected: "provider-tool-schema-rejected" },
    { target: { statusCode: 422, data: { error: { code: "tools_not_supported", message: "secret code detail" } } }, expected: "provider-tool-schema-rejected" },
    // tool choice via param
    { target: { statusCode: 400, data: { error: { param: "tool_choice", message: "secret choice detail" } } }, expected: "provider-tool-choice-rejected" },
    { target: { statusCode: 422, data: { error: { param: "parallel_tool_calls", message: "secret parallel detail" } } }, expected: "provider-tool-choice-rejected" },
    // tool choice via code
    { target: { statusCode: 400, code: "invalid_tool_choice", message: "secret choice detail" }, expected: "provider-tool-choice-rejected" },
    { target: { statusCode: 422, data: { error: { code: "unsupported_tool_choice", message: "secret choice detail" } } }, expected: "provider-tool-choice-rejected" },
    // prompt via param
    { target: { statusCode: 400, data: { error: { param: "messages", message: "secret msg detail" } } }, expected: "provider-prompt-rejected" },
    { target: { statusCode: 422, data: { error: { param: "prompt", message: "secret prompt detail" } } }, expected: "provider-prompt-rejected" },
    // prompt via code
    { target: { statusCode: 400, code: "invalid_prompt", message: "secret prompt detail" }, expected: "provider-prompt-rejected" },
    { target: { statusCode: 422, data: { error: { code: "messages_rejected", message: "secret msg detail" } } }, expected: "provider-prompt-rejected" },
    // unrecognized / generic stays provider-request-rejected
    { target: { statusCode: 400, data: { error: { param: "other_field", message: "secret detail" } } }, expected: "provider-request-rejected" },
    { target: { statusCode: 422, code: "other_code", message: "secret detail" }, expected: "provider-request-rejected" },
  ];

  for (const { target, expected } of cases) {
    const diag = nativeFailureDiagnostic(target);
    assert.equal(diag.code, expected);
    assert.equal(diag.message, NATIVE_FAILURE_MESSAGES[expected]);
    assert.equal(JSON.stringify(diag).includes("secret"), false);
  }

  // Traversal through cause chain
  const causeError = new Error("Request failed", {
    cause: { statusCode: 400, data: { error: { param: "tools[0]" } } },
  });
  assert.equal(nativeFailureDiagnostic(causeError).code, "provider-tool-schema-rejected");
});

test("context overflow takes precedence over structural rejections under 400/422", () => {
  const precedenceCases = [
    { statusCode: 400, code: "context_length_exceeded", data: { error: { param: "tools" } } },
    { statusCode: 422, type: "prompt_too_long", data: { error: { param: "tool_choice" } } },
    { statusCode: 400, code: "max_context_length_exceeded", data: { error: { param: "messages" } } },
    { statusCode: 400, code: "input_too_long", data: { error: { code: "invalid_tool_schema" } } },
    { statusCode: 422, data: { error: { code: "context_window_exceeded", param: "tools" } } },
  ];

  for (const error of precedenceCases) {
    const diag = nativeFailureDiagnostic(error);
    assert.equal(diag.code, "provider-context-exceeded");
    assert.equal(diag.message, NATIVE_FAILURE_MESSAGES["provider-context-exceeded"]);
  }

  // Text inside message does not trigger structural rejection
  assert.equal(
    nativeFailureDiagnostic(Object.assign(new Error("invalid_tool_schema secret"), { statusCode: 400 })).code,
    "provider-request-rejected",
  );
});

test("nested SDK and provider errors after HTTP 200 map to redacted diagnostics", () => {
  const cases: Array<{ target: unknown; expected: NativeFailureCode }> = [
    // incomplete output (including the installed SDK NoContentGeneratedError)
    { target: { statusCode: 200, cause: { name: "AI_EmptyResponseBodyError", message: "secret empty" } }, expected: "provider-response-invalid" },
    { target: { statusCode: 200, lastError: { name: "AI_NoOutputGeneratedError", message: "secret drop" } }, expected: "provider-response-invalid" },
    { target: { statusCode: 200, cause: { name: "AI_NoContentGeneratedError", message: "secret incomplete" } }, expected: "provider-response-invalid" },
    // invalid response
    { target: { statusCode: 200, cause: { name: "AI_InvalidResponseDataError", data: { tok: "secret" } } }, expected: "provider-response-invalid" },
    { target: { statusCode: 200, cause: { name: "AI_TypeValidationError", value: "secret", cause: "secret" } }, expected: "provider-response-invalid" },
    { target: { statusCode: 200, cause: { name: "AI_JSONParseError", text: "secret {" } }, expected: "provider-response-invalid" },
    { target: { statusCode: 200, lastError: { name: "AI_UnsupportedFunctionalityError", functionality: "secret" } }, expected: "provider-response-invalid" },
    // server_error
    { target: { statusCode: 200, cause: { code: "server_error", message: "secret crash" } }, expected: "provider-unavailable" },
    { target: { statusCode: 200, lastError: { type: "server_error", message: "secret crash" } }, expected: "provider-unavailable" },
    { target: { statusCode: 200, cause: { cause: { code: "server_error" } } }, expected: "provider-unavailable" },
    // unknown error
    { target: { statusCode: 200, cause: { code: "unknown_error", message: "secret unknown" } }, expected: "provider-failure" },
    { target: { statusCode: 200, lastError: new Error("secret generic abort") }, expected: "provider-failure" },
  ];

  for (const { target, expected } of cases) {
    const diag = nativeFailureDiagnostic(target);
    assert.equal(diag.code, expected);
    assert.equal(diag.message, NATIVE_FAILURE_MESSAGES[expected]);
    assert.equal(JSON.stringify(diag).includes("secret"), false);
  }

  let touched = false;
  const hostile = { statusCode: 200 };
  for (const prop of ["cause", "lastError", "code", "name"] as const) {
    Object.defineProperty(hostile, prop, { get() { touched = true; throw new Error("secret"); } });
  }
  assert.equal(nativeFailureDiagnostic(hostile).code, "provider-failure");
  assert.equal(touched, false);
});


test("connection diagnostic retains only allowlisted code and observed-status flag", () => {
  const base = NATIVE_FAILURE_MESSAGES["provider-unreachable"];
  for (const code of ["ECONNREFUSED", "ECONNRESET", "ENETUNREACH", "ENETDOWN", "EHOSTUNREACH", "EHOSTDOWN", "ENOTFOUND", "EAI_AGAIN", "ETIMEDOUT", "EACCES", "EPERM", "UND_ERR_CONNECT_TIMEOUT", "UND_ERR_SOCKET"]) {
    const error = { message: "secret body", url: "https://secret-host", cause: { code, headers: { authorization: "secret-key" } } };
    assert.deepEqual(nativeFailureDiagnostic(error), {
      code: "provider-unreachable", message: `${base} [transport=${code};http=unobserved]`,
      provider: { transportCode: code },
    });
    assert.equal(nativeFailureDiagnostic({ statusCode: 200, lastError: error }).message,
      `${base} [transport=${code};http=observed]`);
  }
  let accessed = false;
  const hidden = Object.defineProperty({ code: "EHOSTUNREACH" }, "statusCode", { get() { accessed = true; return 200; } });
  assert.equal(nativeFailureDiagnostic(hidden).message, `${base} [transport=EHOSTUNREACH;http=unobserved]`);
  assert.equal(accessed, false);
  for (const code of ["EHOSTUNREACH secret", "secret-key", "ehostunreach"]) {
    assert.equal(nativeFailureDiagnostic({ code }).message, NATIVE_FAILURE_MESSAGES["provider-failure"]);
  }
  assert.equal(nativeFailureDiagnostic({ statusCode: 401, cause: { code: "EACCES" } }).message,
    NATIVE_FAILURE_MESSAGES["provider-authentication"]);
});

test("Retry-After accepts only bounded own 429 header values", () => {
  const diagnostic = (statusCode: number, value: unknown) => nativeFailureDiagnostic({ statusCode,
    responseHeaders: { "retry-after": value }, message: "private provider response" });
  assert.deepEqual(diagnostic(429, "0").provider, { httpStatus: 429, retryAfterSeconds: 0 });
  assert.deepEqual(diagnostic(429, "86400").provider, { httpStatus: 429, retryAfterSeconds: 86400 });
  assert.deepEqual(diagnostic(429, "86401").provider, { httpStatus: 429 });
  assert.deepEqual(diagnostic(500, "120").provider, { httpStatus: 500 });
  for (const value of ["1.5", "-1", "1 private", "x".repeat(65), 120,
    "Sun, 30 Feb 2025 12:00:00 GMT", "Sunday, 06-Nov-94 08:49:37 GMT"]) {
    assert.deepEqual(diagnostic(429, value).provider, { httpStatus: 429 });
  }
  let accessed = false;
  const headers = Object.defineProperty({}, "retry-after", { get() { accessed = true; return "120"; } });
  assert.deepEqual(nativeFailureDiagnostic({ statusCode: 429, responseHeaders: headers }).provider, { httpStatus: 429 });
  assert.equal(accessed, false);
});


test("74W cold failure details classify body shape and transport without copying values", () => {
  for (const [body, expected] of [["", "empty"], ["{\"error\":\"PRIVATE_BODY\"}", "json"], ["<html>PRIVATE_BODY</html>", "html"], ["PRIVATE_BODY", "text"]]) {
    const diagnostic = nativeFailureDiagnostic({ statusCode: 503, responseBody: body });
    assert.equal(diagnostic.provider?.errorBodyType, expected);
    assert.equal(JSON.stringify(diagnostic).includes("PRIVATE_BODY"), false);
  }
  for (const transportCode of ["ECONNREFUSED", "ETIMEDOUT", "UND_ERR_CONNECT_TIMEOUT"]) {
    const diagnostic = nativeFailureDiagnostic({ cause: { code: transportCode, message: "PRIVATE_BODY" } });
    assert.equal(diagnostic.provider?.transportCode, transportCode);
  }
});
