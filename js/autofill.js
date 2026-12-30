(function () {
    __FORM_CHECK__
    if (inspectForm() !== 'empty' || userActive()) return 'skip';
    var popup = document.getElementById('msg_show');
    if (popup && popup.classList.contains('in')) return 'skip';
    var now = Date.now();
    var count = document.__topSapGuardReloads || 0;
    if (now - document.__topSapGuardLastReload < 60000) return 'wait';
    if (count >= 3) {
        if (document.__topSapGuardReported) return 'skip';
        document.__topSapGuardReported = true;
        return 'exhausted';
    }
    document.__topSapGuardReloads = ++count;
    document.__topSapGuardLastReload = now;
    document.__topSapGuardReported = false;
    if (typeof login === 'undefined' || !login || typeof login.clientSystemConfig !== 'function') return 'no-api:' + count;
    try {
        login.clientSystemConfig();
        return 'requested:' + count;
    } catch (error) {
        return 'unavailable:' + count;
    }
})()
