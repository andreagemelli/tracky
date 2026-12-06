// Relays reply events from content scripts to the Tracky app (native messaging host "local.tracky").
const send = (msg) => chrome.runtime.sendNativeMessage("local.tracky", msg).catch((e) => console.warn("[tracky] app not reachable:", e.message));

send({ ping: true });   // check in each time Chrome starts this worker, so Tracky shows browser tracking as on
// At most 30 replies a minute reach the app: a page script that floods events can't flood the Mac with host processes.
let sent = [];
chrome.runtime.onMessage.addListener((msg) => {
  const now = Date.now();
  sent = sent.filter((t) => now - t < 60_000);
  if (sent.length >= 30) return;
  sent.push(now);
  send(msg);
});
