import { createServer } from 'node:http';

const states = new Set(['downloading', 'importBlocked', 'importPending', 'importing', 'imported', 'failedPending', 'failed', 'ignored']);
const pendingReleases = new Set(['delay', 'downloadClientUnavailable', 'fallback']);
const downloadChecks = new Set(['DownloadClientCheck', 'DownloadClientStatusCheck', 'IndexerDownloadClientCheck']);
// Only backoff after failures, not a deliberately unconfigured indexer.
const indexerChecks = new Set(['IndexerStatusCheck', 'IndexerLongTermStatusCheck']);

function requireData(valid) {
  if (!valid) throw new Error('Invalid native response');
}

async function queueStatus(get, app) {
  const include = app === 'radarr' ? 'includeUnknownMovieItems' : 'includeUnknownSeriesItems';
  let pending = 0, blocked = 0, clientUnavailable = false, total;
  const ids = new Set();
  for (let page = 1; ; page++) {
    const data = await get(`/queue?${include}=true&pageSize=200&page=${page}`);
    total ??= data.totalRecords;
    requireData(data.page === page && data.totalRecords === total && Number.isSafeInteger(total)
      && Array.isArray(data.records) && data.records.length === Math.min(200, total - ids.size));
    for (const { id, status, trackedDownloadState: state } of data.records) {
      requireData(Number.isSafeInteger(id) && !ids.has(id));
      ids.add(id);
      if (state == null && pendingReleases.has(status)) {
        clientUnavailable ||= status === 'downloadClientUnavailable';
        continue;
      }
      requireData(states.has(state));
      if (state === 'importPending') pending++;
      if (state === 'importBlocked') blocked++;
    }
    if (ids.size === total) return { import_pending: pending, import_blocked: blocked, clientUnavailable };
  }
}

async function healthStatus(get) {
  const checks = await get('/health');
  requireData(Array.isArray(checks));
  let clientUnavailable = false, indexer = false;
  for (const { source, type } of checks) {
    requireData(typeof source === 'string' && source.trim() && ['ok', 'notice', 'warning', 'error'].includes(type));
    if (type === 'warning' || type === 'error') {
      clientUnavailable ||= downloadChecks.has(source);
      indexer ||= indexerChecks.has(source);
    }
  }
  return { indexer_unavailable: Number(indexer), clientUnavailable };
}

async function collect({ app, url, key }) {
  const apiKey = process.env[key];
  requireData(apiKey?.trim());
  const signal = AbortSignal.timeout(5000);
  const sab = app === 'sabnzbd';
  const version = sab ? '' : app === 'prowlarr' ? '/v1' : '/v3';
  async function get(path) {
    const response = await fetch(url + '/api' + version + path, {
      signal, redirect: 'error',
      ...sab ? { method: 'POST', body: new URLSearchParams({ mode: 'queue', limit: 1, output: 'json', apikey: apiKey }) }
             : { headers: { 'X-Api-Key': apiKey } },
    });
    requireData(response.status === 200);
    return response.json();
  }
  if (sab) {
    const { queue } = await get('');
    requireData(typeof queue.paused === 'boolean');
    return { download_paused: Number(queue.paused) };
  }
  if (app === 'prowlarr') return { indexer_unavailable: (await healthStatus(get)).indexer_unavailable };

  // Keep each valid observation. Either endpoint can prove a client fault,
  // but clearing one requires a complete, healthy pair.
  const [health, queue] = await Promise.allSettled([healthStatus(get), queueStatus(get, app)]);
  const complete = health.status === 'fulfilled' && queue.status === 'fulfilled';
  const metrics = { source_up: Number(complete) };
  if (health.value) metrics.indexer_unavailable = health.value.indexer_unavailable;
  if (queue.value) {
    metrics.import_pending = queue.value.import_pending;
    metrics.import_blocked = queue.value.import_blocked;
  }
  const unavailable = health.value?.clientUnavailable || queue.value?.clientUnavailable;
  if (complete || unavailable) metrics.download_client_unavailable = Number(unavailable);
  return metrics;
}

export function collector(targets) {
  return createServer(async (request, response) => {
    if (request.method !== 'GET' || request.url !== '/metrics') return response.writeHead(404).end();
    const values = await Promise.all(targets.map(async target => {
      try {
        return { source_up: 1, ...await collect(target) };
      } catch {
        // Transport and schema errors can contain credentials or media names.
        return { source_up: 0 };
      }
    }));
    response.writeHead(200, { 'Content-Type': 'text/plain; version=0.0.4; charset=utf-8' });
    for (const metric of new Set(values.flatMap(Object.keys))) {
      response.write(`# TYPE homelab_media_${metric} gauge\n`);
      values.forEach((series, i) => {
        if (!Object.hasOwn(series, metric)) return;
        const { app, service } = targets[i];
        response.write(`homelab_media_${metric}{app="${app}",instance_name="${service}"} ${series[metric]}\n`);
      });
    }
    response.end();
  });
}
