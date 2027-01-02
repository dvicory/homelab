# Unit tests for the rendered prod-home alert rules and pod CPU dashboard query.
# vmalert-tool from the same VictoriaMetrics release as the pinned images
# evaluates the provisioned rules and query against synthetic series.
#
# Alert cases pin a time bound from the fleet-monitoring spec: the alert is
# expected to fire by the bound and, where the spec says so, not before.
{
  config,
  lib,
  self,
  ...
}:
let
  cluster = config.den.clusters.prod-home;
  inherit (cluster) hostName hostSystem;
  hvn = self.nixosConfigurations.${hostName}.config.homelab.monitoring;
  compute = config.den.hosts.${hostSystem}.${hostName}.settings.virtualization.compute;
  enforcer = config.flake.clusterResources.prod-home.networkPolicyEnforcer;
  instance = builtins.head (map (target: target.address) hvn.scrapeTargets);
  # vmalert-tool starts every test at 2000-01-01T00:00:00Z.
  start = 946684800;
  gib = n: n * 1024 * 1024 * 1024;
  labelString =
    labels: lib.concatStringsSep "," (lib.mapAttrsToList (key: value: ''${key}="${value}"'') labels);
  series = name: labels: values: {
    series = "${name}{${labelString labels}}";
    inherit values;
  };
  nodeLabels = {
    job = "host-node";
    host = hostName;
    inherit instance;
  };
  ksm = {
    job = "kube-state-metrics";
  };
  # Inspect the engine's own remote-written state, without pinning annotation
  # wording or supplying synthetic ALERTS inputs. Keep every object/static label.
  expect = evalTime: group: name: identities: {
    eval_time = evalTime;
    expr = ''label_del(ALERTS{alertgroup="${group}",alertname="${name}",alertstate="firing"}, "__name__", "alertgroup", "alertname", "alertstate")'';
    exp_samples = map (labels: {
      labels = "{${labelString labels}}";
      value = 1;
    }) identities;
  };
  expectFiring =
    evalTime: name: identities:
    expect evalTime "host-storage" name identities;
  # Fresh textfile modification times: each sample equals its own time.
  freshMtime =
    file:
    series "node_textfile_mtime_seconds" (
      nodeLabels // { file = "/run/host-telemetry/${file}"; }
    ) "${toString start}+30x200";
  allJobs = [
    "kubelet"
    "cadvisor"
    "argocd"
    "cert-manager"
    "media-acquisition"
    "kube-state-metrics"
    "blackbox"
    "victoriametrics"
    "vmalert"
    "alertmanager"
  ];
  upFor =
    jobs:
    map (
      job:
      series "up" {
        inherit job;
        instance = "${job}:1";
      } "1x200"
    ) jobs;
  upEverywhere = upFor allJobs ++ [ (series "up" nodeLabels "1x200") ];
  pod = name: {
    namespace = "jellyfin";
    pod = name;
  };
  container = name: pod name // { container = "jellyfin"; };
  # Exercise the queries Grafana actually runs, not copies of the rule names.
  mediaPanels = (builtins.fromJSON (builtins.readFile ../../../assets/monitoring/dashboards/media.json)).panels;
  panelReading =
    time: title: ref: value:
    let
      panel = lib.findFirst (p: p.title == title) (throw "Missing media panel ${title}") mediaPanels;
      target = lib.findFirst (t: t.refId == ref) (throw "Missing ${title} query ${ref}") panel.targets;
    in
    {
      eval_time = time;
      expr = ''label_keep(${target.expr}, "instance_name")'';
      exp_samples = lib.mapAttrsToList (name: reading: {
        labels = ''{instance_name="${name}"}'';
        value = reading;
      }) value;
    };
  dashboardTestName = "the upstream pod CPU dashboard selects the cluster-labeled recording rule";

  # Sample at 30-second intervals, including minute zero. Mark a vanished
  # metric "stale" once, then use "_" while no sample arrives.
  overMinutes =
    duration: reading:
    lib.concatMapStringsSep " " (step: toString (reading (step / 2.0))) (lib.range 0 (duration * 2));

  tests = [
    (
      let
        source = service: {
          job = "media-acquisition";
          instance = "exportarr-${service}.media.svc:9707";
          instance_name = service;
          app = if service == "sonarr-4k" then "sonarr" else service;
        };
        retired = source "sonarr-old" // { app = "sonarr"; };
        lastScrapes = timeline (minute: if minute < 7 then 1 else if minute == 7 then "stale" else "_");
        fault = app: [ (source app // { severity = "warning"; }) ];
        check = time: name: expect time "media" name;
        timeline = overMinutes 50;
      in
      {
        name = "media: transient delays, sustained faults, incomplete endpoints and recovery";
        interval = "30s";
        input_series = [
          # During a target rename the old scrape config can briefly outlive
          # the new rules. Confirm the old fault fires but is not renewed.
          (series "up" retired lastScrapes)
          (series "sonarr_system_health_issues" retired lastScrapes)
          (series "sonarr_queue_total" (retired // { download_state = "importBlocked"; }) lastScrapes)
          (series "up" (source "radarr") (timeline (minute: if minute >= 13.5 && minute < 16 then 0 else 1)))
          (series "up" (source "sonarr") (timeline (_: 1)))
          (series "up" (source "sonarr-4k") (timeline (_: 1)))
          (series "up" (source "prowlarr") (timeline (_: 1)))
          (series "up" (source "sabnzbd") (timeline (_: 1)))
          (series "radarr_system_health_issues" (source "radarr") (timeline (_: 0)))
          # Queue fails at minute seven, followed by a full scrape outage.
          (series "radarr_queue_total" (source "radarr" // { download_state = "importBlocked"; }) lastScrapes)
          (series "radarr_queue_total" (source "radarr") (timeline (minute: if minute < 16 then "_" else 0)))
          # Sonarr's queue proves a client fault despite the missing health
          # response. The release disappears before health recovers at 12:30.
          (series "sonarr_queue_total" (source "sonarr" // { status = "downloadClientUnavailable"; }) (
            timeline (minute: if minute < 11.5 then 2 else if minute == 11.5 then "stale" else "_")
          ))
          (series "sonarr_system_health_issues" (source "sonarr") (timeline (minute: if minute < 12.5 then "_" else 0)))
          (series "sonarr_queue_total" (source "sonarr" // { download_state = "importPending"; }) (
            timeline (minute: if minute < 3 || (minute >= 16 && minute < 49) then 3 else 0)
          ))
          # Distinct status buckets for the same import state must add up.
          (series "sonarr_queue_total" (source "sonarr" // {
            status = "completed";
            download_status = "warning";
            download_state = "importPending";
          }) (
            timeline (minute: if minute >= 16 && minute < 49 then 2 else 0)
          ))
          # HD has pending items but no block. It must not clear the 4K fault.
          (series "sonarr_system_health_issues" (source "sonarr-4k") (timeline (_: 0)))
          (series "sonarr_queue_total" (source "sonarr-4k" // {
            status = "completed";
            download_status = "warning";
            download_state = "importBlocked";
          }) (
            timeline (
              minute:
              if minute < 18 then 0
              else if minute < 27 then 1
              else if minute == 27 then "stale"
              else if minute < 35 then "_"
              else 0
            )
          ))
          (series "prowlarr_system_health_issues" (source "prowlarr" // { check = "IndexerStatusCheck"; }) (
            timeline (minute: if minute < 30 then 1 else if minute == 30 then "stale" else "_")
          ))
          # Exportarr emits one unlabeled zero after a healthy read, not a
          # zero for the former check. An intervening failed read is unknown.
          (series "prowlarr_system_health_issues" (source "prowlarr") (
            timeline (minute: if minute < 33 then "_" else 0)
          ))
          (series "sabnzbd_paused" (source "sabnzbd") (
            timeline (minute: if minute >= 16 && minute < 49 then 1 else 0)
          ))
        ];
        metricsql_expr_test = [
          (check "4m30s" "MediaImportBlocked" [ ])
          (check "6m" "MediaImportBlocked" ((fault "radarr") ++ [ (retired // { severity = "warning"; }) ]))
          (check "13m" "MediaImportBlocked" (fault "radarr"))
          (check "15m" "MediaImportBlocked" (fault "radarr"))
          (check "6m" "MediaTelemetryUnavailable" (fault "sonarr"))
          (check "13m" "MediaTelemetryUnavailable" (fault "radarr"))
          (check "15m" "MediaTelemetryUnavailable" (fault "radarr"))
          (check "17m" "MediaTelemetryUnavailable" [ ])
          (check "17m" "MediaImportBlocked" [ ])
          (check "25m" "MediaImportBlocked" (fault "sonarr-4k"))
          (check "34m" "MediaTelemetryUnavailable" (fault "sonarr-4k"))
          (check "34m" "MediaImportBlocked" (fault "sonarr-4k"))
          (check "36m" "MediaTelemetryUnavailable" [ ])
          (check "36m" "MediaImportBlocked" [ ])
          (check "11m" "MediaDownloadClientUnavailable" (fault "sonarr"))
          (check "12m" "MediaDownloadClientUnavailable" (fault "sonarr"))
          (check "13m" "MediaDownloadClientUnavailable" [ ])
          (check "28m" "MediaIndexerUnavailable" (fault "prowlarr"))
          (check "32m" "MediaIndexerUnavailable" (fault "prowlarr"))
          (check "34m" "MediaIndexerUnavailable" [ ])
          (check "45m" "MediaImportPending" [ ])
          (check "47m" "MediaImportPending" (fault "sonarr"))
          (panelReading "47m" "Queue items awaiting import" "A" { radarr = 0; sonarr = 5; sonarr-4k = 0; })
          (panelReading "25m" "Queue items awaiting import" "B" { radarr = 0; sonarr = 0; sonarr-4k = 1; })
          (panelReading "34m" "Acquisition APIs" "A" {
            radarr = 1;
            sonarr = 1;
            sonarr-4k = 0;
            prowlarr = 1;
            sabnzbd = 1;
          })
          (panelReading "47m" "SABnzbd queue" "A" { sabnzbd = 1; })
          (panelReading "50m" "SABnzbd queue" "A" { sabnzbd = 0; })
          (check "47m" "MediaDownloadPaused" (fault "sabnzbd"))
          (check "50m" "MediaImportPending" [ ])
          (check "50m" "MediaDownloadPaused" [ ])
        ];
      }
    )
    {
      name = dashboardTestName;
      interval = "30s";
      input_series = [
        (series "container_cpu_usage_seconds_total" (
          container "jellyfin-0"
          // {
            job = "cadvisor";
            cluster = "prod-home";
            node = "hvn-hyp1";
            image = "jellyfin";
          }
        ) "0+15x20")
      ];
      metricsql_expr_test = [
        {
          eval_time = "10m";
          exp_samples = [
            {
              labels = ''{container="jellyfin"}'';
              value = 0.5;
            }
          ];
        }
      ];
    }
    {
      name = "a single OOM kill is critical within 5 minutes, even while Argo CD reports Healthy";
      interval = "30s";
      input_series = [
        (series "kube_pod_container_status_restarts_total" (ksm // container "jellyfin-0") "0x10 1x20")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "jellyfin-0" // { reason = "OOMKilled"; }
        ) "_x10 1x20")
        (series "argocd_app_info" {
          job = "argocd";
          namespace = "argocd";
          name = "jellyfin";
          health_status = "Healthy";
          sync_status = "Synced";
        } "1x30")
      ];
      metricsql_expr_test = [
        (expect "5m" "workloads" "KubeContainerOOMKilled" [ ])
        (expect "6m" "workloads" "KubeContainerOOMKilled" [
          ((ksm // container "jellyfin-0" // { severity = "critical"; }))
        ])
        (expect "6m" "workloads" "KubeContainerRestarted" [ ])
        (expect "6m" "gitops" "ArgoApplicationDegraded" [ ])
      ];
    }
    {
      name = "a restart for another reason is a warning";
      interval = "30s";
      input_series = [
        (series "kube_pod_container_status_restarts_total" (ksm // container "jellyfin-0") "0x10 1x20")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "jellyfin-0" // { reason = "Error"; }
        ) "_x10 1x20")
      ];
      metricsql_expr_test = [
        (expect "6m" "workloads" "KubeContainerRestarted" [
          ((ksm // container "jellyfin-0" // { severity = "warning"; }))
        ])
        (expect "6m" "workloads" "KubeContainerOOMKilled" [ ])
      ];
    }
    {
      name = "historical first-observed counters do not invent events or ingestion";
      interval = "30s";
      input_series = [
        (series "kube_pod_container_status_restarts_total" (ksm // container "historical-restart") "1x20")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "historical-restart" // { reason = "Unknown"; }
        ) "1x20")
        (series "kube_pod_container_status_restarts_total" (ksm // container "historical-oom") "1x20")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "historical-oom" // { reason = "OOMKilled"; }
        ) "1x20")
        (series "container_oom_events_total" (
          { job = "cadvisor"; } // container "historical-cadvisor"
        ) "1x20")
        (series "alertmanager_notifications_failed_total" {
          job = "alertmanager";
          integration = "pushover";
        } "1x20")
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "1x20")
        (series "kubelet_running_pods" { job = "kubelet"; } "5x20")
      ];
      metricsql_expr_test =
        lib.concatMap
          (time: [
            (expect time "workloads" "KubeContainerRestarted" [ ])
            (expect time "workloads" "KubeContainerOOMKilled" [ ])
            (expect time "delivery" "AlertDeliveryFailing" [ ])
            (expect time "watchdog" "Watchdog" [ ])
          ])
          [
            "0s"
            "1m"
            "6m"
          ];
    }
    {
      name = "counter reset alone is silent; subsequent observed events fire and expire";
      interval = "30s";
      input_series = [
        (series "kube_pod_container_status_restarts_total" (
          ksm // container "restart-reset"
        ) "3x4 0x4 1x50")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "restart-reset" // { reason = "Error"; }
        ) "1x60")
        (series "kube_pod_container_status_restarts_total" (ksm // container "oom-reset") "3x4 0x4 1x50")
        (series "kube_pod_container_status_last_terminated_reason" (
          ksm // container "oom-reset" // { reason = "OOMKilled"; }
        ) "1x60")
        (series "container_oom_events_total" (
          { job = "cadvisor"; } // container "cadvisor-reset"
        ) "3x4 0x4 1x50")
        (series "alertmanager_notifications_failed_total" {
          job = "alertmanager";
          integration = "pushover";
        } "3x4 0x4 1x50")
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "3x4 0x4 1x50")
        (series "kubelet_running_pods" { job = "kubelet"; } "5x60")
      ];
      metricsql_expr_test =
        lib.concatMap
          (time: [
            (expect time "workloads" "KubeContainerRestarted" [ ])
            (expect time "workloads" "KubeContainerOOMKilled" [ ])
            (expect time "delivery" "AlertDeliveryFailing" [ ])
            (expect time "watchdog" "Watchdog" [ ])
          ])
          [
            "2m"
            "4m"
            "22m"
          ]
        ++ [
          (expect "6m" "workloads" "KubeContainerRestarted" [
            (ksm // container "restart-reset" // { severity = "warning"; })
          ])
          (expect "6m" "workloads" "KubeContainerOOMKilled" [
            (ksm // container "oom-reset" // { severity = "critical"; })
            (container "cadvisor-reset" // { severity = "critical"; })
          ])
          (expect "6m" "delivery" "AlertDeliveryFailing" [
            {
              integration = "pushover";
              severity = "critical";
            }
          ])
          (expect "6m" "watchdog" "Watchdog" [ { severity = "none"; } ])
        ];
    }
    {
      name = "a crash loop fires at 15 minutes and not before";
      interval = "30s";
      input_series = [
        (series "kube_pod_container_status_waiting_reason" (
          ksm // container "jellyfin-0" // { reason = "CrashLoopBackOff"; }
        ) "1x60")
      ];
      metricsql_expr_test = [
        (expect "14m30s" "workloads" "KubePodCrashLooping" [ ])
        (expect "15m30s" "workloads" "KubePodCrashLooping" [
          ((container "jellyfin-0" // { severity = "critical"; }))
        ])
      ];
    }
    {
      name = "finished pods never count as not ready, and an eviction alerts once";
      interval = "1m";
      input_series = [
        # Evicted at 10m; it stays in phase Failed, with its container in
        # ContainerStatusUnknown, after its replacement is Ready.
        (series "kube_pod_status_phase" (ksm // pod "jellyfin-old" // { phase = "Running"; }) "1x9 0x300")
        (series "kube_pod_status_phase" (ksm // pod "jellyfin-old" // { phase = "Failed"; }) "0x9 1x300")
        (series "kube_pod_status_ready" (ksm // pod "jellyfin-old" // { condition = "true"; }) "1x9 0x300")
        (series "kube_pod_status_reason" (ksm // pod "jellyfin-old" // { reason = "Evicted"; }) "0x9 1x300")
        (series "kube_pod_container_status_waiting_reason" (
          ksm // container "jellyfin-old" // { reason = "ContainerStatusUnknown"; }
        ) "_x9 1x300")
        (series "kube_pod_status_phase" (ksm // pod "jellyfin-new" // { phase = "Running"; }) "_x9 1x300")
        (series "kube_pod_status_ready" (ksm // pod "jellyfin-new" // { condition = "true"; }) "_x9 1x300")
        # A Job pod that finished successfully.
        (series "kube_pod_status_phase" (ksm // pod "done" // { phase = "Succeeded"; }) "1x300")
        (series "kube_pod_status_ready" (ksm // pod "done" // { condition = "true"; }) "0x300")
      ];
      metricsql_expr_test = [
        (expect "12m" "workloads" "KubePodEvicted" [
          (
            (
              ksm
              // pod "jellyfin-old"
              // {
                reason = "Evicted";
                severity = "warning";
              }
            )
          )
        ])
        (expect "45m" "workloads" "KubePodEvicted" [ ])
        (expect "4h" "workloads" "KubePodEvicted" [ ])
        (expect "30m" "workloads" "KubePodNotReady" [ ])
        (expect "4h" "workloads" "KubePodNotReady" [ ])
      ];
    }
    {
      name = "a pod that stays not ready fires within 20 minutes";
      interval = "30s";
      input_series = [
        (series "kube_pod_status_phase" (ksm // pod "stuck" // { phase = "Pending"; }) "1x60")
        (series "kube_pod_status_ready" (ksm // pod "stuck" // { condition = "true"; }) "0x60")
      ];
      metricsql_expr_test = [
        (expect "14m30s" "workloads" "KubePodNotReady" [ ])
        (expect "15m30s" "workloads" "KubePodNotReady" [
          ((pod "stuck" // { severity = "critical"; }))
        ])
      ];
    }
    {
      name = "only a terminal Job failure alerts";
      interval = "30s";
      input_series = [
        (series "kube_job_failed" (
          ksm
          // {
            namespace = "media";
            job_name = "failing";
            condition = "true";
          }
        ) "0x5 1x20")
        # The first pod fails, a retry succeeds.
        (series "kube_job_status_failed" (
          ksm
          // {
            namespace = "media";
            job_name = "retried";
          }
        ) "0x3 1x20")
        (series "kube_job_failed" (
          ksm
          // {
            namespace = "media";
            job_name = "retried";
            condition = "true";
          }
        ) "0x25")
        (series "kube_job_complete" (
          ksm
          // {
            namespace = "media";
            job_name = "retried";
            condition = "true";
          }
        ) "0x6 1x20")
      ];
      metricsql_expr_test = [
        (expect "2m" "workloads" "KubeJobFailed" [ ])
        (expect "4m" "workloads" "KubeJobFailed" [
          (
            (
              ksm
              // {
                namespace = "media";
                job_name = "failing";
                condition = "true";
                severity = "warning";
              }
            )
          )
        ])
      ];
    }
    {
      name = "sustained CPU throttling of a limited container warns, and resolves when it stops";
      interval = "30s";
      input_series =
        lib.concatMap
          (
            {
              name,
              throttled,
              limit,
            }:
            let
              labels = {
                job = "cadvisor";
                namespace = "jellyfin";
                pod = "jellyfin-0";
                container = name;
              };
            in
            [
              (series "container_cpu_cfs_periods_total" labels "0+300x80")
              (series "container_cpu_cfs_throttled_periods_total" labels throttled)
            ]
            ++ lib.optional (limit != null) (
              series "kube_pod_container_resource_limits" (
                ksm
                // container "jellyfin-0"
                // {
                  container = name;
                  resource = "cpu";
                  unit = "core";
                }
              ) "${limit}x80"
            )
          )
          [
            # Throttled in 40 % of periods for 20 minutes, then not at all.
            {
              name = "jellyfin";
              throttled = "0+120x40 4800+0x40";
              limit = "2";
            }
            # 10 % stays below the bound.
            {
              name = "light";
              throttled = "0+30x80";
              limit = "1";
            }
            # Without a CPU limit the container is ignored.
            {
              name = "unlimited";
              throttled = "0+150x80";
              limit = null;
            }
          ];
      metricsql_expr_test = [
        (expect "14m" "workloads" "KubeContainerCPUThrottled" [ ])
        (expect "17m" "workloads" "KubeContainerCPUThrottled" [
          ((container "jellyfin-0" // { severity = "warning"; }))
        ])
        (expect "30m" "workloads" "KubeContainerCPUThrottled" [ ])
      ];
    }
    {
      name = "a working set above 90 % of the memory limit warns after 10 minutes, and resolves";
      interval = "30s";
      input_series = [
        # 95 % of a 4 GiB limit for 20 minutes, then 2.5 GiB.
        (series "container_memory_working_set_bytes" (
          container "jellyfin-0"
          // {
            job = "cadvisor";
            image = "jellyfin";
          }
        ) "4080218931x40 2684354560x40")
        (series "kube_pod_container_resource_limits" (
          ksm
          // container "jellyfin-0"
          // {
            resource = "memory";
            unit = "byte";
          }
        ) "4294967296x80")
        # 80 % never warns.
        (series "container_memory_working_set_bytes" (
          pod "jellyfin-0"
          // {
            job = "cadvisor";
            container = "sidecar";
            image = "sidecar";
          }
        ) "3435973837x80")
        (series "kube_pod_container_resource_limits" (
          ksm
          // pod "jellyfin-0"
          // {
            container = "sidecar";
            resource = "memory";
            unit = "byte";
          }
        ) "4294967296x80")
      ];
      metricsql_expr_test = [
        (expect "9m" "workloads" "KubeContainerMemoryNearLimit" [ ])
        (expect "11m" "workloads" "KubeContainerMemoryNearLimit" [
          ((container "jellyfin-0" // { severity = "warning"; }))
        ])
        (expect "25m" "workloads" "KubeContainerMemoryNearLimit" [ ])
      ];
    }
    {
      name = "GitOps: a 25-minute sync does not alert; a stuck one does within 40 minutes";
      interval = "30s";
      input_series = [
        (series "argocd_app_info" {
          job = "argocd";
          namespace = "argocd";
          name = "routine";
          health_status = "Healthy";
          sync_status = "OutOfSync";
        } "1x50")
        (series "argocd_app_info" {
          job = "argocd";
          namespace = "argocd";
          name = "stuck";
          health_status = "Healthy";
          sync_status = "OutOfSync";
        } "1x100")
        (series "argocd_app_info" {
          job = "argocd";
          namespace = "argocd";
          name = "broken";
          health_status = "Degraded";
          sync_status = "Synced";
        } "1x100")
        (series "argocd_app_info" {
          job = "argocd";
          namespace = "argocd";
          name = "apps";
          health_status = "Degraded";
          sync_status = "Synced";
        } "1x100")
      ];
      metricsql_expr_test = [
        (expect "25m" "gitops" "ArgoApplicationOutOfSync" [ ])
        (expect "31m" "gitops" "ArgoApplicationOutOfSync" [
          ({
            namespace = "argocd";
            name = "stuck";
            severity = "warning";
          })
        ])
        (expect "14m30s" "gitops" "ArgoApplicationDegraded" [ ])
        # The root Application only mirrors its children.
        (expect "16m" "gitops" "ArgoApplicationDegraded" [
          ({
            namespace = "argocd";
            name = "broken";
            severity = "critical";
          })
        ])
      ];
    }
    {
      name = "host storage: an absent required mount, and low free space";
      interval = "30s";
      input_series = upEverywhere ++ [
        (series "node_filesystem_device_error" (
          nodeLabels
          // {
            mountpoint = "/mnt/storage-clear/media4";
            fstype = "xfs";
            device_error = "";
          }
        ) "0x80")
        (series "node_filesystem_size_bytes" (
          nodeLabels
          // {
            mountpoint = "/mnt/storage-clear/media4";
            fstype = "xfs";
          }
        ) "100x80")
        (series "node_filesystem_avail_bytes" (
          nodeLabels
          // {
            mountpoint = "/mnt/storage-clear/media4";
            fstype = "xfs";
          }
        ) "8x80")
        (series "node_filesystem_size_bytes" (
          nodeLabels
          // {
            mountpoint = "/persist";
            fstype = "zfs";
          }
        ) "100x80")
        (series "node_filesystem_avail_bytes" (
          nodeLabels
          // {
            mountpoint = "/persist";
            fstype = "zfs";
          }
        ) "4x80")
      ];
      metricsql_expr_test = [
        (expect "1m30s" "host-storage" "HostRequiredMountMissing" [ ])
        (expect "3m" "host-storage" "HostRequiredMountMissing" [
          ({
            job = "host-node";
            host = hostName;
            mountpoint = "/srv/media/data";
            severity = "critical";
          })
        ])
        (expectFiring "29m" "HostFilesystemLowSpace" [ ])
        (expectFiring "31m" "HostFilesystemLowSpace" [
          (
            nodeLabels
            // {
              mountpoint = "/mnt/storage-clear/media4";
              fstype = "xfs";
              severity = "warning";
            }
          )
          (
            nodeLabels
            // {
              mountpoint = "/persist";
              fstype = "zfs";
              severity = "warning";
            }
          )
          (
            nodeLabels
            // {
              mountpoint = "/persist";
              fstype = "zfs";
              severity = "critical";
            }
          )
        ])
      ];
    }
    {
      name = "host storage: an unreadable required mount is present; loss fires and remount clears";
      interval = "30s";
      input_series = upEverywhere ++ [
        (series "node_filesystem_device_error" (
          nodeLabels
          // {
            mountpoint = "/mnt/storage-clear/media4";
            fstype = "xfs";
            device_error = "";
          }
        ) "0x40")
        (series "node_filesystem_device_error" (
          nodeLabels
          // {
            mountpoint = "/srv/media/data";
            fstype = "fuse.mergerfs";
            device_error = "permission denied";
          }
        ) "1x8 stale _x12 1x18")
      ];
      metricsql_expr_test = [
        (expect "3m" "host-storage" "HostRequiredMountMissing" [ ])
        (expect "10m" "host-storage" "HostRequiredMountMissing" [
          {
            job = "host-node";
            host = hostName;
            mountpoint = "/srv/media/data";
            severity = "critical";
          }
        ])
        (expect "14m" "host-storage" "HostRequiredMountMissing" [ ])
        (expectFiring "14m" "HostFilesystemLowSpace" [ ])
        (expectFiring "14m" "HostFilesystemStatsUnavailable" [ ])
      ];
    }
    (
      let
        physical = nodeLabels // {
          device = "/dev/mapper/media4";
          mountpoint = "/mnt/storage-clear/media4";
          fstype = "xfs";
        };
      in
      {
        name = "required physical statistics errors survive unknown input and clear only on fresh readable recovery";
        interval = "1m";
        input_series = upFor allJobs ++ [
          (series "up" nodeLabels "1x4 0x3 1x12")
          (series "node_filesystem_device_error" (
            physical // { device_error = "input/output error"; }
          ) "1x4 stale")
          # Source returns at 9m; matching readable capacity returns only at 11m.
          (series "node_filesystem_device_error" (physical // { device_error = ""; }) "_x9 0x14")
          (series "node_filesystem_size_bytes" (physical // { device_error = ""; }) "_x9 100 _x1 100x12")
          (series "node_filesystem_avail_bytes" (physical // { device_error = ""; }) "_x10 50x13")
          (series "node_filesystem_device_error" (
            nodeLabels
            // {
              mountpoint = "/srv/media/data";
              fstype = "fuse.mergerfs";
              device_error = "permission denied";
            }
          ) "1x4 stale _x3 1x12")
        ];
        metricsql_expr_test =
          map
            (
              time:
              expectFiring time "HostFilesystemStatsUnavailable" [
                (physical // { severity = "critical"; })
              ]
            )
            [
              "2m30s"
              "8m30s"
              "9m30s"
              "10m30s"
            ]
          ++ map (time: expectFiring time "HostRequiredMountMissing" [ ]) [
            "2m30s"
            "8m30s"
            "9m30s"
            "11m30s"
          ]
          ++ [
            (expectFiring "1m30s" "HostFilesystemStatsUnavailable" [ ])
            (expectFiring "11m30s" "HostFilesystemStatsUnavailable" [ ])
            (expectFiring "11m30s" "HostFilesystemLowSpace" [ ])
          ];
      }
    )
    (
      let
        pool = name: nodeLabels // { pool = name; };
        firing = names: map (name: pool name // { severity = "critical"; }) names;
      in
      {
        name = "a missing host source fires; pool faults survive 180 minutes and only matching recovery clears them";
        interval = "1m";
        input_series = upFor allJobs ++ [
          (series "up" nodeLabels "1x5 0x395")
          # Fault at 0m, no host data after 5m, rpool alone recovers at 201m.
          (series "homelab_zpool_healthy" (pool "rpool") "0x5 stale _x194 1x2 stale")
          (series "homelab_zpool_healthy" (pool "backup") "0x5 stale")
          (series "homelab_zpool_healthy" (pool "healthy-only") "1x5 stale")
        ];
        metricsql_expr_test = [
          (expect "11m" "missing-telemetry" "TelemetrySourceDown" [
            ((nodeLabels // { severity = "critical"; }))
          ])
          (expectFiring "4m" "HostZpoolUnhealthy" (firing [
            "rpool"
            "backup"
          ]))
          (expectFiring "130m" "HostZpoolUnhealthy" (firing [
            "rpool"
            "backup"
          ]))
          (expectFiring "180m" "HostZpoolUnhealthy" (firing [
            "rpool"
            "backup"
          ]))
          (expectFiring "201m30s" "HostZpoolUnhealthy" (firing [ "backup" ]))
          # Recovered rpool must not resurrect after its healthy input also expires.
          (expectFiring "400m" "HostZpoolUnhealthy" (firing [ "backup" ]))
        ];
      }
    )
    (
      let
        devices =
          lib.concatMap
            (
              vdev:
              map
                (
                  type:
                  nodeLabels
                  // {
                    pool = "rpool";
                    inherit vdev type;
                  }
                )
                [
                  "read"
                  "write"
                  "checksum"
                ]
            )
            [
              "rpool-a"
              "rpool-b"
            ];
        first = labels: labels.vdev == "rpool-a" && labels.type == "read";
        firing = labels: labels // { severity = "critical"; };
      in
      {
        name = "vdev errors retain each pool/device/error-type identity until its own zero";
        interval = "1m";
        input_series = map (
          labels:
          series "homelab_zpool_vdev_errors" labels (
            if first labels then "3x5 stale _x194 0x2 stale" else "3x5 stale _x214 0x2 stale"
          )
        ) devices;
        metricsql_expr_test = [
          (expectFiring "4m" "HostZpoolDeviceErrors" (map firing devices))
          (expectFiring "130m" "HostZpoolDeviceErrors" (map firing devices))
          (expectFiring "180m" "HostZpoolDeviceErrors" (map firing devices))
          (expectFiring "201m30s" "HostZpoolDeviceErrors" (
            map firing (builtins.filter (labels: !(first labels)) devices)
          ))
          (expectFiring "221m30s" "HostZpoolDeviceErrors" [ ])
          (expectFiring "400m" "HostZpoolDeviceErrors" [ ])
        ];
      }
    )
    (
      let
        pool = nodeLabels // {
          pool = "rpool";
        };
        firing = [ (pool // { severity = "critical"; }) ];
      in
      {
        name = "scrub errors survive missing data, scanning and idle/cancelled scrubs; only FINISHED zero recovers";
        interval = "1m";
        input_series = [
          # The producer emits errors/end_time only for FINISHED scrubs.
          (series "homelab_zpool_scrub_errors" pool "3x5 stale _x214 0x2 stale")
          (series "homelab_zpool_scrub_end_time_seconds" pool
            "${toString start}x5 stale _x214 ${toString (start + 221 * 60)}x2 stale"
          )
          # SCANNING at 201m, idle/cancelled at 211m: neither supplies errors=0.
          (series "homelab_zpool_scrub_active" pool "0x5 stale _x194 1x2 stale _x6 0x2 stale _x6 0x2 stale")
        ];
        metricsql_expr_test = [
          (expectFiring "4m" "HostZpoolScrubErrors" firing)
          (expectFiring "130m" "HostZpoolScrubErrors" firing)
          (expectFiring "180m" "HostZpoolScrubErrors" firing)
          (expectFiring "202m" "HostZpoolScrubErrors" firing)
          (expectFiring "212m" "HostZpoolScrubErrors" firing)
          (expectFiring "221m30s" "HostZpoolScrubErrors" [ ])
          (expectFiring "400m" "HostZpoolScrubErrors" [ ])
        ];
      }
    )
    (
      let
        pool = nodeLabels // {
          pool = "rpool";
        };
        firing = [ (pool // { severity = "warning"; }) ];
      in
      {
        name = "overdue scrub survives the three-day source window, then completion and another three-day absence do not resurrect it";
        interval = "1m";
        input_series = [
          # Recovery at 74h, after the last old sample has been absent >3 days.
          (series "homelab_zpool_scrub_end_time_seconds" pool
            "${toString (start - 36 * 86400)}x5 stale _x4433 ${toString (start + 74 * 3600)}x2 stale"
          )
        ];
        metricsql_expr_test = [
          (expectFiring "59m" "HostZpoolScrubOverdue" [ ])
          (expectFiring "61m" "HostZpoolScrubOverdue" firing)
          (expectFiring "130m" "HostZpoolScrubOverdue" firing)
          (expectFiring "180m" "HostZpoolScrubOverdue" firing)
          (expectFiring "73h" "HostZpoolScrubOverdue" firing)
          (expectFiring "74h30s" "HostZpoolScrubOverdue" [ ])
          (expectFiring "148h" "HostZpoolScrubOverdue" [ ])
        ];
      }
    )
    (
      let
        disk = nodeLabels // {
          disk = "media4";
          id = baseNameOf hvn.disks.media4;
        };
        warnings = [
          {
            metric = "homelab_smart_scsi_grown_defects";
            signal = "scsi-grown-defects";
          }
          {
            metric = "homelab_smart_ata_pending_sectors";
            signal = "ata-pending-sectors";
          }
          {
            metric = "homelab_smart_ata_reallocated_sectors";
            signal = "ata-reallocated-sectors";
          }
          {
            metric = "homelab_smart_nvme_media_errors";
            signal = "nvme-media-errors";
          }
        ];
        critical =
          signal:
          disk
          // {
            inherit signal;
            severity = "critical";
          };
        warning =
          input:
          disk
          // {
            inherit (input) signal;
            severity = "warning";
          };
        warningAlerts = map warning warnings;
        nvme = critical "nvme-critical-warning";
      in
      {
        name = "SMART health and NVMe conditions survive sparse input independently of new-error events";
        interval = "1m";
        input_series = [
          (series "up" nodeLabels "1x400")
          (series "homelab_smart_healthy" disk "0x5 stale _x194 1x2 stale _x6 1x2 stale _x6 1x2 stale")
          (series "homelab_smart_device_up" disk "1x5 stale _x194 1x2 stale _x6 1x2 stale _x6 1x2 stale")
          (series "node_textfile_mtime_seconds" (nodeLabels // { file = "/run/host-telemetry/smart.prom"; })
            "${toString start}x2 ${toString (start + 3 * 60)}x2 stale _x194 ${toString (start + 201 * 60)}x2 stale _x6 ${toString (start + 211 * 60)}x2 stale _x6 ${toString (start + 221 * 60)}x2 stale"
          )
          (series "homelab_smart_nvme_critical_warning" disk "4x5 stale _x214 0x2 stale")
        ]
        ++ map (
          input:
          # A later same-valued observation is not new growth. Sparse
          # counters must not borrow another signal's publication.
          series input.metric disk (
            "0x2 1x2 stale _x194 1x2 stale "
            + (if input.signal == "scsi-grown-defects" then "_x6" else "_x16")
            + " 1x2 stale"
          )
        ) warnings;
        metricsql_expr_test = [
          (expectFiring "4m" "HostDiskSmartFailing" [
            (critical "health")
            nvme
          ])
          (expectFiring "4m" "HostDiskSmartErrorsIncreasing" warningAlerts)
          (expectFiring "130m" "HostDiskSmartFailing" [
            (critical "health")
            nvme
          ])
          (expectFiring "130m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "180m" "HostDiskSmartFailing" [
            (critical "health")
            nvme
          ])
          (expectFiring "201m30s" "HostDiskSmartFailing" [ nvme ])
          (expectFiring "203m30s" "HostDiskSmartFailing" [ nvme ])
          (expectFiring "211m30s" "HostDiskSmartFailing" [ nvme ])
          (expectFiring "221m30s" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "221m30s" "HostDiskSmartFailing" [ ])
          (expectFiring "400m" "HostDiskSmartFailing" [ ])
        ];
      }
    )
    (
      let
        disk = nodeLabels // {
          disk = "media4";
          id = baseNameOf hvn.disks.media4;
        };
        sibling = nodeLabels // {
          disk = "spare-c";
          id = "synthetic-spare";
        };
        failing = [
          (
            disk
            // {
              severity = "critical";
              signal = "health";
            }
          )
        ];
        growth = [
          (
            disk
            // {
              severity = "warning";
              signal = "scsi-grown-defects";
            }
          )
        ];
      in
      {
        name = "event expiry is not physical recovery; stale scrapes and sibling reads cannot clear bad health";
        interval = "1m";
        input_series = [
          (series "up" nodeLabels "1x400")
          # The exporter keeps scraping old counter=1 until 149m, but its
          # physical producer has not published again since 3m.
          (series "homelab_smart_scsi_grown_defects" disk "0x2 1x146 stale _x9 1x240")
          (series "homelab_smart_healthy" disk "0x149 stale _x9 1x240")
          # A fresh file with an unread disk is not healthy evidence for it.
          (series "homelab_smart_device_up" disk "1x149 0x9 1x240")
          (series "homelab_smart_scsi_grown_defects" sibling "0x400")
          (series "homelab_smart_healthy" sibling "1x400")
          (series "homelab_smart_device_up" sibling "1x400")
          (series "node_textfile_mtime_seconds" (nodeLabels // { file = "/run/host-telemetry/smart.prom"; })
            "${toString start}x2 ${toString (start + 3 * 60)}x146 ${toString (start + 150 * 60)}x9 ${toString (start + 160 * 60)}x14 ${toString (start + 175 * 60)}x225"
          )
        ];
        metricsql_expr_test = [
          (expectFiring "4m" "HostDiskSmartErrorsIncreasing" growth)
          (expectFiring "46m" "HostDiskSmartErrorsIncreasing" growth)
          (expectFiring "49m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "130m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "4m" "HostDiskSmartFailing" failing)
          (expectFiring "130m" "HostDiskSmartFailing" failing)
          (expectFiring "150m30s" "HostDiskSmartFailing" failing)
          (expectFiring "160m30s" "HostDiskSmartFailing" [ ])
          (expectFiring "400m" "HostDiskSmartFailing" [ ])
        ];
      }
    )
    (
      let
        disk =
          name:
          nodeLabels
          // {
            disk = name;
            id = "synthetic-${name}";
          };
        devices = [
          "missing"
          "negative"
          "unread"
          "growing"
          "reset"
        ];
      in
      {
        name = "new errors require two valid nonnegative values and a fresh readable disk";
        interval = "1m";
        input_series = [
          (series "up" nodeLabels "1x150")
          (series "node_textfile_mtime_seconds" (
            nodeLabels // { file = "/run/host-telemetry/smart.prom"; }
          ) "${toString start}+60x150")
          # First appearance is not growth from an invented zero.
          (series "homelab_smart_scsi_grown_defects" (disk "missing") "_x9 5x140")
          # Negative sentinels cannot be the baseline for a later valid zero.
          (series "homelab_smart_scsi_grown_defects" (disk "negative") "-2x4 -1x4 0x140")
          (series "homelab_smart_scsi_grown_defects" (disk "unread") "0x9 1x140")
          (series "homelab_smart_scsi_grown_defects" (disk "growing") "0x9 1x140")
          # A decrease is not an event; later growth still needs a warning.
          (series "homelab_smart_scsi_grown_defects" (disk "reset") "10x4 5x4 6x140")
        ]
        ++ map (
          name: series "homelab_smart_device_up" (disk name) (if name == "unread" then "0x150" else "1x150")
        ) devices;
        metricsql_expr_test = [
          (expectFiring "4m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "6m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "11m" "HostDiskSmartErrorsIncreasing" (
            map
              (
                name:
                disk name
                // {
                  severity = "warning";
                  signal = "scsi-grown-defects";
                }
              )
              [
                "growing"
                "reset"
              ]
          ))
          (expectFiring "140m" "HostDiskSmartErrorsIncreasing" [ ])
          (expectFiring "140m" "HostDiskSmartFailing" [ ])
        ];
      }
    )
    (
      let
        fs = nodeLabels // {
          mountpoint = "/persist";
          fstype = "zfs";
          device = "rpool/persist";
        };
        warning = fs // {
          severity = "warning";
        };
        critical = fs // {
          severity = "critical";
        };
      in
      {
        name = "filesystem recovery requires coherent positive-size samples; 8 percent clears only critical";
        interval = "1m";
        input_series = [
          # Fault lasts long enough to satisfy both 30-minute holds, then all
          # source data disappears. Availability alone returns at 201m.
          (series "node_filesystem_avail_bytes" fs
            "4x35 stale _x164 20x2 stale _x6 20x2 stale _x16 8x2 stale _x6 20x2 stale"
          )
          # Zero size at 211m cannot recover. Size alone at 221m must not combine
          # with availability from 213m. Coherent 8% at 231m, then 20% at 241m.
          (series "node_filesystem_size_bytes" fs
            "100x35 stale _x174 0x2 stale _x6 100x2 stale _x6 100x2 stale _x6 100x2 stale"
          )
        ];
        metricsql_expr_test = [
          (expectFiring "29m" "HostFilesystemLowSpace" [ ])
          (expectFiring "31m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "130m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "180m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "202m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "212m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "222m" "HostFilesystemLowSpace" [
            warning
            critical
          ])
          (expectFiring "231m30s" "HostFilesystemLowSpace" [ warning ])
          (expectFiring "241m30s" "HostFilesystemLowSpace" [ ])
          (expectFiring "400m" "HostFilesystemLowSpace" [ ])
        ];
      }
    )
    (
      let
        pool = nodeLabels // {
          pool = "healthy-only";
        };
        disk = nodeLabels // {
          disk = "healthy-only";
          id = "healthy-only";
        };
        fs = nodeLabels // {
          mountpoint = "/healthy-only";
          fstype = "xfs";
          device = "/dev/healthy-only";
        };
        families = [
          "HostZpoolUnhealthy"
          "HostZpoolDeviceErrors"
          "HostZpoolScrubErrors"
          "HostZpoolScrubOverdue"
          "HostDiskSmartFailing"
          "HostDiskSmartErrorsIncreasing"
          "HostFilesystemLowSpace"
        ];
      in
      {
        name = "empty startup and healthy-only storage followed by missing data never invent faults";
        interval = "1m";
        input_series = [
          (series "up" nodeLabels "1x400")
          (series "node_textfile_mtime_seconds" (
            nodeLabels // { file = "/run/host-telemetry/smart.prom"; }
          ) "${toString start}+60x400")
          (series "homelab_smart_device_up" disk "_x10 1x5 stale")
          (series "homelab_zpool_healthy" pool "_x10 1x5 stale")
          (series "homelab_zpool_vdev_errors" (
            pool
            // {
              vdev = "healthy-only";
              type = "read";
            }
          ) "_x10 0x5 stale")
          (series "homelab_zpool_scrub_errors" pool "_x10 0x5 stale")
          (series "homelab_zpool_scrub_end_time_seconds" pool "_x10 ${toString start}x5 stale")
          (series "homelab_smart_healthy" disk "_x10 1x5 stale")
          (series "homelab_smart_nvme_critical_warning" disk "_x10 0x5 stale")
          (series "node_filesystem_avail_bytes" fs "_x10 20x5 stale")
          (series "node_filesystem_size_bytes" fs "_x10 100x5 stale")
        ]
        ++ map (metric: series metric disk "_x10 0x5 stale") [
          "homelab_smart_scsi_grown_defects"
          "homelab_smart_ata_pending_sectors"
          "homelab_smart_ata_reallocated_sectors"
          "homelab_smart_nvme_media_errors"
        ];
        metricsql_expr_test = lib.concatMap (time: map (name: expectFiring time name [ ]) families) [
          "4m"
          "14m"
          "180m"
          "400m"
        ];
      }
    )
    {
      name = "empty exporter startup is unknown, not missing mounts or stale collectors";
      interval = "30s";
      input_series = upFor allJobs;
      metricsql_expr_test =
        lib.concatMap
          (
            time:
            [
              (expectFiring time "HostRequiredMountMissing" [ ])
              (expectFiring time "HostFilesystemStatsUnavailable" [ ])
            ]
            ++ map (name: expect time "missing-telemetry" name [ ]) [
              "HostZpoolStatusStale"
              "HostSmartStatusStale"
              "HostZpoolMissing"
              "HostDiskTelemetryMissing"
            ]
          )
          [
            "3m"
            "6m"
          ]
        ++ [
          (expect "6m" "missing-telemetry" "TelemetrySourceDown" [
            {
              job = "host-node";
              host = hostName;
              severity = "critical";
            }
          ])
        ];
    }
    (
      let
        present = "1x4 stale _x6 1x4 stale _x6 1x8";
        mtime = "${toString start}+60x4 stale _x6 ${toString (start + 720)}+60x4 stale _x6 ${toString (start + 1440)}+60x8";
      in
      {
        name = "failed and vanished exporter scrapes do not invent dependent faults before or after source-down";
        interval = "1m";
        input_series =
          upFor allJobs
          ++ [
            (series "up" nodeLabels "1x4 0x6 1x4 stale _x6 1x8")
            (series "node_textfile_mtime_seconds" (
              nodeLabels // { file = "/run/host-telemetry/zpool.prom"; }
            ) mtime)
            (series "node_textfile_mtime_seconds" (
              nodeLabels // { file = "/run/host-telemetry/smart.prom"; }
            ) mtime)
            (series "node_textfile_scrape_error" nodeLabels "0x4 stale _x6 0x4 stale _x6 0x8")
          ]
          ++ map (
            mountpoint:
            series "node_filesystem_device_error" (
              nodeLabels // { inherit mountpoint; }
            ) "0x4 stale _x6 0x4 stale _x6 0x8"
          ) hvn.requiredMounts
          ++ map (pool: series "homelab_zpool_present" (nodeLabels // { inherit pool; }) present) hvn.pools
          ++ lib.mapAttrsToList (
            disk: path:
            series "homelab_smart_device_up" (
              nodeLabels
              // {
                inherit disk;
                id = baseNameOf path;
              }
            ) present
          ) hvn.disks;
        metricsql_expr_test =
          lib.concatMap
            (
              time:
              [
                (expectFiring time "HostRequiredMountMissing" [ ])
                (expectFiring time "HostFilesystemStatsUnavailable" [ ])
              ]
              ++ map (name: expect time "missing-telemetry" name [ ]) [
                "HostZpoolStatusStale"
                "HostSmartStatusStale"
                "HostZpoolMissing"
                "HostDiskTelemetryMissing"
              ]
            )
            [
              "4m"
              "6m"
              "10m30s"
              "12m30s"
              "18m"
              "22m30s"
              "24m30s"
            ]
          ++ [
            (expect "6m" "missing-telemetry" "TelemetrySourceDown" [ ])
            (expect "10m30s" "missing-telemetry" "TelemetrySourceDown" [
              (nodeLabels // { severity = "critical"; })
            ])
            (expect "12m30s" "missing-telemetry" "TelemetrySourceDown" [ ])
            (expect "22m30s" "missing-telemetry" "TelemetrySourceDown" [
              {
                job = "host-node";
                host = hostName;
                severity = "critical";
              }
            ])
            (expect "24m30s" "missing-telemetry" "TelemetrySourceDown" [ ])
          ];
      }
    )
    {
      name = "missing textfiles behind a live exporter alert immediately and clear on observation";
      interval = "30s";
      input_series =
        upEverywhere
        ++
          map
            (
              file:
              series "node_textfile_mtime_seconds" (
                nodeLabels // { file = "/run/host-telemetry/${file}.prom"; }
              ) "_x4 ${toString (start + 120)}+30x12"
            )
            [
              "zpool"
              "smart"
            ];
      metricsql_expr_test =
        lib.concatMap
          (name: [
            (expect "1m" "missing-telemetry" name [
              {
                job = "host-node";
                host = hostName;
                severity = "critical";
              }
            ])
            (expect "3m" "missing-telemetry" name [ ])
          ])
          [
            "HostZpoolStatusStale"
            "HostSmartStatusStale"
          ];
    }
    {
      name = "a scrape job that vanishes from discovery fires through absent(up)";
      interval = "30s";
      input_series = upFor (lib.remove "cadvisor" allJobs) ++ [ (series "up" nodeLabels "1x200") ];
      metricsql_expr_test = [
        (expect "6m" "missing-telemetry" "TelemetrySourceDown" [
          ({
            job = "cadvisor";
            severity = "critical";
          })
        ])
      ];
    }
    {
      name = "stale and incomplete textfile producers behind a live exporter";
      interval = "30s";
      input_series =
        upEverywhere
        ++ [
          # zpool.prom stops refreshing at the start; smart.prom stays fresh.
          (series "node_textfile_mtime_seconds" (
            nodeLabels // { file = "/run/host-telemetry/zpool.prom"; }
          ) "${toString start}x200")
          (freshMtime "smart.prom")
          (series "node_textfile_scrape_error" nodeLabels "0x200")
          (series "homelab_zpool_present" (nodeLabels // { pool = "rpool"; }) "1x200")
        ]
        ++ lib.mapAttrsToList (
          disk: path:
          series "homelab_smart_device_up" (
            nodeLabels
            // {
              inherit disk;
              id = baseNameOf path;
            }
          ) (if disk == "media4" then "0x200" else "1x200")
        ) (removeAttrs hvn.disks [ "spare-c" ]);
      metricsql_expr_test = [
        (expect "9m30s" "missing-telemetry" "HostZpoolStatusStale" [ ])
        (expect "10m30s" "missing-telemetry" "HostZpoolStatusStale" [
          (
            (
              nodeLabels
              // {
                file = "/run/host-telemetry/zpool.prom";
                severity = "critical";
              }
            )
          )
        ])
        (expect "19m" "missing-telemetry" "HostDiskTelemetryMissing" [ ])
        (expect "21m" "missing-telemetry" "HostDiskTelemetryMissing" [
          ({
            host = hostName;
            disk = "media4";
            id = baseNameOf hvn.disks.media4;
            severity = "critical";
          })
          ({
            host = hostName;
            disk = "spare-c";
            id = baseNameOf hvn.disks.spare-c;
            severity = "critical";
          })
        ])
        (expect "21m" "missing-telemetry" "HostSmartStatusStale" [ ])
      ];
    }
    (
      let
        disk = "wwn-0x5000c50000abcdef";
        labels = nodeLabels // {
          inherit disk;
          id = disk;
        };
      in
      {
        name = "an automatically discovered unread disk alerts without a required inventory entry";
        interval = "30s";
        input_series =
          upEverywhere
          ++ [ (freshMtime "smart.prom") ]
          ++ lib.mapAttrsToList (
            name: path:
            series "homelab_smart_device_up" (
              nodeLabels
              // {
                disk = name;
                id = baseNameOf path;
              }
            ) "1x200"
          ) hvn.disks
          ++ [ (series "homelab_smart_device_up" labels "0x49 1x150") ];
        metricsql_expr_test = [
          (expect "19m" "missing-telemetry" "HostDiskTelemetryMissing" [ ])
          (expect "21m" "missing-telemetry" "HostDiskTelemetryMissing" [
            ((labels // { severity = "critical"; }))
          ])
          (expect "26m" "missing-telemetry" "HostDiskTelemetryMissing" [ ])
        ];
      }
    )
    {
      name = "a textfile scrape error, a pool missing from a fresh zpool.prom, and a stale smart.prom";
      interval = "30s";
      input_series = upEverywhere ++ [
        (freshMtime "zpool.prom")
        (series "node_textfile_mtime_seconds" (
          nodeLabels // { file = "/run/host-telemetry/smart.prom"; }
        ) "${toString start}x200")
        (series "node_textfile_scrape_error" nodeLabels "0x4 1x200")
      ];
      metricsql_expr_test = [
        (expect "3m" "missing-telemetry" "HostZpoolMissing" [
          ({
            host = hostName;
            pool = "rpool";
            severity = "critical";
          })
        ])
        (expect "3m" "missing-telemetry" "HostZpoolStatusStale" [
          ((nodeLabels // { severity = "critical"; }))
        ])
        (expect "44m" "missing-telemetry" "HostSmartStatusStale" [ ])
        (expect "46m" "missing-telemetry" "HostSmartStatusStale" [
          (
            (
              nodeLabels
              // {
                file = "/run/host-telemetry/smart.prom";
                severity = "critical";
              }
            )
          )
        ])
      ];
    }
    {
      name = "metrics storage: free space before the floor, and unexpected growth";
      interval = "30s";
      input_series = [
        (series "vm_free_disk_space_bytes" {
          job = "victoriametrics";
          path = "/storage";
        } "${toString (gib 90)}x20 ${toString (gib 60)}x40")
        (series "vm_data_size_bytes" {
          job = "victoriametrics";
          type = "indexdb/file";
        } "${toString (gib 5)}x80")
        (series "vm_data_size_bytes" {
          job = "victoriametrics";
          type = "storage/big";
        } "${toString (gib 16)}x80")
      ];
      metricsql_expr_test = [
        (expect "6m" "monitoring-storage" "MonitoringStorageLow" [
          ({
            job = "victoriametrics";
            path = "/storage";
            severity = "warning";
          })
        ])
        (expect "17m" "monitoring-storage" "MonitoringStorageLow" [
          ({
            job = "victoriametrics";
            path = "/storage";
            severity = "warning";
          })
          ({
            job = "victoriametrics";
            path = "/storage";
            severity = "critical";
          })
        ])
        (expect "31m" "monitoring-storage" "MonitoringStorageGrowth" [
          ({ severity = "warning"; })
        ])
      ];
    }
    {
      name = "Watchdog: fires while the store writes and a core source is fresh";
      interval = "30s";
      input_series = [
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "0+100x40")
        (series "kubelet_running_pods" { job = "kubelet"; } "5x40")
      ];
      metricsql_expr_test = [
        (expect "5m" "watchdog" "Watchdog" [
          ({ severity = "none"; })
        ])
      ];
    }
    {
      name = "Watchdog: stops within 3.5 minutes once the store stops writing";
      interval = "30s";
      input_series = [
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "0+100x10 1000x30")
        (series "kubelet_running_pods" { job = "kubelet"; } "5x40")
        (series "machine_cpu_cores" { job = "cadvisor"; } "12x40")
        (series "kube_node_info" { job = "kube-state-metrics"; } "1x40")
        (series "node_time_seconds" { job = "host-node"; } "1x40")
      ];
      metricsql_expr_test = [
        (expect "4m" "watchdog" "Watchdog" [
          ({ severity = "none"; })
        ])
        (expect "8m30s" "watchdog" "Watchdog" [ ])
      ];
    }
    {
      name = "Watchdog: stops when every core source is stale, keeps firing with one stale";
      interval = "30s";
      input_series = [
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "0+100x60")
        # All four core sources stop at 5m.
        (series "kubelet_running_pods" {
          job = "kubelet";
          case = "all";
        } "5x10")
        (series "machine_cpu_cores" {
          job = "cadvisor";
          case = "all";
        } "12x10")
        (series "kube_node_info" {
          job = "kube-state-metrics";
          case = "all";
        } "1x10")
        (series "node_time_seconds" {
          job = "host-node";
          case = "all";
        } "1x10")
      ];
      metricsql_expr_test = [
        (expect "4m" "watchdog" "Watchdog" [
          ({ severity = "none"; })
        ])
        (expect "12m" "watchdog" "Watchdog" [ ])
      ];
    }
    {
      name = "Watchdog: one stale core source does not stop the heartbeat";
      interval = "30s";
      input_series = [
        (series "vm_rows_added_to_storage_total" { job = "victoriametrics"; } "0+100x60")
        (series "kubelet_running_pods" { job = "kubelet"; } "5x10")
        (series "machine_cpu_cores" { job = "cadvisor"; } "12x60")
        (series "kube_node_info" { job = "kube-state-metrics"; } "1x60")
        (series "node_time_seconds" { job = "host-node"; } "1x60")
      ];
      metricsql_expr_test = [
        (expect "12m" "watchdog" "Watchdog" [
          ({ severity = "none"; })
        ])
      ];
    }
    {
      name = "a failing channel raises AlertDeliveryFailing with its integration";
      interval = "30s";
      input_series = [
        (series "alertmanager_notifications_failed_total" {
          job = "alertmanager";
          integration = "pushover";
        } "0x5 1x20")
        (series "alertmanager_notifications_failed_total" {
          job = "alertmanager";
          integration = "telegram";
        } "0x25")
      ];
      metricsql_expr_test = [
        (expect "4m" "delivery" "AlertDeliveryFailing" [
          ({
            integration = "pushover";
            severity = "critical";
          })
        ])
      ];
    }
    {
      name = "endpoints: a failing probe fires after 5 minutes";
      interval = "30s";
      input_series = [
        (series "probe_success" {
          job = "blackbox";
          route = "jellyfin";
          instance = "jellyfin.example.test";
        } "0x30")
      ];
      metricsql_expr_test = [
        (expect "4m30s" "endpoints" "EndpointDown" [ ])
        (expect "5m30s" "endpoints" "EndpointDown" [
          ({
            job = "blackbox";
            route = "jellyfin";
            instance = "jellyfin.example.test";
            severity = "critical";
          })
        ])
      ];
    }
  ];
in
{
  perSystem =
    {
      ciliumTrial,
      pkgs,
      system,
      ...
    }:
    let
      # Native rendering remains covered by prod-home-manifests-fresh.
      rulesManifest = ../../../generated/manifests/prod-home/monitoring/ConfigMap-vmalert-rules.yaml;
      dashboardsManifest = ../../../generated/manifests/prod-home/monitoring/ConfigMap-grafana-dashboards.yaml;
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      data =
        objects: name:
        (lib.findFirst (
          object: object.kind == "ConfigMap" && object.metadata.name == name
        ) (throw "monitoring ConfigMap ${name} is not rendered") objects).data;
      ciliumRules =
        pkgs.writeText "cilium-rules.json"
          (data ciliumTrial.nixidyEnvs.${system}.prod-home.config.applications.monitoring.objects
            "vmalert-rules"
          )."rules.json";
      enforcerTests = daemonset:
        let
          labels = {
            namespace = "kube-system";
            inherit daemonset;
          };
          desired = series "kube_daemonset_status_desired_number_scheduled";
          ready = series "kube_daemonset_status_number_ready";
          expectEnforcer = time: expect time "workloads" "NetworkPolicyEnforcerUnavailable";
          unavailable = name: wanted: running: {
            inherit name;
            interval = "30s";
            input_series = [
              (series "up" ksm "1x20")
              (desired (ksm // labels) "${wanted} 1x14")
              (ready (ksm // labels) "${running} 1x14")
            ]
            ++
              lib.concatMap
                (other: [
                  (desired other "1x20")
                  (ready other "1x20")
                ])
                [
                  (ksm // labels // { namespace = "other"; })
                  (ksm // labels // {
                    daemonset = if daemonset == "cilium" then "kube-network-policies" else "cilium";
                  })
                  (ksm // labels // { job = "other"; })
                ];
            metricsql_expr_test = [
              (expectEnforcer "1m30s" [ ])
              (expectEnforcer "2m" [ (labels // { severity = "critical"; }) ])
              (expectEnforcer "6m" [ ])
            ];
          };
        in
        [
          (unavailable "${daemonset} is missing" "_x7" "_x7")
          (unavailable "${daemonset} readiness is missing" "1x7" "_x7")
          (unavailable "${daemonset} desired count is missing" "_x7" "1x7")
          (unavailable "${daemonset} has no scheduled target" "0x7" "0x7")
          (unavailable "${daemonset} is not ready" "1x7" "0x7")
          (unavailable "${daemonset} is only partially ready" "2x7" "1x7")
        ];
      ciliumTests =
        pkgs.writeText "cilium-tests.json" (
          builtins.toJSON {
            rule_files = [ "rules.json" ];
            evaluation_interval = "30s";
            tests = enforcerTests "cilium";
          }
        );
      testFile = pkgs.writeText "tests.json" (
        builtins.toJSON {
          rule_files = [ "rules.json" ];
          evaluation_interval = "30s";
          tests = tests ++ enforcerTests enforcer.name;
        }
      );
      addedMount = "/srv/staged-mount";
      retiredMount = "/srv/media/data";
      withoutRetired = lib.remove retiredMount hvn.requiredMounts;
      mountStages =
        map
          (
            stage:
            let
              # Render the production aspect with each rollout's host expectations.
              aspect = import ../../den/aspects/kubernetes/services/monitoring/alerting.nix {
                inherit config lib;
                inputs.self.nixosConfigurations.${hostName}.config.homelab.monitoring = hvn // {
                  requiredMounts = stage.expected;
                };
              };
              stagedObjects =
                (aspect.den.aspects.kubernetes.services.monitoring.alerting.k8s-manifests {
                  inherit cluster;
                  inherit ((config.den.aspects.kubernetes.services.media.k8s-manifests {
                    inherit cluster;
                    routes = config.flake.clusterRoutes.prod-home.routes;
                    computeResources = config.flake.clusterResources.prod-home;
                  })._module.args) mediaExporters;
                  routes = { };
                  computeResources = {
                    inherit (compute) instance;
                    networkPolicyEnforcer = enforcer;
                  };
                  # Only extract rules here; manifest checks render real charts.
                  charts = throw "mount-stage rules do not require Helm rendering";
                }).applications.monitoring.objects;
              stagedRules = pkgs.writeText "staged-rules.json" (data stagedObjects "vmalert-rules")."rules.json";
              stagedTests = pkgs.writeText "staged-tests.json" (
                builtins.toJSON {
                  rule_files = [ "rules.json" ];
                  evaluation_interval = "30s";
                  tests = [
                    {
                      name = stage.name;
                      interval = "30s";
                      input_series = [
                        (series "up" nodeLabels "1x40")
                      ]
                      ++ map (
                        mountpoint: series "node_filesystem_device_error" (nodeLabels // { inherit mountpoint; }) "0x40"
                      ) stage.present
                      ++ lib.optional stage.recovers (
                        series "node_filesystem_device_error" (nodeLabels // { mountpoint = addedMount; }) "_x8 0x32"
                      );
                      metricsql_expr_test = [
                        (expect "1m30s" "host-storage" "HostRequiredMountMissing" [ ])
                        (expect "3m" "host-storage" "HostRequiredMountMissing" (
                          map (mountpoint: {
                            job = "host-node";
                            host = hostName;
                            inherit mountpoint;
                            severity = "critical";
                          }) stage.missing
                        ))
                        (expect "6m" "host-storage" "HostRequiredMountMissing" [ ])
                      ];
                    }
                  ];
                }
              );
            in
            ''
              cp ${stagedRules} rules.json
              cp ${stagedTests} tests.json
              vmalert-tool unittest --files=tests.json
            ''
          )
          [
            {
              name = "host-first addition is observed before it becomes required";
              expected = hvn.requiredMounts;
              present = hvn.requiredMounts ++ [ addedMount ];
              missing = [ ];
              recovers = false;
            }
            {
              name = "a newly expected but missing mount fires and resolves on observation";
              expected = hvn.requiredMounts ++ [ addedMount ];
              present = hvn.requiredMounts;
              missing = [ addedMount ];
              recovers = true;
            }
            {
              name = "monitor-first retirement permits the mount to disappear";
              expected = withoutRetired;
              present = withoutRetired;
              missing = [ ];
              recovers = false;
            }
          ];
    in
    {
      checks.${if system == "x86_64-linux" then "monitoring-cilium" else null} =
        pkgs.runCommand "monitoring-cilium" { nativeBuildInputs = [ pkgs.victoriametrics ]; }
          ''
            cp ${ciliumRules} rules.json
            cp ${ciliumTests} tests.json
            vmalert-tool unittest --files=tests.json
            touch $out
          '';
      checks.monitoring-rules =
        pkgs.runCommand "monitoring-rules"
          {
            nativeBuildInputs = [
              pkgs.victoriametrics
              python
            ];
            # vmalert-tool serves its in-process store on loopback.
            __darwinAllowLocalNetworking = true;
          }
          ''
            python - ${rulesManifest} ${dashboardsManifest} ${testFile} <<'PY'
            from pathlib import Path
            from string import Template
            import json, sys, yaml
            obj = yaml.safe_load(Path(sys.argv[1]).read_text())
            Path("rules.json").write_text(obj["data"]["rules.json"])

            dashboards = yaml.safe_load(Path(sys.argv[2]).read_text())["data"]
            dashboard = json.loads(dashboards["k8s-resources-pod.json"])
            # The pinned dashboard has top-level panels and no target refIds.
            # Its usage series has an automatic legend; requests/limits are named.
            cpu_panel, = [panel for panel in dashboard["panels"] if panel.get("title") == "CPU Usage"]
            cpu_query, = [target for target in cpu_panel["targets"] if target.get("legendFormat") == "__auto"]
            expr = Template(cpu_query["expr"]).substitute(
                namespace="jellyfin", pod="jellyfin-0", cluster="prod-home",
            )
            tests = json.loads(Path(sys.argv[3]).read_text())
            dashboard_test, = [test for test in tests["tests"] if test["name"] == ${builtins.toJSON dashboardTestName}]
            query_test, = dashboard_test["metricsql_expr_test"]
            query_test["expr"] = expr
            Path("tests.json").write_text(json.dumps(tests))
            PY
            vmalert-tool unittest --files=tests.json
            ${lib.concatStringsSep "\n" mountStages}
            touch $out
          '';
    };
}
