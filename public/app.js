'use strict';

// Vernier workbench — the A2L tree, the DAQ stream and the characteristic
// editor over the real engine routes. One session, one truth: every
// number shown comes from an engine route, formatted with the A2L
// conversion the engine already applied.

// ---- i18n --------------------------------------------------------------
var lang = ((navigator.language || 'en').toLowerCase().indexOf('zh') === 0)
  ? 'zh' : 'en';
var S = {};

function t(key) { return S[key] || key; }
function fmt(key) {
  var args = Array.prototype.slice.call(arguments, 1);
  var s = t(key);
  args.forEach(function (a) { s = s.replace('~a', a === undefined ? '' : String(a)); });
  return s;
}

// One DAQ tick is 1 ms on the virtual ECU; the prescaler sets the period.
var DAQ_PRESCALER = 10;
function daqPhrase(count) { return fmt('phrase-daq-running', DAQ_PRESCALER, count); }

// ---- state ---------------------------------------------------------------
var measurements = [];      // engine rows (name, description, address, ...)
var characteristics = [];
var daqSelected = {};       // name -> true
var daqRunning = false;
var daqTimer = null;
var currentChar = null;     // name of the characteristic in the editor
var currentRead = null;     // last characteristicRead result
var page = 'work';
var checksumState = null;   // 'ok' | 'differs' | null
var transport = { kind: 'virtual' };   // virtual | udp | tcp (+ host, port)

// ---- dom ----------------------------------------------------------------
var $ = function (id) { return document.getElementById(id); };

function setStatus(text, isError) {
  var el = $('statusLine');
  el.textContent = text || '';
  el.className = 'status' + (isError ? ' err' : '');
}

function api(name, args) {
  var req = Object.assign({ lang: lang }, args || {});
  return glaze.api[name](req).then(function (r) {
    if (r && r.ok === false) {
      var msg = r.error || r['error-key'] || name;
      throw new Error(r.detail ? msg + ' (' + r.detail + ')' : msg);
    }
    return r;
  });
}

// ---- static text -----------------------------------------------------------
function applyStaticText() {
  document.title = t('app-name');
  $('brand').textContent = t('app-name');
  $('tagline').textContent = t('tagline');
  $('lblCountMeas').textContent = t('label-count-measurements');
  $('lblCountCal').textContent = t('label-count-characteristics');
  $('lblPage').textContent = t('label-page');
  var opts = $('pageSel').options;
  opts[0].textContent = t('page-work');
  opts[1].textContent = t('page-reference');
  opts[2].textContent = t('page-flash');
  $('burnBtn').textContent = t('action-burn');
  $('restoreBtn').textContent = t('action-restore');
  $('demoBtn').textContent = t('action-load-demo');
  $('openBtn').textContent = t('action-open-a2l');
  $('connectBtn').textContent = t('action-connect-ecu');
  $('aboutBtn').textContent = t('action-about');
  $('aboutTitle').textContent = t('app-name');
  $('aboutCloseBtn').textContent = t('action-close');
  $('dlgTitle').textContent = t('dialog-connect-title');
  $('dlgHint').textContent = t('dialog-connect-hint');
  $('lblTransport').textContent = t('label-transport');
  $('lblHost').textContent = t('label-host');
  $('lblPort').textContent = t('label-port');
  $('dlgHost').placeholder = t('hint-host');
  $('dlgDisconnect').textContent = t('action-disconnect');
  $('dlgCancel').textContent = t('action-cancel');
  $('dlgConnect').textContent = t('action-connect');
  $('measHead').textContent = t('section-measurements');
  $('daqStartBtn').textContent = t('action-start-daq');
  $('daqStopBtn').textContent = t('action-stop-daq');
  $('lblName').textContent = t('label-name');
  $('lblValue').textContent = t('label-value');
  $('lblRaw').textContent = t('label-raw');
  $('lblUnit').textContent = t('label-unit');
  $('lblAddress').textContent = t('label-address');
  $('lblDesc').textContent = t('label-description');
  $('charTitle').textContent = t('section-characteristics');
  $('checksumBtn').textContent = t('action-checksum');
  $('writeBtn').textContent = t('action-write');
  $('charEmpty').textContent = S['note-select-characteristic'] || 'Select a characteristic in the navigator.';
  $('daqBadge').textContent = t('phrase-daq-stopped');
}

// ---- boot ----------------------------------------------------------------
function refreshModel() {
  return Promise.all([
    api('a2lState'),
    api('measurements'),
    api('characteristics')
  ]).then(function (results) {
    var state = results[0];
    measurements = results[1];
    characteristics = results[2];
    $('moduleChip').textContent = state.module || '—';
    transport = state.transport || { kind: 'virtual' };
    renderTransport();
    $('mMeas').textContent = String(state.measurements);
    $('mCal').textContent = String(state.characteristics);
    $('openBtn').title = state.path || '';
    renderNavigator();
    if (!Object.keys(daqSelected).length) {
      measurements.forEach(function (m) { daqSelected[m.name] = true; });
    }
    renderMeasurementTable();
    if (currentChar) loadCharacteristic(currentChar);
  });
}

function boot() {
  return api('i18nStrings').then(function (strings) {
    S = strings;
    applyStaticText();
    return refreshModel();
  }).then(function () {
    var q = new URLSearchParams(window.location.search);
    if (q.get('connect') === '1') {
      return daqStart();
    }
  }).then(function () {
    var q = new URLSearchParams(window.location.search);
    if (q.get('char')) {
      selectCharacteristic(q.get('char'));
    }
    // First-run entry points for the acceptance run: `dialog=connect`
    // opens the dialog; `ecu=host:port/udp|tcp` connects as if the form
    // was submitted; `ecu=virtual` returns to the built-in ECU.
    if (q.get('ecu') === 'virtual') return disconnectFromEcu();
    if (q.get('ecu')) return connectFromQuery(q.get('ecu'));
    if (q.get('dialog') === 'connect') openConnectDialog();
    setStatus(daqRunning ? daqPhrase(Object.keys(measRows).length) : t('note-select-measurements'));
  }).catch(function (e) {
    setStatus(e.message || String(e), true);
  });
}

// ---- navigator ------------------------------------------------------------
function renderNavigator() {
  var nav = $('navigator');
  nav.textContent = '';
  function group(label) {
    var g = document.createElement('div');
    g.className = 'group';
    g.textContent = label;
    nav.appendChild(g);
  }
  function item(name, kind, onClick, withCheckbox) {
    var row = document.createElement('div');
    row.className = 'item';
    row.dataset.name = name;
    if (withCheckbox) {
      var cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.checked = !!daqSelected[name];
      cb.addEventListener('click', function (ev) { ev.stopPropagation(); });
      cb.addEventListener('change', function () {
        daqSelected[name] = cb.checked;
        renderMeasurementTable();
        if (daqRunning) daqStart();
      });
      row.appendChild(cb);
    }
    var nm = document.createElement('span');
    nm.className = 'name';
    nm.textContent = name;
    nm.title = name;
    row.appendChild(nm);
    var kd = document.createElement('span');
    kd.className = 'kind';
    kd.textContent = kind;
    row.appendChild(kd);
    row.addEventListener('click', onClick);
    nav.appendChild(row);
    return row;
  }
  group(t('section-measurements'));
  measurements.forEach(function (m) {
    item(m.name, m.datatype, function () { /* measurements are shown in the table */ }, true);
  });
  group(t('section-characteristics'));
  characteristics.forEach(function (c) {
    var row = item(c.name, c.type, function () { selectCharacteristic(c.name); }, false);
    if (currentChar === c.name) row.setAttribute('aria-current', 'page');
  });
}

// ---- measurements ------------------------------------------------------
var measRows = {};   // name -> { value, raw, unit }

function renderMeasurementTable() {
  var body = $('measBody');
  body.textContent = '';
  measRows = {};
  measurements.filter(function (m) { return daqSelected[m.name]; }).forEach(function (m) {
    var tr = document.createElement('tr');
    function td(cls, text) {
      var el = document.createElement('td');
      el.className = cls;
      el.textContent = text;
      tr.appendChild(el);
      return el;
    }
    td('name', m.name).title = m.name;
    var v = td('num', '—');
    var r = td('num', '—');
    td('', m.unit || '');
    td('num', '0x' + (m.address >>> 0).toString(16).toUpperCase().padStart(4, '0'));
    td('desc', m.description || '');
    body.appendChild(tr);
    measRows[m.name] = { value: v, raw: r };
  });
  var n = Object.keys(measRows).length;
  $('daqNote').textContent = n ? fmt('label-selected', n) : t('note-select-measurements');
  $('daqStartBtn').disabled = n === 0;
}

function daqStart() {
  var names = measurements.filter(function (m) { return daqSelected[m.name]; }).map(function (m) { return m.name; });
  if (!names.length) return Promise.resolve();
  return api('daqStart', { names: names, prescaler: DAQ_PRESCALER }).then(function () {
    daqRunning = true;
    $('daqBadge').textContent = daqPhrase(names.length).replace(/[.。]$/, '');
    $('daqBadge').className = 'badge ok';
    $('daqStopBtn').disabled = false;
    if (!daqTimer) daqTimer = setInterval(pollDaq, 200);
  }).catch(function (e) { setStatus(e.message, true); });
}

function daqStop() {
  return api('daqStop').then(function () {
    daqRunning = false;
    $('daqBadge').textContent = t('phrase-daq-stopped');
    $('daqBadge').className = 'badge';
    $('daqStopBtn').disabled = true;
    clearInterval(daqTimer);
    daqTimer = null;
  });
}

function pollDaq() {
  api('daqPoll').then(function (r) {
    if (!r.frames || !r.frames.length) return;
    var last = r.frames[r.frames.length - 1];
    // The values follow the DAQ list order; rebuild the name order from
    // the selected list so the table stays in navigator order.
    var names = measurements.filter(function (m) { return daqSelected[m.name]; }).map(function (m) { return m.name; });
    last.values.forEach(function (v, i) {
      var row = measRows[names[i]];
      if (!row) return;
      row.value.textContent = v.text;
      row.raw.textContent = String(v.raw);
    });
    setStatus(daqPhrase(names.length) + ' [' + last.timestamp + ' ms]');
  }).catch(function (e) {
    clearInterval(daqTimer);
    daqTimer = null;
    daqRunning = false;
    setStatus(e.message, true);
  });
}

// ---- characteristic editor --------------------------------------------
function selectCharacteristic(name) {
  currentChar = name;
  checksumState = null;
  $('checksumNote').textContent = '';
  renderNavigator();
  loadCharacteristic(name);
}

function loadCharacteristic(name) {
  var c = characteristics.find(function (x) { return x.name === name; });
  if (!c) return;
  $('charKind').textContent = c.type;
  $('charMeta').textContent = c.datatype + ' @ 0x' + (c.address >>> 0).toString(16).toUpperCase().padStart(4, '0') +
    (c.unit ? ' · ' + c.unit : '');
  return api('characteristicRead', { name: name, page: page }).then(function (r) {
    currentRead = r;
    renderEditor(c, r);
  }).catch(function (e) { setStatus(e.message, true); });
}

function inputNumber(value) {
  var el = document.createElement('input');
  el.className = 'numeric';
  el.type = 'text';
  el.value = value;
  el.spellcheck = false;
  return el;
}

function renderEditor(c, r) {
  var body = $('charBody');
  body.textContent = '';
  var dims = r.dims || [1, 1];
  var cells = r.cells || [];
  var readOnly = page !== 'work';
  var hint = document.createElement('div');
  hint.className = 'note';
  hint.style.marginBottom = '8px';
  hint.textContent = readOnly ? t(page === 'reference' ? 'note-page-reference' : 'note-page-flash') : t('note-write-hint');
  body.appendChild(hint);

  var inputs = [];   // row-major physical-value inputs

  if (c.type === 'VALUE') {
    var row = document.createElement('div');
    row.className = 'scalar-row';
    var v = cells[0][0];
    var inp = inputNumber(typeof v.phys === 'number' ? String(v.phys) : '');
    inp.disabled = readOnly;
    row.appendChild(inp);
    var raw = document.createElement('span');
    raw.className = 'raw';
    raw.textContent = t('label-raw') + ' ' + v.raw;
    row.appendChild(raw);
    if (c.unit) {
      var u = document.createElement('span');
      u.className = 'raw';
      u.textContent = c.unit;
      row.appendChild(u);
    }
    body.appendChild(row);
    inputs.push(inp);
  } else if (c.type === 'CURVE' || dims[1] === 1) {
    var table = document.createElement('table');
    table.className = 'map';
    var thead = document.createElement('thead');
    var hr = document.createElement('tr');
    var points = (r.axes && r.axes[0] && r.axes[0].points) || [];
    [t('note-curve-axis'), c.name].forEach(function (h) {
      var th = document.createElement('th');
      th.textContent = h;
      hr.appendChild(th);
    });
    thead.appendChild(hr);
    table.appendChild(thead);
    var tb = document.createElement('tbody');
    for (var i = 0; i < dims[0]; i++) {
      var tr = document.createElement('tr');
      var ptd = document.createElement('td');
      ptd.textContent = points[i] ? points[i].text : String(i);
      tr.appendChild(ptd);
      var td = document.createElement('td');
      var inp2 = inputNumber(cells[0][i] ? String(cells[0][i].phys) : '');
      inp2.disabled = readOnly;
      td.appendChild(inp2);
      tr.appendChild(td);
      tb.appendChild(tr);
      inputs.push(inp2);
    }
    table.appendChild(tb);
    body.appendChild(table);
  } else {
    var wrap = document.createElement('div');
    wrap.className = 'map-wrap';
    var mt = document.createElement('table');
    mt.className = 'map';
    var mh = document.createElement('thead');
    var xr = document.createElement('tr');
    var corner = document.createElement('th');
    corner.className = 'corner';
    xr.appendChild(corner);
    var xs = (r.axes && r.axes[0] && r.axes[0].points) || [];
    for (var x = 0; x < dims[0]; x++) {
      var xth = document.createElement('th');
      xth.textContent = xs[x] ? xs[x].text : String(x);
      xr.appendChild(xth);
    }
    mh.appendChild(xr);
    mt.appendChild(mh);
    var mb = document.createElement('tbody');
    var ys = (r.axes && r.axes[1] && r.axes[1].points) || [];
    for (var y = 0; y < dims[1]; y++) {
      var mtr = document.createElement('tr');
      var yth = document.createElement('th');
      yth.textContent = ys[y] ? ys[y].text : String(y);
      mtr.appendChild(yth);
      for (var xx = 0; xx < dims[0]; xx++) {
        var mtd = document.createElement('td');
        var minp = inputNumber(cells[y][xx] ? String(cells[y][xx].phys) : '');
        minp.disabled = readOnly;
        mtd.appendChild(minp);
        mtr.appendChild(mtd);
        inputs.push(minp);
      }
      mb.appendChild(mtr);
    }
    mt.appendChild(mb);
    wrap.appendChild(mt);
    body.appendChild(wrap);
  }
  $('writeBtn').disabled = readOnly;
  $('checksumBtn').disabled = false;
  $('writeBtn').onclick = function () { writeCharacteristic(inputs); };
}

function writeCharacteristic(inputs) {
  if (!currentChar) return;
  var values = inputs.map(function (el) { return Number(el.value); });
  if (values.some(function (v) { return isNaN(v); })) {
    setStatus(t('err-value-count'), true);
    return;
  }
  var c = characteristics.find(function (x) { return x.name === currentChar; });
  var payload = { name: currentChar, values: values };
  if (c && c.type === 'VALUE') { payload.value = values[0]; payload.values = []; }
  api('characteristicWrite', payload).then(function (r) {
    setStatus(fmt('phrase-written', r.written));
    checksumState = null;
    $('checksumNote').textContent = '';
    return loadCharacteristic(currentChar);
  }).catch(function (e) { setStatus(e.message, true); });
}

function verifyChecksum() {
  if (!currentChar) return;
  Promise.all([
    api('calChecksum', { name: currentChar, page: 'work' }),
    api('calChecksum', { name: currentChar, page: 'flash' })
  ]).then(function (rs) {
    var same = rs[0].checksum === rs[1].checksum;
    checksumState = same ? 'ok' : 'differs';
    $('checksumNote').textContent = same ? t('note-checksum-ok') : t('note-checksum-differs');
    $('checksumNote').className = 'note ' + (same ? '' : 'err');
  }).catch(function (e) { setStatus(e.message, true); });
}

// ---- page actions -------------------------------------------------------------
$('pageSel').addEventListener('change', function () {
  page = $('pageSel').value;
  setStatus(t(page === 'work' ? 'note-page-work' : page === 'reference' ? 'note-page-reference' : 'note-page-flash'));
  if (currentChar) loadCharacteristic(currentChar);
});

$('burnBtn').addEventListener('click', function () {
  api('calCopy', { srcSegment: 0, srcPage: 0, dstSegment: 1, dstPage: 0 }).then(function () {
    setStatus(t('phrase-burned'));
    if (currentChar) return verifyChecksum();
  }).catch(function (e) { setStatus(e.message, true); });
});

$('restoreBtn').addEventListener('click', function () {
  api('calCopy', { srcSegment: 0, srcPage: 1, dstSegment: 0, dstPage: 0 }).then(function () {
    setStatus(t('phrase-restored'));
    if (currentChar) return loadCharacteristic(currentChar);
  }).catch(function (e) { setStatus(e.message, true); });
});

$('demoBtn').addEventListener('click', function () {
  api('a2lDemo').then(function () {
    daqSelected = {};
    currentChar = null;
    $('charBody').textContent = '';
    $('charKind').textContent = '';
    $('charMeta').textContent = '';
    $('checksumNote').textContent = '';
    return refreshModel();
  }).then(daqStart).catch(function (e) { setStatus(e.message, true); });
});

$('openBtn').addEventListener('click', function () {
  var path = window.prompt(t('dialog-open-a2l'), '');
  if (!path) return;
  api('a2lOpen', { path: path }).then(function () {
    daqSelected = {};
    currentChar = null;
    return refreshModel();
  }).catch(function (e) { setStatus(e.message, true); });
});

$('daqStartBtn').addEventListener('click', daqStart);
$('daqStopBtn').addEventListener('click', daqStop);
$('checksumBtn').addEventListener('click', verifyChecksum);

// ---- ECU connection ------------------------------------------------------
// The strip shows which ECU the master talks to; the dialog changes it.
// Connecting opens a new session on the same description, so the DAQ
// list is re-armed afterwards when it was running.
function renderTransport() {
  var el = $('transportChip');
  if (transport.kind === 'virtual') {
    el.textContent = t('transport-virtual');
  } else {
    el.textContent = transport.kind.toUpperCase() + ' · ' + transport.host + ':' + transport.port;
  }
  el.title = t(transport.kind === 'virtual' ? 'transport-virtual' : 'transport-remote');
}

function openConnectDialog() {
  var remote = transport.kind !== 'virtual';
  $('dlgTransport').value = remote ? transport.kind : 'udp';
  $('dlgHost').value = remote ? transport.host : '';
  $('dlgPort').value = remote ? String(transport.port) : '';
  $('dlgDisconnect').disabled = !remote;
  $('dlgError').textContent = '';
  $('connectDialog').showModal();
  $('dlgHost').focus();
}

function closeConnectDialog() {
  $('connectDialog').close();
}

function afterTransportChange() {
  var wasRunning = daqRunning;
  daqRunning = false;
  clearInterval(daqTimer);
  daqTimer = null;
  $('daqBadge').textContent = t('phrase-daq-stopped');
  $('daqBadge').className = 'badge';
  $('daqStopBtn').disabled = true;
  checksumState = null;
  $('checksumNote').textContent = '';
  return refreshModel().then(function () {
    if (wasRunning) return daqStart();
  });
}

$('connectBtn').addEventListener('click', openConnectDialog);

$('dlgCancel').addEventListener('click', closeConnectDialog);

// The one connect path: validation, the route, then the session swap.
// `inDialog` keeps failures beside the fields when the user typed them.
function connectTo(host, port, kind, inDialog) {
  if (!host) {
    if (!inDialog) return Promise.reject(new Error(t('err-host-missing')));
    $('dlgError').textContent = t('err-host-missing');
    $('dlgHost').focus();
    return Promise.resolve();
  }
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    if (!inDialog) return Promise.reject(new Error(t('err-port')));
    $('dlgError').textContent = t('err-port');
    $('dlgPort').focus();
    return Promise.resolve();
  }
  $('dlgError').textContent = '';
  $('dlgConnect').disabled = true;
  return api('ecuConnect', { host: host, port: port, transport: kind }).then(function () {
    closeConnectDialog();
    setStatus(fmt('phrase-connected', kind.toUpperCase() + ' ' + host + ':' + port));
    return afterTransportChange();
  }).catch(function (e) {
    if (inDialog) {
      $('dlgError').textContent = e.message || String(e);
      return null;
    }
    setStatus(e.message || String(e), true);
    throw e;
  }).then(function (r) {
    $('dlgConnect').disabled = false;
    return r;
  });
}

function disconnectFromEcu() {
  return api('ecuDisconnect').then(function () {
    closeConnectDialog();
    setStatus(t('phrase-disconnected'));
    return afterTransportChange();
  }).catch(function (e) {
    $('dlgError').textContent = e.message || String(e);
    setStatus(e.message || String(e), true);
  }).then(function () {
    $('dlgDisconnect').disabled = transport.kind === 'virtual';
  });
}

function connectFromQuery(spec) {
  // spec: host:port/transport
  var m = /^([^:/]+):(\d+)\/(udp|tcp)$/.exec(spec);
  if (!m) return Promise.resolve();
  return connectTo(m[1], Number(m[2]), m[3], false);
}

$('connectForm').addEventListener('submit', function (ev) {
  ev.preventDefault();
  connectTo($('dlgHost').value.trim(), Number($('dlgPort').value.trim()), $('dlgTransport').value, true);
});

$('dlgDisconnect').addEventListener('click', disconnectFromEcu);

// ---- About and updates ---------------------------------------------------
// The engine owns the update state (check / download run on its worker);
// the dialog shows the sentence the engine wrote for that state and the
// one action the state allows. Nothing downloads without the button.
var aboutOpen = false;
var aboutTimer = null;

function aboutRender(r) {
  var st = (r && r.state) || {};
  var phase = st.phase || 'idle';
  $('aboutUpdate').textContent = r ? r.phrase : '';
  var busy = phase === 'checking' || phase === 'downloading';
  $('aboutCheckBtn').disabled = busy;
  $('aboutCheckBtn').textContent = t('action-check-updates');
  $('aboutDownloadBtn').style.display = phase === 'available' ? '' : 'none';
  $('aboutDownloadBtn').disabled = busy;
  $('aboutDownloadBtn').textContent = t('action-download-update');
  $('aboutPath').textContent = phase === 'downloaded' && st.downloadedPath
    ? fmt('label-installer', st.downloadedPath) : '';
  if (busy) {
    // Poll while the engine works; stop as soon as the phase settles.
    clearTimeout(aboutTimer);
    aboutTimer = setTimeout(function () {
      if (aboutOpen) api('appUpdateState').then(aboutRender).catch(aboutFailed);
    }, 500);
  }
}

function aboutFailed(e) {
  $('aboutUpdate').textContent = e.message || String(e);
  $('aboutCheckBtn').disabled = false;
}

function openAbout() {
  aboutOpen = true;
  api('appMeta').then(function (m) {
    $('aboutVersion').textContent = fmt('label-version', m.version);
  }).catch(function () { $('aboutVersion').textContent = ''; });
  $('aboutDialog').showModal();
  api('appUpdateState').then(function (r) {
    var phase = (r.state && r.state.phase) || 'idle';
    // Opening the About dialog is the manual check; a state the engine
    // already settled (a found or staged update) is kept as it is.
    if (phase === 'idle' || phase === 'up-to-date' || phase === 'error' || phase === 'cancelled') {
      return api('appUpdateCheck');
    }
    return r;
  }).then(aboutRender).catch(aboutFailed);
}

function closeAbout() {
  aboutOpen = false;
  clearTimeout(aboutTimer);
  $('aboutDialog').close();
}

$('aboutBtn').addEventListener('click', openAbout);
$('aboutCloseBtn').addEventListener('click', closeAbout);
$('aboutDialog').addEventListener('cancel', function () { aboutOpen = false; clearTimeout(aboutTimer); });
$('aboutForm').addEventListener('submit', function (ev) {
  ev.preventDefault();
  closeAbout();
});
$('aboutCheckBtn').addEventListener('click', function () {
  api('appUpdateCheck').then(aboutRender).catch(aboutFailed);
});
$('aboutDownloadBtn').addEventListener('click', function () {
  api('appUpdateDownload').then(aboutRender).catch(aboutFailed);
});

// ---- theme ---------------------------------------------------------------
(function initTheme() {
  var root = document.documentElement;
  var stored = null;
  try { stored = localStorage.getItem('vernier-theme'); } catch (e) { /* no storage */ }
  if (stored === 'light' || stored === 'dark') root.setAttribute('data-theme', stored);
  function syncIcons() {
    var dark = root.getAttribute('data-theme') !== 'light';
    $('iconMoon').style.display = dark ? '' : 'none';
    $('iconSun').style.display = dark ? 'none' : '';
  }
  syncIcons();
  $('themeToggle').addEventListener('click', function () {
    var next = root.getAttribute('data-theme') === 'light' ? 'dark' : 'light';
    if (next === 'dark') root.removeAttribute('data-theme'); else root.setAttribute('data-theme', next);
    try { localStorage.setItem('vernier-theme', next); } catch (e) { /* no storage */ }
    syncIcons();
  });
})();

boot();
