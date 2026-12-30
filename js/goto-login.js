(function () {
  var u = location.href;
  var i = u.indexOf('/vone/portal/');
  if (i >= 0) { location.href = u.substring(0, i) + '/index.html'; return 'goto-login'; }
  if (u.indexOf('/index.html') >= 0) { return 'already-login'; }
  return 'skip:' + u.slice(-40);
})()
