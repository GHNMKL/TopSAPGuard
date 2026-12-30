new Promise(function (resolve) {
  // Ask the client's own IPC channel whether it still answers.
  // When TopsecVpnSvc wedges, every ipcRenderer.send() stops getting a reply,
  // which is exactly the state where clicking "login" can never work.
  try {
    var ipc = require('electron').ipcRenderer;
    var done = false;
    var t = setTimeout(function () { if (!done) { done = true; resolve('timeout'); } }, 5000);
    ipc.once('asynchronous-reply', function () { if (done) { return; } done = true; clearTimeout(t); resolve('ok'); });
    ipc.send('asynchronous-message', '{"method":"query_status"}');
  } catch (e) { resolve('err:' + e.message); }
})
