/* ============================================================================
   Oracle Orbit — Mission Control Live Telemetry Engine
   Zero secrets. Reads live public GitHub API for Shaurya-dev7/oracle-server.
   Optional user PAT stored strictly in browser localStorage.
   ============================================================================ */

const REPO = 'Shaurya-dev7/oracle-server';
const API_BASE = `https://api.github.com/repos/${REPO}`;
const STATE_KEY = 'orbit_dashboard_cache_v1';
const SETTINGS_KEY = 'orbit_dashboard_settings_v1';

const RING_CIRCUMFERENCE = 2 * Math.PI * 9.5; // ~59.69

let state = {
  runs: [],
  ciRuns: [],
  issues: [],
  deployState: null,
  chartRange: 20,
  runFilter: 'all',
  runSearch: '',
  showAllRuns: false,
  lastMode: null,
  lastRunTime: null,
};

let settings = loadSettings();
let chartInstance = null;
let secondsLeft = settings.refreshInterval;
let refreshTimer = null;
let tickTimer = null;

function loadSettings() {
  try {
    const raw = localStorage.getItem(SETTINGS_KEY);
    if (raw) {
      const parsed = JSON.parse(raw);
      return {
        refreshInterval: Number.isFinite(parsed.refreshInterval) ? parsed.refreshInterval : 120,
        pat: typeof parsed.pat === 'string' ? parsed.pat : '',
        dryRun: Boolean(parsed.dryRun),
        notify: Boolean(parsed.notify),
      };
    }
  } catch {}
  return { refreshInterval: 120, pat: '', dryRun: false, notify: false };
}

function saveSettings() {
  try {
    localStorage.setItem(SETTINGS_KEY, JSON.stringify(settings));
  } catch {}
}

function saveCache() {
  try {
    localStorage.setItem(STATE_KEY, JSON.stringify({
      runs: state.runs,
      ciRuns: state.ciRuns,
      issues: state.issues,
      deployState: state.deployState,
      cachedAt: new Date().toISOString(),
    }));
  } catch {}
}

function loadCache() {
  try {
    const raw = localStorage.getItem(STATE_KEY);
    if (!raw) return null;
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

function buildHeaders() {
  const h = { Accept: 'application/vnd.github+json' };
  if (settings.pat) {
    h.Authorization = `Bearer ${settings.pat}`;
  }
  return h;
}

async function fetchJson(url) {
  const res = await fetch(url, { headers: buildHeaders(), cache: 'no-store' });
  if (res.status === 403 || res.status === 429) {
    const err = new Error('GitHub API rate limit reached');
    err.rateLimited = true;
    throw err;
  }
  if (!res.ok) {
    throw new Error(`HTTP ${res.status}`);
  }
  return res.json();
}

function decodeBase64Utf8(b64) {
  const clean = b64.replace(/\s+/g, '');
  const bin = atob(clean);
  const bytes = Uint8Array.from(bin, (c) => c.charCodeAt(0));
  return new TextDecoder('utf-8').decode(bytes);
}

function formatDuration(sec) {
  if (!Number.isFinite(sec) || sec < 0) return '--';
  const s = Math.round(sec);
  const m = Math.floor(s / 60);
  const rem = s % 60;
  if (m === 0) return `${rem}s`;
  return `${m}m ${String(rem).padStart(2, '0')}s`;
}

function runDurationSeconds(run) {
  if (!run.run_started_at) return null;
  const start = new Date(run.run_started_at).getTime();
  const end = run.status === 'completed' ? new Date(run.updated_at).getTime() : Date.now();
  return Math.max(0, (end - start) / 1000);
}

function formatIst(iso) {
  if (!iso) return '--';
  const d = new Date(iso);
  return d.toLocaleString('en-IN', {
    timeZone: 'Asia/Kolkata',
    month: 'short',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hour12: true,
  });
}

function relativeTime(iso) {
  if (!iso) return '--';
  const diff = Math.round((Date.now() - new Date(iso).getTime()) / 1000);
  if (diff < 60) return `${Math.max(0, diff)}s ago`;
  if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
  if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
  return `${Math.floor(diff / 86400)}d ago`;
}

function guessRoleForRun(runNumber, deployState) {
  if (deployState && deployState.mode === 'SINGLE_12GB') return 'completed';
  if (deployState && deployState.mode === 'DUAL_6GB_COMPLETE') return 'completed';
  if (deployState && deployState.mode === 'DUAL_6GB_PENDING') {
    const instances = deployState.instances || {};
    const hasA = Object.values(instances).some(
      (i) => i && i.displayName === 'orbit-6gb-A' && i.lifecycleState !== 'TERMINATED'
    );
    return hasA ? 'orbit-6gb-B' : 'orbit-6gb-A';
  }
  return runNumber % 2 === 0 ? 'orbit-6gb-A' : 'orbit-prod';
}

function showToast(msg) {
  const el = document.getElementById('toast');
  document.getElementById('toastText').textContent = msg;
  el.classList.remove('hidden');
  clearTimeout(showToast._t);
  showToast._t = setTimeout(() => el.classList.add('hidden'), 2400);
}

function setBanner(msg) {
  const el = document.getElementById('alertBanner');
  if (!msg) {
    el.classList.add('hidden');
    return;
  }
  document.getElementById('alertBannerText').textContent = msg;
  el.classList.remove('hidden');
}

function renderAll() {
  const ds = state.deployState || {
    mode: 'OPEN',
    winner: '',
    maxOcpus: 2,
    maxMemoryInGBs: 12,
    allocatedOcpus: 0,
    allocatedMemoryInGBs: 0,
    instances: {},
    lastSuccessfulDiscoveryUtc: '',
  };

  // Global status pill
  const pillDot = document.getElementById('globalPulseDot');
  const pillText = document.getElementById('globalStatusText');
  const heroMode = document.getElementById('heroMode');
  const heroDesc = document.getElementById('heroDesc');

  const mode = ds.mode || 'OPEN';
  pillDot.className = 'pulse-dot';

  if (mode === 'SINGLE_12GB') {
    pillDot.classList.add('emerald');
    pillText.textContent = '12 GB Server Live';
    heroMode.textContent = 'SINGLE_12GB · Won';
    heroDesc.textContent = `Winner: ${ds.winner || 'orbit-prod'} (2 OCPU / 12 GB). Both 6 GB scripts are permanently stopped.`;
  } else if (mode === 'DUAL_6GB_COMPLETE') {
    pillDot.classList.add('emerald');
    pillText.textContent = 'Dual 6 GB Live';
    heroMode.textContent = 'DUAL_6GB_COMPLETE';
    heroDesc.textContent = 'Both 1 OCPU / 6 GB Ampere A1 instances are provisioned (2 OCPU / 12 GB total). All hunt loops stopped.';
  } else if (mode === 'DUAL_6GB_PENDING') {
    pillDot.classList.add('amber');
    pillText.textContent = '1st 6 GB Won · Hunting 2nd';
    heroMode.textContent = 'DUAL_6GB_PENDING';
    heroDesc.textContent = `Winner: ${ds.winner || '6 GB VM'}. Preferred 12 GB script is permanently stopped. Hunting for the 2nd 1 OCPU / 6 GB slot.`;
  } else if (mode === 'MANUAL_REVIEW_REQUIRED') {
    pillDot.classList.add('crimson');
    pillText.textContent = 'Manual Review Required';
    heroMode.textContent = 'MANUAL_REVIEW_REQUIRED';
    heroDesc.textContent = 'Safety guard halted launches due to unexpected or unknown A1 allocation. Inspect OCI Console before resuming.';
  } else {
    pillDot.classList.add('cyan');
    pillText.textContent = 'Hunting 24×7 · Every 10m';
    heroMode.textContent = 'OPEN · Actively Hunting';
    heroDesc.textContent = 'Coordinator fires every 10 minutes via cron-job.org, alternating orbit-prod (2/12) and orbit-6gb-A (1/6) with zero HTTP 429 rate-limit overlap.';
  }

  // Trigger desktop notification if mode just transitioned to a winning state
  if (settings.notify && state.lastMode && state.lastMode !== mode && ['DUAL_6GB_PENDING', 'SINGLE_12GB', 'DUAL_6GB_COMPLETE'].includes(mode)) {
    if ('Notification' in window && Notification.permission === 'granted') {
      new Notification('Oracle Orbit — Server Update!', {
        body: `Deployment state changed to ${mode} (winner: ${ds.winner || 'check dashboard'}).`,
      });
    }
  }
  state.lastMode = mode;

  // Pipeline highlight
  const nodes = document.querySelectorAll('.pipe-node');
  nodes.forEach((n) => {
    n.classList.remove('active', 'completed', 'done');
    const nm = n.dataset.mode;
    if (nm === mode) {
      n.classList.add('active');
      if (mode === 'SINGLE_12GB' || mode === 'DUAL_6GB_COMPLETE') n.classList.add('done');
    } else if (mode === 'DUAL_6GB_PENDING' && nm === 'OPEN') {
      n.classList.add('completed');
    } else if (mode === 'DUAL_6GB_COMPLETE' && (nm === 'OPEN' || nm === 'DUAL_6GB_PENDING')) {
      n.classList.add('completed');
    }
  });

  // Next role prediction
  const latestRun = state.runs[0];
  state.lastRunTime = latestRun ? new Date(latestRun.created_at).getTime() : null;
  const nextNum = latestRun ? latestRun.run_number + 1 : 1;
  const nextRole = guessRoleForRun(nextNum, ds);
  document.getElementById('nextTargetRole').textContent =
    nextRole === 'completed' ? 'All done' : `${nextRole} (#${nextNum})`;

  // KPIs
  const completedRuns = state.runs.filter((r) => r.status === 'completed');
  const successRuns = completedRuns.filter((r) => r.conclusion === 'success');
  const rate = completedRuns.length ? Math.round((successRuns.length / completedRuns.length) * 100) : 0;
  document.getElementById('kpiSuccessRate').textContent = completedRuns.length ? `${rate}%` : '--';
  document.getElementById('kpiSuccessFoot').textContent = `${successRuns.length} succeeded · ${completedRuns.length - successRuns.length} failed`;

  const last24h = state.runs.filter((r) => Date.now() - new Date(r.created_at).getTime() < 86400_000).length;
  document.getElementById('kpiTotalRuns').textContent = state.runs.length || '--';
  document.getElementById('kpiRunsFoot').textContent = `Last 24h: ${last24h} run(s) · Latest #${latestRun ? latestRun.run_number : '--'}`;

  const durations = completedRuns.map(runDurationSeconds).filter((d) => d !== null && d > 0);
  if (durations.length) {
    const avg = durations.reduce((a, b) => a + b, 0) / durations.length;
    const min = Math.min(...durations);
    const max = Math.max(...durations);
    document.getElementById('kpiAvgDuration').textContent = formatDuration(avg);
    document.getElementById('kpiDurationFoot').textContent = `Fastest: ${formatDuration(min)} · Slowest: ${formatDuration(max)}`;
  }

  const latestCi = state.ciRuns[0];
  if (latestCi) {
    const ok = latestCi.conclusion === 'success';
    document.getElementById('kpiCiStatus').textContent = ok ? 'PASS' : (latestCi.status === 'in_progress' ? 'RUN' : 'FAIL');
    document.getElementById('kpiCiFoot').textContent = `${ok ? '23/23 mocked Pester' : 'Check CI tab'} · ${relativeTime(latestCi.updated_at)}`;
  }

  // Allocation gauges
  const usedO = Number(ds.allocatedOcpus || 0);
  const maxO = Number(ds.maxOcpus || 2);
  const usedM = Number(ds.allocatedMemoryInGBs || 0);
  const maxM = Number(ds.maxMemoryInGBs || 12);
  document.getElementById('ocpuLabel').textContent = `${usedO} / ${maxO}`;
  document.getElementById('memLabel').textContent = `${usedM} / ${maxM} GB`;
  document.getElementById('ocpuBar').style.width = `${Math.min(100, (usedO / maxO) * 100)}%`;
  document.getElementById('memBar').style.width = `${Math.min(100, (usedM / maxM) * 100)}%`;

  // Slot states
  const activeInstances = Object.values(ds.instances || {}).filter((i) => i && i.lifecycleState !== 'TERMINATED');
  const hasName = (nm) => activeInstances.some((i) => i.displayName === nm);
  updateSlot('slotProd', hasName('orbit-prod') ? 'running' : (mode === 'OPEN' ? 'hunting' : 'off'));
  updateSlot('slotA', hasName('orbit-6gb-A') ? 'running' : (['OPEN', 'DUAL_6GB_PENDING'].includes(mode) ? 'hunting' : 'off'));
  updateSlot('slotB', hasName('orbit-6gb-B') ? 'running' : (mode === 'DUAL_6GB_PENDING' ? 'hunting' : (mode === 'OPEN' ? 'standby' : 'off')));

  // Instances & SSH
  document.getElementById('lastDiscoveryText').textContent =
    ds.lastSuccessfulDiscoveryUtc ? `State sync: ${relativeTime(ds.lastSuccessfulDiscoveryUtc)}` : 'State sync: --';

  const instContainer = document.getElementById('instancesContainer');
  if (activeInstances.length === 0) {
    instContainer.innerHTML = `
      <div class="empty-state">
        <div class="empty-ring"><i data-lucide="radar"></i></div>
        <div class="empty-title">Hunting for Ampere A1 capacity…</div>
        <div class="empty-sub">When Oracle allocates a VM in Mumbai AD-1, its OCID, lifecycle state, and ready-to-copy SSH command will appear here automatically.</div>
      </div>`;
  } else {
    instContainer.innerHTML = activeInstances.map((i) => {
      const sshCmd = `ssh -i "C:\\Users\\Shaurya Deep Rai\\OneDrive\\Desktop\\Oracle_Orbit\\ssh-key-2027-01-01_pvt.key" ubuntu@<PUBLIC_IP>`;
      return `
        <div class="instance-item">
          <div class="inst-top">
            <span class="inst-name">${escapeHtml(i.displayName || 'instance')}</span>
            <span class="badge success">${escapeHtml(i.lifecycleState || 'RUNNING')}</span>
          </div>
          <div class="inst-meta mono">${i.ocpus} OCPU · ${i.memoryInGBs} GB · ${escapeHtml(i.source || 'script')}</div>
          <div class="inst-meta mono">${escapeHtml(i.ocid || '')}</div>
          <div class="ssh-box">
            <span>${escapeHtml(sshCmd)}</span>
            <button class="copy-mini" data-copy="${escapeHtml(sshCmd)}">Copy</button>
          </div>
        </div>`;
    }).join('');
    instContainer.querySelectorAll('.copy-mini').forEach((btn) => {
      btn.addEventListener('click', () => copyText(btn.dataset.copy));
    });
  }

  // Issues feed
  const issuesEl = document.getElementById('issuesContainer');
  if (!state.issues.length) {
    issuesEl.innerHTML = `
      <div class="empty-state compact">
        <div class="empty-icon-sm emerald"><i data-lucide="check-circle-2"></i></div>
        <div class="empty-title">All quiet — zero alerts</div>
        <div class="empty-sub">No errors or launch notifications yet. You will receive a GitHub email immediately on status change.</div>
      </div>`;
  } else {
    issuesEl.innerHTML = state.issues.slice(0, 6).map((iss) => `
      <a class="issue-item" href="${escapeHtml(iss.html_url)}" target="_blank" rel="noopener">
        <div>
          <div class="issue-title">${escapeHtml(iss.title)}</div>
          <div class="issue-meta mono">#${iss.number} · ${escapeHtml(iss.state)} · ${relativeTime(iss.created_at)}</div>
        </div>
        <span class="badge ${iss.state === 'open' ? 'live' : 'success'}">${escapeHtml(iss.state)}</span>
      </a>`).join('');
  }

  renderChart();
  renderTable();
  if (window.lucide) window.lucide.createIcons();
}

function updateSlot(id, status) {
  const row = document.getElementById(id);
  row.className = `slot-row ${status}`;
  const badge = row.querySelector('.slot-badge');
  badge.className = `slot-badge ${status}`;
  badge.textContent = status.toUpperCase();
}

function renderChart() {
  if (!window.Chart) return;
  const ctx = document.getElementById('durationChart').getContext('2d');
  const subset = state.runs
    .filter((r) => r.status === 'completed')
    .slice(0, state.chartRange)
    .reverse();

  const labels = subset.map((r) => `#${r.run_number}`);
  const data = subset.map((r) => Math.round(runDurationSeconds(r) || 0));
  const pointColors = subset.map((r) => (r.conclusion === 'success' ? '#00E5FF' : '#EF4444'));

  const grad = ctx.createLinearGradient(0, 0, 0, 260);
  grad.addColorStop(0, 'rgba(0, 229, 255, 0.28)');
  grad.addColorStop(1, 'rgba(0, 229, 255, 0.0)');

  if (chartInstance) chartInstance.destroy();
  chartInstance = new Chart(ctx, {
    type: 'line',
    data: {
      labels,
      datasets: [{
        label: 'Duration (s)',
        data,
        borderColor: '#00E5FF',
        borderWidth: 2,
        backgroundColor: grad,
        fill: true,
        tension: 0.35,
        pointRadius: 3.5,
        pointHoverRadius: 6,
        pointBackgroundColor: pointColors,
        pointBorderColor: '#050814',
        pointBorderWidth: 1.5,
      }],
    },
    options: {
      responsive: true,
      maintainAspectRatio: false,
      interaction: { mode: 'index', intersect: false },
      plugins: {
        legend: { display: false },
        tooltip: {
          backgroundColor: 'rgba(10, 15, 30, 0.94)',
          borderColor: 'rgba(0, 229, 255, 0.35)',
          borderWidth: 1,
          titleColor: '#F8FAFC',
          bodyColor: '#CBD5E1',
          padding: 10,
          callbacks: {
            label: (c) => {
              const r = subset[c.dataIndex];
              const role = guessRoleForRun(r.run_number, state.deployState);
              return [` Duration: ${formatDuration(c.parsed.y)}`, ` Role: ${role}`, ` Status: ${r.conclusion}`];
            },
          },
        },
      },
      scales: {
        x: {
          ticks: { color: '#64748B', font: { family: 'JetBrains Mono', size: 10 }, maxTicksLimit: 10 },
          grid: { color: 'rgba(255,255,255,0.03)' },
        },
        y: {
          beginAtZero: true,
          ticks: {
            color: '#64748B',
            font: { family: 'JetBrains Mono', size: 10 },
            callback: (v) => `${v}s`,
          },
          grid: { color: 'rgba(255,255,255,0.05)' },
        },
      },
    },
  });
}

function renderTable() {
  const q = state.runSearch.trim().toLowerCase();
  const filtered = state.runs.filter((r) => {
    if (state.runFilter === 'success' && r.conclusion !== 'success') return false;
    if (state.runFilter === 'failure' && r.conclusion !== 'failure') return false;
    if (state.runFilter === 'in_progress' && r.status !== 'in_progress' && r.status !== 'queued') return false;
    if (q) {
      const role = guessRoleForRun(r.run_number, state.deployState);
      if (!`#${r.run_number}`.includes(q) && !role.toLowerCase().includes(q) && !r.event.toLowerCase().includes(q)) {
        return false;
      }
    }
    return true;
  });

  const limit = state.showAllRuns ? filtered.length : 15;
  const visible = filtered.slice(0, limit);
  const tbody = document.getElementById('runsTableBody');

  if (!visible.length) {
    tbody.innerHTML = '<tr><td colspan="8" class="table-loading">No matching runs found.</td></tr>';
  } else {
    tbody.innerHTML = visible.map((r) => {
      const role = guessRoleForRun(r.run_number, state.deployState);
      const roleClass = role === 'orbit-prod' ? 'role12' : 'role6';
      const statusClass = r.status !== 'completed' ? 'live' : (r.conclusion === 'success' ? 'success' : 'failure');
      const statusLabel = r.status !== 'completed' ? r.status : (r.conclusion || 'unknown');
      return `
        <tr>
          <td class="mono" style="color:#F8FAFC;font-weight:600">#${r.run_number}</td>
          <td><span class="badge ${statusClass}">${escapeHtml(statusLabel)}</span></td>
          <td><span class="badge ${roleClass} mono">${escapeHtml(role)}</span></td>
          <td class="mono">${escapeHtml(r.event)}</td>
          <td class="mono">${formatDuration(runDurationSeconds(r))}</td>
          <td class="mono">${formatIst(r.created_at)}</td>
          <td>${relativeTime(r.created_at)}</td>
          <td class="right"><a class="link-subtle" href="${escapeHtml(r.html_url)}" target="_blank" rel="noopener">Open ↗</a></td>
        </tr>`;
    }).join('');
  }

  document.getElementById('tableSummary').textContent = `Showing ${visible.length} of ${filtered.length} runs`;
  document.getElementById('toggleMoreBtn').textContent = state.showAllRuns ? 'Show Less' : `Show All (${filtered.length})`;
}

async function refreshTelemetry() {
  const btn = document.getElementById('refreshBtn');
  btn.classList.add('spinning');
  try {
    const [runsData, stateMeta, issuesData, ciData] = await Promise.all([
      fetchJson(`${API_BASE}/actions/workflows/oracle-orbit.yml/runs?per_page=100`),
      fetchJson(`${API_BASE}/contents/deployment-state.json?ref=orbit-state`).catch(() => null),
      fetchJson(`${API_BASE}/issues?state=all&per_page=20`).catch(() => []),
      fetchJson(`${API_BASE}/actions/workflows/ci-tests.yml/runs?per_page=3`).catch(() => ({ workflow_runs: [] })),
    ]);

    state.runs = runsData.workflow_runs || [];
    state.ciRuns = ciData.workflow_runs || [];
    state.issues = Array.isArray(issuesData) ? issuesData : [];
    if (stateMeta && stateMeta.content) {
      state.deployState = JSON.parse(decodeBase64Utf8(stateMeta.content));
    }

    setBanner('');
    saveCache();
    document.getElementById('lastSyncFooter').textContent = `Synced: ${formatIst(new Date().toISOString())}`;
  } catch (err) {
    if (err.rateLimited) {
      setBanner('GitHub public API rate limit reached (60 req/hr). Showing cached telemetry — add an optional PAT in Settings for 5,000 req/hr.');
    } else {
      setBanner(`Telemetry refresh warning: ${err.message}. Showing cached data.`);
    }
  } finally {
    btn.classList.remove('spinning');
    renderAll();
    resetCountdown();
  }
}

function resetCountdown() {
  secondsLeft = settings.refreshInterval;
  updateCountdownUi();
}

function updateCountdownUi() {
  const ring = document.getElementById('refreshRing');
  const label = document.getElementById('refreshCountdown');
  if (settings.refreshInterval <= 0) {
    label.textContent = 'OFF';
    ring.style.strokeDashoffset = RING_CIRCUMFERENCE;
    return;
  }
  label.textContent = `${secondsLeft}s`;
  const pct = 1 - secondsLeft / settings.refreshInterval;
  ring.style.strokeDashoffset = RING_CIRCUMFERENCE * pct;
}

function updateNextTickCountdown() {
  const el = document.getElementById('nextTickCountdown');
  if (!state.lastRunTime) {
    el.textContent = '--:--';
    return;
  }
  const next = state.lastRunTime + 10 * 60 * 1000;
  const rem = Math.max(0, Math.round((next - Date.now()) / 1000));
  if (rem === 0) {
    el.textContent = 'Due now';
    return;
  }
  const m = Math.floor(rem / 60);
  const s = rem % 60;
  el.textContent = `${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
}

async function triggerManualRun() {
  if (!settings.pat) {
    openSettings();
    showToast('Add a GitHub PAT first to trigger Hunt Now');
    return;
  }
  try {
    const res = await fetch(`${API_BASE}/actions/workflows/oracle-orbit.yml/dispatches`, {
      method: 'POST',
      headers: { ...buildHeaders(), 'Content-Type': 'application/json' },
      body: JSON.stringify({
        ref: 'main',
        inputs: { dry_run: String(settings.dryRun), role: 'auto' },
      }),
    });
    if (res.status === 204) {
      showToast(settings.dryRun ? 'Dry-run triggered!' : 'Hunt tick triggered!');
      setTimeout(refreshTelemetry, 4000);
    } else {
      throw new Error(`HTTP ${res.status}`);
    }
  } catch (err) {
    showToast(`Failed: ${err.message}`);
  }
}

function copyText(txt) {
  navigator.clipboard.writeText(txt).then(() => showToast('Copied to clipboard'));
}

function escapeHtml(str) {
  return String(str).replace(/[&<>"']/g, (c) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[c]));
}

function openSettings() {
  document.getElementById('refreshIntervalSelect').value = String(settings.refreshInterval);
  document.getElementById('patInput').value = settings.pat;
  document.getElementById('dryRunCheck').checked = settings.dryRun;
  document.getElementById('settingsModal').classList.remove('hidden');
}

function closeSettings() {
  document.getElementById('settingsModal').classList.add('hidden');
}

function initEvents() {
  document.getElementById('refreshBtn').addEventListener('click', refreshTelemetry);
  document.getElementById('triggerRunBtn').addEventListener('click', triggerManualRun);
  document.getElementById('settingsBtn').addEventListener('click', openSettings);
  document.getElementById('bannerSettingsBtn').addEventListener('click', openSettings);
  document.getElementById('closeSettingsBtn').addEventListener('click', closeSettings);
  document.getElementById('settingsModal').addEventListener('click', (e) => {
    if (e.target.id === 'settingsModal') closeSettings();
  });

  document.getElementById('saveSettingsBtn').addEventListener('click', () => {
    settings.refreshInterval = Number(document.getElementById('refreshIntervalSelect').value);
    settings.pat = document.getElementById('patInput').value.trim();
    settings.dryRun = document.getElementById('dryRunCheck').checked;
    saveSettings();
    closeSettings();
    showToast('Settings saved locally');
    refreshTelemetry();
  });

  document.getElementById('clearTokenBtn').addEventListener('click', () => {
    settings.pat = '';
    document.getElementById('patInput').value = '';
    saveSettings();
    showToast('Token cleared');
  });

  const notifyBtn = document.getElementById('notifyBtn');
  if (settings.notify) notifyBtn.classList.add('active');
  notifyBtn.addEventListener('click', async () => {
    if (!('Notification' in window)) {
      showToast('Browser notifications not supported');
      return;
    }
    if (!settings.notify) {
      const perm = await Notification.requestPermission();
      if (perm !== 'granted') {
        showToast('Notification permission denied');
        return;
      }
      settings.notify = true;
      notifyBtn.classList.add('active');
      showToast('Desktop alerts enabled');
    } else {
      settings.notify = false;
      notifyBtn.classList.remove('active');
      showToast('Desktop alerts paused');
    }
    saveSettings();
  });

  document.querySelectorAll('#chartRangeToggle button').forEach((btn) => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('#chartRangeToggle button').forEach((b) => b.classList.remove('active'));
      btn.classList.add('active');
      state.chartRange = Number(btn.dataset.range);
      renderChart();
    });
  });

  document.querySelectorAll('#runFilterToggle button').forEach((btn) => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('#runFilterToggle button').forEach((b) => b.classList.remove('active'));
      btn.classList.add('active');
      state.runFilter = btn.dataset.filter;
      renderTable();
    });
  });

  document.getElementById('runSearch').addEventListener('input', (e) => {
    state.runSearch = e.target.value;
    renderTable();
  });

  document.getElementById('toggleMoreBtn').addEventListener('click', () => {
    state.showAllRuns = !state.showAllRuns;
    renderTable();
  });
}

function startTimers() {
  clearInterval(tickTimer);
  tickTimer = setInterval(() => {
    updateNextTickCountdown();
    if (settings.refreshInterval > 0) {
      secondsLeft--;
      if (secondsLeft <= 0) {
        refreshTelemetry();
      } else {
        updateCountdownUi();
      }
    }
  }, 1000);
}

// Boot
document.addEventListener('DOMContentLoaded', () => {
  if (window.lucide) window.lucide.createIcons();
  initEvents();

  const cached = loadCache();
  if (cached) {
    state.runs = cached.runs || [];
    state.ciRuns = cached.ciRuns || [];
    state.issues = cached.issues || [];
    state.deployState = cached.deployState || null;
    renderAll();
  }

  refreshTelemetry();
  startTimers();
});
