<?php
// Configuration
$app_path = realpath(__DIR__ . '/..');
$cmd_file = "/tmp/tailscale_cmd";
$log_file = $app_path . "/tailscale_lib/tailscale.log";

// --- API ---
if (isset($_GET['api'])) {
    header('Content-Type: application/json');
    
    $pid = shell_exec("pidof tailscaled");
    $is_running = !empty($pid);
    
    $log_content = file_exists($log_file) ? shell_exec("tail -n 100 " . escapeshellarg($log_file)) : "Waiting for logs...";
    
    echo json_encode([
        'running' => $is_running,
        'pid' => trim($pid),
        'log' => $log_content
    ]);
    exit;
}

// --- COMMANDS ---
if (isset($_POST['action'])) {
    $action = $_POST['action'];
    $cmd = "UNKNOWN";
    
    if ($action === 'start') $cmd = "START";
    if ($action === 'stop')  $cmd = "STOP";
    if ($action === 'restart') $cmd = "RESTART";
    if ($action === 'update')  $cmd = "UPDATE";

    file_put_contents($cmd_file, $cmd);
    echo "ok"; 
    exit;
}
?>

<!DOCTYPE html>
<html>
<head>
    <title>Tailscale Manager</title>
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; padding: 20px; background: #f0f2f5; color: #333; }
        .card { background: white; padding: 30px; border-radius: 12px; box-shadow: 0 4px 12px rgba(0,0,0,0.1); max-width: 800px; margin: 20px auto; }
        h2 { margin-top: 0; border-bottom: 1px solid #eee; padding-bottom: 15px; display: flex; justify-content: space-between; align-items: center; }
        
        /* Status Badge */
        .status-badge { padding: 5px 12px; border-radius: 20px; color: white; font-weight: bold; font-size: 0.8em; text-transform: uppercase; letter-spacing: 0.5px; }
        .status-on { background-color: #28a745; box-shadow: 0 2px 5px rgba(40, 167, 69, 0.3); }
        .status-off { background-color: #dc3545; box-shadow: 0 2px 5px rgba(220, 53, 69, 0.3); }

        /* Log Box */
        .log-container { position: relative; margin-top: 20px; }
        .log-box { 
            background: #1e1e1e; color: #a9b7c6; padding: 15px; border-radius: 6px; 
            overflow-x: auto; white-space: pre-wrap; font-family: 'Consolas', 'Monaco', monospace; 
            height: 400px; overflow-y: scroll; font-size: 13px; border: 1px solid #333;
            scroll-behavior: smooth;
        }
        
        /* Controls */
        .controls { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 10px; margin: 20px 0; }
        button { padding: 15px; border: none; border-radius: 8px; cursor: pointer; font-size: 15px; color: white; font-weight: 600; transition: all 0.2s; }
        button:hover { opacity: 0.9; transform: translateY(-1px); }
        button:disabled { opacity: 0.5; cursor: not-allowed; transform: none; background-color: #ccc !important; }
        
        .btn-start { background-color: #28a745; }
        .btn-stop { background-color: #dc3545; }
        .btn-restart { background-color: #007bff; }
        .btn-update { background-color: #ffc107; color: #000; }

        /* Utility */
        .loading { font-size: 0.8em; color: #888; margin-left: 10px; font-weight: normal; }
    </style>
</head>
<body>
    <div class="card">
        <h2>
            Tailscale
            <span id="status-badge" class="status-badge status-off">Checking...</span>
        </h2>
        
        <div class="controls">
            <button onclick="sendCommand('start')" id="btn-start" class="btn-start">Start Service</button>
            <button onclick="sendCommand('stop')" id="btn-stop" class="btn-stop">Stop Service</button>
            <button onclick="sendCommand('restart')" id="btn-restart" class="btn-restart">Restart Daemon</button>
            <button onclick="sendCommand('update')" id="btn-update" class="btn-update">Check for Updates</button>
        </div>

        <div class="log-container">
            <div id="log-box" class="log-box">Loading logs...</div>
            <div style="text-align: right; font-size: 0.8em; color: #666; margin-top: 5px;">
                <label><input type="checkbox" id="auto-scroll" checked> Auto-scroll</label>
            </div>
        </div>
    </div>

    <script>
        const logBox = document.getElementById('log-box');
        const statusBadge = document.getElementById('status-badge');
        const autoScroll = document.getElementById('auto-scroll');

        function updateUI() {
            fetch('index.php?api=1')
                .then(response => response.json())
                .then(data => {
                    if (logBox.innerText !== data.log) {
                        logBox.innerText = data.log;
                        if (autoScroll.checked) {
                            logBox.scrollTop = logBox.scrollHeight;
                        }
                    }

                    if (data.running) {
                        statusBadge.innerText = "Running (PID: " + data.pid + ")";
                        statusBadge.className = "status-badge status-on";
                        document.getElementById('btn-start').disabled = true;
                        document.getElementById('btn-stop').disabled = false;
                    } else {
                        statusBadge.innerText = "Stopped";
                        statusBadge.className = "status-badge status-off";
                        document.getElementById('btn-start').disabled = false;
                        document.getElementById('btn-stop').disabled = true;
                    }
                })
                .catch(err => console.error(err));
        }

        function sendCommand(action) {
            const btns = document.querySelectorAll('button');
            btns.forEach(b => b.disabled = true);

            const formData = new FormData();
            formData.append('action', action);

            fetch('index.php', { method: 'POST', body: formData })
                .then(() => {
                    setTimeout(() => {
                        btns.forEach(b => b.disabled = false);
                        updateUI();
                    }, 1000);
                });
        }

        setInterval(updateUI, 2000);
        updateUI();
    </script>
</body>
</html>