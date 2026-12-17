const openPicker = document.querySelector("#eyedropper");
const result = document.querySelector("#color-result");
const hex = document.querySelector("#hex");
const swatch = document.querySelector("#swatch");
const copyButton = document.querySelector("#copy-hex");
const status = document.querySelector("#status");

async function copyHex() {
  try {
    await navigator.clipboard.writeText(hex.value);
    status.textContent = `Copied ${hex.value}`;
  } catch {
    hex.select();
    status.textContent = "Use your keyboard shortcut to copy the selected hex value.";
  }
}

if (typeof EyeDropper !== "function") {
  openPicker.disabled = true;
  status.textContent = "This browser does not support a screen eyedropper.";
}

openPicker.addEventListener("click", async () => {
  openPicker.disabled = true;
  try {
    const selection = await new EyeDropper().open();
    hex.value = selection.sRGBHex.toUpperCase();
    swatch.style.backgroundColor = hex.value;
    result.hidden = false;
    await copyHex();
  } catch (error) {
    status.textContent = error.name === "AbortError" ? "Color pick cancelled." : "Could not open the eyedropper.";
  } finally {
    openPicker.disabled = false;
  }
});

copyButton.addEventListener("click", copyHex);
