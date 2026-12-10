<?php
// Tailscale manager for WD MyCloud. The web server only writes request files into
// /tmp; the root-owned daemon.sh validates them again and does the actual work.

$app_path   = realpath(__DIR__ . '/..');
// Login data lives outside the app folder so it survives app updates (see lib.sh).
$data_dir   = dirname($app_path) . '/.Tailscale_data';
if (!is_dir($data_dir) && is_dir($app_path . '/tailscale_lib')) $data_dir = $app_path . '/tailscale_lib';
$app_repo   = 'h4ckua11/WDMyCloud-Tailscale';
$cmd_file   = '/tmp/tailscale_cmd';
$cfg_new    = '/tmp/tailscale_config_new';
$log_file   = $data_dir . '/tailscale.log';
$state_file = $data_dir . '/ts_state';
$status_pub = $data_dir . '/status.json';
$config     = $data_dir . '/config.conf';
$busy_file  = $data_dir . '/busy';
$app_update_file = $data_dir . '/app_update';
$app_checked_file = $data_dir . '/app_update_checked';

const RE_SERVER  = '#^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$#';
const RE_AUTHKEY = '#^[A-Za-z0-9_.-]{8,200}$#';
const RE_HOST    = '#^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$#';
const RE_ROUTES  = '#^[0-9A-Fa-f:./]+(,[0-9A-Fa-f:./]+)*$#';

// Array lookup with default (PHP 5 compatible: no null-coalescing operator).
function g($arr, $key, $default = '') {
    return (is_array($arr) && isset($arr[$key])) ? $arr[$key] : $default;
}

function read_config($file) {
    $out = [];
    if (is_readable($file)) {
        foreach (file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
            $p = strpos($line, '=');
            if ($p !== false) $out[substr($line, 0, $p)] = substr($line, $p + 1);
        }
    }
    return $out;
}

function json_out($data, $code = 200) {
    http_response_code($code);
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    echo json_encode($data);
    exit;
}

// Browsers cannot add custom headers cross-site without a CORS preflight, so this
// blocks other web pages from driving the NAS through the user's browser.
function require_xhr() {
    if (g($_SERVER, 'HTTP_X_REQUESTED_WITH') !== 'tailscale-ui') {
        json_out(['ok' => false, 'error' => 'Forbidden'], 403);
    }
}

// --- API: status -----------------------------------------------------------
if (isset($_GET['api'])) {
    $pid = trim((string) shell_exec('pidof tailscaled 2>/dev/null'));
    $state = is_readable($state_file) ? trim(file_get_contents($state_file)) : '';
    $log = is_readable($log_file) ? (string) shell_exec('tail -n 150 ' . escapeshellarg($log_file)) : 'Waiting for logs...';

    $status = is_readable($status_pub) ? json_decode(file_get_contents($status_pub), true) : null;
    $self = g($status, 'Self', []);
    $health = g($status, 'Health', []);

    $busy = '';
    if (is_readable($busy_file)) {
        $parts = explode(' ', trim(file_get_contents($busy_file)), 2);
        // ignore a stale marker (daemon killed mid-operation)
        if (count($parts) === 2 && time() - (int) $parts[0] < 900) $busy = $parts[1];
    }

    $app_version = '';
    if (is_readable($app_path . '/apkg.xml') && preg_match('#<version>([^<]+)</version>#', file_get_contents($app_path . '/apkg.xml'), $m)) {
        $app_version = trim($m[1]);
    }
    $app_latest = is_readable($app_update_file) ? trim(file_get_contents($app_update_file)) : '';
    if (!preg_match('#^v?[0-9][0-9A-Za-z._-]{0,30}$#', $app_latest)) $app_latest = '';
    // Never trust a stored result blindly (it may be left over from an older install):
    // only announce a release that is really newer than what is installed now.
    if ($app_latest !== '' && ($app_version === '' || version_compare(ltrim($app_latest, 'vV'), $app_version, '<='))) $app_latest = '';
    $checked = is_readable($app_checked_file) ? (int) trim(file_get_contents($app_checked_file)) : 0;

    $cfg = read_config($config);
    json_out([
        'app_version' => $app_version,
        'app_latest'  => $app_latest,
        'app_url'     => $app_latest !== '' ? 'https://github.com/' . $app_repo . '/releases/tag/' . rawurlencode($app_latest) : '',
        'app_checked' => $checked,
        'running'  => $pid !== '',
        'pid'      => $pid,
        'state'    => $state,
        'busy'     => $busy,
        'arch'     => trim((string) shell_exec('uname -m')),
        'version'  => g($status, 'Version'),
        'hostname' => g($self, 'HostName'),
        'dns_name' => rtrim(g($self, 'DNSName'), '.'),
        'ips'      => g($status, 'TailscaleIPs', []),
        'tailnet'  => g(g($status, 'CurrentTailnet', []), 'Name'),
        'auth_url' => g($status, 'AuthURL'),
        'health'   => $health,
        'config'   => [
            'login_server'     => g($cfg, 'LOGIN_SERVER'),
            'hostname'         => g($cfg, 'HOSTNAME'),
            'advertise_routes' => g($cfg, 'ADVERTISE_ROUTES'),
            'exit_node'        => g($cfg, 'EXIT_NODE', '0') === '1',
            'accept_routes'    => g($cfg, 'ACCEPT_ROUTES', '0') === '1',
            'accept_dns'       => g($cfg, 'ACCEPT_DNS', '0') === '1',
        ],
        'log'      => $log,
    ]);
}

// --- API: commands ---------------------------------------------------------
if ($_SERVER['REQUEST_METHOD'] === 'POST' && isset($_POST['action'])) {
    require_xhr();
    $commands = ['start' => 'START', 'stop' => 'STOP', 'restart' => 'RESTART',
                 'update' => 'UPDATE', 'logout' => 'LOGOUT', 'apply' => 'APPLY', 'checkapp' => 'CHECKAPP'];
    $action = $_POST['action'];
    if (!isset($commands[$action])) json_out(['ok' => false, 'error' => 'Unknown action'], 400);

    if ($action === 'apply') {
        $server = trim(g($_POST, 'login_server'));
        $key    = trim(g($_POST, 'auth_key'));
        $host   = trim(g($_POST, 'hostname'));
        $routes = preg_replace('/\s+/', '', g($_POST, 'advertise_routes'));

        if ($server !== '' && !preg_match(RE_SERVER, $server)) json_out(['ok' => false, 'error' => 'Invalid login server URL (e.g. https://headscale.example.com).'], 400);
        if ($key !== ''    && !preg_match(RE_AUTHKEY, $key))   json_out(['ok' => false, 'error' => 'Invalid auth key.'], 400);
        if ($host !== ''   && !preg_match(RE_HOST, $host))     json_out(['ok' => false, 'error' => 'Invalid hostname (letters, digits and dashes only).'], 400);
        if ($routes !== '' && !preg_match(RE_ROUTES, $routes)) json_out(['ok' => false, 'error' => 'Invalid routes (comma separated CIDRs, e.g. 192.168.1.0/24).'], 400);

        $lines = [
            'LOGIN_SERVER=' . rtrim($server, '/'),
            'AUTH_KEY=' . $key,
            'HOSTNAME=' . $host,
            'ADVERTISE_ROUTES=' . $routes,
            'EXIT_NODE=' . (!empty($_POST['exit_node']) ? '1' : '0'),
            'ACCEPT_ROUTES=' . (!empty($_POST['accept_routes']) ? '1' : '0'),
            'ACCEPT_DNS=' . (!empty($_POST['accept_dns']) ? '1' : '0'),
        ];
        // The file may contain an auth key: create it private, then the daemon consumes and deletes it.
        $old = umask(0077);
        $ok = file_put_contents($cfg_new, implode("\n", $lines) . "\n", LOCK_EX) !== false;
        umask($old);
        if (!$ok) json_out(['ok' => false, 'error' => 'Could not write the settings request.'], 500);
    }

    if (file_put_contents($cmd_file, $commands[$action], LOCK_EX) === false) {
        json_out(['ok' => false, 'error' => 'Could not send the command to the service.'], 500);
    }
    json_out(['ok' => true]);
}
?>
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Tailscale</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
:root {
    --bg: #f3f4f6; --card: #fff; --text: #1f2937; --muted: #6b7280; --border: #e5e7eb;
    --input: #fff; --log-bg: #111827; --log-fg: #d1d5db;
    --green: #16a34a; --red: #dc2626; --amber: #d97706; --blue: #2563eb; --gray: #6b7280;
}
@media (prefers-color-scheme: dark) {
    :root { --bg: #0f172a; --card: #1e293b; --text: #e5e7eb; --muted: #9ca3af; --border: #334155; --input: #0f172a; --log-bg: #020617; }
}
* { box-sizing: border-box; }
body { margin: 0; padding: 16px; background: var(--bg); color: var(--text);
       font: 15px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
.wrap { max-width: 860px; margin: 0 auto; display: grid; gap: 16px; }
.card { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 20px; }
.card h3 { margin: 0 0 14px; font-size: 1rem; }
.head { display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap; }
.head h2 { margin: 0; font-size: 1.3rem; }
.badge { display: inline-flex; align-items: center; gap: 8px; padding: 5px 14px; border-radius: 999px;
         color: #fff; font-weight: 600; font-size: .8rem; text-transform: uppercase; letter-spacing: .4px; background: var(--gray); }
.badge::before { content: ""; width: 8px; height: 8px; border-radius: 50%; background: #fff; opacity: .85; }
.badge.ok { background: var(--green); } .badge.off { background: var(--red); } .badge.warn { background: var(--amber); }
.info { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 14px; margin-top: 16px; }
.info div span { display: block; font-size: .72rem; text-transform: uppercase; letter-spacing: .5px; color: var(--muted); }
.info div b { font-weight: 600; word-break: break-all; }
.banner { border-radius: 10px; padding: 12px 14px; margin-top: 16px; font-size: .92rem; border: 1px solid; }
.banner.login { background: rgba(37,99,235,.1); border-color: var(--blue); }
.banner.busy  { background: rgba(217,119,6,.12); border-color: var(--amber); }
.banner.appupdate { background: rgba(22,163,74,.1); border-color: var(--green); }
.banner.health{ background: rgba(217,119,6,.1); border-color: var(--amber); }
.banner a { color: var(--blue); font-weight: 600; word-break: break-all; }
.controls { display: grid; grid-template-columns: repeat(auto-fit, minmax(130px, 1fr)); gap: 10px; }
button { padding: 11px 14px; border: 0; border-radius: 8px; cursor: pointer; font: inherit; font-weight: 600; color: #fff; transition: opacity .15s; }
button:hover:not(:disabled) { opacity: .88; }
button:disabled { opacity: .4; cursor: not-allowed; }
.b-green { background: var(--green); } .b-red { background: var(--red); } .b-blue { background: var(--blue); }
.b-amber { background: var(--amber); } .b-gray { background: var(--gray); }
form { display: grid; gap: 14px; }
.grid2 { display: grid; grid-template-columns: repeat(auto-fit, minmax(240px, 1fr)); gap: 14px; }
label.f { display: grid; gap: 4px; align-content: start; font-size: .85rem; font-weight: 600; }
label.f small { font-weight: 400; color: var(--muted); }
input[type=text], input[type=url], input[type=password] { width: 100%; padding: 9px 11px; border-radius: 8px; border: 1px solid var(--border);
    background: var(--input); color: var(--text); font: inherit; }
input:focus { outline: 2px solid var(--blue); outline-offset: -1px; }
.checks { display: grid; gap: 8px; }
.checks label { display: flex; gap: 8px; align-items: flex-start; font-size: .9rem; }
.checks small { color: var(--muted); display: block; }
.logtools { display: flex; justify-content: space-between; align-items: center; margin-bottom: 10px; gap: 10px; flex-wrap: wrap; }
.logtools h3 { margin: 0; }
.logtools .right { display: flex; gap: 10px; align-items: center; font-size: .85rem; color: var(--muted); }
.logtools button { padding: 5px 10px; font-size: .8rem; }
pre#log { margin: 0; background: var(--log-bg); color: var(--log-fg); padding: 14px; border-radius: 8px; height: 360px; overflow: auto;
          white-space: pre-wrap; word-break: break-word; font: 12.5px/1.5 Menlo, Consolas, monospace; }
#toast { position: fixed; bottom: 18px; left: 50%; transform: translateX(-50%); background: #111827; color: #fff; padding: 10px 18px;
         border-radius: 8px; opacity: 0; pointer-events: none; transition: opacity .25s; max-width: 90vw; z-index: 9; }
#toast.show { opacity: 1; } #toast.err { background: var(--red); }
.foot { text-align: center; font-size: .8rem; color: var(--muted); }
.foot a { color: var(--blue); }
.hidden { display: none !important; }
</style>
</head>
<body>
<div class="wrap">

    <div class="card">
        <div class="head">
            <h2>Tailscale</h2>
            <span id="badge" class="badge">Checking...</span>
        </div>

        <div id="app-update" class="banner appupdate hidden">
            <b>App update available:</b> <span id="app-latest"></span> (installed: <span id="app-cur"></span>).
            <a id="app-link" href="#" target="_blank" rel="noopener noreferrer">View release</a><br>
            <small>Download the package for your model, then install it via <i>Apps &rarr; Install an app manually</i>. Your Tailscale login and settings are kept.</small>
        </div>
        <div id="busy" class="banner busy hidden"></div>
        <div id="login" class="banner login hidden">
            <b>Login required.</b> Open this link in a browser to add the NAS to your network:<br>
            <a id="login-link" href="#" target="_blank" rel="noopener noreferrer"></a>
        </div>
        <div id="health" class="banner health hidden"></div>

        <div class="info">
            <div><span>Device name</span><b id="i-host">-</b></div>
            <div><span>Tailscale IP</span><b id="i-ips">-</b></div>
            <div><span>Network</span><b id="i-net">-</b></div>
            <div><span>Server</span><b id="i-server">-</b></div>
            <div><span>Version</span><b id="i-ver">-</b></div>
            <div><span>CPU</span><b id="i-arch">-</b></div>
        </div>
    </div>

    <div class="card">
        <h3>Service</h3>
        <div class="controls">
            <button class="b-green" id="btn-start"   onclick="act('start')">Start</button>
            <button class="b-red"   id="btn-stop"    onclick="act('stop', 'Stop Tailscale? The NAS will leave your network until you start it again.')">Stop</button>
            <button class="b-blue"  id="btn-restart" onclick="act('restart')">Restart</button>
            <button class="b-amber" id="btn-update"  onclick="act('update')">Update Tailscale</button>
            <button class="b-gray"  id="btn-logout"  onclick="act('logout', 'Log out? You will need to sign in again to reconnect.')">Log out</button>
        </div>
    </div>

    <div class="card">
        <h3>Connection settings</h3>
        <form id="settings" onsubmit="return applySettings(event)" autocomplete="off">
            <div class="grid2">
                <label class="f">Login server
                    <input type="url" name="login_server" id="f-server" placeholder="https://headscale.example.com">
                    <small>Leave empty for the official Tailscale service. Enter your Headscale (or other control server) URL to use it instead.</small>
                </label>
                <label class="f">Auth key (optional)
                    <input type="password" name="auth_key" id="f-key" placeholder="tskey-auth-... / Headscale pre-auth key">
                    <small>Signs in without a browser. Used once and not stored.</small>
                </label>
                <label class="f">Device name (optional)
                    <input type="text" name="hostname" id="f-host" placeholder="my-nas">
                </label>
                <label class="f">Share these networks (optional)
                    <input type="text" name="advertise_routes" id="f-routes" placeholder="192.168.1.0/24">
                    <small>Subnet routes, comma separated. Must be approved on the server.</small>
                </label>
            </div>
            <div class="checks">
                <label><input type="checkbox" name="exit_node" id="f-exit"><span>Offer this NAS as an exit node<small>Other devices can route their internet traffic through it.</small></span></label>
                <label><input type="checkbox" name="accept_routes" id="f-accroutes"><span>Accept routes from other devices<small>Reach other subnets advertised in your network.</small></span></label>
                <label><input type="checkbox" name="accept_dns" id="f-dns"><span>Use Tailscale DNS (MagicDNS)<small>May replace the NAS's DNS settings. Leave off unless you need it.</small></span></label>
            </div>
            <div><button type="submit" class="b-blue" id="btn-apply">Save &amp; connect</button></div>
        </form>
    </div>

    <div class="card">
        <div class="logtools">
            <h3>Log</h3>
            <div class="right">
                <label><input type="checkbox" id="autoscroll" checked> Auto-scroll</label>
                <button class="b-gray" onclick="copyLog()">Copy</button>
            </div>
        </div>
        <pre id="log">Loading logs...</pre>
    </div>
</div>
<div class="wrap" style="margin-top:12px"><div class="foot">
    App version <span id="foot-ver">-</span> &middot;
    <a href="https://github.com/h4ckua11/WDMyCloud-Tailscale" target="_blank" rel="noopener noreferrer">GitHub</a> &middot;
    <a href="#" onclick="act('checkapp'); return false;">Check for app updates</a>
    <span id="foot-checked"></span>
</div></div>
<div id="toast"></div>

<script>
const $ = id => document.getElementById(id);
let settingsLoaded = false;
let lastData = null;
let pendingUntil = 0;

function toast(msg, err) {
    const t = $('toast');
    t.textContent = msg;
    t.className = 'show' + (err ? ' err' : '');
    clearTimeout(toast.t);
    toast.t = setTimeout(() => t.className = '', 3500);
}

function post(fields) {
    const fd = new FormData();
    for (const k in fields) fd.append(k, fields[k]);
    return fetch('index.php', { method: 'POST', body: fd, headers: { 'X-Requested-With': 'tailscale-ui' } })
        .then(r => r.json().catch(() => ({ ok: false, error: 'Unexpected response' })));
}

function act(action, confirmText) {
    if (confirmText && !confirm(confirmText)) return;
    pendingUntil = Date.now() + 3000;          // keep buttons disabled until the daemon reports "busy"
    render(lastData);
    post({ action }).then(r => {
        if (!r.ok) { pendingUntil = 0; toast(r.error || 'Failed', true); }
        else toast('Command sent');
        setTimeout(refresh, 800);
    }).catch(() => { pendingUntil = 0; toast('Cannot reach the NAS', true); });
}

function applySettings(ev) {
    ev.preventDefault();
    const f = $('settings');
    const fields = { action: 'apply' };
    for (const el of f.elements) {
        if (!el.name) continue;
        fields[el.name] = el.type === 'checkbox' ? (el.checked ? '1' : '') : el.value;
    }
    pendingUntil = Date.now() + 3000;
    render(lastData);
    post(fields).then(r => {
        if (!r.ok) { pendingUntil = 0; toast(r.error || 'Failed', true); render(lastData); return; }
        $('f-key').value = '';
        toast('Settings sent - reconnecting');
        setTimeout(refresh, 800);
    }).catch(() => { pendingUntil = 0; toast('Cannot reach the NAS', true); });
    return false;
}

function copyLog() {
    const text = $('log').textContent;
    (navigator.clipboard ? navigator.clipboard.writeText(text) : Promise.reject())
        .then(() => toast('Log copied'))
        .catch(() => { const r = document.createRange(); r.selectNodeContents($('log')); getSelection().removeAllRanges(); getSelection().addRange(r); toast('Press Ctrl+C to copy'); });
}

const LABELS = { Running: 'Connected', Starting: 'Connecting...', NeedsLogin: 'Login required',
                 NeedsMachineAuth: 'Awaiting approval', Stopped: 'Idle', NoState: 'Starting...' };

function render(d) {
    if (!d) return;
    const busy = !!d.busy || Date.now() < pendingUntil;
    const b = $('badge');
    if (!d.running) { b.textContent = 'Stopped'; b.className = 'badge off'; }
    else {
        b.textContent = LABELS[d.state] || d.state || 'Starting...';
        b.className = 'badge ' + (d.state === 'Running' ? 'ok' : 'warn');
    }

    $('busy').classList.toggle('hidden', !d.busy);
    $('busy').textContent = d.busy ? d.busy + ' This can take a minute.' : '';

    const showLogin = d.running && d.state === 'NeedsLogin' && /^https?:\/\//.test(d.auth_url || '');
    $('login').classList.toggle('hidden', !showLogin);
    if (showLogin) { $('login-link').href = d.auth_url; $('login-link').textContent = d.auth_url; }

    const hasApp = !!d.app_latest && /^https:\/\/github\.com\//.test(d.app_url || '');
    $('app-update').classList.toggle('hidden', !hasApp);
    if (hasApp) {
        $('app-latest').textContent = d.app_latest;
        $('app-cur').textContent = d.app_version || '?';
        $('app-link').href = d.app_url;
    }
    $('foot-ver').textContent = d.app_version || '-';
    $('foot-checked').textContent = d.app_checked ? ' \u00b7 last checked ' + new Date(d.app_checked * 1000).toLocaleDateString() : '';

    const warn = (d.health || []).filter(Boolean);
    $('health').classList.toggle('hidden', !(d.running && warn.length));
    $('health').textContent = warn.join(' ');

    $('i-host').textContent = d.hostname || '-';
    $('i-ips').textContent = (d.ips || []).join(', ') || '-';
    $('i-net').textContent = d.tailnet || '-';
    $('i-server').textContent = d.config.login_server || 'Tailscale (default)';
    $('i-ver').textContent = d.version ? d.version.split('-')[0] : '-';
    $('i-arch').textContent = d.arch || '-';

    $('btn-start').disabled   = busy || d.running;
    $('btn-stop').disabled    = busy || !d.running;
    $('btn-restart').disabled = busy;
    $('btn-update').disabled  = busy;
    $('btn-logout').disabled  = busy || !d.running || d.state === 'NeedsLogin';
    $('btn-apply').disabled   = busy;

    // Fill the form once (and never overwrite what the user is typing).
    if (!settingsLoaded) {
        $('f-server').value = d.config.login_server;
        $('f-host').value = d.config.hostname;
        $('f-routes').value = d.config.advertise_routes;
        $('f-exit').checked = d.config.exit_node;
        $('f-accroutes').checked = d.config.accept_routes;
        $('f-dns').checked = d.config.accept_dns;
        settingsLoaded = true;
    }

    const log = $('log');
    if (log.textContent !== d.log) {
        log.textContent = d.log;
        if ($('autoscroll').checked) log.scrollTop = log.scrollHeight;
    }
}

function refresh() {
    fetch('index.php?api=1', { cache: 'no-store' })
        .then(r => r.json())
        .then(d => { lastData = d; render(d); })
        .catch(() => { $('badge').textContent = 'NAS unreachable'; $('badge').className = 'badge off'; });
}

setInterval(refresh, 2500);
refresh();
</script>
</body>
</html>
