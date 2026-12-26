// Self-hosted Renovate; only source owners, never generated flake/manifests or release receipts.
// Run locally: RENOVATE_CONFIG_FILE=$PWD/.github/dependency-update.cjs renovate --platform=local
const path = require('node:path');
const owner = 'modules/den/aspects/kubernetes/services/';
const nixSources = '/^modules/(meta|den|flake)/.*\\.nix$/';
const owners = '/^modules\/den\/aspects\/(kubernetes\/services|workloads)\/.*\\.nix$/';
const value = '(?<currentValue>[A-Za-z0-9][A-Za-z0-9_.+-]*)';
const digest = '(?<currentDigest>sha256:[a-f0-9]{64})';
const customManagers = [];
function manager(files, match, datasource, extra = {}) {
  customManagers.push({ customType: 'regex', managerFilePatterns: [files],
    matchStrings: [match], datasourceTemplate: datasource, ...extra });
}
function image(file, prefix, name, suffix = '') {
  manager(`/^${owner.replaceAll('/', '\\/')}${file.replaceAll('.', '\\.')}$/`,
    prefix + '"' + value + '(?:@' + digest + ')?"' + suffix, 'docker',
    { depNameTemplate: name, versioningTemplate: 'docker' });
}
// Only release tags here. The lock job handles branches; SHA pins have no tracking ref.
manager(nixSources, '"github:(?<depName>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/(?<currentValue>v?[0-9]+\\.[^"/]+)"',
  'github-tags', { versioningTemplate: 'semver-coerced' });
// Full registry references, including the mutable Hermes defaults: propose digest pins, not deployment.
manager(owners, '"(?<depName>(?:docker\\.io|ghcr\\.io|quay\\.io|registry\\.k8s\\.io)/[^":\\s]+):' + value + '(?:@' + digest + ')?"',
  'docker', { versioningTemplate: 'docker',
    autoReplaceStringTemplate: '"{{{depName}}}:{{{newValue}}}{{#if newDigest}}@{{{newDigest}}}{{/if}}"' });
// Literal Nix image attribute sets; no evaluation or generated Kubernetes YAML is needed.
manager(owners, 'repository = "(?<depName>(?:docker\\.io|ghcr\\.io|quay\\.io|registry\\.k8s\\.io)/[^"\\s]+)";\\s+tag = "' + value + '";\\s+digest = "' + digest + '";',
  'docker', { versioningTemplate: 'docker' });
manager(owners, 'repository = "(?<depName>[^"\\s]+)";\\s+tag = "' + value + '@' + digest + '";',
  'docker', { versioningTemplate: 'docker' });
// Chart-specific registry/sha conventions remain in the owner, not a parallel image manifest.
manager(`/^${owner}monitoring/default\\.nix$/`,
  'registry = "(?<registry>[^"\\s]+)";\\s+repository = "(?<repository>[^"\\s]+)";\\s+tag = "' + value + '";\\s+sha = "' + digest + '";',
  'docker', { depNameTemplate: '{{{registry}}}/{{{repository}}}', versioningTemplate: 'docker' });
manager(`/^${owner}monitoring/default\\.nix$/`,
  'registry = "(?<registry>[^"\\s]+)";\\s+repository = "(?<repository>[^"\\s]+)";\\s+tag = "' + value + '";\\s+digest = "' + digest + '";',
  'docker', { depNameTemplate: '{{{registry}}}/{{{repository}}}', versioningTemplate: 'docker' });
image('argocd.nix', 'global\\.image\\.tag = ', 'quay.io/argoproj/argocd');
image('argocd.nix', 'redis\\.image\\.tag = ', 'docker.io/library/redis');
// One shared version: Renovate updates controller/version atomically, and the hook
// refreshes webhook, cainjector, acmesolver and startupapicheck at that same version.
manager(`/^${owner}cert-manager\\.nix$/`,
  'version = "' + value + '";[\\s\\S]*?image "quay\\.io/jetstack/cert-manager-controller" "' + digest + '"',
  'docker', { depNameTemplate: 'quay.io/jetstack/cert-manager-controller', versioningTemplate: 'docker' });
// nixhelm-owned charts (charts.*) update with the nixhelm source pin above.
// These three charts are locally owned and carry recursive hashes of Helm's unpacked output.
manager(`/^${owner}retained-storage\\.nix$/`, 'chartVersion = "' + value + '";', 'docker',
  { depNameTemplate: 'ghcr.io/rancher/local-path-provisioner/charts/local-path-provisioner', depTypeTemplate: 'helm-chart', versioningTemplate: 'semver' });
manager(`/^${owner}monitoring/dashboards\\.nix$/`,
  'repo = "oci://ghcr\\.io/grafana-community/helm-charts";\\s+chart = "grafana";\\s+version = "' + value + '";',
  'docker', { depNameTemplate: 'ghcr.io/grafana-community/helm-charts/grafana', depTypeTemplate: 'helm-chart', versioningTemplate: 'semver' });
manager(`/^${owner}monitoring/default\\.nix$/`,
  'repo = "(?<registryUrl>https://prometheus-community\\.github\\.io/helm-charts)";\\s+chart = "(?<depName>kube-state-metrics)";\\s+version = "' + value + '";',
  'helm', { depTypeTemplate: 'helm-chart' });

module.exports = {
  platform: 'github',
  dryRun: 'full',
  branchPrefix: 'dependency-update/renovate/',
  username: 'github-actions[bot]',
  gitAuthor: 'github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>',
  onboarding: false,
  requireConfig: 'ignored',
  enabledManagers: ['custom.regex'],
  customManagers,
  dependencyDashboard: { enabled: false },
  vulnerabilityAlerts: { enabled: false },
  automerge: false,
  platformAutomerge: false,
  binarySource: 'global',
  exposeAllEnv: false,
  // Fixed trusted command; dependency names/tags are data, never rendered shell.
  allowedCommands: ['^python3 ' + path.join(__dirname, 'dependency-update.py').replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + ' --prepare-declaration$'],
  postUpgradeTasks: {
    commands: ['python3 ' + path.join(__dirname, 'dependency-update.py') + ' --prepare-declaration'],
    dataFileTemplate: '{{{toJSON (toObject "branch" branchName "base" baseBranch)}}}',
    // The hook exports independently only after success. Upstream catches hook errors
    // and otherwise harvests files anyway, so it must never collect candidate files.
    fileFilters: [],
    executionMode: 'branch',
  },
  packageRules: [
    { matchDatasources: ['docker'], pinDigests: true },
    { matchDepTypes: ['helm-chart'], pinDigests: false },
    { matchPackageNames: ['ghcr.io/linuxserver/*'],
      versioning: 'regex:^(?<major>\\d+)\\.(?<minor>\\d+)\\.(?<patch>\\d+)(?:\\.(?<build>\\d+))?-ls(?<revision>\\d+)$' },
    { matchPackageNames: ['docker.io/envoyproxy/envoy'],
      versioning: 'regex:^(?<compatibility>distroless)-v(?<major>\\d+)\\.(?<minor>\\d+)\\.(?<patch>\\d+)$' },
    { matchPackageNames: ['docker.io/nikolaik/python-nodejs'],
      versioning: 'regex:^python(?<major>\\d+)\\.(?<minor>\\d+)-nodejs(?<patch>\\d+)$' },
    // Jellyfin's runtime, source patch and verified helper must move together.
    { matchPackageNames: ['docker.io/jellyfin/jellyfin'], enabled: false },
  ],
};
