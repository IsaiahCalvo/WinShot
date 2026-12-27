chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (message.type === "WINSHOT_READ_DISPLAY_SCALE") respond(window.devicePixelRatio);
});
