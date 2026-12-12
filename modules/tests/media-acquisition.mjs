import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { resolve } from 'node:path';

const { collector } = await import(resolve(process.argv[2]));
async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return `http://127.0.0.1:${server.address().port}`;
}

const records = Array.from({ length: 200 }, (_, id) => ({ id, trackedDownloadState: 'downloading' }));
records[0] = { id: 0, status: 'delay' };
records[1] = { id: 1, trackedDownloadState: 'importPending', title: 'private' };
records[2] = { id: 2, trackedDownloadState: 'importing' };
const pages = [
  { page: 1, totalRecords: 201, records },
  { page: 2, totalRecords: 201, records: [{ id: 200, trackedDownloadState: 'importBlocked' }] },
];
const responses = {
  '/radarr/api/v3/health': [{ source: 'DownloadClientStatusCheck', type: 'warning', message: 'private' }],
  '/sonarr/api/v3/health': [{ source: 'IndexerRssCheck', type: 'error' }],
  '/sonarr/api/v3/queue': { page: 1, totalRecords: 0, records: [] },
  '/prowlarr/api/v1/health': [{ source: 'IndexerLongTermStatusCheck', type: 'error' }],
  '/sabnzbd/api': { queue: { paused: true } },
};
const native = createServer(async (request, response) => {
  const { pathname, searchParams } = new URL(request.url, 'http://localhost');
  if (pathname === '/sabnzbd/api') {
    const form = new URLSearchParams(await new Response(request).text());
    assert.equal(form.get('mode'), 'queue');
    assert.equal(form.get('apikey'), 'private');
    assert(!request.url.includes('private'));
  } else {
    assert.equal(request.headers['x-api-key'], 'private');
  }
  let result = responses[pathname];
  if (pathname === '/radarr/api/v3/queue') {
    assert.equal(searchParams.get('includeUnknownMovieItems'), 'true');
    result = pages[Number(searchParams.get('page')) - 1];
  }
  if (pathname === '/sonarr/api/v3/queue') assert.equal(searchParams.get('includeUnknownSeriesItems'), 'true');
  if (pathname === '/redirect/api/v3/health') return response.writeHead(302, { Location: '/leak' }).end();
  assert.notEqual(pathname, '/leak');
  if (!result) return response.writeHead(401).end('private');
  response.end(JSON.stringify(result));
});
const base = await listen(native);
process.env.KEY = 'private';
const targets = ['radarr', 'sonarr', 'prowlarr', 'sabnzbd', 'denied', 'redirect'].map(name => ({
  app: ['denied', 'redirect'].includes(name) ? 'radarr' : name,
  service: name === 'radarr' ? 'radarr-remux' : name, key: 'KEY', url: `${base}/${name}`,
}));
const server = collector(targets);
try {
  const url = await listen(server);
  assert.equal((await fetch(url + '/metrics?target=private')).status, 404);
  assert.equal((await fetch(url + '/metrics', { method: 'POST' })).status, 404);
  async function scrape() {
    const body = await (await fetch(url + '/metrics')).text();
    assert(!body.includes('private'));
    return body.trim().split('\n').filter(line => !line.startsWith('#')).sort();
  }
  function samples(i, values) {
    const { app, service } = targets[i];
    return Object.entries(values).map(([name, value]) => `homelab_media_${name}{app="${app}",instance_name="${service}"} ${value}`);
  }
  const down = i => samples(i, { source_up: 0 });
  const healthy = samples(1, { source_up: 1, import_pending: 0, import_blocked: 0, download_client_unavailable: 0, indexer_unavailable: 0 });
  assert.deepEqual(await scrape(), [
    ...samples(0, { source_up: 1, import_pending: 1, import_blocked: 1, download_client_unavailable: 1, indexer_unavailable: 0 }),
    ...healthy, ...samples(2, { source_up: 1, indexer_unavailable: 1 }),
    ...samples(3, { source_up: 1, download_paused: 1 }), ...down(4), ...down(5),
  ].sort());
  const sonarr = responses['/sonarr/api/v3/queue'];
  const partial = values => samples(1, { source_up: 0, ...values }).sort();
  async function sonarrSamples() {
    return (await scrape()).filter(line => line.includes('app="sonarr"'));
  }
  sonarr.totalRecords = 2;
  sonarr.records = [{ id: 1, status: 'downloadClientUnavailable' }, { id: 2, trackedDownloadState: 'importBlocked' }];
  assert.deepEqual(await sonarrSamples(), samples(1, {
    source_up: 1, download_client_unavailable: 1, import_pending: 0, import_blocked: 1, indexer_unavailable: 0,
  }).sort());
  delete responses['/sonarr/api/v3/health'];
  assert.deepEqual(await sonarrSamples(), partial({
    download_client_unavailable: 1, import_pending: 0, import_blocked: 1,
  }));
  sonarr.records[0].status = 'fallback';
  assert.deepEqual(await sonarrSamples(), partial({ import_pending: 0, import_blocked: 1 }));
  responses['/sonarr/api/v3/health'] = [{ source: 'IndexerStatusCheck', type: 'warning' }];
  delete responses['/sonarr/api/v3/queue'];
  assert.deepEqual(await sonarrSamples(), partial({ indexer_unavailable: 1 }));
  responses['/sonarr/api/v3/health'] = [];
  responses['/sonarr/api/v3/queue'] = { page: 1, totalRecords: 0, records: [] };
  responses['/sabnzbd/api'] = { queue: { paused: 'false' } };
  responses['/prowlarr/api/v1/health'] = [{ source: 'IndexerStatusCheck' }];
  for (const record of [{ id: 200 }, { id: 200, trackedDownloadState: 'newState' }, records[1], null]) {
    pages[1].records = record ? [record] : [];
    assert.deepEqual(await scrape(), [
      ...samples(0, { source_up: 0, download_client_unavailable: 1, indexer_unavailable: 0 }),
      ...healthy, ...down(2), ...down(3), ...down(4), ...down(5),
    ].sort());
  }
} finally {
  server.close();
  native.close();
}
