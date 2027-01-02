import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

const output = JSON.parse(readFileSync(0, 'utf8'));
const label = '[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?';
const host = new RegExp(`^${label}\\.bzfx\\.net$`);
for (const [key, pattern] of Object.entries({
  account_id: /^[0-9a-f]{32}$/,
  database_id: /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/,
  database_name: /^[a-z0-9][a-z0-9-]*$/,
  bucket_name: /^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/,
  app_host: host,
  cache_host: host,
  access_team_domain: new RegExp(`^https://${label}\\.cloudflareaccess\\.com$`),
  access_aud: /^[0-9a-f]{64}$/,
})) {
  if (typeof output[key] !== 'string' || !pattern.test(output[key])) {
    throw new Error(`Invalid nimbus output: ${key}`);
  }
}
execFileSync(process.execPath, ['scripts/set-hostnames.mjs', output.app_host, output.cache_host]);

// The pinned JSONC template uses only whole-line comments.
const config = JSON.parse(readFileSync('wrangler.jsonc', 'utf8').replace(/^\s*\/\/.*$/gm, ''));
config.account_id = output.account_id;
config.workers_dev = false;
config.preview_urls = false;
config.d1_databases[0].database_id = output.database_id;
config.d1_databases[0].database_name = output.database_name;
config.r2_buckets[0].bucket_name = output.bucket_name;
// Access authenticates operators; do not enable the template's OIDC group grants.
delete config.vars.OIDC_GROUPS_CLAIM;
delete config.vars.OIDC_ACTIVATION_GROUP;
config.vars.CF_ACCESS_TEAM_DOMAIN = output.access_team_domain;
config.vars.CF_ACCESS_AUD = output.access_aud;
console.log(JSON.stringify(config, null, 2));
