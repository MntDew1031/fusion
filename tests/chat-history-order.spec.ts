import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

test("streamed turns retain order and reasoning through reload and edit", async ({ page }) => {
  test.skip(process.env.FUSION_TEST_STREAM_CHAT !== "1", "Requires the guarded streaming fixture.");
  await page.goto("/");
  const draft = page.getByRole("textbox", { name: "Message Fusion" });
  const rows = page.locator(".message-list .message-row");
  const ask = "What is the fixture answer?";
  const nextChat = () => page.waitForResponse((response) =>
    response.request().method() === "POST" && new URL(response.url()).pathname === "/api/chat",
  );
  await draft.fill(ask);
  const firstTurn = nextChat();
  await page.getByRole("button", { name: "Send message" }).click();
  const reply = page.locator(".message-list .message-row.assistant").last();
  await expect(reply).toContainText("The fixture reply.");
  await expect(reply.getByText("Model reasoning")).toBeVisible();
  expect((await firstTurn).ok()).toBe(true);
  await (await firstTurn).finished();
  await expect(page.getByRole("button", { name: "Send message" })).toBeVisible();
  await page.reload();
  await expect(rows).toHaveCount(2);
  await expect(rows.nth(0)).toContainText(ask);
  await expect(rows.nth(1)).toContainText("The fixture reply.");
  await rows.nth(1).getByText("Model reasoning").click();
  await expect(rows.nth(1)).toContainText("Fixture reasoning for the saved reply.");

  await page.getByRole("button", { name: "Edit message and continue in a branch" }).click();
  await page.getByRole("textbox", { name: "Edit prompt" }).fill("Edited fixture prompt.");
  const editedTurn = nextChat();
  await page.getByRole("button", { name: "Send as branch" }).click();
  expect((await editedTurn).ok()).toBe(true);
  await (await editedTurn).finished();
  await expect(reply).toContainText("The fixture reply.");
  await expect(page.getByRole("button", { name: "Send message" })).toBeVisible();
  await page.reload();
  await expect(rows).toHaveCount(2);
  await expect(rows.nth(0)).toContainText("Edited fixture prompt.");
  await expect(rows.nth(1).getByText("Model reasoning")).toBeVisible();
});
