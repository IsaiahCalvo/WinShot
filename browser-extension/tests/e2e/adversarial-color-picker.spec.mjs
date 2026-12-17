import { test, expect } from "@playwright/test";
import puppeteer from "puppeteer";
import { fileURLToPath } from "node:url";

const extensionPath = process.env.WINSHOT_TEST_EXTENSION_PATH ??
  fileURLToPath(new URL("../../dist/winshot-capture", import.meta.url));

test("color picker opens separately, copies hex, and handles cancel and clipboard failure", async () => {
  const browser = await puppeteer.launch({ headless: true, enableExtensions: true });
  try {
    const id = await browser.installExtension(extensionPath);
    const popup = await browser.newPage();
    await popup.goto(`chrome-extension://${id}/src/popup.html`);
    await popup.waitForSelector("main:not([inert]) #pick-color");
    const colorTarget = browser.waitForTarget(target => target.url().endsWith("/src/color.html"));
    await popup.click("#pick-color");
    const picker = await (await colorTarget).page();
    await picker.waitForSelector("#eyedropper");
    expect(await picker.evaluate(() => typeof EyeDropper)).toBe("function");

    // The headless browser cannot click the native screen magnifier. Substitute its result
    // and clipboard write at the browser API boundary while running the packaged UI.
    await picker.evaluate(() => {
      window.testColor = { cancel: false, rejectCopy: false, copied: null };
      window.EyeDropper = class {
        async open() {
          if (window.testColor.cancel) throw new DOMException("Cancelled", "AbortError");
          return { sRGBHex: "#123abc" };
        }
      };
      navigator.clipboard.writeText = async value => {
        if (window.testColor.rejectCopy) throw new DOMException("Denied", "NotAllowedError");
        window.testColor.copied = value;
      };
    });
    await picker.click("#eyedropper");
    await picker.waitForFunction(() => document.querySelector("#status").textContent === "Copied #123ABC");
    expect(await picker.evaluate(() => window.testColor.copied)).toBe("#123ABC");

    await picker.evaluate(() => { window.testColor.cancel = true; });
    await picker.click("#eyedropper");
    await picker.waitForFunction(() => document.querySelector("#status").textContent === "Color pick cancelled.");
    expect(await picker.$eval("#hex", input => input.value)).toBe("#123ABC");

    await picker.evaluate(() => { window.testColor.rejectCopy = true; });
    await picker.click("#copy-hex");
    await picker.waitForFunction(() => document.querySelector("#hex").selectionEnd === 7);
    expect(await picker.$eval("#status", status => status.textContent)).toContain("keyboard shortcut");
  } finally {
    await browser.close();
  }
});
