export async function extensionWorker(browser, extensionId) {
  const url = `chrome-extension://${extensionId}/src/background.js`;
  const matches = target => target.type() === "service_worker" && target.url() === url;
  const existing = browser.targets().find(matches);
  if (existing) return existing.worker();

  // Chrome may defer an installed MV3 worker until the first extension event.
  const page = await browser.newPage();
  try {
    await page.goto(`chrome-extension://${extensionId}/src/popup.html`);
    await page.evaluate(() => chrome.runtime.sendMessage({ type: "WINSHOT_TEST_WAKE" }).catch(() => {}));
    return await (await browser.waitForTarget(matches, { timeout: 15_000 })).worker();
  } finally {
    await page.close();
  }
}
