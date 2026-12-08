import { expect } from "@playwright/test";
import path from "node:path";
import { test } from "./local-network-fixture";

const local = "a".repeat(64);
const remote = "b".repeat(64);
const notice = "Code, terminal and Git are in the Fusion Mac app.";
const servers = [
  { id: local, kind: "local", label: "This server", archived: false, memoryCount: 0 },
  { id: remote, kind: "ssh", label: "Studio server", archived: false, memoryCount: 0 },
];
const threads = [
  { id: "layout-studio", title: "Orchard planning", updatedAt: 3, serverId: remote, serverLabel: "Studio server" },
  { id: "layout-local", title: "Release checklist", updatedAt: 2, serverId: local, serverLabel: "This server" },
  { id: "layout-unassigned", title: "Notes for later", updatedAt: 1, serverId: null, serverLabel: null },
];

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

for (const size of [{ width: 1440, height: 900 }, { width: 390, height: 844 }]) {
  for (const colorScheme of ["dark", "light"] as const) {
    const label = size.width + "-" + colorScheme;
    test.describe(label, () => {
      test.use({ viewport: size, colorScheme });

      test("matches the companion spacing contract", async ({ page }) => {
        test.setTimeout(60_000);
        let selection = "all";
        await page.route("**/api/connected-servers**", (route) => {
          if (route.request().method() === "POST") selection = route.request().postDataJSON().id;
          return route.fulfill({ json: { servers, selection } });
        });
        await page.route("**/api/chat?**", (route) => {
          const query = new URL(route.request().url()).searchParams;
          if (query.get("list") === "threads") return route.fulfill({ json: { threads } });
          const thread = threads.find(({ id }) => id === query.get("threadId"));
          return route.fulfill({ json: query.has("server") ? { thread } : thread ? [
            { id: "layout-example", role: "user", parts: [{ type: "text", text: "Review the orchard plan." }] },
          ] : [] });
        });

        await page.goto("/");
        const shell = page.locator(".fusion-shell");
        await expect(shell).toHaveAttribute("data-hydrated", "true");
        const toggle = page.getByRole("button", { name: "Toggle navigation" });
        const sidebar = page.locator(".app-sidebar");
        const picker = sidebar.getByRole("button", { name: "Server: All servers" });
        const mobile = size.width === 390;
        const openDrawer = async () => {
          if (mobile && !(await picker.isVisible())) await toggle.click();
          await expect(picker).toBeVisible();
        };
        if (!mobile) await openDrawer();
        else await expect(sidebar).toBeHidden();

        const directory = process.env.FUSION_SPACE1_SCREENSHOTS;
        const stage = process.env.FUSION_SPACE1_STAGE;
        const capture = async (view: string) => {
          if (!directory || !stage) return;
          await page.screenshot({ path: path.join(directory, [stage, label, view].join("-") + ".png"), animations: "disabled" });
        };

        const composer = page.locator(".composer");
        await expect(composer.getByRole("textbox", { name: "Message Fusion" })).toBeVisible();
        await expect(page.locator(".empty-chat")).toBeVisible();
        await capture("empty");
        const info = composer.getByRole("button", { name: "Inspect prompt context contributions" });
        const meter = composer.getByRole("meter", { name: "Context used" });
        const atRest = await info.evaluate((button) => {
          const style = getComputedStyle(button);
          return { border: style.borderBottomWidth, decoration: style.textDecorationLine, outline: style.outlineStyle, shadow: style.boxShadow };
        });
        expect.soft(atRest).toEqual({ border: "0px", decoration: "none", outline: "none", shadow: "none" });
        expect.soft(await meter.evaluate((element) => {
          const style = getComputedStyle(element);
          return style.clip === "rect(0px, 0px, 0px, 0px)" || style.clipPath === "inset(50%)";
        }), "The context meter should be available to assistive tech without drawing an underline").toBe(true);
        await info.press("Tab");
        await page.keyboard.press("Shift+Tab");
        await expect(info).toBeFocused();
        await expect(info).toHaveCSS("outline-style", "solid");
        await info.evaluate((button) => button.blur());
        await openDrawer();

        const geometry = await page.evaluate(() => {
          const find = (selector: string) => document.querySelector(selector);
          const rect = (selector: string) => find(selector)?.getBoundingClientRect();
          const css = (selector: string) => {
            const el = find(selector);
            return el ? getComputedStyle(el) : undefined;
          };
          const left = rect(".app-sidebar")!.left;
          const edges = [
            ".sidebar-logo svg", ".workspace-server-picker button > svg",
            ".primary-nav [data-action=new-chat] > svg", ".session-vault-heading > span",
            ".session-open strong",
          ].map((selector) => {
            const x = rect(selector)?.left;
            return x === undefined ? null : Math.round((x - left) * 10) / 10;
          });
          const row = rect(".session-record");
          const label = rect(".session-vault-heading");
          const logoRow = rect(".app-sidebar-top");
          const rail = rect(".workspace-icon-rail");
          const firstRailButton = rect(".workspace-icon-rail button");
          const railIcon = rect(".workspace-icon-rail button svg");
          const settings = rect(".workspace-rail-settings");
          const title = rect(".session-open strong");
          const server = rect(".session-server-label");
          return {
            edges, topBarCount: document.querySelectorAll(".window-bar").length,
            topBarHeight: rect(".window-bar")?.height,
            secondStrip: Boolean(find(".chat-topline")),
            filterHeight: rect(".workspace-server-picker button")?.height,
            filterBorder: css(".workspace-server-picker button")?.borderTopWidth,
            rowHeight: row?.height,
            logoHeight: logoRow?.height,
            headingAbove: label && label.top - rect(".primary-nav")!.bottom,
            headingBelow: label && row && row.top - label.bottom,
            railButtonSize: firstRailButton?.width,
            railIconSize: railIcon?.width,
            railCentered: logoRow && firstRailButton && Math.abs(logoRow.top + logoRow.height / 2 - firstRailButton.top - firstRailButton.height / 2) <= 1,
            railBottomPadding: rail && settings && rail.bottom - settings.bottom,
            rowGap: document.querySelectorAll(".session-record")[1]?.getBoundingClientRect().top - (row?.bottom ?? 0),
            titleAndServerSameLine: Boolean(title && server && Math.abs((title.top + title.bottom) - (server.top + server.bottom)) <= 2 && server.left >= title.right),
            sidebarNotice: Boolean(find(".app-sidebar .companion-workspace-notice")),
            documentFits: document.documentElement.scrollWidth === window.innerWidth,
          };
        });
        expect.soft(geometry).toMatchObject({
          topBarCount: 1, topBarHeight: 44, secondStrip: false,
          filterHeight: mobile ? 44 : 32, filterBorder: "0px", rowHeight: mobile ? 44 : 36, rowGap: 2,
          logoHeight: 44, headingAbove: 24, headingBelow: 8, railButtonSize: mobile ? 44 : 36, railIconSize: 18,
          titleAndServerSameLine: true, sidebarNotice: false, documentFits: true,
        });
        if (!mobile) expect.soft(geometry).toMatchObject({ railCentered: true, railBottomPadding: 12 });
        for (const edge of geometry.edges) {
          expect.soft(edge).not.toBeNull();
          if (edge !== null) expect.soft(Math.abs(edge - 18)).toBeLessThanOrEqual(1);
        }

        const serverLabelEdges = await sidebar.locator(".session-server-label").evaluateAll((labels) =>
          labels.map((label) => {
            const text = document.createRange();
            text.selectNodeContents(label);
            const rowRight = label.closest(".session-record")!.getBoundingClientRect().right;
            return { right: text.getBoundingClientRect().right, rowRight };
          })
        );
        expect(serverLabelEdges).toHaveLength(3);
        const rightEdges = serverLabelEdges.map(({ right }) => right);
        expect.soft(Math.max(...rightEdges) - Math.min(...rightEdges), "Server names should share one trailing edge").toBeLessThanOrEqual(1);
        for (const { right, rowRight } of serverLabelEdges) {
          expect.soft(Math.abs(rowRight - right - 10), "Server text should end at the row's trailing inset").toBeLessThanOrEqual(1);
        }

        const sample = sidebar.getByRole("button", { name: "Orchard planning Studio server" });
        await expect(sample).toBeVisible();
        if (!mobile) {
          const row = sample.locator("..");
          await sample.hover();
          await expect.soft(row.locator(".session-server-label")).toHaveCSS("opacity", "0");
          await expect.soft(row.locator(".session-actions")).toHaveCSS("opacity", "1");
        }
        await sample.click();
        await expect(page.getByText("Review the orchard plan.", { exact: true })).toBeVisible();
        await openDrawer();
        if (!mobile) await page.mouse.move(size.width - 4, 100);
        await capture("all-servers-chat");
        await picker.click();
        await sidebar.getByRole("menuitemradio", { name: "Studio server" }).click();
        await expect(sidebar.getByRole("button", { name: "Orchard planning", exact: true })).toBeVisible();
        await expect(sidebar.locator(".session-server-label")).toHaveCount(0);
        if (mobile) await sidebar.getByRole("button", { name: "Close navigation" }).click();
        await expect.soft(composer.getByRole("button", { name: "Chat server: Studio server" })).toBeVisible();
        const approval = composer.getByRole("button", { name: /Agent access:/ });
        const chatServer = composer.getByRole("button", { name: "Chat server: Studio server" });
        if (await chatServer.count()) {
          const fits = await composer.locator(".composer-footer").evaluate((footer) =>
            footer.scrollWidth <= footer.clientWidth && document.documentElement.scrollWidth === window.innerWidth
          );
          expect.soft(fits).toBe(true);
          const approvalBox = (await approval.boundingBox())!;
          const serverBox = (await chatServer.boundingBox())!;
          expect.soft(serverBox.y > approvalBox.y || (serverBox.y === approvalBox.y && serverBox.x > approvalBox.x)).toBe(true);
          expect.soft(serverBox.x + serverBox.width).toBeLessThanOrEqual(size.width);
        }

        const single = sidebar.getByRole("button", { name: "Server: Studio server" });
        if (mobile) await toggle.click();
        await single.click();
        await sidebar.getByRole("menuitemradio", { name: "All servers" }).click();
        await sidebar.getByRole("button", { name: "New chat", exact: true }).click();
        if (mobile && await picker.isVisible()) await sidebar.getByRole("button", { name: "Close navigation" }).click();
        await expect.soft(page.getByRole("heading", { name: "What would you like to work on?" })).toBeVisible();
        await expect.soft(page.getByText("Ask a question. " + notice, { exact: true })).toBeVisible();
        const defaultChip = composer.locator('[aria-label="Chat server: This server"]');
        await expect.soft(defaultChip).toBeVisible();
        await expect.soft(defaultChip).toHaveAttribute("title", "New chats from All servers use This server.");
      });
    });
  }
}
