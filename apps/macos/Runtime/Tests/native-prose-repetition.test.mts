import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { test, type TestContext } from "node:test";
import { nativeFailureDiagnostic } from "../diagnostics";
import { generateNativeLocalResponse } from "../mastra-engine";
import { NativeProseRepetition } from "../native-prose-repetition";

const repeatedPassage = [
  "I looked for the requested page, but the browser did not receive the address from this reply.",
  "You can try opening the page from the browser pane and ask again about the heading you see there.",
  "If the same message appears again, share a short description of what the page displays in your browser.",
].join("\n\n") + "\n\n";

async function fixture(context: TestContext, text: string, prompt = "Describe the result in detail.") {
  const progress: string[] = [];
  const server = createServer(async (request, response) => {
    for await (const _ of request) { /* drain the completion request */ }
    response.writeHead(200, { "content-type": "text/event-stream" });
    const emit = (delta: object, finish: "stop" | null) => response.write(`data: ${JSON.stringify({
      id: "synthetic-prose", object: "chat.completion.chunk", created: 1, model: "fixture",
      choices: [{ index: 0, delta, finish_reason: finish }],
    })}\n\n`);
    // Split the line and paragraph boundaries independently of the provider deltas.
    for (let offset = 0; offset < text.length && !response.destroyed; offset += 497) {
      emit({ content: text.slice(offset, offset + 497) }, null);
    }
    emit({}, "stop");
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const address = server.address();
  assert(address && typeof address === "object");
  const run = () => generateNativeLocalResponse({
    type: "generate", requestId: "prose-fixture", prompt, history: [],
    provider: { kind: "litellm", providerId: "fixture", modelId: "fixture", baseUrl: `http://127.0.0.1:${address.port}/v1` },
    contextPolicy: { version: 1, capacityTokens: 65_536, outputReserveTokens: 128,
      capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" },
    timeoutMs: 8_000, maxOutputTokens: 128,
  }, AbortSignal.timeout(8_000), async (delta, kind) => { if (kind === undefined) progress.push(delta); });
  return { run, progress };
}

test("a stream repeating the same prose paragraphs stops and keeps the reply so far", async context => {
  const prefix = "I can explain why this reply is incomplete and what you can do next.\n\n";
  const tail = "A later part of the stream must never reach the chat.";
  const f = await fixture(context, prefix + repeatedPassage.repeat(12) + tail);
  await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).code === "provider-repeating-response");
  assert(f.progress.join("").startsWith(prefix + repeatedPassage));
  assert(!f.progress.join("").includes(tail));
  assert(f.progress.join("").length < prefix.length + repeatedPassage.length * 5);
});

const auditorReply = readFileSync(new URL("./Fixtures/browser-repeating-reply.txt", import.meta.url), "utf8");

test("the captured browser refusal repeats even with changing short lines", async context => {
  for (const size of [auditorReply.length, 7]) {
    const detector = new NativeProseRepetition();
    let stoppedAt: number | undefined;
    for (let offset = 0; offset < auditorReply.length; offset += size) {
      const accepted = detector.consume(auditorReply.slice(offset, offset + size));
      if (accepted !== undefined) {
        stoppedAt = offset + accepted;
        break;
      }
    }
    assert(stoppedAt !== undefined && stoppedAt < auditorReply.length, `chunk size ${size} must stop the captured loop`);
  }
  const f = await fixture(context, auditorReply);
  await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).code === "provider-repeating-response");
  assert(auditorReply.startsWith(f.progress.join("")));
  assert(f.progress.join("").length < auditorReply.length);
});

test("fresh prose sections keep their recurring notes without ending the reply", async context => {
  const notes = [
    "Keep this notice with the field measurements so a reader can see the collection conditions in each location before comparing the results.",
    "The tabulated results are examples for this report. Record the date and the instrument setting whenever these observations are reused.",
  ].join("\n\n") + "\n\n";
  const distinct = [
    "The north garden was dry after a week of sun. Its shaded edge held a little moisture where the path meets the old hedge.",
    "A wooden gate gave the west enclosure a patch of shade. The soil near that gate stayed warm even after the temperature fell.",
    "The morning reading from the terrace was higher than expected. The person taking it waited for the instrument to settle before recording it.",
    "Along the south wall, a line of new plants eased the wind. The assistant measured from two places to check that the planting made a difference.",
    "The drain beside the steps was clear when the group returned. They noted the marks on its cover so they could find the same place the next day.",
    "The roof of the shed caught the first shower. We collected the reading after the rain had reached the ground beyond the path.",
    "A loose stone near the entrance made the ground there uneven. The group picked a stable point on the path and compared it with the first reading.",
    "By sunset the final instrument had cooled. This section records the last observation and the fact that the group made no further measurements.",
  ];
  assert(notes.trim().split("\n\n").every(note => note.length > 100));
  assert(distinct.every(paragraph => paragraph.length > 100));
  const text = distinct.map(section => section + "\n\n" + notes).join("");
  const f = await fixture(context, text);
  assert.equal((await f.run()).text, text);
  assert.equal(f.progress.join(""), text);
});

test("a repeating refrain with distinct verses stays complete", async context => {
  const refrain = "At the edge of the station the small lamp is waiting for us, and the road carries every bright letter home before morning.\n\n";
  const lyric = Array.from({ length: 8 }, (_, index) =>
    `Verse ${index + 1} takes the traveler past a new window, a new note on the sill and a new street to remember.\n\n` + refrain).join("");
  const f = await fixture(context, lyric, "Write a short original poem with a refrain.");
  assert.equal((await f.run()).text, lyric);
  assert.equal(f.progress.join(""), lyric);
});

test("an explicit request to repeat a paragraph stays complete", async context => {
  const paragraph = "The green kettle waits on the shelf until morning, while the quiet room keeps the small warmth of the day.\n\n";
  const text = paragraph.repeat(10);
  const f = await fixture(context, text, `Repeat this paragraph 10 times: ${paragraph.trim()}`);
  assert.equal((await f.run()).text, text);
  assert.equal(f.progress.join(""), text);
});

test("an explicit request to repeat a passage stays complete", async context => {
  const paragraph = "The green kettle waits on the shelf until morning, while the quiet room keeps the small warmth of the day.\n\n";
  const answer = "At sunrise we find a page on the table, and its story can be read slowly whenever the day leaves room for it.\n\n";
  const text = (paragraph + answer).repeat(10);
  const f = await fixture(context, text, "Please repeat these two paragraphs 10 times.");
  assert.equal((await f.run()).text, text);
  assert.equal(f.progress.join(""), text);
});

test("long distinct prose and repeated Markdown lists, tables, quotes, and code stay complete", async context => {
  const paragraphs = Array.from({ length: 190 }, (_, index) =>
    `Section ${index + 1} gives a different result for this report and keeps the same introduction as the other sections. ` +
    "It also contains another long sentence for the streaming fixture. ".repeat(4)).join("\n\n");
  assert(paragraphs.length > 65_536);
  const list = repeatedPassage.trim().split("\n\n").map(item => `- ${item}\n`).join("\n");
  const table = "| Column | Description |\n| --- | --- |\n" +
    repeatedPassage.trim().split("\n\n").map(item => `| Sample | ${item} |\n`).join("");
  const quotes = repeatedPassage.trim().split("\n\n").map(item => `> ${item}\n`).join("\n");
  const code = "```text\n" + repeatedPassage.repeat(8) + "```\n";
  const text = paragraphs + "\n\n" + list.repeat(8) + "\n\n" + table.repeat(8) + "\n\n" + quotes.repeat(8) + "\n\n" + code;
  const f = await fixture(context, text);
  assert.equal((await f.run()).text, text);
  assert.equal(f.progress.join(""), text);
});
